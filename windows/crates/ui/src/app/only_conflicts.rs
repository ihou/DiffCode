//! The Changes list with the files in conflict alone (#195): a click in the banner over it, for a merge of so many files
//! that the ones waiting for an answer are hard to find. Only the list is shorter: a commit still takes what it takes.

use std::borrow::Cow;

use super::change_tree::{self, ChangeRow};
use super::project::Project;
use super::files_apart::FileList;
use super::{App, ProjectId};
use crate::core::git::{ChangeKind, FileChange};

impl Project {
    /// Whether the list leaves out what is not in conflict. Never with no conflict left: the list is whole again then.
    pub fn shows_only_conflicts(&self) -> bool {
        self.only_conflicts && self.status.conflict_count() > 0
    }

    /// The files the list has rows for, before the words typed over it are looked for.
    pub fn shown(&self) -> Cow<'_, [FileChange]> {
        if self.shows_only_conflicts() {
            Cow::Owned(self.listed().iter().filter(|c| c.kind == ChangeKind::Conflicted).cloned().collect())
        } else {
            Cow::Borrowed(self.listed())
        }
    }
}

impl App {
    /// Shows the files in conflict alone, with none of them in a folded folder and one of them picked, or every file
    /// again.
    pub fn show_only_conflicts(&mut self, on: bool, id: ProjectId) {
        let Some(p) = self.project_mut(id) else { return };
        p.only_conflicts = on;
        if !p.shows_only_conflicts() {
            return;
        }
        let hidden: Vec<String> = p.shown().iter().flat_map(|c| change_tree::ancestors(&c.path, &p.collapsed, None)).collect();
        for row in hidden {
            p.collapsed.remove(&row);
        }
        let rows = self.shown_in_order(id);
        let Some(p) = self.project_mut(id) else { return };
        let Some(pick) = rows.iter().find(|r| Some(*r) == p.selected_change_id.as_ref()).or(rows.first()).cloned() else { return };
        p.selected_change_ids = [pick.clone()].into_iter().collect();
        if p.selected_change_id.as_ref() == Some(&pick) {
            return;
        }
        let follows = p.follows_list;
        p.selected_change_id = Some(pick);
        // Not while a tab chosen on its own is on screen (#120): it stays.
        if follows {
            self.change_selection_changed(id);
        }
    }

    /// Where the highlight goes from the file at `path` once that is resolved, and with it out of a list of conflicts
    /// alone: to the next of them, or the one before the last. None when it stays, as it does on the last one of all,
    /// which brings the whole list back.
    pub(super) fn conflict_after(&self, path: &str, id: ProjectId) -> Option<String> {
        self.project(id).filter(|p| p.shows_only_conflicts() && self.group_in_view().is_none())?;
        let rows = self.shown_in_order(id);
        let index = rows.iter().position(|r| *r == ChangeRow::file_id(path))?;
        rows.get(index + 1).or_else(|| index.checked_sub(1).and_then(|before| rows.get(before))).cloned()
    }

    /// Goes there, unless the user has gone elsewhere since.
    pub(super) fn go_on_to(&mut self, next: Option<String>, from: &str, id: ProjectId) {
        let (Some(next), Some(p)) = (next, self.project_mut(id)) else { return };
        let stays = p.selected_change_id.as_deref().is_some_and(|s| s.starts_with("f:") && ChangeRow::path_of(s) == from);
        if p.browsed_path.is_some() || !stays {
            return;
        }
        let follows = p.follows_list;
        p.selected_change_ids = [next.clone()].into_iter().collect();
        p.selected_change_id = Some(next);
        if follows {
            self.change_selection_changed(id);
        }
    }

    fn shown_in_order(&self, id: ProjectId) -> Vec<String> {
        let Some(p) = self.project(id) else { return Vec::new() };
        p.in_order(FileList::Changes, self.settings.flat_list).iter().map(ChangeRow::change_id).collect()
    }
}

/// The same cases as in `OnlyConflictsTests.swift`.
#[cfg(test)]
mod tests {
    use std::collections::HashSet;
    use std::path::{Path, PathBuf};
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    use super::*;
    use crate::app::settings::Settings;

    const CLASHING: [&str; 3] = ["app/one.txt", "app/two.txt", "lib/three.txt"];

    fn git(root: &Path, args: &[&str]) -> bool {
        Command::new("git").args(args).current_dir(root).stdout(Stdio::null()).stderr(Stdio::null()).status().unwrap().success()
    }

    fn write(root: &Path, path: &str, text: &str) {
        let file = root.join(path);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, format!("{text}\n")).unwrap();
    }

    fn commit(root: &Path, text: &str, paths: &[&str]) {
        paths.iter().for_each(|path| write(root, path, text));
        assert!(git(root, &["add", "-A"]) && git(root, &["commit", "-q", "-m", text]), "{text}");
    }

    /// Where a merge of "other" brings `CLASHING` in conflict, and `app/calm.txt` and `web/new.txt` without.
    fn repo(dir: &Path) -> PathBuf {
        let root = dir.canonicalize().unwrap().join("repo");
        std::fs::create_dir_all(&root).unwrap();
        assert!(git(&root, &["init", "-q", "-b", "main"]));
        for (key, value) in [("user.name", "Test Author"), ("user.email", "test@example.com"), ("commit.gpgsign", "false"), ("core.autocrlf", "false")] {
            assert!(git(&root, &["config", key, value]));
        }
        commit(&root, "start", &["app/one.txt", "app/two.txt", "lib/three.txt", "app/calm.txt"]);
        assert!(git(&root, &["checkout", "-q", "-b", "other"]));
        commit(&root, "theirs", &["app/one.txt", "app/two.txt", "lib/three.txt", "app/calm.txt", "web/new.txt"]);
        assert!(git(&root, &["checkout", "-q", "main"]));
        commit(&root, "ours", &CLASHING);
        root
    }

    fn open(dir: &Path, root: &Path, staging: bool) -> App {
        let mut app = App::new(Settings::load(&dir.join("settings.ini")));
        app.projects = vec![Project::new(1, root.to_path_buf())];
        app.next_project_id = 2;
        app.selected = Some(1);
        app.projects[0].uses_staging_area = staging;
        app.projects[0].refresh();
        app
    }

    fn settle(app: &mut App, what: &str, done: impl Fn(&App) -> bool) {
        let end = Instant::now() + crate::PATIENCE;
        loop {
            app.tick();
            app.drain_events();
            if !app.projects[0].is_refreshing && !app.viewer.is_loading && done(app) {
                return;
            }
            let p = &app.projects[0];
            assert!(Instant::now() < end, "{what}: {:?} {:?} {:?}", p.selected_change_id, p.status.conflict_count(), app.viewer.request);
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn conflicts(count: usize) -> impl Fn(&App) -> bool {
        move |app| app.projects[0].status.conflict_count() == count
    }

    /// `count` conflicts are left, and the viewer has the file at `path`.
    fn on_screen(path: &'static str, count: usize) -> impl Fn(&App) -> bool {
        move |app| app.projects[0].status.conflict_count() == count && app.viewer.request.as_ref().is_some_and(|r| r.path == path)
    }

    /// The paths of the rows, in their order, as the list has them.
    fn rows(app: &App) -> Vec<String> {
        let p = &app.projects[0];
        let rows = change_tree::rows_from(p.listed_from(), &p.shown(), app.settings.grouping, &p.collapsed, &p.file_filter(), true, false);
        rows.iter().filter_map(|r| r.file().map(|c| c.path.clone())).collect()
    }

    fn picked(app: &App) -> Option<&str> {
        app.projects[0].selected_change_id.as_deref().map(ChangeRow::path_of)
    }

    fn pick(app: &mut App, path: &str) {
        app.projects[0].selected_change_id = Some(ChangeRow::file_id(path));
        app.projects[0].selected_change_ids = [ChangeRow::file_id(path)].into_iter().collect();
    }

    fn resolve(app: &mut App, root: &Path, path: &str) {
        write(root, path, "both");
        app.mark_resolved(path.to_string(), 1);
        assert!(app.dialog.is_none(), "no markers left to ask about");
    }

    #[test]
    fn the_list_holds_the_conflicts_alone_until_the_last_is_resolved() {
        let dir = tempfile::tempdir().unwrap();
        let root = repo(dir.path());
        assert!(!git(&root, &["merge", "-q", "other"]));
        let mut app = open(dir.path(), &root, false);
        settle(&mut app, "merged", |app| conflicts(3)(app) && app.projects[0].listed().len() == 5);
        pick(&mut app, "app/calm.txt");
        let p = &mut app.projects[0];
        p.selected_change_ids.insert(ChangeRow::file_id("web/new.txt"));
        p.collapsed = change_tree::rows(p.listed(), false, &Default::default(), &"".into(), true).iter().filter(|r| r.file().is_none()).map(|r| r.id.clone()).collect();
        assert!(rows(&app).is_empty());
        let takes = |app: &App| app.projects[0].included_changes().into_iter().map(|c| c.path).collect::<Vec<_>>();
        let ticked = takes(&app);

        app.show_only_conflicts(true, 1);
        assert_eq!(rows(&app), CLASHING, "out of their folded folders");
        assert_eq!(picked(&app), Some("app/one.txt"), "the one picked is not among them");
        assert_eq!(app.selected_changes(1).iter().map(|c| c.path.as_str()).collect::<Vec<_>>(), ["app/one.txt"]);
        assert_eq!(app.projects[0].selected_change_ids, HashSet::from([ChangeRow::file_id("app/one.txt")]), "nor when the rest is back");
        assert_eq!(takes(&app), ticked, "a commit takes what it took");
        assert_eq!(app.projects[0].listed().len(), 5);
        assert_eq!(app.visible_changes(1).map(|c| c.path.as_str()).collect::<Vec<_>>(), CLASHING, "a tick of the list's heading takes no more");
        // The words typed over the list look among them.
        app.projects[0].filter.set_text("app");
        assert_eq!(rows(&app), ["app/one.txt", "app/two.txt"]);
        app.projects[0].filter.set_text("calm");
        assert!(rows(&app).is_empty() && app.visible_changes(1).next().is_none());
        app.projects[0].filter.set_text("");

        // Resolved, a file leaves the list and the highlight goes on: to the next one, or back from the last.
        settle(&mut app, "the first", on_screen("app/one.txt", 3));
        pick(&mut app, "app/two.txt");
        resolve(&mut app, &root, "app/two.txt");
        settle(&mut app, "the next", on_screen("lib/three.txt", 2));
        assert_eq!(rows(&app), ["app/one.txt", "lib/three.txt"]);
        resolve(&mut app, &root, "lib/three.txt");
        settle(&mut app, "the one before", on_screen("app/one.txt", 1));
        assert_eq!((rows(&app), picked(&app)), (vec!["app/one.txt".to_string()], Some("app/one.txt")));

        // The last one: every file is back, and the next merge starts with every file too.
        resolve(&mut app, &root, "app/one.txt");
        settle(&mut app, "the last", conflicts(0));
        assert!(!app.projects[0].only_conflicts);
        assert_eq!(picked(&app), Some("app/one.txt"));
        assert_eq!(rows(&app), ["app/calm.txt", "app/one.txt", "app/two.txt", "lib/three.txt"], "web is folded, as it was");
    }

    #[test]
    fn a_click_shows_every_file_again() {
        let dir = tempfile::tempdir().unwrap();
        let root = repo(dir.path());
        assert!(!git(&root, &["merge", "-q", "other"]));
        let mut app = open(dir.path(), &root, false);
        settle(&mut app, "merged", conflicts(3));
        pick(&mut app, "lib/three.txt");
        app.show_only_conflicts(true, 1);
        assert_eq!(picked(&app), Some("lib/three.txt"), "a conflict that is picked stays");
        // Resolved elsewhere, in a terminal say: nothing goes on by itself.
        write(&root, "lib/three.txt", "both");
        assert!(git(&root, &["add", "lib/three.txt"]));
        app.projects[0].refresh();
        settle(&mut app, "added", conflicts(2));
        assert_eq!(picked(&app), Some("lib/three.txt"));
        app.show_only_conflicts(false, 1);
        assert_eq!((rows(&app).len(), picked(&app)), (5, Some("lib/three.txt")));
    }

    /// Git is in the middle of nothing after these, and the files are in conflict all the same.
    #[test]
    fn conflicts_of_a_stash_brought_back_are_told_from_the_rest() {
        let dir = tempfile::tempdir().unwrap();
        let root = repo(dir.path());
        commit(&root, "start", &["web/new.txt"]);
        write(&root, "app/one.txt", "stashed");
        write(&root, "web/new.txt", "stashed");
        assert!(git(&root, &["stash", "-q"]));
        commit(&root, "later", &["app/one.txt"]);
        assert!(!git(&root, &["stash", "pop", "-q"]));
        let mut app = open(dir.path(), &root, false);
        settle(&mut app, "brought back", conflicts(1));
        assert!(app.projects[0].status.operation.is_none());
        assert_eq!(rows(&app), ["app/one.txt", "web/new.txt"]);
        app.show_only_conflicts(true, 1);
        assert_eq!(rows(&app), ["app/one.txt"]);
    }

    /// In the staging-area mode (#35), adding a file is what resolves it.
    #[test]
    fn staged_in_the_list_the_highlight_goes_on_too() {
        let dir = tempfile::tempdir().unwrap();
        let root = repo(dir.path());
        assert!(!git(&root, &["merge", "-q", "other"]));
        let mut app = open(dir.path(), &root, true);
        settle(&mut app, "merged", |app| app.projects[0].staging() && conflicts(3)(app));
        app.show_only_conflicts(true, 1);
        assert_eq!((rows(&app), picked(&app)), (CLASHING.map(String::from).to_vec(), Some("app/one.txt")));
        resolve(&mut app, &root, "app/one.txt");
        settle(&mut app, "the next", on_screen("app/two.txt", 2));
        assert_eq!(rows(&app), ["app/two.txt", "lib/three.txt"]);
    }
}
