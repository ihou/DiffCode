//! Files of a repository, wherever it is: on this computer through the file system, on another one (#13) through a
//! command in one of its ssh connections. What reads a project's files goes through here, so nothing looks for a
//! remote path on this computer's disk.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use crate::lang::l;
use crate::ssh::{self, quote};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    File,
    Directory,
    Link,
    Other,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Info {
    pub kind: Kind,
    pub writable: bool,
    pub executable: bool,
    pub size: u64,
    /// Seconds since 1970.
    pub modified: f64,
}

/// The bytes of a file (a link is followed); None when it is missing, a folder or unreadable.
pub fn read(path: &Path) -> Option<Vec<u8>> {
    let Some(at) = ssh::location(path) else {
        if std::fs::metadata(path).ok()?.is_dir() {
            return None;
        }
        return std::fs::read(path).ok();
    };
    let reply = ssh::run(&at.target, &read_script(&at.path), None).ok()?;
    (reply.status == 0).then_some(reply.output)
}

/// The bytes of a regular file only: not a link, not a folder.
pub fn read_regular(path: &Path) -> Option<Vec<u8>> {
    let Some(at) = ssh::location(path) else {
        if !std::fs::symlink_metadata(path).ok()?.file_type().is_file() {
            return None;
        }
        return std::fs::read(path).ok();
    };
    let p = quote(&at.path);
    let reply = ssh::run(&at.target, &format!("[ -f {p} ] && [ ! -L {p} ] || exit 3; cat -- {p}"), None).ok()?;
    (reply.status == 0).then_some(reply.output)
}

// MARK: Writing

/// What the file must hold for `write` to go ahead.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Expectation {
    Anything,
    /// Nothing there yet.
    Absent,
    /// What POSIX `cksum` prints for it (`text_codec::posix_checksum`).
    Checksum(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WriteOutcome {
    Written,
    /// The file no longer holds what was expected: what it holds now. Nothing was written.
    Changed(Vec<u8>),
    /// It was expected to be there, and is not.
    Gone,
    Failed(String),
}

/// Writes `data` over the file at `path` in place, so that it keeps its permissions and a link stays a link, and never
/// empty on the way: the new bytes over the old, then cut to length. Only while the file holds what `expected` says;
/// otherwise what it holds comes back. A missing folder is made. Blocks.
pub fn write(path: &Path, data: &[u8], expected: &Expectation) -> WriteOutcome {
    let turn = ssh::location(path).map(|at| ssh::ask_write(&at.target));
    write_in_turn(path, data, expected, turn)
}

/// `write`, with its turn among the writes to another computer (#13) asked for already, where the write was asked
/// for (see `ssh::ask_write`); None for a file on this computer.
pub fn write_in_turn(path: &Path, data: &[u8], expected: &Expectation, turn: Option<ssh::WriteTurn>) -> WriteOutcome {
    let (Some(at), Some(turn)) = (ssh::location(path), turn) else { return write_here(path, data, expected) };
    let mut script = format!("f={}\n[ -d \"$f\" ] && exit 5\n", quote(&at.path));
    match expected {
        Expectation::Anything => {}
        Expectation::Absent => script.push_str("if [ -e \"$f\" ] || [ -L \"$f\" ]; then cat -- \"$f\" 2>/dev/null; exit 9; fi\n"),
        Expectation::Checksum(sum) => script.push_str(&format!(
            "[ -f \"$f\" ] || exit 3\nset -- $(cksum <\"$f\")\n[ \"$1 $2\" = {} ] || {{ cat -- \"$f\"; exit 9; }}\n",
            quote(sum)
        )),
    }
    script.push_str(&format!(
        "d=$(dirname -- \"$f\"); [ -d \"$d\" ] || mkdir -p -- \"$d\" || exit 4\n\
         cat 1<>\"$f\" || exit 4\n\
         dd if=/dev/null of=\"$f\" bs=1 seek={} count=0 2>/dev/null || exit 4",
        data.len()
    ));
    let reply = turn.run(|| ssh::run(&at.target, &script, Some(data)));
    match reply {
        Ok(r) if r.status == 0 => WriteOutcome::Written,
        Ok(r) if r.status == 9 => WriteOutcome::Changed(r.output),
        Ok(r) if r.status == 3 => WriteOutcome::Gone,
        Ok(r) if r.status == 5 => WriteOutcome::Failed(l("It is a folder.", "那是一个文件夹。")),
        Ok(r) => {
            let said = r.error_text().trim().to_string();
            WriteOutcome::Failed(if said.is_empty() { l("It could not be written.", "无法写入。") } else { said })
        }
        Err(error) => WriteOutcome::Failed(error.message()),
    }
}

fn write_here(path: &Path, data: &[u8], expected: &Expectation) -> WriteOutcome {
    let meta = std::fs::metadata(path).ok();
    if meta.as_ref().is_some_and(|m| m.is_dir()) {
        return WriteOutcome::Failed(l("It is a folder.", "那是一个文件夹。"));
    }
    match expected {
        Expectation::Anything => {}
        Expectation::Absent => {
            if std::fs::symlink_metadata(path).is_ok() {
                return WriteOutcome::Changed(std::fs::read(path).unwrap_or_default());
            }
        }
        Expectation::Checksum(sum) => {
            let Some(current) = meta.and_then(|_| std::fs::read(path).ok()) else { return WriteOutcome::Gone };
            if crate::text_codec::posix_checksum(&current) != *sum {
                return WriteOutcome::Changed(current);
            }
        }
    }
    let result = (|| -> std::io::Result<()> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        if std::fs::symlink_metadata(path).is_err() {
            std::fs::File::create(path)?;
        }
        crate::working_tree::write_in_place(path, data)
    })();
    match result {
        Ok(()) => WriteOutcome::Written,
        Err(error) => WriteOutcome::Failed(error.to_string()),
    }
}

/// Whether something is there (a link is followed).
pub fn exists(path: &Path) -> bool {
    match ssh::location(path) {
        None => path.exists(),
        Some(at) => ssh::run(&at.target, &format!("[ -e {} ]", quote(&at.path)), None).is_ok_and(|r| r.status == 0),
    }
}

/// What is there, without following a link; None when nothing is.
pub fn info(path: &Path) -> Option<Info> {
    let Some(at) = ssh::location(path) else { return local_info(path) };
    let p = quote(&at.path);
    let script = format!(
        "if [ -L {p} ]; then t=l; elif [ -d {p} ]; then t=d; elif [ -f {p} ]; then t=f; elif [ -e {p} ]; then t=o; else exit 3; fi\n\
         w=0; [ -w {p} ] && w=1; x=0; [ -x {p} ] && x=1; s=0\n\
         [ $t = f ] && s=$(wc -c <{p} | tr -d ' ')\n\
         printf '%s %s %s %s %s\\n' $t $w $x \"$s\" \"$($__dc_m {p} 2>/dev/null)\""
    );
    let reply = ssh::run(&at.target, &script, None).ok().filter(|r| r.status == 0)?;
    let text = reply.output_text();
    let fields: Vec<&str> = text.split_whitespace().collect();
    if fields.len() < 4 {
        return None;
    }
    let kind = match fields[0] {
        "l" => Kind::Link,
        "d" => Kind::Directory,
        "f" => Kind::File,
        _ => Kind::Other,
    };
    Some(Info {
        kind,
        writable: fields[1] == "1",
        executable: fields[2] == "1",
        size: fields[3].parse().unwrap_or(0),
        modified: fields.get(4).and_then(|m| m.parse().ok()).unwrap_or(0.0),
    })
}

fn local_info(path: &Path) -> Option<Info> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    let kind = if meta.file_type().is_symlink() {
        Kind::Link
    } else if meta.is_dir() {
        Kind::Directory
    } else if meta.is_file() {
        Kind::File
    } else {
        Kind::Other
    };
    #[cfg(unix)]
    let executable = {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    };
    #[cfg(not(unix))]
    let executable = false;
    let modified = meta.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_secs_f64()).unwrap_or(0.0);
    Some(Info { kind, writable: !meta.permissions().readonly(), executable, size: meta.len(), modified })
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    pub name: String,
    /// A folder, or a link to one.
    pub is_directory: bool,
}

/// What a folder holds, hidden entries too; None when it cannot be read.
pub fn list(directory: &Path) -> Option<Vec<Entry>> {
    let Some(at) = ssh::location(directory) else {
        let entries = std::fs::read_dir(directory).ok()?;
        return Some(
            entries
                .flatten()
                .map(|e| Entry {
                    name: e.file_name().to_string_lossy().into_owned(),
                    is_directory: std::fs::metadata(e.path()).is_ok_and(|m| m.is_dir()),
                })
                .collect(),
        );
    };
    let script = format!(
        "cd -- {} 2>/dev/null || exit 3\n\
         for f in * .[!.]* ..?*; do if [ -d \"$f\" ]; then printf 'd/%s\\0' \"$f\"; elif [ -e \"$f\" ] || [ -L \"$f\" ]; then printf 'f/%s\\0' \"$f\"; fi; done",
        quote(&at.path)
    );
    let reply = ssh::run(&at.target, &script, None).ok().filter(|r| r.status == 0)?;
    Some(
        reply
            .output
            .split(|b| *b == 0)
            .filter(|r| r.len() > 2)
            .map(|r| Entry { name: String::from_utf8_lossy(&r[2..]).into_owned(), is_directory: r[0] == b'd' })
            .collect(),
    )
}

/// One file of a survey.
#[derive(Clone, Debug, PartialEq)]
pub struct Survey {
    pub size: u64,
    pub modified: f64,
    /// Lines of a text file of up to 512 KB, as git counts them; None for a bigger or binary one.
    pub lines: Option<usize>,
}

impl Survey {
    /// Changes when the file does: what a diff on screen is checked against.
    pub fn stamp(&self) -> String {
        format!("{}|{}", self.modified, self.size)
    }
}

/// The most files one survey looks at.
pub const SURVEY_LIMIT: usize = 1000;

/// What one file of a survey prints, the file named in "f": the path, then its three numbers, each ended by a NUL, so
/// that a path with a space in it still reads back as one path. A file that is missing, a link or a folder prints
/// "- - -".
const SURVEY_ONE: &str = r#"  if [ -f "$f" ] && [ ! -L "$f" ]; then
    s=$(wc -c <"$f" | tr -d ' '); n=-
    if [ "$s" -eq 0 ]; then n=0
    elif [ "$s" -le 524288 ] && [ "$(head -c 8000 "$f" | tr -d '\000' | wc -c | tr -d ' ')" = "$(head -c 8000 "$f" | wc -c | tr -d ' ')" ]; then n=$(awk 'END { print NR }' "$f"); fi
    printf '%s\0%s %s %s\0' "$f" "$s" "$($__dc_m "$f" 2>/dev/null || echo 0)" "$n"
  else printf '%s\0- - -\0' "$f"; fi
"#;

/// Size, time and line count of regular files in a folder on another computer, in one command. Missing files, links
/// and folders are left out; nothing for a folder on this computer.
pub fn survey(root: &Path, paths: &[String]) -> HashMap<String, Survey> {
    let Some(at) = ssh::location(root) else { return HashMap::new() };
    if paths.is_empty() {
        return HashMap::new();
    }
    let picked = &paths[..paths.len().min(SURVEY_LIMIT)];
    let words: Vec<String> = picked.iter().map(|p| quote(p)).collect();
    let script =
        format!("cd -- {} 2>/dev/null || exit 3\nset -- {}\nfor f do\n{SURVEY_ONE}done", quote(&at.path), words.join(" "));
    let Some(reply) = ssh::run(&at.target, &script, None).ok().filter(|r| r.status == 0) else { return HashMap::new() };
    survey_from(&reply.output)
}

/// The command that reads the bytes of the file at this path there, as `read` asks for them.
pub fn read_script(path: &str) -> String {
    let p = quote(path);
    format!("[ -f {p} ] || exit 3; cat -- {p}")
}

/// What a survey printed, by path.
pub fn survey_from(data: &[u8]) -> HashMap<String, Survey> {
    let mut result = HashMap::new();
    let fields: Vec<&[u8]> = data.split(|b| *b == 0).collect();
    let mut i = 0;
    while i + 1 < fields.len() {
        let (path, numbers) = (fields[i], String::from_utf8_lossy(fields[i + 1]));
        i += 2;
        let numbers: Vec<&str> = numbers.split(' ').collect();
        if numbers.len() != 3 {
            continue;
        }
        let Ok(size) = numbers[0].parse::<u64>() else { continue };
        result.insert(
            String::from_utf8_lossy(path).into_owned(),
            Survey { size, modified: numbers[1].parse().unwrap_or(0.0), lines: numbers[2].parse().ok() },
        );
    }
    result
}

/// The survey of a repository's changed files there, in one command, reading their names out of the list a refresh
/// wrote to `$__dc_d/names` before it (see `refresh`): each entry there is two status characters, a space and a
/// NUL-terminated name, so the name is what follows those three. A name with a space or a newline in it reads back
/// whole, since the reading is NUL by NUL. A refresh sends this in the same script as the list, so it never has to
/// read the status here first to know what changed.
pub fn survey_changed_script(root: &Path) -> Option<String> {
    let at = ssh::location(root)?;
    Some(format!(
        "cd -- {} 2>/dev/null || exit 3\nset --\nwhile IFS= read -r -d '' e; do set -- \"$@\" \"${{e#???}}\"; [ $# -ge {SURVEY_LIMIT} ] && break; done <\"$__dc_d/names\"\nfor f do\n{SURVEY_ONE}done",
        quote(&at.path)
    ))
}

// MARK: Stamps of files on other computers

fn stamps() -> &'static Mutex<HashMap<String, String>> {
    static STAMPS: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    STAMPS.get_or_init(|| Mutex::new(HashMap::new()))
}

/// What tells projects apart: a folder's path here, the whole address of one on another computer.
pub fn key(root: &Path) -> String {
    match ssh::location(root) {
        Some(at) => at.to_path().to_string_lossy().into_owned(),
        None => root.to_string_lossy().into_owned(),
    }
}

/// Keeps what the last survey of a remote project found, for `remote_stamp`.
pub fn remember(survey: &HashMap<String, Survey>, root: &Path) {
    let prefix = format!("{}/", key(root));
    let mut all = stamps().lock().unwrap();
    all.retain(|k, _| !k.starts_with(&prefix));
    for (path, item) in survey {
        all.insert(format!("{prefix}{path}"), item.stamp());
    }
}

/// What the last refresh found for a file of a remote project (None for one that is not a change).
pub fn remote_stamp(root: &Path, path: &str) -> Option<String> {
    stamps().lock().unwrap().get(&format!("{}/{path}", key(root))).cloned()
}

/// Scratch files for git beside a repository (a commit message, an index of DiffCode's own): on this computer for a
/// repository here, in the temporary folder of the computer the repository is on otherwise, since git reads them
/// there. Removed when dropped.
pub struct Scratch {
    local: Option<PathBuf>,
    remote: Option<ssh::Location>,
}

fn remote_error(e: ssh::Error) -> std::io::Error {
    std::io::Error::other(e.message())
}

impl Scratch {
    pub fn make(root: &Path) -> std::io::Result<Scratch> {
        let Some(at) = ssh::location(root) else {
            let dir = crate::diff::scratch_directory().join("undo").join(crate::diff::unique_name());
            std::fs::create_dir_all(&dir)?;
            return Ok(Scratch { local: Some(dir), remote: None });
        };
        let reply = ssh::run(&at.target, "mktemp -d \"${TMPDIR:-/tmp}/diffcode.XXXXXX\"", None).map_err(remote_error)?;
        let path = reply.output_text().trim().to_string();
        if reply.status != 0 || !path.starts_with('/') {
            return Err(std::io::Error::other(reply.error_text()));
        }
        Ok(Scratch { local: None, remote: Some(ssh::Location { target: at.target, path }) })
    }

    /// The file `name` of this folder as git there takes it on its command line.
    pub fn arg(&self, name: &str) -> String {
        match (&self.local, &self.remote) {
            (Some(dir), _) => dir.join(name).to_string_lossy().into_owned(),
            (None, Some(at)) => format!("{}/{name}", at.path),
            _ => name.to_string(),
        }
    }

    /// Writes `data` to the file `name` of this folder; its path as git there takes it.
    pub fn write(&self, name: &str, data: &[u8]) -> std::io::Result<String> {
        if let Some(dir) = &self.local {
            std::fs::write(dir.join(name), data)?;
        } else if let Some(at) = &self.remote {
            let reply = ssh::run(&at.target, &format!("cat >{}", quote(&self.arg(name))), Some(data)).map_err(remote_error)?;
            if reply.status != 0 {
                return Err(std::io::Error::other(reply.error_text()));
            }
        }
        Ok(self.arg(name))
    }

    /// Copies `source` (on the same computer) to the file `name`; false when it could not.
    pub fn copy(&self, source: &Path, name: &str) -> bool {
        if let Some(dir) = &self.local {
            return std::fs::copy(source, dir.join(name)).is_ok();
        }
        match (&self.remote, ssh::location(source)) {
            (Some(at), Some(from)) => ssh::run(&at.target, &format!("cp -- {} {}", quote(&from.path), quote(&self.arg(name))), None)
                .is_ok_and(|r| r.status == 0),
            _ => false,
        }
    }

    pub fn remove(&self, name: &str) {
        if let Some(dir) = &self.local {
            let _ = std::fs::remove_file(dir.join(name));
        } else if let Some(at) = &self.remote {
            let _ = ssh::run(&at.target, &format!("rm -f -- {}", quote(&self.arg(name))), None);
        }
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        if let Some(dir) = &self.local {
            let _ = std::fs::remove_dir_all(dir);
        } else if let Some(at) = self.remote.take() {
            // Only ever a folder `make` made; removed in the background.
            if at.path.contains("/diffcode.") {
                std::thread::spawn(move || {
                    let _ = ssh::run(&at.target, &format!("rm -rf -- {}", quote(&at.path)), None);
                });
            }
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::ssh::tests::stand_in;
    use crate::ssh::{Location, Target};

    fn folder() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("diffcode-host-{}", crate::diff::unique_name()));
        std::fs::create_dir_all(&dir).unwrap();
        dir.canonicalize().unwrap()
    }

    fn there(path: &Path) -> PathBuf {
        Location { target: Target::parse("test@stand-in-files").unwrap(), path: path.to_string_lossy().into_owned() }.to_path()
    }

    #[test]
    fn a_write_there_goes_ahead_only_over_what_was_expected() {
        stand_in();
        let dir = folder();
        std::fs::write(dir.join("a.txt"), "one\n").unwrap();
        let remote = there(&dir);
        let file = crate::diff::join_repo_path(&remote, "a.txt");
        let sum = |text: &str| Expectation::Checksum(crate::text_codec::posix_checksum(text.as_bytes()));
        assert_eq!(write(&file, b"two, longer\n", &sum("one\n")), WriteOutcome::Written);
        assert_eq!(std::fs::read_to_string(dir.join("a.txt")).unwrap(), "two, longer\n");
        assert_eq!(write(&file, b"3\n", &sum("two, longer\n")), WriteOutcome::Written, "cut to length");
        assert_eq!(std::fs::read_to_string(dir.join("a.txt")).unwrap(), "3\n");
        // Changed meanwhile: nothing is written, and what is there comes back.
        assert_eq!(write(&file, b"mine\n", &sum("one\n")), WriteOutcome::Changed(b"3\n".to_vec()));
        assert_eq!(write(&crate::diff::join_repo_path(&remote, "missing.txt"), b"x", &sum("x")), WriteOutcome::Gone);
        let new = crate::diff::join_repo_path(&remote, "deep/er/new.txt");
        assert_eq!(write(&new, b"new\n", &Expectation::Absent), WriteOutcome::Written);
        assert_eq!(std::fs::read_to_string(dir.join("deep/er/new.txt")).unwrap(), "new\n");
        assert_eq!(write(&new, b"again\n", &Expectation::Absent), WriteOutcome::Changed(b"new\n".to_vec()));
        assert_eq!(write(&file, b"", &Expectation::Anything), WriteOutcome::Written);
        assert_eq!(std::fs::read(dir.join("a.txt")).unwrap(), b"");
        assert!(matches!(write(&crate::diff::join_repo_path(&remote, "deep"), b"x", &Expectation::Anything), WriteOutcome::Failed(_)));

        // Through a link, keeping the target's permissions.
        use std::os::unix::fs::PermissionsExt;
        std::fs::write(dir.join("run.sh"), "#!/bin/sh\necho one\n").unwrap();
        std::fs::set_permissions(dir.join("run.sh"), std::fs::Permissions::from_mode(0o750)).unwrap();
        std::os::unix::fs::symlink("run.sh", dir.join("alias.sh")).unwrap();
        let alias = crate::diff::join_repo_path(&remote, "alias.sh");
        assert_eq!(write(&alias, b"#!/bin/sh\necho two\n", &Expectation::Anything), WriteOutcome::Written);
        assert_eq!(std::fs::read_to_string(dir.join("run.sh")).unwrap(), "#!/bin/sh\necho two\n");
        assert_eq!(std::fs::read_link(dir.join("alias.sh")).unwrap(), Path::new("run.sh"));
        assert_eq!(std::fs::metadata(dir.join("run.sh")).unwrap().permissions().mode() & 0o777, 0o750);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn what_is_asked_after_a_write_sees_it() {
        stand_in();
        let dir = folder();
        std::fs::write(dir.join("a.txt"), "0\n").unwrap();
        let file = crate::diff::join_repo_path(&there(&dir), "a.txt");
        let target = ssh::location(&file).unwrap().target;
        // Asked one after another without waiting, as typing is saved; each read asked next sees the write before it.
        let mut expected = crate::text_codec::posix_checksum(b"0\n");
        let mut writes = Vec::new();
        for step in 1..=20 {
            let data = format!("{step}\n").repeat(step).into_bytes();
            let turn = ssh::ask_write(&target);
            let (path, bytes, sum) = (file.clone(), data.clone(), Expectation::Checksum(expected.clone()));
            writes.push(std::thread::spawn(move || write_in_turn(&path, &bytes, &sum, Some(turn))));
            expected = crate::text_codec::posix_checksum(&data);
            if step % 5 == 0 {
                assert_eq!(read(&file), Some(data), "after write {step}");
            }
        }
        for write in writes {
            assert_eq!(write.join().unwrap(), WriteOutcome::Written);
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn files_there_can_be_looked_at_and_scratch_files_made() {
        stand_in();
        let dir = folder();
        std::fs::create_dir_all(dir.join("d/inner")).unwrap();
        std::fs::write(dir.join("d/inner/file.txt"), "hello").unwrap();
        std::fs::write(dir.join("d/.hidden"), "").unwrap();
        std::fs::write(dir.join("text.txt"), "a\nb\nc").unwrap();
        std::fs::write(dir.join("bin.dat"), [0u8, 1, 2]).unwrap();
        std::os::unix::fs::symlink("inner", dir.join("d/link")).unwrap();
        let remote = there(&dir);

        let file = crate::diff::join_repo_path(&remote, "d/inner/file.txt");
        let info = info(&file).unwrap();
        assert_eq!((info.kind, info.size, info.writable), (Kind::File, 5, true));
        assert!(info.modified > 0.0);
        assert_eq!(super::info(&crate::diff::join_repo_path(&remote, "d/link")).unwrap().kind, Kind::Link);
        assert_eq!(super::info(&crate::diff::join_repo_path(&remote, "nothing")), None);
        assert!(exists(&file));
        assert_eq!(read(&crate::diff::join_repo_path(&remote, "d")), None, "a folder is no file");
        assert_eq!(read_regular(&crate::diff::join_repo_path(&remote, "d/link/file.txt")).unwrap(), b"hello");
        assert_eq!(read_regular(&crate::diff::join_repo_path(&remote, "d/link")), None);

        let mut entries = list(&crate::diff::join_repo_path(&remote, "d")).unwrap();
        entries.sort_by(|a, b| a.name.cmp(&b.name));
        let names: Vec<(&str, bool)> = entries.iter().map(|e| (e.name.as_str(), e.is_directory)).collect();
        assert_eq!(names, [(".hidden", false), ("inner", true), ("link", true)]);
        assert_eq!(list(&crate::diff::join_repo_path(&remote, "nothing")), None);

        let found = survey(&remote, &["text.txt".into(), "bin.dat".into(), "d".into(), "gone".into()]);
        assert_eq!(found["text.txt"].lines, Some(3));
        assert_eq!(found["bin.dat"].lines, None);
        assert!(!found.contains_key("d") && !found.contains_key("gone"));
        remember(&found, &remote);
        assert_eq!(remote_stamp(&remote, "text.txt"), Some(found["text.txt"].stamp()));

        let scratch = Scratch::make(&remote).unwrap();
        let written = scratch.write("message", b"message\n").unwrap();
        assert_eq!(std::fs::read(&written).unwrap(), b"message\n");
        assert!(scratch.copy(&file, "copy"));
        assert_eq!(std::fs::read(scratch.arg("copy")).unwrap(), b"hello");
        let made = PathBuf::from(scratch.arg(""));
        drop(scratch);
        for _ in 0..100 {
            if !made.exists() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert!(!made.exists());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
