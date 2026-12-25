//! Compare Folders (#146): two folders picked or dropped in, what differs between them in a list, and the file picked
//! there as any comparison shows, in a window of its own. Neither is changed, but by copying files from one to the other
//! (#201, `overwriting`). The window is DiffCode started again, as a folder's window is (#27), with no project in it.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use super::change_tree::{self, ChangeRow};
use super::listing::Versioned;
use super::{ids, App, ClipboardCommand, MenuItem, PlatformRequest};
use crate::core::diff::{join_repo_path, DiffRequest, Side, Source};
use crate::core::folder_comparison::{self, Options, Outcome, Progress};
use crate::core::git::{self, ChangeKind, FileChange};
use crate::core::lang::l;
use crate::core::lf;
use crate::geom::{Point, Rect};
use crate::platform::Waker;
use crate::text_field::TextField;

/// Starts DiffCode as such a window; the two folders may follow.
pub const ARGUMENT: &str = "--compare-folders";

/// The commands that do something in the window, beside those of the one comparing two texts.
pub const COMMANDS: [&str; 4] = ["git.refresh", "view.unified", "nav.nextFile", "nav.prevFile"];

/// What the window shows: the folders, what differs, and where the list stands.
#[derive(Default)]
pub struct Folders {
    pub left: Option<PathBuf>,
    pub right: Option<PathBuf>,
    /// None until the two have been compared.
    pub outcome: Versioned<Option<Outcome>>,
    /// The comparison under way.
    pub comparing: Option<Arc<Progress>>,
    /// What git leaves out is compared too.
    pub includes_ignored: bool,
    pub collapsed: HashSet<String>,
    pub filter: TextField,
    pub selected: Option<String>,
    /// Every row picked, for what is done with several files at once.
    pub picked: HashSet<String>,
    pub list_width: Option<f32>,
}

impl Folders {
    pub fn folder(&self, side: Side) -> Option<&PathBuf> {
        match side {
            Side::Left => self.left.as_ref(),
            Side::Right => self.right.as_ref(),
        }
    }

    pub fn changes(&self) -> &[FileChange] {
        self.outcome.as_ref().map_or(&[], |o| &o.changes)
    }

    pub fn selected_change(&self) -> Option<&FileChange> {
        let path = ChangeRow::path_of(self.selected.as_deref().filter(|id| id.starts_with("f:"))?);
        self.changes().iter().find(|c| c.path == path)
    }

    /// Picks one row, and no other.
    pub fn select(&mut self, id: Option<String>) {
        self.picked = id.iter().cloned().collect();
        self.selected = id;
    }

    /// The files that what is done with a row is for: those under it, or under every row picked when it is one of them.
    pub fn files_under(&self, row: &str) -> Vec<FileChange> {
        let one = HashSet::from([row.to_string()]);
        change_tree::side_files_for(if self.picked.contains(row) { &self.picked } else { &one }, self.changes(), &self.filter.text)
    }

    /// Takes files out that are the same on both sides now. The one picked makes way for the next.
    pub fn take_out(&mut self, paths: &HashSet<String>, flat: bool) {
        let goes = |file: &FileChange| paths.contains(&file.path);
        if self.selected_change().is_none_or(goes) {
            let files = self.files(flat);
            let last = files.iter().rposition(goes).unwrap_or(0);
            let next = files[last..].iter().find(|f| !goes(f)).or_else(|| files[..last].iter().rev().find(|f| !goes(f)));
            self.select(next.map(ChangeRow::change_id));
        }
        if let Some(outcome) = self.outcome.as_mut() {
            let before = outcome.changes.len();
            outcome.changes.retain(|c| !goes(c));
            outcome.same += before - outcome.changes.len();
        }
    }

    /// The files of the list in its order, those folded away too.
    fn files(&self, flat: bool) -> Vec<FileChange> {
        change_tree::side_rows(self.changes(), flat, &HashSet::new(), &self.filter.text).into_iter().filter_map(|r| r.file().cloned()).collect()
    }
}

impl Drop for Folders {
    fn drop(&mut self) {
        if let Some(progress) = &self.comparing {
            progress.stopped.store(true, Ordering::Relaxed);
        }
    }
}

/// The side a folder dropped at that place is for: the half of the window it is over.
pub fn side_at(window: Rect, at: Point) -> Side {
    if at.x < window.center().x {
        Side::Left
    } else {
        Side::Right
    }
}

/// Draws the window again a few times a second while work goes on elsewhere, however often it is called.
pub(super) fn now_and_then(waker: Option<Waker>) -> impl Fn() + Send + Sync {
    let (start, shown) = (std::time::Instant::now(), AtomicU64::new(0));
    move || {
        let now = start.elapsed().as_millis() as u64 / 200;
        if shown.swap(now, Ordering::Relaxed) != now {
            if let Some(wake) = &waker {
                wake();
            }
        }
    }
}

/// What is not in the list: how much is the same, and what was left out.
pub fn summary(outcome: &Outcome) -> String {
    let (same, ignored, unreadable, listed) = (outcome.same, outcome.ignored, outcome.unreadable.len(), outcome.changes.len());
    let mut parts = vec![if same == 1 { l("1 file is the same", "1 个文件相同") } else { lf!("{same} files are the same", "{same} 个文件相同") }];
    if ignored > 0 {
        parts.push(lf!("{ignored} ignored by git, not compared", "{ignored} 项被 Git 忽略，没有比较"));
    }
    if unreadable > 0 {
        parts.push(lf!("{unreadable} could not be read", "{unreadable} 项无法读取"));
    }
    if outcome.is_cut {
        parts.push(lf!("only the first {listed} differences are listed", "差异太多，只列出前 {listed} 个"));
    }
    parts.join(" · ")
}

impl App {
    /// File > Compare Folders: two folders compared, in a new window.
    pub fn present_folder_comparison(&mut self) {
        self.requests.push(PlatformRequest::NewFolderComparison(Vec::new()));
    }

    /// Two folders chosen already, as in the file tree (#174), compared in a new window.
    pub fn compare_two_folders(&mut self, left: PathBuf, right: PathBuf) {
        self.requests.push(PlatformRequest::NewFolderComparison(vec![left, right]));
    }

    /// Makes this window one that compares two folders, those named if any were. It has no projects, and leaves the
    /// project list, the main window's place and update checks to the main window.
    pub fn open_folder_comparison(&mut self, named: Vec<PathBuf>) {
        self.settings.single_repository = true;
        let (mut named, mut folders) = (named.into_iter(), Folders::default());
        folders.left = named.next();
        folders.right = named.next();
        self.folders = Some(folders);
    }

    pub(super) fn start_folder_comparison(&mut self) {
        self.git_missing = !git::is_available();
        self.compare_folders();
    }

    pub fn choose_compared_folder(&mut self, side: Side) {
        let Some(folders) = &self.folders else { return };
        let title = match side {
            Side::Left => l("Choose the Folder on the Left", "选择左侧的文件夹"),
            Side::Right => l("Choose the Folder on the Right", "选择右侧的文件夹"),
        };
        let other = if side == Side::Left { Side::Right } else { Side::Left };
        let start = folders.folder(side).cloned().or_else(|| folders.folder(other).and_then(|f| f.parent().map(Path::to_path_buf)));
        let then = Box::new(move |app: &mut App, path: PathBuf| app.set_compared_folder(path, side));
        self.requests.push(match start {
            Some(folder) => PlatformRequest::PickFolderIn { title, folder, then },
            None => PlatformRequest::PickFolder { title, then },
        });
    }

    pub fn set_compared_folder(&mut self, path: PathBuf, side: Side) {
        let Some(folders) = self.folders.as_mut() else { return };
        match side {
            Side::Left => folders.left = Some(path),
            Side::Right => folders.right = Some(path),
        }
        self.start_folders_over();
    }

    /// Folders dropped on the window: two at once are the two sides, one is the side it was dropped on.
    pub fn drop_folders(&mut self, paths: Vec<PathBuf>, side: Side) {
        let mut dropped = paths.into_iter().filter(|p| p.is_dir());
        match (dropped.next(), dropped.next()) {
            (None, _) => self.show_toast(l("Drop folders here, not files", "这里请拖入文件夹，不能是文件")),
            (Some(one), None) => self.set_compared_folder(one, side),
            (Some(left), Some(right)) => {
                if let Some(folders) = self.folders.as_mut() {
                    (folders.left, folders.right) = (Some(left), Some(right));
                }
                self.start_folders_over();
            }
        }
    }

    pub fn swap_compared_folders(&mut self) {
        if let Some(folders) = self.folders.as_mut() {
            std::mem::swap(&mut folders.left, &mut folders.right);
        }
        self.start_folders_over();
    }

    pub fn toggle_ignored_in_folders(&mut self) {
        if let Some(folders) = self.folders.as_mut() {
            folders.includes_ignored = !folders.includes_ignored;
        }
        self.compare_folders();
    }

    fn start_folders_over(&mut self) {
        let Some(folders) = self.folders.as_mut() else { return };
        *folders.outcome = None;
        folders.collapsed.clear();
        folders.filter.set_text("");
        folders.select(None);
        self.viewer.clear();
        self.compare_folders();
    }

    /// Compares the two folders as they are now; the file picked stays so while it is still in the list.
    pub fn compare_folders(&mut self) {
        let Some(folders) = self.folders.as_mut() else { return };
        if let Some(progress) = folders.comparing.take() {
            progress.stopped.store(true, Ordering::Relaxed);
        }
        let (Some(left), Some(right)) = (folders.left.clone(), folders.right.clone()) else { return };
        if left == right {
            self.show_toast(l("Both sides are the same folder", "两侧是同一个文件夹"));
        }
        let progress = Arc::new(Progress::default());
        let options = Options { ignore_whitespace: self.settings.ignore_whitespace, ..Options::default() };
        // How far it is shows meanwhile.
        let moved = now_and_then(self.jobs.waker());
        let Some(folders) = self.folders.as_mut() else { return };
        folders.comparing = Some(progress.clone());
        let options = Options { include_ignored: folders.includes_ignored, ..options };
        let of = progress.clone();
        self.jobs.spawn(
            move || folder_comparison::compare(&left, &right, options, &progress, moved),
            move |app: &mut App, outcome| app.folders_compared(&of, outcome),
        );
    }

    fn folders_compared(&mut self, of: &Arc<Progress>, outcome: Option<Outcome>) {
        let flat = self.settings.flat_list;
        let Some(folders) = self.folders.as_mut() else { return };
        // Asked for again meanwhile: that answer is on its way.
        if !folders.comparing.as_ref().is_some_and(|c| Arc::ptr_eq(c, of)) {
            return;
        }
        folders.comparing = None;
        let Some(outcome) = outcome else { return };
        let first = folders.outcome.is_none();
        *folders.outcome = Some(outcome);
        if folders.selected_change().is_none() {
            let first = folders.files(flat).first().map(ChangeRow::change_id);
            folders.select(first);
        }
        self.viewer.clear();
        self.folder_selection_changed();
        if first {
            self.focus_request = Some(ids::list());
        }
    }

    pub fn folder_selection_changed(&mut self) {
        let Some(folders) = &self.folders else { return };
        let (Some(left), Some(right)) = (folders.left.clone(), folders.right.clone()) else { return };
        let Some(change) = folders.selected_change() else {
            if folders.selected.is_none() {
                self.viewer.clear();
            }
            return;
        };
        let request = DiffRequest {
            root: right,
            path: change.path.clone(),
            old_path: None,
            kind: Some(change.kind),
            source: Source::Folders { left },
            ignore_whitespace: self.settings.ignore_whitespace,
            index_version: None,
        };
        self.viewer.open(request, None, false);
    }

    /// The file `delta` further in the list; None at either end.
    pub(super) fn folder_step_target(&self, delta: i32) -> Option<FileChange> {
        let folders = self.folders.as_ref()?;
        let files = folders.files(self.settings.flat_list);
        let at = files.iter().position(|f| Some(ChangeRow::change_id(f)) == folders.selected);
        let index = match at {
            Some(at) => at as i32 + delta,
            None if delta > 0 => 0,
            None => files.len() as i32 - 1,
        };
        usize::try_from(index).ok().and_then(|i| files.get(i).cloned())
    }

    pub(super) fn step_folder_file(&mut self, delta: i32) -> bool {
        let Some(target) = self.folder_step_target(delta) else { return false };
        let Some(folders) = self.folders.as_mut() else { return false };
        // Its folder or its group may be folded away.
        for id in change_tree::ancestors(&target.path, &folders.collapsed) {
            folders.collapsed.remove(&id);
        }
        folders.select(Some(ChangeRow::change_id(&target)));
        self.folder_selection_changed();
        true
    }

    // MARK: Menus

    /// What can be done with a file of the list.
    pub fn folder_file_items(&self, change: &FileChange) -> Vec<MenuItem> {
        let Some((left, right)) = self.folders.as_ref().and_then(|f| f.left.clone().zip(f.right.clone())) else { return Vec::new() };
        let sides = [
            (left, change.kind != ChangeKind::Added, l("Show in Folder (Left)", "在文件夹中显示左侧的文件"), l("Copy Path (Left)", "复制左侧的路径")),
            (right, change.kind != ChangeKind::Deleted, l("Show in Folder (Right)", "在文件夹中显示右侧的文件"), l("Copy Path (Right)", "复制右侧的路径")),
        ];
        let mut items = self.overwrite_items(std::slice::from_ref(change));
        items.push(MenuItem::separator());
        for (folder, _, reveal, _) in sides.iter().filter(|s| s.1) {
            let file = join_repo_path(folder, &change.path);
            items.push(MenuItem::new(reveal.clone(), move |app| app.requests.push(PlatformRequest::Reveal(file))));
        }
        items.push(MenuItem::separator());
        for (folder, _, _, copy) in sides.into_iter().filter(|s| s.1) {
            let path = change.path.clone();
            items.push(MenuItem::new(copy, move |app| app.copy_paths(&[path], Some(&folder))));
        }
        let path = change.path.clone();
        items.push(MenuItem::new(l("Copy Relative Path", "复制相对路径"), move |app| app.copy_paths(&[path], None)));
        items
    }

    pub(super) fn folder_viewer_menu(&mut self) -> Vec<MenuItem> {
        let Some(change) = self.folders.as_ref().and_then(|f| f.selected_change()).cloned().filter(|_| self.viewer.request.is_some()) else { return Vec::new() };
        let mut items = Vec::new();
        if self.viewer.canvas.selected_text().is_some() {
            items.push(MenuItem::new(l("Copy", "复制"), |app| app.canvas_clipboard(ClipboardCommand::Copy)).shortcut("Ctrl+C"));
        }
        if let Some(hunk) = self.context_hunk.filter(|h| self.viewer.change_text(*h).is_some()) {
            items.push(MenuItem::new(l("Copy This Change", "复制这一处变更"), move |app| {
                app.copy_change(hunk);
            }));
        }
        if !items.is_empty() {
            items.push(MenuItem::separator());
        }
        items.extend(self.folder_file_items(&change));
        items
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::commands::belongs;
    use crate::app::settings::Settings;
    use crate::app::Jobs;

    fn write(root: &Path, files: &[(&str, &str)]) {
        for (path, text) in files {
            let file = join_repo_path(root, path);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(file, text).unwrap();
        }
    }

    fn settle(app: &mut App, done: impl Fn(&App) -> bool) {
        for _ in crate::patience() {
            Jobs::run(app, |a| &mut a.jobs);
            if done(app) {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        panic!("it never came to that");
    }

    fn compared(app: &App) -> bool {
        app.folders.as_ref().is_some_and(|f| f.outcome.is_some() && f.comparing.is_none())
    }

    #[test]
    fn the_window_lists_what_differs_and_goes_through_it() {
        let dir = tempfile::tempdir().unwrap();
        let (left, right) = (dir.path().join("left"), dir.path().join("right"));
        write(&left, &[("src/a.txt", "1\n"), ("src/b.txt", "1\n"), ("gone.txt", "x\n")]);
        write(&right, &[("src/a.txt", "2\n"), ("src/b.txt", "2\n"), ("new.txt", "x\n")]);
        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        app.open_folder_comparison(Vec::new());
        assert!(!app.is_main_window() && app.is_comparison_window());
        assert!(belongs(&app, "git.refresh") && belongs(&app, "file.compareFolders") && !belongs(&app, "git.push"));

        app.drop_folders(vec![left.clone(), right.clone()], Side::Left);
        settle(&mut app, compared);
        let selected = |app: &App| app.folders.as_ref().unwrap().selected.clone().unwrap();
        assert_eq!(selected(&app), "f:src/a.txt", "the first file is on screen");
        assert_eq!(app.viewer.request.as_ref().unwrap().path, "src/a.txt");
        let rows = change_tree::side_rows(app.folders.as_ref().unwrap().changes(), true, &HashSet::new(), "");
        let ids: Vec<&str> = rows.iter().map(|r| r.id.as_str()).collect();
        assert_eq!(ids, ["g:differ", "f:src/a.txt", "f:src/b.txt", "g:left", "f:gone.txt", "g:right", "f:new.txt"]);

        app.folders.as_mut().unwrap().collapsed.insert("g:left".into());
        assert!(app.step_file(1));
        assert_eq!(app.peek_file(1).as_deref(), Some("gone.txt"));
        assert!(app.step_file(1));
        assert_eq!(app.viewer.request.as_ref().unwrap().kind, Some(ChangeKind::Deleted));
        assert!(app.folders.as_ref().unwrap().collapsed.is_empty(), "its group is folded out");
        assert!(app.step_file(1));
        assert!(!app.step_file(1), "the last");

        // Compared again, the file picked stays so; swapped, what only the right had is on the left.
        write(&left, &[("new.txt", "y\n")]);
        app.refresh_current();
        settle(&mut app, compared);
        assert_eq!(selected(&app), "f:new.txt");
        assert_eq!(app.folders.as_ref().unwrap().selected_change().unwrap().kind, ChangeKind::Modified);
        app.swap_compared_folders();
        settle(&mut app, compared);
        let folders = app.folders.as_ref().unwrap();
        assert_eq!(folders.changes().iter().find(|c| c.path == "gone.txt").unwrap().kind, ChangeKind::Added);
    }

    #[test]
    fn a_folder_goes_to_the_half_it_is_dropped_on_and_files_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        write(dir.path(), &[("one/a.txt", "1\n")]);
        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        app.open_folder_comparison(Vec::new());
        let window = Rect::new(0.0, 0.0, 1000.0, 600.0);
        assert_eq!(side_at(window, Point::new(400.0, 10.0)), Side::Left);
        assert_eq!(side_at(window, Point::new(600.0, 10.0)), Side::Right);
        app.drop_folders(vec![dir.path().join("one/a.txt")], Side::Left);
        assert!(app.folders.as_ref().unwrap().left.is_none() && app.toast.is_some());
        app.drop_folders(vec![dir.path().join("one")], Side::Right);
        let folders = app.folders.as_ref().unwrap();
        assert!(folders.left.is_none() && folders.right.is_some() && folders.comparing.is_none(), "nothing to compare it with yet");
    }

    #[test]
    fn it_says_what_is_not_in_the_list() {
        let outcome = Outcome { same: 12, ignored: 2, unreadable: vec!["a".into()], ..Outcome::default() };
        assert_eq!(summary(&outcome), "12 files are the same · 2 ignored by git, not compared · 1 could not be read");
        assert_eq!(summary(&Outcome { same: 1, ..Outcome::default() }), "1 file is the same");
    }
}
