//! The staging-area mode (#35) in the window: a tick in the list stages a file or takes it out of the index, a tick in
//! the diff does the same for one change, and selected lines go in or out on their own. Each of it is on the Ctrl+Z
//! list, since a staged version that is in no file would otherwise be lost by unstaging it.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use super::change_tree::{self, ChangeRow};
use super::project::{ProjectId, ProjectTab};
use super::files_apart::FileList;
use super::{App, UndoItem, UndoPart};
use crate::core::commit::ChangeLine;
use crate::core::git::{ChangeKind, FileChange, Stage};
use crate::core::lang::l;
use crate::core::lf;
use crate::core::staging::{self, IndexSnapshot};
use crate::core::working_tree::{self, Record};

/// One repository's change of the index, run away from the window.
type StagingWork = Box<dyn FnOnce(&Path) -> working_tree::Result<IndexSnapshot> + Send>;

/// A change of a repository's index waiting for its turn: a tick on a new file outside the staging-area mode.
pub struct TrackingTick {
    pub project: ProjectId,
    pub tracked: bool,
    pub changes: Vec<FileChange>,
}

static INDEX_TURN: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Changes of git's index made away from the window take turns: a file a tick is adding and a commit made right after
/// it would otherwise race for the index. Held for as long as the returned guard lives.
pub fn index_turn() -> std::sync::MutexGuard<'static, ()> {
    INDEX_TURN.lock().unwrap_or_else(|e| e.into_inner())
}

/// What to say when nothing would go into a commit.
pub fn nothing_to_commit_hint(staging: bool) -> String {
    if staging {
        l("Stage the files to commit first", "先暂存要提交的文件")
    } else {
        l("Tick the files to commit", "先勾选要提交的文件")
    }
}

impl App {
    /// A tick in the list, Space, or a folder's or group's tick: in the staging-area mode it stages the files or takes
    /// them out of the index; otherwise it picks what goes into the next commit. Several repositories (a group's list,
    /// #32) are staged in one step, which one Ctrl+Z takes back.
    pub fn set_ticked(&mut self, parts: Vec<(ProjectId, Vec<FileChange>)>, included: bool) {
        let mut staging = Vec::new();
        for (id, files) in parts {
            let Some(p) = self.project_mut(id) else { continue };
            if p.staging() {
                staging.push((id, files));
            } else {
                let tracking = p.set_included(included, &files);
                self.set_tracked(id, included, tracking);
            }
        }
        if !staging.is_empty() {
            self.set_staged(staging, included);
        }
        self.update_commit_ticks();
    }

    /// Stages the files (their unstaged half), or takes them out of the index (their staged half).
    pub fn set_staged(&mut self, parts: Vec<(ProjectId, Vec<FileChange>)>, staged: bool) {
        self.move_staged(parts, staged, false);
    }

    /// The bar over a staged file that still has conflict markers (D#156): takes the file out of the index and stays on
    /// it, where the working tree's text has a conflict's buttons.
    pub fn unstage_to_resolve(&mut self, path: &str, id: ProjectId) {
        let change = self.project(id).and_then(|p| p.changes().iter().find(|c| c.path == path && c.stage == Some(Stage::Staged)).cloned());
        if let Some(change) = change {
            self.move_staged(vec![(id, vec![change])], false, true);
        }
    }

    /// `staying`: the highlight goes with the file to its other half, not on to the next one.
    fn move_staged(&mut self, parts: Vec<(ProjectId, Vec<FileChange>)>, staged: bool, staying: bool) {
        let wanted = if staged { Stage::Unstaged } else { Stage::Staged };
        let conflicted = parts.iter().any(|(_, files)| files.iter().any(|c| c.kind == ChangeKind::Conflicted));
        let mut work: Vec<(ProjectId, Vec<FileChange>)> = Vec::new();
        for (id, changes) in parts {
            let mut seen = HashSet::new();
            let targets: Vec<FileChange> = changes
                .into_iter()
                .filter(|c| c.stage == Some(wanted) && c.kind != ChangeKind::Conflicted && seen.insert(c.path.clone()))
                .collect();
            if !targets.is_empty() {
                work.push((id, targets));
            }
        }
        let targets: Vec<&FileChange> = work.iter().flat_map(|(_, t)| t.iter()).collect();
        if targets.is_empty() {
            if conflicted {
                self.show_toast(l("Resolve the conflict, then Mark as Resolved", "先解决冲突，再“标记为已解决”"));
            }
            return;
        }
        if self.is_applying_edit {
            return;
        }
        // Staging takes the file from disk: what was just typed goes with it.
        if staged && !self.viewer.save_edits() {
            return;
        }
        let n = targets.len();
        let summary = match (staged, n) {
            (true, 1) => {
                let name = targets[0].name();
                lf!("Staged {name}", "已暂存 {name}")
            }
            (true, _) => lf!("Staged {n} files", "已暂存 {n} 个文件"),
            (false, 1) => {
                let name = targets[0].name();
                lf!("Unstaged {name}", "已取消暂存 {name}")
            }
            (false, _) => lf!("Unstaged {n} files", "已取消暂存 {n} 个文件"),
        };
        // Unstaging a file that was changed again after it was staged drops a version that is nowhere else: say how to
        // get it back. Everything else is plain to see in the list and needs no word.
        let loses_version = !staged && targets.iter().any(|c| c.worktree_state != ' ');
        if !staying {
            for (id, targets) in &work {
                self.move_highlight_on(targets, *id);
            }
        }
        let jobs: Vec<(ProjectId, StagingWork)> = work
            .into_iter()
            .map(|(id, targets)| {
                let job: StagingWork = Box::new(move |root: &Path| {
                    if staged {
                        staging::stage(&targets, root)
                    } else {
                        staging::unstage(&targets, root)
                    }
                });
                (id, job)
            })
            .collect();
        self.run_staging(jobs, summary, loses_version);
    }

    /// Files staged or unstaged in the list leave their part of it for the other. When the highlight was on one of them, it
    /// goes on to the next file that stays, so that the list keeps its place and the next tick is at hand (D#156); with
    /// none left there, `sync_viewer` lets the file's other half take it.
    fn move_highlight_on(&mut self, leaving: &[FileChange], id: ProjectId) {
        let Some(p) = self.project(id).filter(|p| p.browsed_path.is_none()) else { return };
        let (Some(current), Some(stage)) = (p.selected_change_id.clone(), leaving.first().map(|c| c.stage)) else { return };
        let gone: HashSet<String> = leaving.iter().map(ChangeRow::change_id).collect();
        // A folder's row goes with the last file under it.
        let apart = p.apart_in(FileList::Changes);
        let own = change_tree::files_for(&HashSet::from([current]), self.visible_changes(id), apart.is_on);
        if own.is_empty() || !own.iter().all(|c| gone.contains(&ChangeRow::change_id(c))) {
            return;
        }
        let listed = |folded: &HashSet<String>| -> Vec<String> {
            let rows = change_tree::rows_from(p.listed_from(), &p.shown(), self.settings.grouping, folded, &p.file_filter(), true, apart.is_on);
            let files = rows.iter().filter_map(ChangeRow::file).filter(|c| c.stage == stage && (!apart.hides(c) || gone.contains(&ChangeRow::change_id(c))));
            files.map(ChangeRow::change_id).collect()
        };
        let (all, on_screen) = (listed(&HashSet::new()), listed(&apart.collapsed));
        let Some(last) = all.iter().rposition(|i| gone.contains(i)) else { return };
        let mut order = all[last + 1..].iter().chain(all[..last].iter().rev()).filter(|i| !gone.contains(*i));
        // One in a folded folder only when no other is left, and none that is set apart and folded away.
        let Some(next) = order.clone().find(|i| on_screen.contains(i)).or_else(|| order.next()).cloned() else { return };
        let shows = self.selected == Some(id) && p.tab == ProjectTab::Changes && p.follows_list;
        let p = self.project_mut(id).expect("project");
        p.selected_change_ids = HashSet::from([next.clone()]);
        p.selected_change_id = Some(next);
        if shows {
            self.change_selection_changed(id);
        }
    }

    /// Outside the staging-area mode, a tick on a new file is git's too: ticking an unversioned file adds it to git, and
    /// it moves up among the changes; unticking a new file takes it out of git again (the file itself stays as it is).
    /// Ctrl+Z takes it back. Ticks clicked quickly one after another are carried out in turn, none is dropped.
    pub fn set_tracked(&mut self, id: ProjectId, tracked: bool, changes: Vec<FileChange>) {
        if !changes.is_empty() {
            self.tracking.push_back(TrackingTick { project: id, tracked, changes });
            self.next_tracking();
        }
    }

    /// Starts the next tick waiting for its turn, unless one is under way.
    fn next_tracking(&mut self) {
        while !self.tracking_busy {
            let Some(TrackingTick { project: id, tracked, changes }) = self.tracking.pop_front() else { return };
            let Some(p) = self.project(id) else { continue };
            // Still wanted: a second click may have taken the tick back while the one before was being carried out.
            let targets: Vec<FileChange> = changes.into_iter().filter(|c| p.is_included(c) == tracked).collect();
            if targets.is_empty() {
                continue;
            }
            let root = p.url.clone();
            let paths: Vec<String> = targets.iter().map(|c| c.path.clone()).collect();
            // Adding takes the file from disk: what was just typed goes with it.
            if tracked && !self.viewer.save_edits() {
                self.let_go_of_ticks(id, &paths);
                continue;
            }
            let n = targets.len();
            let summary = match (tracked, n) {
                (true, 1) => {
                    let name = targets[0].name();
                    lf!("Added {name} to Git", "已将 {name} 添加到 Git")
                }
                (true, _) => lf!("Added {n} files to Git", "已将 {n} 个文件添加到 Git"),
                (false, 1) => {
                    let name = targets[0].name();
                    lf!("Took {name} out of Git", "已取消添加 {name}")
                }
                (false, _) => lf!("Took {n} files out of Git", "已取消添加 {n} 个文件"),
            };
            let announce = !tracked && targets.iter().any(|c| c.worktree_state != ' ');
            self.tracking_busy = true;
            self.jobs.spawn(
                move || {
                    let _turn = index_turn();
                    let snapshot = if tracked { staging::stage(&targets, &root) } else { staging::unstage(&targets, &root) };
                    snapshot.map(|s| (root, s))
                },
                move |app: &mut App, result| {
                    app.tracking_busy = false;
                    // Where git said no, the tick goes back to what the file's state says.
                    if !app.finish_staging(vec![(id, result)], summary, announce) {
                        app.let_go_of_ticks(id, &paths);
                    }
                    app.next_tracking();
                },
            );
        }
    }

    fn let_go_of_ticks(&mut self, id: ProjectId, paths: &[String]) {
        if let Some(p) = self.project_mut(id) {
            for path in paths {
                p.commit_overrides.remove(path);
            }
        }
        self.update_commit_ticks();
    }

    /// Stages or unstages some lines of the change on screen: those of an unstaged change go into the index, those of a
    /// staged one come out of it.
    pub fn move_staging_lines(&mut self, id: ProjectId, lines: HashSet<ChangeLine>, change: FileChange, whole: bool) {
        if self.is_applying_edit || lines.is_empty() || !self.viewer.save_edits() {
            return;
        }
        let name = change.name().to_string();
        let staging = !change.is_staged();
        let summary = match (whole, staging) {
            (true, true) => lf!("Staged a change in {name}", "已暂存 {name} 里的一处变更"),
            (true, false) => lf!("Unstaged a change in {name}", "已取消暂存 {name} 里的一处变更"),
            (false, true) => lf!("Staged lines of {name}", "已暂存 {name} 的部分行"),
            (false, false) => lf!("Unstaged lines of {name}", "已取消暂存 {name} 的部分行"),
        };
        let job: StagingWork = Box::new(move |root: &Path| staging::move_lines(&lines, &change, root));
        self.run_staging(vec![(id, job)], summary, false);
    }

    /// Runs changes of the index away from the window, one repository after another, then puts them on the Ctrl+Z list
    /// as one step and reads the lists again.
    fn run_staging(&mut self, work: Vec<(ProjectId, StagingWork)>, summary: String, announce: bool) {
        let work: Vec<(ProjectId, PathBuf, StagingWork)> =
            work.into_iter().filter_map(|(id, job)| self.project(id).map(|p| (id, p.url.clone(), job))).collect();
        if work.is_empty() {
            return;
        }
        self.is_applying_edit = true;
        self.jobs.spawn(
            move || {
                let _turn = index_turn();
                work.into_iter().map(|(id, root, job)| (id, job(&root).map(|s| (root, s)))).collect::<Vec<_>>()
            },
            move |app: &mut App, results: Vec<(ProjectId, working_tree::Result<(PathBuf, IndexSnapshot)>)>| {
                app.is_applying_edit = false;
                app.finish_staging(results, summary, announce);
            },
        );
    }

    /// Puts what changes of the index did on the Ctrl+Z list as one step and reads the lists again: false when any part
    /// of it failed.
    fn finish_staging(&mut self, results: Vec<(ProjectId, working_tree::Result<(PathBuf, IndexSnapshot)>)>, summary: String,
                      announce: bool) -> bool {
        let mut parts = Vec::new();
        let mut failure = None;
        for (id, result) in results {
            match result {
                Ok((root, snapshot)) => {
                    let mut record = Record::new(&root);
                    record.index = Some(Box::new(snapshot));
                    parts.push(UndoPart { record, project: id });
                }
                Err(e) => {
                    failure.get_or_insert(e);
                }
            }
            if let Some(p) = self.project_mut(id) {
                p.refresh();
            }
        }
        let done = !parts.is_empty();
        if done {
            self.push_undo(UndoItem { parts, summary });
        }
        match failure {
            Some(e) => {
                let note = done.then(|| l("Part of it was done. Ctrl+Z takes that part back.", "有一部分已经完成，按 Ctrl+Z 可以撤销这一部分。"));
                self.show_failure(l("Could not change the staging area", "无法修改暂存区"), &e, note);
                false
            }
            None => {
                if announce {
                    self.show_undo_toast();
                }
                true
            }
        }
    }

    /// After a commit, what Ctrl+Z would put back into the index belongs to the commit before: those steps are dropped.
    pub fn drop_staging_undo(&mut self, id: ProjectId) {
        let stack = std::mem::take(&mut self.undo_stack);
        for item in stack {
            let index_only = item.parts.iter().any(|p| p.project == id && p.record.index.is_some() && p.record.entries.is_empty());
            if index_only {
                for part in &item.parts {
                    part.record.discard();
                }
            } else {
                self.undo_stack.push(item);
            }
        }
    }

    /// Turns the staging-area mode on or off (#35): every list reads its changes again, split or not.
    pub fn set_staging_area(&mut self, on: bool) {
        if self.settings.use_staging_area == on {
            return;
        }
        self.settings.use_staging_area = on;
        self.settings.save();
        for p in &mut self.projects {
            p.uses_staging_area = on;
            p.selected_change_ids.clear();
            p.refresh();
        }
        self.update_commit_ticks();
        self.show_toast(if on {
            l("Using the staging area: a tick stages, Commit takes what is staged", "使用暂存区：勾选即暂存，提交的是暂存区里的内容")
        } else {
            l("Not using the staging area: ticks pick what to commit", "不使用暂存区：勾选决定提交哪些内容")
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::project::Project;
    use crate::app::settings::Settings;
    use std::process::Command;
    use std::time::Duration;

    fn git(root: &Path, args: &[&str]) {
        assert!(Command::new("git").args(args).current_dir(root).status().unwrap().success(), "git {args:?}");
    }

    fn write(root: &Path, path: &str, text: &str) {
        let p = root.join(path);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, text).unwrap();
    }

    /// A repository with a changed file and two new ones, listed in a window.
    fn app_with_repo(base: &Path) -> App {
        let root = base.join("repo");
        std::fs::create_dir_all(&root).unwrap();
        git(&root, &["init", "-q", "-b", "main"]);
        git(&root, &["config", "user.name", "Test Author"]);
        git(&root, &["config", "user.email", "test@example.com"]);
        git(&root, &["config", "commit.gpgsign", "false"]);
        write(&root, "app.txt", "x\n");
        git(&root, &["add", "-A"]);
        git(&root, &["commit", "-q", "-m", "first"]);
        write(&root, "app.txt", "changed\n");
        write(&root, "docs/plan.md", "x\n");
        write(&root, "docs/spec.md", "x\n");
        let mut app = App::new(Settings::load(&base.join("settings.ini")));
        let mut p = Project::new(1, root);
        p.refresh();
        app.projects = vec![p];
        app.next_project_id = 2;
        app
    }

    fn listed(app: &App) -> Vec<String> {
        let mut out: Vec<String> = app.projects[0].changes().iter().map(|c| format!("{:?} {}", c.kind, c.path)).collect();
        out.sort();
        out
    }

    /// Runs what finished in the background until nothing is under way and the list says `expected`.
    fn settle(app: &mut App, expected: &[&str]) {
        for _ in crate::patience() {
            app.tick();
            app.drain_events();
            if !app.tracking_busy && !app.projects[0].is_refreshing && listed(app) == expected {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(listed(app), expected);
    }

    fn change(app: &App, path: &str) -> FileChange {
        app.projects[0].changes().iter().find(|c| c.path == path).cloned().expect(path)
    }

    #[test]
    fn a_tick_adds_the_file_and_taking_it_away_takes_it_out_again() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with_repo(dir.path());
        settle(&mut app, &["Modified app.txt", "Untracked docs/plan.md", "Untracked docs/spec.md"]);

        let plan = change(&app, "docs/plan.md");
        app.set_ticked(vec![(1, vec![plan.clone()])], true);
        assert!(app.projects[0].is_included(&plan), "the tick shows at once");
        settle(&mut app, &["Added docs/plan.md", "Modified app.txt", "Untracked docs/spec.md"]);
        assert!(app.projects[0].is_included(&change(&app, "docs/plan.md")));
        assert!(app.projects[0].commit_overrides.is_empty(), "the file's state holds the tick now");

        // Unticking a modified file stays a tick of the commit only; unticking the new file takes it out of git again.
        app.set_ticked(vec![(1, vec![change(&app, "app.txt")])], false);
        app.set_ticked(vec![(1, vec![change(&app, "docs/plan.md")])], false);
        settle(&mut app, &["Modified app.txt", "Untracked docs/plan.md", "Untracked docs/spec.md"]);
        assert!(!app.projects[0].is_included(&change(&app, "docs/plan.md")));
        assert!(!app.projects[0].is_included(&change(&app, "app.txt")), "its tick is untouched");
        assert!(dir.path().join("repo/docs/plan.md").exists(), "the file stays on disk");

        // Ctrl+Z takes the last step back: the file is added again, and ticked.
        app.undo_edit();
        settle(&mut app, &["Added docs/plan.md", "Modified app.txt", "Untracked docs/spec.md"]);
        assert!(app.projects[0].is_included(&change(&app, "docs/plan.md")));
    }

    /// A tick in the staging-area mode takes the file to the other part of the list, and the highlight on to the next file
    /// of its own part (D#156), so that the list stays where it is.
    #[test]
    fn a_staged_files_highlight_goes_on_to_the_next_one() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with_repo(dir.path());
        let root = dir.path().join("repo");
        for name in ["a/one.txt", "a/two.txt", "b.txt", "c.txt"] {
            write(&root, name, "x\n");
        }
        git(&root, &["add", "a", "b.txt", "c.txt"]);
        git(&root, &["commit", "-q", "-m", "more"]);
        for name in ["a/one.txt", "a/two.txt", "b.txt", "c.txt"] {
            write(&root, name, "changed\n");
        }
        app.set_staging_area(true);
        // In the list: a/one, a/two, app, b, c, then the new files docs/plan and docs/spec.
        let staged = |app: &App| {
            let mut out: Vec<String> = app.projects[0].changes().iter().filter(|c| c.stage == Some(Stage::Staged)).map(|c| c.path.clone()).collect();
            out.sort();
            out
        };
        let wait = |app: &mut App, expected: &[&str]| {
            for _ in crate::patience() {
                app.tick();
                app.drain_events();
                if !app.is_applying_edit && !app.projects[0].is_refreshing && app.projects[0].staging() && staged(app) == expected {
                    return;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            assert_eq!(staged(app), expected);
        };
        let row = |path: &str| Some(ChangeRow::file_id(path));
        let pick = |app: &mut App, id: Option<String>| {
            app.projects[0].selected_change_ids = id.iter().cloned().collect();
            app.projects[0].selected_change_id = id;
        };
        let part = |app: &App, path: &str, stage: Stage| app.projects[0].changes().iter().find(|c| c.path == path && c.stage == Some(stage)).cloned().expect(path);
        app.selected = Some(1);
        wait(&mut app, &[]);

        pick(&mut app, row("b.txt"));
        let b = part(&app, "b.txt", Stage::Unstaged);
        app.set_ticked(vec![(1, vec![b])], true);
        assert_eq!(app.projects[0].selected_change_id, row("c.txt"));
        assert_eq!(app.projects[0].selected_change_ids, HashSet::from([ChangeRow::file_id("c.txt")]));
        assert!(app.viewer.request.as_ref().is_some_and(|r| r.path == "c.txt"), "on screen too");
        wait(&mut app, &["b.txt"]);
        assert_eq!(app.projects[0].selected_change_id, row("c.txt"));
        // Another file's tick leaves the highlight where it is.
        let one = part(&app, "a/one.txt", Stage::Unstaged);
        app.set_ticked(vec![(1, vec![one])], true);
        wait(&mut app, &["a/one.txt", "b.txt"]);
        assert_eq!(app.projects[0].selected_change_id, row("c.txt"));

        // A folder's row goes with its last file, and the file after it is the next. Past the last file, the one before.
        pick(&mut app, Some("d:changes:a".into()));
        app.toggle_included_selection(1);
        wait(&mut app, &["a/one.txt", "a/two.txt", "b.txt"]);
        assert_eq!(app.projects[0].selected_change_id, row("app.txt"));
        pick(&mut app, row("docs/spec.md"));
        app.toggle_included_selection(1);
        wait(&mut app, &["a/one.txt", "a/two.txt", "b.txt", "docs/spec.md"]);
        assert_eq!(app.projects[0].selected_change_id, row("docs/plan.md"));
        // A file in a folded folder is taken only when no other is left.
        app.projects[0].collapsed.insert("d:unversioned:docs".into());
        pick(&mut app, row("c.txt"));
        app.toggle_included_selection(1);
        assert_eq!(app.projects[0].selected_change_id, row("app.txt"));
        wait(&mut app, &["a/one.txt", "a/two.txt", "b.txt", "c.txt", "docs/spec.md"]);

        // Taken out of the index, the same the other way; with none left, the file's other half has the highlight.
        let b = part(&app, "b.txt", Stage::Staged);
        pick(&mut app, Some(ChangeRow::change_id(&b)));
        app.set_ticked(vec![(1, vec![b])], false);
        wait(&mut app, &["a/one.txt", "a/two.txt", "c.txt", "docs/spec.md"]);
        assert_eq!(app.projects[0].selected_change_id, Some(ChangeRow::change_id(&part(&app, "c.txt", Stage::Staged))));
        let (rest, path) = (app.projects[0].changes().iter().filter(|c| c.stage == Some(Stage::Staged)).cloned().collect::<Vec<_>>(), "c.txt");
        app.set_ticked(vec![(1, rest)], false);
        wait(&mut app, &[]);
        assert_eq!(app.projects[0].selected_change_id, row(path));
    }

    #[test]
    fn ticks_clicked_quickly_are_all_carried_out_and_a_taken_back_one_is_not() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with_repo(dir.path());
        settle(&mut app, &["Modified app.txt", "Untracked docs/plan.md", "Untracked docs/spec.md"]);
        let (plan, spec) = (change(&app, "docs/plan.md"), change(&app, "docs/spec.md"));
        app.set_ticked(vec![(1, vec![plan])], true);
        app.set_ticked(vec![(1, vec![spec.clone()])], true);
        app.set_ticked(vec![(1, vec![spec])], false);
        settle(&mut app, &["Added docs/plan.md", "Modified app.txt", "Untracked docs/spec.md"]);
        assert!(!app.projects[0].is_included(&change(&app, "docs/spec.md")));
    }
}
