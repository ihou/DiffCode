//! Files of one side of a comparison copied over those of the other (#201): whole files, onto this computer's disks.
//! What was there goes to the Recycle Bin, and all of it can be undone.

use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::time::Duration;

use crate::diff::{join_repo_path, unique_name};
use crate::folder_comparison::Progress;
use crate::lang::l;
use crate::lf;
use crate::working_tree::{self, recycle, stamp, Backup, Entry, Failure, Record, Result};
use crate::{host, ssh};

/// A file to copy.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Item {
    pub from: PathBuf,
    /// Where to, from the folder that is changed on, with forward slashes.
    pub path: String,
    /// There was a file at `path` when the two sides were compared. Where there was none, one found by now is left alone.
    pub replaces: bool,
}

#[derive(Debug, Default)]
pub struct Outcome {
    /// To undo it.
    pub record: Record,
    pub replaced: usize,
    pub added: usize,
    /// The files that were not copied: what was there still is.
    pub refused: Vec<Refused>,
    /// How many of the old files are not in the Recycle Bin: only undoing brings those back.
    pub not_in_bin: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refused {
    pub path: String,
    pub reason: String,
    /// The file there could not be moved to the Recycle Bin. It is only replaced once that was agreed to.
    pub has_no_bin: bool,
}

/// The file a link at `path` leads to; `path` itself when it is no link, or leads nowhere.
pub fn where_it_leads(path: &Path) -> PathBuf {
    if !path.is_symlink() {
        return path.to_path_buf();
    }
    let Ok(file) = std::fs::canonicalize(path) else { return path.to_path_buf() };
    // Windows says it in a way that not every program takes.
    match file.to_str().and_then(|f| f.strip_prefix(r"\\?\")) {
        Some(plain) if !plain.starts_with("UNC") => PathBuf::from(plain),
        _ => file,
    }
}

/// Copies `items` into `folder`, one after another until `progress` is stopped. `moved` is called after each.
/// `without_bin`: a file that cannot go to the Recycle Bin is replaced too, and kept only for undoing.
pub fn overwrite(items: &[Item], folder: &Path, without_bin: bool, progress: &Progress, moved: impl Fn()) -> Result<Outcome> {
    let directory = working_tree::make_backup_directory()?;
    let mut hold = Hold { beside: folder.join(hidden_name()), directory: directory.clone(), count: 0 };
    let mut out = Outcome { record: Record::new(folder), ..Default::default() };
    // The old files, by their place among the entries.
    let mut held: Vec<(usize, PathBuf, Option<recycle::Thrown>)> = Vec::new();
    progress.total.store(items.len(), Ordering::Relaxed);
    for item in items {
        if progress.stopped.load(Ordering::Relaxed) {
            break;
        }
        match copy(item, folder, without_bin, &mut hold, &mut out.record.created_folders) {
            Ok(old) => {
                match old {
                    Some((place, thrown)) => held.push((out.record.entries.len(), place, thrown)),
                    None => out.added += 1,
                }
                out.record.entries.push(Entry { path: item.path.clone(), backup: None, after: stamp(&join_repo_path(folder, &item.path)) });
            }
            Err(trouble) => {
                let (reason, has_no_bin) = match trouble {
                    Trouble::NoBin(reason) => (reason, true),
                    Trouble::Other(e) => (e.message, false),
                };
                out.refused.push(Refused { path: item.path.clone(), reason, has_no_bin });
            }
        }
        progress.done.fetch_add(1, Ordering::Relaxed);
        moved();
    }
    out.replaced = held.len();
    // Listing the bin takes a while when it is full, so it is done once.
    let found = recycle::find(&held.iter().map(|(_, _, thrown)| thrown.as_ref()).collect::<Vec<_>>(), true);
    for ((index, place, _), item) in held.into_iter().zip(found) {
        out.record.entries[index].backup = Some(match item {
            Some(item) => {
                let _ = std::fs::remove_file(&place);
                Backup::Recycled(Some(item))
            }
            None => {
                out.not_in_bin += 1;
                Backup::Copy(keep(place, &directory))
            }
        });
    }
    let _ = std::fs::remove_dir(&hold.beside);
    working_tree::remove_empty_folders(&out.record.created_folders, folder);
    out.record.created_folders.retain(|path| stamp(&join_repo_path(folder, path)).is_some());
    out.record.directory = Some(directory);
    Ok(out)
}

enum Trouble {
    NoBin(String),
    Other(Failure),
}

impl<E: Into<Failure>> From<E> for Trouble {
    fn from(e: E) -> Self {
        Trouble::Other(e.into())
    }
}

/// The file that was replaced: where it is held on to, and what finds it in the bin when it went there.
type Old = (PathBuf, Option<recycle::Thrown>);

/// Copies one file, and returns the one it replaced. After an error what was there still is.
fn copy(item: &Item, folder: &Path, without_bin: bool, hold: &mut Hold, created: &mut Vec<String>) -> std::result::Result<Option<Old>, Trouble> {
    let to = join_repo_path(folder, &item.path);
    is_replaced(item, &to)?;
    make_folders(&item.path, folder, created)?;
    // Beside its place first, so that nothing is touched before all of it is there.
    let new = to.with_file_name(hidden_name());
    let mut attempt = || {
        copy_whole(&item.from, &new)?;
        // Copying can take minutes.
        if !is_replaced(item, &to)? {
            rename(&new, &to)?;
            return Ok(None);
        }
        let place = hold.on_to(&to)?;
        let thrown = match recycle::throw(&to) {
            Ok(thrown) => Some(thrown),
            Err(_) if without_bin => None,
            Err(reason) => {
                let _ = std::fs::remove_file(&place);
                return Err(Trouble::NoBin(reason));
            }
        };
        match rename(&new, &to) {
            Ok(()) => Ok(Some((place, thrown))),
            Err(e) => {
                if stamp(&to).is_some() {
                    let _ = std::fs::remove_file(&place);
                } else {
                    rename(&place, &to).or_else(|_| working_tree::copy_file(&place, &to))?;
                }
                Err(e.into())
            }
        }
    };
    let outcome = attempt();
    if outcome.is_err() {
        let _ = std::fs::remove_file(&new);
    }
    outcome
}

/// Whether a file is at `to` and may be replaced; an error for anything else that is in the way.
fn is_replaced(item: &Item, to: &Path) -> Result<bool> {
    let Ok(there) = std::fs::symlink_metadata(to) else { return Ok(false) };
    if there.is_dir() {
        return Err(Failure::new(l("There is a folder of that name.", "那里有一个同名的文件夹。")));
    }
    if !item.replaces {
        return Err(Failure::new(l(
            "There is a file of that name by now, or one that differs from it in upper and lower case only.",
            "那里现在已经有同名的文件，或者只有大小写不同的文件。",
        )));
    }
    if std::fs::canonicalize(&item.from).is_ok_and(|from| std::fs::canonicalize(to).is_ok_and(|to| from == to)) {
        return Err(Failure::new(l("Both sides are the same file.", "两侧是同一个文件。")));
    }
    Ok(true)
}

/// Makes the folders `path` goes into, noting them in `created`, deepest first. Not through a link, which may lead
/// anywhere, though the other side has a folder there.
fn make_folders(path: &str, folder: &Path, created: &mut Vec<String>) -> Result<()> {
    for (end, _) in path.match_indices('/') {
        let above = &path[..end];
        let full = join_repo_path(folder, above);
        match std::fs::symlink_metadata(&full) {
            Ok(there) if there.is_dir() => {}
            Ok(_) => return Err(Failure::new(lf!("“{above}” is no folder there, but a file or a link.", "那里的“{above}”不是文件夹，而是文件或链接。"))),
            Err(_) => {
                std::fs::create_dir(&full)?;
                created.insert(0, above.to_string());
            }
        }
    }
    Ok(())
}

/// For what is there only while the files are copied.
fn hidden_name() -> String {
    format!(".diffcode-{}", unique_name())
}

/// The file at `from`, which can be a server's, or the link itself.
fn copy_whole(from: &Path, to: &Path) -> Result<()> {
    let is_gone = || Failure::new(l("The file to copy is no longer there.", "要复制的文件已经不在了。"));
    if ssh::is_remote(from) {
        let bytes = host::read_or_explain(from).map_err(Failure::new)?.ok_or_else(is_gone)?;
        return Ok(std::fs::write(to, bytes)?);
    }
    let there = std::fs::symlink_metadata(from).map_err(|_| is_gone())?;
    if !there.is_file() && !there.file_type().is_symlink() {
        // Reading a pipe would wait for ever.
        return Err(Failure::new(l("What was to be copied is no file.", "要复制的不是文件。")));
    }
    working_tree::copy_file(from, to)?;
    if there.is_file() {
        working_tree::touch(to);
    }
    Ok(())
}

/// Holds on to the old files until they are known to be in the bin: a drive can delete at once what was to go there.
struct Hold {
    /// In the folder that is changed: second names of the files, which cost nothing.
    beside: PathBuf,
    /// Copies, on disks without such names: where undoing looks for them too.
    directory: PathBuf,
    count: usize,
}

impl Hold {
    fn on_to(&mut self, path: &Path) -> Result<PathBuf> {
        self.count += 1;
        let name = self.count.to_string();
        let _ = std::fs::create_dir(&self.beside);
        let second = self.beside.join(&name);
        if !path.is_symlink() && std::fs::hard_link(path, &second).is_ok() {
            return Ok(second);
        }
        let copy = self.directory.join(name);
        working_tree::copy_file(path, &copy)?;
        Ok(copy)
    }
}

/// Moves what is held at `place` to `directory`, where it stays for as long as it can be undone.
fn keep(place: PathBuf, directory: &Path) -> PathBuf {
    if place.starts_with(directory) {
        return place;
    }
    let kept = directory.join(unique_name());
    if std::fs::rename(&place, &kept).is_err() {
        // On another disk.
        if working_tree::copy_file(&place, &kept).is_err() {
            return place;
        }
        let _ = std::fs::remove_file(&place);
    }
    kept
}

/// On Windows a virus scanner can hold a file that was just written for a moment.
fn rename(from: &Path, to: &Path) -> std::io::Result<()> {
    let mut pauses = [20, 60, 180, 500].into_iter().filter(|_| cfg!(windows));
    loop {
        match (std::fs::rename(from, to), pauses.next()) {
            (Err(_), Some(pause)) => std::thread::sleep(Duration::from_millis(pause)),
            (outcome, _) => return outcome,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use recycle::{with_bin, Bin};
    use std::time::SystemTime;

    fn write(root: &Path, files: &[(&str, &str)]) {
        for (path, text) in files {
            let file = join_repo_path(root, path);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(file, text).unwrap();
        }
    }

    /// Every file and link below `root` with what is in it, and every folder with nothing in it.
    fn all(root: &Path) -> Vec<(String, String)> {
        let mut found = Vec::new();
        let mut folders = vec![root.to_path_buf()];
        while let Some(folder) = folders.pop() {
            let inside: Vec<_> = std::fs::read_dir(&folder).unwrap().map(|e| e.unwrap()).collect();
            let name = |p: &Path| p.strip_prefix(root).unwrap().to_string_lossy().replace('\\', "/");
            if inside.is_empty() && folder != root {
                found.push((name(&folder), "a folder".into()));
            }
            for entry in inside {
                let kind = entry.file_type().unwrap();
                if kind.is_dir() {
                    folders.push(entry.path());
                } else if kind.is_symlink() {
                    found.push((name(&entry.path()), format!("-> {}", std::fs::read_link(entry.path()).unwrap().display())));
                } else {
                    found.push((name(&entry.path()), std::fs::read_to_string(entry.path()).unwrap()));
                }
            }
        }
        found.sort();
        found
    }

    fn listed(files: &[(&str, &str)]) -> Vec<(String, String)> {
        files.iter().map(|(path, text)| (path.to_string(), text.to_string())).collect()
    }

    fn run(items: &[(&str, bool)], from: &Path, to: &Path) -> Outcome {
        let items: Vec<Item> = items.iter().map(|(path, replaces)| Item { from: join_repo_path(from, path), path: path.to_string(), replaces: *replaces }).collect();
        overwrite(&items, to, false, &Progress::default(), || {}).unwrap()
    }

    fn folders() -> (tempfile::TempDir, PathBuf, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let (left, right) = (dir.path().join("left"), dir.path().join("right"));
        write(&left, &[("src/a.txt", "new a"), ("src/deep/er/b.txt", "new b"), ("c.txt", "new c")]);
        write(&right, &[("src/a.txt", "old a"), ("c.txt", "old c"), ("other.txt", "other")]);
        (dir, left, right)
    }

    #[test]
    fn files_are_replaced_and_added_and_all_of_it_comes_back() {
        let (_dir, left, right) = folders();
        let before = all(&right);
        let long_ago = SystemTime::now() - Duration::from_secs(100_000);
        std::fs::File::options().write(true).open(left.join("c.txt")).unwrap().set_modified(long_ago).unwrap();
        let out = run(&[("src/a.txt", true), ("src/deep/er/b.txt", false), ("c.txt", true)], &left, &right);
        assert_eq!((out.replaced, out.added, out.refused.len(), out.not_in_bin), (2, 1, 0, 0));
        assert_eq!(all(&right), listed(&[("c.txt", "new c"), ("other.txt", "other"), ("src/a.txt", "new a"), ("src/deep/er/b.txt", "new b")]));
        assert!(std::fs::metadata(right.join("c.txt")).unwrap().modified().unwrap() > long_ago + Duration::from_secs(50_000), "as of now");
        assert!(out.record.entries.iter().all(|e| matches!((&e.backup, e.path.as_str()), (None, "src/deep/er/b.txt") | (Some(Backup::Recycled(Some(_))), _))));
        assert_eq!(out.record.created_folders, ["src/deep/er", "src/deep"]);

        let (restored, skipped) = working_tree::undo(&out.record);
        assert_eq!((restored.len(), skipped), (3, 0));
        assert_eq!(all(&right), before);
        assert_eq!(all(&left).len(), 3, "the side copied from stays as it is");
        recycle::forget(&out.record);
    }

    #[test]
    fn what_changed_since_is_left_alone_by_undoing() {
        let (_dir, left, right) = folders();
        let out = run(&[("src/a.txt", true), ("c.txt", true)], &left, &right);
        std::fs::write(right.join("c.txt"), "typed since").unwrap();
        let (restored, skipped) = working_tree::undo(&out.record);
        assert_eq!((restored.len(), skipped), (1, 1));
        assert_eq!(all(&right), listed(&[("c.txt", "typed since"), ("other.txt", "other"), ("src/a.txt", "old a")]));
        recycle::forget(&out.record);
    }

    #[test]
    fn what_is_in_the_way_stays_and_the_others_go_on() {
        let (_dir, left, right) = folders();
        write(&left, &[("one", "1"), ("two", "2"), ("three/x.txt", "3"), ("four/x.txt", "4")]);
        write(&right, &[("one/kept.txt", "kept"), ("two", "made meanwhile"), ("three", "a file")]);
        let elsewhere = right.parent().unwrap().join("elsewhere");
        write(&elsewhere, &[("kept.txt", "kept")]);
        #[cfg(unix)]
        std::os::unix::fs::symlink(&elsewhere, right.join("four")).unwrap();
        #[cfg(not(unix))]
        write(&right, &[("four", "a file")]);
        let before = all(&right);
        let out = run(&[("one", true), ("two", false), ("three/x.txt", false), ("four/x.txt", false), ("gone.txt", true), ("gone/new.txt", false)], &left, &right);
        assert_eq!((out.replaced, out.added), (0, 0));
        let refused: Vec<&str> = out.refused.iter().filter(|r| !r.has_no_bin).map(|r| r.path.as_str()).collect();
        assert_eq!(refused, ["one", "two", "three/x.txt", "four/x.txt", "gone.txt", "gone/new.txt"], "{:?}", out.refused);
        assert!(out.refused[0].reason.contains("There is a folder"), "{}", out.refused[0].reason);
        assert_eq!(all(&right), before, "not even an empty folder is new");
        assert_eq!(all(&elsewhere), listed(&[("kept.txt", "kept")]));
        assert!(out.record.entries.is_empty() && out.record.created_folders.is_empty());

        let out = run(&[("one", true), ("c.txt", true)], &left, &right);
        assert_eq!((out.replaced, out.refused.len()), (1, 1));
        assert_eq!(std::fs::read_to_string(right.join("c.txt")).unwrap(), "new c");
        recycle::forget(&out.record);
    }

    #[test]
    fn a_file_is_never_copied_over_itself() {
        let dir = tempfile::tempdir().unwrap();
        write(dir.path(), &[("right/a.txt", "the only one")]);
        let right = dir.path().join("right");
        let item = Item { from: right.join("a.txt"), path: "a.txt".into(), replaces: true };
        let out = overwrite(&[item], &right, false, &Progress::default(), || {}).unwrap();
        assert_eq!((out.replaced, out.refused.len()), (0, 1));
        // A link that leads to it would lead to itself in its place.
        #[cfg(unix)]
        {
            std::fs::create_dir(dir.path().join("left")).unwrap();
            std::os::unix::fs::symlink(right.join("a.txt"), dir.path().join("left/a.txt")).unwrap();
            let out = run(&[("a.txt", true)], &dir.path().join("left"), &right);
            assert_eq!((out.replaced, out.refused.len()), (0, 1));
        }
        assert_eq!(all(&right), listed(&[("a.txt", "the only one")]));
    }

    #[cfg(unix)]
    #[test]
    fn a_link_is_copied_as_a_link_and_a_pipe_not_at_all() {
        let (_dir, left, right) = folders();
        std::os::unix::fs::symlink("c.txt", left.join("link")).unwrap();
        std::os::unix::fs::symlink("nowhere", right.join("link")).unwrap();
        let out = run(&[("link", true)], &left, &right);
        assert_eq!(std::fs::read_link(right.join("link")).unwrap(), PathBuf::from("c.txt"));
        assert_eq!((out.replaced, working_tree::undo(&out.record).1), (1, 0));
        assert_eq!(std::fs::read_link(right.join("link")).unwrap(), PathBuf::from("nowhere"));
        recycle::forget(&out.record);

        assert!(std::process::Command::new("mkfifo").arg(left.join("pipe")).status().unwrap().success());
        let out = run(&[("pipe", false)], &left, &right);
        assert_eq!((out.added, out.refused.len()), (0, 1));
    }

    #[test]
    fn it_stops_after_the_file_it_is_at() {
        let (_dir, left, right) = folders();
        let progress = Progress::default();
        let items: Vec<Item> = ["src/a.txt", "c.txt"].iter().map(|p| Item { from: join_repo_path(&left, p), path: p.to_string(), replaces: true }).collect();
        let out = overwrite(&items, &right, false, &progress, || progress.stopped.store(true, Ordering::Relaxed)).unwrap();
        assert_eq!((out.replaced, progress.done.load(Ordering::Relaxed), progress.total.load(Ordering::Relaxed)), (1, 1, 2));
        assert_eq!(all(&right), listed(&[("c.txt", "old c"), ("other.txt", "other"), ("src/a.txt", "new a")]));
        recycle::forget(&out.record);
    }

    /// On a drive without a bin a file is replaced only once that was agreed to, and then kept to be undone.
    #[test]
    fn without_a_bin_nothing_is_replaced_unasked() {
        let (_dir, left, right) = folders();
        let before = all(&right);
        let out = with_bin(Bin::IsMissing, || run(&[("c.txt", true)], &left, &right));
        assert!(matches!(&out.refused[..], [Refused { has_no_bin: true, .. }]) && out.record.entries.is_empty());
        assert_eq!(all(&right), before);

        let items = [("c.txt", true), ("src/deep/er/b.txt", false)].map(|(p, replaces)| Item { from: join_repo_path(&left, p), path: p.into(), replaces });
        let out = with_bin(Bin::IsMissing, || overwrite(&items, &right, true, &Progress::default(), || {}).unwrap());
        assert_eq!((out.replaced, out.added, out.not_in_bin), (1, 1, 1));
        assert_eq!(all(&right), listed(&[("c.txt", "new c"), ("other.txt", "other"), ("src/a.txt", "old a"), ("src/deep/er/b.txt", "new b")]));
        assert_eq!(working_tree::undo(&out.record).1, 0);
        assert_eq!(all(&right), before);
        recycle::forget(&out.record);
    }

    /// A drive set to delete at once says that the file is in the bin.
    #[test]
    fn an_old_file_the_bin_did_not_keep_is_kept_for_undoing() {
        let (_dir, left, right) = folders();
        let before = all(&right);
        let out = with_bin(Bin::DeletesAtOnce, || run(&[("c.txt", true), ("src/a.txt", true)], &left, &right));
        assert_eq!((out.replaced, out.refused.len(), out.not_in_bin), (2, 0, 2));
        assert_eq!(all(&right), listed(&[("c.txt", "new c"), ("other.txt", "other"), ("src/a.txt", "new a")]));
        assert_eq!(working_tree::undo(&out.record).1, 0);
        assert_eq!(all(&right), before);
        recycle::forget(&out.record);
    }
}
