//! Thin wrapper around the `git` executable, plus the parsers for its output.
//!
//! Shelling out keeps DiffCode tiny (no libgit2) and guarantees results match what the user sees on the
//! command line. Every call sets `GIT_OPTIONAL_LOCKS=0` so a background refresh never takes the index lock
//! away from the user's own git. All calls block: the app runs them on worker threads.

use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use crate::remote::{self, ConflictSides, RepoOperation};
use crate::text_codec;
use crate::util::{natural_cmp, split_max, split_nul, split_nul_keep_empty};
use crate::wsl;
use crate::{host, ssh};

/// SHA of git's well-known empty tree; used as the base of a repo with no commits.
pub const EMPTY_TREE: &str = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";
/// What the index has (stage 0), as a revision before a path: `:0:path`.
pub const INDEX_REV: &str = ":0";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// git ran and exited with a status the caller did not accept.
    Failed { status: i32, message: String },
    /// git could not be started at all (not installed, bad directory).
    Spawn(String),
    /// The caller cancelled the run.
    Cancelled,
}

impl Error {
    pub fn message(&self) -> String {
        match self {
            Error::Failed { status, message } => {
                if message.is_empty() { format!("git exited with status {status}") } else { message.clone() }
            }
            Error::Spawn(m) => m.clone(),
            Error::Cancelled => "cancelled".to_string(),
        }
    }

    pub fn status(&self) -> Option<i32> {
        match self {
            Error::Failed { status, .. } => Some(*status),
            _ => None,
        }
    }
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message())
    }
}

impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;

// MARK: - Locating git

static EXECUTABLE: Mutex<Option<PathBuf>> = Mutex::new(None);

/// The git binary, found on first use.
pub fn executable() -> PathBuf {
    let mut slot = EXECUTABLE.lock().unwrap();
    if let Some(p) = slot.as_ref() {
        return p.clone();
    }
    let found = locate_executable();
    *slot = Some(found.clone());
    found
}

/// Looks again, after the user installed git.
pub fn relocate_executable() {
    *EXECUTABLE.lock().unwrap() = None;
}

/// True when a git binary exists where we would run it.
pub fn is_available() -> bool {
    let exe = executable();
    exe.is_absolute() && exe.is_file()
}

/// Whether working with the repository at `dir` takes git on this computer. Not for one inside WSL: the distro's own
/// git does all of it, comparing texts too, so Git for Windows need not be installed (#112).
pub fn needs_local_git(dir: &Path) -> bool {
    wsl::location(dir).is_none()
}

/// A git built for MSYS2 or Cygwin rather than Git for Windows (#118): MSYS2's `pacman -S git` puts one in
/// `C:\msys64\usr\bin`. It is a POSIX program. It prints paths as its POSIX layer has them (`/c/work/app`, where Git
/// for Windows prints `C:/work/app`), and its runtime reads the command line a Windows program hands it the way a shell
/// would: unquoted, `main^{commit}` arrived as `main^commit`, `stash@{0}` as `stash@0`, `{a,b}` as two arguments.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PosixGit {
    /// The folder that is `/` to it: `C:\msys64`.
    root: PathBuf,
    /// Where it has the drives: `/c/…` in MSYS2, `/cygdrive/c/…` in Cygwin.
    drives: &'static str,
}

impl PosixGit {
    /// The git at `exe`, when it sits beside the runtime of MSYS2 (`msys-2.0.dll`) or Cygwin (`cygwin1.dll`). Git for
    /// Windows' own git.exe is a native program: its MSYS2 runtime is only for the shell and the tools in `usr\bin`.
    pub fn of(exe: &Path) -> Option<PosixGit> {
        let bin = exe.parent().filter(|_| exe.is_absolute())?;
        let drives = if bin.join("msys-2.0.dll").is_file() {
            "/"
        } else if bin.join("cygwin1.dll").is_file() {
            "/cygdrive/"
        } else {
            return None;
        };
        // Its `/usr/bin` (MSYS2) or `/bin` (Cygwin, whose /usr/bin is the same folder).
        let names: Vec<String> = bin.components().rev().take(2).map(|c| c.as_os_str().to_string_lossy().to_lowercase()).collect();
        let up = match names.as_slice() {
            [bin, usr] if bin == "bin" && usr == "usr" => 2,
            [bin, ..] if bin == "bin" => 1,
            _ => 0,
        };
        Some(PosixGit { root: bin.ancestors().nth(up).unwrap_or(bin).to_path_buf(), drives })
    }

    /// A path it printed, as Windows has it: `/c/work/app` is `C:\work\app`, `/home/me/app` is in its root
    /// (`C:\msys64\home\me\app`), `//server/share/app` is `\\server\share\app`. A relative one just gets backslashes.
    pub fn windows_path(&self, p: &str) -> PathBuf {
        let native = |s: &str| s.replace('/', "\\");
        if let Some(unc) = p.strip_prefix("//") {
            return PathBuf::from(format!(r"\\{}", native(unc)));
        }
        for prefix in [self.drives, "/cygdrive/"] {
            let Some(rest) = p.strip_prefix(prefix) else { continue };
            let mut chars = rest.chars();
            if let Some(letter) = chars.next().filter(char::is_ascii_alphabetic) {
                let after = chars.as_str();
                if after.is_empty() || after.starts_with('/') {
                    return PathBuf::from(format!("{}:\\{}", letter.to_ascii_uppercase(), native(after.trim_start_matches('/'))));
                }
            }
        }
        match p.strip_prefix('/') {
            Some(inside) => self.root.join(native(inside)),
            None => PathBuf::from(native(p)),
        }
    }

    /// One argument as its runtime takes it, whole and as it is: in double quotes, with a backslash before each `\` and
    /// `"` in it. Measured on Windows 11 with MSYS2's git 2.56: right for braces, wildcards, quotes, `~`, `@…`, spaces,
    /// Windows paths (a trailing backslash too) and UNC paths, where Rust's own quoting got 8 of 28 such arguments wrong.
    pub fn quoted(argument: &str) -> String {
        let mut quoted = String::with_capacity(argument.len() + 2);
        quoted.push('"');
        for c in argument.chars() {
            if c == '\\' || c == '"' {
                quoted.push('\\');
            }
            quoted.push(c);
        }
        quoted.push('"');
        quoted
    }
}

/// The git DiffCode runs here, when it is one for MSYS2 or Cygwin (#118); looked at again when git is looked for again.
pub fn posix_git() -> Option<PosixGit> {
    if !cfg!(windows) {
        return None;
    }
    static SEEN: Mutex<Option<(PathBuf, Option<PosixGit>)>> = Mutex::new(None);
    let exe = executable();
    let mut seen = SEEN.lock().unwrap();
    match seen.as_ref() {
        Some((at, posix)) if *at == exe => posix.clone(),
        _ => {
            let posix = PosixGit::of(&exe);
            *seen = Some((exe, posix.clone()));
            posix
        }
    }
}

/// Git's arguments, for git on this computer: an MSYS2 or Cygwin one gets each in quotes (`PosixGit::quoted`).
#[cfg(windows)]
fn add_git_args(c: &mut Command, args: impl IntoIterator<Item = String>, posix: bool) {
    use std::os::windows::process::CommandExt;
    for a in args {
        if posix {
            c.raw_arg(PosixGit::quoted(&a));
        } else {
            c.arg(a);
        }
    }
}

#[cfg(not(windows))]
fn add_git_args(c: &mut Command, args: impl IntoIterator<Item = String>, _posix: bool) {
    c.args(args);
}

fn locate_executable() -> PathBuf {
    for candidate in candidates() {
        if candidate.is_file() {
            return candidate;
        }
    }
    // Let the OS search the PATH when it runs it.
    PathBuf::from(if cfg!(windows) { "git.exe" } else { "git" })
}

/// Real git binaries, in the order a shell would most likely find them.
pub fn candidates() -> Vec<PathBuf> {
    let mut list = Vec::new();
    let exe_name = if cfg!(windows) { "git.exe" } else { "git" };
    if let Some(path) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path) {
            let candidate = dir.join(exe_name);
            // Skip WindowsApps' zero-byte app-execution aliases and the like.
            if candidate.is_file() {
                list.push(candidate);
            }
        }
    }
    if cfg!(windows) {
        for var in ["ProgramFiles", "ProgramW6432", "ProgramFiles(x86)"] {
            if let Some(base) = std::env::var_os(var) {
                list.push(PathBuf::from(base).join("Git").join("cmd").join("git.exe"));
            }
        }
        if let Some(local) = std::env::var_os("LOCALAPPDATA") {
            list.push(PathBuf::from(local).join("Programs").join("Git").join("cmd").join("git.exe"));
        }
    } else {
        for p in [
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/usr/bin/git",
        ] {
            list.push(PathBuf::from(p));
        }
    }
    list
}

/// What DiffCode's own process starts with but the programs it runs must not see.
const OWN_PROCESS_ONLY_KEYS: &[&str] = &["MallocSpaceEfficient"];

/// The app's environment as handed to child processes: git, the terminal's shell.
pub fn child_environment() -> Vec<(String, String)> {
    std::env::vars().filter(|(k, _)| !OWN_PROCESS_ONLY_KEYS.contains(&k.as_str())).collect()
}

fn base_environment() -> &'static Vec<(String, String)> {
    static ENV: OnceLock<Vec<(String, String)>> = OnceLock::new();
    ENV.get_or_init(|| {
        let mut env: Vec<(String, String)> = child_environment()
            .into_iter()
            .filter(|(k, _)| !matches!(k.as_str(), "GIT_OPTIONAL_LOCKS" | "GIT_TERMINAL_PROMPT" | "GIT_PAGER" | "LC_ALL"))
            .collect();
        env.push(("GIT_OPTIONAL_LOCKS".into(), "0".into()));
        env.push(("GIT_TERMINAL_PROMPT".into(), "0".into()));
        env.push(("GIT_PAGER".into(), "cat".into()));
        env.push(("LC_ALL".into(), "C".into()));
        env
    })
}

const BASE_ARGS: &[&str] = &["--no-pager", "-c", "core.quotepath=false", "-c", "color.ui=false"];

/// Sets the proxy git on this computer uses (Settings → Network proxy, #66).
pub use crate::proxy::set_proxy;

// MARK: - Cancellation

/// Lets another thread stop a running git (or any child) process.
#[derive(Clone, Default)]
pub struct CancelToken(Arc<CancelInner>);

#[derive(Default)]
struct CancelInner {
    cancelled: AtomicBool,
    pid: Mutex<Option<u32>>,
    together: Mutex<Option<Together>>,
}

impl CancelToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        self.0.cancelled.store(true, Ordering::SeqCst);
        if let Some(together) = self.0.together.lock().unwrap().take() {
            together.end();
        }
        if let Some(pid) = *self.0.pid.lock().unwrap() {
            terminate(pid);
        }
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.cancelled.load(Ordering::SeqCst)
    }

    fn attach(&self, pid: u32) {
        *self.0.pid.lock().unwrap() = Some(pid);
        if self.is_cancelled() {
            terminate(pid);
        }
    }

    /// The same, and what the process starts is stopped along with it.
    fn attach_together(&self, child: &std::process::Child) {
        *self.0.together.lock().unwrap() = Together::of(child);
        self.attach(child.id());
        if self.is_cancelled() {
            self.cancel();
        }
    }

    fn detach(&self) {
        *self.0.together.lock().unwrap() = None;
        *self.0.pid.lock().unwrap() = None;
    }
}

/// A program with all it starts, to be ended as one. Ending git alone may leave its helper at the server
/// (`git-remote-https`) waiting there, and us for the helper: it holds git's output, and on Windows its files.
#[cfg(windows)]
struct Together(windows_sys::Win32::Foundation::HANDLE);

#[cfg(windows)]
unsafe impl Send for Together {}

#[cfg(windows)]
impl Together {
    fn of(child: &std::process::Child) -> Option<Together> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::System::JobObjects::{AssignProcessToJobObject, CreateJobObjectW};
        unsafe {
            let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            if job.is_null() {
                return None;
            }
            let together = Together(job);
            (AssignProcessToJobObject(job, child.as_raw_handle()) != 0).then_some(together)
        }
    }

    fn end(self) {
        unsafe { windows_sys::Win32::System::JobObjects::TerminateJobObject(self.0, 1) };
    }
}

/// The program: on Linux /proc says what it started. (A Mac has none; its git ends its helpers.)
#[cfg(not(windows))]
struct Together(u32);

#[cfg(not(windows))]
impl Together {
    fn of(child: &std::process::Child) -> Option<Together> {
        Some(Together(child.id()))
    }

    fn end(self) {
        let started = |entry: std::fs::DirEntry| -> Option<(u32, u32)> {
            let id = entry.file_name().to_str()?.parse().ok()?;
            // `pid (name) state parent …`, and the name may hold anything.
            let stat = String::from_utf8_lossy(&std::fs::read(entry.path().join("stat")).ok()?).into_owned();
            Some((id, stat.rsplit_once(')')?.1.split_whitespace().nth(1)?.parse().ok()?))
        };
        let all: Vec<(u32, u32)> = std::fs::read_dir("/proc").into_iter().flatten().flatten().filter_map(started).collect();
        let mut tree = vec![self.0];
        let mut at = 0;
        while let Some(&parent) = tree.get(at) {
            tree.extend(all.iter().filter(|(_, by)| *by == parent).map(|(id, _)| *id));
            at += 1;
        }
        tree.into_iter().skip(1).for_each(terminate);
    }
}

#[cfg(windows)]
impl Drop for Together {
    fn drop(&mut self) {
        unsafe { windows_sys::Win32::Foundation::CloseHandle(self.0) };
    }
}

#[cfg(unix)]
pub(crate) fn terminate(pid: u32) {
    unsafe {
        libc::kill(pid as libc::pid_t, libc::SIGTERM);
    }
}

#[cfg(windows)]
pub(crate) fn terminate(pid: u32) {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::System::Threading::{OpenProcess, TerminateProcess, PROCESS_TERMINATE};
    unsafe {
        let handle = OpenProcess(PROCESS_TERMINATE, 0, pid);
        if !handle.is_null() {
            TerminateProcess(handle, 1);
            CloseHandle(handle);
        }
    }
}

/// Keeps a console window from flashing up for every git run on Windows.
#[cfg(windows)]
pub fn hide_console(cmd: &mut Command) {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    cmd.creation_flags(CREATE_NO_WINDOW);
}

#[cfg(not(windows))]
pub fn hide_console(_cmd: &mut Command) {}

// MARK: - Running

/// One git invocation: `git::cmd(dir, ["status"]).ok(&[0, 1]).run()`.
pub struct Cmd {
    args: Vec<String>,
    dir: PathBuf,
    ok: Vec<i32>,
    env: Vec<(String, String)>,
    stdin: Option<Vec<u8>>,
    cancel: Option<CancelToken>,
    on_error_text: Option<OnText>,
}

type OnText = Box<dyn FnMut(&str) + Send>;

pub fn cmd<I, S>(dir: &Path, args: I) -> Cmd
where
    I: IntoIterator<Item = S>,
    S: Into<String>,
{
    Cmd {
        args: args.into_iter().map(Into::into).collect(),
        dir: dir.to_path_buf(),
        ok: vec![0],
        env: Vec::new(),
        stdin: None,
        cancel: None,
        on_error_text: None,
    }
}

impl Cmd {
    /// Exit statuses that count as success (default: just 0).
    pub fn ok(mut self, statuses: &[i32]) -> Self {
        self.ok = statuses.to_vec();
        self
    }

    /// Added to git's usual environment (`GIT_INDEX_FILE`, `GIT_EDITOR`).
    pub fn env(mut self, key: &str, value: impl Into<String>) -> Self {
        self.env.push((key.to_string(), value.into()));
        self
    }

    pub fn stdin(mut self, data: Vec<u8>) -> Self {
        self.stdin = Some(data);
        self
    }

    pub fn cancel(mut self, token: &CancelToken) -> Self {
        self.cancel = Some(token.clone());
        self
    }

    /// Hands over what git writes to its standard error as it does (its progress). On this computer only.
    pub fn on_error_text(mut self, f: impl FnMut(&str) + Send + 'static) -> Self {
        self.on_error_text = Some(Box::new(f));
        self
    }

    pub fn arg(mut self, a: impl Into<String>) -> Self {
        self.args.push(a.into());
        self
    }

    fn command(&self) -> Command {
        let wsl = wsl::location(&self.dir);
        let mut c = match &wsl {
            // A repository inside WSL: the distro's own git, in the same folder seen from inside.
            Some(at) => {
                let mut c = Command::new("wsl.exe");
                c.args(at.command_line("git")).args(BASE_ARGS).args(self.args.iter().map(|a| at.linux_argument(a)));
                c
            }
            // Not for WSL's git: 127.0.0.1 there is the distro's own machine, not this one.
            None => {
                let git = executable();
                let mut c = Command::new(&git);
                let proxy = crate::proxy::git_args(&self.dir, &git, base_environment(), &self.args);
                let args = BASE_ARGS.iter().map(|a| a.to_string()).chain(proxy).chain(self.args.iter().cloned());
                add_git_args(&mut c, args, posix_git().is_some());
                c.current_dir(&self.dir);
                c
            }
        };
        c.env_clear();
        let mut passed: Vec<&str> = Vec::new();
        for (k, v) in base_environment() {
            if !self.env.iter().any(|(ek, _)| ek == k) {
                c.env(k, v);
            }
        }
        for (k, v) in &self.env {
            c.env(k, v);
            passed.push(k);
        }
        // For DiffCode relaying an SSH remote's connection (`--proxy-relay`), started by ssh, started by git.
        if let (None, Some(proxy)) = (&wsl, crate::proxy::proxy()) {
            c.env(crate::proxy::RELAY_ENV, proxy);
        }
        if wsl.is_some() {
            // wsl.exe hands the distro only the variables WSLENV names.
            passed.extend(["GIT_OPTIONAL_LOCKS", "GIT_TERMINAL_PROMPT", "GIT_PAGER", "LC_ALL"]);
            let existing = base_environment().iter().find(|(k, _)| k.eq_ignore_ascii_case("WSLENV")).map(|(_, v)| v.as_str());
            c.env("WSLENV", wsl::environment_list(existing, &passed));
        }
        hide_console(&mut c);
        c
    }

    /// Why the program could not start, said for what it was: git, or wsl.exe for a repository inside WSL.
    fn spawn_error(&self, e: std::io::Error) -> Error {
        if wsl::location(&self.dir).is_some() {
            Error::Spawn(wsl::not_started(&e.to_string()))
        } else {
            Error::Spawn(format!("Could not run git: {e}"))
        }
    }

    /// Runs git and returns stdout. Fails unless the exit status is one of the accepted ones.
    pub fn run(mut self) -> Result<Vec<u8>> {
        if let Some(at) = ssh::location(&self.dir) {
            return self.run_remote(&at);
        }
        let mut command = self.command();
        command
            .stdin(if self.stdin.is_some() { Stdio::piped() } else { Stdio::null() })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let mut child = command.spawn().map_err(|e| self.spawn_error(e))?;
        let mut on_text = self.on_error_text.take();
        if let Some(token) = &self.cancel {
            token.attach_together(&child);
        }
        let writer = match (self.stdin, child.stdin.take()) {
            (Some(data), Some(mut pipe)) => Some(std::thread::spawn(move || {
                let _ = pipe.write_all(&data);
            })),
            _ => None,
        };
        // Drain stderr on another thread so a chatty process can't deadlock on a full pipe.
        let mut stderr = child.stderr.take();
        let err_reader = std::thread::spawn(move || {
            let mut buf = Vec::new();
            if let (Some(e), Some(on_text)) = (stderr.as_mut(), on_text.as_mut()) {
                let mut piece = [0u8; 4096];
                while let Ok(n @ 1..) = e.read(&mut piece) {
                    buf.extend_from_slice(&piece[..n]);
                    on_text(&String::from_utf8_lossy(&piece[..n]));
                }
            }
            if let Some(e) = stderr.as_mut() {
                let _ = e.read_to_end(&mut buf);
            }
            buf
        });
        let mut out = Vec::new();
        if let Some(mut so) = child.stdout.take() {
            let _ = so.read_to_end(&mut out);
        }
        let err = err_reader.join().unwrap_or_default();
        if let Some(w) = writer {
            let _ = w.join();
        }
        let status = child.wait().map_err(|e| Error::Spawn(e.to_string()))?;
        if let Some(token) = &self.cancel {
            token.detach();
            if token.is_cancelled() {
                return Err(Error::Cancelled);
            }
        }
        let code = status.code().unwrap_or(-1);
        if self.ok.contains(&code) {
            return Ok(out);
        }
        // wsl.exe's own messages (no such distro, no git there) come in UTF-16.
        let wsl = wsl::location(&self.dir);
        let text = |data: &[u8]| if wsl.is_some() { wsl::decode_output(data) } else { String::from_utf8_lossy(data).into_owned() };
        let mut msg = text(&err).trim().to_string();
        // Some commands report on stdout (a merge's CONFLICT lines); keep that too, briefly.
        let head = text(&out[..out.len().min(4096)]).trim().to_string();
        if !head.is_empty() && (head.contains("CONFLICT") || msg.is_empty()) {
            msg = if msg.is_empty() { head } else { format!("{head}\n{msg}") };
        }
        if let Some(at) = &wsl {
            msg = wsl::explain(&msg, &at.distro);
        }
        Err(Error::Failed { status: code, message: msg })
    }

    /// The same for a repository on another computer (#13): git runs there, in one of its ssh connections.
    fn run_remote(self, at: &ssh::Location) -> Result<Vec<u8>> {
        let cancelled = |c: &Option<CancelToken>| c.as_ref().is_some_and(CancelToken::is_cancelled);
        if cancelled(&self.cancel) {
            return Err(Error::Cancelled);
        }
        let args: Vec<String> = BASE_ARGS.iter().map(|a| a.to_string()).chain(self.args.iter().cloned()).collect();
        let reply =
            ssh::git(&at.target, &at.path, &args, &self.env, self.stdin.as_deref()).map_err(|e| Error::Spawn(e.message()))?;
        if cancelled(&self.cancel) {
            return Err(Error::Cancelled);
        }
        if self.ok.contains(&reply.status) {
            return Ok(reply.output);
        }
        let mut msg = reply.error_text();
        let head = String::from_utf8_lossy(&reply.output[..reply.output.len().min(4096)]).trim().to_string();
        if !head.is_empty() && (head.contains("CONFLICT") || msg.is_empty()) {
            msg = if msg.is_empty() { head } else { format!("{head}\n{msg}") };
        }
        Err(Error::Failed { status: reply.status, message: msg })
    }

    pub fn run_string(self) -> Result<String> {
        self.run().map(|d| String::from_utf8_lossy(&d).into_owned())
    }

    /// Streams stdout in chunks. Return `false` from `on_chunk` to stop early (the process is terminated).
    pub fn stream(self, mut on_chunk: impl FnMut(&[u8]) -> bool) -> Result<()> {
        if ssh::is_remote(&self.dir) {
            // A remote command's output comes back whole: one chunk.
            let any: Vec<i32> = (0..=255).collect();
            let data = self.ok(&any).run()?;
            if !data.is_empty() {
                on_chunk(&data);
            }
            return Ok(());
        }
        let mut command = self.command();
        command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
        let mut child = command.spawn().map_err(|e| self.spawn_error(e))?;
        let token = self.cancel.clone().unwrap_or_default();
        token.attach(child.id());
        let mut stdout = child.stdout.take().expect("piped stdout");
        let mut buf = vec![0u8; 64 * 1024];
        loop {
            let n = match stdout.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            if token.is_cancelled() || !on_chunk(&buf[..n]) {
                let _ = child.kill();
                break;
            }
        }
        drop(stdout);
        let _ = child.wait();
        token.detach();
        if token.is_cancelled() {
            return Err(Error::Cancelled);
        }
        Ok(())
    }
}

/// Runs git with the given args in `dir` and returns stdout (status 0 only).
pub fn run<I, S>(dir: &Path, args: I) -> Result<Vec<u8>>
where
    I: IntoIterator<Item = S>,
    S: Into<String>,
{
    cmd(dir, args).run()
}

pub fn run_string<I, S>(dir: &Path, args: I) -> Result<String>
where
    I: IntoIterator<Item = S>,
    S: Into<String>,
{
    cmd(dir, args).run_string()
}

// MARK: - Repository discovery

/// The repository root containing `path`, or None when it is not inside a work tree.
pub fn repository_root(path: &Path) -> Option<PathBuf> {
    let out = run_string(path, ["rev-parse", "--show-toplevel"]).ok()?;
    let p = out.trim();
    if p.is_empty() { None } else { Some(path_from_git(path, p)) }
}

/// The repository a file is in, and the file's path there (slashes, from its top): a file dropped on the window opens
/// in it. None outside any work tree, in a repository's `.git` folder too.
pub fn file_in_repository(file: &Path) -> Option<(PathBuf, String)> {
    let name = file.file_name()?.to_string_lossy().into_owned();
    let (top, folder) = folder_in_repository(file.parent()?)?;
    Some((top, if folder.is_empty() { name } else { format!("{folder}/{name}") }))
}

/// The repository a folder is in, and the folder's path there: slashes, from its top, "" for the top itself. The place
/// is as git gives it, whatever links led to it and in whatever case. None outside any work tree, in a repository's
/// `.git` folder too.
pub fn folder_in_repository(folder: &Path) -> Option<(PathBuf, String)> {
    let out = run_string(folder, ["rev-parse", "--show-toplevel", "--show-prefix"]).ok()?;
    let mut lines = out.lines();
    let top = lines.next()?.trim();
    if top.is_empty() {
        return None;
    }
    let prefix = lines.next().unwrap_or_default();
    Some((path_from_git(folder, top), prefix.trim_end_matches('/').to_string()))
}

/// Why git would not take a folder as a repository, when the reason is not just that there is none.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refusal {
    /// Git's own words, without "fatal: ".
    pub message: String,
    /// For a repository that belongs to another user: the command git suggests to trust it.
    pub trust_command: Option<String>,
}

/// Asks git why the folder is no repository. None when it simply is none (or is one after all): "No Git repository
/// found there" is then the truth. Otherwise git's reason, such as a repository owned by another user, which git
/// refuses unless trusted with `safe.directory` (issue #7: a repository inside WSL, opened from Windows), or git
/// not starting at all.
pub fn refusal(path: &Path, env: &[(&str, &str)]) -> Option<Refusal> {
    let command = env.iter().fold(cmd(path, ["rev-parse", "--show-toplevel"]), |c, (k, v)| c.env(k, *v));
    match command.run() {
        Ok(_) | Err(Error::Cancelled) => None,
        Err(Error::Spawn(message)) => Some(Refusal { message, trust_command: None }),
        Err(Error::Failed { message, .. }) => parse_refusal(&message),
    }
}

pub fn parse_refusal(text: &str) -> Option<Refusal> {
    let lines: Vec<&str> = text.lines().map(str::trim).collect();
    let first = lines.iter().find(|l| !l.is_empty())?;
    if first.contains("not a git repository") {
        return None;
    }
    let message = first.strip_prefix("fatal: ").or_else(|| first.strip_prefix("error: ")).unwrap_or(first).to_string();
    let trust_command = lines.iter().find(|l| l.starts_with("git config") && l.contains("safe.directory")).map(|l| l.to_string());
    Some(Refusal { message, trust_command })
}

/// git prints Windows paths with forward slashes ("C:/work/app"); turn them into native ones.
pub fn normalize_git_path(p: &str) -> String {
    if cfg!(windows) { p.replace('/', "\\") } else { p.to_string() }
}

/// A path git printed when run in `dir`, as a native path: for a repository inside WSL, git spoke from inside the
/// distro (`/home/me/app`), so it is put back on the share (`\\wsl.localhost\Ubuntu\home\me\app`); MSYS2's git spoke
/// from its POSIX layer (`/c/work/app`, #118). For a repository on another computer, a path on that computer.
pub fn path_from_git(dir: &Path, p: &str) -> PathBuf {
    if let Some(at) = ssh::location(dir) {
        // `/srv/app` on a Unix computer, `E:/work/app` on a Windows one: both are paths there.
        return if ssh::is_absolute_there(p) { at.sibling(p) } else { PathBuf::from(p) };
    }
    match wsl::location(dir) {
        Some(at) if p.starts_with('/') => at.windows_path(p),
        None if p.starts_with('/') => posix_git().map_or_else(|| PathBuf::from(normalize_git_path(p)), |git| git.windows_path(p)),
        _ => PathBuf::from(normalize_git_path(p)),
    }
}

/// A path git printed when run in `dir` (`--git-path`), relative ones taken from `dir`.
pub fn resolved_path_from_git(dir: &Path, p: &str) -> PathBuf {
    let path = path_from_git(dir, p);
    if path.is_absolute() || ssh::is_remote(&path) { path } else { dir.join(path) }
}

/// One of a repository's work trees, as `git worktree list` has it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Worktree {
    pub path: PathBuf,
    /// "refs/heads/x"; None when detached or bare.
    pub branch: Option<String>,
    pub is_bare: bool,
    /// Git's record of a work tree whose folder is gone.
    pub is_prunable: bool,
}

/// The repository's work trees, the main one first. Empty when git could not say.
pub fn worktrees(dir: &Path) -> Vec<Worktree> {
    if let Some(at) = ssh::location(dir) {
        let Some((root, said)) = ssh::worktrees(&at) else { return Vec::new() };
        let root = path_from_git(dir, &root);
        let mut list = parse_worktrees(&said, |p| path_from_git(dir, p));
        // A git before 2.7 cannot list them: the one asked is what is known.
        if list.is_empty() {
            list.push(Worktree { path: root.clone(), ..Default::default() });
        }
        // By the path it was asked by: a link to its folder there names it too, which cannot be looked up from here.
        for worktree in list.iter_mut().filter(|w| w.path == root) {
            worktree.path = dir.to_path_buf();
        }
        return list;
    }
    run_string(dir, ["worktree", "list", "--porcelain"]).map(|text| parse_worktrees(&text, |p| path_from_git(dir, p))).unwrap_or_default()
}

/// The branches checked out in the repository's work trees ("refs/heads/x"), which git moves only from there.
pub fn checked_out_branches(dir: &Path) -> HashSet<String> {
    worktrees(dir).into_iter().filter_map(|w| w.branch).collect()
}

/// Adds a linked worktree at `path` with `branch` checked out there (#104); `create` makes the branch first, from
/// the current HEAD.
pub fn add_worktree(dir: &Path, path: &Path, branch: &str, create: bool) -> Result<()> {
    let path = path.to_string_lossy().to_string();
    let args: Vec<String> = if create {
        vec!["worktree".into(), "add".into(), "-b".into(), branch.into(), "--".into(), path]
    } else {
        vec!["worktree".into(), "add".into(), "--".into(), path, branch.into()]
    };
    run(dir, args).map(|_| ())
}

/// Deletes a linked worktree's folder and git's note of it (#104); its branch stays. `force` throws away its
/// changes, which git otherwise refuses to.
pub fn remove_worktree(dir: &Path, path: &Path, force: bool) -> Result<()> {
    let mut args: Vec<String> = vec!["worktree".into(), "remove".into()];
    if force {
        args.push("--force".into());
    }
    args.extend(["--".into(), path.to_string_lossy().to_string()]);
    run(dir, args).map(|_| ())
}

pub fn parse_worktrees(text: &str, path: impl Fn(&str) -> PathBuf) -> Vec<Worktree> {
    let mut list: Vec<Worktree> = Vec::new();
    for line in text.lines() {
        if let Some(p) = line.strip_prefix("worktree ") {
            list.push(Worktree { path: path(p), ..Default::default() });
        } else if let Some(last) = list.last_mut() {
            if let Some(branch) = line.strip_prefix("branch ") {
                last.branch = Some(branch.to_string());
            } else if line == "bare" {
                last.is_bare = true;
            } else if line.starts_with("prunable") {
                last.is_prunable = true;
            }
        }
    }
    list
}

/// The most repositories one chosen folder adds: a folder of a hundred services and their work trees fits (#113).
pub const DISCOVERY_LIMIT: usize = 300;

/// The repository a folder the user chose stands for: the one it is in. Not a folder inside one that holds
/// repositories of its own (#111), as a folder in a home kept in git holds a workspace, or work trees of others
/// (#121): that one stands for those, as a plain folder does, and None says so. None for a plain folder too. On
/// another computer, the one it is in.
pub fn chosen_repository(directory: &Path, max_depth: usize) -> Option<PathBuf> {
    let root = repository_root(directory)?;
    if ssh::is_remote(directory) || directory.join(".git").exists() {
        return Some(root);
    }
    let own = nested_repositories(directory, max_depth).iter().any(|r| stands_alone(r, &root));
    (!own).then_some(root)
}

/// The repositories in a folder that stands for those (`chosen_repository` is None), `max_depth` levels down: in one
/// inside a repository, not that one's own work trees.
pub fn repositories_held(directory: &Path, max_depth: usize) -> Vec<PathBuf> {
    let around = repository_root(directory);
    let mut found = nested_repositories(directory, max_depth);
    found.retain(|r| around.as_ref().is_none_or(|around| stands_alone(r, around)));
    found
}

/// The repositories a folder the user chose stands for: the one it is in (`chosen_repository`), or those inside a
/// plain folder (`max_depth` levels down), each followed by the independent repositories inside it (a workspace that
/// is a repository itself, with others in it).
pub fn repositories_for(directory: &Path, max_depth: usize) -> Vec<PathBuf> {
    discover(directory, max_depth).0
}

/// `repositories_for`, and whether the folder holds more than `DISCOVERY_LIMIT`, so some were left out.
pub fn discover(directory: &Path, max_depth: usize) -> (Vec<PathBuf>, bool) {
    discover_up_to(directory, max_depth, DISCOVERY_LIMIT)
}

fn discover_up_to(directory: &Path, max_depth: usize, most: usize) -> (Vec<PathBuf>, bool) {
    fn add(repository: PathBuf, found: &mut Vec<PathBuf>, cut: &mut bool, most: usize) {
        if found.contains(&repository) {
            return;
        }
        if found.len() >= most {
            *cut = true;
            return;
        }
        found.push(repository.clone());
        for inner in repositories_inside(&repository) {
            add(inner, found, cut, most);
        }
    }
    let mut found = Vec::new();
    let mut cut = false;
    if let Some(at) = ssh::location(directory) {
        // On another computer (#13): the repository there, or — when the folder is a plain one holding several, as a
        // workspace usually is — the repositories inside it, found by asking the shell there rather than by reading a
        // disk this computer does not have. Each with those inside it (#125), as here.
        let roots = repository_root(directory).map_or_else(|| ssh::nested_repositories(&at, max_depth), |root| vec![root]);
        for repository in roots {
            add(repository, &mut found, &mut cut, most);
        }
        return (found, cut);
    }
    match chosen_repository(directory, max_depth) {
        Some(root) => add(root, &mut found, &mut cut, most),
        None => {
            for repository in repositories_held(directory, max_depth) {
                add(repository, &mut found, &mut cut, most);
            }
        }
    }
    (found, cut)
}

/// The independent repositories in a repository's work tree, by what git says of its folders: one git does not
/// track is a candidate, and an ignored one counts only when it is a repository itself, so nothing is looked for
/// inside `node_modules` and the like. Its submodules that are checked out count too (#110), as `.gitmodules` names
/// them. Not hidden folders found by looking, and not linked work trees, which belong to a repository rather than
/// stand beside it.
pub fn repositories_inside(repository: &Path) -> Vec<PathBuf> {
    if let Some(at) = ssh::location(repository) {
        return ssh::repositories_inside(&at);
    }
    let folders = |ignored: bool| -> Vec<PathBuf> {
        let mut args = vec!["ls-files", "-z", "--others", "--exclude-standard", "--directory", "--no-empty-directory"];
        if ignored {
            args.push("--ignored");
        }
        let output = cmd(repository, args).run().unwrap_or_default();
        output
            .split(|b| *b == 0)
            .filter_map(|entry| entry.strip_suffix(b"/"))
            .map(|entry| String::from_utf8_lossy(entry).into_owned())
            .filter(|path| !path.split('/').any(|part| part.starts_with('.')))
            .map(|path| path.split('/').fold(repository.to_path_buf(), |folder, part| folder.join(part)))
            .collect()
    };
    let mut found = Vec::new();
    for folder in folders(false) {
        if folder.join(".git").exists() {
            if is_independent_repository(&folder) {
                found.push(folder);
            }
        } else {
            found.extend(nested_repositories(&folder, 2).into_iter().filter(|f| is_independent_repository(f)));
        }
    }
    found.extend(folders(true).into_iter().filter(|f| is_independent_repository(f)));
    for module in submodules(repository) {
        if !found.contains(&module) {
            found.push(module);
        }
    }
    found.sort_by(|a, b| natural_cmp(&a.to_string_lossy(), &b.to_string_lossy()));
    found
}

/// The submodules of a repository that are checked out (#110), by the paths `.gitmodules` gives them; none when it
/// has no such file.
pub fn submodules(repository: &Path) -> Vec<PathBuf> {
    if !repository.join(".gitmodules").is_file() {
        return Vec::new();
    }
    let output = cmd(repository, ["config", "-z", "--file", ".gitmodules", "--get-regexp", r"^submodule\..*\.path$"]).run().unwrap_or_default();
    parse_submodule_paths(&output)
        .into_iter()
        .map(|path| path.split('/').filter(|part| !part.is_empty()).fold(repository.to_path_buf(), |folder, part| folder.join(part)))
        .filter(|folder| folder.join(".git").exists() && is_independent_repository(folder))
        .collect()
}

/// The paths in `git config -z --get-regexp` output for submodules' `path` keys: "key\nvalue" entries, NUL-separated.
pub fn parse_submodule_paths(output: &[u8]) -> Vec<String> {
    output
        .split(|b| *b == 0)
        .filter_map(|entry| {
            let text = String::from_utf8_lossy(entry);
            let (_, value) = text.split_once('\n')?;
            let value = value.trim_end_matches('/').to_string();
            (!value.is_empty()).then_some(value)
        })
        .collect()
}

/// Whether a folder is a repository of its own: `.git` is a folder, or a file that names one elsewhere
/// (`--separate-git-dir`). A linked work tree's `.git` file points into its repository's `worktrees`.
pub fn is_independent_repository(folder: &Path) -> bool {
    let dot_git = folder.join(".git");
    if dot_git.is_dir() {
        return true;
    }
    std::fs::read_to_string(&dot_git).map(|text| !text.replace('\\', "/").contains("/worktrees/")).unwrap_or(false)
}

/// Whether a repository found in a folder inside another one (`around`) stands for itself there: one of its own, or a
/// work tree linked to one elsewhere, as a folder in a workspace holds a work tree of each service (#121). The work
/// trees of `around` belong to it.
fn stands_alone(folder: &Path, around: &Path) -> bool {
    is_independent_repository(folder)
        || common_git_dir(folder).is_some_and(|own| common_git_dir(around).is_some_and(|its| own != its))
}

/// The directory a repository and its linked work trees share, by what the folder's `.git` says; None when that is
/// not there.
fn common_git_dir(folder: &Path) -> Option<PathBuf> {
    let dot_git = folder.join(".git");
    let own = if dot_git.is_dir() {
        dot_git
    } else {
        let text = std::fs::read_to_string(&dot_git).ok()?;
        resolved_path_from_git(folder, text.strip_prefix("gitdir:")?.trim())
    };
    // A work tree's own directory names the shared one, from there: "../..".
    let shared = match std::fs::read_to_string(own.join("commondir")) {
        Ok(text) => resolved_path_from_git(&own, text.trim()),
        Err(_) => own,
    };
    shared.canonicalize().ok()
}

/// Repositories directly inside a plain folder (handy for multi-repo workspaces).
pub fn nested_repositories(path: &Path, max_depth: usize) -> Vec<PathBuf> {
    let mut found = Vec::new();
    fn scan(dir: &Path, depth: usize, max_depth: usize, found: &mut Vec<PathBuf>) {
        if depth > max_depth {
            return;
        }
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        let mut dirs: Vec<PathBuf> = entries
            .filter_map(|e| e.ok())
            .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
            .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
            .map(|e| e.path())
            .collect();
        dirs.sort_by(|a, b| {
            natural_cmp(
                &a.file_name().unwrap_or_default().to_string_lossy(),
                &b.file_name().unwrap_or_default().to_string_lossy(),
            )
        });
        for entry in dirs {
            if entry.join(".git").exists() {
                found.push(entry);
            } else {
                scan(&entry, depth + 1, max_depth, found);
            }
            // One past the most a folder adds, so `discover` can tell some were left out.
            if found.len() > DISCOVERY_LIMIT {
                return;
            }
        }
    }
    scan(path, 1, max_depth, &mut found);
    found
}

// MARK: - Status

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ChangeKind {
    Modified,
    Added,
    Deleted,
    Renamed,
    Untracked,
    Conflicted,
}

impl ChangeKind {
    pub fn letter(self) -> &'static str {
        match self {
            ChangeKind::Modified => "M",
            ChangeKind::Added => "A",
            ChangeKind::Deleted => "D",
            ChangeKind::Renamed => "R",
            ChangeKind::Untracked => "U",
            ChangeKind::Conflicted => "!",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct FileChange {
    pub path: String,
    pub old_path: Option<String>,
    pub kind: ChangeKind,
    pub is_submodule: bool,
    pub additions: Option<usize>,
    pub deletions: Option<usize>,
    /// In the staging-area mode (#35), which half of the change this is: what the index has against HEAD (staged), or
    /// the working tree against the index (unstaged). None in the usual list, where it is the working tree against HEAD.
    pub stage: Option<Stage>,
    /// `git status`'s two columns: the index against HEAD (X) and the working tree against the index (Y).
    pub index_state: char,
    pub worktree_state: char,
    /// The blob the index has for the file: it changes when only the index does.
    pub index_hash: Option<String>,
    /// For a file in conflict, the sides that have it; also for one that was added since, which git takes for resolved,
    /// until the merge is done (discussion 156).
    pub conflict: Option<ConflictSides>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Stage {
    Staged,
    Unstaged,
}

/// How much of a change in the usual list the index holds already (#57).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum IndexShare {
    /// All of it: `git add` took the file as it is.
    All,
    /// Some: staged, then changed again in the working tree.
    Part,
}

impl FileChange {
    pub fn new(path: impl Into<String>, old_path: Option<String>, kind: ChangeKind) -> Self {
        FileChange {
            path: path.into(),
            old_path,
            kind,
            is_submodule: false,
            additions: None,
            deletions: None,
            stage: None,
            index_state: ' ',
            worktree_state: ' ',
            index_hash: None,
            conflict: None,
        }
    }

    pub fn is_staged(&self) -> bool {
        self.stage == Some(Stage::Staged)
    }

    /// None when nothing of it is staged, and for new and conflicted files, which the index cannot hold in part.
    pub fn index_share(&self) -> Option<IndexShare> {
        let unstageable = matches!(self.kind, ChangeKind::Untracked | ChangeKind::Conflicted);
        if self.stage.is_some() || unstageable || self.index_state == ' ' || self.index_state == '?' {
            return None;
        }
        Some(if self.worktree_state == ' ' { IndexShare::All } else { IndexShare::Part })
    }

    /// The two columns of a status entry, "." standing for no change, and the index's blob of it.
    fn set_columns(&mut self, xy: &str, hash: &str) {
        let chars: Vec<char> = xy.chars().collect();
        if chars.len() != 2 {
            return;
        }
        self.index_state = if chars[0] == '.' { ' ' } else { chars[0] };
        self.worktree_state = if chars[1] == '.' { ' ' } else { chars[1] };
        self.index_hash = Some(hash.to_string());
    }

    pub fn name(&self) -> &str {
        crate::util::file_name(&self.path)
    }

    pub fn directory(&self) -> &str {
        crate::util::parent_dir(&self.path)
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RepoStatus {
    pub branch: Option<String>,
    pub head_oid: Option<String>,
    pub upstream: Option<String>,
    pub ahead: usize,
    pub behind: usize,
    pub is_initial: bool,
    pub changes: Vec<FileChange>,
    /// The staging-area mode's two lists (#35), when they were asked for: `changes` split into what is staged and what
    /// is not, a file with both in each.
    pub staged: Vec<FileChange>,
    pub unstaged: Vec<FileChange>,
    /// `staged` then `unstaged`, the list the staging-area mode shows; `is_split` when they were asked for.
    pub split: Vec<FileChange>,
    pub is_split: bool,
    /// A merge, rebase, cherry-pick or revert that stopped for the user.
    pub operation: Option<RepoOperation>,
    /// On another computer, the linked work trees git has there (#166), as `remote::state` tells them.
    pub worktrees: Option<String>,
}

impl RepoStatus {
    pub fn conflict_count(&self) -> usize {
        self.changes.iter().filter(|c| c.kind == ChangeKind::Conflicted).count()
    }

    pub fn short_head(&self) -> String {
        self.head_oid.as_deref().map(|h| h.chars().take(7).collect()).unwrap_or_default()
    }

    /// HEAD, its branch or the branch it follows is at another commit than `before`: a commit, a checkout, a fetch, or a
    /// push, which moves no more than how far the two are apart.
    pub fn moved_since(&self, before: &RepoStatus) -> bool {
        let place = |s: &RepoStatus| (s.head_oid.clone(), s.branch.clone(), s.upstream.clone(), s.ahead, s.behind);
        place(self) != place(before)
    }
}

pub fn status(dir: &Path, git_directory: Option<&Path>) -> Result<RepoStatus> {
    status_with(dir, git_directory, false)
}

/// When the commit checked out was made, in seconds since 1970.
pub fn head_time(dir: &Path) -> Option<f64> {
    run_string(dir, ["-c", "log.showSignature=false", "log", "-1", "--format=%ct", "HEAD"]).ok()?.trim().parse().ok()
}

/// `staging`: also split the changes into staged and unstaged ones, for the staging-area mode (#35).
pub fn status_with(dir: &Path, git_directory: Option<&Path>, staging: bool) -> Result<RepoStatus> {
    let data = run(dir, ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"])?;
    let mut status = parse_status(&data);
    if let Some(gd) = git_directory {
        (status.operation, status.worktrees) = remote::state(gd);
    }
    if status.operation.is_some() {
        remote::note_added_conflicts(&mut status.changes, dir);
    }
    status.is_split = staging;
    if !status.changes.is_empty() {
        apply_numstat(&mut status, dir);
        if staging {
            let (staged, unstaged) = staging_entries(&status.changes);
            status.staged = staged;
            status.unstaged = unstaged;
            apply_staging_numstat(&mut status, dir);
            status.split = status.staged.iter().chain(status.unstaged.iter()).cloned().collect();
        }
    }
    Ok(status)
}

/// The staging-area mode's lists (#35): a change whose index differs from HEAD is staged, one whose working tree
/// differs from the index is not, and a file with both is in each. Each takes the kind of its own column.
/// New and conflicted files are unstaged.
pub fn staging_entries(changes: &[FileChange]) -> (Vec<FileChange>, Vec<FileChange>) {
    let mut staged = Vec::new();
    let mut unstaged = Vec::new();
    for change in changes {
        if matches!(change.kind, ChangeKind::Untracked | ChangeKind::Conflicted) {
            let mut item = change.clone();
            item.stage = Some(Stage::Unstaged);
            unstaged.push(item);
            continue;
        }
        let mut entry = change.clone();
        entry.additions = None;
        entry.deletions = None;
        if change.index_state != ' ' {
            let mut item = entry.clone();
            item.stage = Some(Stage::Staged);
            item.kind = match change.index_state {
                'A' | 'C' => ChangeKind::Added,
                'D' => ChangeKind::Deleted,
                'R' => ChangeKind::Renamed,
                _ => ChangeKind::Modified,
            };
            if item.kind != ChangeKind::Renamed {
                item.old_path = None;
            }
            staged.push(item);
        }
        if change.worktree_state != ' ' {
            let mut item = entry;
            item.stage = Some(Stage::Unstaged);
            item.old_path = None;
            item.kind = match change.worktree_state {
                'D' => ChangeKind::Deleted,
                // Added with `git add -N`: the index has the path, empty.
                'A' => ChangeKind::Added,
                _ => ChangeKind::Modified,
            };
            unstaged.push(item);
        }
    }
    (staged, unstaged)
}

fn apply_staging_numstat(status: &mut RepoStatus, dir: &Path) {
    // Without HEAD, `--cached` compares with nothing, as the first commit will.
    let staged = run(dir, ["diff", "--cached", "--numstat", "-z", "-M"]).map(|d| parse_numstat(&d)).unwrap_or_default();
    let unstaged = run(dir, ["diff", "--numstat", "-z"]).map(|d| parse_numstat(&d)).unwrap_or_default();
    for change in status.staged.iter_mut() {
        if let Some(&(a, d)) = staged.get(&change.path) {
            change.additions = Some(a);
            change.deletions = Some(d);
        }
    }
    for change in status.unstaged.iter_mut().filter(|c| c.kind != ChangeKind::Untracked) {
        if let Some(&(a, d)) = unstaged.get(&change.path) {
            change.additions = Some(a);
            change.deletions = Some(d);
        }
    }
}

/// Parses `git status --porcelain=v2 --branch -z`.
pub fn parse_status(data: &[u8]) -> RepoStatus {
    let mut status = RepoStatus::default();
    let tokens = split_nul(data);
    let mut i = 0;
    while i < tokens.len() {
        let token = &tokens[i];
        i += 1;
        let Some(first) = token.chars().next() else { continue };
        match first {
            '#' => {
                let parts = split_max(token, ' ', 2);
                if parts.len() < 3 {
                    continue;
                }
                match parts[1].as_str() {
                    "branch.oid" => {
                        if parts[2] == "(initial)" {
                            status.is_initial = true;
                        } else {
                            status.head_oid = Some(parts[2].clone());
                        }
                    }
                    "branch.head" => {
                        status.branch = if parts[2] == "(detached)" { None } else { Some(parts[2].clone()) };
                    }
                    "branch.upstream" => status.upstream = Some(parts[2].clone()),
                    "branch.ab" => {
                        for piece in parts[2].split(' ') {
                            if let Some(n) = piece.strip_prefix('+') {
                                status.ahead = n.parse().unwrap_or(0);
                            }
                            if let Some(n) = piece.strip_prefix('-') {
                                status.behind = n.parse().unwrap_or(0);
                            }
                        }
                    }
                    _ => {}
                }
            }
            '1' => {
                // 1 XY sub mH mI mW hH hI path
                let f = split_max(token, ' ', 8);
                if f.len() != 9 {
                    continue;
                }
                let mut c = FileChange::new(f[8].clone(), None, kind_from_xy(&f[1]));
                c.is_submodule = f[2].starts_with('S');
                c.set_columns(&f[1], &f[7]);
                status.changes.push(c);
            }
            '2' => {
                // 2 XY sub mH mI mW hH hI Xscore path <NUL> origPath
                let f = split_max(token, ' ', 9);
                let orig = tokens.get(i).cloned();
                i += 1;
                if f.len() != 10 {
                    continue;
                }
                let mut k = kind_from_xy(&f[1]);
                let mut old = orig;
                // A copy leaves the source in place, so present it as a plain addition.
                if f[8].starts_with('C') {
                    k = ChangeKind::Added;
                    old = None;
                } else if k == ChangeKind::Modified {
                    k = ChangeKind::Renamed;
                }
                let mut c = FileChange::new(f[9].clone(), old, k);
                c.is_submodule = f[2].starts_with('S');
                c.set_columns(&f[1], &f[7]);
                status.changes.push(c);
            }
            'u' => {
                // u XY sub m1 m2 m3 mW h1 h2 h3 path
                let f = split_max(token, ' ', 10);
                if f.len() != 11 {
                    continue;
                }
                let mut c = FileChange::new(f[10].clone(), None, ChangeKind::Conflicted);
                c.is_submodule = f[2].starts_with('S');
                (c.index_state, c.worktree_state) = ('U', 'U');
                // A side that deleted the file has no mode for it.
                c.conflict = Some(ConflictSides { ours: f[4] != "000000", theirs: f[5] != "000000" });
                status.changes.push(c);
            }
            '?' => {
                let mut c = FileChange::new(token.get(2..).unwrap_or("").to_string(), None, ChangeKind::Untracked);
                (c.index_state, c.worktree_state) = ('?', '?');
                status.changes.push(c);
            }
            _ => {}
        }
    }
    status.changes.sort_by(|a, b| natural_cmp(&a.path, &b.path));
    status
}

/// Collapses the index (X) and worktree (Y) columns into one HEAD-vs-worktree verdict.
fn kind_from_xy(xy: &str) -> ChangeKind {
    let chars: Vec<char> = xy.chars().collect();
    if chars.len() != 2 {
        return ChangeKind::Modified;
    }
    let (x, y) = (chars[0], chars[1]);
    if x == 'U' || y == 'U' {
        return ChangeKind::Conflicted;
    }
    if y == 'D' || x == 'D' {
        return ChangeKind::Deleted;
    }
    if x == 'A' {
        return ChangeKind::Added;
    }
    if x == 'R' {
        return ChangeKind::Renamed;
    }
    ChangeKind::Modified
}

fn apply_numstat(status: &mut RepoStatus, dir: &Path) {
    let base = if status.is_initial { EMPTY_TREE } else { "HEAD" };
    let stats = run(dir, ["diff", "--numstat", "-z", "-M", base]).map(|d| parse_numstat(&d)).unwrap_or_default();
    // On another computer (#13) one command looks at every changed file: the untracked ones' lines, and each one's
    // stamp, which tells the diff on screen that its file changed.
    let remote = ssh::is_remote(dir);
    let mut survey = HashMap::new();
    if remote {
        let paths: Vec<String> =
            status.changes.iter().filter(|c| c.kind != ChangeKind::Deleted).map(|c| c.path.clone()).collect();
        survey = host::survey(dir, &paths);
        host::remember(&survey, dir);
    }
    let counts = counts_lines_of(status.changes.iter().filter(|c| c.kind == ChangeKind::Untracked).count());
    for change in status.changes.iter_mut() {
        if let Some(&(a, d)) = stats.get(&change.path) {
            change.additions = Some(a);
            change.deletions = Some(d);
        } else if change.kind == ChangeKind::Untracked {
            // Untracked files are invisible to `git diff`; their lines are counted directly.
            let lines = if remote {
                survey.get(&change.path).and_then(|s| s.lines)
            } else {
                counts.then(|| line_count(&dir.join(&change.path))).flatten()
            };
            if let Some(lines) = lines {
                change.additions = Some(lines);
                change.deletions = Some(0);
            }
        }
    }
}

/// Whether the lines of that many untracked files are counted. Each file has to be opened and read, at every look at
/// the repository: with tens of thousands (#121) that took far longer than git's own list, which waited for it.
pub fn counts_lines_of(untracked: usize) -> bool {
    untracked <= 1000
}

/// Lines in a text file of up to 512 KB; None for anything bigger, binary or unreadable.
pub fn line_count(path: &Path) -> Option<usize> {
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() || meta.len() > 512 * 1024 {
        return None;
    }
    let data = std::fs::read(path).ok()?;
    if text_codec::looks_binary(&data) {
        return None;
    }
    Some(line_count_of(&data))
}

/// Lines as git counts them: a last line without a newline counts, a final newline adds none.
pub fn line_count_of(data: &[u8]) -> usize {
    let mut lines = data.iter().filter(|&&b| b == b'\n').count();
    if let Some(&last) = data.last() {
        if last != b'\n' {
            lines += 1;
        }
    }
    lines
}

/// Parses `git diff --numstat -z`. Renames are emitted as `a\tb\t\0old\0new\0`.
pub fn parse_numstat(data: &[u8]) -> HashMap<String, (usize, usize)> {
    let mut result = HashMap::new();
    let tokens = split_nul_keep_empty(data);
    let mut i = 0;
    while i < tokens.len() {
        let token = &tokens[i];
        i += 1;
        let f = split_max(token, '\t', 2);
        if f.len() != 3 {
            continue;
        }
        let mut path = f[2].clone();
        if path.is_empty() && i + 1 < tokens.len() {
            path = tokens[i + 1].clone();
            i += 2;
        }
        // "-" marks binary.
        if let (Ok(a), Ok(d)) = (f[0].parse::<usize>(), f[1].parse::<usize>()) {
            result.insert(path, (a, d));
        }
    }
    result
}

// MARK: - Log

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Commit {
    pub hash: String,
    pub parents: Vec<String>,
    pub author: String,
    pub email: String,
    /// Seconds since 1970.
    pub date: i64,
    pub refs: Vec<String>,
    pub subject: String,
    pub body: String,
}

impl Commit {
    pub fn short_hash(&self) -> String {
        self.hash.chars().take(7).collect()
    }

    pub fn is_merge(&self) -> bool {
        self.parents.len() > 1
    }
}

/// Someone whose commits the Log can list on their own (#58).
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash)]
pub struct LogAuthor {
    pub name: String,
    pub email: String,
    /// How many of the commits the Log lists are theirs, for the order of the menu.
    pub commits: usize,
}

impl LogAuthor {
    /// What `git log --author` matches with `--fixed-strings`: the address in its brackets, or, without one, the name
    /// and the bracket after it.
    pub fn pattern(&self) -> String {
        if self.email.is_empty() {
            format!("{} <", self.name)
        } else {
            format!("<{}>", self.email)
        }
    }

    /// The arguments that list only their commits.
    pub fn log_arguments(&self) -> Vec<String> {
        vec!["--fixed-strings".into(), format!("--author={}", self.pattern())]
    }

    /// The same person: the same address, or the same name where one has no address.
    pub fn is_same(&self, other: &LogAuthor) -> bool {
        if self.email.is_empty() || other.email.is_empty() {
            self.name == other.name
        } else {
            self.email.eq_ignore_ascii_case(&other.email)
        }
    }

    pub fn label(&self) -> &str {
        if self.name.is_empty() {
            &self.email
        } else {
            &self.name
        }
    }

    /// Whether they wrote `commit`, as `log_arguments` would pick it: by address, or by name where they have none.
    pub fn wrote(&self, commit: &Commit) -> bool {
        if self.email.is_empty() {
            commit.author == self.name
        } else {
            commit.email.eq_ignore_ascii_case(&self.email)
        }
    }
}

/// Who wrote the commits `scope` lists (HEAD's when it is empty), most commits first.
pub fn log_authors(dir: &Path, scope: &[String]) -> Vec<LogAuthor> {
    let mut args: Vec<String> = vec!["shortlog".into(), "-sne".into()];
    // Without a revision, `git shortlog` would read a log from its input.
    if scope.is_empty() {
        args.push("HEAD".into());
    } else {
        args.extend(scope.iter().cloned());
    }
    args.push("--".into());
    run_string(dir, args).map(|text| parse_shortlog(&text)).unwrap_or_default()
}

/// Parses `git shortlog -sne`: "   12\tName <address>" per author.
pub fn parse_shortlog(text: &str) -> Vec<LogAuthor> {
    let mut authors: Vec<LogAuthor> = text
        .lines()
        .filter_map(|line| {
            let (count, who) = line.split_once('\t')?;
            let commits = count.trim().parse().ok()?;
            let who = who.trim();
            match who.strip_suffix('>').and_then(|w| w.rsplit_once('<')) {
                Some((name, email)) => Some(LogAuthor { name: name.trim().to_string(), email: email.to_string(), commits }),
                None => Some(LogAuthor { name: who.to_string(), email: String::new(), commits }),
            }
        })
        .collect();
    authors.sort_by_key(|a| std::cmp::Reverse(a.commits));
    authors
}

/// Whom commits here are made as (`user.name`, `user.email`); None when neither is set.
pub fn identity(dir: &Path) -> Option<LogAuthor> {
    let read = |key: &str| {
        cmd(dir, ["config", key]).ok(&[0, 1]).run().map(|out| String::from_utf8_lossy(&out).trim().to_string()).unwrap_or_default()
    };
    let (name, email) = (read("user.name"), read("user.email"));
    (!name.is_empty() || !email.is_empty()).then_some(LogAuthor { name, email, commits: 0 })
}

/// One commit's fields, separated by 0x1f; `LOG_FORMAT` ends each record with 0x1e.
pub const LOG_FIELDS: &str = "%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%D%x1f%s";
pub const LOG_FORMAT: &str = "%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%D%x1f%s%x1e";

/// - `reference`: a full ref name (`refs/heads/x`) whose history to list instead of HEAD's. Ignored with `all_branches`.
pub fn log(
    dir: &Path,
    skip: usize,
    limit: usize,
    query: &str,
    all_branches: bool,
    reference: Option<&str>,
) -> Result<Vec<Commit>> {
    let scope: Vec<String> = if all_branches {
        vec!["--all".into()]
    } else {
        reference.map(|r| vec![r.to_string()]).unwrap_or_default()
    };
    log_scope(dir, skip, limit, query, &scope, None)
}

/// The Log of `scope`: nothing for HEAD, `--all`, a full ref name, or a range such as `["HEAD", "^refs/heads/main"]`
/// (#37). None of these can be read as another option. `author` lists only their commits (#58).
pub fn log_scope(dir: &Path, skip: usize, limit: usize, query: &str, scope: &[String], author: Option<&LogAuthor>) -> Result<Vec<Commit>> {
    let by_whom = author.map(LogAuthor::log_arguments).unwrap_or_default();
    let mut args: Vec<String> = vec![
        "log".into(),
        format!("--format={LOG_FORMAT}"),
        "--decorate=full".into(),
        format!("--skip={skip}"),
        format!("--max-count={limit}"),
        "--date-order".into(),
    ];
    args.extend(by_whom.iter().cloned());
    args.extend(scope.iter().cloned());
    let q = query.trim();
    if !q.is_empty() {
        // Match the subject/body or the author, case-insensitively.
        args.extend(["-i".into(), "--fixed-strings".into(), format!("--grep={q}")]);
    }
    let data = cmd(dir, args).ok(&[0, 128]).run()?;
    let mut commits = parse_log(&data);
    if !q.is_empty() && skip == 0 {
        // A query that looks like a hash should also find that commit; author matches are merged in too.
        if q.len() >= 4 && q.chars().all(|c| c.is_ascii_hexdigit()) {
            let mut lookup: Vec<String> = vec!["log".into(), "-1".into(), format!("--format={LOG_FORMAT}"), "--decorate=full".into()];
            lookup.extend(by_whom.iter().cloned());
            lookup.push(q.to_string());
            if let Ok(hit) = run(dir, lookup) {
                let direct = parse_log(&hit);
                commits.retain(|c| !direct.iter().any(|d| d.hash == c.hash));
                let mut merged = direct;
                merged.extend(commits);
                commits = merged;
            }
        }
        let mut author_args: Vec<String> = vec![
            "log".into(),
            format!("--format={LOG_FORMAT}"),
            "--decorate=full".into(),
            format!("--max-count={limit}"),
            "-i".into(),
            format!("--author={q}"),
        ];
        author_args.extend(scope.iter().cloned());
        // With an author picked, the query looks in their messages only.
        if let Some(Ok(by_author)) = author.is_none().then(|| run(dir, author_args)) {
            let seen: HashSet<String> = commits.iter().map(|c| c.hash.clone()).collect();
            commits.extend(parse_log(&by_author).into_iter().filter(|c| !seen.contains(&c.hash)));
            commits.sort_by_key(|c| std::cmp::Reverse(c.date));
        }
    }
    Ok(commits)
}

/// How many commits only `left` has and only `right` has (`git rev-list --left-right --count left...right`); None when
/// either cannot be resolved.
pub fn left_right_counts(left: &str, right: &str, dir: &Path) -> Option<(usize, usize)> {
    let out = run_string(dir, ["rev-list".to_string(), "--left-right".into(), "--count".into(), format!("{left}...{right}"), "--".into()]).ok()?;
    let numbers: Vec<usize> = out.split_whitespace().filter_map(|n| n.parse().ok()).collect();
    (numbers.len() == 2).then(|| (numbers[0], numbers[1]))
}

pub fn parse_log(data: &[u8]) -> Vec<Commit> {
    data.split(|&b| b == 0x1e).filter(|r| !r.is_empty()).filter_map(parse_commit).collect()
}

/// One record of `LOG_FIELDS`.
pub fn parse_commit(record: &[u8]) -> Option<Commit> {
    let fields: Vec<String> = record.split(|&b| b == 0x1f).map(|f| String::from_utf8_lossy(f).into_owned()).collect();
    if fields.len() < 7 {
        return None;
    }
    let hash = fields[0].trim().to_string();
    if hash.len() < 7 {
        return None;
    }
    let refs = fields[5].split(',').map(|r| r.trim().to_string()).filter(|r| !r.is_empty()).collect();
    Some(Commit {
        hash,
        parents: fields[1].split(' ').filter(|p| !p.is_empty()).map(str::to_string).collect(),
        author: fields[2].clone(),
        email: fields[3].clone(),
        date: fields[4].trim().parse().unwrap_or(0),
        refs,
        subject: fields[6].clone(),
        // `graph_history` reads the body too, after the subject.
        body: fields.get(7).map(|b| b.trim().to_string()).unwrap_or_default(),
    })
}

/// The newest `limit` commits `scope` lists (HEAD's when it is empty), children before parents, each with its whole
/// message: what the Git graph's search and author filter look through (#78).
pub fn graph_history(dir: &Path, scope: &[String], limit: usize) -> Result<Vec<Commit>> {
    let mut args: Vec<String> =
        vec!["log".into(), format!("--format={LOG_FIELDS}%x1f%b%x1e"), "--decorate=full".into(), format!("--max-count={limit}"), "--date-order".into()];
    args.extend(scope.iter().cloned());
    Ok(parse_log(&cmd(dir, args).ok(&[0, 128]).run()?))
}

pub fn commit_body(hash: &str, dir: &Path) -> String {
    run_string(dir, ["log", "-1", "--format=%B", hash]).map(|s| s.trim().to_string()).unwrap_or_default()
}

/// A message's first line, which a commit's card shows as its title, and the rest without the blank lines it starts
/// with (#55). Not git's subject (`%s`): that is the whole first paragraph, so a message whose list starts on the line
/// after its title would have its list in the title (#129).
pub fn message_title_and_body(message: &str) -> (String, String) {
    let text = message.replace("\r\n", "\n");
    let text = text.trim();
    let (title, rest) = text.split_once('\n').unwrap_or((text, ""));
    // The body's own indentation stays: only whole blank lines go.
    let mut body = rest;
    while let Some((line, after)) = body.split_once('\n') {
        if !line.trim().is_empty() {
            break;
        }
        body = after;
    }
    if body.trim().is_empty() {
        body = "";
    }
    (title.trim().to_string(), body.to_string())
}

/// Files touched by a commit, compared against its first parent (or the empty tree for a root commit).
pub fn commit_files(commit: &Commit, dir: &Path) -> Result<Vec<FileChange>> {
    let base = commit.parents.first().map(String::as_str).unwrap_or(EMPTY_TREE);
    let names = run(dir, ["diff", "--name-status", "-z", "-M", base, &commit.hash])?;
    let stats = run(dir, ["diff", "--numstat", "-z", "-M", base, &commit.hash]).map(|d| parse_numstat(&d)).unwrap_or_default();
    let mut changes = parse_name_status(&names);
    for c in changes.iter_mut() {
        if let Some(&(a, d)) = stats.get(&c.path) {
            c.additions = Some(a);
            c.deletions = Some(d);
        }
    }
    Ok(changes)
}

/// Parses `git diff --name-status -z`: `M\0path\0`, `R100\0old\0new\0`.
pub fn parse_name_status(data: &[u8]) -> Vec<FileChange> {
    let tokens = split_nul(data);
    let mut changes = Vec::new();
    let mut i = 0;
    while i < tokens.len() {
        let code = &tokens[i];
        i += 1;
        let Some(letter) = code.chars().next() else { break };
        if i >= tokens.len() {
            break;
        }
        match letter {
            'R' => {
                if i + 1 >= tokens.len() {
                    break;
                }
                changes.push(FileChange::new(tokens[i + 1].clone(), Some(tokens[i].clone()), ChangeKind::Renamed));
                i += 2;
            }
            'C' => {
                if i + 1 >= tokens.len() {
                    break;
                }
                changes.push(FileChange::new(tokens[i + 1].clone(), None, ChangeKind::Added));
                i += 2;
            }
            'A' => {
                changes.push(FileChange::new(tokens[i].clone(), None, ChangeKind::Added));
                i += 1;
            }
            'D' => {
                changes.push(FileChange::new(tokens[i].clone(), None, ChangeKind::Deleted));
                i += 1;
            }
            'U' => {
                changes.push(FileChange::new(tokens[i].clone(), None, ChangeKind::Conflicted));
                i += 1;
            }
            _ => {
                changes.push(FileChange::new(tokens[i].clone(), None, ChangeKind::Modified));
                i += 1;
            }
        }
    }
    changes.sort_by(|a, b| natural_cmp(&a.path, &b.path));
    changes
}

/// Blob contents at `rev:path`, or None when the path does not exist in that revision.
pub fn blob(rev: &str, path: &str, dir: &Path) -> Option<Vec<u8>> {
    run(dir, ["cat-file".to_string(), "blob".to_string(), format!("{rev}:{path}")]).ok()
}

/// How long to wait before each further try at something that may be held for a moment, by what writes or scans it.
pub(crate) const RETRY_PAUSES: [Duration; 3] = [Duration::from_millis(40), Duration::from_millis(120), Duration::from_millis(360)];

/// `blob` for a diff, which must not take a version it could not read for one that is not there: the whole file would
/// show as new (#172). None when `rev` has no file at `path`; git failing at it is an error, after a few tries, as it does
/// at times while something else writes to the repository.
pub fn read_blob(rev: &str, path: &str, dir: &Path) -> Result<Option<Vec<u8>>> {
    let mut pauses = RETRY_PAUSES.iter();
    loop {
        let error = match run(dir, ["cat-file".to_string(), "blob".to_string(), format!("{rev}:{path}")]) {
            Ok(data) => return Ok(Some(data)),
            Err(error) => error,
        };
        // The other computer (#13) was not reached: its connection has tries of its own.
        if ssh::is_remote(dir) && matches!(error, Error::Spawn(_)) {
            return Err(error);
        }
        if let Ok(false) = has_file(rev, path, dir) {
            return Ok(None);
        }
        match pauses.next() {
            Some(pause) => std::thread::sleep(*pause),
            None => return Err(error),
        }
    }
}

/// Whether `rev` lists a file at `path`: not a folder, nor a submodule.
fn has_file(rev: &str, path: &str, dir: &Path) -> Result<bool> {
    let listed = match rev.strip_prefix(':') {
        // The index, or what a conflict has there: "100644 <hash> <stage>\t<path>".
        Some(_) => run_string(dir, ["ls-files", "-s", "-z", "--", &format!(":(top,literal){path}")])?,
        None => run_string(dir, ["ls-tree", "--full-tree", "-z", rev, "--", path])?,
    };
    Ok(listed.split('\0').filter_map(|entry| entry.split_once('\t')).any(|(entry, name)| {
        let in_stage = rev.strip_prefix(':').is_none_or(|stage| entry.ends_with(&format!(" {stage}")));
        name == path && in_stage && (entry.starts_with("100") || entry.starts_with("120"))
    }))
}

/// Every tracked and untracked-but-not-ignored file, relative to the repository root. A file whose deletion is staged is
/// no longer in the index but is still a change: it is listed too, as one deleted only on disk is.
pub fn list_files(dir: &Path) -> Vec<String> {
    let Ok(data) = run(dir, ["ls-files", "-z", "--cached", "--others", "--exclude-standard"]) else {
        return Vec::new();
    };
    let deleted = run(dir, ["diff", "--cached", "--name-only", "--diff-filter=D", "-M", "-z"]).unwrap_or_default();
    let mut seen = HashSet::new();
    let mut files = Vec::new();
    for token in data.split(|&b| b == 0).chain(deleted.split(|&b| b == 0)).filter(|t| !t.is_empty()) {
        let path = String::from_utf8_lossy(token).into_owned();
        if seen.insert(path.clone()) {
            files.push(path);
        }
    }
    files
}

/// What `.gitignore` and the other exclude files leave out, relative to the repository root. A folder an ignore pattern
/// matches is listed once, with a trailing slash, rather than file by file: `node_modules/` costs one line.
/// (`ls-files --ignored --directory` would miss an ignored file inside an untracked folder; `status` does not.)
pub fn list_ignored(dir: &Path) -> Vec<String> {
    let args = ["status", "--porcelain", "-z", "--ignored=matching", "--untracked-files=normal", "--no-renames", "--ignore-submodules=all"];
    let Ok(data) = run(dir, args) else { return Vec::new() };
    data.split(|&b| b == 0).filter_map(|t| t.strip_prefix(b"!! ")).map(|t| String::from_utf8_lossy(t).into_owned()).collect()
}

// MARK: - Grep

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct GrepHit {
    pub path: String,
    pub line: usize,
    pub column: usize,
    pub text: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GrepOptions {
    pub case_sensitive: bool,
    pub whole_word: bool,
    pub regex: bool,
    pub file_mask: String,
}

/// Streams `git grep` matches. Covers tracked and untracked files while honouring .gitignore.
pub fn grep(
    pattern: &str,
    options: &GrepOptions,
    dir: &Path,
    limit: usize,
    cancel: Option<&CancelToken>,
    mut on_hits: impl FnMut(Vec<GrepHit>),
) -> Result<()> {
    let mut args: Vec<String> =
        ["grep", "-n", "--column", "-I", "--untracked", "--null", "--no-color"].iter().map(|s| s.to_string()).collect();
    args.push(if options.regex { "-E".into() } else { "-F".into() });
    if !options.case_sensitive {
        args.push("-i".into());
    }
    if options.whole_word {
        args.push("-w".into());
    }
    args.push("-e".into());
    args.push(pattern.to_string());
    let masks: Vec<&str> =
        options.file_mask.split([',', ' ', ';']).filter(|m| !m.is_empty()).collect();
    if !masks.is_empty() {
        args.push("--".into());
        for m in masks {
            args.push(if m.contains('*') || m.contains('/') { m.to_string() } else { format!("*{m}*") });
        }
    }
    let mut pending: Vec<u8> = Vec::new();
    let mut total = 0usize;
    let mut c = cmd(dir, args);
    if let Some(t) = cancel {
        c = c.cancel(t);
    }
    c.stream(|chunk| {
        pending.extend_from_slice(chunk);
        let mut hits = Vec::new();
        // Records are newline-terminated; hold back a trailing partial record for the next chunk.
        let mut cursor = 0;
        while let Some(nl) = pending[cursor..].iter().position(|&b| b == b'\n') {
            let record = &pending[cursor..cursor + nl];
            cursor += nl + 1;
            if let Some(hit) = parse_grep_record(record) {
                hits.push(hit);
                total += 1;
                if total >= limit {
                    break;
                }
            }
        }
        pending.drain(..cursor);
        if !hits.is_empty() {
            on_hits(hits);
        }
        total < limit
    })
}

/// One `--null` record: `path\0line\0column\0text`.
pub fn parse_grep_record(record: &[u8]) -> Option<GrepHit> {
    let mut parts = record.splitn(4, |&b| b == 0);
    let path = parts.next()?;
    let line: usize = std::str::from_utf8(parts.next()?).ok()?.parse().ok()?;
    let column: usize = std::str::from_utf8(parts.next()?).ok()?.parse().ok()?;
    let mut text = parts.next()?;
    if text.last() == Some(&b'\r') {
        text = &text[..text.len() - 1];
    }
    // Minified files can put megabytes on one line; keep only a window around the match.
    let mut col = column;
    if text.len() > 400 {
        let start = column.saturating_sub(1).saturating_sub(120);
        let end = text.len().min(start + 400);
        text = &text[start..end];
        col = column - start;
    }
    Some(GrepHit {
        path: String::from_utf8_lossy(path).into_owned(),
        line,
        column: col,
        text: String::from_utf8_lossy(text).into_owned(),
    })
}

#[cfg(test)]
mod tests {

    /// A program git started that outlives it holds its output: stopping ends that one too, on every system.
    #[test]
    fn stopping_git_ends_what_it_started() {
        let dir = tempfile::tempdir().unwrap();
        let (token, at) = (super::CancelToken::new(), dir.path().to_path_buf());
        let stop = token.clone();
        // On a Mac only the program named is ended, and there DiffCode is another program.
        let script = if cfg!(target_os = "macos") { "alias.wait=!exec sleep 30" } else { "alias.wait=!sleep 30 & sleep 30" };
        let work = std::thread::spawn(move || super::cmd(&at, ["-c", script, "wait"]).cancel(&stop).run());
        std::thread::sleep(std::time::Duration::from_millis(1500));
        let stopped = std::time::Instant::now();
        token.cancel();
        assert!(matches!(work.join().unwrap(), Err(super::Error::Cancelled)));
        assert!(stopped.elapsed().as_secs() < 5, "{:?}", stopped.elapsed());
    }

    /// MSYS2's git (#118): known by the runtime beside it, its root two folders up from `usr\bin` (Cygwin's one up from
    /// `bin`); Git for Windows' git.exe has no runtime beside it.
    #[test]
    fn msys2_and_cygwin_gits_are_told_from_git_for_windows() {
        use super::PosixGit;
        let dir = tempfile::tempdir().unwrap();
        let make = |bin: &str, runtime: Option<&str>| {
            let bin = dir.path().join(bin);
            std::fs::create_dir_all(&bin).unwrap();
            std::fs::write(bin.join("git.exe"), "").unwrap();
            if let Some(runtime) = runtime {
                std::fs::write(bin.join(runtime), "").unwrap();
            }
            bin.join("git.exe")
        };
        let msys = PosixGit::of(&make("msys64/usr/bin", Some("msys-2.0.dll"))).expect("MSYS2's git");
        assert_eq!(msys.root, dir.path().join("msys64"));
        assert_eq!(msys.drives, "/");
        let cygwin = PosixGit::of(&make("cygwin64/bin", Some("cygwin1.dll"))).expect("Cygwin's git");
        assert_eq!((cygwin.root, cygwin.drives), (dir.path().join("cygwin64"), "/cygdrive/"));
        assert_eq!(PosixGit::of(&make("Git/cmd", None)), None);
        assert_eq!(PosixGit::of(&make("Git/mingw64/bin", None)), None);
        assert_eq!(PosixGit::of(Path::new("git.exe")), None, "not found, left to the PATH");
    }

    /// What it prints is put as Windows has it (#118): drives, its own folders, UNC shares; relative paths only get
    /// native separators.
    #[test]
    fn paths_msys2_git_prints_are_put_as_windows_has_them() {
        use super::PosixGit;
        let msys = PosixGit { root: PathBuf::from(r"C:\msys64"), drives: "/" };
        assert_eq!(msys.windows_path("/d/Dev/uitest/repo"), PathBuf::from(r"D:\Dev\uitest\repo"));
        assert_eq!(msys.windows_path("/c"), PathBuf::from(r"C:\"));
        assert_eq!(msys.windows_path("/c/"), PathBuf::from(r"C:\"));
        assert_eq!(msys.windows_path("/d/Dev/repo/.git/worktrees/wt/index"), PathBuf::from(r"D:\Dev\repo\.git\worktrees\wt\index"));
        assert_eq!(msys.windows_path("/cygdrive/e/work"), PathBuf::from(r"E:\work"));
        assert_eq!(msys.windows_path("/home/me/app"), Path::new(r"C:\msys64").join(r"home\me\app"));
        assert_eq!(msys.windows_path("/tmp"), Path::new(r"C:\msys64").join("tmp"));
        assert_eq!(msys.windows_path("//server/share/app"), PathBuf::from(r"\\server\share\app"));
        assert_eq!(msys.windows_path(".git/index"), PathBuf::from(r".git\index"));
        let cygwin = PosixGit { root: PathBuf::from(r"C:\cygwin64"), drives: "/cygdrive/" };
        assert_eq!(cygwin.windows_path("/cygdrive/c/work/app"), PathBuf::from(r"C:\work\app"));
        assert_eq!(cygwin.windows_path("/c/work"), Path::new(r"C:\cygwin64").join(r"c\work"), "a folder named c in its root");
    }

    /// Each argument in double quotes, `\` and `"` escaped: what MSYS2's runtime took as it is in every case measured.
    #[test]
    fn arguments_for_msys2_git_are_quoted_as_its_runtime_reads_them() {
        use super::PosixGit;
        assert_eq!(PosixGit::quoted("main^{commit}"), r#""main^{commit}""#);
        assert_eq!(PosixGit::quoted(""), r#""""#);
        assert_eq!(PosixGit::quoted(r#"a"b"#), r#""a\"b""#);
        assert_eq!(PosixGit::quoted(r"C:\dir with space\"), r#""C:\\dir with space\\""#);
        assert_eq!(PosixGit::quoted(r"\\server\share"), r#""\\\\server\\share""#);
        assert_eq!(PosixGit::quoted("\u{4e2d}\u{6587} it's"), "\"\u{4e2d}\u{6587} it's\"");
    }

    /// main: Initial import, Add billing, Fix crash; feature (checked out) forked after the first with Add login,
    /// Polish login (#37).
    fn forked() -> tempfile::TempDir {
        use crate::working_tree::tests::{repo, sh};
        let dir = repo();
        let root = dir.path();
        let commit = |file: &str, message: &str| {
            std::fs::write(root.join(file), format!("{message}\n")).unwrap();
            sh(root, &["add", "-A"]);
            sh(root, &["commit", "-q", "-m", message]);
        };
        commit("a.txt", "Initial import");
        sh(root, &["branch", "feature"]);
        commit("b.txt", "Add billing");
        commit("c.txt", "Fix crash");
        sh(root, &["checkout", "-q", "feature"]);
        commit("d.txt", "Add login");
        commit("e.txt", "Polish login");
        dir
    }

    #[test]
    fn each_side_of_a_comparison_counts_the_commits_the_other_does_not_have() {
        if !is_available() {
            return;
        }
        let dir = forked();
        assert_eq!(left_right_counts("refs/heads/main", "HEAD", dir.path()), Some((2, 2)));
        assert_eq!(left_right_counts("refs/heads/nope", "HEAD", dir.path()), None);
    }

    #[test]
    fn the_log_lists_one_side_of_a_comparison() {
        if !is_available() {
            return;
        }
        let dir = forked();
        let subjects = |scope: &[&str], query: &str| -> Vec<String> {
            let scope: Vec<String> = scope.iter().map(|s| s.to_string()).collect();
            log_scope(dir.path(), 0, 50, query, &scope, None).unwrap().into_iter().map(|c| c.subject).collect()
        };
        assert_eq!(subjects(&["HEAD", "^refs/heads/main"], ""), ["Polish login", "Add login"]);
        assert_eq!(subjects(&["refs/heads/main", "^HEAD"], ""), ["Fix crash", "Add billing"]);
        assert_eq!(subjects(&["refs/heads/main", "^HEAD"], "crash"), ["Fix crash"]);
    }

    use super::*;

    /// New Worktree… and Remove Worktree (#104): a new branch or one already there checked out beside the repository;
    /// a worktree with changes removed only when forced, its branch kept.
    #[test]
    fn worktrees_are_added_and_removed() {
        if !is_available() {
            return;
        }
        let dir = forked();
        let root = dir.path();
        let base = tempfile::tempdir().unwrap();
        let fresh = base.path().join("cart-coupons");
        add_worktree(root, &fresh, "cart/coupons", true).unwrap();
        let other = base.path().join("main-copy");
        add_worktree(root, &other, "main", false).unwrap();
        let branches = checked_out_branches(root);
        assert!(branches.contains("refs/heads/cart/coupons") && branches.contains("refs/heads/main"));
        assert!(fresh.join("a.txt").exists());
        // Git checks a branch out in one worktree only.
        assert!(add_worktree(root, &base.path().join("again"), "main", false).is_err());
        std::fs::write(other.join("new.txt"), "draft\n").unwrap();
        assert!(remove_worktree(root, &other, false).is_err());
        assert!(other.exists());
        remove_worktree(root, &other, true).unwrap();
        assert!(!other.exists());
        remove_worktree(root, &fresh, false).unwrap();
        assert_eq!(worktrees(root).len(), 1);
        assert!(run_string(root, ["branch", "--list", "cart/coupons"]).unwrap().contains("cart/coupons"));
    }

    #[test]
    fn work_trees_are_read_from_git() {
        let text = "worktree /w/ws\nHEAD 4d15\nbranch refs/heads/main\n\nworktree /w/ws-fix\nHEAD 4d15\nbranch refs/heads/fix\n\n\
worktree /w/gone\nHEAD 4d15\ndetached\nprunable gitdir file points to non-existent location\n\nworktree /w/bare\nbare\n";
        let list = parse_worktrees(text, |p| PathBuf::from(normalize_git_path(p)));
        assert_eq!(list.len(), 4);
        assert_eq!(list[1].branch.as_deref(), Some("refs/heads/fix"));
        assert!(list[2].is_prunable && list[2].branch.is_none());
        assert!(list[3].is_bare);
    }

    /// Issue #7: a repository git refuses (here one it takes for another user's) says why, instead of "none there".
    #[test]
    fn a_refused_repository_says_why() {
        if !is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let repository = dir.path().join("repository");
        let plain = dir.path().join("plain");
        std::fs::create_dir_all(&repository).unwrap();
        std::fs::create_dir_all(&plain).unwrap();
        cmd(&repository, ["init", "-q"]).run().unwrap();
        // Without the machine's own settings: GitHub's Windows runners trust every folder (`safe.directory = *`).
        let empty = dir.path().join("empty.gitconfig");
        std::fs::write(&empty, "").unwrap();
        let empty = empty.to_string_lossy().into_owned();
        let isolated = [("GIT_CONFIG_NOSYSTEM", "1"), ("GIT_CONFIG_GLOBAL", empty.as_str()), ("GIT_TEST_ASSUME_DIFFERENT_OWNER", "1")];
        let refused = refusal(&repository, &isolated).expect("refused");
        assert!(refused.message.starts_with("detected dubious ownership"), "{refused:?}");
        assert!(refused.trust_command.unwrap().starts_with("git config --global --add safe.directory"));
        // A repository git takes, and a folder that is none, have nothing to explain.
        assert_eq!(refusal(&repository, &[]), None);
        assert_eq!(refusal(&plain, &[]), None);
        assert_eq!(parse_refusal("fatal: something else went wrong\r\n").map(|r| r.message), Some("something else went wrong".into()));
    }

    /// Issue #5: a workspace that is a repository itself, with others in it.
    #[test]
    fn a_repository_brings_the_repositories_inside_it() {
        if !is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        let workspace = base.join("workspace");
        let git = |at: &Path, args: &[&str]| {
            std::fs::create_dir_all(at).unwrap();
            let identity = ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"];
            cmd(at, identity.iter().chain(args).copied()).run().unwrap();
        };
        std::fs::create_dir_all(workspace.join("docs")).unwrap();
        git(&workspace, &["init", "-q", "-b", "main"]);
        std::fs::write(workspace.join(".gitignore"), "api/\nweb/\nnode_modules/\nvendor/\n").unwrap();
        std::fs::write(workspace.join("docs").join("readme.md"), "# Docs\n").unwrap();
        git(&workspace, &["add", "-A"]);
        git(&workspace, &["commit", "-q", "-m", "Workspace"]);
        let repository = |path: &str| git(&path.split('/').fold(workspace.clone(), |p, part| p.join(part)), &["init", "-q", "-b", "main"]);
        // Ignored repositories, one not ignored below a tracked folder, one below an untracked folder.
        for path in ["api", "web", "docs/handbook", "tools/deep/thing"] {
            repository(path);
        }
        // A repository inside a repository found, and one in a folder that one ignores.
        std::fs::write(workspace.join("api").join(".gitignore"), "build/\n").unwrap();
        for path in ["api/services/core", "api/build"] {
            repository(path);
        }
        // Not looked for: below an ignored folder that is no repository, in a hidden folder, a linked work tree.
        for path in ["vendor/dependency", "node_modules/package", ".cache/clone"] {
            repository(path);
        }
        git(&workspace, &["worktree", "add", "-q", "linked", "-b", "linked"]);

        let names = |found: Vec<PathBuf>| -> Vec<String> {
            found
                .iter()
                .map(|p| p.canonicalize().unwrap().strip_prefix(&base).unwrap().to_string_lossy().replace('\\', "/"))
                .collect()
        };
        let expected = [
            "workspace",
            "workspace/api",
            "workspace/api/build",
            "workspace/api/services/core",
            "workspace/docs/handbook",
            "workspace/tools/deep/thing",
            "workspace/web",
        ];
        assert_eq!(names(repositories_for(&workspace, 3)), expected);
        // A folder in it that holds a repository of its own stands for that one, as a plain folder does (#111).
        assert_eq!(names(repositories_for(&workspace.join("docs"), 3)), ["workspace/docs/handbook"]);
        assert_eq!(names(repositories_for(&base, 3)), expected);
        assert_eq!(names(repositories_for(&workspace.join("web"), 3)), ["workspace/web"]);

        // On another computer (#125) the same ones, looked for there.
        #[cfg(unix)]
        {
            crate::ssh::tests::stand_in();
            repository("tools/it's (new)/x y");
            let target = crate::ssh::Target::parse("test@stand-in-inside").unwrap();
            let there = |path: &Path| ssh::Location { target: target.clone(), path: path.to_string_lossy().into_owned() }.to_path();
            let found = |path: &Path| names(repositories_for(&there(path), 3).iter().map(|p| PathBuf::from(ssh::location(p).unwrap().path)).collect());
            let mut expected = expected.to_vec();
            expected.insert(6, "workspace/tools/it's (new)/x y");
            assert_eq!(found(&workspace), expected);
            assert_eq!(names(repositories_for(&workspace, 3)), expected);
            // A plain folder there also lists the linked work trees in it, which nothing else lists there.
            let all = found(&base);
            assert!(expected.iter().all(|path| all.contains(&path.to_string())), "{all:?}");
            assert!(all.contains(&"workspace/linked".to_string()), "{all:?}");
            assert_eq!(found(&workspace.join("web")), ["workspace/web"]);
        }
    }

    /// A folder with more repositories than one adds (#113): the first ones, in name order, and word that some were
    /// left out; none is said to be when they all fit.
    #[test]
    fn a_folder_with_more_repositories_than_one_adds_says_so() {
        if !is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        for name in ["svc-1", "svc-2", "svc-3", "svc-4", "svc-10"] {
            let at = base.join(name);
            std::fs::create_dir_all(&at).unwrap();
            cmd(&at, ["init", "-q", "-b", "main"]).run().unwrap();
        }
        let names = |list: &[PathBuf]| list.iter().map(|p| p.file_name().unwrap().to_string_lossy().into_owned()).collect::<Vec<_>>();
        let (some, cut) = discover_up_to(&base, 2, 3);
        assert_eq!((names(&some), cut), (vec!["svc-1".to_string(), "svc-2".into(), "svc-3".into()], true));
        let (all, cut) = discover_up_to(&base, 2, 5);
        assert_eq!((all.len(), cut), (5, false));
        assert_eq!(discover(&base, 2), (all, false));
    }

    /// Issue #111: a folder inside a repository, not its top, that holds repositories of its own stands for those, as
    /// a plain folder does; one that holds none, and the repository's top, stand for the repository.
    #[test]
    fn a_folder_inside_a_repository_stands_for_the_repositories_it_holds() {
        if !is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        let home = base.join("home");
        let init = |at: &Path| {
            std::fs::create_dir_all(at).unwrap();
            cmd(at, ["init", "-q", "-b", "main"]).run().unwrap();
        };
        // A home kept in git, a workspace two folders down in it with two repositories, and a plain folder beside it.
        init(&home);
        let workspace = home.join("code").join("workspace");
        init(&workspace.join("api"));
        init(&workspace.join("web"));
        std::fs::create_dir_all(home.join("code").join("notes")).unwrap();

        let same = |found: Option<PathBuf>, expected: &Path| found.is_some_and(|f| f.canonicalize().unwrap() == expected);
        assert_eq!(chosen_repository(&workspace, 3), None);
        assert!(same(chosen_repository(&home.join("code").join("notes"), 3), &home));
        assert!(same(chosen_repository(&home, 3), &home));
        assert!(same(chosen_repository(&workspace.join("api"), 3), &workspace.join("api")));
        assert_eq!(chosen_repository(&base, 3), None);

        let names = |found: Vec<PathBuf>| -> Vec<String> {
            found
                .iter()
                .map(|p| p.canonicalize().unwrap().strip_prefix(&base).unwrap().to_string_lossy().replace('\\', "/"))
                .collect()
        };
        assert_eq!(names(repositories_for(&workspace, 3)), ["home/code/workspace/api", "home/code/workspace/web"]);
        assert_eq!(names(repositories_for(&home.join("code").join("notes"), 3))[0], "home");
    }

    /// #121: a folder in a repository holding work trees of others, one of each service, stands for those, as it does
    /// for clones; the repository's own work trees belong to it, also where it is a linked work tree itself.
    #[test]
    fn a_folder_inside_a_repository_stands_for_the_work_trees_of_others() {
        if !is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        // From the folder above, by a relative path: a full one on Windows is `\\?\C:\…`, which git may not take.
        let git = |at: &Path, args: &[&str]| {
            let identity = ["-c", "user.name=Test Author", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"];
            cmd(at, identity.iter().chain(args).copied()).run().unwrap();
        };
        let repository = |name: &str| {
            let at = base.join(name);
            std::fs::create_dir_all(&at).unwrap();
            git(&at, &["init", "-q", "-b", "main"]);
            git(&at, &["commit", "-q", "--allow-empty", "-m", "First"]);
            at
        };
        let (outer, api, web) = (repository("outer"), repository("api"), repository("web"));
        git(&api, &["worktree", "add", "-q", "../outer/groups/feature/api", "-b", "feature"]);
        git(&web, &["worktree", "add", "-q", "../outer/groups/feature/web", "-b", "feature"]);
        git(&outer, &["worktree", "add", "-q", "groups/own/hotfix", "-b", "hotfix"]);
        let names = |found: Vec<PathBuf>| -> Vec<String> {
            found
                .iter()
                .map(|p| p.canonicalize().unwrap().strip_prefix(&base).unwrap().to_string_lossy().replace('\\', "/"))
                .collect()
        };
        let groups = outer.join("groups");
        let (feature, own) = (groups.join("feature"), groups.join("own"));
        assert_eq!(chosen_repository(&feature, 3), None);
        assert_eq!(names(repositories_for(&feature, 3)), ["outer/groups/feature/api", "outer/groups/feature/web"]);
        // The repository's own work tree beside them is not taken along, and alone it stands for the repository.
        assert_eq!(names(repositories_for(&groups, 3)), ["outer/groups/feature/api", "outer/groups/feature/web"]);
        assert_eq!(names(chosen_repository(&own, 3).into_iter().collect()), ["outer"]);
        assert_eq!(names(chosen_repository(&outer, 3).into_iter().collect()), ["outer"]);
        assert_eq!(names(chosen_repository(&feature.join("api"), 3).into_iter().collect()), ["outer/groups/feature/api"]);

        // In a linked work tree of the outer one: its repository's work trees belong there, those of others do not.
        let hotfix = own.join("hotfix");
        git(&outer, &["worktree", "add", "-q", "groups/own/hotfix/near/second", "-b", "second"]);
        assert_eq!(names(chosen_repository(&hotfix.join("near"), 3).into_iter().collect()), ["outer/groups/own/hotfix"]);
        git(&api, &["worktree", "add", "-q", "../outer/groups/own/hotfix/near/api", "-b", "near"]);
        assert_eq!(names(repositories_for(&hotfix.join("near"), 3)), ["outer/groups/own/hotfix/near/api"]);

        // Git can be told to write these paths relative to the work tree (`worktree.useRelativePaths`).
        std::fs::write(feature.join("api").join(".git"), "gitdir: ../../../../api/.git/worktrees/api\n").unwrap();
        std::fs::remove_dir_all(feature.join("web")).unwrap();
        assert_eq!(names(repositories_for(&feature, 3)), ["outer/groups/feature/api"]);
        // One whose repository is gone is nothing to open.
        std::fs::write(feature.join("api").join(".git"), "gitdir: ../../../../gone/.git/worktrees/api\n").unwrap();
        assert_eq!(names(chosen_repository(&feature, 3).into_iter().collect()), ["outer"]);

        // A plain folder lists the work trees in it as before, beside the repositories.
        git(&api, &["worktree", "add", "-q", "../api-hotfix", "-b", "hotfix"]);
        assert_eq!(names(repositories_for(&base, 1)), ["api", "api-hotfix", "outer", "web"]);
    }

    /// Issue #110: a repository's submodules that are checked out are found inside it; one not checked out is not.
    #[test]
    fn a_repository_brings_its_submodules() {
        if !is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        let git = |at: &Path, args: &[&str]| {
            std::fs::create_dir_all(at).unwrap();
            let identity = ["-c", "user.name=Test Author", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"];
            cmd(at, identity.iter().chain(args).copied()).run().unwrap();
        };
        let library = base.join("library");
        git(&library, &["init", "-q", "-b", "main"]);
        std::fs::write(library.join("lib.txt"), "lib\n").unwrap();
        git(&library, &["add", "-A"]);
        git(&library, &["commit", "-q", "-m", "Library"]);
        let app = base.join("app");
        git(&app, &["init", "-q", "-b", "main"]);
        // Relative to the repository, which has no remote: a full path on Windows is `\\?\C:\…`, which git cannot clone.
        git(&app, &["submodule", "add", "-q", "../library", "libs/x"]);
        git(&app, &["submodule", "add", "-q", "../library", "libs/y"]);
        git(&app, &["commit", "-q", "-m", "Submodules"]);
        // One left out of the work tree: its folder stays, empty.
        git(&app, &["submodule", "deinit", "-q", "-f", "libs/y"]);

        assert_eq!(parse_submodule_paths(b"submodule.x.path\nlibs/x\0submodule.y.path\nlibs/y\0"), ["libs/x", "libs/y"]);
        let found: Vec<PathBuf> = repositories_inside(&app).iter().map(|p| p.canonicalize().unwrap()).collect();
        assert_eq!(found, [app.join("libs").join("x")]);
        #[cfg(unix)]
        {
            crate::ssh::tests::stand_in();
            let at = ssh::Location { target: crate::ssh::Target::parse("test@stand-in-inside").unwrap(), path: app.to_string_lossy().into_owned() };
            assert_eq!(repositories_inside(&at.to_path()), [at.sibling(&format!("{}/libs/x", app.display()))]);
        }
        let all: Vec<PathBuf> = repositories_for(&app, 3).iter().map(|p| p.canonicalize().unwrap()).collect();
        assert_eq!(all, [app.clone(), app.join("libs").join("x")]);
    }

    /// A file dropped on the window: the repository it is in and its path there; none outside one or in `.git`.
    #[test]
    fn a_file_is_found_in_its_repository() {
        if !is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        let repo = base.join("shop");
        std::fs::create_dir_all(repo.join("docs").join("plans")).unwrap();
        cmd(&repo, ["init", "-q", "-b", "main"]).run().unwrap();
        std::fs::write(repo.join("docs").join("plans").join("plan.md"), "# Plan\n").unwrap();
        std::fs::write(repo.join("README.md"), "# Shop\n").unwrap();
        std::fs::write(base.join("design.md"), "# Design\n").unwrap();

        let found = |file: PathBuf| file_in_repository(&file).map(|(root, path)| (root.canonicalize().unwrap(), path));
        assert_eq!(found(repo.join("docs").join("plans").join("plan.md")), Some((repo.clone(), "docs/plans/plan.md".to_string())));
        assert_eq!(found(repo.join("README.md")), Some((repo.clone(), "README.md".to_string())));
        assert_eq!(found(base.join("design.md")), None);
        assert_eq!(found(repo.join(".git").join("HEAD")), None);
    }

    #[test]
    fn parses_porcelain_v2() {
        let data = b"# branch.oid abc123\0# branch.head main\0# branch.upstream origin/main\0# branch.ab +2 -1\0\
1 .M N... 100644 100644 100644 aaa bbb src/b.kt\0\
2 R. N... 100644 100644 100644 aaa bbb R100 new.kt\0old.kt\0\
u UU N... 100644 100644 100644 100644 a b c conflict.txt\0\
? untracked file.txt\0";
        let s = parse_status(data);
        assert_eq!(s.branch.as_deref(), Some("main"));
        assert_eq!(s.head_oid.as_deref(), Some("abc123"));
        assert_eq!((s.ahead, s.behind), (2, 1));
        let kinds: Vec<_> = s.changes.iter().map(|c| (c.path.as_str(), c.kind)).collect();
        assert_eq!(
            kinds,
            vec![
                ("conflict.txt", ChangeKind::Conflicted),
                ("new.kt", ChangeKind::Renamed),
                ("src/b.kt", ChangeKind::Modified),
                ("untracked file.txt", ChangeKind::Untracked),
            ]
        );
        assert_eq!(s.changes[1].old_path.as_deref(), Some("old.kt"));
    }

    #[test]
    fn parses_numstat_with_renames() {
        let data = b"3\t1\ta.kt\0-\t-\timg.png\0" as &[u8];
        let mut v = data.to_vec();
        v.extend_from_slice(b"2\t0\t\0old.kt\0new.kt\0");
        let m = parse_numstat(&v);
        assert_eq!(m.get("a.kt"), Some(&(3, 1)));
        assert_eq!(m.get("new.kt"), Some(&(2, 0)));
        assert!(!m.contains_key("img.png"));
    }

    #[test]
    fn parses_grep_records() {
        let hit = parse_grep_record(b"src/a.kt\x0012\x005\x00  val x = 1\r").unwrap();
        assert_eq!((hit.path.as_str(), hit.line, hit.column, hit.text.as_str()), ("src/a.kt", 12, 5, "  val x = 1"));
    }

    #[test]
    fn parses_log_records() {
        let rec = b"0123456789abcdef\x1fp1 p2\x1fAda\x1fada@example.com\x1f1700000000\x1fHEAD -> refs/heads/main, tag: refs/tags/v1\x1fSubject\x1e";
        let commits = parse_log(rec);
        assert_eq!(commits.len(), 1);
        assert_eq!(commits[0].parents, vec!["p1", "p2"]);
        assert_eq!(commits[0].refs, vec!["HEAD -> refs/heads/main", "tag: refs/tags/v1"]);
        assert!(commits[0].is_merge());
    }

    #[test]
    fn the_lines_of_very_many_new_files_are_not_counted() {
        if !is_available() {
            return;
        }
        use crate::working_tree::tests::repo;
        let dir = repo();
        crate::working_tree::tests::sh(dir.path(), &["commit", "--allow-empty", "-m", "start"]);
        let write = |n: std::ops::Range<usize>| n.for_each(|i| std::fs::write(dir.path().join(format!("new{i}.txt")), "a\nb\n").unwrap());
        write(0..1000);
        let new = |changes: Vec<FileChange>| changes.into_iter().filter(|c| c.kind == ChangeKind::Untracked).collect::<Vec<_>>();
        let few = new(status(dir.path(), None).unwrap().changes);
        assert_eq!(few.len(), 1000);
        assert!(few.iter().all(|c| c.additions == Some(2)));
        write(1000..1001);
        let many = new(status(dir.path(), None).unwrap().changes);
        assert_eq!(many.len(), 1001);
        assert!(many.iter().all(|c| c.additions.is_none()));
        let compared = new(crate::history::compare_files("HEAD", None, dir.path()).unwrap());
        assert_eq!(compared.len(), 1001);
        assert!(compared.iter().all(|c| c.additions.is_none()));
    }

    #[test]
    fn line_counts_like_git() {
        assert_eq!(line_count_of(b"a\nb"), 2);
        assert_eq!(line_count_of(b"a\nb\n"), 2);
        assert_eq!(line_count_of(b""), 0);
    }

    #[test]
    fn shortlog_is_read_most_commits_first() {
        let authors = parse_shortlog("     3\tAda Lovelace <ada@example.com>\n     5\tTest Author <test@example.com>\n     1\tNo Address\n");
        let names: Vec<&str> = authors.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(names, ["Test Author", "Ada Lovelace", "No Address"]);
        assert_eq!(authors.iter().map(|a| a.commits).collect::<Vec<_>>(), [5, 3, 1]);
        assert_eq!(authors[1].email, "ada@example.com");
        assert_eq!(authors[2].email, "");
    }

    #[test]
    fn an_author_is_matched_by_address_or_by_name() {
        let ada = LogAuthor { name: "Ada Lovelace".into(), email: "ada@example.com".into(), commits: 0 };
        assert_eq!(ada.pattern(), "<ada@example.com>");
        assert_eq!(ada.log_arguments(), ["--fixed-strings", "--author=<ada@example.com>"]);
        assert_eq!(LogAuthor { name: "No Address".into(), ..Default::default() }.pattern(), "No Address <");
        assert!(ada.is_same(&LogAuthor { name: "Ada L.".into(), email: "ADA@example.com".into(), commits: 0 }));
        assert!(!ada.is_same(&LogAuthor { name: "Ada Lovelace".into(), email: "ada@example.org".into(), commits: 0 }));
    }

    #[test]
    fn the_log_lists_one_authors_commits_and_searches_only_those() {
        if !is_available() {
            return;
        }
        use crate::working_tree::tests::{repo, sh};
        let dir = repo();
        let root = dir.path();
        let mut text = String::new();
        let mut commit = |message: &str, author: Option<&str>| {
            text.push_str(message);
            text.push('\n');
            std::fs::write(root.join("notes.txt"), &text).unwrap();
            sh(root, &["add", "-A"]);
            let by = author.map(|a| format!("--author={a}"));
            let mut args = vec!["commit", "-q", "-m", message];
            if let Some(by) = &by {
                args.push(by);
            }
            sh(root, &args);
        };
        commit("Start the notes", None);
        commit("Add a reading list", Some("Ada Lovelace <ada@example.com>"));
        commit("Fix the reading list", Some("Ada Lovelace <ada@example.com>"));
        commit("Fix the sync", Some("Grace Hopper <grace@example.com>"));

        let authors = log_authors(root, &[]);
        let names: Vec<&str> = authors.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(names, ["Ada Lovelace", "Grace Hopper", "t"]);
        let me = identity(root).unwrap();
        assert_eq!(me.email, "t@example.com");
        let subjects = |query: &str, author: &LogAuthor| -> Vec<String> {
            log_scope(root, 0, 50, query, &[], Some(author)).unwrap().into_iter().map(|c| c.subject).collect()
        };
        assert_eq!(subjects("", &authors[0]), ["Fix the reading list", "Add a reading list"]);
        // A search with an author picked looks in their commits only, and no longer adds other authors' by name.
        assert_eq!(subjects("fix", &authors[0]), ["Fix the reading list"]);
        assert!(subjects("Grace", &authors[0]).is_empty());
        assert_eq!(subjects("", &me), ["Start the notes"]);
    }

    #[test]
    fn a_cards_title_is_the_first_line_and_the_rest_its_body() {
        let split = message_title_and_body;
        assert_eq!(split("Subject only\n"), ("Subject only".into(), "".into()));
        assert_eq!(split("Subject\n\nFirst line\n\n- a point\n"), ("Subject".into(), "First line\n\n- a point".into()));
        assert_eq!(split("Subject\r\n\r\nWindows lines\r\n"), ("Subject".into(), "Windows lines".into()));
        // No blank line after the title (#129): git's subject would be the whole first paragraph.
        let message = "perf(net): faster checks\n1. Driver layer\n   - reuse the TCP check\n   - split UDP and TCP\n2. IP layer\n\nResults:\n- 12 packets";
        assert_eq!(
            split(message),
            ("perf(net): faster checks".into(), "1. Driver layer\n   - reuse the TCP check\n   - split UDP and TCP\n2. IP layer\n\nResults:\n- 12 packets".into())
        );
        // The body's first line keeps its indentation; blank lines with spaces in them go too.
        assert_eq!(split("Title\n  \n\n    indented\n"), ("Title".into(), "    indented".into()));
        assert_eq!(split("Title\n \n\t\n"), ("Title".into(), "".into()));
        assert_eq!(split(""), ("".into(), "".into()));
    }

    #[test]
    fn only_what_the_index_holds_is_marked() {
        let change = |kind: ChangeKind, x: char, y: char| {
            let mut c = FileChange::new("a.txt", None, kind);
            c.index_state = x;
            c.worktree_state = y;
            c
        };
        assert_eq!(change(ChangeKind::Modified, 'M', ' ').index_share(), Some(IndexShare::All));
        assert_eq!(change(ChangeKind::Added, 'A', ' ').index_share(), Some(IndexShare::All));
        assert_eq!(change(ChangeKind::Modified, 'M', 'M').index_share(), Some(IndexShare::Part));
        assert_eq!(change(ChangeKind::Modified, ' ', 'M').index_share(), None);
        assert_eq!(change(ChangeKind::Untracked, '?', '?').index_share(), None);
        assert_eq!(change(ChangeKind::Conflicted, 'U', 'U').index_share(), None);
        // The staging-area mode's halves have a list of their own.
        let mut staged = change(ChangeKind::Modified, 'M', ' ');
        staged.stage = Some(Stage::Staged);
        assert_eq!(staged.index_share(), None);
    }

    /// A version git could not read is not one that is not there (#172). The same cases as in `UnreadFileTests.swift`.
    #[test]
    fn a_version_that_cannot_be_read_is_not_a_missing_one() {
        if !is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let git = |args: &[&str]| {
            let identity = ["-c", "user.name=Test Author", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false"];
            run_string(&root, identity.iter().chain(args).copied()).map(|text| text.trim().to_string())
        };
        let write = |path: &str, text: &str| {
            std::fs::create_dir_all(root.join(path).parent().unwrap()).unwrap();
            std::fs::write(root.join(path), text).unwrap();
        };
        let commit = |message: &str| {
            git(&["add", "-A"]).unwrap();
            git(&["commit", "-q", "-m", message]).unwrap();
        };
        let read = |rev: &str, path: &str| match read_blob(rev, path, &root) {
            Ok(Some(data)) => String::from_utf8(data).unwrap().trim().to_string(),
            Ok(None) => "none".to_string(),
            Err(_) => "unread".to_string(),
        };
        git(&["init", "-q", "-b", "main"]).unwrap();
        write("a.txt", "one\n");
        write("docs/a[1].txt", "bracket\n");
        commit("Start");
        let first = git(&["rev-parse", "HEAD"]).unwrap();
        // A submodule, which is no file, and a file only the index has.
        git(&["update-index", "--add", "--cacheinfo", &format!("160000,{first},lib")]).unwrap();
        git(&["commit", "-q", "-m", "A library"]).unwrap();
        write("staged.txt", "staged\n");
        git(&["add", "staged.txt"]).unwrap();

        assert_eq!([read("HEAD", "a.txt"), read("HEAD", "docs/a[1].txt"), read(&first, "a.txt")], ["one", "bracket", "one"]);
        assert_eq!([read(INDEX_REV, "a.txt"), read(INDEX_REV, "docs/a[1].txt"), read(INDEX_REV, "staged.txt")], ["one", "bracket", "staged"]);
        for (rev, path) in [("HEAD", "gone.txt"), ("HEAD", "staged.txt"), ("HEAD", "docs"), ("HEAD", "lib"), (&first, "lib"), (EMPTY_TREE, "a.txt")] {
            assert_eq!(read(rev, path), "none", "{rev}:{path}");
        }
        for path in ["gone.txt", "docs", "lib", "docs/a1.txt"] {
            assert_eq!(read(INDEX_REV, path), "none", "the index: {path}");
        }

        // The branch, then the index, cannot be read.
        let (branch, index, away) = (root.join(".git/refs/heads/main"), root.join(".git/index"), root.join(".git/away"));
        std::fs::rename(&branch, &away).unwrap();
        assert_eq!([read("HEAD", "a.txt"), read(&first, "a.txt")], ["unread", "one"]);
        std::fs::rename(&away, &branch).unwrap();
        std::fs::rename(&index, &away).unwrap();
        std::fs::write(&index, "no index").unwrap();
        assert_eq!([read(INDEX_REV, "a.txt"), read("HEAD", "a.txt")], ["unread", "one"]);
        std::fs::rename(&away, &index).unwrap();
        assert_eq!(read(INDEX_REV, "a.txt"), "one");

        // A conflict: only what both sides started from has all three versions.
        commit("A staged file");
        git(&["checkout", "-q", "-b", "other"]).unwrap();
        write("a.txt", "theirs\n");
        write("both.txt", "theirs\n");
        commit("Theirs");
        git(&["checkout", "-q", "main"]).unwrap();
        write("a.txt", "ours\n");
        write("both.txt", "ours\n");
        commit("Ours");
        assert!(git(&["merge", "-q", "other"]).is_err(), "it stops at the conflicts");
        assert_eq!([read(":1", "a.txt"), read(":3", "a.txt")], ["one", "theirs"]);
        assert_eq!([read(":1", "both.txt"), read(":3", "both.txt"), read(INDEX_REV, "both.txt")], ["none", "theirs", "none"]);
    }
}
