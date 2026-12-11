//! Leaving out files git already tracks: a line in `.gitignore` does nothing for them until git stops tracking them.

use std::collections::HashSet;
use std::path::Path;

use crate::git;
use crate::staging::{index_entries, set_index_entries, IndexSnapshot};
use crate::working_tree::{git_paths, undo, Record, Result};

/// What `untrack` did.
pub struct Untracked {
    pub record: Record,
    /// The files git stopped tracking.
    pub files: usize,
    /// `.gitignore` is not in the repository yet: unlike a change to one that is, it is not ticked for the commit.
    pub gitignore_is_new: bool,
}

/// Stops git tracking `path`, a file or every file in a folder, and adds the line that leaves it out to the
/// repository's `.gitignore`. The files stay on disk: their removal is staged, and committing it takes them out of the
/// repository. None when git tracks nothing there. Undoing gives the index and `.gitignore` back.
///
/// With `adding_gitignore`, a `.gitignore` git does not have yet is added to it as well, so that the line leaving the
/// files out goes into the commit with them (a tick on a new file adds it, outside the staging-area mode).
pub fn untrack(path: &str, is_directory: bool, adding_gitignore: bool, root: &Path) -> Result<Option<Untracked>> {
    let listed = git::run(root, ["--literal-pathspecs", "ls-files", "-z", "--", path])?;
    let mut paths: Vec<String> = listed.split(|b| *b == 0).filter(|p| !p.is_empty()).map(|p| String::from_utf8_lossy(p).into_owned()).collect();
    if paths.is_empty() {
        return Ok(None);
    }
    let files = paths.len();
    let gitignore_is_new = git::run(root, ["--literal-pathspecs", "ls-files", "--", ".gitignore"])?.is_empty();
    let adds_gitignore = adding_gitignore && gitignore_is_new;
    let removed = paths.clone();
    if adds_gitignore {
        paths.push(".gitignore".to_string());
    }
    let before = index_entries(&paths, root)?;
    let pattern = crate::gitignore::pattern(path, is_directory);
    let record = crate::gitignore::add_patterns(&[pattern], &root.join(".gitignore"), root)?.unwrap_or_else(|| Record::new(root));
    // Out of the index only: `update-index` never touches the working tree.
    let after = git_paths(&["update-index", "--force-remove"], &removed, root, &[])
        .and_then(|()| if adds_gitignore { git_paths(&["add"], &[".gitignore".to_string()], root, &[]) } else { Ok(()) })
        .and_then(|()| index_entries(&paths, root));
    let after = match after {
        Ok(after) => after,
        Err(e) => {
            let _ = set_index_entries(&before, root);
            undo(&record);
            record.discard();
            return Err(e);
        }
    };
    let mut record = record;
    record.index = Some(Box::new(IndexSnapshot { before, after }));
    Ok(Some(Untracked { record, files, gitignore_is_new }))
}

/// The paths HEAD has and the index has taken out: removals staged on purpose, such as files git was told to stop
/// tracking, which a commit must take out even though they are still on disk. Empty before the first commit.
pub fn staged_removals(root: &Path) -> HashSet<String> {
    let Ok(data) = git::run(root, ["diff", "--cached", "--name-only", "--diff-filter=D", "--no-renames", "-z"]) else {
        return HashSet::new();
    };
    data.split(|b| *b == 0).filter(|p| !p.is_empty()).map(|p| String::from_utf8_lossy(p).into_owned()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::commit::{commit, commit_partial, pending_diff};
    use crate::git::FileChange;
    use std::path::PathBuf;
    use std::process::Command;

    fn sh(root: &Path, args: &[&str]) {
        assert!(Command::new("git").args(args).current_dir(root).status().unwrap().success(), "git {args:?}");
    }

    fn write(root: &Path, path: &str, text: &str) {
        let p = root.join(path);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, text).unwrap();
    }

    /// As in the report: a tracked folder with a changed file, and a new file beside it.
    fn repo() -> PathBuf {
        let root = std::env::temp_dir().join(format!("diffcode-untrack-{}", crate::diff::unique_name()));
        std::fs::create_dir_all(&root).unwrap();
        for args in [
            &["init", "-q", "-b", "main"][..],
            &["config", "user.name", "Test Author"],
            &["config", "user.email", "test@example.com"],
            &["config", "commit.gpgsign", "false"],
            &["config", "core.autocrlf", "false"],
        ] {
            sh(&root, args);
        }
        write(&root, ".wish/config.json", "{}\n");
        write(&root, ".wish/rules/a.md", "x\n");
        write(&root, "app.txt", "x\n");
        sh(&root, &["add", "-A"]);
        sh(&root, &["commit", "-q", "-m", "first"]);
        write(&root, ".wish/config.json", "{\"changed\": 1}\n");
        write(&root, ".wish/new.txt", "x\n");
        root
    }

    fn changes(root: &Path) -> Vec<FileChange> {
        crate::git::status(root, None).unwrap().changes
    }

    fn listed(changes: &[FileChange]) -> Vec<String> {
        let mut out: Vec<String> = changes.iter().map(|c| format!("{:?} {}", c.kind, c.path)).collect();
        out.sort();
        out
    }

    fn in_head(root: &Path) -> Vec<String> {
        crate::git::run_string(root, ["ls-tree", "-r", "--name-only", "HEAD"]).unwrap().lines().map(str::to_string).collect()
    }

    fn untrack_wish(root: &Path) -> Record {
        let done = untrack(".wish", true, false, root).unwrap().expect("tracked");
        assert_eq!(done.files, 2);
        assert!(done.gitignore_is_new);
        assert_eq!(std::fs::read_to_string(root.join(".gitignore")).unwrap(), "/.wish/\n");
        assert_eq!(std::fs::read_to_string(root.join(".wish/config.json")).unwrap(), "{\"changed\": 1}\n", "the files stay on disk as they are");
        assert_eq!(listed(&changes(root)), ["Deleted .wish/config.json", "Deleted .wish/rules/a.md", "Untracked .gitignore"]);
        done.record
    }

    #[test]
    fn the_commit_button_takes_the_folder_out_of_the_repository_and_leaves_it_on_disk() {
        let root = repo();
        let record = untrack_wish(&root);
        // `commit --only` would take the files back from the disk.
        commit("Stop tracking .wish", &changes(&root), false, &root).unwrap();
        assert_eq!(in_head(&root), [".gitignore", "app.txt"]);
        assert!(root.join(".wish/rules/a.md").exists() && root.join(".wish/new.txt").exists());
        assert!(changes(&root).is_empty(), "nothing left: the folder is ignored now");
        record.discard();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn an_index_of_its_own_and_the_ai_diff_take_the_removals_too() {
        let root = repo();
        let record = untrack_wish(&root);
        let whole = changes(&root);
        let diff = pending_diff(&whole, &[], false, &root).unwrap();
        assert!(diff.contains("deleted file mode") && diff.contains("+/.wish/"), "{diff}");
        commit_partial("Stop tracking .wish", &whole, &[], false, &root).unwrap();
        assert_eq!(in_head(&root), [".gitignore", "app.txt"]);
        assert!(changes(&root).is_empty());
        record.discard();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn only_the_ticked_removals_are_committed() {
        let root = repo();
        let record = untrack_wish(&root);
        let ticked: Vec<FileChange> = changes(&root).into_iter().filter(|c| c.path != ".wish/rules/a.md").collect();
        commit("Part of it", &ticked, false, &root).unwrap();
        assert_eq!(in_head(&root), [".gitignore", ".wish/rules/a.md", "app.txt"]);
        assert_eq!(listed(&changes(&root)), ["Deleted .wish/rules/a.md"], "the unticked removal stays staged");
        record.discard();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn undo_gives_the_index_and_gitignore_back() {
        let root = repo();
        let record = untrack_wish(&root);
        let (_, skipped) = undo(&record);
        assert_eq!(skipped, 0);
        assert!(!root.join(".gitignore").exists(), "the .gitignore made for it is gone again");
        assert_eq!(listed(&changes(&root)), ["Modified .wish/config.json", "Untracked .wish/new.txt"]);
        record.discard();
        let _ = std::fs::remove_dir_all(&root);
    }

    /// Outside the staging-area mode a new `.gitignore` is added to git with the removals, and Undo takes it out again.
    #[test]
    fn a_new_gitignore_is_added_with_the_removals_when_asked() {
        let root = repo();
        let done = untrack(".wish", true, true, &root).unwrap().expect("tracked");
        assert_eq!(listed(&changes(&root)), ["Added .gitignore", "Deleted .wish/config.json", "Deleted .wish/rules/a.md"]);
        undo(&done.record);
        done.record.discard();
        assert_eq!(listed(&changes(&root)), ["Modified .wish/config.json", "Untracked .wish/new.txt"]);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn one_file_and_what_git_does_not_track() {
        let root = repo();
        write(&root, ".gitignore", "*.log\n");
        sh(&root, &["add", ".gitignore"]);
        sh(&root, &["commit", "-q", "-m", "ignore logs"]);
        let done = untrack("app.txt", false, false, &root).unwrap().expect("tracked");
        assert_eq!(done.files, 1);
        assert!(!done.gitignore_is_new);
        assert_eq!(std::fs::read_to_string(root.join(".gitignore")).unwrap(), "*.log\n/app.txt\n");
        assert!(untrack(".wish/new.txt", false, false, &root).unwrap().is_none());
        done.record.discard();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_tracked_file_in_an_ignored_folder_is_committed_by_either_way() {
        let root = repo();
        // Ignored but still tracked: git lists its change, and `add` complains about the folder while it adds the file.
        write(&root, ".gitignore", "/.wish/\n");
        let config: Vec<FileChange> = changes(&root).into_iter().filter(|c| c.path == ".wish/config.json").collect();
        assert_eq!(listed(&config), ["Modified .wish/config.json"]);
        let diff = pending_diff(&config, &[], false, &root).unwrap();
        assert!(diff.contains("+{\"changed\": 1}"), "{diff}");
        commit_partial("Whole", &config, &[], false, &root).unwrap();
        write(&root, ".wish/config.json", "{\"changed\": 2}\n");
        let again: Vec<FileChange> = changes(&root).into_iter().filter(|c| c.path == ".wish/config.json").collect();
        commit("Only", &again, false, &root).unwrap();
        assert_eq!(crate::git::run_string(&root, ["show", "HEAD:.wish/config.json"]).unwrap(), "{\"changed\": 2}\n");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_rename_git_has_staged_is_committed_as_before() {
        let root = repo();
        sh(&root, &["mv", "app.txt", "main.txt"]);
        let renamed: Vec<FileChange> = changes(&root).into_iter().filter(|c| c.path == "main.txt").collect();
        assert_eq!(renamed.first().map(|c| c.kind), Some(crate::git::ChangeKind::Renamed));
        commit("Rename", &renamed, false, &root).unwrap();
        assert_eq!(in_head(&root), [".wish/config.json", ".wish/rules/a.md", "main.txt"]);
        assert_eq!(listed(&changes(&root)), ["Modified .wish/config.json", "Untracked .wish/new.txt"]);
        let _ = std::fs::remove_dir_all(&root);
    }
}
