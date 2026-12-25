//! Files of one side of a comparison copied over those of the other (#201): in the window that compares two folders, the
//! ones picked in its list; in the one that compares two files, either of them. Whole files, and never without asking.

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::Arc;

use super::change_tree;
use super::dialog::{DialogItem, DialogRequest, DialogStyle};
use super::{App, MenuItem, UndoItem, UndoPart};
use crate::core::diff::{join_repo_path, Side};
use crate::core::folder_comparison::Progress;
use crate::core::git::{ChangeKind, FileChange};
use crate::core::lang::l;
use crate::core::lf;
use crate::core::overwriting::{self, Item, Outcome};
use crate::core::ssh;
use crate::core::util::file_name;
use crate::core::working_tree::{self, recycle};
use crate::icons::Icon;

/// What is to be copied, and over what.
#[derive(Clone, Debug)]
pub struct Plan {
    /// The side that is changed.
    to: Side,
    folder: PathBuf,
    items: Vec<Item>,
    /// It was agreed to that the old files go where there is no Recycle Bin.
    without_bin: bool,
}

impl Plan {
    fn replaced(&self) -> usize {
        self.items.iter().filter(|i| i.replaces).count()
    }

    fn added(&self) -> usize {
        self.items.len() - self.replaced()
    }
}

/// What a menu calls it.
fn item_title(to: Side, replaced: usize, added: usize) -> String {
    let n = replaced + added;
    match (to, replaced > 0, n) {
        (Side::Right, true, 1) => l("Replace Right with Left…", "用左侧覆盖右侧…"),
        (Side::Left, true, 1) => l("Replace Left with Right…", "用右侧覆盖左侧…"),
        (Side::Right, true, _) => lf!("Replace Right with Left ({n} Files)…", "用左侧覆盖右侧（{n} 个文件）…"),
        (Side::Left, true, _) => lf!("Replace Left with Right ({n} Files)…", "用右侧覆盖左侧（{n} 个文件）…"),
        (Side::Right, false, 1) => l("Copy to the Right…", "复制到右侧…"),
        (Side::Left, false, 1) => l("Copy to the Left…", "复制到左侧…"),
        (Side::Right, false, _) => lf!("Copy {n} Files to the Right…", "把 {n} 个文件复制到右侧…"),
        (Side::Left, false, _) => lf!("Copy {n} Files to the Left…", "把 {n} 个文件复制到左侧…"),
    }
}

/// The question, of the file at the only item's `from` and `path`, or of all of them.
fn question(plan: &Plan) -> String {
    let (replaced, added) = (plan.replaced(), plan.added());
    if let [item] = &plan.items[..] {
        let new = item.from.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let old = file_name(&item.path);
        return match (plan.to, item.replaces, new == old) {
            (Side::Right, true, true) => lf!("Replace “{old}” on the right with the one on the left?", "用左侧的“{old}”覆盖右侧的？"),
            (Side::Left, true, true) => lf!("Replace “{old}” on the left with the one on the right?", "用右侧的“{old}”覆盖左侧的？"),
            (Side::Right, true, false) => lf!("Replace “{old}” on the right with “{new}”?", "用左侧的“{new}”覆盖右侧的“{old}”？"),
            (Side::Left, true, false) => lf!("Replace “{old}” on the left with “{new}”?", "用右侧的“{new}”覆盖左侧的“{old}”？"),
            (Side::Right, false, _) => lf!("Copy “{new}” to the right?", "把“{new}”复制到右侧？"),
            (Side::Left, false, _) => lf!("Copy “{new}” to the left?", "把“{new}”复制到左侧？"),
        };
    }
    match (plan.to, replaced) {
        (Side::Right, 0) => lf!("Copy {added} files to the right?", "把 {added} 个文件复制到右侧？"),
        (Side::Left, 0) => lf!("Copy {added} files to the left?", "把 {added} 个文件复制到左侧？"),
        (Side::Right, 1) => l("Replace a file on the right with the one on the left?", "用左侧的文件覆盖右侧的 1 个文件？"),
        (Side::Left, 1) => l("Replace a file on the left with the one on the right?", "用右侧的文件覆盖左侧的 1 个文件？"),
        (Side::Right, n) => lf!("Replace {n} files on the right with those on the left?", "用左侧的文件覆盖右侧的 {n} 个文件？"),
        (Side::Left, n) => lf!("Replace {n} files on the left with those on the right?", "用右侧的文件覆盖左侧的 {n} 个文件？"),
    }
}

/// What was done, for the toast and for undoing it; `name` when it was one file.
fn summary(to: Side, replaced: usize, added: usize, name: &str) -> String {
    match (to, replaced, added) {
        (Side::Right, 1, 0) => lf!("Replaced {name} on the right", "已覆盖右侧的 {name}"),
        (Side::Left, 1, 0) => lf!("Replaced {name} on the left", "已覆盖左侧的 {name}"),
        (Side::Right, n, 0) => lf!("Replaced {n} files on the right", "已覆盖右侧的 {n} 个文件"),
        (Side::Left, n, 0) => lf!("Replaced {n} files on the left", "已覆盖左侧的 {n} 个文件"),
        (Side::Right, 0, 1) => lf!("Copied {name} to the right", "已把 {name} 复制到右侧"),
        (Side::Left, 0, 1) => lf!("Copied {name} to the left", "已把 {name} 复制到左侧"),
        (Side::Right, 0, n) => lf!("Copied {n} files to the right", "已把 {n} 个文件复制到右侧"),
        (Side::Left, 0, n) => lf!("Copied {n} files to the left", "已把 {n} 个文件复制到左侧"),
        (Side::Right, r, a) => lf!("On the right, {r} replaced and {a} new", "右侧覆盖了 {r} 个文件，新增了 {a} 个"),
        (Side::Left, r, a) => lf!("On the left, {r} replaced and {a} new", "左侧覆盖了 {r} 个文件，新增了 {a} 个"),
    }
}

impl App {
    /// The menu's ways to copy these files of the folders compared, from either side to the other.
    pub fn overwrite_items(&self, files: &[FileChange]) -> Vec<MenuItem> {
        let mut items = Vec::new();
        for to in [Side::Right, Side::Left] {
            let Some(plan) = self.plan_for_folders(files, to) else { continue };
            let title = item_title(to, plan.replaced(), plan.added());
            items.push(MenuItem::new(title, move |app| app.ask_to_overwrite(plan, None)).disabled(self.is_applying_edit));
        }
        items
    }

    /// Those of `files` that the other side has, to be copied to `to`; None when it has none of them.
    fn plan_for_folders(&self, files: &[FileChange], to: Side) -> Option<Plan> {
        let folders = self.folders.as_ref()?;
        let (only_there, from) = match to {
            Side::Right => (ChangeKind::Added, folders.left.as_ref()?),
            Side::Left => (ChangeKind::Deleted, folders.right.as_ref()?),
        };
        let folder = folders.folder(to)?.clone();
        let items: Vec<Item> = files
            .iter()
            .filter(|f| f.kind != only_there)
            .map(|f| Item { from: join_repo_path(from, &f.path), path: f.path.clone(), replaces: f.kind == ChangeKind::Modified })
            .collect();
        (!items.is_empty()).then_some(Plan { to, folder, items, without_bin: false })
    }

    /// Whether the file on that side can be replaced with the other: two files, the one replaced on this computer.
    pub fn can_overwrite_file(&self, to: Side) -> bool {
        !self.is_applying_edit && self.viewer.compared_files().is_some_and(|files| !ssh::is_remote(&files[to as usize].0))
    }

    /// The same of the window that compares two files.
    pub fn overwrite_file_items(&self) -> Vec<MenuItem> {
        let Some(files) = self.viewer.compared_files() else { return Vec::new() };
        let sides = [Side::Right, Side::Left].into_iter().filter(|&to| !ssh::is_remote(&files[to as usize].0));
        sides.map(|to| MenuItem::new(item_title(to, 1, 0), move |app| app.ask_to_overwrite_file(to)).disabled(self.is_applying_edit)).collect()
    }

    pub fn ask_to_overwrite_file(&mut self, to: Side) {
        if !self.can_overwrite_file(to) {
            return;
        }
        let Some([left, right]) = self.viewer.compared_files() else { return };
        let ((from, was_typed_in), (file, _)) = if to == Side::Right { (left, right) } else { (right, left) };
        // What a link leads to is on screen, and is what is copied and replaced.
        let [from, file] = [from, file].map(|path| overwriting::where_it_leads(&path));
        let (Some(folder), Some(name)) = (file.parent(), file.file_name()) else { return };
        let item = Item { from, path: name.to_string_lossy().into_owned(), replaces: true };
        let plan = Plan { to, folder: folder.to_path_buf(), items: vec![item], without_bin: false };
        let note = was_typed_in.then(|| match to {
            Side::Right => l("What was typed on the left is not saved: the file on disk is copied.", "在左侧改动的内容没有保存，复制的是磁盘上的文件。"),
            Side::Left => l("What was typed on the right is not saved: the file on disk is copied.", "在右侧改动的内容没有保存，复制的是磁盘上的文件。"),
        });
        self.ask_to_overwrite(plan, note);
    }

    /// Always asked, with the folder that is changed and the files.
    fn ask_to_overwrite(&mut self, mut plan: Plan, note: Option<String>) {
        let (replaced, added) = (plan.replaced(), plan.added());
        let folder = ssh::display(&plan.folder);
        let mut message = vec![lf!("This changes {folder}", "会改动 {folder}")];
        if replaced > 0 && added == 1 {
            message.push(l("One of the files is not there yet, and is added.", "其中 1 个文件那边没有，会新建。"));
        } else if replaced > 0 && added > 0 {
            message.push(lf!("{added} of the files are not there yet, and are added.", "其中 {added} 个文件那边没有，会新建。"));
        }
        message.extend(note);
        if replaced > 0 {
            plan.without_bin = recycle::is_missing(&plan.folder);
            message.push(if plan.without_bin && replaced == 1 {
                l(
                    "There is no Recycle Bin on that drive: the old file can only be brought back with Ctrl+Z, until this window is closed.",
                    "那个磁盘没有回收站：旧文件只能在关闭这个窗口之前用 Ctrl+Z 找回。",
                )
            } else if plan.without_bin {
                l(
                    "There is no Recycle Bin on that drive: the old files can only be brought back with Ctrl+Z, until this window is closed.",
                    "那个磁盘没有回收站：旧文件只能在关闭这个窗口之前用 Ctrl+Z 找回。",
                )
            } else if replaced == 1 {
                l("The old file goes to the Recycle Bin. Ctrl+Z brings it back.", "旧文件会移到回收站，也可以用 Ctrl+Z 撤销。")
            } else {
                l("The old files go to the Recycle Bin. Ctrl+Z brings them back.", "旧文件会移到回收站，也可以用 Ctrl+Z 撤销。")
            });
        }
        let changes: Vec<FileChange> =
            plan.items.iter().map(|i| FileChange::new(i.path.clone(), None, if i.replaces { ChangeKind::Modified } else { ChangeKind::Added })).collect();
        let icon = if plan.to == Side::Right { Icon::ArrowRight } else { Icon::ArrowLeft };
        let (style, confirm) = if replaced > 0 { (DialogStyle::Destructive, l("Replace", "覆盖")) } else { (DialogStyle::Info, l("Copy", "复制")) };
        let title = question(&plan);
        let mut request = DialogRequest::new(style, icon, title, confirm).message(message.join("\n")).confirm(move |app| app.overwrite_files(plan));
        if self.folders.is_some() {
            request = request.with_files(&changes, 8);
        }
        self.ask(request);
    }

    fn overwrite_files(&mut self, plan: Plan) {
        if self.is_applying_edit {
            return;
        }
        let progress = Arc::new(Progress::default());
        self.is_applying_edit = true;
        self.overwriting = Some(progress.clone());
        let (moved, work) = (super::folder_comparison::now_and_then(self.jobs.waker()), plan.clone());
        self.jobs.spawn(
            move || overwriting::overwrite(&work.items, &work.folder, work.without_bin, &progress, moved),
            move |app: &mut App, done| app.overwritten(plan, done),
        );
    }

    /// Ends it after the file it is at.
    pub fn stop_overwriting(&mut self) {
        if let Some(progress) = &self.overwriting {
            progress.stopped.store(true, std::sync::atomic::Ordering::Relaxed);
        }
    }

    fn overwritten(&mut self, plan: Plan, done: working_tree::Result<Outcome>) {
        self.is_applying_edit = false;
        self.overwriting = None;
        let outcome = match done {
            Ok(outcome) => outcome,
            Err(e) => return self.show_failure_text(l("Nothing was copied", "没有复制"), e.message),
        };
        let paths: HashSet<String> = outcome.record.entries.iter().map(|e| e.path.clone()).collect();
        if paths.is_empty() {
            outcome.record.discard();
        } else {
            let name = paths.iter().next().map(|p| file_name(p).to_string()).unwrap_or_default();
            let summary = summary(plan.to, outcome.replaced, outcome.added, &name);
            self.push_undo(UndoItem { parts: vec![UndoPart { record: outcome.record, project: 0 }], summary });
            self.show_undo_toast();
            if self.folders.is_some() {
                self.take_out_of_folders(&paths, &plan);
            } else {
                self.read_overwritten(&plan);
            }
        }
        let (without_bin, refused): (Vec<_>, Vec<_>) = outcome.refused.into_iter().partition(|r| r.has_no_bin);
        let again = without_bin.first().map(|first| {
            let paths: HashSet<&str> = without_bin.iter().map(|r| r.path.as_str()).collect();
            let items = plan.items.iter().filter(|i| paths.contains(i.path.as_str())).cloned().collect();
            (Plan { items, without_bin: true, ..plan.clone() }, first.reason.clone())
        });
        if !refused.is_empty() {
            let n = refused.len();
            let title = match &refused[..] {
                [one] => {
                    let name = file_name(&one.path);
                    lf!("“{name}” was not copied", "“{name}”没有复制")
                }
                _ => lf!("{n} files were not copied", "{n} 个文件没有复制"),
            };
            let mut request = DialogRequest::new(DialogStyle::Caution, Icon::Warning, title, l("OK", "好")).notice();
            if refused.iter().all(|r| r.reason == refused[0].reason) {
                request.message = refused[0].reason.clone();
                let changes: Vec<FileChange> = refused.iter().map(|r| FileChange::new(r.path.clone(), None, ChangeKind::Modified)).collect();
                (request.items, request.hidden_count) = super::dialog::files(&changes, 8);
                request.items.iter_mut().for_each(|i| (i.kind, i.is_file) = (None, true));
            } else {
                let item = |r: &overwriting::Refused| DialogItem { title: r.path.clone(), detail: r.reason.clone(), icon: Some(Icon::DocumentText), ..Default::default() };
                request.items = refused.iter().take(8).map(item).collect();
                request.hidden_count = n.saturating_sub(8);
                request.width = Some(620.0);
            }
            self.ask(match again {
                Some((plan, reason)) => request.confirm(move |app| app.ask_to_go_without_bin(plan, reason)),
                None => request,
            });
        } else if let Some((plan, reason)) = again {
            self.ask_to_go_without_bin(plan, reason);
        } else if outcome.not_in_bin > 0 && !plan.without_bin {
            let n = outcome.not_in_bin;
            let title = if n == 1 {
                l("The old file is not in the Recycle Bin", "旧文件没有进回收站")
            } else {
                lf!("{n} old files are not in the Recycle Bin", "{n} 个旧文件没有进回收站")
            };
            let mut request = DialogRequest::new(DialogStyle::Caution, Icon::Warning, title, l("OK", "好")).notice().message(l(
                "That drive deletes files at once. DiffCode has kept them, and can undo this until the window is closed.",
                "那个磁盘会直接删除文件。旧文件暂时留在 DiffCode 里，关闭这个窗口之前都可以撤销。",
            ));
            request.alternate_title = Some(l("Undo", "撤销"));
            request.on_alternate = Some(Box::new(|app| app.undo_edit()));
            self.ask(request);
        }
    }

    /// Files the Recycle Bin did not take were left as they are, until this is agreed to.
    fn ask_to_go_without_bin(&mut self, plan: Plan, reason: String) {
        let n = plan.items.len();
        let title = match &plan.items[..] {
            [item] => {
                let name = file_name(&item.path);
                lf!("“{name}” could not be moved to the Recycle Bin", "“{name}”无法移到回收站")
            }
            _ => lf!("{n} files could not be moved to the Recycle Bin", "{n} 个文件无法移到回收站"),
        };
        let changes: Vec<FileChange> = plan.items.iter().map(|i| FileChange::new(i.path.clone(), None, ChangeKind::Modified)).collect();
        let message = if n == 1 {
            l(
                "It was left as it is. Replaced anyway, the old file can only be brought back with Ctrl+Z, until this window is closed.",
                "所以没有覆盖。仍然覆盖的话，旧文件只能在关闭这个窗口之前用 Ctrl+Z 找回。",
            )
        } else {
            l(
                "They were left as they are. Replaced anyway, the old files can only be brought back with Ctrl+Z, until this window is closed.",
                "所以没有覆盖。仍然覆盖的话，旧文件只能在关闭这个窗口之前用 Ctrl+Z 找回。",
            )
        };
        let mut request = DialogRequest::new(DialogStyle::Destructive, Icon::Warning, title, l("Replace Anyway", "仍然覆盖"))
            .message(message)
            .with_files(&changes, 8)
            .confirm(move |app| app.overwrite_files(plan));
        request.output = Some(reason);
        self.ask(request);
    }

    /// The file that was replaced, as it is now. Typed over, Ctrl+Z there brings the typing back. It need not be on that
    /// side any more, or in the window.
    fn read_overwritten(&mut self, plan: &Plan) {
        let replaced = join_repo_path(&plan.folder, &plan.items[0].path);
        let typed_over = self.viewer.compared_files().and_then(|files| {
            let is_it = |side: &Side| files[*side as usize].1 && overwriting::where_it_leads(&files[*side as usize].0) == replaced;
            [Side::Left, Side::Right].into_iter().find(is_it).map(|side| (side, files[side as usize].0.clone()))
        });
        match typed_over {
            Some(file) => self.read_texts(vec![file]),
            None => self.read_written_texts(),
        }
    }

    /// Copied files are the same on both sides now, and leave the list. Of other folders by now, or the two swapped, it is
    /// not known what is.
    fn take_out_of_folders(&mut self, paths: &HashSet<String>, plan: &Plan) {
        let flat = self.settings.flat_list;
        let Some(folders) = self.folders.as_mut() else { return };
        let from = folders.folder(if plan.to == Side::Right { Side::Left } else { Side::Right });
        let same_from = from.is_some_and(|from| join_repo_path(from, &plan.items[0].path) == plan.items[0].from);
        if folders.comparing.is_some() || folders.folder(plan.to) != Some(&plan.folder) || !same_from {
            return self.compare_folders();
        }
        folders.take_out(paths, flat);
        if let Some(change) = folders.selected_change().cloned() {
            for id in change_tree::ancestors(&change.path, &folders.collapsed) {
                folders.collapsed.remove(&id);
            }
        }
        self.folder_selection_changed();
    }

    /// Something was undone in a window that compares: what it shows is no longer so.
    pub(super) fn compare_again(&mut self) {
        if self.folders.is_some() {
            self.compare_folders();
        } else {
            self.read_written_texts();
        }
    }

    /// Whether Ctrl+Z brings back the file that was replaced rather than what was typed before: nothing was typed since.
    pub(super) fn undoes_overwriting(&self) -> bool {
        self.compares_texts() && !self.undo_stack.is_empty() && self.viewer.compared_files().is_some_and(|files| files.iter().all(|f| !f.1))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::settings::Settings;
    use crate::app::PlatformRequest;
    use std::path::Path;

    fn write(root: &Path, files: &[(&str, &str)]) {
        for (path, text) in files {
            let file = join_repo_path(root, path);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(file, text).unwrap();
        }
    }

    fn read(root: &Path, path: &str) -> Option<String> {
        std::fs::read_to_string(join_repo_path(root, path)).ok()
    }

    fn settle(app: &mut App, done: impl Fn(&App) -> bool) {
        for _ in crate::patience() {
            app.tick();
            if done(app) {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        panic!("it never came to that");
    }

    fn window(dir: &Path) -> App {
        App::new(Settings::load(&dir.join("settings.ini")))
    }

    /// Two folders, and the window that has compared them.
    fn compared() -> (tempfile::TempDir, PathBuf, PathBuf, App) {
        let dir = tempfile::tempdir().unwrap();
        let (left, right) = (dir.path().join("left"), dir.path().join("right"));
        write(&left, &[("same.txt", "="), ("src/a.txt", "left a\n"), ("src/b.txt", "left b\n"), ("src/new.txt", "only left\n")]);
        write(&right, &[("same.txt", "="), ("src/a.txt", "right a\n"), ("src/b.txt", "right b\n"), ("other.txt", "only right\n")]);
        let mut app = window(dir.path());
        app.open_folder_comparison(vec![left.clone(), right.clone()]);
        app.compare_folders();
        settle(&mut app, |a| !busy(a));
        (dir, left, right, app)
    }

    fn busy(app: &App) -> bool {
        app.is_applying_edit || app.folders.as_ref().is_some_and(|f| f.comparing.is_some() || f.outcome.is_none())
    }

    fn pick(app: &mut App, rows: &[&str]) {
        app.folders.as_mut().unwrap().picked = rows.iter().map(|r| r.to_string()).collect();
    }

    fn titles(app: &App, row: &str) -> Vec<String> {
        app.overwrite_items(&app.folders.as_ref().unwrap().files_under(row)).into_iter().map(|i| i.title).collect()
    }

    /// Picks the entry named so of the menu for a row.
    fn choose(app: &mut App, row: &str, title: &str) {
        let files = app.folders.as_ref().unwrap().files_under(row);
        let item = app.overwrite_items(&files).into_iter().find(|i| i.title == title).unwrap();
        item.action.unwrap()(app);
    }

    fn listed(app: &App) -> Vec<&str> {
        app.folders.as_ref().unwrap().changes().iter().map(|c| c.path.as_str()).collect()
    }

    fn question(app: &App) -> (&str, &str) {
        let dialog = app.dialog.as_ref().unwrap();
        (dialog.title.as_str(), dialog.confirm_title.as_str())
    }

    #[test]
    fn a_menu_is_for_the_files_under_the_rows_picked() {
        let (_dir, _, _, mut app) = compared();
        assert_eq!(titles(&app, "f:src/a.txt"), ["Replace Right with Left…", "Replace Left with Right…"]);
        assert_eq!(titles(&app, "f:src/new.txt"), ["Copy to the Right…"]);
        assert_eq!(titles(&app, "f:other.txt"), ["Copy to the Left…"]);
        assert_eq!(titles(&app, "g:differ"), ["Replace Right with Left (2 Files)…", "Replace Left with Right (2 Files)…"]);
        assert_eq!(titles(&app, "d:left:src"), ["Copy to the Right…"], "a folder has the files of its own group");
        pick(&mut app, &["f:src/a.txt", "f:src/new.txt", "f:other.txt"]);
        assert_eq!(titles(&app, "f:src/new.txt"), ["Replace Right with Left (2 Files)…", "Replace Left with Right (2 Files)…"]);
        assert_eq!(titles(&app, "f:src/b.txt"), ["Replace Right with Left…", "Replace Left with Right…"], "a row that is not picked is for itself");
        app.folders.as_mut().unwrap().filter.set_text("a.t");
        assert_eq!(titles(&app, "f:src/new.txt"), ["Replace Right with Left…", "Replace Left with Right…"], "what the filter hides is not in it");
    }

    #[test]
    fn files_go_over_once_agreed_to_and_come_back() {
        let (_dir, left, right, mut app) = compared();
        app.folders.as_mut().unwrap().select(Some("f:src/a.txt".into()));
        pick(&mut app, &["f:src/a.txt", "f:src/new.txt", "f:other.txt"]);
        choose(&mut app, "f:src/a.txt", "Replace Right with Left (2 Files)…");
        assert_eq!(question(&app), ("Replace a file on the right with the one on the left?", "Replace"));
        let dialog = app.dialog.as_ref().unwrap();
        assert_eq!(dialog.style, DialogStyle::Destructive);
        assert!(dialog.message.contains(&*right.to_string_lossy()) && dialog.message.contains("One of the files") && dialog.message.contains("Recycle Bin"));
        let kinds: Vec<_> = dialog.items.iter().map(|i| (i.title.as_str(), i.kind)).collect();
        assert_eq!(kinds, [("a.txt", Some(ChangeKind::Modified)), ("new.txt", Some(ChangeKind::Added))]);
        app.answer_dialog(false);
        assert!(!app.is_applying_edit && read(&right, "src/a.txt").unwrap() == "right a\n" && read(&right, "src/new.txt").is_none(), "nothing before that");

        choose(&mut app, "f:src/a.txt", "Replace Right with Left (2 Files)…");
        app.answer_dialog(true);
        assert!(app.overwriting.is_some() && titles(&app, "f:src/b.txt").len() == 2);
        assert!(app.overwrite_items(&app.folders.as_ref().unwrap().files_under("f:src/b.txt")).iter().all(|i| !i.enabled), "one at a time");
        settle(&mut app, |a| !busy(a));
        assert_eq!((read(&right, "src/a.txt").unwrap().as_str(), read(&right, "src/new.txt").unwrap().as_str()), ("left a\n", "only left\n"));
        assert_eq!(read(&left, "other.txt"), None);
        assert_eq!(listed(&app), ["other.txt", "src/b.txt"]);
        let folders = app.folders.as_ref().unwrap();
        assert_eq!((folders.outcome.as_ref().unwrap().same, folders.selected.as_deref(), folders.picked.len()), (3, Some("f:other.txt"), 1));
        assert_eq!(app.viewer.request.as_ref().unwrap().path, "other.txt", "the next one is on screen");
        let toast = app.toast.as_ref().unwrap();
        assert_eq!((toast.text.as_str(), toast.action.is_some()), ("On the right, 1 replaced and 1 new", true));

        app.undo_in_context();
        settle(&mut app, |a| !busy(a));
        assert_eq!((read(&right, "src/a.txt").unwrap().as_str(), read(&right, "src/new.txt")), ("right a\n", None));
        assert_eq!(listed(&app), ["other.txt", "src/a.txt", "src/b.txt", "src/new.txt"]);
    }

    /// Other folders are compared by the time the files are copied.
    #[test]
    fn a_list_of_other_folders_stays_whole() {
        let (dir, left, right, mut app) = compared();
        let third = dir.path().join("third");
        write(&third, &[("src/a.txt", "third a\n")]);
        let plan = app.plan_for_folders(&app.folders.as_ref().unwrap().files_under("f:src/a.txt"), Side::Right).unwrap();
        app.set_compared_folder(third, Side::Right);
        settle(&mut app, |a| !busy(a));
        let record = working_tree::Record { entries: vec![working_tree::Entry { path: "src/a.txt".into(), backup: None, after: None }], ..working_tree::Record::new(&right) };
        app.overwritten(plan, Ok(Outcome { record, replaced: 1, ..Default::default() }));
        settle(&mut app, |a| !busy(a));
        assert!(listed(&app).contains(&"src/a.txt") && read(&left, "src/a.txt").is_some());
    }

    #[test]
    fn new_files_alone_are_copied_without_a_word_of_replacing() {
        let (_dir, left, _, mut app) = compared();
        choose(&mut app, "g:right", "Copy to the Left…");
        assert_eq!(question(&app), ("Copy “other.txt” to the left?", "Copy"));
        let dialog = app.dialog.as_ref().unwrap();
        assert!(dialog.style == DialogStyle::Info && !dialog.message.contains("Recycle Bin"));
        app.answer_dialog(true);
        settle(&mut app, |a| !busy(a));
        assert_eq!(read(&left, "other.txt").unwrap(), "only right\n");
        assert_eq!(app.toast.as_ref().unwrap().text, "Copied other.txt to the left");
    }

    #[test]
    fn what_could_not_be_copied_is_named() {
        let (_dir, left, right, mut app) = compared();
        choose(&mut app, "g:differ", "Replace Right with Left (2 Files)…");
        assert_eq!(question(&app).0, "Replace 2 files on the right with those on the left?");
        std::fs::remove_file(left.join("src/a.txt")).unwrap();
        app.answer_dialog(true);
        settle(&mut app, |a| !busy(a));
        assert_eq!(question(&app), ("“a.txt” was not copied", "OK"));
        assert_eq!(app.dialog.as_ref().unwrap().message, "The file to copy is no longer there.");
        assert_eq!((read(&right, "src/a.txt").unwrap().as_str(), read(&right, "src/b.txt").unwrap().as_str()), ("right a\n", "left b\n"));
        assert_eq!(listed(&app), ["other.txt", "src/a.txt", "src/new.txt"], "it stays in the list");
        assert_eq!(app.toast.as_ref().unwrap().text, "Replaced b.txt on the right");
    }

    #[test]
    fn without_the_recycle_bin_it_is_asked_again() {
        let (_dir, _, right, mut app) = compared();
        let files = app.folders.as_ref().unwrap().files_under("f:src/a.txt");
        let plan = app.plan_for_folders(&files, Side::Right).unwrap();
        let refused = overwriting::Refused { path: "src/a.txt".into(), reason: "in use by another process".into(), has_no_bin: true };
        app.overwritten(plan.clone(), Ok(Outcome { refused: vec![refused], ..Default::default() }));
        assert_eq!(question(&app), ("“a.txt” could not be moved to the Recycle Bin", "Replace Anyway"));
        assert_eq!(app.dialog.as_ref().unwrap().output.as_deref(), Some("in use by another process"));
        app.answer_dialog(true);
        settle(&mut app, |a| !busy(a));
        assert_eq!(read(&right, "src/a.txt").unwrap(), "left a\n");

        // The drive took it and deleted it at once: said where it cannot be missed.
        app.overwritten(plan, Ok(Outcome { replaced: 1, not_in_bin: 1, ..Default::default() }));
        assert_eq!(question(&app), ("The old file is not in the Recycle Bin", "OK"));
        app.answer_dialog_alternate();
        settle(&mut app, |a| !busy(a));
        assert_eq!(read(&right, "src/a.txt").unwrap(), "right a\n", "and can be undone from there");
    }

    #[test]
    fn the_window_closes_once_the_files_are_copied() {
        let (_dir, _, right, mut app) = compared();
        choose(&mut app, "g:differ", "Replace Right with Left (2 Files)…");
        app.answer_dialog(true);
        assert!(!app.quit_requested(), "not in the middle of it");
        settle(&mut app, |a| a.requests.iter().any(|r| matches!(r, PlatformRequest::Quit)));
        assert!(app.quit_requested() && read(&right, "src/b.txt").unwrap() == "left b\n");
    }

    fn text(app: &App, side: Side) -> String {
        app.viewer.document().unwrap().buffer(side).lines().join("\n")
    }

    #[test]
    fn of_two_files_either_can_be_replaced() {
        let dir = tempfile::tempdir().unwrap();
        write(dir.path(), &[("old.txt", "one\ntwo\n"), ("new.txt", "one\n2\n")]);
        let mut app = window(dir.path());
        app.open_text_comparison(vec![dir.path().join("old.txt"), dir.path().join("new.txt")]);
        settle(&mut app, |a| a.viewer.focused_hunk() == Some(0));
        assert!(!app.undoes_overwriting());
        let titles: Vec<String> = app.text_context_menu().into_iter().map(|i| i.title).collect();
        assert_eq!(titles[titles.len() - 2..], ["Replace Right with Left…", "Replace Left with Right…"]);
        app.ask_to_overwrite_file(Side::Right);
        assert_eq!(question(&app), ("Replace “new.txt” on the right with “old.txt”?", "Replace"));
        app.answer_dialog(true);
        settle(&mut app, |a| text(a, Side::Right) == "one\ntwo\n");
        assert_eq!((read(dir.path(), "new.txt").unwrap().as_str(), read(dir.path(), "old.txt").unwrap().as_str()), ("one\ntwo\n", "one\ntwo\n"));
        assert_eq!(app.toast.as_ref().unwrap().text, "Replaced new.txt on the right");
        assert!(app.undoes_overwriting(), "that comes before undoing in the text");
        app.undo_in_context();
        settle(&mut app, |a| text(a, Side::Right) == "one\n2\n");
        assert_eq!(read(dir.path(), "new.txt").unwrap(), "one\n2\n");
        assert!(!app.undoes_overwriting());
    }

    #[test]
    fn typing_over_a_file_is_not_what_is_copied() {
        let dir = tempfile::tempdir().unwrap();
        write(dir.path(), &[("a/x.txt", "one\n"), ("b/x.txt", "two\n")]);
        let mut app = window(dir.path());
        app.open_text_comparison(vec![dir.path().join("a/x.txt"), dir.path().join("b/x.txt")]);
        settle(&mut app, |a| a.viewer.focused_hunk() == Some(0));
        for side in [Side::Left, Side::Right] {
            app.viewer.canvas.replace_side(side, "typed\n");
            app.viewer.texts_edited();
        }
        app.ask_to_overwrite_file(Side::Left);
        assert_eq!(question(&app).0, "Replace “x.txt” on the left with the one on the right?");
        assert!(app.dialog.as_ref().unwrap().message.contains("typed on the right is not saved"));
        app.answer_dialog(true);
        settle(&mut app, |a| text(a, Side::Left) == "two\n");
        assert_eq!((read(dir.path(), "a/x.txt").unwrap().as_str(), text(&app, Side::Right).as_str()), ("two\n", "typed\n"));
        assert!(!app.undoes_overwriting(), "Ctrl+Z is for what was typed");
        app.viewer.canvas.take_side(Side::Left);
        app.viewer.canvas.undo();
        assert_eq!(text(&app, Side::Left), "typed\n");
    }

    #[cfg(unix)]
    #[test]
    fn a_servers_file_replaces_one_here_but_is_not_replaced() {
        let dir = tempfile::tempdir().unwrap();
        crate::app::ssh_projects::stand_in();
        write(dir.path(), &[("here.yml", "a: 1\n"), ("there.yml", "a: 2\n")]);
        let there = PathBuf::from(format!("ssh://me@stand-in-replaced{}", dir.path().join("there.yml").display()));
        let mut app = window(dir.path());
        app.open_text_comparison(vec![dir.path().join("here.yml"), there]);
        settle(&mut app, |a| a.viewer.focused_hunk() == Some(0));
        assert!(app.can_overwrite_file(Side::Left) && !app.can_overwrite_file(Side::Right));
        assert_eq!(app.overwrite_file_items().len(), 1);
        app.ask_to_overwrite_file(Side::Right);
        assert!(app.dialog.is_none());
        app.ask_to_overwrite_file(Side::Left);
        app.answer_dialog(true);
        settle(&mut app, |a| text(a, Side::Left) == "a: 2\n");
        assert_eq!(read(dir.path(), "here.yml").unwrap(), "a: 2\n");
    }
}
