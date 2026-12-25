//! The few things DiffCode does to a working tree: roll changes back, move new files to the Recycle Bin,
//! and take either back. Everything else about the repository is read-only.

use std::collections::HashSet;
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use crate::diff::{self, join_repo_path, DiffRequest, Hunk, Source};
use crate::git::{self, ChangeKind, FileChange};
use crate::host::{self, Expectation, WriteOutcome};
use crate::lang::l;
use crate::lf;
use crate::ssh;
use crate::submodule;
use crate::text_codec;

mod remote;

/// Why an operation did nothing, in words for the user.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Failure {
    pub message: String,
}

impl Failure {
    pub fn new(message: impl Into<String>) -> Self {
        Failure { message: message.into() }
    }
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Failure {}

impl From<git::Error> for Failure {
    fn from(e: git::Error) -> Self {
        Failure::new(e.message())
    }
}

impl From<std::io::Error> for Failure {
    fn from(e: std::io::Error) -> Self {
        Failure::new(e.to_string())
    }
}

pub type Result<T> = std::result::Result<T, Failure>;

// MARK: - Hunk patch

/// The byte range of every line, terminator included. Lines end at `\n`, as in `text_codec::split_lines`.
pub fn line_ranges(data: &[u8]) -> Vec<Range<usize>> {
    let mut ranges = Vec::with_capacity(data.len() / 32 + 1);
    let mut start = 0;
    for (index, &b) in data.iter().enumerate() {
        if b == b'\n' {
            ranges.push(start..index + 1);
            start = index + 1;
        }
    }
    if start < data.len() {
        ranges.push(start..data.len());
    }
    ranges
}

/// "\r\n" when the file uses it (or, having no line break at all, the other side does); otherwise "\n".
fn newline_style(new: &[u8], old: &[u8]) -> &'static [u8] {
    let has_crlf = |d: &[u8]| d.windows(2).any(|w| w == b"\r\n");
    if has_crlf(new) || (!new.contains(&b'\n') && has_crlf(old)) {
        b"\r\n"
    } else {
        b"\n"
    }
}

/// `new` with the lines of `hunk` put back the way they are in `old`. Works on bytes, so the lines that are not
/// touched keep their encoding, line endings and trailing-newline state exactly; those put back end like them.
/// None when the hunk does not fit.
pub fn revert_hunk_bytes(hunk: &Hunk, old: &[u8], new: &[u8]) -> Option<Vec<u8>> {
    if diff::is_utf16(old) || diff::is_utf16(new) {
        return None;
    }
    let old = &*text_codec::ending_like(old, new);
    let old_lines = line_ranges(old);
    let new_lines = line_ranges(new);
    if hunk.left_end() > old_lines.len() || hunk.right_end() > new_lines.len() {
        return None;
    }
    let bytes = |data: &[u8], lines: &[Range<usize>], range: Range<usize>| -> Vec<u8> {
        if range.is_empty() {
            return Vec::new();
        }
        data[lines[range.start].start..lines[range.end - 1].end].to_vec()
    };
    let mut head = bytes(new, &new_lines, 0..hunk.right_start);
    let mut middle = bytes(old, &old_lines, hunk.left_start..hunk.left_end());
    let tail = bytes(new, &new_lines, hunk.right_end()..new_lines.len());

    // Only the last line of a file may lack its newline. A piece that is no longer last gets one,
    // in the style of the file it is joined to.
    let newline = newline_style(new, old);
    if !head.is_empty() && head.last() != Some(&b'\n') && !(middle.is_empty() && tail.is_empty()) {
        head.extend_from_slice(newline);
    }
    if !middle.is_empty() && middle.last() != Some(&b'\n') && !tail.is_empty() {
        middle.extend_from_slice(newline);
    }
    head.extend(middle);
    head.extend(tail);
    Some(head)
}

// MARK: - Records

/// Enough of a file's state to tell whether anything touched it since.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stamp {
    pub size: u64,
    pub modified: SystemTime,
    /// On another computer (#13), where times are whole seconds: the CRC `cksum` gives for it.
    pub crc: Option<u32>,
}

/// Does not follow symbolic links: a link is a file in its own right here.
pub fn stamp(path: &Path) -> Option<Stamp> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    Some(Stamp { size: meta.len(), modified: meta.modified().unwrap_or(SystemTime::UNIX_EPOCH), crc: None })
}

/// The stamps of `paths` (relative to `root`) now, wherever the repository is; None where nothing is there.
pub fn stamps(paths: &[String], root: &Path) -> Vec<Option<Stamp>> {
    if ssh::is_remote(root) {
        return remote::stamps(paths, root);
    }
    paths.iter().map(|p| stamp(&join_repo_path(root, p))).collect()
}

#[derive(Clone, Debug)]
pub enum Backup {
    /// A copy of the earlier contents.
    Copy(PathBuf),
    /// The file itself, moved to the Recycle Bin: undoing moves it back. None when it went there but could not be
    /// found again, so it cannot be undone (and undo says so rather than claim it came back).
    Recycled(Option<recycle::Item>),
    /// On another computer (#13), which has no Recycle Bin: the file itself, moved into the record's folder there.
    Aside(PathBuf),
    /// The file or folder itself, renamed or moved within the repository to here (#81): undoing moves it back.
    Moved(PathBuf),
}

#[derive(Clone, Debug)]
pub struct Entry {
    /// Repository-relative, with forward slashes.
    pub path: String,
    /// Where the earlier contents are kept; None when there was no file.
    pub backup: Option<Backup>,
    /// What the operation left at `path`; None when it left nothing.
    pub after: Option<Stamp>,
}

/// What one operation changed, kept so that it can be undone.
#[derive(Clone, Debug, Default)]
pub struct Record {
    pub root: PathBuf,
    pub entries: Vec<Entry>,
    /// Paths to stage again when undoing: those that were staged as new or renamed files.
    pub restage_present: Vec<String>,
    /// The old names of renames, staged as deleted again when undoing.
    pub restage_absent: Vec<String>,
    /// Where this record's copies live.
    pub directory: Option<PathBuf>,
    /// More of them, when one operation was made of two.
    pub more_directories: Vec<PathBuf>,
    /// What the index had before (#35): undoing gives it back, if the index still has what the operation left.
    pub index: Option<Box<crate::staging::IndexSnapshot>>,
    /// Submodules put at another commit (#170).
    pub submodules: Vec<submodule::Move>,
    /// Folders the operation made (a move into a new folder, #81), deepest first: undoing removes those left empty.
    pub created_folders: Vec<String>,
}

impl Record {
    pub fn new(root: &Path) -> Self {
        Record { root: root.to_path_buf(), ..Default::default() }
    }

    pub fn discard(&self) {
        let (there, here): (Vec<PathBuf>, Vec<PathBuf>) =
            self.directory.iter().chain(self.more_directories.iter()).cloned().partition(|d| ssh::is_remote(d));
        for dir in here {
            let _ = std::fs::remove_dir_all(dir);
        }
        remote::discard(there);
    }
}

#[derive(Debug)]
pub enum HunkResult {
    Reverted(Box<Record>),
    /// The file is no longer what the diff on screen was made from; nothing was changed.
    Stale,
}

pub fn make_backup_directory() -> Result<PathBuf> {
    let dir = diff::scratch_directory().join("undo").join(diff::unique_name());
    std::fs::create_dir_all(&dir)?;
    Ok(dir)
}

/// A folder for one operation's copies, on the same computer as the repository at `root`.
pub fn make_backup_directory_for(root: &Path) -> Result<PathBuf> {
    if ssh::is_remote(root) { remote::make_backup_directory(root) } else { make_backup_directory() }
}

/// Copies of `paths` (relative to `root`) in `directory`, named by their place in the list; None for a path with
/// nothing there. `following_links`: a link's target is copied rather than the link.
pub fn back_up(paths: &[String], root: &Path, directory: &Path, following_links: bool) -> Result<Vec<Option<PathBuf>>> {
    if ssh::is_remote(root) {
        return remote::back_up(paths, root, directory, following_links);
    }
    paths
        .iter()
        .enumerate()
        .map(|(index, path)| {
            let full = join_repo_path(root, path);
            if stamp(&full).is_none() {
                return Ok(None);
            }
            let copy = directory.join(index.to_string());
            if following_links {
                std::fs::copy(&full, &copy)?;
            } else {
                copy_file(&full, &copy)?;
            }
            Ok(Some(copy))
        })
        .collect()
}

/// Removes the files at `paths` (relative to `root`), wherever the repository is.
pub fn remove_files(paths: &[String], root: &Path) -> Result<()> {
    if ssh::is_remote(root) {
        return remote::remove_files(paths, root);
    }
    for path in paths {
        std::fs::remove_file(join_repo_path(root, path))?;
    }
    Ok(())
}

/// Runs `git <arguments> -- <paths>` in as many batches as the command line needs. Paths are taken literally:
/// a file called `*.kt` names itself, not every Kotlin file. `env` is added to git's own (`GIT_INDEX_FILE`).
pub fn git_paths(arguments: &[&str], paths: &[String], root: &Path, env: &[(&str, &str)]) -> Result<()> {
    // Windows limits a command line to 32767 UTF-16 units; stay well under it.
    const LIMIT: usize = if cfg!(windows) { 24_000 } else { 60_000 };
    let mut batch: Vec<&str> = Vec::new();
    let mut bytes = 0;
    let flush = |batch: &mut Vec<&str>, bytes: &mut usize| -> Result<()> {
        if batch.is_empty() {
            return Ok(());
        }
        let mut args: Vec<String> = vec!["--literal-pathspecs".into()];
        args.extend(arguments.iter().map(|s| s.to_string()));
        args.push("--".into());
        args.extend(batch.iter().map(|s| s.to_string()));
        let mut c = git::cmd(root, args);
        for (k, v) in env {
            c = c.env(k, *v);
        }
        c.run()?;
        batch.clear();
        *bytes = 0;
        Ok(())
    };
    for path in paths {
        batch.push(path);
        bytes += path.len() + 3;
        if bytes > LIMIT {
            flush(&mut batch, &mut bytes)?;
        }
    }
    flush(&mut batch, &mut bytes)
}

/// Which of `paths` HEAD has. Asked just before acting, because the list on screen may be a moment old
/// and "added" or "untracked" is only safe to act on while it is still true.
/// Which of `paths` git still has, in the index or in the working tree. A deletion or a rename git has staged itself
/// (the other side's, in a merge) leaves its path in neither, and naming that path to `git add` fails with "pathspec
/// did not match" (#48). Asked just before acting, as the list on screen may be a moment old.
pub(crate) fn present_paths(paths: &[String], root: &Path) -> Result<HashSet<String>> {
    // Windows limits a command line to 32767 UTF-16 units; stay well under it.
    const LIMIT: usize = if cfg!(windows) { 24_000 } else { 60_000 };
    // What git lists, and every folder above it (an untracked folder can stand for what is in it).
    let mut listed: HashSet<String> = HashSet::new();
    let mut ask = |batch: &[&String]| -> Result<()> {
        let mut args: Vec<String> =
            ["--literal-pathspecs", "ls-files", "-z", "--cached", "--others", "--"].iter().map(|s| s.to_string()).collect();
        args.extend(batch.iter().map(|s| s.to_string()));
        for name in crate::util::split_nul(&git::run(root, args)?) {
            let mut end = name.len();
            while let Some(slash) = name[..end].rfind('/') {
                listed.insert(name[..slash].to_string());
                end = slash;
            }
            listed.insert(name);
        }
        Ok(())
    };
    let mut batch: Vec<&String> = Vec::new();
    let mut bytes = 0;
    for path in paths {
        batch.push(path);
        bytes += path.len() + 3;
        if bytes > LIMIT {
            ask(&batch)?;
            batch.clear();
            bytes = 0;
        }
    }
    if !batch.is_empty() {
        ask(&batch)?;
    }
    Ok(paths.iter().filter(|p| listed.contains(p.trim_end_matches('/'))).cloned().collect())
}

fn paths_in_head(paths: &[String], root: &Path) -> HashSet<String> {
    let mut found = HashSet::new();
    for chunk in paths.chunks(400) {
        let mut args: Vec<String> =
            ["--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", "HEAD", "--"].iter().map(|s| s.to_string()).collect();
        args.extend(chunk.iter().cloned());
        // Fails in a repository with no commits yet, where HEAD has nothing.
        if let Ok(data) = git::run(root, args) {
            found.extend(crate::util::split_nul(&data));
        }
    }
    found
}

/// Copies a file, or a symbolic link as a link.
pub(crate) fn copy_file(source: &Path, target: &Path) -> std::io::Result<()> {
    let meta = std::fs::symlink_metadata(source)?;
    if meta.file_type().is_symlink() {
        #[cfg(unix)]
        std::os::unix::fs::symlink(std::fs::read_link(source)?, target)?;
        #[cfg(windows)]
        std::os::windows::fs::symlink_file(std::fs::read_link(source)?, target)?;
    } else {
        std::fs::copy(source, target)?;
    }
    Ok(())
}

/// Marks the file at `path` as changed now, also one that may not be written to. A copy can have the old modification
/// time, and build tools need to see that the file changed.
pub(crate) fn touch(path: &Path) {
    let mut options = std::fs::OpenOptions::new();
    #[cfg(windows)]
    std::os::windows::fs::OpenOptionsExt::access_mode(&mut options, 0x100); // FILE_WRITE_ATTRIBUTES
    #[cfg(not(windows))]
    options.read(true);
    if let Ok(file) = options.open(path) {
        let _ = file.set_modified(SystemTime::now());
    }
}

// MARK: - Rollback

/// Puts `changes` back to what HEAD has. Files HEAD does not have (added, never committed) are taken
/// out of the index and left on disk; untracked files are not touched. A submodule goes back to the commit HEAD has for
/// it (#170), unless something in it is changed and not committed.
///
/// Fails when nothing could be done. If git fails part of the way, what was done is returned
/// together with the error, so that it can still be undone.
pub fn rollback(changes: &[FileChange], root: &Path) -> Result<(Record, Option<Failure>)> {
    let targets: Vec<&FileChange> = changes.iter().filter(|c| can_roll_back(c)).collect();
    if targets.is_empty() {
        return Err(Failure::new(l("Nothing here can be rolled back.", "这里没有可以回滚的内容。")));
    }
    let mut asked: Vec<String> = Vec::new();
    for c in &targets {
        asked.push(c.path.clone());
        if let Some(old) = &c.old_path {
            asked.push(old.clone());
        }
    }
    let in_head = paths_in_head(&asked, root);

    let mut restore: Vec<String> = Vec::new(); // brought back from HEAD, in the index and on disk
    let mut unstage: Vec<String> = Vec::new(); // taken out of the index, left on disk
    let mut remove: Vec<String> = Vec::new(); // files that go away: the new name of a rename
    let mut submodules: Vec<String> = Vec::new(); // back at HEAD's commit, in the index and on disk
    let mut record = Record::new(root);
    let mut stuck: Option<Failure> = None;
    for change in targets {
        match &change.old_path {
            _ if change.is_submodule && in_head.contains(&change.path) => match submodule::outlook(change, root).obstacle {
                Some(obstacle) => stuck = stuck.or_else(|| Some(Failure::new(obstacle.message(change.name())))),
                None => submodules.push(change.path.clone()),
            },
            Some(old) if change.kind == ChangeKind::Renamed && in_head.contains(old) => {
                restore.push(old.clone());
                record.restage_absent.push(old.clone());
                if in_head.contains(&change.path) {
                    restore.push(change.path.clone());
                } else {
                    unstage.push(change.path.clone());
                    remove.push(change.path.clone());
                    record.restage_present.push(change.path.clone());
                }
            }
            _ if in_head.contains(&change.path) => restore.push(change.path.clone()),
            _ => {
                unstage.push(change.path.clone());
                record.restage_present.push(change.path.clone());
            }
        }
    }

    if let Some(stuck) = stuck.take_if(|_| restore.is_empty() && unstage.is_empty() && submodules.is_empty()) {
        return Err(stuck);
    }

    // Keep a copy of everything about to be overwritten or removed.
    let saved: Vec<String> = restore.iter().chain(remove.iter()).cloned().collect();
    keep_copies(&saved, &mut record)?;

    let failure = (|| -> Result<()> {
        // Of a submodule, git sets only the index right here; not what is checked out in it, whatever the user set.
        let from_head: Vec<String> = restore.iter().chain(submodules.iter()).cloned().collect();
        git_paths(&["-c", "submodule.recurse=false", "checkout", "HEAD"], &from_head, root, &[])?;
        git_paths(&["rm", "--cached", "-f", "-q", "--ignore-unmatch"], &unstage, root, &[])?;
        remove_files(&remove, root)?;
        follow(&submodules, &mut record).map_or(Ok(()), Err)
    })()
    .err()
    .or(stuck);
    for (entry, after) in record.entries.iter_mut().zip(stamps(&saved, root)) {
        entry.after = after;
    }
    Ok((record, failure))
}

/// Whether a change can go back at all: what git tracks. A submodule (#170) goes back to another commit where it is; one
/// whose folder was deleted or moved does not.
pub fn can_roll_back(change: &FileChange) -> bool {
    if change.is_submodule {
        return matches!(change.kind, ChangeKind::Modified | ChangeKind::Added | ChangeKind::Conflicted);
    }
    change.kind != ChangeKind::Untracked
}

/// Copies `paths` into a folder of the record's own, before they are overwritten or removed.
pub(crate) fn keep_copies(paths: &[String], record: &mut Record) -> Result<()> {
    if paths.is_empty() {
        return Ok(());
    }
    let directory = make_backup_directory_for(&record.root)?;
    record.directory = Some(directory.clone());
    match back_up(paths, &record.root, &directory, false) {
        Ok(copies) => {
            for (path, copy) in paths.iter().zip(copies) {
                record.entries.push(Entry { path: path.clone(), backup: copy.map(Backup::Copy), after: None });
            }
            Ok(())
        }
        Err(error) => {
            record.discard();
            Err(error)
        }
    }
}

/// Checks out in each of `submodules` the commit the index has for it. Returns the first failure.
pub(crate) fn follow(submodules: &[String], record: &mut Record) -> Option<Failure> {
    let mut failure = None;
    for path in submodules {
        let (moved, failed) = submodule::follow(path, &record.root);
        record.submodules.extend(moved);
        failure = failure.or(failed);
    }
    failure
}

// MARK: - One hunk

/// Puts one hunk of a working-tree file back to the base revision's lines.
///
/// `expected_left` and `expected_right` are the two sides of the diff as shown. If either file reads
/// differently now, nothing is written and `Stale` is returned, so a click never lands on lines
/// other than the ones that were on screen.
pub fn revert_hunk(
    request: &DiffRequest,
    hunk: &Hunk,
    expected_left: &[String],
    expected_right: &[String],
) -> Result<HunkResult> {
    let Source::Worktree { base } = &request.source else {
        return Err(Failure::new(l("Only local changes can be rolled back.", "只有本地变更可以回滚。")));
    };
    let root = &request.root;
    let path = request.full_path();
    let Some(new) = host::read_regular(&path) else { return Ok(HunkResult::Stale) };
    let Some(old) = git::blob(base, request.old_path.as_deref().unwrap_or(&request.path), root) else {
        return Ok(HunkResult::Stale);
    };
    if diff::is_utf16(&old) || diff::is_utf16(&new) {
        return Err(Failure::new(l("UTF-16 files can only be rolled back as a whole.", "UTF-16 文件只能整个回滚。")));
    }
    let lines = |d: &[u8]| text_codec::split_lines(&text_codec::decode(d));
    if lines(&old) != expected_left
        || lines(&new) != expected_right
        || line_ranges(&old).len() != expected_left.len()
        || line_ranges(&new).len() != expected_right.len()
    {
        return Ok(HunkResult::Stale);
    }
    let Some(result) = revert_hunk_bytes(hunk, &old, &new) else { return Ok(HunkResult::Stale) };
    if result == new {
        return Ok(HunkResult::Stale);
    }

    let directory = make_backup_directory_for(root)?;
    let mut record = Record::new(root);
    record.directory = Some(directory.clone());
    let one = std::slice::from_ref(&request.path);
    match back_up(one, root, &directory, false) {
        Ok(copies) => record.entries.push(Entry {
            path: request.path.clone(),
            backup: copies.into_iter().next().flatten().map(Backup::Copy),
            after: None,
        }),
        Err(error) => {
            record.discard();
            return Err(error);
        }
    }

    // Written in place: the file keeps its permissions, and whatever is watching it sees an edit, not a replacement.
    // Only over the bytes the change was worked out from.
    match host::write(&path, &result, &Expectation::Checksum(text_codec::posix_checksum(&new))) {
        WriteOutcome::Written => {}
        WriteOutcome::Changed(_) | WriteOutcome::Gone => {
            record.discard();
            return Ok(HunkResult::Stale);
        }
        WriteOutcome::Failed(message) => {
            record.discard();
            return Err(Failure::new(message));
        }
    }

    // With the last hunk gone the file is HEAD's again; drop anything still staged for it, so it leaves the list.
    if result == old && request.old_path.is_none() && base == "HEAD" {
        let _ = git_paths(&["checkout", "HEAD"], std::slice::from_ref(&request.path), root, &[]);
    }
    record.entries[0].after = stamps(one, root).into_iter().next().flatten();
    Ok(HunkResult::Reverted(Box::new(record)))
}

/// Overwrites a file's contents without replacing the file: new bytes over the old, then cut to length, so at no
/// moment is the file empty.
pub fn write_in_place(path: &Path, data: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let mut file = std::fs::OpenOptions::new().write(true).open(path)?;
    file.write_all(data)?;
    file.set_len(data.len() as u64)?;
    file.sync_data().ok();
    Ok(())
}

// MARK: - Delete

/// Moves new files (untracked, or added and never committed) to the Recycle Bin; on another computer (#13), which has
/// none, into a folder of copies there, where they stay until the operation can no longer be undone.
/// Returns what was moved and the paths that could not be.
pub fn trash(changes: &[FileChange], root: &Path) -> Result<(Record, Vec<String>)> {
    let candidates: Vec<&FileChange> =
        changes.iter().filter(|c| matches!(c.kind, ChangeKind::Untracked | ChangeKind::Added)).collect();
    // A file that has been committed in the meantime is no longer a new file; it stays.
    let in_head = paths_in_head(&candidates.iter().map(|c| c.path.clone()).collect::<Vec<_>>(), root);
    let targets: Vec<&FileChange> = candidates.iter().copied().filter(|c| !in_head.contains(&c.path)).collect();
    let mut failed: Vec<String> = candidates.iter().filter(|c| in_head.contains(&c.path)).map(|c| c.path.clone()).collect();
    let mut record = Record::new(root);
    let staged: Vec<String> = targets.iter().filter(|c| c.kind == ChangeKind::Added).map(|c| c.path.clone()).collect();
    git_paths(&["rm", "--cached", "-f", "-q", "--ignore-unmatch"], &staged, root, &[])?;
    record.restage_present = staged;
    let paths: Vec<String> = targets.iter().map(|c| c.path.clone()).collect();
    failed.extend(move_to_trash(&paths, &mut record)?);
    Ok((record, failed))
}

/// Moves files and folders of the file tree to the Recycle Bin (on another computer: aside, while it can be undone),
/// whatever git makes of them (#81). What git tracks then shows as deleted. Files staged as new and never committed
/// are taken out of the index first, so that it does not keep what is gone; undoing stages them again.
pub fn trash_paths(paths: &[String], root: &Path) -> Result<(Record, Vec<String>)> {
    let mut record = Record::new(root);
    let mut args: Vec<String> =
        ["--literal-pathspecs", "diff", "--cached", "--name-only", "-z", "--no-renames", "--diff-filter=A", "--"].iter().map(|s| s.to_string()).collect();
    args.extend(paths.iter().cloned());
    let staged = crate::util::split_nul(&git::run(root, args)?);
    git_paths(&["rm", "--cached", "-f", "-q", "--ignore-unmatch"], &staged, root, &[])?;
    record.restage_present = staged;
    let failed = move_to_trash(paths, &mut record)?;
    Ok((record, failed))
}

/// Moves `paths` to the Recycle Bin (aside, on another computer), adding an entry to `record` for each that went.
/// Returns the paths that could not be moved.
fn move_to_trash(paths: &[String], record: &mut Record) -> Result<Vec<String>> {
    let root = record.root.clone();
    if ssh::is_remote(&root) {
        let directory = make_backup_directory_for(&root)?;
        record.directory = Some(directory.clone());
        let (moved, not_moved) = remote::move_away(paths, &root, &directory)?;
        for (path, place) in paths.iter().zip(moved) {
            if let Some(place) = place {
                record.entries.push(Entry { path: path.clone(), backup: Some(Backup::Aside(place)), after: None });
            }
        }
        return Ok(not_moved);
    }
    let existing: Vec<(String, PathBuf)> =
        paths.iter().map(|p| (p.clone(), join_repo_path(&root, p))).filter(|(_, full)| stamp(full).is_some()).collect();
    let full_paths: Vec<PathBuf> = existing.iter().map(|(_, f)| f.clone()).collect();
    let moved = recycle::delete(&full_paths);
    let mut failed = Vec::new();
    for ((path, _), item) in existing.into_iter().zip(moved) {
        match item {
            Ok(item) => record.entries.push(Entry { path, backup: Some(Backup::Recycled(item)), after: None }),
            Err(_) => failed.push(path),
        }
    }
    Ok(failed)
}

// MARK: - Rename and move (#81)

/// Renames or moves the file or folder at `path` to `destination` (both relative to `root`), making the folders above
/// it as needed. What git tracks goes through `git mv`, so that the change lists as a rename; anything else is moved as
/// it is. Undoing moves it back, gives the index back what it had and takes away the folders the move made.
pub fn move_path(path: &str, destination: &str, root: &Path) -> Result<Record> {
    if path == destination {
        return Err(Failure::new(l("The new path is the same as the old one.", "新路径和原来的一样。")));
    }
    let case_only = path.to_lowercase() == destination.to_lowercase();
    let now = stamps(&[path.to_string(), destination.to_string()], root);
    if now[0].is_none() {
        return Err(Failure::new(lf!("“{path}” is no longer there.", "“{path}”已经不在了。")));
    }
    if !case_only && now[1].is_some() {
        return Err(Failure::new(lf!("“{destination}” already exists.", "“{destination}”已经存在。")));
    }
    // The folders the move makes, deepest first, for undoing to take away again.
    let above: Vec<String> = folders_above(destination).into_iter().rev().collect();
    let created: Vec<String> = above.iter().cloned().zip(stamps(&above, root)).filter(|(_, s)| s.is_none()).map(|(p, _)| p).collect();
    let tracked = tracked_paths(path, root)?;
    let moved_to: Vec<String> = tracked.iter().map(|p| format!("{destination}{}", &p[path.len()..])).collect();
    let all: Vec<String> = tracked.iter().chain(moved_to.iter()).cloned().collect();
    let before = if tracked.is_empty() { Default::default() } else { crate::staging::index_entries(&all, root)? };
    if tracked.is_empty() {
        move_item(path, destination, root)?;
    } else {
        // git moves the whole folder, what it does not track included, but wants the folder it goes into.
        if let Some((parent, _)) = destination.rsplit_once('/') {
            make_folder(parent, root)?;
        }
        git::run(root, ["--literal-pathspecs", "mv", "--", path, destination])?;
    }
    let mut record = Record::new(root);
    record.created_folders = created;
    // Undoing moves what is now at the destination back, if nothing has taken the old place since.
    record.entries.push(Entry { path: path.to_string(), backup: Some(Backup::Moved(join_repo_path(root, destination))), after: None });
    if !tracked.is_empty() {
        let after = crate::staging::index_entries(&all, root).unwrap_or_default();
        record.index = Some(Box::new(crate::staging::IndexSnapshot { before, after }));
    }
    Ok(record)
}

/// What git tracks at `path`: the file itself, or every file in the folder.
pub fn tracked_paths(path: &str, root: &Path) -> Result<Vec<String>> {
    let data = git::run(root, ["--literal-pathspecs", "ls-files", "-z", "--cached", "--", path])?;
    let prefix = format!("{path}/");
    let mut found: Vec<String> =
        crate::util::split_nul(&data).into_iter().filter(|p| p == path || p.starts_with(&prefix)).collect();
    found.sort();
    found.dedup();
    Ok(found)
}

/// The folders above `path`, the top one first.
fn folders_above(path: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut rest = path;
    while let Some((dir, _)) = rest.rsplit_once('/') {
        out.push(dir.to_string());
        rest = dir;
    }
    out.reverse();
    out
}

/// Moves the file or folder at `path` to `destination` as it is, making the folders above it as needed. A change of
/// case alone goes by way of another name, for disks that see both names as one.
fn move_item(path: &str, destination: &str, root: &Path) -> Result<()> {
    if ssh::is_remote(root) {
        return remote::move_item(path, destination, root);
    }
    let from = join_repo_path(root, path);
    let to = join_repo_path(root, destination);
    if let Some(parent) = to.parent() {
        std::fs::create_dir_all(parent)?;
    }
    if path != destination && path.to_lowercase() == destination.to_lowercase() {
        let aside = join_repo_path(root, &format!("{path}.diffcode-rename-{}", diff::unique_name()));
        std::fs::rename(&from, &aside)?;
        std::fs::rename(&aside, &to)?;
    } else {
        std::fs::rename(&from, &to)?;
    }
    Ok(())
}

/// Makes the folder at `path` (relative to `root`) and those above it.
fn make_folder(path: &str, root: &Path) -> Result<()> {
    if ssh::is_remote(root) {
        return remote::make_folder(path, root);
    }
    std::fs::create_dir_all(join_repo_path(root, path))?;
    Ok(())
}

/// Removes the folders at `paths`, in that order, where they are empty; leaves the others.
pub(crate) fn remove_empty_folders(paths: &[String], root: &Path) {
    if paths.is_empty() {
        return;
    }
    if ssh::is_remote(root) {
        remote::remove_empty_folders(paths, root);
        return;
    }
    for path in paths {
        // Fails, and leaves it, when something is in it.
        let _ = std::fs::remove_dir(join_repo_path(root, path));
    }
}

/// The path typed for a file or folder, without the "./" in front or the "/" behind (and with "/" for "\\").
pub fn normalized_path(text: &str) -> String {
    let mut path = text.trim().replace('\\', "/");
    while let Some(rest) = path.strip_prefix("./") {
        path = rest.to_string();
    }
    while path.ends_with('/') {
        path.pop();
    }
    path
}

/// Why `text` cannot be the new path of what is at `old`, None when it can (or when it is `old` itself, which changes
/// nothing). `taken` says whether a path is in use already; `windows_names` adds what Windows does not allow in a name.
pub fn new_path_problem(text: &str, old: &str, windows_names: bool, taken: impl Fn(&str) -> bool) -> Option<String> {
    let path = normalized_path(text);
    if path.is_empty() {
        return Some(l("Type a name", "请输入名字"));
    }
    if path == old {
        return None;
    }
    let parts: Vec<&str> = path.split('/').collect();
    if path.starts_with('/') || parts.iter().any(|p| p.is_empty() || *p == "." || *p == "..") {
        return Some(l("Use a path inside the project, like src/Main.kt", "请填写项目里的路径，例如 src/Main.kt"));
    }
    if parts.iter().any(|p| p.eq_ignore_ascii_case(".git")) {
        return Some(l("Nothing can go into .git", "不能放进 .git"));
    }
    if windows_names {
        if let Some(c) = path.chars().find(|c| "<>:\"|?*".contains(*c) || (*c as u32) < 32) {
            return Some(lf!("A name cannot hold “{c}”", "名字里不能有“{c}”"));
        }
        if parts.iter().any(|p| p.ends_with('.') || p.ends_with(' ')) {
            return Some(l("A name cannot end with a dot or a space", "名字不能以点或空格结尾"));
        }
    }
    if path.starts_with(&format!("{old}/")) {
        return Some(l("A folder cannot go inside itself", "不能把文件夹移到它自己里面"));
    }
    if path.to_lowercase() != old.to_lowercase() && taken(&path) {
        return Some(lf!("“{path}” already exists", "“{path}”已经存在"));
    }
    None
}

// MARK: - Undo

/// Takes an operation back. A file that has changed since the operation is left as it is and counted as skipped.
/// Returns the new stamp of every restored path (None where the file is gone again) and the number skipped.
pub fn undo(record: &Record) -> (Vec<(String, Option<Stamp>)>, usize) {
    let remote = ssh::is_remote(&record.root);
    let (mut restored, mut skipped) = if remote { remote::undo_there(record) } else { (Vec::new(), 0) };
    for entry in record.entries.iter().filter(|_| !remote) {
        let path = join_repo_path(&record.root, &entry.path);
        if stamp(&path) != entry.after {
            skipped += 1;
            continue;
        }
        match bring_back(entry, &path) {
            Ok(true) => restored.push((entry.path.clone(), stamp(&path))),
            _ => skipped += 1,
        }
    }
    for moved in &record.submodules {
        if submodule::undo(moved, &record.root) {
            restored.push((moved.path.clone(), None));
        } else {
            skipped += 1;
        }
    }
    remove_empty_folders(&record.created_folders, &record.root);
    if let Some(index) = &record.index {
        // The index as it was, where nothing has changed it since.
        let (given, left) = crate::staging::restore_index(index, &record.root);
        skipped += left;
        let given: Vec<String> = given.into_iter().filter(|path| !restored.iter().any(|(p, _)| p == path)).collect();
        let now = stamps(&given, &record.root);
        restored.extend(given.into_iter().zip(now));
        return (restored, skipped);
    }
    let present: Vec<String> = record
        .restage_present
        .iter()
        .zip(stamps(&record.restage_present, &record.root))
        .filter(|(_, s)| s.is_some())
        .map(|(p, _)| p.clone())
        .collect();
    let absent: Vec<String> = record
        .restage_absent
        .iter()
        .zip(stamps(&record.restage_absent, &record.root))
        .filter(|(_, s)| s.is_none())
        .map(|(p, _)| p.clone())
        .collect();
    let all: Vec<String> = present.into_iter().chain(absent).collect();
    let _ = git_paths(&["add", "-A"], &all, &record.root, &[]);
    (restored, skipped)
}

/// Puts back what `entry` kept. What the operation left at `path` steps aside for it, and returns when that fails.
fn bring_back(entry: &Entry, path: &Path) -> std::io::Result<bool> {
    let aside = path.with_file_name(format!(".diffcode-{}", diff::unique_name()));
    if entry.after.is_some() {
        std::fs::rename(path, &aside)?;
    }
    let outcome = put_back(entry, path);
    if entry.after.is_some() {
        if matches!(outcome, Ok(true)) {
            let _ = std::fs::remove_file(&aside);
        } else {
            let _ = std::fs::remove_file(path);
            std::fs::rename(&aside, path)?;
        }
    }
    outcome
}

/// Puts back what `entry` kept at `path`, where nothing is; false when it cannot be found any more.
fn put_back(entry: &Entry, path: &Path) -> std::io::Result<bool> {
    let place = match &entry.backup {
        None => return Ok(true),
        Some(Backup::Recycled(None) | Backup::Aside(_)) => return Ok(false),
        Some(Backup::Moved(place)) if stamp(place).is_none() => return Ok(false),
        Some(place) => place,
    };
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    match place {
        Backup::Moved(place) => std::fs::rename(place, path)?,
        Backup::Recycled(Some(item)) => {
            recycle::restore(item, path);
            return Ok(stamp(path).is_some());
        }
        Backup::Copy(copy) => {
            copy_file(copy, path)?;
            touch(path);
        }
        Backup::Recycled(None) | Backup::Aside(_) => return Ok(false),
    }
    Ok(true)
}

/// The system's Recycle Bin. On Windows the real one, with restore; elsewhere (the development harness) a folder
/// in the scratch directory standing in for it.
pub mod recycle {
    use std::path::{Path, PathBuf};

    #[cfg(any(windows, target_os = "linux"))]
    #[derive(Clone, Debug)]
    pub struct Item(trash::TrashItem);

    #[cfg(not(any(windows, target_os = "linux")))]
    #[derive(Clone, Debug)]
    pub struct Item(PathBuf);

    /// How the bin spells a path, to find an item again by where it came from.
    #[cfg(windows)]
    fn key(p: &Path) -> String {
        let s = p.to_string_lossy().replace('/', "\\");
        s.strip_prefix(r"\\?\").unwrap_or(&s).to_lowercase()
    }

    #[cfg(target_os = "linux")]
    fn key(p: &Path) -> String {
        p.to_string_lossy().into_owned()
    }

    /// What it takes to find something again that was moved to the bin.
    #[cfg(any(windows, target_os = "linux"))]
    #[derive(Clone, Debug)]
    pub struct Thrown {
        key: String,
        stamp: Option<super::Stamp>,
        /// Seconds since 1970.
        at: i64,
    }

    #[cfg(any(windows, target_os = "linux"))]
    impl Thrown {
        /// What is at `path` before it goes. The bin remembers the full path; the one given may go through a short (8.3)
        /// name such as C:\Users\RUNNER~1 or a symbolic link, so it is resolved while the file is still there. A link that
        /// goes to the bin is not where it leads.
        fn of(path: &Path) -> Self {
            let full = match (path.is_symlink(), path.parent(), path.file_name()) {
                (true, Some(parent), Some(name)) => std::fs::canonicalize(parent).map(|p| p.join(name)),
                _ => std::fs::canonicalize(path),
            };
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64);
            Thrown { key: key(&full.unwrap_or_else(|_| path.to_path_buf())), stamp: super::stamp(path), at: now }
        }

        /// Whether `item`, of the same path, is it rather than an earlier file.
        fn is(&self, item: &trash::TrashItem) -> bool {
            #[cfg(windows)]
            let place = PathBuf::from(&item.id);
            // The bin's note about the file is what is listed there.
            #[cfg(not(windows))]
            let place = {
                let note = Path::new(&item.id);
                let bin = note.parent().and_then(Path::parent).unwrap_or(note);
                bin.join("files").join(note.file_stem().unwrap_or_default())
            };
            let there = super::stamp(&place);
            // On another disk it is a copy, with a time of its own.
            let was_just_thrown = (item.time_deleted - self.at).abs() <= 2 && there.map(|s| s.size) == self.stamp.map(|s| s.size);
            there.is_some() && (there == self.stamp || was_just_thrown)
        }
    }

    #[cfg(not(any(windows, target_os = "linux")))]
    #[derive(Clone, Debug)]
    pub struct Thrown(PathBuf);

    /// Whether the drive `path` is on has no bin: one on the network, where Windows deletes at once what is to go there
    /// and does not say so.
    pub fn is_missing(path: &Path) -> bool {
        #[cfg(windows)]
        {
            use std::path::{Component, Prefix};
            const DRIVE_REMOTE: u32 = 4;
            let Some(Component::Prefix(prefix)) = path.components().next() else { return false };
            match prefix.kind() {
                Prefix::UNC(..) | Prefix::VerbatimUNC(..) => true,
                Prefix::Disk(letter) | Prefix::VerbatimDisk(letter) => {
                    let root = [letter as u16, b':' as u16, b'\\' as u16, 0];
                    // SAFETY: the root ends in a zero, and is only read during the call.
                    unsafe { windows_sys::Win32::Storage::FileSystem::GetDriveTypeW(root.as_ptr()) == DRIVE_REMOTE }
                }
                _ => false,
            }
        }
        #[cfg(not(windows))]
        {
            let _ = path;
            false
        }
    }

    /// Moves what is at `path` to the Recycle Bin (the Trash on Linux); an error when it was not moved, as when another
    /// program has it open.
    pub fn throw(path: &Path) -> Result<Thrown, String> {
        #[cfg(test)]
        match BIN.get() {
            Bin::Works => {}
            Bin::IsMissing => return Err("no bin here".into()),
            Bin::DeletesAtOnce => {
                #[cfg(any(windows, target_os = "linux"))]
                let thrown = Thrown::of(path);
                #[cfg(not(any(windows, target_os = "linux")))]
                let thrown = Thrown(path.join("nowhere"));
                std::fs::remove_file(path).unwrap();
                return Ok(thrown);
            }
        }
        move_there(path)
    }

    #[cfg(any(windows, target_os = "linux"))]
    fn move_there(path: &Path) -> Result<Thrown, String> {
        let thrown = Thrown::of(path);
        trash::delete(path).map_err(|e| e.to_string())?;
        Ok(thrown)
    }

    /// The items to restore what was thrown away from; None for what the bin does not have, as a drive can delete at once
    /// what was to go there. `surely`: nor for one that may be an earlier file of that path. Lists all of the bin, which
    /// takes a while when it is full.
    #[cfg(any(windows, target_os = "linux"))]
    pub fn find(thrown: &[Option<&Thrown>], surely: bool) -> Vec<Option<Item>> {
        let mut candidates: std::collections::HashMap<&str, Vec<trash::TrashItem>> = thrown.iter().flatten().map(|t| (t.key.as_str(), Vec::new())).collect();
        if !candidates.is_empty() {
            for item in trash::os_limited::list().unwrap_or_default() {
                if let Some(items) = candidates.get_mut(key(&item.original_path()).as_str()) {
                    items.push(item);
                }
            }
        }
        let found = |t: &Thrown| {
            let items = &candidates[t.key.as_str()];
            let latest = || items.iter().max_by_key(|item| item.time_deleted).filter(|_| !surely);
            items.iter().find(|item| t.is(item)).or_else(latest).cloned().map(Item)
        };
        thrown.iter().map(|t| t.and_then(found)).collect()
    }

    /// Moves each path to the Recycle Bin (the Trash on Linux). Per path: the item to restore it from (None when it
    /// was recycled but cannot be found there again, so it cannot be undone), or an error when it was not moved.
    pub fn delete(paths: &[PathBuf]) -> Vec<Result<Option<Item>, String>> {
        let thrown: Vec<Result<Thrown, String>> = paths.iter().map(|path| throw(path)).collect();
        let found = find(&thrown.iter().map(|t| t.as_ref().ok()).collect::<Vec<_>>(), false);
        thrown.into_iter().zip(found).map(|(thrown, item)| thrown.map(|_| item)).collect()
    }

    /// How the bin of a test's drive is.
    #[cfg(test)]
    #[derive(Clone, Copy)]
    pub enum Bin {
        Works,
        IsMissing,
        /// Says that the file went there.
        DeletesAtOnce,
    }

    #[cfg(test)]
    thread_local! {
        static BIN: std::cell::Cell<Bin> = const { std::cell::Cell::new(Bin::Works) };
    }

    #[cfg(test)]
    pub fn with_bin<T>(bin: Bin, work: impl FnOnce() -> T) -> T {
        BIN.set(bin);
        let out = work();
        BIN.set(Bin::Works);
        out
    }

    /// Takes what a test threw away out of the bin again, which is the real one.
    #[cfg(test)]
    pub fn forget(record: &super::Record) {
        #[cfg(any(windows, target_os = "linux"))]
        for entry in &record.entries {
            if let Some(super::Backup::Recycled(Some(item))) = &entry.backup {
                let _ = trash::os_limited::purge_all([item.0.clone()]);
            }
        }
        record.discard();
    }

    #[cfg(any(windows, target_os = "linux"))]
    pub fn restore(item: &Item, _to: &Path) -> bool {
        trash::os_limited::restore_all([item.0.clone()]).is_ok()
    }

    /// The Mac harness has no bin to use: a folder in the scratch directory stands in for it, for this run only.
    #[cfg(not(any(windows, target_os = "linux")))]
    fn move_there(path: &Path) -> Result<Thrown, String> {
        let place = crate::diff::scratch_directory().join("recycle").join(crate::diff::unique_name());
        std::fs::create_dir_all(&place).map_err(|e| e.to_string())?;
        let target = place.join(path.file_name().unwrap_or_default());
        std::fs::rename(path, &target).map_err(|e| e.to_string())?;
        Ok(Thrown(target))
    }

    #[cfg(not(any(windows, target_os = "linux")))]
    pub fn find(thrown: &[Option<&Thrown>], _surely: bool) -> Vec<Option<Item>> {
        thrown.iter().map(|t| t.filter(|t| super::stamp(&t.0).is_some()).map(|t| Item(t.0.clone()))).collect()
    }

    #[cfg(not(any(windows, target_os = "linux")))]
    pub fn restore(item: &Item, to: &Path) -> bool {
        std::fs::rename(&item.0, to).is_ok()
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub fn repo() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        sh(root, &["init", "-q", "-b", "main"]);
        sh(root, &["config", "user.email", "t@example.com"]);
        sh(root, &["config", "user.name", "t"]);
        sh(root, &["config", "commit.gpgsign", "false"]);
        // These fixtures assert exact bytes, independent of the user's Windows Git settings.
        sh(root, &["config", "core.autocrlf", "false"]);
        dir
    }

    pub fn sh(root: &Path, args: &[&str]) -> String {
        git::cmd(root, args.iter().copied()).run_string().unwrap()
    }

    #[test]
    fn reverts_one_hunk_by_bytes() {
        let old = b"a\r\nb\r\nc\r\n";
        let new = b"a\r\nB\r\nc\r\nd";
        let back = revert_hunk_bytes(&Hunk::lines(1, 1, 1, 1), old, new).unwrap();
        assert_eq!(back, b"a\r\nb\r\nc\r\nd");
        // Removing the last line that lacked a newline: the piece before it keeps its own.
        let back = revert_hunk_bytes(&Hunk::lines(3, 0, 3, 1), old, new).unwrap();
        assert_eq!(back, b"a\r\nB\r\nc\r\n");
        assert_eq!(line_ranges(b"x\ny"), vec![0..2, 2..3]);
        // LF in git, CRLF on disk: what comes back ends like the rest of the file.
        assert_eq!(revert_hunk_bytes(&Hunk::lines(1, 1, 1, 1), b"a\nb\nc\n", new).unwrap(), b"a\r\nb\r\nc\r\nd");
    }

    #[test]
    fn rollback_and_undo() {
        if !git::is_available() {
            return;
        }
        let dir = repo();
        let root = dir.path();
        std::fs::write(root.join("a.txt"), "one\n").unwrap();
        sh(root, &["add", "."]);
        sh(root, &["commit", "-q", "-m", "init"]);
        std::fs::write(root.join("a.txt"), "two\n").unwrap();
        std::fs::write(root.join("new.txt"), "fresh\n").unwrap();
        sh(root, &["add", "new.txt"]);
        let status = git::status(root, None).unwrap();
        let (record, failure) = rollback(&status.changes, root).unwrap();
        assert!(failure.is_none());
        assert_eq!(std::fs::read_to_string(root.join("a.txt")).unwrap(), "one\n");
        assert!(root.join("new.txt").exists(), "added files stay on disk");
        let after = git::status(root, None).unwrap();
        assert_eq!(after.changes.len(), 1);
        assert_eq!(after.changes[0].kind, ChangeKind::Untracked);

        let (restored, skipped) = undo(&record);
        assert_eq!(skipped, 0);
        assert_eq!(restored.len(), 1);
        assert_eq!(std::fs::read_to_string(root.join("a.txt")).unwrap(), "two\n");
        let again = git::status(root, None).unwrap();
        assert!(again.changes.iter().any(|c| c.path == "new.txt" && c.kind == ChangeKind::Added));
        record.discard();
    }

    #[test]
    fn revert_one_hunk_in_the_working_tree() {
        if !git::is_available() {
            return;
        }
        let dir = repo();
        let root = dir.path();
        std::fs::write(root.join("f.txt"), "1\n2\n3\n4\n5\n").unwrap();
        sh(root, &["add", "."]);
        sh(root, &["commit", "-q", "-m", "init"]);
        std::fs::write(root.join("f.txt"), "1\nTWO\n3\n4\nFIVE\n").unwrap();
        let request = DiffRequest {
            root: root.to_path_buf(),
            path: "f.txt".into(),
            old_path: None,
            kind: Some(ChangeKind::Modified),
            source: Source::Worktree { base: "HEAD".into() },
            ignore_whitespace: false,
            index_version: None,
        };
        let doc = diff::load(&request);
        assert_eq!(doc.hunks().len(), 2);
        let result =
            revert_hunk(&request, &doc.hunks()[0], doc.left.lines(), doc.right.lines()).unwrap();
        let HunkResult::Reverted(record) = result else { panic!("stale") };
        assert_eq!(std::fs::read_to_string(root.join("f.txt")).unwrap(), "1\n2\n3\n4\nFIVE\n");
        // The same click again, on what is now an out-of-date diff, changes nothing.
        let stale = revert_hunk(&request, &doc.hunks()[0], doc.left.lines(), doc.right.lines()).unwrap();
        assert!(matches!(stale, HunkResult::Stale));
        undo(&record);
        assert_eq!(std::fs::read_to_string(root.join("f.txt")).unwrap(), "1\nTWO\n3\n4\nFIVE\n");
    }

    #[test]
    fn trash_and_restore() {
        if !git::is_available() {
            return;
        }
        let dir = repo();
        let root = dir.path();
        std::fs::write(root.join("keep.txt"), "k\n").unwrap();
        sh(root, &["add", "."]);
        sh(root, &["commit", "-q", "-m", "init"]);
        std::fs::create_dir_all(root.join("sub")).unwrap();
        std::fs::write(root.join("sub/new.txt"), "n\n").unwrap();
        let status = git::status(root, None).unwrap();
        let (record, failed) = trash(&status.changes, root).unwrap();
        assert!(failed.is_empty());
        assert!(!root.join("sub/new.txt").exists());
        assert!(matches!(record.entries[0].backup, Some(Backup::Recycled(Some(_)))), "lost in the Recycle Bin: {:?}", record.entries);
        let (_, skipped) = undo(&record);
        assert_eq!(skipped, 0);
        assert_eq!(std::fs::read_to_string(root.join("sub/new.txt")).unwrap(), "n\n");
    }

    /// What the bin has of a path may be an earlier file, when the drive deleted the last one at once.
    #[cfg(any(windows, target_os = "linux"))]
    #[test]
    fn an_earlier_file_in_the_bin_is_not_taken_for_the_last_one() {
        use recycle::{find, throw, with_bin, Bin};
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("a.txt");
        std::fs::write(&file, "the first").unwrap();
        let first = throw(&file).unwrap();
        std::fs::write(&file, "the second one").unwrap();
        let second = with_bin(Bin::DeletesAtOnce, || throw(&file).unwrap());
        let found = find(&[Some(&first), Some(&second), None], true);
        assert!(matches!(&found[..], [Some(_), None, None]), "{found:?}");
        assert!(find(&[Some(&second)], false)[0].is_some());
        // Not left in the bin.
        assert!(recycle::restore(found[0].as_ref().unwrap(), &file));
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "the first");
    }

    #[test]
    fn undo_skips_what_the_recycle_bin_lost() {
        let dir = tempfile::tempdir().unwrap();
        let mut record = Record::new(dir.path());
        record.entries.push(Entry { path: "gone.txt".into(), backup: Some(Backup::Recycled(None)), after: None });
        let (restored, skipped) = undo(&record);
        assert!(restored.is_empty());
        assert_eq!(skipped, 1);
    }

    fn committed(files: &[(&str, &str)]) -> tempfile::TempDir {
        let dir = repo();
        let root = dir.path();
        for (path, text) in files {
            let full = join_repo_path(root, path);
            std::fs::create_dir_all(full.parent().unwrap()).unwrap();
            std::fs::write(full, text).unwrap();
        }
        sh(root, &["add", "."]);
        sh(root, &["commit", "-q", "-m", "init"]);
        dir
    }

    fn short_status(root: &Path) -> String {
        sh(root, &["status", "--porcelain", "--untracked-files=all"])
    }

    #[test]
    fn a_tracked_file_is_renamed_with_git_mv_and_comes_back() {
        if !git::is_available() {
            return;
        }
        let dir = committed(&[("src/cart.js", "cart\n")]);
        let root = dir.path();
        let record = move_path("src/cart.js", "src/model/basket.js", root).unwrap();
        assert_eq!(std::fs::read_to_string(root.join("src/model/basket.js")).unwrap(), "cart\n");
        assert_eq!(short_status(root), "R  src/cart.js -> src/model/basket.js\n");
        let (_, skipped) = undo(&record);
        assert_eq!(skipped, 0);
        assert_eq!(short_status(root), "");
        assert!(root.join("src/cart.js").exists());
        assert!(!root.join("src/model").exists(), "the folder the move made goes with it");
    }

    #[test]
    fn a_folder_moves_with_what_git_does_not_track_in_it() {
        if !git::is_available() {
            return;
        }
        let dir = committed(&[("src/cart.js", "cart\n"), ("src/pay.js", "pay\n")]);
        let root = dir.path();
        std::fs::write(root.join("src/notes.txt"), "mine\n").unwrap();
        let record = move_path("src", "lib/main", root).unwrap();
        assert!(!root.join("src").exists());
        assert_eq!(std::fs::read_to_string(root.join("lib/main/notes.txt")).unwrap(), "mine\n");
        let status = short_status(root);
        assert!(status.contains("R  src/cart.js -> lib/main/cart.js"), "{status}");
        assert!(status.contains("?? lib/main/notes.txt"), "{status}");
        undo(&record);
        assert_eq!(short_status(root), "?? src/notes.txt\n");
        assert!(!root.join("lib").exists());
    }

    #[test]
    fn an_untracked_file_moves_as_it_is_and_nothing_lands_on_what_is_there() {
        if !git::is_available() {
            return;
        }
        let dir = committed(&[("keep.txt", "k\n")]);
        let root = dir.path();
        std::fs::write(root.join("scratch.txt"), "draft\n").unwrap();
        assert!(move_path("scratch.txt", "keep.txt", root).is_err());
        assert_eq!(std::fs::read_to_string(root.join("keep.txt")).unwrap(), "k\n");
        let record = move_path("scratch.txt", "notes/scratch.txt", root).unwrap();
        assert_eq!(short_status(root), "?? notes/scratch.txt\n");
        undo(&record);
        assert_eq!(std::fs::read_to_string(root.join("scratch.txt")).unwrap(), "draft\n");
    }

    #[test]
    fn a_tracked_folder_goes_to_the_bin_and_comes_back() {
        if !git::is_available() {
            return;
        }
        let dir = committed(&[("src/cart.js", "cart\n")]);
        let root = dir.path();
        std::fs::write(root.join("src/new.js"), "new\n").unwrap();
        sh(root, &["add", "src/new.js"]);
        let (record, failed) = trash_paths(&["src".to_string()], root).unwrap();
        assert!(failed.is_empty());
        assert!(!root.join("src").exists());
        assert_eq!(short_status(root), " D src/cart.js\n", "the file only staged as new leaves the index too");
        let (_, skipped) = undo(&record);
        assert_eq!(skipped, 0);
        assert_eq!(short_status(root), "A  src/new.js\n");
    }

    #[test]
    fn typed_paths_are_checked() {
        let taken = ["src", "src/Cart.kt", "docs.md"];
        let problem = |text: &str, old: &str, windows: bool| new_path_problem(text, old, windows, |p| taken.contains(&p));
        assert_eq!(problem("src/Basket.kt", "src/Cart.kt", true), None);
        assert_eq!(problem("./lib\\Cart.kt/", "src/Cart.kt", true), None);
        assert_eq!(problem("src/Cart.kt", "src/Cart.kt", true), None, "unchanged: nothing to do");
        assert_eq!(problem("src/cart.kt", "src/Cart.kt", true), None, "a change of case");
        for bad in ["", "docs.md", "/etc/Cart.kt", "../Cart.kt", "src//x", ".git/x"] {
            assert!(problem(bad, "src/Cart.kt", false).is_some(), "{bad}");
        }
        assert!(problem("src/inner", "src", false).is_some(), "a folder into itself");
        assert!(problem("src/a:b.kt", "src/Cart.kt", true).is_some());
        assert_eq!(problem("src/a:b.kt", "src/Cart.kt", false), None, "other systems allow it");
        assert!(problem("src/name.", "src/Cart.kt", true).is_some());
        assert_eq!(normalized_path(" ./a\\b/ "), "a/b");
    }
}
