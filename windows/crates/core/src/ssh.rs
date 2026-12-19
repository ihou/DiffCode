//! Repositories on other computers (#13), reached with the system's `ssh` and the user's keys, agent and
//! `~/.ssh/config`. A Unix computer gets a few long-lived ssh connections, each running a POSIX shell that DiffCode
//! sends commands to: a refresh costs a round trip per command rather than an ssh handshake (the ssh that comes with
//! Windows cannot share one connection between several runs, so this works the same everywhere). A command's output
//! comes back framed by its length, so file contents arrive byte for byte. The conversation is the same as the Mac's.
//!
//! Such a repository's folder is kept as `ssh://me@server:2222/srv/app` in a `PathBuf`: the code that joins paths
//! keeps working, and `location` tells it apart from a folder on this computer (`Path::join` on Windows puts a
//! backslash in; it is read as a slash).
//!
//! A computer that runs Windows has no `/bin/sh`. Its ssh hands the command to `cmd.exe`. A Git Bash there that reads
//! commands from standard input (`bash -s`) busy-waits on the pipe between commands under sshd, burning a core and
//! growing in memory until it is killed, so no shell of ours is ever left waiting for more input there. Every piece
//! of work on a Windows computer is one script for one ssh run: a refresh sends all its commands in one complete
//! script (`run_all`), the ssh runs `bash -c "base64 -d > file && /bin/bash file"` on a script file, and each command
//! in it still answers with its own `@@DC` frame. The script is run by path, never read as a conversation from stdin.
//! Git's paths there come back as `E:/work/app` rather than `/srv/app`; `is_absolute_there` takes both.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::lang::l;
use crate::lf;

/// A computer as the user names it: an alias from `~/.ssh/config`, `server`, `me@server`, `server:2222`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Target {
    pub user: Option<String>,
    pub host: String,
    pub port: Option<u16>,
}

/// Letters, digits, `.`, `_`, `-`; not starting with a dash (ssh would take it as an option).
fn is_name(text: &str) -> bool {
    !text.is_empty()
        && !text.starts_with('-')
        && text.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

impl Target {
    /// None for anything ssh would not take as a destination.
    pub fn parse(text: &str) -> Option<Target> {
        let mut rest = text.trim();
        if rest.len() >= 6 && rest[..6].eq_ignore_ascii_case("ssh://") {
            rest = &rest[6..];
        }
        let rest = rest.trim_end_matches('/');
        let (user, rest) = match rest.rfind('@') {
            Some(at) => (Some(&rest[..at]), &rest[at + 1..]),
            None => (None, rest),
        };
        let (host, port) = match rest.rfind(':') {
            Some(colon) => {
                let port: u16 = rest[colon + 1..].parse().ok().filter(|p| *p > 0)?;
                (&rest[..colon], Some(port))
            }
            None => (rest, None),
        };
        if !is_name(host) || !user.is_none_or(is_name) {
            return None;
        }
        Some(Target { user: user.map(str::to_string), host: host.to_string(), port })
    }

    /// "me@server", "server": what ssh is given as the destination.
    pub fn destination(&self) -> String {
        match &self.user {
            Some(user) => format!("{user}@{}", self.host),
            None => self.host.clone(),
        }
    }

    /// "me@server:2222", "server".
    pub fn label(&self) -> String {
        match self.port {
            Some(port) => format!("{}:{port}", self.destination()),
            None => self.destination(),
        }
    }

    /// ssh's arguments naming this computer, the destination last.
    pub fn arguments(&self) -> Vec<String> {
        let mut args = Vec::new();
        if let Some(port) = self.port {
            args.push("-p".to_string());
            args.push(port.to_string());
        }
        args.push(self.destination());
        args
    }
}

/// A folder on another computer, as DiffCode keeps it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Location {
    pub target: Target,
    /// Absolute, with forward slashes: `/srv/app`.
    pub path: String,
}

impl Location {
    /// The folder as a path of DiffCode's: `ssh://me@server:2222/srv/app`.
    pub fn to_path(&self) -> PathBuf {
        PathBuf::from(format!("ssh://{}{}", self.target.label(), slash_path(&self.path)))
    }

    /// `path` (absolute, from git there) on the same computer.
    pub fn sibling(&self, path: &str) -> PathBuf {
        Location { target: self.target.clone(), path: path.to_string() }.to_path()
    }

    /// "me@server:/srv/app", or the whole address when there is a port: what a person reads.
    pub fn display(&self) -> String {
        match self.target.port {
            Some(_) => format!("ssh://{}{}", self.target.label(), self.path),
            None => format!("{}:{}", self.target.destination(), self.path),
        }
    }
}

/// The folder on another computer `path` stands for, if it is one.
pub fn location(path: &Path) -> Option<Location> {
    let text = path.to_string_lossy();
    if text.len() < 6 || !text[..4].eq_ignore_ascii_case("ssh:") {
        return None;
    }
    // `ssh://`, or `ssh:\` after Windows' path code tidied it.
    let rest = text[4..].trim_start_matches(['/', '\\']);
    let split = rest.find(['/', '\\']).unwrap_or(rest.len());
    let target = Target::parse(&rest[..split])?;
    let mut inside = rest[split..].replace('\\', "/");
    while inside.len() > 1 && inside.ends_with('/') {
        inside.pop();
    }
    if inside.is_empty() {
        inside.push('/');
    }
    Some(Location { target, path: unslashed(inside) })
}

/// The leading slash `to_path` puts in front of a Windows path taken off again, so `E:/work/app` reads back as
/// itself: `/E:/work/app` is no folder on a computer that runs Windows.
///
/// Only a drive letter is taken off, and a drive letter is a single `A`-`Z` followed by `:` and a separator — the
/// shape `to_path` gives nothing else, since it adds the slash only to a path that had none. A Unix folder that
/// happens to be named `a:` (`/a:/b`) is left alone: no path there is written that way, and taking its slash off
/// would make it a different folder.
fn unslashed(inside: String) -> String {
    let bytes = inside.as_bytes();
    // A drive letter is written in capitals: git prints `E:/work/app` whatever case the folder was typed in, and a
    // Unix folder named `a:` is a name, not a drive. Taking the slash off that one would change the folder.
    let drive = bytes.len() >= 4
        && bytes[0] == b'/'
        && bytes[1].is_ascii_uppercase()
        && bytes[2] == b':'
        && matches!(bytes[3], b'/' | b'\\');
    if drive { inside[1..].to_string() } else { inside }
}

pub fn is_remote(path: &Path) -> bool {
    location(path).is_some()
}

/// Whether a path git printed there is absolute, in either of the two forms a computer gives: `/srv/app` on a Unix
/// one, `E:/work/app` (or `E:\\work\\app`) on Windows. Both are stored as they came, so a path keeps being one the
/// shell there takes.
pub fn is_absolute_there(p: &str) -> bool {
    let p = p.trim();
    p.starts_with('/') || is_drive_path(p)
}

/// `D:/code`, `d:\\code`: a path on a Windows drive.
fn is_drive_path(p: &str) -> bool {
    let bytes = p.as_bytes();
    bytes.len() >= 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && matches!(bytes[2], b'/' | b'\\')
}

/// A path as DiffCode keeps it in a remote folder's own path: after the computer's name, which is followed by the
/// folder's path with a leading slash. A Unix path already has one; a Windows one (`E:/work/app`) is given one, so
/// `ssh://home/E:/work/app` reads back as the same folder rather than running into the computer's name.
fn slash_path(p: &str) -> String {
    if p.starts_with('/') { p.to_string() } else { format!("/{p}") }
}

/// "me@server:/srv/app" for a folder on another computer, the path itself for one here.
pub fn display(path: &Path) -> String {
    match location(path) {
        Some(at) => at.display(),
        None => path.display().to_string(),
    }
}

/// A folder on another computer as typed: `me@server:/srv/app`, `server:~/app` and `server:app` (from the home
/// folder, as scp takes them), or `ssh://me@server:2222/srv/app` (the only way to give a port).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Typed {
    pub target: Target,
    /// Absolute, or from the home folder when `from_home` (empty for the home folder itself).
    pub path: String,
    pub from_home: bool,
}

impl Typed {
    pub fn parse(text: &str) -> Option<Typed> {
        let line = text.trim();
        let (host_part, mut path_part) = if line.len() >= 6 && line[..6].eq_ignore_ascii_case("ssh://") {
            let rest = &line[6..];
            let slash = rest.find('/').unwrap_or(rest.len());
            let mut path = rest[slash..].to_string();
            // `ssh://server/~/app` names a folder in the home folder, `ssh://pc/D:/code` one on a Windows drive.
            if path.starts_with("/~") || is_drive_path(&path[path.len().min(1)..]) {
                path.remove(0);
            }
            (rest[..slash].to_string(), path)
        } else {
            // `[user@]host:path`: neither the user nor the computer has a colon in its name (the path may hold `@`).
            let colon = line.find(':')?;
            (line[..colon].to_string(), line[colon + 1..].to_string())
        };
        let target = Target::parse(&host_part)?;
        if path_part.contains('\0') {
            return None;
        }
        // `me@pc:D:/work/app`: a folder named by a Windows drive letter, absolute as much as `/srv/app` is. Kept as git
        // there writes it, `D:/work/app`, with the drive in capitals: Windows does not tell them apart, and a kept
        // folder's path reads back a drive only in capitals (`unslashed`), so `d:/work` would come back as `/d:/work`.
        if is_drive_path(&path_part) {
            let mut drive = path_part[..1].to_ascii_uppercase() + &path_part[1..].replace('\\', "/");
            while drive.len() > 3 && drive.ends_with('/') {
                drive.pop();
            }
            return Some(Typed { target, path: drive, from_home: false });
        }
        while path_part.len() > 1 && path_part.ends_with('/') {
            path_part.pop();
        }
        if path_part.starts_with('/') {
            return Some(Typed { target, path: path_part, from_home: false });
        }
        let relative = if path_part == "~" {
            String::new()
        } else if let Some(rest) = path_part.strip_prefix("~/") {
            rest.to_string()
        } else {
            path_part
        };
        if relative.starts_with('~') {
            return None;
        }
        Some(Typed { target, path: relative, from_home: true })
    }

    /// The folder as a shell word there (the home folder is the shell's to know).
    pub fn shell_word(&self) -> String {
        if !self.from_home {
            quote(&self.path)
        } else if self.path.is_empty() {
            "\"$HOME\"".to_string()
        } else {
            format!("\"$HOME\"/{}", quote(&self.path))
        }
    }

    /// "me@server:/srv/app", "server:~/app".
    pub fn label(&self) -> String {
        let path = if !self.from_home {
            self.path.clone()
        } else if self.path.is_empty() {
            "~".to_string()
        } else {
            format!("~/{}", self.path)
        };
        format!("{}:{path}", self.target.label())
    }
}

/// `text` as one word for the shell, whatever it holds.
pub fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

/// What the remote side said: its exit status and both outputs.
#[derive(Clone, Debug, Default)]
pub struct Reply {
    pub status: i32,
    pub output: Vec<u8>,
    pub error: Vec<u8>,
}

impl Reply {
    pub fn error_text(&self) -> String {
        String::from_utf8_lossy(&self.error).trim().to_string()
    }

    pub fn output_text(&self) -> String {
        String::from_utf8_lossy(&self.output).into_owned()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// The key or the server refused: retried only when asked, so a server that bans after failed logins does not.
    Authentication,
    /// The server is not in known_hosts, or its key changed.
    HostKey,
    /// No route, no answer, a dropped connection: worth trying again by itself a while later.
    Network,
    /// No shell or git that works there.
    Remote,
}

/// Why a computer could not be reached or stopped answering.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Error {
    pub kind: Kind,
    pub target: Target,
    pub detail: String,
}

impl Error {
    pub fn message(&self) -> String {
        let host = self.target.label();
        let detail = &self.detail;
        match self.kind {
            Kind::Authentication => lf!(
                "Could not log in to {host}: DiffCode uses your SSH keys and agent (no passwords). {detail}",
                "无法登录 {host}：DiffCode 使用你的 SSH 密钥和 agent 登录（不支持密码）。{detail}"
            ),
            Kind::HostKey => {
                let destination = self.target.destination();
                lf!(
                    "{host} is not a known host yet, or its key changed. Connect once in a terminal (ssh {destination}) and check its key. {detail}",
                    "{host} 还不是已知主机，或者它的密钥变了。请先在终端里连一次（ssh {destination}），确认它的密钥。{detail}"
                )
            }
            Kind::Network => lf!("Could not reach {host}. {detail}", "无法连接 {host}。{detail}"),
            Kind::Remote => lf!("{host}: {detail}", "{host}：{detail}"),
        }
        .trim()
        .to_string()
    }

    /// Sorts what ssh printed when it gave up.
    pub fn classify(message: &str, target: &Target) -> Error {
        let lines: Vec<&str> = message
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty() && !l.starts_with("@@") && !l.starts_with("Warning:"))
            .collect();
        let detail = lines[lines.len().saturating_sub(2)..].join(" ");
        let lower = message.to_lowercase();
        let kind = if lower.contains("host key verification failed")
            || lower.contains("remote host identification has changed")
            || lower.contains("no matching host key")
        {
            Kind::HostKey
        } else if lower.contains("permission denied")
            || lower.contains("too many authentication failures")
            || lower.contains("authentication failed")
        {
            Kind::Authentication
        } else {
            Kind::Network
        };
        Error { kind, target: target.clone(), detail }
    }
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message())
    }
}

impl std::error::Error for Error {}

// MARK: - Starting a connection

/// What starts a connection to a computer in place of ssh; None leaves that computer to ssh.
type Launcher = Arc<dyn Fn(&Target) -> Option<(PathBuf, Vec<String>)> + Send + Sync>;

fn launcher_slot() -> &'static Mutex<Option<Launcher>> {
    static SLOT: OnceLock<Mutex<Option<Launcher>>> = OnceLock::new();
    SLOT.get_or_init(|| Mutex::new(None))
}

/// Puts a program of the tests' in the place of ssh (None: ssh again). Everything after the start is the same.
pub fn set_launcher(launcher: Option<Launcher>) {
    *launcher_slot().lock().unwrap() = launcher;
}

/// The system's ssh: the one Windows comes with (it talks to the Windows ssh-agent service), else the PATH's.
pub fn program() -> PathBuf {
    if cfg!(windows) {
        if let Some(root) = std::env::var_os("SystemRoot") {
            let builtin = PathBuf::from(root).join("System32").join("OpenSSH").join("ssh.exe");
            if builtin.is_file() {
                return builtin;
            }
        }
        return PathBuf::from("ssh.exe");
    }
    PathBuf::from("ssh")
}

/// `-F file` when `DIF_SSH_CONFIG` names an ssh configuration to use in place of `~/.ssh/config` (tests against a
/// server of their own, leaving the user's files alone).
pub fn config_arguments() -> Vec<String> {
    match std::env::var("DIF_SSH_CONFIG") {
        Ok(file) if !file.is_empty() => vec!["-F".to_string(), file],
        _ => Vec::new(),
    }
}

/// ssh's arguments for `target`, up to the command to run there: no terminal, no questions asked, and a connection
/// that is given up when the computer stops answering.
fn ssh_arguments(target: &Target) -> Vec<String> {
    let mut args = vec!["-T".to_string()];
    args.extend(config_arguments());
    for option in ["BatchMode=yes", "ConnectTimeout=15", "ServerAliveInterval=10", "ServerAliveCountMax=3"] {
        args.push("-o".into());
        args.push(option.into());
    }
    args.extend(target.arguments());
    args
}

fn launch(target: &Target, shell: &Shell) -> (PathBuf, Vec<String>) {
    let custom = launcher_slot().lock().unwrap().clone();
    if let Some(started) = custom.and_then(|launcher| launcher(target)) {
        return started;
    }
    let mut args = ssh_arguments(target);
    args.push(shell_command(shell));
    (program(), args)
}

/// What ssh is told to run there, for the shell an earlier connection found.
///
/// On a Unix computer that is `exec /bin/sh`, a shell that reads commands from standard input for as long as the
/// connection lasts. A Windows computer is never given such a shell: see `windows_script_command`.
fn shell_command(shell: &Shell) -> String {
    match shell {
        // A Windows computer never gets here: its work runs as script files (see `windows_script_command`).
        Shell::Windows(_) => String::new(),
        Shell::Posix => "exec /bin/sh".to_string(),
    }
}

/// The command that runs one complete script on a Windows computer: the Git Bash at `path` writes standard input
/// (the script in base64) to a file of its own and runs that file with `/bin/bash`.
///
/// Never `bash -s`: a Git Bash reading commands from standard input under sshd busy-waits on that pipe between
/// commands, burning a core and growing in memory until it is killed. A script file is read from disk and its
/// process ends with it, so nothing is left waiting. `path` is quoted for `cmd.exe`, which is what a Windows sshd
/// hands a command to unless DefaultShell was changed.
///
/// The script comes in base64 through standard input, which is a file here, not a pipe: through a pipe the first
/// two bytes are lost on the way in. The script is written under `/tmp` as Git Bash names it and removes itself
/// when it ends (the command removes it after bash returns, and bash's own EXIT trap removes its output folder).
fn windows_script_command(path: &str, script: &str) -> String {
    let path = path.replace('\\', "/");
    // Not `exec`: the outer shell must outlive bash to remove the script file, and it returns bash's own status.
    // The EXIT trap removes the script also when the connection goes away and sshd signals the shell.
    format!("\"{path}\" -c \"trap 'rm -f {script}' EXIT; trap 'exit 1' HUP INT TERM; base64 -d > {script} && /bin/bash {script}\"")
}

/// The frames a script printed, in order: `@@DC <status> <outlen> <errlen>` and then that many bytes of each output.
fn frames(data: &[u8]) -> Vec<Reply> {
    let mut out = Vec::new();
    let mut at = 0usize;
    while let Some(found) = data[at..].windows(6).position(|w| w == b"\n@@DC ") {
        let start = at + found + 6;
        let Some(eol) = data[start..].iter().position(|b| *b == b'\n') else { break };
        let head = String::from_utf8_lossy(&data[start..start + eol]);
        let fields: Vec<&str> = head.split(' ').collect();
        let body = start + eol + 1;
        let parsed = (fields.len() == 3)
            .then(|| Some((fields[0].parse::<i32>().ok()?, fields[1].parse::<usize>().ok()?, fields[2].parse::<usize>().ok()?)))
            .flatten();
        let Some((status, out_len, err_len)) = parsed else { at = body; continue };
        if data.len() < body + out_len + err_len { break; }
        out.push(Reply {
            status,
            output: data[body..body + out_len].to_vec(),
            error: data[body + out_len..body + out_len + err_len].to_vec(),
        });
        at = body + out_len + err_len;
    }
    out
}

/// Runs one complete script on a Windows computer: one ssh, the script (base64) on its standard input from a local
/// file, and ssh's own output in local files. Returns what the script printed. Never a pipe: through one ssh on
/// Windows loses bytes, and a process waiting on one may never see its end.
fn execute_windows(target: &Target, bash: &str, script: &str, cancel: Option<&crate::git::CancelToken>) -> Result<Vec<u8>, Error> {
    if cancel.is_some_and(crate::git::CancelToken::is_cancelled) {
        return Err(Error { kind: Kind::Network, target: target.clone(), detail: l("Cancelled", "已取消").to_string() });
    }
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let n = NEXT.fetch_add(1, Ordering::SeqCst);
    let dir = std::env::temp_dir().join(format!("diffcode-ssh-{}-{n}", std::process::id()));
    std::fs::create_dir_all(&dir).map_err(|e| Error { kind: Kind::Network, target: target.clone(), detail: e.to_string() })?;
    let (input, output, errors) = (dir.join("in"), dir.join("out"), dir.join("err"));
    let write = || -> std::io::Result<()> {
        std::fs::write(&input, base64_lines(script.as_bytes()))?;
        std::fs::File::create(&output)?;
        std::fs::File::create(&errors)?;
        Ok(())
    };
    if let Err(e) = write() {
        let _ = std::fs::remove_dir_all(&dir);
        return Err(Error { kind: Kind::Network, target: target.clone(), detail: e.to_string() });
    }
    let remote = format!("/tmp/diffcode-{}-{n}.sh", std::process::id());
    let mut args = ssh_arguments(target);
    args.push(windows_script_command(bash, &remote));
    let mut command = Command::new(program());
    command.args(&args);
    crate::git::hide_console(&mut command);
    let spawned = (|| -> std::io::Result<std::process::ExitStatus> {
        let stdin = std::fs::File::open(&input)?;
        let stdout = std::fs::File::create(&output)?;
        let stderr = std::fs::File::create(&errors)?;
        command.stdin(Stdio::from(stdin)).stdout(Stdio::from(stdout)).stderr(Stdio::from(stderr));
        let mut child = command.spawn()?;
        if let Some(token) = cancel {
            token.attach(child.id());
        }
        let status = child.wait();
        if let Some(token) = cancel {
            token.detach();
        }
        status
    })();
    let status = match spawned {
        Ok(status) => status,
        Err(e) => {
            let _ = std::fs::remove_dir_all(&dir);
            return Err(Error { kind: Kind::Network, target: target.clone(), detail: lf!("Could not run ssh: {e}", "无法运行 ssh：{e}").to_string() });
        }
    };
    let data = std::fs::read(&output).unwrap_or_default();
    let said = String::from_utf8_lossy(&std::fs::read(&errors).unwrap_or_default()).trim().to_string();
    let _ = std::fs::remove_dir_all(&dir);
    if cancel.is_some_and(crate::git::CancelToken::is_cancelled) {
        return Err(Error { kind: Kind::Network, target: target.clone(), detail: l("Cancelled", "已取消").to_string() });
    }
    if frames(&data).is_empty() {
        if status.code() == Some(255) {
            let said = if said.is_empty() { l("The connection closed.", "连接已断开。").to_string() } else { said };
            return Err(Error::classify(&said, target));
        }
        let detail = if said.is_empty() { l("The script there did not run.", "那里的脚本没有运行。").to_string() } else { said };
        return Err(Error { kind: Kind::Remote, target: target.clone(), detail });
    }
    Ok(data)
}

/// Runs one command on a Windows computer as a complete script, in one ssh.
fn run_windows(target: &Target, bash: &str, command: &str, input: Option<&[u8]>, cancel: Option<&crate::git::CancelToken>) -> Result<Reply, Error> {
    let script = format!("{PRELUDE}{}", request(command, input));
    let data = execute_windows(target, bash, &script, cancel)?;
    let mut replies = frames(&data);
    if replies.is_empty() {
        return Err(Error { kind: Kind::Remote, target: target.clone(), detail: l("Unexpected reply.", "无法理解的回复。").to_string() });
    }
    Ok(replies.remove(0))
}

/// Whether the computer there runs Windows, found out now when it was not tried yet (the first look at one costs the
/// connections that tell it apart from a Unix computer). An error when the computer could not be reached.
pub fn is_windows(target: &Target) -> Result<bool, Error> {
    if matches!(shell_for(target), Shell::Windows(_)) {
        return Ok(true);
    }
    match connection(target).acquire()? {
        Attached::Scripts(_) => {
            connection(target).release_script(None);
            Ok(true)
        }
        Attached::Session(session) => {
            connection(target).release(session);
            Ok(false)
        }
    }
}

/// Said when a script answered with fewer frames than it was given commands: one of its answers was lost on the way,
/// which is not something to guess around.
pub fn unexpected_reply() -> String {
    l("The reply to a command there was lost.", "那里有一条命令的回复丢失了。").to_string()
}

/// Runs `commands` on a Windows computer in one ssh: one script with one `@@DC` frame per command, in order. Blocks,
/// after the writes asked before it. Only for a computer already known to run Windows (see `windows_bash`).
pub fn run_all(target: &Target, commands: &[String], cancel: Option<&crate::git::CancelToken>) -> Result<Vec<Reply>, Error> {
    if commands.is_empty() {
        return Ok(Vec::new());
    }
    if !WRITING.get() {
        wait_for_writes(target);
    }
    connection(target).run_all(commands, cancel)
}

/// The answers a batch script printed, one per command it was given: a script that answered with fewer frames than
/// commands lost one of them on the way, which is said plainly rather than by handing one command another's answer.
fn batch_replies(target: &Target, data: &[u8], expected: usize) -> Result<Vec<Reply>, Error> {
    let replies = frames(data);
    if replies.len() != expected {
        return Err(Error { kind: Kind::Remote, target: target.clone(), detail: l("Unexpected reply.", "无法理解的回复。").to_string() });
    }
    Ok(replies)
}

/// Opens each piece of input sent there: the line whose first two characters the shell loses. A comment, so that
/// losing them costs nothing.
const PAD: &str = "# padding: the first two characters of this line are lost on the way in\n";

/// How a computer there runs what it is asked to.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Shell {
    /// `exec /bin/sh`: every Unix computer, and what is tried first everywhere. Its shell stays open for more.
    Posix,
    /// Windows: where its Git Bash is. Each piece of work there is a complete script run as a file (see
    /// `windows_script_command`); no shell of ours is ever left reading from standard input.
    Windows(String),
}

fn shells() -> &'static Mutex<HashMap<Target, Shell>> {
    static SHELLS: OnceLock<Mutex<HashMap<Target, Shell>>> = OnceLock::new();
    SHELLS.get_or_init(|| Mutex::new(HashMap::new()))
}

/// The shell to start there, from what an earlier connection found. A computer not tried yet is taken for Unix,
/// which is what almost all of them are.
fn shell_for(target: &Target) -> Shell {
    shells().lock().unwrap().get(target).cloned().unwrap_or(Shell::Posix)
}

fn remember_shell(target: &Target, shell: Shell) {
    shells().lock().unwrap().insert(target.clone(), shell);
}

/// Asked of a computer that refused `exec /bin/sh`: whether it runs Windows, and where its Git Bash is.
///
/// Asked only after that failure, so a Unix computer never sees this command: it costs no second connection and
/// leaves nothing behind. The wording of the failure is no help here — `cmd.exe` translates its complaints, and a
/// Chinese Windows says `'exec' 不是内部或外部命令`, which no match on English could catch. What is asked instead
/// is something only `cmd.exe` can answer: `%OS%` is expanded by it and by nothing else, so `PROBE_%OS%` comes back
/// as `PROBE_Windows_NT` there alone. The same line goes on to print where the Git Bash is, so one connection
/// answers both: the usual installs, then the one worked out from where `git` is on the PATH (a Git on another
/// drive), whose `…\cmd\git.exe` sits two folders below the same install's `bin\bash.exe`.
///
/// Each `if` is in its own brackets: joined with `&`, an `if` that is false swallows what follows it. Nothing is
/// redirected: `2>nul` would leave a file called `nul` in a Unix home folder. (A PowerShell `sshd` cannot parse the
/// line at all, and prints nothing.)
const ASK_WINDOWS: &str = concat!(
    "echo PROBE_%OS%",
    " & (if exist \"%ProgramFiles%\\Git\\bin\\bash.exe\" echo BASH=%ProgramFiles%\\Git\\bin\\bash.exe)",
    " & (if exist \"%LOCALAPPDATA%\\Programs\\Git\\bin\\bash.exe\" echo BASH=%LOCALAPPDATA%\\Programs\\Git\\bin\\bash.exe)",
    " & for /f \"delims=\" %G in ('where git') do @if exist \"%~dpG..\\bin\\bash.exe\" echo BASH=%~dpG..\\bin\\bash.exe",
);

/// What a computer that refused `exec /bin/sh` answered to `ASK_WINDOWS`.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Answer {
    /// Not a Windows computer whose `sshd` runs `cmd.exe`: the failure stands as it was.
    NotWindows,
    /// Windows, with the first Git Bash found there, if any.
    Windows(Option<String>),
}

fn read_answer(said: &str) -> Answer {
    if !said.contains("PROBE_Windows_NT") {
        return Answer::NotWindows;
    }
    Answer::Windows(said.lines().filter_map(|line| line.strip_prefix("BASH=")).map(str::trim).find(|p| !p.is_empty()).map(without_dot_dot))
}

/// A path with its `..` taken out: `D:\Git\cmd\..\bin\bash.exe` is `D:\Git\bin\bash.exe`.
///
/// The PATH route finds the shell as `…\cmd\..\bin\bash.exe`, which `cmd.exe` and `if exist` both take, but which
/// is worth tidying before it is handed to ssh as a command: what ssh passes on is read once more by `cmd.exe`, and
/// the shortest path is the one least likely to be misread there.
fn without_dot_dot(path: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for part in path.split(['\\', '/']) {
        match part {
            // `..` undoes the folder before it; at the start there is nothing to undo.
            ".." => {
                parts.pop();
            }
            "" if parts.is_empty() => parts.push(part),
            "" => {}
            other => parts.push(other),
        }
    }
    parts.join("\\")
}

/// Runs `command` there with no shell named, and returns what it printed. None when ssh could not be started.
fn ask(target: &Target, command: &str) -> Option<String> {
    let mut args = ssh_arguments(target);
    args.push(command.to_string());
    let mut process = Command::new(program());
    process.args(&args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    crate::git::hide_console(&mut process);
    let child = process.spawn().ok()?;
    let output = child.wait_with_output().ok()?;
    Some(String::from_utf8_lossy(&output.stdout).to_string())
}

/// The most connections one computer gets: commands run side by side up to this many.
pub const MAX_SESSIONS: usize = 3;

/// Sent first on every connection: git's settings, a folder of its own for the outputs (gone with the connection),
/// the PATH an interactive login shell has there (where git hooks find node and the like; given up after a few
/// seconds), and the helpers the commands use.
///
/// Not on a Windows computer's Git Bash (`$OSTYPE` msys or cygwin): there the PATH it starts with is Windows' own,
/// which already has what git hooks run, and asking the login shell runs `~/.bashrc` for every connection. One whose
/// `~/.bashrc` starts a program (Angular's `ng completion script`) had a node process of about 100 MB started each
/// time (#97). On Unix the probe stays as it was: `-i` is what reads the `~/.bashrc` or `~/.zshrc` that a version
/// manager such as nvm adds itself to, and `--noprofile` would skip `~/.profile` too.
pub const PRELUDE: &str = r#"unset CDPATH
export LC_ALL=C GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat
__dc_d=$(mktemp -d "${TMPDIR:-/tmp}/diffcode.XXXXXX" 2>/dev/null || mktemp -d) || exit 97
trap 'rm -rf "$__dc_d"' EXIT
trap 'exit 1' HUP INT TERM PIPE
case ${OSTYPE-} in
  msys*|cygwin*) ;;
  *) ( "${SHELL:-/bin/sh}" -ilc 'printenv PATH' </dev/null >"$__dc_d/p" 2>/dev/null & __dc_k=$!; ( sleep 6; kill $__dc_k ) >/dev/null 2>&1 & wait $__dc_k ) >/dev/null 2>&1
     __dc_p=$(tail -n 1 "$__dc_d/p" 2>/dev/null)
     case $__dc_p in */*) PATH=$__dc_p; export PATH;; esac;;
esac
if [ "$(printf eA== | base64 -d 2>/dev/null)" = x ]; then __dc_b='base64 -d'; else __dc_b='base64 -D'; fi
if stat -c %Y / >/dev/null 2>&1; then __dc_m='stat -c %Y'; else __dc_m='stat -f %m'; fi
__dc_end() { __dc_s=$?; printf '\n@@DC %s %s %s\n' "$__dc_s" "$(wc -c <"$__dc_d/o" | tr -d ' ')" "$(wc -c <"$__dc_d/e" | tr -d ' ')"; cat "$__dc_d/o" "$__dc_d/e"; }
printf '\n@@DC-READY\n'
"#;

/// One request: `command` (a shell command line) with `input` on its standard input, both outputs kept apart.
pub fn request(command: &str, input: Option<&[u8]>) -> String {
    // `PAD` opens every request, not just the first, and before its input: on Windows the shell there loses the first
    // two characters of each piece of input it is handed, so what is lost is a comment rather than the start of a
    // command. A Unix shell runs the comment and loses nothing.
    let mut text = PAD.to_string();
    let mut source = "/dev/null";
    if let Some(input) = input {
        text.push_str("$__dc_b >\"$__dc_d/i\" <<'@@DC-INPUT'\n");
        text.push_str(&base64_lines(input));
        text.push_str("@@DC-INPUT\n");
        source = "\"$__dc_d/i\"";
    }
    // A subshell, not braces: several commands end in `exit` (adding a repository, the undo folder), which in a
    // subshell only sets the status but in braces would end the shell and with it the connection. A bracket left
    // open at the end of a line is read on into the next, so the two lines need not arrive together.
    text.push_str(&format!("( {command}\n) <{source} >\"$__dc_d/o\" 2>\"$__dc_d/e\"; __dc_end\n"));
    text
}

/// Base64 in lines of 76, each ending in a newline.
fn base64_lines(data: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len() / 3 * 4 + data.len() / 57 + 8);
    for line in data.chunks(57) {
        for chunk in line.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
            out.push(ALPHABET[(n >> 18) as usize & 63] as char);
            out.push(ALPHABET[(n >> 12) as usize & 63] as char);
            out.push(if chunk.len() > 1 { ALPHABET[(n >> 6) as usize & 63] as char } else { '=' });
            out.push(if chunk.len() > 2 { ALPHABET[n as usize & 63] as char } else { '=' });
        }
        out.push('\n');
    }
    out
}

/// A connection unused this long is not used again: it may have died with the network while the computer slept.
const STALE_AFTER: Duration = Duration::from_secs(60);

/// One ssh process and the shell it runs there. Used by one command at a time.
struct Session {
    target: Target,
    child: Child,
    stdin: ChildStdin,
    stdout: ChildStdout,
    pending: Vec<u8>,
    errors: Arc<Mutex<Vec<u8>>>,
    alive: bool,
    /// By the wall clock, which counts the time the computer slept.
    last_used: std::time::SystemTime,
}

impl Session {
    /// Starts ssh and waits until the shell there is ready, up to `timeout`.
    ///
    /// The shell an earlier connection found is used. A computer not tried yet is asked for `exec /bin/sh` first,
    /// which every Unix computer answers; when that fails and what ssh printed says the computer runs Windows, the
    /// Git Bash it has is looked for, and a Windows computer is never given a shell to talk to: it runs every piece
    /// of work as a complete script instead (see `run_all`). Unix computers therefore pay nothing for this: one
    /// connection, and no command of ours run in their shell.
    fn connect(target: &Target, timeout: Duration) -> Result<Attached, Error> {
        let shell = shell_for(target);
        if let Shell::Windows(bash) = shell {
            return Ok(Attached::Scripts(bash));
        }
        let result = Self::start(target, &shell, timeout);
        // Only the first attempt on a computer is worth a second look, and only when it failed for the Windows
        // reason: a refused login or an unreachable host says nothing about the shell there.
        let Err(error) = result else { return result.map(Attached::Session) };
        if error.kind != Kind::Remote {
            return Err(error);
        }
        // What refused it: a Windows computer, and where its Git Bash is — or none, which is worth saying plainly.
        // Neither answer is kept, so Git installed there afterwards is found at the next try.
        let bash = match ask(target, ASK_WINDOWS).map(|said| read_answer(&said)) {
            Some(Answer::Windows(Some(bash))) => bash,
            Some(Answer::Windows(None)) => {
                let detail = l(
                    "This computer runs Windows, but no Git Bash was found there. Install Git for Windows first.",
                    "这台电脑是 Windows，但没有找到 Git Bash，请先安装 Git for Windows。",
                )
                .to_string();
                return Err(Error { kind: Kind::Remote, target: target.clone(), detail });
            }
            Some(Answer::NotWindows) | None => return Err(error),
        };
        // A Windows computer runs one complete script per piece of work (see `run_all`); the first refresh's script
        // itself shows whether its Git Bash starts, so no extra connection is spent on a look.
        remember_shell(target, Shell::Windows(bash.clone()));
        Ok(Attached::Scripts(bash))
    }

    /// One attempt: starts ssh with `shell`, and waits until that shell is ready.
    fn start(target: &Target, shell: &Shell, timeout: Duration) -> Result<Session, Error> {
        let (program, args) = launch(target, shell);
        let mut command = Command::new(&program);
        command.args(&args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        crate::git::hide_console(&mut command);
        let mut child = command.spawn().map_err(|e| {
            let program = program.display();
            Error { kind: Kind::Network, target: target.clone(), detail: lf!("Could not run ssh ({program}): {e}", "无法运行 ssh（{program}）：{e}") }
        })?;
        let errors = Arc::new(Mutex::new(Vec::new()));
        if let Some(mut stderr) = child.stderr.take() {
            let sink = errors.clone();
            std::thread::spawn(move || {
                let mut buf = [0u8; 4096];
                while let Ok(n) = stderr.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                    let mut tail = sink.lock().unwrap();
                    tail.extend_from_slice(&buf[..n]);
                    if tail.len() > 8192 {
                        let cut = tail.len() - 4096;
                        tail.drain(..cut);
                    }
                }
            });
        }
        let stdin = child.stdin.take().expect("piped stdin");
        let stdout = child.stdout.take().expect("piped stdout");
        let mut session = Session {
            target: target.clone(),
            child,
            stdin,
            stdout,
            pending: Vec::new(),
            errors,
            alive: true,
            last_used: std::time::SystemTime::now(),
        };
        // A login that never finishes (a prompt nobody sees, a shell profile that hangs) is given up.
        let (done, watched) = std::sync::mpsc::channel::<()>();
        let pid = session.child.id();
        let timed_out = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let gave_up = timed_out.clone();
        std::thread::spawn(move || {
            if let Err(std::sync::mpsc::RecvTimeoutError::Timeout) = watched.recv_timeout(timeout) {
                gave_up.store(true, std::sync::atomic::Ordering::SeqCst);
                crate::git::terminate(pid);
            }
        });
        // `PAD` first: on Windows the shell there loses the first two characters of the first line it reads.
        // A Unix shell runs the comment and loses nothing, so both take the same opening.
        let ready = session.send(PAD).and_then(|_| session.send(PRELUDE)).and_then(|_| loop {
            if session.read_line()? == "@@DC-READY" {
                break Ok(());
            }
        });
        let _ = done.send(());
        match ready {
            Ok(()) => Ok(session),
            Err(_) => {
                session.alive = false;
                let status = session.child.wait().ok().and_then(|s| s.code());
                // Its last words come a moment after the pipe closes.
                std::thread::sleep(Duration::from_millis(50));
                let said = String::from_utf8_lossy(&session.errors.lock().unwrap()).trim().to_string();
                if timed_out.load(std::sync::atomic::Ordering::SeqCst) {
                    return Err(Error {
                        kind: Kind::Network,
                        target: target.clone(),
                        detail: format!("{} {said}", l("The login did not finish.", "登录没有完成。")),
                    });
                }
                // ssh's own failures (no connection, a refused login, an unknown host) end it with 255; any other
                // status is the shell's there.
                if status != Some(255) {
                    let detail = if said.is_empty() { l("The shell there did not start.", "那里的 shell 没有启动。") } else { said };
                    return Err(Error { kind: Kind::Remote, target: target.clone(), detail });
                }
                let said = if said.is_empty() { l("The connection closed.", "连接已断开。") } else { said };
                Err(Error::classify(&said, target))
            }
        }
    }

    /// Worth using for the next command: ssh is still running, and the connection was used lately.
    fn is_fresh(&mut self) -> bool {
        let recent = self.last_used.elapsed().is_ok_and(|idle| idle < STALE_AFTER);
        self.alive && recent && matches!(self.child.try_wait(), Ok(None))
    }

    fn send(&mut self, text: &str) -> std::io::Result<()> {
        self.stdin.write_all(text.as_bytes())?;
        self.stdin.flush()
    }

    fn fill(&mut self) -> std::io::Result<()> {
        let mut buf = [0u8; 65536];
        loop {
            match self.stdout.read(&mut buf) {
                Ok(0) => return Err(std::io::ErrorKind::UnexpectedEof.into()),
                Ok(n) => {
                    self.pending.extend_from_slice(&buf[..n]);
                    return Ok(());
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
    }

    fn read_line(&mut self) -> std::io::Result<String> {
        loop {
            if let Some(newline) = self.pending.iter().position(|b| *b == b'\n') {
                let line: Vec<u8> = self.pending.drain(..=newline).collect();
                return Ok(String::from_utf8_lossy(&line[..line.len() - 1]).trim_end_matches('\r').to_string());
            }
            self.fill()?;
        }
    }

    fn read_exact(&mut self, count: usize) -> std::io::Result<Vec<u8>> {
        while self.pending.len() < count {
            self.fill()?;
        }
        Ok(self.pending.drain(..count).collect())
    }

    /// Sends one request and reads its reply.
    fn execute(&mut self, request: &str) -> Result<Reply, Error> {
        let result = (|| -> std::io::Result<Option<Reply>> {
            self.send(request)?;
            let mut line = self.read_line()?;
            while !line.starts_with("@@DC ") {
                line = self.read_line()?;
            }
            let fields: Vec<&str> = line.split(' ').collect();
            let parsed = (fields.len() == 4)
                .then(|| Some((fields[1].parse::<i32>().ok()?, fields[2].parse::<usize>().ok()?, fields[3].parse::<usize>().ok()?)))
                .flatten();
            let Some((status, out, err)) = parsed else { return Ok(None) };
            let output = self.read_exact(out)?;
            let error = self.read_exact(err)?;
            Ok(Some(Reply { status, output, error }))
        })();
        self.last_used = std::time::SystemTime::now();
        match result {
            Ok(Some(reply)) => Ok(reply),
            Ok(None) => {
                self.close();
                Err(Error { kind: Kind::Remote, target: self.target.clone(), detail: l("Unexpected reply.", "无法理解的回复。") })
            }
            Err(_) => {
                self.close();
                let said = String::from_utf8_lossy(&self.errors.lock().unwrap()).trim().to_string();
                let said = if said.is_empty() { l("The connection closed.", "连接已断开。") } else { said };
                Err(Error::classify(&said, &self.target))
            }
        }
    }

    fn close(&mut self) {
        if !self.alive {
            return;
        }
        self.alive = false;
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.close();
    }
}

// MARK: - The connections to one computer

#[derive(Default)]
struct PoolState {
    idle: Vec<Session>,
    /// Connections open or being opened.
    count: usize,
    connecting: bool,
    /// The last time a connection could not be made, and why: commands fail at once with it for a while, so a refresh
    /// every few seconds does not knock on the server's door again and again.
    failure: Option<(Error, Instant)>,
}

struct Connection {
    target: Target,
    state: Mutex<PoolState>,
    changed: Condvar,
}

fn registry() -> &'static Mutex<HashMap<Target, Arc<Connection>>> {
    static REGISTRY: OnceLock<Mutex<HashMap<Target, Arc<Connection>>>> = OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

fn connection(target: &Target) -> Arc<Connection> {
    registry()
        .lock()
        .unwrap()
        .entry(target.clone())
        .or_insert_with(|| Arc::new(Connection { target: target.clone(), state: Mutex::default(), changed: Condvar::new() }))
        .clone()
}

/// How long a failure stands before the next command tries again by itself. A refused login waits for the person.
fn pause_after(error: &Error) -> Option<Duration> {
    match error.kind {
        Kind::Authentication | Kind::HostKey => None,
        Kind::Network | Kind::Remote => Some(Duration::from_secs(20)),
    }
}

impl Connection {
    fn acquire(&self) -> Result<Attached, Error> {
        // Closed once the lock is let go.
        let mut stale = Vec::new();
        let mut state = self.state.lock().unwrap();
        loop {
            // The one used last first: the others are left to go stale when fewer are needed.
            while let Some(mut session) = state.idle.pop() {
                if session.is_fresh() {
                    return Ok(Attached::Session(session));
                }
                state.count -= 1;
                stale.push(session);
            }
            if let Some((error, at)) = &state.failure {
                if pause_after(error).is_none_or(|pause| at.elapsed() < pause) {
                    return Err(error.clone());
                }
            }
            if state.count < MAX_SESSIONS && !state.connecting {
                state.count += 1;
                state.connecting = true;
                drop(state);
                let result = Session::connect(&self.target, Duration::from_secs(45));
                state = self.state.lock().unwrap();
                state.connecting = false;
                match result {
                    Ok(Attached::Session(session)) => {
                        state.failure = None;
                        self.changed.notify_all();
                        return Ok(Attached::Session(session));
                    }
                    Ok(Attached::Scripts(bash)) => {
                        // No session is kept there: the slot stays counted until the script has run (see release_script).
                        state.failure = None;
                        self.changed.notify_all();
                        return Ok(Attached::Scripts(bash));
                    }
                    Err(error) => {
                        state.count -= 1;
                        state.failure = Some((error.clone(), Instant::now()));
                        self.changed.notify_all();
                        return Err(error);
                    }
                }
            }
            state = self.changed.wait(state).unwrap();
        }
    }

    fn release(&self, session: Session) {
        let mut state = self.state.lock().unwrap();
        if session.alive {
            state.idle.push(session);
        } else {
            state.count -= 1;
        }
        self.changed.notify_one();
    }

    /// Lets go of the slot a Windows script held in the pool. `error`: the failure the script ended with, kept so the
    /// next looks at this computer wait a little instead of knocking on its door again and again.
    fn release_script(&self, error: Option<Error>) {
        let mut state = self.state.lock().unwrap();
        state.count -= 1;
        if let Some(error) = error {
            state.failure = Some((error, Instant::now()));
        }
        self.changed.notify_all();
    }

    fn run(&self, command: &str, input: Option<&[u8]>, cancel: Option<&crate::git::CancelToken>) -> Result<Reply, Error> {
        match self.acquire()? {
            Attached::Session(mut session) => {
                let reply = session.execute(&request(command, input));
                self.release(session);
                reply
            }
            Attached::Scripts(bash) => {
                let reply = run_windows(&self.target, &bash, command, input, cancel);
                // A cancelled command is not a failure of the computer: the next one goes ahead at once.
                let failed = reply.as_ref().err().filter(|_| !cancel.is_some_and(crate::git::CancelToken::is_cancelled)).cloned();
                self.release_script(failed);
                reply
            }
        }
    }

    fn run_all(&self, commands: &[String], cancel: Option<&crate::git::CancelToken>) -> Result<Vec<Reply>, Error> {
        let bash = match self.acquire()? {
            Attached::Scripts(bash) => bash,
            Attached::Session(session) => {
                self.release(session);
                return Err(Error { kind: Kind::Remote, target: self.target.clone(), detail: l("This computer does not run scripts.", "这台电脑不按脚本执行。").to_string() });
            }
        };
        let mut script = String::from(PRELUDE);
        for command in commands {
            script.push_str(&request(command, None));
        }
        let result = execute_windows(&self.target, &bash, &script, cancel).and_then(|data| batch_replies(&self.target, &data, commands.len()));
        let failed = result.as_ref().err().filter(|_| !cancel.is_some_and(crate::git::CancelToken::is_cancelled)).cloned();
        self.release_script(failed);
        result
    }
}

/// What a computer was found to need: a shell that stays open (Unix), or a complete script per piece of work
/// (Windows, where no shell of ours is ever left reading commands from a pipe).
enum Attached {
    Session(Session),
    Scripts(String),
}

/// Runs `command` on the computer, in the shell of one of its connections. Blocks, after the writes asked before it.
pub fn run(target: &Target, command: &str, input: Option<&[u8]>) -> Result<Reply, Error> {
    if !WRITING.get() {
        wait_for_writes(target);
    }
    connection(target).run(command, input, None)
}

// MARK: Writes in order

/// Writes to the files of another computer, in the order they were asked for (#13). A request asked after a write
/// waits for it, whichever connection either goes through: typing is saved without holding up the window, and still
/// a commit, a checkout or a read asked next sees what was written. Writes are numbered as they are asked for; `done`
/// is the last of an unbroken run of finished ones.
#[derive(Default)]
struct Order {
    asked: u64,
    done: u64,
    finished: std::collections::BTreeSet<u64>,
}

fn order() -> &'static (Mutex<HashMap<Target, Order>>, Condvar) {
    static ORDER: OnceLock<(Mutex<HashMap<Target, Order>>, Condvar)> = OnceLock::new();
    ORDER.get_or_init(|| (Mutex::new(HashMap::new()), Condvar::new()))
}

thread_local! {
    /// Set while a write runs on this thread: its own requests go ahead.
    static WRITING: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// A write asked for: whatever is asked of the computer from now on waits for it. Finished when it has run, or when it
/// is dropped without running.
pub struct WriteTurn {
    target: Target,
    number: u64,
}

/// Asks for a write now (on the thread the asking happens on, so that nothing asked next can slip ahead of it).
pub fn ask_write(target: &Target) -> WriteTurn {
    let mut map = order().0.lock().unwrap();
    let entry = map.entry(target.clone()).or_default();
    entry.asked += 1;
    WriteTurn { target: target.clone(), number: entry.asked }
}

impl WriteTurn {
    /// Runs `body` once the writes asked before this one are done. Blocks.
    pub fn run<T>(self, body: impl FnOnce() -> T) -> T {
        {
            let (lock, changed) = order();
            let mut map = lock.lock().unwrap();
            while map.get(&self.target).map_or(0, |o| o.done) + 1 < self.number {
                map = changed.wait(map).unwrap();
            }
        }
        WRITING.set(true);
        let result = body();
        WRITING.set(false);
        result
    }
}

impl Drop for WriteTurn {
    fn drop(&mut self) {
        let (lock, changed) = order();
        let mut map = lock.lock().unwrap();
        let entry = map.entry(self.target.clone()).or_default();
        entry.finished.insert(self.number);
        while entry.finished.remove(&(entry.done + 1)) {
            entry.done += 1;
        }
        changed.notify_all();
    }
}

/// Waits for the writes asked so far on `target`.
fn wait_for_writes(target: &Target) {
    let (lock, changed) = order();
    let mut map = lock.lock().unwrap();
    let wanted = map.get(target).map_or(0, |o| o.asked);
    while map.get(target).map_or(0, |o| o.done) < wanted {
        map = changed.wait(map).unwrap();
    }
}

/// The repositories in a plain folder there, `max_depth` levels down — what `git::nested_repositories` does on this
/// computer, asked of the shell there because the disk is not here.
///
/// One command walks the folders and prints the ones holding a `.git`, as the local walk does: a `.git` folder, or a
/// file naming one elsewhere. Folders whose name starts with `.` are skipped, as there, so nothing is looked for
/// inside `.cache` and the like.
pub fn nested_repositories(at: &Location, max_depth: usize) -> Vec<PathBuf> {
    let script = format!(
        concat!(
            "cd -- {} || exit 1\n",
            "find . -maxdepth {} -name .git -prune -print 2>/dev/null",
        ),
        quote(&at.path),
        max_depth + 1,
    );
    let Ok(reply) = run(&at.target, &script, None) else { return Vec::new() };
    if reply.status != 0 {
        return Vec::new();
    }
    repositories_found(at, &reply.output_text())
}

/// The repositories `find` printed in `at` (`./business/.git` names `business`), as folders there.
fn repositories_found(at: &Location, said: &str) -> Vec<PathBuf> {
    let mut found: Vec<PathBuf> = said
        .lines()
        // `./business/.git` names the repository `./business`.
        .filter_map(|line| line.trim().strip_suffix("/.git"))
        .map(|folder| folder.trim_start_matches("./"))
        // A folder whose name starts with `.` is skipped, as the walk here skips it.
        .filter(|folder| !folder.is_empty() && !folder.split('/').any(|part| part.starts_with('.')))
        .map(|folder| format!("{}/{}", at.path.trim_end_matches('/'), folder))
        .map(|path| at.sibling(&path))
        .collect();
    found.sort();
    found.truncate(crate::git::DISCOVERY_LIMIT);
    found
}

/// The shell line for `git <args>` in `directory` there, with `env` added to git's own, as `git` and a batch send it.
pub fn git_line(directory: &str, args: &[String], env: &[(String, String)]) -> String {
    let mut line = format!("cd -- {} && ", quote(directory));
    let mut env: Vec<&(String, String)> = env.iter().collect();
    env.sort();
    for (key, value) in env {
        if !key.is_empty() && key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
            line.push_str(&format!("{key}={} ", quote(value)));
        }
    }
    line.push_str("git");
    for arg in args {
        line.push(' ');
        line.push_str(&quote(arg));
    }
    line
}

/// `git <args>` in `directory` there, with `env` added to git's own. Blocks.
pub fn git(target: &Target, directory: &str, args: &[String], env: &[(String, String)], input: Option<&[u8]>, cancel: Option<&crate::git::CancelToken>) -> Result<Reply, Error> {
    if !WRITING.get() {
        wait_for_writes(target);
    }
    let reply = connection(target).run(&git_line(directory, args, env), input, cancel)?;
    if reply.status == 127 && reply.error_text().contains("git") {
        return Err(Error {
            kind: Kind::Remote,
            target: target.clone(),
            detail: l("git is not installed there, or not on the PATH.", "那里没有安装 git，或者它不在 PATH 里。"),
        });
    }
    Ok(reply)
}

/// Forgets that a computer could not be reached, so the next command tries again now (the person asked).
pub fn retry(target: &Target) {
    connection(target).state.lock().unwrap().failure = None;
}

/// Drops every idle connection, so the next command starts afresh (after the computer slept, say).
pub fn drop_all() {
    let all: Vec<Arc<Connection>> = registry().lock().unwrap().values().cloned().collect();
    for connection in all {
        let idle = {
            let mut state = connection.state.lock().unwrap();
            let idle = std::mem::take(&mut state.idle);
            state.count -= idle.len();
            idle
        };
        drop(idle);
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    #[cfg(unix)]
    use std::sync::atomic::{AtomicBool, Ordering};

    /// While set, a computer whose name starts with "refused" refuses the login.
    #[cfg(unix)]
    static REFUSE: AtomicBool = AtomicBool::new(false);

    /// A local shell in the place of ssh for the computers the tests make up (`…stand-in…`), for every test of the
    /// crate that talks to "another computer" (one launcher for all of them, since tests run side by side). Any other
    /// computer is left to ssh.
    #[cfg(unix)]
    pub(crate) fn stand_in() {
        set_launcher(Some(Arc::new(|target: &Target| {
            if !target.host.contains("stand-in") {
                return None;
            }
            let script = if target.host.starts_with("refused") && REFUSE.load(Ordering::SeqCst) {
                "echo 'me@host: Permission denied (publickey).' >&2; exit 255"
            } else {
                "exec /bin/sh"
            };
            Some((PathBuf::from("/bin/sh"), vec!["-c".to_string(), script.to_string()]))
        })));
    }

    // MARK: One script, many answers

    #[test]
    fn the_frames_of_a_script_come_back_in_order_and_apart() {
        // Three answers, the way `run_all` asks for them: a status and two lengths each, then the bytes themselves.
        let mut data = Vec::new();
        let out0: &[u8] = b"one\n";
        let out1: &[u8] = "\u{4e2d}\u{6587}".as_bytes();
        let out2: &[u8] = b"";
        let err0: &[u8] = b"";
        let err1: &[u8] = b"bad\n";
        let err2: &[u8] = b"no\n";
        for (status, out, err) in [(0i32, out0, err0), (7, out1, err1), (3, out2, err2)] {
            data.extend_from_slice(format!("\n@@DC {status} {} {}\n", out.len(), err.len()).as_bytes());
            data.extend_from_slice(out);
            data.extend_from_slice(err);
        }
        let replies = frames(&data);
        assert_eq!(replies.len(), 3);
        // Each keeps its own status, its own output and its own errors.
        assert_eq!(replies[0].status, 0);
        assert_eq!(replies[0].output_text(), "one\n");
        assert_eq!(replies[0].error_text(), "");
        assert_eq!(replies[1].status, 7);
        assert_eq!(replies[1].output_text(), "\u{4e2d}\u{6587}");
        assert_eq!(replies[1].error_text(), "bad");
        assert_eq!(replies[2].status, 3);
        assert!(replies[2].output.is_empty());
        assert_eq!(replies[2].error_text(), "no");
    }

    #[test]
    fn a_frame_that_never_finished_is_left_out_rather_than_guessed() {
        // The last answer was cut off on the way: what arrived of it is not a reply, and the ones before it stand.
        let mut data = b"\n@@DC 0 3 0\nabc".to_vec();
        data.extend_from_slice(b"\n@@DC 0 10 0\nonly-fi");
        let replies = frames(&data);
        assert_eq!(replies.len(), 1);
        assert_eq!(replies[0].output_text(), "abc");
        // A header that says nothing usable is stepped over, so a later frame still comes through.
        let mut odd = b"\n@@DC not a frame\n".to_vec();
        odd.extend_from_slice(b"\n@@DC 0 2 0\nok");
        let replies = frames(&odd);
        assert_eq!(replies.len(), 1);
        assert_eq!(replies[0].output_text(), "ok");
    }

    #[test]
    fn a_frame_is_only_where_a_line_starts() {
        // File contents may hold the same text; only a line of its own is a frame.
        // The frame says its body is 18 bytes: `file says @@DC 0 0`. The rest of the line belongs to the file, and the
        // line after it is where the next frame would start.
        let data = b"\n@@DC 0 18 0\nfile says @@DC 0 0 0\n";
        let replies = frames(data);
        assert_eq!(replies.len(), 1);
        assert_eq!(replies[0].output_text(), "file says @@DC 0 0");
    }

    #[test]
    fn a_batch_answers_every_command_it_was_given_or_none() {
        // The answers are matched to the commands by their number: one short and the whole batch is unusable, which
        // is said plainly rather than by handing one command another command's answer.
        let commands: Vec<String> = (0..3).map(|i| format!("echo {i}")).collect();
        let mut data = String::new();
        for i in 0..2 {
            data.push_str(&format!("\n@@DC 0 2 0\n{i}\n"));
        }
        let replies = frames(data.as_bytes());
        assert_eq!(replies.len(), 2);
        assert_ne!(replies.len(), commands.len());
        assert!(unexpected_reply().contains("lost"));
        // The same check run_all applies to a whole script: the count must match the commands asked for.
        let target = Target::parse("me@server").unwrap();
        assert!(batch_replies(&target, data.as_bytes(), 3).is_err());
        let one = b"\n@@DC 0 2 0\nhi";
        assert_eq!(batch_replies(&target, one, 1).unwrap().len(), 1);
        assert!(batch_replies(&target, one, 2).is_err());
    }

    #[test]
    fn a_cancelled_windows_command_starts_no_ssh() {
        // A command cancelled before it begins must not start a connection (nor leave a temp folder behind).
        let target = Target::parse("me@server").unwrap();
        let token = crate::git::CancelToken::new();
        token.cancel();
        let error = execute_windows(&target, "C:\\Program Files\\Git\\bin\\bash.exe", "echo hi", Some(&token)).unwrap_err();
        assert_eq!(error.kind, Kind::Network);
        assert!(error.detail.contains("Cancelled") || error.detail.contains("已取消"), "{}", error.detail);
    }

    #[test]
    fn a_windows_script_is_one_ssh_with_the_script_as_a_file() {
        // The command a Windows computer runs is a bash script file, never `bash -s`, and a whole script is sent in
        // one ssh: nothing is left reading commands from a pipe.
        let cmd = windows_script_command("C:\\Program Files\\Git\\bin\\bash.exe", "/tmp/diffcode-9-1.sh");
        assert!(!cmd.contains(" -s"));
        assert!(cmd.contains("base64 -d > /tmp/diffcode-9-1.sh"));
    }

    #[test]
    fn targets_are_read_as_ssh_takes_them() {
        let t = |user: Option<&str>, host: &str, port: Option<u16>| Target { user: user.map(str::to_string), host: host.into(), port };
        assert_eq!(Target::parse("server"), Some(t(None, "server", None)));
        assert_eq!(Target::parse(" me@build-01.example.com "), Some(t(Some("me"), "build-01.example.com", None)));
        assert_eq!(Target::parse("me@server:2222"), Some(t(Some("me"), "server", Some(2222))));
        assert_eq!(Target::parse("ssh://my_box:22/"), Some(t(None, "my_box", Some(22))));
        for bad in ["-oProxyCommand=x", "me@-x", "server:0", "two words", ""] {
            assert_eq!(Target::parse(bad), None, "{bad}");
        }
        assert_eq!(t(Some("me"), "server", Some(2222)).arguments(), ["-p", "2222", "me@server"]);
    }

    #[test]
    fn a_folder_there_is_kept_as_a_path_and_read_back() {
        let at = Location { target: Target::parse("me@server:2222").unwrap(), path: "/srv/my app".into() };
        let path = at.to_path();
        assert_eq!(path, PathBuf::from("ssh://me@server:2222/srv/my app"));
        assert_eq!(location(&path), Some(at.clone()));
        // Joined as any path is, with a backslash on Windows: still the same folder there.
        assert_eq!(location(&path.join("src").join("a b.txt")).unwrap().path, "/srv/my app/src/a b.txt");
        assert_eq!(location(Path::new("ssh:\\me@server:2222\\srv\\my app")).unwrap(), at);
        assert_eq!(at.display(), "ssh://me@server:2222/srv/my app");
        assert_eq!(display(&Location { target: Target::parse("server").unwrap(), path: "/srv/app".into() }.to_path()), "server:/srv/app");
        assert_eq!(location(Path::new("/srv/app")), None);
        assert_eq!(location(Path::new("sshfs/app")), None);
        assert_eq!(at.sibling("/srv/other").to_string_lossy(), "ssh://me@server:2222/srv/other");
    }

    #[test]
    fn what_the_user_types_names_a_computer_and_a_folder() {
        let typed = Typed::parse("me@server:/srv/app/").unwrap();
        assert_eq!((typed.target.label(), typed.path.as_str(), typed.from_home), ("me@server".into(), "/srv/app", false));
        let home = Typed::parse("server:~/code/app").unwrap();
        assert_eq!((home.path.as_str(), home.from_home, home.shell_word()), ("code/app", true, "\"$HOME\"/'code/app'".to_string()));
        assert_eq!(Typed::parse("server:").unwrap().shell_word(), "\"$HOME\"");
        let port = Typed::parse("ssh://me@server:2222/srv/app").unwrap();
        assert_eq!((port.target.port, port.path.as_str()), (Some(2222), "/srv/app"));
        assert_eq!(Typed::parse("ssh://server/~/app").unwrap().label(), "server:~/app");
        let at = Typed::parse("me@server:/srv/node_modules/@types").unwrap();
        assert_eq!((at.target.label(), at.path.as_str()), ("me@server".into(), "/srv/node_modules/@types"));
        assert_eq!(Typed::parse("server"), None);
        assert_eq!(Typed::parse("server:~other/app"), None);
    }

    #[test]
    fn a_windows_computer_names_its_folders_with_a_drive_letter() {
        // `me@server:E:/work/app` is absolute there, not a folder in the home one.
        let drive = Typed::parse("home:E:/work/app").unwrap();
        assert_eq!((drive.target.label(), drive.path.as_str(), drive.from_home), ("home".into(), "E:/work/app", false));
        assert_eq!(drive.shell_word(), "'E:/work/app'");
        // The folder is kept and read back as the same one, so a project added now is found again at the next start.
        let at = Location { target: Target::parse("home").unwrap(), path: "E:/work/app".into() };
        assert_eq!(at.to_path(), PathBuf::from("ssh://home/E:/work/app"));
        assert_eq!(location(&at.to_path()), Some(at.clone()));
        assert_eq!(at.display(), "home:E:/work/app");
        // Its files are named under it, as for a Unix folder.
        assert_eq!(location(&at.to_path().join("src").join("a.txt")).unwrap().path, "E:/work/app/src/a.txt");
        // A Unix path is untouched by any of it.
        let srv = Location { target: Target::parse("home").unwrap(), path: "/srv/app".into() };
        assert_eq!(srv.to_path(), PathBuf::from("ssh://home/srv/app"));
        assert_eq!(location(&srv.to_path()), Some(srv.clone()));
        // A Unix folder whose name starts like a drive letter keeps its slash: `a:` is a name there, not a drive.
        let named = Location { target: Target::parse("home").unwrap(), path: "/a:/b".into() };
        assert_eq!(named.to_path(), PathBuf::from("ssh://home/a:/b"));
        assert_eq!(location(&named.to_path()), Some(named.clone()));
        // The other ways to type one give the same folder, as git there writes it.
        for typed in ["home:e:\\work\\app\\", "home:E:\\work\\app", "ssh://home/E:/work/app", "ssh://home/e:/work/app/"] {
            let same = Typed::parse(typed).unwrap();
            assert_eq!((same.path.as_str(), same.from_home), ("E:/work/app", false), "{typed}");
        }
        // A lowercase drive is kept in capitals, so it reads back as the folder it was.
        let lower = Location { target: Target::parse("home").unwrap(), path: Typed::parse("home:d:/code").unwrap().path };
        assert_eq!(location(&lower.to_path()).unwrap().path, "D:/code");
        // A bare drive still is one.
        assert_eq!(Typed::parse("home:E:/").unwrap().path.as_str(), "E:/");
        // Not a drive: a single letter and no slash is a folder in the home one.
        assert!(Typed::parse("home:E").unwrap().from_home);
        // What `git rev-parse --show-toplevel` prints there is absolute too.
        assert!(is_absolute_there("E:/work/app"));
        assert!(is_absolute_there("E:\\work\\app"));
        assert!(is_absolute_there("/srv/app"));
        assert!(!is_absolute_there("E:"));
        assert!(!is_absolute_there("src/app"));
        assert!(!is_absolute_there(""));
    }

    /// Projects saved before Windows remotes worked are `ssh://host/srv/app`; they must read back unchanged.
    #[test]
    fn a_folder_saved_before_windows_remotes_still_reads_back_the_same() {
        for (saved, path, shown) in [
            ("ssh://me@server:2222/srv/app", "/srv/app", "ssh://me@server:2222/srv/app"),
            ("ssh://me@server:2222/home/me/code", "/home/me/code", "ssh://me@server:2222/home/me/code"),
            // Without a port the address is shown as scp writes it, as it always was.
            ("ssh://home/srv/my app", "/srv/my app", "home:/srv/my app"),
            // The root itself, and a folder whose name merely starts like a drive: a drive letter is a capital, so
            // a lowercase name is a folder and keeps its slash.
            ("ssh://home/srv", "/srv", "home:/srv"),
            ("ssh://home/a:/b", "/a:/b", "home:/a:/b"),
        ] {
            let at = location(Path::new(saved)).unwrap_or_else(|| panic!("{saved}"));
            assert_eq!(at.path, path, "{saved}");
            assert_eq!(at.to_path(), PathBuf::from(saved), "{saved}");
            assert_eq!(at.display(), shown, "{saved}");
        }
    }

    #[test]
    fn repositories_in_a_plain_folder_there_are_named_from_what_the_shell_prints() {
        // What `find . -maxdepth 2 -name .git -prune -print` prints in `E:/work`.
        let said = "./business/.git\n./business-infra/.git\n./business-server-java/.git\n";
        let at = Location { target: Target::parse("home").unwrap(), path: "E:/work".into() };
        // A folder whose name starts with `.` is not looked in, as on this computer.
        let said = format!("{said}./.cache/old/.git\n./sub/.hidden/.git\n");
        let found: Vec<String> = repositories_found(&at, &said).iter().map(|p| p.to_string_lossy().into_owned()).collect();
        assert_eq!(found, [
            "ssh://home/E:/work/business".to_string(),
            "ssh://home/E:/work/business-infra".to_string(),
            "ssh://home/E:/work/business-server-java".to_string(),
        ]);
        // Each reads back as the folder git there would name.
        for path in &found {
            let at = location(Path::new(path)).unwrap();
            assert!(at.path.starts_with("E:/work/"), "{path}");
        }
    }


    /// What `cmd.exe` prints for `ASK_WINDOWS` (with the space `echo` leaves before `&`, and Windows line ends), and
    /// what a computer that is not one prints.
    #[test]
    fn a_windows_computer_is_told_by_what_cmd_prints() {
        let usual = "PROBE_Windows_NT \r\nBASH=C:\\Program Files\\Git\\bin\\bash.exe\r\nBASH=C:\\Program Files\\Git\\cmd\\..\\bin\\bash.exe\r\n";
        assert_eq!(read_answer(usual), Answer::Windows(Some("C:\\Program Files\\Git\\bin\\bash.exe".into())));
        // A Git on another drive, found from the PATH.
        let elsewhere = "PROBE_Windows_NT \r\nBASH=E:\\Tools\\Git\\cmd\\..\\bin\\bash.exe\r\n";
        assert_eq!(read_answer(elsewhere), Answer::Windows(Some("E:\\Tools\\Git\\bin\\bash.exe".into())));
        assert_eq!(read_answer("PROBE_Windows_NT \r\n"), Answer::Windows(None));
        // A Unix shell leaves `%OS%` alone, and a PowerShell `sshd` prints nothing.
        for other in ["PROBE_%OS%\n", ""] {
            assert_eq!(read_answer(other), Answer::NotWindows, "{other:?}");
        }
        // Nothing in the question is redirected: `2>nul` makes a file called `nul` in a Unix home folder.
        assert!(!ASK_WINDOWS.contains('>'), "{ASK_WINDOWS}");
    }

    #[test]
    fn the_shell_there_is_started_the_way_that_shell_wants_it() {
        // A quoted path on its own is what `cmd.exe` takes. A complete script is run as a file, never `bash -s`
        // (a Git Bash reading commands from stdin under sshd busy-waits between them). No `&` in front: that is
        // PowerShell's way of calling one, and `cmd.exe` would not take it.
        let command = windows_script_command("C:\\Program Files\\Git\\bin\\bash.exe", "/tmp/diffcode-1-1.sh");
        assert!(command.starts_with("\"C:/Program Files/Git/bin/bash.exe\" -c \""), "{command}");
        assert!(command.contains("base64 -d > /tmp/diffcode-1-1.sh && /bin/bash /tmp/diffcode-1-1.sh"), "{command}");
        // The script is removed on every way out (normal end, or sshd signalling the shell when the connection goes).
        assert!(command.contains("trap 'rm -f /tmp/diffcode-1-1.sh' EXIT"), "{command}");
        assert!(!command.contains(" -s") && !command.contains("exec"), "{command}");
    }

    /// The subshell keeps a command's `exit` from ending the shell the whole conversation goes through.
    #[test]
    fn a_request_leaves_its_command_in_a_subshell() {
        let sent = request("cd -- '/srv/app' || exit 4", None);
        assert!(sent.starts_with(PAD), "{sent}");
        assert!(request("cat", Some(b"x")).starts_with(PAD), "the pad comes before the input too");
        // Opened with `( ` and closed by `)`, on its own line: what `exit` ends is that subshell.
        assert!(sent.contains("( cd -- '/srv/app' || exit 4\n)"), "{sent}");
        // Not braces, which would end the shell itself.
        assert!(!sent.contains("{ "), "{sent}");
    }

    /// A Windows computer's Git Bash keeps the PATH it starts with, so its `~/.bashrc` (where a program such as Angular's
    /// completion may start) is not run for every connection (#97); a Unix computer still gets its login shell's PATH.
    #[test]
    fn the_login_path_is_asked_for_except_on_git_bash() {
        assert!(PRELUDE.contains("case ${OSTYPE-} in\n  msys*|cygwin*) ;;\n  *) ( \"${SHELL:-/bin/sh}\" -ilc 'printenv PATH'"), "{PRELUDE}");
    }

    /// On Unix the PATH comes from the login shell's startup files, `~/.profile` and the interactive `~/.bashrc` both
    /// (where nvm and `~/.local/bin` are added), as the shell there would have it. Run through a real shell.
    #[cfg(unix)]
    #[test]
    fn a_unix_login_shell_gives_its_path() {
        use std::io::Write;
        let home = tempfile::tempdir().unwrap();
        std::fs::write(home.path().join(".bash_profile"), ". ~/.profile\n. ~/.bashrc\n").unwrap();
        std::fs::write(home.path().join(".profile"), "PATH=\"$HOME/.local/bin:$PATH\"\n").unwrap();
        std::fs::write(home.path().join(".bashrc"), "PATH=\"$HOME/nvm/bin:$PATH\"\n").unwrap();
        let mut shell = std::process::Command::new("/bin/sh")
            .arg("-s")
            .env_clear()
            .env("HOME", home.path())
            .env("PATH", "/usr/bin:/bin")
            .env("SHELL", "/bin/bash")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let mut input = shell.stdin.take().unwrap();
        input.write_all(PRELUDE.as_bytes()).unwrap();
        input.write_all(b"printf 'P=%s\\n' \"$PATH\"\nexit 0\n").unwrap();
        drop(input);
        let out = String::from_utf8(shell.wait_with_output().unwrap().stdout).unwrap();
        let path = out.lines().find_map(|line| line.strip_prefix("P=")).unwrap_or_default().to_string();
        let home = home.path().to_string_lossy().into_owned();
        assert!(path.contains(&format!("{home}/.local/bin")) && path.contains(&format!("{home}/nvm/bin")), "{out}");
    }

    #[test]
    fn base64_matches_the_standard() {
        assert_eq!(base64_lines(b""), "");
        assert_eq!(base64_lines(b"x"), "eA==\n");
        assert_eq!(base64_lines(b"hello!"), "aGVsbG8h\n");
        assert_eq!(base64_lines(&[0xFF, 0, 0x10, 0x80]), "/wAQgA==\n");
        assert_eq!(base64_lines(&[0u8; 58]).lines().map(str::len).collect::<Vec<_>>(), [76, 4]);
    }

    #[cfg(unix)]
    #[test]
    fn replies_come_back_byte_for_byte_with_status_errors_and_input() {
        stand_in();
        let target = Target::parse("test@stand-in-replies").unwrap();
        let binary = run(&target, "printf 'a\\000b\\n\\377'", None).unwrap();
        assert_eq!((binary.status, binary.output), (0, vec![b'a', 0, b'b', b'\n', 0xFF]));
        let failed = run(&target, "echo oops >&2; exit 3", None).unwrap();
        assert_eq!((failed.status, failed.error_text().as_str()), (3, "oops"));
        let tricky = run(&target, "printf '\\n@@DC 0 5 0\\nhello'", None).unwrap();
        assert_eq!(tricky.output_text(), "\n@@DC 0 5 0\nhello");
        let mut input: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
        input.extend_from_slice(b"@@DC-INPUT\n");
        assert_eq!(run(&target, "cat", Some(&input)).unwrap().output, input);
        let word = "it's \"quoted\"\nand $HOME `x`";
        assert_eq!(run(&target, &format!("printf '%s' {}", quote(word)), None).unwrap().output_text(), word);
        // Side by side, on a few connections.
        let handles: Vec<_> = (0..9)
            .map(|i| {
                let target = target.clone();
                std::thread::spawn(move || run(&target, &format!("sleep 0.1; echo {i}"), None).unwrap().output_text())
            })
            .collect();
        let mut got: Vec<String> = handles.into_iter().map(|h| h.join().unwrap().trim().to_string()).collect();
        got.sort();
        assert_eq!(got, (0..9).map(|i| i.to_string()).collect::<Vec<_>>());
        // The shell there ends, as when the network goes away: the next command connects again.
        let _ = run(&target, "kill -9 $$", None);
        assert_eq!(run(&target, "echo again", None).unwrap().output_text(), "again\n");
        // A connection that ended while nothing ran on it is not used: no command fails for it.
        let pid = run(&target, "echo $$", None).unwrap().output_text().trim().to_string();
        std::process::Command::new("kill").args(["-9", &pid]).status().unwrap();
        std::thread::sleep(Duration::from_millis(200));
        assert_eq!(run(&target, "echo fresh", None).unwrap().output_text(), "fresh\n");
        drop_all();
        assert_eq!(run(&target, "echo fine", None).unwrap().output_text(), "fine\n");
    }

    /// A repository "on another computer" (a folder here, reached through the stand-in): what DiffCode does with one.
    #[cfg(unix)]
    #[test]
    fn a_repository_there_works_like_one_here() {
        use crate::commit::{ChangeLine, PartialFile};
        use crate::git::ChangeKind;
        stand_in();
        let dir = tempfile::tempdir().unwrap();
        let local = dir.path().canonicalize().unwrap();
        let git = |args: &[&str]| crate::git::cmd(&local, args.iter().copied()).run_string().unwrap();
        git(&["init", "-q", "-b", "main"]);
        git(&["config", "user.email", "test@example.com"]);
        git(&["config", "user.name", "Test Author"]);
        git(&["config", "commit.gpgsign", "false"]);
        git(&["config", "core.autocrlf", "false"]);
        std::fs::create_dir_all(local.join("src")).unwrap();
        std::fs::write(local.join("src/a b.txt"), "one\ntwo\nthree\nfive\nsix\nseven\n").unwrap();
        git(&["add", "."]);
        git(&["commit", "-q", "-m", "first"]);
        std::fs::write(local.join("src/a b.txt"), "one\nTWO\nthree\nfive\nsix\nseven\neight\n").unwrap();
        std::fs::write(local.join("new.txt"), "x\ny\n").unwrap();

        let target = Target::parse("test@stand-in-git").unwrap();
        let root = Location { target, path: local.to_string_lossy().into_owned() }.to_path();
        // From a folder inside it: the repository's own address, and nothing looked for inside it.
        assert_eq!(crate::git::repository_root(&root.join("src")), Some(root.clone()));
        assert_eq!(crate::git::repositories_for(&root.join("src"), 3), vec![root.clone()]);
        let git_directory = crate::remote::git_directory(&root).unwrap();
        assert_eq!(location(&git_directory).unwrap().path, format!("{}/.git", local.display()));

        let status = crate::git::status(&root, Some(&git_directory)).unwrap();
        let change = |path: &str| status.changes.iter().find(|c| c.path == path).unwrap().clone();
        assert_eq!((change("src/a b.txt").additions, change("src/a b.txt").deletions), (Some(2), Some(1)));
        assert_eq!((change("new.txt").kind, change("new.txt").additions), (ChangeKind::Untracked, Some(2)));
        assert!(crate::host::remote_stamp(&root, "new.txt").is_some());
        assert_eq!(status.operation, None);

        // The diff is made here from what is there, and can be edited: written there, over what was read.
        let doc = crate::diff::load(&crate::diff::DiffRequest {
            root: root.clone(),
            path: "src/a b.txt".into(),
            old_path: None,
            kind: Some(ChangeKind::Modified),
            source: crate::diff::Source::Worktree { base: "HEAD".into() },
            ignore_whitespace: false,
            index_version: None,
        });
        assert_eq!(doc.hunks().len(), 2);
        let editing = doc.editing.as_ref().unwrap();
        assert_eq!(editing.read_only_reason, None);
        assert!(editing.checksum.is_some());

        // A whole file, then part of another: the scratch files are made there.
        crate::commit::commit("Add new", &[change("new.txt")], false, &root).unwrap();
        assert_eq!(git(&["log", "-1", "--format=%s"]), "Add new\n");
        let excluded = [ChangeLine { removed: false, line: 6, text: "eight".into() }].into_iter().collect();
        let partial = PartialFile { change: change("src/a b.txt"), excluded };
        crate::commit::commit_partial("Part", &[], &[partial], false, &root).unwrap();
        assert_eq!(git(&["show", "HEAD:src/a b.txt"]), "one\nTWO\nthree\nfive\nsix\nseven\n");
        assert_eq!(git(&["diff", "--numstat"]), "1\t0\tsrc/a b.txt\n");
        let mut streamed = Vec::new();
        crate::git::cmd(&root, ["log", "--format=%s"]).stream(|chunk| {
            streamed.extend_from_slice(chunk);
            true
        })
        .unwrap();
        assert_eq!(String::from_utf8(streamed).unwrap(), "Part\nAdd new\nfirst\n");

        // New files of a comparison with the working tree are counted there too.
        std::fs::write(local.join("later.txt"), "1\n2\n3\n").unwrap();
        let compared = crate::history::compare_files("HEAD~2", None, &root).unwrap();
        let later = compared.iter().find(|c| c.path == "later.txt").unwrap();
        assert_eq!((later.kind, later.additions), (ChangeKind::Untracked, Some(3)));

        // A merge that stopped, by git's marker files.
        std::fs::write(local.join(".git/MERGE_HEAD"), "0000000000000000000000000000000000000000\n").unwrap();
        std::fs::write(local.join(".git/MERGE_MSG"), "Merge branch 'x'\n# Conflicts:\n").unwrap();
        assert_eq!(crate::remote::operation(&git_directory), Some(crate::remote::RepoOperation::Merge));
        assert_eq!(crate::remote::prepared_message(&git_directory).as_deref(), Some("Merge branch 'x'"));
    }

    /// A failure there reads as git's own, as for a repository here.
    #[cfg(unix)]
    #[test]
    fn git_failures_there_carry_git_s_words() {
        stand_in();
        let dir = tempfile::tempdir().unwrap();
        let local = dir.path().canonicalize().unwrap();
        let root = Location { target: Target::parse("test@stand-in-failures").unwrap(), path: local.to_string_lossy().into_owned() }.to_path();
        assert_eq!(crate::git::repository_root(&root), None);
        match crate::git::run(&root, ["rev-parse", "--show-toplevel"]) {
            Err(crate::git::Error::Failed { status, message }) => {
                assert_eq!(status, 128);
                assert!(message.contains("not a git repository"), "{message}");
            }
            other => panic!("{other:?}"),
        }
        let missing = Location { target: Target::parse("test@stand-in-failures").unwrap(), path: local.join("gone").to_string_lossy().into_owned() }.to_path();
        assert!(crate::git::run(&missing, ["status"]).is_err());
    }

    /// Against a real ssh server, when one is named, as the Mac's tests do: `DIF_SSH_TEST_HOST` (with `DIF_SSH_CONFIG`
    /// for a configuration of the test's own), where a repository is made for the test and removed afterwards; and
    /// `DIF_SSH_TEST_UNKNOWN_HOST` / `DIF_SSH_TEST_REFUSED_HOST` for a computer whose key is not known, and one that
    /// refuses the key. On any system: from Windows, the server can be a distro in WSL.
    #[test]
    fn against_a_real_server_when_one_is_named() {
        use crate::git::ChangeKind;
        let Ok(host) = std::env::var("DIF_SSH_TEST_HOST") else { return };
        let target = Target::parse(&host).unwrap();
        let make = "d=$(mktemp -d \"${TMPDIR:-/tmp}/diffcode-test.XXXXXX\") && cd \"$d\" && git init -q -b main \
                    && git config user.email test@example.com && git config user.name 'Test Author' \
                    && git config commit.gpgsign false && git config core.autocrlf false && printf 'one\\n' >a.txt && pwd -P";
        let made = run(&target, make, None).unwrap();
        assert_eq!(made.status, 0, "{}", made.error_text());
        let path = made.output_text().trim().to_string();
        let there = |command: &str| run(&target, &format!("cd -- {} && {command}", quote(&path)), None).unwrap().output_text();
        let root = Location { target: target.clone(), path: path.clone() }.to_path();

        let status = crate::git::status(&root, None).unwrap();
        assert_eq!(status.changes.len(), 1);
        crate::commit::commit("Over ssh", &status.changes, false, &root).unwrap();
        assert_eq!(there("git log -1 --format=%s"), "Over ssh\n");
        there("printf 'one\\ntwo\\n' >a.txt");
        let status = crate::git::status(&root, None).unwrap();
        assert_eq!((status.changes[0].additions, status.changes[0].deletions), (Some(1), Some(0)));
        let doc = crate::diff::load(&crate::diff::DiffRequest {
            root: root.clone(),
            path: "a.txt".into(),
            old_path: None,
            kind: Some(ChangeKind::Modified),
            source: crate::diff::Source::Worktree { base: "HEAD".into() },
            ignore_whitespace: false,
            index_version: None,
        });
        assert_eq!(doc.hunks().len(), 1);
        assert_eq!(doc.editing.as_ref().unwrap().read_only_reason, None, "a file there can be edited");

        // Written there over what was read (the tools there check it), rolled back, and undone.
        use crate::host::{Expectation, WriteOutcome};
        use crate::text_codec::posix_checksum;
        let file = crate::diff::join_repo_path(&root, "a.txt");
        let over = |data: &[u8]| Expectation::Checksum(posix_checksum(data));
        assert_eq!(crate::host::write(&file, b"one\ntwo\nthree\n", &over(b"one\ntwo\n")), WriteOutcome::Written);
        assert_eq!(crate::host::write(&file, b"w\n", &over(b"one\ntwo\n")), WriteOutcome::Changed(b"one\ntwo\nthree\n".to_vec()));
        assert_eq!(crate::host::write(&file, b"one\nTWO\n", &over(b"one\ntwo\nthree\n")), WriteOutcome::Written);
        assert_eq!(crate::host::read(&file).as_deref(), Some(&b"one\nTWO\n"[..]));
        let changes = crate::git::status(&root, None).unwrap().changes;
        let (record, failure) = crate::working_tree::rollback(&changes, &root).unwrap();
        assert!(failure.is_none(), "{failure:?}");
        let copies = location(record.directory.as_ref().unwrap()).unwrap().path;
        assert!(copies.contains("/.git/diffcode-undo/"), "{copies}");
        assert_eq!(there("cat a.txt"), "one\n");
        assert_eq!(crate::working_tree::undo(&record).1, 0);
        assert_eq!(there("cat a.txt"), "one\nTWO\n");

        // A new file deleted, kept aside there, and brought back.
        there("printf 'x\\n' >new.txt");
        let untracked: Vec<_> = crate::git::status(&root, None).unwrap().changes.into_iter().filter(|c| c.path == "new.txt").collect();
        assert_eq!(untracked.len(), 1);
        let (deleted, failed) = crate::working_tree::trash(&untracked, &root).unwrap();
        assert!(failed.is_empty(), "{failed:?}");
        assert!(!crate::host::exists(&crate::diff::join_repo_path(&root, "new.txt")));
        assert_eq!(crate::working_tree::undo(&deleted).1, 0);
        assert_eq!(there("cat new.txt"), "x\n");
        record.discard();
        deleted.discard();
        let _ = run(&target, &format!("rm -rf -- {}", quote(&path)), None);

        if let Ok(unknown) = std::env::var("DIF_SSH_TEST_UNKNOWN_HOST") {
            assert_eq!(run(&Target::parse(&unknown).unwrap(), "true", None).unwrap_err().kind, Kind::HostKey);
        }
        if let Ok(refused) = std::env::var("DIF_SSH_TEST_REFUSED_HOST") {
            assert_eq!(run(&Target::parse(&refused).unwrap(), "true", None).unwrap_err().kind, Kind::Authentication);
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_refused_login_is_not_tried_again_until_asked() {
        stand_in();
        let target = Target::parse("refused-stand-in").unwrap();
        REFUSE.store(true, Ordering::SeqCst);
        let error = run(&target, "true", None).unwrap_err();
        assert_eq!(error.kind, Kind::Authentication);
        assert!(error.detail.contains("Permission denied"));
        REFUSE.store(false, Ordering::SeqCst);
        assert_eq!(run(&target, "true", None).unwrap_err().kind, Kind::Authentication);
        retry(&target);
        assert_eq!(run(&target, "echo ok", None).unwrap().output_text(), "ok\n");
    }
}
