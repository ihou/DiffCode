//! The few edits DiffCode makes itself: rolling changes back, moving new files to the Recycle Bin, and undoing either.

use std::collections::HashSet;
use std::path::PathBuf;

use super::change_tree::{self, ChangeRow};
use super::dialog::{DialogItem, DialogRequest, DialogStyle};
use super::file_tree::{TreeMove, TreeRow};
use super::project::{ProjectId, ProjectTab};
use super::{ids, App, UndoItem, UndoPart};
use crate::core::diff::Source;
use crate::core::git::{ChangeKind, FileChange};
use crate::core::lang::l;
use crate::core::lf;
use crate::core::submodule;
use crate::core::util::file_name;
use crate::core::working_tree::{self, Failure, HunkResult, Record};
use crate::icons::Icon;

pub const UNDO_LIMIT: usize = 20;

pub fn can_rollback(change: &FileChange) -> bool {
    working_tree::can_roll_back(change)
}

/// Files of one project, or of several: what a group's list (#32) acts on.
pub type Parts = Vec<(ProjectId, Vec<FileChange>)>;

/// A submodule that a rollback puts at another commit (#170). One that was just added only leaves the index.
fn moves(change: &FileChange) -> bool {
    change.is_submodule && change.kind != ChangeKind::Added
}

pub fn can_delete(change: &FileChange) -> bool {
    matches!(change.kind, ChangeKind::Untracked | ChangeKind::Added)
}

/// What an operation did. `failure` is set when it stopped part of the way: the record covers the part that was done.
struct Outcome {
    record: Record,
    summary: String,
    failure: Option<Failure>,
}

/// An operation in one project, run away from the window.
type Work = Box<dyn FnOnce() -> working_tree::Result<Outcome> + Send>;

fn rollback_work(targets: Vec<FileChange>, root: PathBuf, staging: bool) -> Work {
    Box::new(move || {
        let (record, failure) = if staging {
            crate::core::staging::rollback_staging(&targets, &root)?
        } else {
            working_tree::rollback(&targets, &root)?
        };
        let summary = if targets.len() == 1 {
            let name = targets[0].name();
            lf!("Rolled back {name}", "已回滚 {name}")
        } else {
            let n = targets.len();
            lf!("Rolled back {n} files", "已回滚 {n} 个文件")
        };
        Ok(Outcome { record, summary, failure })
    })
}

fn delete_work(targets: Vec<FileChange>, root: PathBuf) -> Work {
    // On another computer (#13) there is no Recycle Bin: the files are deleted, kept aside there while it can be undone.
    let remote = crate::core::ssh::is_remote(&root);
    Box::new(move || {
        let (record, failed) = working_tree::trash(&targets, &root)?;
        if record.entries.is_empty() {
            if let Some(first) = failed.first() {
                let name = file_name(first);
                return Err(Failure::new(if remote {
                    lf!("“{name}” could not be deleted.", "无法删除“{name}”。")
                } else {
                    lf!("“{name}” could not be moved to the Recycle Bin.", "“{name}”无法移到回收站。")
                }));
            }
        }
        let moved = record.entries.len();
        let mut summary = match (moved == 1, remote) {
            (true, true) => {
                let name = file_name(&record.entries[0].path);
                lf!("Deleted {name}", "已删除 {name}")
            }
            (false, true) => lf!("Deleted {moved} files", "已删除 {moved} 个文件"),
            (true, false) => {
                let name = file_name(&record.entries[0].path);
                lf!("Moved {name} to the Recycle Bin", "已把 {name} 移到回收站")
            }
            (false, false) => lf!("Moved {moved} files to the Recycle Bin", "已把 {moved} 个文件移到回收站"),
        };
        if !failed.is_empty() {
            let n = failed.len();
            summary.push_str(&if remote { lf!(" · {n} could not be deleted", " · {n} 个未能删除") } else { lf!(" · {n} could not be moved", " · {n} 个未能移动") });
        }
        Ok(Outcome { record, summary, failure: None })
    })
}

impl App {
    // MARK: What a command applies to

    /// The changes the list shows, i.e. with its filter applied, and of the conflicts alone when it has only those.
    pub fn visible_changes(&self, id: ProjectId) -> impl Iterator<Item = &FileChange> {
        let (changes, needle, from) = match self.project(id) {
            Some(p) => (p.listed(), p.filter.text.trim().to_lowercase(), p.listed_from()),
            None => (&[][..], String::new(), ""),
        };
        let only_conflicts = self.project(id).is_some_and(|p| p.shows_only_conflicts());
        let is_shown = move |c: &FileChange| !only_conflicts || c.kind == ChangeKind::Conflicted;
        changes.iter().filter(move |c| is_shown(c) && change_tree::passes(c, &needle, from))
    }

    /// Every file selected in the Changes list; a selected folder or group stands for the files under it.
    pub fn selected_changes(&self, id: ProjectId) -> Vec<FileChange> {
        let Some(p) = self.project(id) else { return Vec::new() };
        let mut ids: HashSet<String> = p.selected_change_ids.clone();
        if let Some(primary) = &p.selected_change_id {
            ids.insert(primary.clone());
        }
        change_tree::files_for(&ids, self.visible_changes(id))
    }

    /// Whether Rollback has anything to act on in the selection: asked at every frame, for its button.
    pub fn can_rollback_selection(&self, id: ProjectId) -> bool {
        let Some(p) = self.project(id) else { return false };
        let rows = change_tree::RowSet::new(p.selected_change_ids.iter().chain(&p.selected_change_id));
        self.visible_changes(id).any(|c| can_rollback(c) && rows.holds(c))
    }

    /// Drags files of a project out of the window: those of `paths` (relative, with `/`) still on disk.
    pub fn drag_out(&mut self, id: ProjectId, paths: Vec<String>) {
        let Some(p) = self.project(id) else { return };
        let files: Vec<std::path::PathBuf> =
            paths.iter().map(|path| path.split('/').fold(p.url.clone(), |at, part| at.join(part))).filter(|f| f.exists()).collect();
        if !files.is_empty() {
            self.requests.push(super::PlatformRequest::DragFiles(files));
        }
    }

    /// Dragging Local Changes rows out: the whole selection when the row is part of it, else the row's files.
    pub fn drag_changes(&mut self, row_id: &str, id: ProjectId) {
        let paths = self.edit_targets(row_id, id).into_iter().filter(|c| c.kind != ChangeKind::Deleted).map(|c| c.path).collect();
        self.drag_out(id, paths);
    }

    /// What a row's context menu acts on: the whole selection when the row is part of it, otherwise just that row.
    pub fn edit_targets(&self, row_id: &str, id: ProjectId) -> Vec<FileChange> {
        let Some(p) = self.project(id) else { return Vec::new() };
        if p.selected_change_ids.len() > 1 && p.selected_change_ids.contains(row_id) {
            return self.selected_changes(id);
        }
        change_tree::files_for(&[row_id.to_string()].into_iter().collect(), self.visible_changes(id))
    }

    /// The files a keyboard command should act on, going by where the keyboard is.
    fn context_changes(&self, id: ProjectId) -> Vec<FileChange> {
        if self.viewer_has_focus() {
            return self.viewer_change(id).into_iter().collect();
        }
        let Some(p) = self.project(id) else { return Vec::new() };
        if self.focus == Some(ids::tree()) {
            let picked = p.picked_in_tree();
            return p.changes().iter().filter(|c| picked.contains(&TreeRow::file_id(&c.path))).cloned().collect();
        }
        if self.focus.is_some_and(ids::is_graph) {
            return Vec::new();
        }
        // While comparing with another commit, the list holds that comparison, not what rollback and delete act on.
        if p.tab == ProjectTab::Changes && p.comparison.is_none() {
            self.selected_changes(id)
        } else {
            Vec::new()
        }
    }

    /// Whether a keyboard command acts on the group's list: it is on screen and none of the diff, the tree and the graph
    /// has the keyboard.
    fn group_list_has_focus(&self) -> bool {
        let elsewhere = |f| f == ids::tree() || f == ids::projects() || ids::is_graph(f);
        self.group_in_view().is_some() && !self.viewer_has_focus() && !self.focus.is_some_and(elsewhere)
    }

    // MARK: Commands

    /// Ctrl+Alt+Z, as in the IDE: in the diff it rolls back the change under the highlight, elsewhere the selected files.
    pub fn rollback_in_context(&mut self) {
        let Some(id) = self.selected else { return };
        if self.terminal_has_focus() {
            return;
        }
        if self.viewer_has_focus() && self.viewer.can_revert_hunks() {
            if let Some(hunk) = self.viewer.focused_hunk() {
                self.rollback_hunk(hunk);
                return;
            }
        }
        if self.group_list_has_focus() {
            let parts = self.group_selected_files();
            self.rollback_in_group(parts);
            return;
        }
        let targets: Vec<FileChange> = self.context_changes(id).into_iter().filter(can_rollback).collect();
        if targets.is_empty() {
            self.show_toast(l("Select changed files to roll back", "先选中要回滚的变更文件"));
        } else {
            self.rollback(targets, id, true);
        }
    }

    /// Delete in the Changes list or the tree.
    pub fn delete_in_context(&mut self) {
        let Some(id) = self.selected else { return };
        if self.terminal_has_focus() {
            return;
        }
        if self.group_list_has_focus() {
            let parts = self.group_selected_files();
            self.delete_in_group(parts);
            return;
        }
        let selected = self.context_changes(id);
        let targets: Vec<FileChange> = selected.iter().filter(|c| can_delete(c)).cloned().collect();
        if targets.is_empty() {
            self.show_toast(if selected.is_empty() {
                l("Select new files to delete", "先选中要删除的新文件")
            } else {
                l("Only new files can be deleted here · Ctrl+Alt+Z rolls changes back", "这里只能删除新增的文件 · 修改请用 Ctrl+Alt+Z 回滚")
            });
        } else {
            self.delete(targets, id, true);
        }
    }

    pub fn rollback_current_hunk(&mut self) {
        match self.viewer.focused_hunk() {
            Some(hunk) if self.viewer.can_revert_hunks() => self.rollback_hunk(hunk),
            _ => self.show_toast(l("No change is highlighted in the diff", "diff 里没有选中的变更")),
        }
    }

    // MARK: Rollback

    pub fn rollback(&mut self, changes: Vec<FileChange>, id: ProjectId, confirm: bool) {
        let targets: Vec<FileChange> = changes.into_iter().filter(can_rollback).collect();
        if targets.is_empty() {
            return;
        }
        if !confirm {
            self.rollback_now(vec![(id, targets)]);
            return;
        }
        self.look_into_submodules(vec![(id, targets)], move |app, mut parts, notes| {
            if let Some((_, targets)) = parts.pop() {
                app.ask_to_roll_back(targets, id, &notes);
            }
        });
    }

    /// Looks into the submodules among the files about to be rolled back (#170), then goes on. One that cannot go back is
    /// left out, and the notes say why; when nothing is left, a toast says it and that is all.
    pub(super) fn look_into_submodules(&mut self, parts: Parts, then: impl FnOnce(&mut App, Parts, Vec<String>) + 'static) {
        if !parts.iter().any(|(_, files)| files.iter().any(moves)) {
            return then(self, parts, Vec::new());
        }
        let parts: Vec<(ProjectId, PathBuf, Vec<FileChange>)> =
            parts.into_iter().filter_map(|(id, files)| Some((id, self.project(id)?.url.clone(), files))).collect();
        self.jobs.spawn(
            move || {
                let (mut stuck, mut notes) = (Vec::new(), Vec::new());
                let mut left: Parts = Vec::new();
                for (id, root, files) in parts {
                    let kept: Vec<FileChange> = files
                        .into_iter()
                        .filter(|change| {
                            if !moves(change) {
                                return true;
                            }
                            let name = change.name();
                            let outlook = submodule::outlook(change, &root);
                            if let Some(obstacle) = outlook.obstacle {
                                stuck.push(obstacle.message(name));
                                return false;
                            }
                            if let Some(commit) = outlook.unnamed_commit {
                                let commit = &commit[..commit.len().min(7)];
                                notes.push(lf!(
                                    "“{name}” is at {commit}, which no branch or tag has: keep the hash if you may need it.",
                                    "“{name}”现在的提交 {commit} 不在任何分支或标签上，以后可能要用的话请记下它。"
                                ));
                            }
                            if outlook.needs_fetch {
                                notes.push(lf!(
                                    "The commit “{name}” goes back to is not here yet: git fetches it first.",
                                    "“{name}”要回到的提交还不在本地，git 会先去获取。"
                                ));
                            }
                            true
                        })
                        .collect();
                    if !kept.is_empty() {
                        left.push((id, kept));
                    }
                }
                (left, notes, stuck)
            },
            move |app: &mut App, (left, mut notes, stuck)| {
                if left.is_empty() {
                    app.show_toast(stuck.into_iter().next().unwrap_or_default());
                } else {
                    notes.extend(stuck);
                    then(app, left, notes);
                }
            },
        );
    }

    /// `notes`: what else there is to say of the submodules among them, each as a sentence.
    fn ask_to_roll_back(&mut self, targets: Vec<FileChange>, id: ProjectId, notes: &[String]) {
        let submodules = targets.iter().filter(|c| moves(c)).count();
        let mut message = if targets.len() == 1 {
            l("Its local changes will be discarded. Ctrl+Z brings them back.", "本地修改会被丢弃，可以用 Ctrl+Z 撤销。")
        } else {
            l("Their local changes will be discarded. Ctrl+Z brings them back.", "这些文件的本地修改会被丢弃，可以用 Ctrl+Z 撤销。")
        };
        if submodules == targets.len() {
            // The commit the repository has for it: HEAD's, or in the staging-area mode what is staged.
            message = if submodules == 1 {
                l(
                    "The submodule goes back to the commit recorded in this repository. Ctrl+Z brings it back.",
                    "这个子模块会回到当前仓库记录的那次提交，可以用 Ctrl+Z 撤销。",
                )
            } else {
                l(
                    "The submodules go back to the commits recorded in this repository. Ctrl+Z brings them back.",
                    "这些子模块会回到当前仓库记录的提交，可以用 Ctrl+Z 撤销。",
                )
            };
        } else if self.project(id).is_some_and(|p| p.staging()) {
            // #35: an unstaged change goes back to what is staged; a staged one, and all of its file, to HEAD.
            let staged = targets.iter().any(|c| c.is_staged());
            let unstaged = targets.iter().any(|c| !c.is_staged());
            message = match (staged, unstaged) {
                (true, true) => l(
                    "Staged files go back to the last commit, the others to what is staged. Ctrl+Z brings it all back.",
                    "已暂存的文件回到上次提交的样子，其余的回到暂存区里的样子。可以用 Ctrl+Z 撤销。",
                ),
                (true, false) => l(
                    "Staged and unstaged changes are discarded: back to the last commit. Ctrl+Z brings them back.",
                    "已暂存和未暂存的修改都会丢弃，回到上次提交的样子。可以用 Ctrl+Z 撤销。",
                ),
                _ => l("Unstaged changes are discarded; what is staged stays. Ctrl+Z brings them back.", "未暂存的修改会被丢弃，暂存区里的保留。可以用 Ctrl+Z 撤销。"),
            };
        }
        if targets.iter().any(|c| c.kind == ChangeKind::Added) {
            message.push(' ');
            message.push_str(&l("Newly added files stay on disk, unversioned.", "新增的文件会保留在磁盘上，变为未跟踪。"));
        }
        if submodules > 0 && submodules < targets.len() {
            message.push(' ');
            message.push_str(&l("Submodules go back to the commits recorded in this repository.", "子模块会回到当前仓库记录的提交。"));
        }
        for note in notes {
            message.push_str("\n\n");
            message.push_str(note);
        }
        let title = if targets.len() == 1 {
            let name = targets[0].name();
            lf!("Roll back “{name}”?", "回滚“{name}”？")
        } else {
            let n = targets.len();
            lf!("Roll back {n} files?", "回滚 {n} 个文件？")
        };
        self.ask(
            DialogRequest::new(DialogStyle::Destructive, Icon::ArrowUndo, title, l("Roll Back", "回滚"))
                .message(message)
                .with_files(&targets, 8)
                .confirm(move |app| app.rollback_now(vec![(id, targets)])),
        );
    }

    /// Rolls back files, of one project or of several (a group's list), without asking: one Ctrl+Z takes all of it
    /// back.
    pub fn rollback_now(&mut self, parts: Vec<(ProjectId, Vec<FileChange>)>) {
        // Typing not yet written goes to the file first, so the backup Ctrl+Z restores from has it.
        if self.is_applying_edit || !self.viewer.save_edits() {
            return;
        }
        let (total, repos): (usize, usize) = (parts.iter().map(|(_, f)| f.len()).sum(), parts.len());
        let mut work = Vec::new();
        for (id, targets) in parts {
            let targets: Vec<FileChange> = targets.into_iter().filter(can_rollback).collect();
            let Some((root, staging)) = self.project(id).map(|p| (p.url.clone(), p.staging())).filter(|_| !targets.is_empty()) else { continue };
            let leaving: Vec<FileChange> = targets.iter().filter(|c| c.kind != ChangeKind::Added).cloned().collect();
            self.move_selection(&leaving, id);
            work.push((id, rollback_work(targets, root, staging)));
        }
        let summary = lf!("Rolled back {total} files in {repos} repositories", "已回滚 {repos} 个仓库里的 {total} 个文件");
        self.perform(l("Rollback failed", "回滚失败"), summary, work);
    }

    /// Puts one change of the diff on screen back the way the left side has it. No question asked: Ctrl+Z undoes it.
    pub fn rollback_hunk(&mut self, index: usize) {
        let Some(id) = self.selected else { return };
        let Some(url) = self.project(id).map(|p| p.url.clone()) else { return };
        let Some(request) = self.viewer.request.clone().filter(|r| r.root == url) else { return };
        if !self.viewer.can_revert_hunks() || self.is_applying_edit {
            return;
        }
        let Some(document) = self.viewer.document() else { return };
        let Some(hunk) = document.hunks().get(index).cloned() else { return };
        let name = file_name(&request.path).to_string();
        if self.viewer.can_edit() {
            // In the text being edited: an edit like any other, written at once, and Ctrl+Z in the diff takes it back.
            if !self.viewer.revert_hunk_in_editor(index) {
                return;
            }
            let at_head = matches!(&request.source, Source::Worktree { base } if base == "HEAD");
            if self.viewer.text_matches_base() && request.old_path.is_none() && at_head {
                // With the last change gone the file is HEAD's again; drop anything still staged for it, so it leaves
                // the list.
                let (root, path) = (request.root.clone(), request.path.clone());
                self.jobs.spawn(
                    move || {
                        let _ = working_tree::git_paths(&["checkout", "HEAD"], &[path], &root, &[]);
                    },
                    move |app: &mut App, ()| {
                        if let Some(p) = app.project_mut(id) {
                            p.refresh();
                        }
                    },
                );
            } else if let Some(p) = self.project_mut(id) {
                p.refresh();
            }
            self.focus_viewer();
            self.show_toast_action(lf!("Rolled back a change in {name}", "已回滚 {name} 里的一处变更"), l("Undo", "撤销"), |app| {
                app.viewer.undo_in_editor()
            });
            return;
        }
        let left = document.left.lines().to_vec();
        let right = document.right.lines().to_vec();
        self.is_applying_edit = true;
        self.jobs.spawn(
            move || working_tree::revert_hunk(&request, &hunk, &left, &right),
            move |app: &mut App, result| {
                app.is_applying_edit = false;
                match result {
                    Ok(HunkResult::Reverted(record)) => {
                        let summary = lf!("Rolled back a change in {name}", "已回滚 {name} 里的一处变更");
                        app.push_undo(UndoItem { parts: vec![UndoPart { record: *record, project: id }], summary });
                        app.viewer.reload();
                        if let Some(p) = app.project_mut(id) {
                            p.refresh();
                        }
                        app.show_undo_toast();
                    }
                    Ok(HunkResult::Stale) => {
                        app.viewer.reload();
                        app.show_toast(l("The file changed on disk · reloaded, nothing rolled back", "文件已在磁盘上变化 · 已重新加载，未做回滚"));
                    }
                    Err(e) => app.show_failure(l("Rollback failed", "回滚失败"), &e, None),
                }
            },
        );
    }

    // MARK: Delete

    pub fn delete(&mut self, changes: Vec<FileChange>, id: ProjectId, confirm: bool) {
        let targets: Vec<FileChange> = changes.into_iter().filter(can_delete).collect();
        if targets.is_empty() {
            return;
        }
        let run = {
            let targets = targets.clone();
            move |app: &mut App| app.delete_now(vec![(id, targets)])
        };
        if !confirm {
            run(self);
            return;
        }
        if let Some(host) = self.project(id).and_then(|p| crate::core::ssh::location(&p.url)).map(|at| at.target.label()) {
            // On another computer (#13) there is no Recycle Bin: what is deleted is kept aside there while it can be undone.
            let title = if targets.len() == 1 {
                let name = targets[0].name();
                lf!("Delete “{name}” on {host}?", "删除 {host} 上的“{name}”？")
            } else {
                let n = targets.len();
                lf!("Delete {n} files on {host}?", "删除 {host} 上的 {n} 个文件？")
            };
            self.ask(
                DialogRequest::new(DialogStyle::Destructive, Icon::Delete, title, l("Delete", "删除"))
                    .message(l(
                        "New files only. There is no Recycle Bin over SSH: Ctrl+Z brings them back while DiffCode stays open.",
                        "只会删除新增的文件。SSH 上没有回收站：DiffCode 退出之前，可以用 Ctrl+Z 恢复。",
                    ))
                    .with_files(&targets, 8)
                    .confirm(run),
            );
            return;
        }
        let title = if targets.len() == 1 {
            let name = targets[0].name();
            lf!("Move “{name}” to the Recycle Bin?", "把“{name}”移到回收站？")
        } else {
            let n = targets.len();
            lf!("Move {n} files to the Recycle Bin?", "把 {n} 个文件移到回收站？")
        };
        self.ask(
            DialogRequest::new(DialogStyle::Destructive, Icon::Delete, title, l("Move to Recycle Bin", "移到回收站"))
                .message(l(
                    "New files only. They can be taken out of the Recycle Bin, or brought back with Ctrl+Z.",
                    "只会移动新增的文件。可以从回收站里找回，也可以用 Ctrl+Z 撤销。",
                ))
                .with_files(&targets, 8)
                .confirm(run),
        );
    }

    /// Moves new files, of one project or of several (a group's list), to the Recycle Bin without asking: one Ctrl+Z
    /// brings all of them back.
    pub fn delete_now(&mut self, parts: Vec<(ProjectId, Vec<FileChange>)>) {
        if self.is_applying_edit || !self.viewer.save_edits() {
            return;
        }
        let (total, repos): (usize, usize) = (parts.iter().map(|(_, f)| f.len()).sum(), parts.len());
        let mut work = Vec::new();
        for (id, targets) in parts {
            let targets: Vec<FileChange> = targets.into_iter().filter(can_delete).collect();
            let Some(root) = self.project(id).map(|p| p.url.clone()).filter(|_| !targets.is_empty()) else { continue };
            self.move_selection(&targets, id);
            work.push((id, delete_work(targets, root)));
        }
        let summary = if work.iter().any(|(id, _)| self.is_remote(*id)) {
            lf!("Deleted {total} files in {repos} repositories", "已删除 {repos} 个仓库里的 {total} 个文件")
        } else {
            lf!("Moved {total} files in {repos} repositories to the Recycle Bin", "已把 {repos} 个仓库里的 {total} 个文件移到回收站")
        };
        self.perform(l("Could not delete", "删除失败"), summary, work);
    }

    // MARK: Rename, move and delete in the file tree (#81)

    /// Asks for the new path of a file or folder (a new name, or a path into another folder), then moves it there.
    pub fn rename_in_tree(&mut self, path: String, is_directory: bool, id: ProjectId) {
        let Some(p) = self.project(id) else { return };
        let name = file_name(&path).to_string();
        // Every path in use, folders too, for the checks while typing.
        let mut taken: HashSet<String> = HashSet::new();
        if let Some(index) = p.tree_index() {
            for file in index.all_paths() {
                for folder in super::file_tree::ancestors(&file) {
                    taken.insert(folder);
                }
                taken.insert(file);
            }
        }
        let windows_names = cfg!(windows) && !crate::core::ssh::is_remote(&p.url);
        let title = if is_directory { lf!("Rename folder “{name}”", "重命名文件夹“{name}”") } else { lf!("Rename “{name}”", "重命名“{name}”") };
        let old = path.clone();
        let mut request = DialogRequest::new(DialogStyle::Info, Icon::Edit, title, l("Rename", "重命名"))
            .message(l("Change the folders in the path to move it there.", "改路径里的文件夹，就会移到那里。"))
            .with_input(l("New path", "新路径"), &path, move |text| {
                working_tree::new_path_problem(text, &old, windows_names, |candidate| taken.contains(candidate))
            });
        // The name without its extension is picked, ready to be typed over.
        if let Some(input) = request.input.as_mut() {
            let start = path.len() - name.len();
            let stem = if is_directory { name.len() } else { name.rfind('.').filter(|&dot| dot > 0).unwrap_or(name.len()) };
            input.field.anchor = start;
            input.field.caret = start + stem;
        }
        let request = request.answer(move |app, answer| {
            let destination = working_tree::normalized_path(&answer.text);
            if destination != path {
                app.move_in_tree(vec![TreeMove { path, destination, is_directory }], id);
            }
        });
        self.ask(request);
    }

    /// Moves files and folders of the tree (`git mv` for what git tracks), then shows them there: in the tree, and in the
    /// viewer when that showed one or something in it. Several (#124) are one step to undo.
    pub fn move_in_tree(&mut self, moves: Vec<TreeMove>, id: ProjectId) {
        if moves.is_empty() || self.is_applying_edit || !self.viewer.save_edits() {
            return;
        }
        // Two that would end up as one: nothing is moved, rather than part of it.
        let mut places = HashSet::new();
        if let Some(twice) = moves.iter().find(|m| !places.insert(m.destination.to_lowercase())) {
            let name = file_name(&twice.destination);
            self.show_toast(lf!("Not moved: two of them are called {name}", "没有移动：其中有两个都叫 {name}"));
            return;
        }
        let Some(p) = self.project(id) else { return };
        let root = p.url.clone();
        let folder = |path: &str| path.rsplit_once('/').map(|(d, _)| d.to_string()).unwrap_or_default();
        let renamed = moves.iter().all(|m| folder(&m.path) == folder(&m.destination));
        let place = Some(folder(&moves[0].destination)).filter(|f| !f.is_empty()).unwrap_or_else(|| p.name.clone());
        // A refresh on the way (the files changed on disk) can let go of it before all of them are there.
        let shown = p.browsed_path.clone();
        let work = moves
            .iter()
            .cloned()
            .map(|m| {
                let (root, place) = (root.clone(), place.clone());
                let work: Work = Box::new(move || {
                    let record = working_tree::move_path(&m.path, &m.destination, &root)?;
                    let name = file_name(&m.destination);
                    let summary = if renamed { lf!("Renamed to {name}", "已重命名为 {name}") } else { lf!("Moved {name} to {place}", "已把 {name} 移到 {place}") };
                    Ok(Outcome { record, summary, failure: None })
                });
                (id, work)
            })
            .collect();
        let failure = if renamed { l("Could not rename", "无法重命名") } else { l("Could not move", "无法移动") };
        let count = moves.len();
        let summary = lf!("Moved {count} items to {place}", "已把 {count} 项移到 {place}");
        let done = move |app: &mut App| {
            let moved = |old: &str| -> Option<String> {
                moves.iter().find_map(|m| {
                    if old == m.path {
                        Some(m.destination.clone())
                    } else {
                        old.strip_prefix(&format!("{}/", m.path)).map(|rest| format!("{}/{rest}", m.destination))
                    }
                })
            };
            let Some(p) = app.project_mut(id) else { return };
            p.tree_expanded = p.tree_expanded.iter().map(|e| moved(e).unwrap_or_else(|| e.clone())).collect::<HashSet<_>>().into();
            for m in &moves {
                p.tree_expanded.extend(super::file_tree::ancestors(&m.destination));
            }
            let ids: Vec<String> =
                moves.iter().map(|m| if m.is_directory { TreeRow::directory_id(&m.destination) } else { TreeRow::file_id(&m.destination) }).collect();
            p.tree_selected_id = ids.last().cloned();
            p.tree_selected_ids = ids.into_iter().collect();
            p.tree_reveal = true;
            // The tabs of what moved follow it (#120).
            p.move_tabs(moved);
            if let Some(now) = p.browsed_path.clone().or(shown).filter(|_| p.follows_list).and_then(|path| moved(&path)) {
                app.browse(now, id, None);
            } else if !p.follows_list && app.selected == Some(id) {
                app.sync_viewer();
            }
        };
        self.perform_then(failure, summary, work, Some(Box::new(done)));
    }

    /// Asks, then moves files and folders of the tree to the Recycle Bin (on another computer: aside, while it can be
    /// undone). What is already deleted is left out, as is what a folder among them takes along.
    pub fn delete_from_tree(&mut self, rows: &[TreeRow], id: ProjectId) {
        let Some(p) = self.project(id) else { return };
        let there: Vec<TreeRow> = rows.iter().filter(|r| !matches!(r.change.as_ref().map(|c| c.kind), Some(ChangeKind::Deleted))).cloned().collect();
        let rows = super::file_tree::outermost(&there);
        let Some(first) = rows.first() else { return };
        let name = file_name(&first.path).to_string();
        let (several, count) = (rows.len() > 1, rows.len());
        let folders: Vec<String> = rows.iter().filter(|r| r.is_directory).map(|r| format!("{}/", r.path)).collect();
        let inside = if folders.is_empty() {
            0
        } else {
            p.tree_index().map_or(0, |index| index.all_paths().iter().filter(|f| folders.iter().any(|d| f.starts_with(d))).count())
        };
        let host = crate::core::ssh::location(&p.url).map(|at| at.target.label());
        let mut message = match (inside, several) {
            (0, _) => String::new(),
            (_, true) => lf!("The {inside} files in the folders go too. ", "文件夹里的 {inside} 个文件也会一起移走。"),
            (_, false) => lf!("The {inside} files in it go too. ", "里面的 {inside} 个文件也会一起移走。"),
        };
        message += &match (host.is_none(), several) {
            (true, false) => l("It can be taken out of the Recycle Bin, or brought back with Ctrl+Z.", "可以从回收站里找回，也可以用 Ctrl+Z 撤销。"),
            (true, true) => l("They can be taken out of the Recycle Bin, or brought back with Ctrl+Z.", "可以从回收站里找回，也可以用 Ctrl+Z 撤销。"),
            (false, false) => l("There is no Recycle Bin over SSH: Ctrl+Z brings it back while DiffCode stays open.", "SSH 上没有回收站：DiffCode 退出之前，可以用 Ctrl+Z 恢复。"),
            (false, true) => l("There is no Recycle Bin over SSH: Ctrl+Z brings them back while DiffCode stays open.", "SSH 上没有回收站：DiffCode 退出之前，可以用 Ctrl+Z 恢复。"),
        };
        let title = match (&host, several) {
            (Some(host), false) => lf!("Delete “{name}” on {host}?", "删除 {host} 上的“{name}”？"),
            (Some(host), true) => lf!("Delete {count} items on {host}?", "删除 {host} 上的 {count} 项？"),
            (None, false) => lf!("Move “{name}” to the Recycle Bin?", "把“{name}”移到回收站？"),
            (None, true) => lf!("Move {count} items to the Recycle Bin?", "把 {count} 项移到回收站？"),
        };
        let confirm = if host.is_some() { l("Delete", "删除") } else { l("Move to Recycle Bin", "移到回收站") };
        let paths: Vec<String> = rows.iter().map(|r| r.path.clone()).collect();
        let mut request = DialogRequest::new(DialogStyle::Destructive, Icon::Delete, title, confirm)
            .message(message)
            .confirm(move |app| app.delete_from_tree_now(paths, id));
        if several {
            let shown = rows.iter().take(6);
            request.items = shown
                .map(|r| DialogItem {
                    title: format!("{}{}", file_name(&r.path), if r.is_directory { "/" } else { "" }),
                    detail: r.path.rsplit_once('/').map(|(d, _)| d.to_string()).unwrap_or_default(),
                    kind: r.change.as_ref().map(|c| c.kind),
                    icon: r.is_directory.then_some(Icon::Folder),
                    is_file: !r.is_directory,
                    ..Default::default()
                })
                .collect();
            request.hidden_count = count - request.items.len();
        }
        self.ask(request);
    }

    pub fn delete_from_tree_now(&mut self, paths: Vec<String>, id: ProjectId) {
        if paths.is_empty() || self.is_applying_edit || !self.viewer.save_edits() {
            return;
        }
        let Some(root) = self.project(id).map(|p| p.url.clone()) else { return };
        let remote = crate::core::ssh::is_remote(&root);
        let not_done = move |path: &str| {
            let name = file_name(path);
            Failure::new(if remote {
                lf!("“{name}” could not be deleted.", "无法删除“{name}”。")
            } else {
                lf!("“{name}” could not be moved to the Recycle Bin.", "“{name}”无法移到回收站。")
            })
        };
        let work: Work = Box::new(move || {
            let (record, failed) = working_tree::trash_paths(&paths, &root)?;
            let Some(first) = record.entries.first() else { return Err(not_done(failed.first().unwrap_or(&paths[0]))) };
            let (name, count) = (file_name(&first.path), record.entries.len());
            let summary = match (remote, count) {
                (true, 1) => lf!("Deleted {name}", "已删除 {name}"),
                (true, _) => lf!("Deleted {count} items", "已删除 {count} 项"),
                (false, 1) => lf!("Moved {name} to the Recycle Bin", "已把 {name} 移到回收站"),
                (false, _) => lf!("Moved {count} items to the Recycle Bin", "已把 {count} 项移到回收站"),
            };
            Ok(Outcome { record, summary, failure: failed.first().map(|path| not_done(path)) })
        });
        self.perform(l("Could not delete", "删除失败"), String::new(), vec![(id, work)]);
    }

    // MARK: Undo

    pub fn can_undo_edit(&self) -> bool {
        !self.undo_stack.is_empty() && !self.is_applying_edit
    }

    /// What Ctrl+Z would take back, for the menu.
    pub fn undo_edit_title(&self) -> Option<&str> {
        self.undo_stack.last().map(|i| i.summary.as_str())
    }

    pub fn undo_edit(&mut self) {
        if self.is_applying_edit || self.undo_stack.is_empty() {
            self.show_toast(l("Nothing to undo", "没有可撤销的操作"));
            return;
        }
        // The undo puts files back only if nothing changed them since; typing on screen counts once written.
        if !self.viewer.save_edits() {
            return;
        }
        let Some(item) = self.undo_stack.pop() else { return };
        self.is_applying_edit = true;
        let records: Vec<Record> = item.parts.iter().map(|p| p.record.clone()).collect();
        self.jobs.spawn(
            move || records.iter().map(working_tree::undo).collect::<Vec<_>>(),
            move |app: &mut App, results: Vec<(Vec<(String, Option<working_tree::Stamp>)>, usize)>| {
                let (mut restored_count, mut skipped) = (0, 0);
                for (part, (restored, missed)) in item.parts.iter().zip(results) {
                    // An earlier operation on the same file expects to find what it left behind; it is back, with a
                    // new timestamp.
                    let root = &part.record.root;
                    for (path, stamp) in &restored {
                        let holds = |o: &UndoPart| &o.record.root == root && o.record.entries.iter().any(|e| &e.path == path);
                        let found = app.undo_stack.iter().rposition(|other| other.parts.iter().any(holds));
                        if let Some(index) = found {
                            for o in app.undo_stack[index].parts.iter_mut().filter(|o| &o.record.root == root) {
                                for entry in o.record.entries.iter_mut().filter(|e| &e.path == path) {
                                    entry.after = *stamp;
                                }
                            }
                        }
                    }
                    restored_count += restored.len();
                    skipped += missed;
                    if let Some(p) = app.project_mut(part.project) {
                        p.invalidate_files();
                        p.refresh();
                    }
                }
                for part in &item.parts {
                    part.record.discard();
                }
                app.is_applying_edit = false;
                if app.is_comparison_window() {
                    app.compare_again();
                } else {
                    app.viewer.reload();
                }
                let summary = &item.summary;
                if skipped == 0 {
                    app.show_toast(lf!("Undone · {summary}", "已撤销 · {summary}"));
                } else if restored_count == 0 {
                    app.show_toast(l("Not undone: the files have changed since", "未撤销：这些文件之后又被改过"));
                } else {
                    app.show_toast(lf!(
                        "Undone, except {skipped} files that have changed since",
                        "已撤销，但有 {skipped} 个文件之后又被改过，保持原样"
                    ));
                }
            },
        );
    }

    /// Ctrl+Z outside the editor: the last rollback or delete.
    pub fn undo_in_context(&mut self) {
        if self.terminal_has_focus() {
            return;
        }
        self.undo_edit();
    }

    pub(super) fn push_undo(&mut self, item: UndoItem) {
        self.undo_stack.push(item);
        while self.undo_stack.len() > UNDO_LIMIT {
            for part in self.undo_stack.remove(0).parts {
                part.record.discard();
            }
        }
    }

    pub(super) fn show_undo_toast(&mut self) {
        let Some(item) = self.undo_stack.last() else { return };
        let summary = item.summary.clone();
        self.show_toast_action(summary, l("Undo", "撤销"), |app| app.undo_edit());
    }

    // MARK: Plumbing

    /// Runs one operation at a time, in one project or one after another in several, then refreshes them and offers to
    /// undo all of it at once. `summary`: what the toast says when it did something in more than one.
    fn perform(&mut self, failure: String, summary: String, work: Vec<(ProjectId, Work)>) {
        self.perform_then(failure, summary, work, None);
    }

    /// `perform`, then `done` once all of it went through.
    #[allow(clippy::type_complexity)]
    fn perform_then(&mut self, failure: String, summary: String, work: Vec<(ProjectId, Work)>, done: Option<Box<dyn FnOnce(&mut App)>>) {
        if self.is_applying_edit || work.is_empty() {
            return;
        }
        self.is_applying_edit = true;
        self.jobs.spawn(
            move || work.into_iter().map(|(id, work)| (id, work())).collect::<Vec<_>>(),
            move |app: &mut App, results: Vec<(ProjectId, working_tree::Result<Outcome>)>| {
                app.is_applying_edit = false;
                let mut parts = Vec::new();
                let mut summaries = Vec::new();
                let mut error: Option<Failure> = None;
                for (id, result) in results {
                    match result {
                        Ok(outcome) => {
                            if let Some(p) = app.project_mut(id) {
                                p.invalidate_files();
                                p.refresh();
                            }
                            parts.push(UndoPart { record: outcome.record, project: id });
                            summaries.push(outcome.summary);
                            if let Some(e) = outcome.failure {
                                error.get_or_insert(e);
                            }
                        }
                        Err(e) => {
                            if let Some(p) = app.project_mut(id) {
                                p.refresh();
                            }
                            error.get_or_insert(e);
                        }
                    }
                }
                let done_any = !parts.is_empty();
                if done_any {
                    let summary = if parts.len() == 1 { summaries.remove(0) } else { summary };
                    app.push_undo(UndoItem { parts, summary });
                }
                match error {
                    Some(e) => {
                        let note = done_any.then(|| l("Part of it was done. Ctrl+Z takes that part back.", "有一部分已经完成，按 Ctrl+Z 可以撤销这一部分。"));
                        app.show_failure(failure, &e, note);
                    }
                    None => {
                        app.show_undo_toast();
                        if let Some(done) = done.filter(|_| done_any) {
                            done(app);
                        }
                    }
                }
            },
        );
    }

    /// Before files leave the list, move its highlight to the nearest file that stays.
    fn move_selection(&mut self, leaving: &[FileChange], id: ProjectId) {
        let gone: HashSet<String> = leaving.iter().map(ChangeRow::change_id).collect();
        if gone.is_empty() {
            return;
        }
        let flat = self.settings.flat_list;
        let Some(p) = self.project(id) else { return };
        let ordered: Vec<String> =
            change_tree::ordered_files_from(p.listed_from(), &p.shown(), flat, &p.filter.text, true).iter().map(ChangeRow::change_id).collect();
        let next = (|| {
            let current = p.selected_change_id.as_ref()?;
            if !(gone.contains(current) || !current.starts_with("f:")) {
                return None;
            }
            let last = ordered.iter().rposition(|i| gone.contains(i))?;
            let next = ordered[last + 1..].iter().find(|i| !gone.contains(*i)).or_else(|| ordered[..last].iter().rev().find(|i| !gone.contains(*i)));
            if p.browsed_path.is_some() {
                return None;
            }
            next.cloned()
        })();
        let (selected, tab, follows) = (self.selected, p.tab, p.follows_list);
        let p = self.project_mut(id).expect("project");
        if let Some(next) = next {
            p.selected_change_id = Some(next);
            p.selected_change_ids = p.selected_change_id.iter().cloned().collect();
            // Not while a tab chosen on its own is on screen (#120): it stays.
            if selected == Some(id) && tab == ProjectTab::Changes && follows {
                self.change_selection_changed(id);
            }
        } else {
            p.selected_change_ids = p.selected_change_id.iter().cloned().collect();
        }
    }
}

// MARK: Ignoring files git does not track

/// Where "Add to …" writes: the repository's `.gitignore`, shared with everyone who clones it, or `.git/info/exclude`,
/// this clone only and never committed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IgnoreFile {
    Gitignore,
    Exclude,
}

impl IgnoreFile {
    pub fn name(self) -> &'static str {
        match self {
            IgnoreFile::Gitignore => ".gitignore",
            IgnoreFile::Exclude => ".git/info/exclude",
        }
    }
}

impl App {
    /// Adds files and folders git does not track (`(path, is_directory)`) to the repository's `.gitignore` or to
    /// `.git/info/exclude`, each as a line that leaves out exactly it; Ctrl+Z or the toast's Undo gives the file back
    /// as it was.
    pub fn add_to_ignore(&mut self, items: Vec<(String, bool)>, file: IgnoreFile, id: ProjectId) {
        let patterns: Vec<String> = items.iter().map(|(path, dir)| crate::core::gitignore::pattern(path, *dir)).collect();
        let Some(root) = self.project(id).map(|p| p.url.clone()) else { return };
        if patterns.is_empty() || self.is_applying_edit || !self.viewer.save_edits() {
            return;
        }
        let name = file.name();
        let summary = if patterns.len() == 1 {
            let p = &patterns[0];
            lf!("Added {p} to {name}", "已把 {p} 添加到 {name}")
        } else {
            let n = patterns.len();
            lf!("Added {n} paths to {name}", "已把 {n} 个路径添加到 {name}")
        };
        self.is_applying_edit = true;
        self.jobs.spawn(
            move || {
                let target = match file {
                    IgnoreFile::Gitignore => root.join(".gitignore"),
                    IgnoreFile::Exclude => crate::core::gitignore::exclude_file(&root)?,
                };
                crate::core::gitignore::add_patterns(&patterns, &target, &root)
            },
            move |app: &mut App, result: Result<Option<Record>, Failure>| {
                app.is_applying_edit = false;
                match result {
                    Ok(Some(record)) => {
                        app.push_undo(UndoItem { parts: vec![UndoPart { record, project: id }], summary });
                        if let Some(p) = app.project_mut(id) {
                            p.invalidate_files();
                            p.refresh();
                        }
                        app.viewer.reload();
                        app.show_undo_toast();
                    }
                    Ok(None) => app.show_toast(lf!("Already in {name}", "已经在 {name} 里了")),
                    Err(e) => app.show_failure(lf!("Could not add to {name}", "无法添加到 {name}"), &e, None),
                }
            },
        );
    }

    /// Asks, then stops git tracking a file, or a folder's files, and adds it to `.gitignore`. The files stay on disk;
    /// their removal shows in the Changes list, to be committed with `.gitignore`. Ctrl+Z or the toast's Undo gives
    /// the index and `.gitignore` back.
    pub fn untrack(&mut self, path: String, is_directory: bool, id: ProjectId) {
        let name = file_name(&path).to_string();
        let request = DialogRequest::new(
            DialogStyle::Caution,
            Icon::Eye,
            lf!("Stop tracking “{name}”?", "停止跟踪“{name}”？"),
            l("Stop Tracking", "停止跟踪"),
        )
        .message(l(
            "Git stops tracking it and leaves it out with a line in .gitignore. The files stay on disk. Their removal shows in the Changes list: commit it with .gitignore.\n\nWhoever pulls that commit has these files deleted from their copy.",
            "Git 将不再跟踪它，并在 .gitignore 里加一行忽略它，磁盘上的文件保留不动。变更列表里会出现这些文件的删除，和 .gitignore 一起提交即可。\n\n其他人拉取这次提交后，他们那里的这些文件会被删除。",
        ))
        .confirm(move |app: &mut App| app.untrack_now(path, is_directory, id));
        self.ask(request);
    }

    /// `untrack` without asking.
    pub fn untrack_now(&mut self, path: String, is_directory: bool, id: ProjectId) {
        let Some(root) = self.project(id).map(|p| p.url.clone()) else { return };
        if self.is_applying_edit || !self.viewer.save_edits() {
            return;
        }
        let name = file_name(&path).to_string();
        // A new `.gitignore` is added to git with the removals (as a tick on a new file does), so that the line leaving
        // the files out goes in with them. Not in the staging-area mode, where what to stage is the user's: the removals
        // are staged there, `.gitignore` is not.
        let adding_gitignore = self.project(id).is_some_and(|p| !p.staging());
        self.is_applying_edit = true;
        self.jobs.spawn(
            move || {
                let _turn = super::staging_actions::index_turn();
                crate::core::untrack::untrack(&path, is_directory, adding_gitignore, &root)
            },
            move |app: &mut App, result: Result<Option<crate::core::untrack::Untracked>, Failure>| {
                app.is_applying_edit = false;
                match result {
                    Ok(Some(done)) => {
                        let files = done.files;
                        let summary = if files == 1 {
                            lf!("Stopped tracking {name}", "已停止跟踪 {name}")
                        } else {
                            lf!("Stopped tracking {name} ({files} files)", "已停止跟踪 {name}（{files} 个文件）")
                        };
                        if let Some(p) = app.project_mut(id) {
                            p.invalidate_files();
                            p.refresh();
                        }
                        app.update_commit_ticks();
                        app.push_undo(UndoItem { parts: vec![UndoPart { record: done.record, project: id }], summary });
                        app.viewer.reload();
                        app.show_undo_toast();
                    }
                    Ok(None) => app.show_toast(lf!("Git does not track “{name}”", "Git 没有跟踪“{name}”")),
                    Err(e) => app.show_failure(lf!("Could not stop tracking “{name}”", "无法停止跟踪“{name}”"), &e, None),
                }
            },
        );
    }

    /// The menu items that add `items` to `.gitignore` or to `.git/info/exclude`; nothing when there are none.
    pub fn ignore_menu_items(&self, items: Vec<(String, bool)>, id: ProjectId) -> Vec<super::MenuItem> {
        if items.is_empty() {
            return Vec::new();
        }
        let n = items.len();
        let what = if n == 1 { String::new() } else { lf!(" ({n})", "（{n} 项）") };
        let again = items.clone();
        vec![
            super::MenuItem::new(l("Add to .gitignore", "添加到 .gitignore") + &what, move |app| app.add_to_ignore(items, IgnoreFile::Gitignore, id)),
            super::MenuItem::new(l("Add to .git/info/exclude (This Clone Only)", "添加到 .git/info/exclude（仅本机）") + &what, move |app| {
                app.add_to_ignore(again, IgnoreFile::Exclude, id)
            }),
        ]
    }

    /// What a right-click in the Changes list would ignore: untracked files, and folders under Unversioned Files — the
    /// selection if the row is in it, else the row. A file inside a folder that is ignored too is left to the folder.
    pub fn ignore_targets(&self, row_id: &str, id: ProjectId) -> Vec<(String, bool)> {
        let Some(p) = self.project(id) else { return Vec::new() };
        let ids: Vec<&str> = if p.selected_change_ids.len() > 1 && p.selected_change_ids.contains(row_id) {
            p.selected_change_ids.iter().map(String::as_str).collect()
        } else {
            vec![row_id]
        };
        let untracked: HashSet<String> = p.changes().iter().filter(|c| c.kind == ChangeKind::Untracked).map(ChangeRow::change_id).collect();
        let mut folders: Vec<String> = Vec::new();
        let mut files: Vec<String> = Vec::new();
        for row in ids {
            if untracked.contains(row) {
                files.push(ChangeRow::path_of(row).to_string());
            } else if let Some(folder) = row.strip_prefix("d:unversioned:") {
                folders.push(folder.to_string());
            }
        }
        let inside = |path: &str, folder: &str| path.len() > folder.len() + 1 && path.starts_with(folder) && path.as_bytes()[folder.len()] == b'/';
        let kept: Vec<String> = folders.iter().filter(|f| !folders.iter().any(|o| inside(f, o))).cloned().collect();
        files.retain(|file| !kept.iter().any(|f| inside(file, f)));
        let (mut kept, mut files) = (kept, files);
        kept.sort();
        files.sort();
        kept.into_iter().map(|f| (f, true)).chain(files.into_iter().map(|f| (f, false))).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::project::Project;
    use crate::app::settings::Settings;
    use crate::core::submodule::Obstacle;

    /// Rolling a submodule back (#170) is asked first, with what there is to say; stuck ones are left out, and alone they
    /// are only told about. The same as in the Mac app's `SubmoduleTests`.
    #[test]
    fn the_question_says_what_happens_to_a_submodule() {
        if !crate::core::git::is_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        let git = |at: &str, args: &[&str]| {
            let identity = ["-c", "user.name=Test Author", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"];
            std::fs::create_dir_all(base.join(at)).unwrap();
            let output = crate::core::git::cmd(&base.join(at), identity.iter().chain(args).copied()).run().unwrap();
            String::from_utf8_lossy(&output).trim().to_string()
        };
        git("core", &["init", "-q", "-b", "main"]);
        std::fs::write(base.join("core/core.txt"), "core\n").unwrap();
        git("core", &["add", "-A"]);
        git("core", &["commit", "-q", "-m", "Step"]);
        git("app", &["init", "-q", "-b", "main"]);
        git("app", &["submodule", "add", "-q", "../core", "core"]);
        git("app", &["commit", "-q", "-m", "With the library"]);
        git("app/core", &["checkout", "-q", "--detach"]);
        git("app/core", &["commit", "-q", "--allow-empty", "-m", "On its own"]);
        let own = git("app/core", &["rev-parse", "--short=7", "HEAD"]);
        std::fs::write(base.join("app/note.txt"), "note\n").unwrap();
        git("app", &["add", "-N", "note.txt"]);

        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        app.projects = vec![Project::new(1, base.join("app"))];
        app.next_project_id = 2;
        let listed = crate::core::git::status(&base.join("app"), None).unwrap().changes;
        assert_eq!(listed.iter().map(|c| c.path.as_str()).collect::<Vec<_>>(), ["core", "note.txt"]);
        let mut asked = |files: &[FileChange]| {
            (app.dialog, app.toast) = (None, None);
            app.rollback(files.to_vec(), 1, true);
            for _ in crate::patience() {
                app.tick();
                if app.dialog.is_some() || app.toast.is_some() {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            match (&app.dialog, &app.toast) {
                (Some(dialog), _) => (dialog.message.clone(), dialog.items.len()),
                (None, toast) => (toast.as_ref().map(|t| t.text.clone()).unwrap_or_default(), 0),
            }
        };
        let alone = l(
            "The submodule goes back to the commit recorded in this repository. Ctrl+Z brings it back.",
            "这个子模块会回到当前仓库记录的那次提交，可以用 Ctrl+Z 撤销。",
        );
        let (message, _) = asked(&listed[..1]);
        assert!(message.starts_with(&alone) && message.contains(&own), "its hash too, as no branch has the commit: {message}");
        let (message, items) = asked(&listed);
        assert!(!message.starts_with(&alone) && message.contains(&own) && items == 2, "{message}");

        std::fs::write(base.join("app/core/core.txt"), "mine\n").unwrap();
        let stuck = Obstacle::ChangesInside.message("core");
        let (message, items) = asked(&listed);
        assert!(message.ends_with(&stuck) && items == 1, "{message}");
        assert_eq!(asked(&listed[..1]), (stuck, 0));
    }
}
