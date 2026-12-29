//! A project narrowed to one folder of its repository, for a large one whose work is in a folder deep inside it. The
//! file tree, the changes, the Log and what is committed are that folder's alone; what changed elsewhere is counted
//! below the changes, a click away. Git knows nothing of it: branches, pull and push, the stash and searches are the
//! whole repository's, and so is everything while a merge or a rebase is in progress.

use super::change_tree::ChangeRow;
use super::file_filter::FileFilter;
use super::file_tree::{self, TreeRow};
use super::listing::Versioned;
use super::project::{HistoryFilter, Project, ProjectId, ProjectTab};
use super::{project_tree, App, MenuItem};
use crate::core::fuzzy::Ranked;
use crate::core::git::{ChangeKind, Commit, FileChange};
use crate::core::lang::l;
use crate::core::lf;
use std::path::{Path, PathBuf};

/// The folder a project is narrowed to, and what of the repository's changes is in it.
#[derive(Clone, Debug, Default)]
pub struct Narrowed {
    /// From the repository's top, with slashes: "src/pay". None: the whole repository.
    folder: Option<String>,
    /// `RepoStatus::changes` and `RepoStatus::split`, those in the folder.
    changes: Vec<FileChange>,
    split: Vec<FileChange>,
}

/// Whether `path` is somewhere under `folder`.
pub fn is_under(folder: &str, path: &str) -> bool {
    path.strip_prefix(folder).is_some_and(|rest| rest.starts_with('/'))
}

/// Whether a change is in `folder`: a file moved out of it or into it is.
pub fn touches(folder: &str, change: &FileChange) -> bool {
    is_under(folder, &change.path) || change.old_path.as_deref().is_some_and(|p| is_under(folder, p))
}

/// Whether a change is listed with `folder`'s: so is a file in conflict anywhere, as nothing can be committed before it
/// is resolved.
fn belongs(folder: &str, change: &FileChange) -> bool {
    touches(folder, change) || change.kind == ChangeKind::Conflicted
}

/// The files under `folder` that `filter` finds, by their paths from there: the way to the folder, which they all share,
/// tells none of them apart.
pub(super) fn rank_under(folder: &str, filter: &FileFilter, paths: &[String]) -> Vec<Ranked> {
    let inside: Vec<String> = paths.iter().filter(|p| is_under(folder, p)).map(|p| p[folder.len() + 1..].to_string()).collect();
    let mut found = filter.rank(&inside, 200);
    for r in &mut found {
        r.path = format!("{folder}/{}", r.path);
        r.positions.iter_mut().for_each(|at| *at += folder.len() + 1);
    }
    found
}

impl Project {
    /// The folder the project is narrowed to; None for the whole repository.
    pub fn only_folder(&self) -> Option<&str> {
        self.narrowed.folder.as_deref()
    }

    /// Whether the changes listed are the folder's alone. Not while a merge, a rebase or the like is in progress: that
    /// is the whole repository's, and so is the commit that ends it.
    pub fn narrows_changes(&self) -> bool {
        self.narrowed.folder.is_some() && self.status.operation.is_none()
    }

    /// The changes the list shows: `changes`, those in the folder the project is narrowed to.
    pub fn listed(&self) -> &[FileChange] {
        match (self.narrows_changes(), self.staging()) {
            (false, _) => self.changes(),
            (true, true) => &self.narrowed.split,
            (true, false) => &self.narrowed.changes,
        }
    }

    /// `changed_files`, those in the folder the project is narrowed to: each file once, for counting them.
    pub fn listed_files(&self) -> &[FileChange] {
        if self.narrows_changes() {
            &self.narrowed.changes
        } else {
            self.changed_files()
        }
    }

    /// Changes whenever `listed` may have.
    pub fn listed_version(&self) -> u64 {
        if self.narrows_changes() {
            self.narrowed.version()
        } else {
            self.status.version()
        }
    }

    /// Changes whenever the folder does, or what changed in it.
    pub(super) fn narrowed_version(&self) -> u64 {
        self.narrowed.version()
    }

    /// How many changed files the list leaves out, being elsewhere in the repository.
    pub fn left_out(&self) -> usize {
        self.changed_files().len() - self.listed_files().len()
    }

    /// The folder the rows of the changes start at, "" for the repository's top: the way to it, the same for all of
    /// them, is not drawn.
    pub fn listed_from(&self) -> &str {
        self.only_folder().filter(|_| self.narrows_changes()).unwrap_or("")
    }

    /// In the staging-area mode, what a commit takes when that is not all that is staged.
    pub fn staged_alone(&self) -> Option<Vec<FileChange>> {
        (self.staging() && self.narrows_changes()).then(|| self.included_changes())
    }

    /// The folder's history, which the Log then lists: not while it lists a file's, a comparison's or a push's commits.
    pub fn log_folder(&self) -> Option<HistoryFilter> {
        let folder = self.only_folder().filter(|_| self.history.is_none() && self.log_range.is_none())?;
        Some(HistoryFilter { path: folder.to_string(), lines: None, rev: "HEAD".into(), folder: true })
    }

    /// A commit was asked for with one of its files, in the graph or by an annotated line: from outside the folder the
    /// project is narrowed to, that commit shows whole.
    pub(super) fn ask_for_commit_file(&mut self, hash: &str, path: &str) {
        self.whole_commit = self.only_folder().filter(|folder| !is_under(folder, path)).map(|_| hash.to_string());
    }

    /// Of a commit's files, those the Log lists: a folder's history has what changed there. Narrowed to a folder, a
    /// commit that changed nothing in it, as the graph lists too, shows whole.
    pub(super) fn listed_in_log<T>(&mut self, mut files: Vec<T>, change: impl Fn(&T) -> &FileChange) -> Vec<T> {
        let all = files.len();
        self.commit_left_out = 0;
        if let Some(filter) = self.history.as_ref().filter(|f| f.folder) {
            files.retain(|f| filter.holds(change(f)));
        } else if let Some(filter) = self.log_folder() {
            let whole = self.whole_commit.is_some() && self.whole_commit == self.selected_commit_id;
            if !whole && files.iter().any(|f| filter.holds(change(f))) {
                files.retain(|f| filter.holds(change(f)));
                self.commit_left_out = all - files.len();
            }
        }
        files
    }

    /// The folder the rows of a commit's files start at: the one the Log lists the history of, unless the commit shows
    /// whole.
    pub fn commit_files_from(&self) -> &str {
        let folder = self.only_folder().filter(|_| self.history.is_none() && self.log_range.is_none()).unwrap_or("");
        if self.commit_files.iter().all(|f| folder.is_empty() || touches(folder, f)) {
            folder
        } else {
            ""
        }
    }

    /// Narrows the project to a folder, or takes it whole again. `App::show_only_folder` is what the user does.
    pub(super) fn set_only_folder(&mut self, folder: Option<String>) {
        self.narrowed = Narrowed { folder, ..Default::default() }.into();
        self.narrow();
    }

    /// Sorts out what is in the folder: the status was read, or the folder picked.
    pub(super) fn narrow(&mut self) {
        let Some(folder) = self.narrowed.folder.as_deref() else { return };
        let own = |all: &[FileChange]| all.iter().filter(|c| belongs(folder, c)).cloned().collect::<Vec<_>>();
        let (changes, split) = (own(&self.status.changes), own(&self.status.split));
        // Written only when it is something else, so that the rows made from it are kept.
        if changes != self.narrowed.changes || split != self.narrowed.split {
            self.narrowed.changes = changes;
            self.narrowed.split = split;
        }
    }

    /// The folder the files of a comparison are listed from, "" for the repository's top: a stash is applied and dropped
    /// whole, so it is listed whole.
    pub fn compared_from(&self) -> &str {
        self.only_folder().filter(|_| self.comparison.as_ref().is_some_and(|c| c.stash.is_none())).unwrap_or("")
    }

    /// What a comparison found: its list shows what of it is in the folder, and the rest is kept apart.
    pub(super) fn set_compared(&mut self, files: Vec<FileChange>) {
        let folder = self.compared_from().to_string();
        let (inside, outside) = files.into_iter().partition(|c| folder.is_empty() || belongs(&folder, c));
        self.compare_left_out = outside;
        if *self.compare_changes != inside {
            self.compare_changes = Versioned::from(inside);
            self.sort_out_compared();
        }
    }

    /// The same again, once the folder is another.
    fn narrow_comparison(&mut self) {
        let all: Vec<FileChange> = std::mem::take(&mut self.compare_left_out).into_iter().chain(self.compare_changes.iter().cloned()).collect();
        self.set_compared(all);
    }

    pub(super) fn clear_compared(&mut self) {
        self.compare_changes.clear();
        self.compare_left_out.clear();
        self.forget_who_changed();
    }
}

impl App {
    /// The folder kept for a project, as it is put in the list. A window of its own (#27) was asked for a repository, or
    /// what is in it: that is what it shows at first, and what is picked there is that window's alone.
    pub(super) fn apply_only_folder(&self, project: &mut Project) {
        if self.single.is_none() {
            project.set_only_folder(self.settings.project_folders.get(&project_tree::key(&project.url)).cloned());
        }
    }

    /// Only This Folder: narrows a project to a folder of its repository ("src/pay"). Kept across launches.
    pub fn show_only_folder(&mut self, id: ProjectId, folder: &str) {
        let folder = folder.trim_matches('/');
        if folder.is_empty() {
            return self.show_whole_repository(id);
        }
        self.narrow_to(id, Some(folder.to_string()));
    }

    /// The whole repository again, with a way back to the folder.
    pub fn show_whole_repository(&mut self, id: ProjectId) {
        let Some(folder) = self.project(id).and_then(|p| p.only_folder()).map(str::to_string) else { return };
        self.narrow_to(id, None);
        // Where one was stays in sight in the tree.
        if let Some(p) = self.project_mut(id) {
            p.tree_expanded.extend(file_tree::ancestors(&format!("{folder}/x")));
            p.tree_selected_id = Some(TreeRow::directory_id(&folder));
            p.tree_selected_ids = p.tree_selected_id.iter().cloned().collect();
            p.tree_reveal = true;
        }
        self.show_toast_action(l("Showing the whole repository", "正在显示整个仓库"), lf!("Only {folder}", "只看 {folder}"), move |app| app.show_only_folder(id, &folder));
    }

    /// Goes to a folder picked in Find File…: its row in the file tree, opened. "" is the project's own.
    pub fn go_to_folder(&mut self, id: ProjectId, path: &str, is_ignored: bool) {
        if self.selected != Some(id) {
            self.select(id);
        }
        if path.is_empty() {
            return self.focus_tree();
        }
        let outside = self.project(id).and_then(|p| p.only_folder()).filter(|folder| *folder != path && !is_under(folder, path)).map(str::to_string);
        if let Some(folder) = outside {
            let path = path.to_string();
            self.show_toast_action(lf!("This folder is outside {folder}", "这个文件夹在 {folder} 之外"), l("Show Whole Repository", "显示整个仓库"), move |app| {
                app.show_whole_repository(id);
                app.go_to_folder(id, &path, is_ignored);
            });
            return;
        }
        if is_ignored && !self.settings.show_ignored_files {
            self.toggle_ignored_files();
            self.show_toast_action(l("The file tree shows ignored files now", "文件树里现在也显示忽略的文件"), l("Undo", "撤销"), |app| {
                if app.settings.show_ignored_files {
                    app.toggle_ignored_files();
                }
            });
        }
        self.focus_tree();
        if let Some(p) = self.project_mut(id) {
            p.reveal_folder(path);
        }
    }

    /// Find Action's Show Whole Repository.
    pub fn show_whole_current_repository(&mut self) {
        match self.selected.filter(|id| self.project(*id).is_some_and(|p| p.only_folder().is_some())) {
            Some(id) => self.show_whole_repository(id),
            None => self.show_toast(l("This is the whole repository", "现在显示的就是整个仓库")),
        }
    }

    /// All that the commit in the Log changed, for once: the list of commits stays the folder's.
    pub fn show_whole_commit(&mut self, id: ProjectId) {
        let Some(p) = self.project_mut(id) else { return };
        p.whole_commit = p.selected_commit_id.clone();
        self.commit_selection_changed(id);
    }

    fn narrow_to(&mut self, id: ProjectId, folder: Option<String>) {
        let on_screen = self.selected == Some(id);
        let Some(p) = self.project_mut(id) else { return };
        if p.only_folder() == folder.as_deref() {
            return;
        }
        p.set_only_folder(folder.clone());
        p.narrow_comparison();
        // What is picked goes when its row does.
        let listed = |all: &[FileChange], row: &str| all.iter().any(|c| ChangeRow::is_for(row, c));
        let kept = p.selected_change_id.take().filter(|row| listed(p.listed(), row));
        p.selected_change_ids = kept.iter().cloned().collect();
        p.selected_change_id = kept;
        p.compare_selected_id = p.compare_selected_id.take().filter(|row| listed(&p.compare_changes, row));
        if let Some(folder) = &folder {
            let shown = |row: &String| is_under(folder, row.get(2..).unwrap_or(""));
            p.tree_selected_ids.retain(shown);
            p.tree_selected_id = p.tree_selected_id.take().filter(shown);
        }
        p.update_tree_filter();
        p.whole_commit = None;
        // The Log lists the folder's commits, or the branch's again. The history of a file, a comparison's commits and a
        // push's stay as they are.
        if p.history.is_none() && p.log_range.is_none() {
            // The commit on screen stays when the folder's history has it, and in the whole one however old it is.
            let picked = |list: &[Commit]| list.iter().filter(|c| p.selected_commit_ids.contains(&c.hash)).cloned().collect::<Vec<_>>();
            let listed = picked(&p.commits);
            p.graph_picks = if folder.is_some() { Vec::new() } else if listed.is_empty() { picked(&p.graph_picks) } else { listed };
            p.commits.clear();
            if on_screen && p.tab == ProjectTab::Log {
                p.load_log(true, 0, Some(Box::new(move |app: &mut App| app.commit_selection_changed(id))));
            } else {
                // Read once the Log shows.
                p.graph_picks.clear();
                p.pick_commit(None);
                p.selected_commit_file_id = None;
                p.commit_files.clear();
                p.commit_left_out = 0;
                p.commit_body.clear();
            }
        }
        let key = project_tree::key(&p.url);
        match folder {
            Some(folder) => self.settings.project_folders.insert(key, folder),
            None => self.settings.project_folders.remove(&key),
        };
        self.settings.save();
        if on_screen {
            self.sync_viewer();
        }
    }

    /// Of the repositories found inside project `id` (at `url`), those to list: narrowed to a folder, those in it.
    pub(super) fn shown_of(&self, id: ProjectId, url: &Path, mut found: Vec<PathBuf>) -> Vec<PathBuf> {
        if let Some(folder) = self.project(id).and_then(|p| p.only_folder()) {
            let inside = project_tree::key(&crate::core::diff::join_repo_path(url, folder)) + "/";
            found.retain(|r| project_tree::key(r).starts_with(&inside));
        }
        found
    }

    /// Whether the list on top leaves out what is not in the folder its project is narrowed to: it does not while a
    /// merge or the like is in progress, for a stash, and for the commits of a comparison or a push.
    pub fn list_is_narrowed(&self, id: ProjectId) -> bool {
        let Some(p) = self.project(id) else { return false };
        match self.tab_on_top(id) {
            Some(ProjectTab::Changes) => match &p.comparison {
                Some(comparison) => comparison.stash.is_none(),
                None => p.narrows_changes(),
            },
            Some(ProjectTab::Log) => p.log_range.is_none(),
            None => true,
        }
    }

    /// The folders above the one a project is narrowed to, nearest first, and the whole repository.
    pub fn wider_folders_menu(&self, id: ProjectId) -> Vec<MenuItem> {
        let Some(folder) = self.project(id).and_then(|p| p.only_folder()) else { return Vec::new() };
        let mut items = Vec::new();
        let mut above = folder;
        while let Some((parent, _)) = above.rsplit_once('/') {
            let path = parent.to_string();
            items.push(MenuItem::new(lf!("Only {parent}", "只看 {parent}"), move |app| app.show_only_folder(id, &path)));
            above = parent;
        }
        if !items.is_empty() {
            items.push(MenuItem::separator());
        }
        items.push(MenuItem::new(l("Show Whole Repository", "显示整个仓库"), move |app| app.show_whole_repository(id)));
        items
    }

    /// Only This Folder, for a folder's row in the changes or in the tree: not for the one that is all there is already.
    pub fn only_folder_item(&self, id: ProjectId, folder: &str) -> Option<MenuItem> {
        self.project(id).filter(|p| p.only_folder() != Some(folder))?;
        let folder = folder.to_string();
        Some(MenuItem::new(l("Show Only This Folder", "只看这个文件夹"), move |app| app.show_only_folder(id, &folder)))
    }

    /// Folders were added (or dropped on the window): a folder inside a repository narrows its project to it, and the
    /// repository's own folder shows it whole. `chosen`: each with the repository it is in and its path there. Two
    /// folders of one repository cannot both be all that shows: then nothing is left out.
    pub(super) fn narrow_to_chosen(&mut self, chosen: Vec<(PathBuf, String)>) {
        for (root, folder) in &chosen {
            let Some(id) = self.projects.iter().find(|p| super::same_path(&p.url, root)).map(|p| p.id) else { continue };
            let alone = chosen.iter().filter(|(other, _)| super::same_path(other, root)).count() == 1;
            if folder.is_empty() || !alone {
                self.narrow_to(id, None);
                continue;
            }
            self.show_only_folder(id, folder);
            self.show_toast_action(lf!("Showing only {folder}", "只看 {folder}"), l("Show Whole Repository", "显示整个仓库"), move |app| app.show_whole_repository(id));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::change_tree::RowKind;
    use super::super::launch::SingleRepository;
    use super::super::settings::Settings;
    use super::*;
    use crate::core::history;
    use std::time::Duration;

    fn git(root: &Path, args: &[&str]) -> String {
        let out = std::process::Command::new("git").args(args).current_dir(root).output().unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    }

    fn write(root: &Path, path: &str, text: &str) {
        let file = crate::core::diff::join_repo_path(root, path);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, text).unwrap();
    }

    const FILES: [&str; 5] = ["readme.md", "src/cart/cart.kt", "src/pay/api/client.kt", "src/pay/pay.kt", "src/payroll/run.kt"];

    /// "shop" with a commit for everything, one for the cart, one for the payment and one for both.
    fn shop(dir: &Path) -> PathBuf {
        let root = dir.join("shop");
        std::fs::create_dir_all(&root).unwrap();
        git(&root, &["init", "-q", "-b", "main"]);
        for (key, value) in [("user.name", "Test Author"), ("user.email", "test@example.com"), ("commit.gpgsign", "false"), ("core.autocrlf", "false")] {
            git(&root, &["config", key, value]);
        }
        for path in FILES {
            write(&root, path, "1\n");
        }
        for (subject, paths) in [("Start", &FILES[..]), ("Cart", &FILES[1..2]), ("Pay", &FILES[3..4]), ("Both", &FILES[1..4])] {
            for path in paths {
                write(&root, path, &format!("{subject}\n"));
            }
            git(&root, &["add", "-A"]);
            git(&root, &["commit", "-q", "-m", subject]);
        }
        root
    }

    fn app(dir: &Path) -> App {
        App::new(Settings::load(&dir.join("settings.ini")))
    }

    /// Waits for the background work of the app and of its projects.
    fn settle(app: &mut App) {
        let mut quiet = 0;
        for _ in crate::patience() {
            app.tick();
            app.drain_events();
            let busy = app.jobs.busy() || app.tracking_busy || app.projects.iter().any(|p| p.jobs.busy() || p.is_refreshing || p.is_committing);
            quiet = if busy { 0 } else { quiet + 1 };
            if quiet > 2 {
                return;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        panic!("still busy");
    }

    /// The shop in the list, whole, with a change to every file and a new one in the payment and beside it.
    fn changed_shop(dir: &Path) -> (App, ProjectId, PathBuf) {
        let root = shop(dir);
        for path in FILES {
            write(&root, path, "changed\n");
        }
        write(&root, "src/pay/new.kt", "new\n");
        write(&root, "new.md", "new\n");
        let mut app = app(dir);
        app.add_projects(vec![root.clone()]);
        settle(&mut app);
        let id = app.projects[0].id;
        assert_eq!(app.selected, Some(id));
        (app, id, root)
    }

    fn paths(changes: &[FileChange]) -> Vec<&str> {
        let mut out: Vec<&str> = changes.iter().map(|c| c.path.as_str()).collect();
        out.sort();
        out
    }

    fn subjects(p: &Project) -> Vec<&str> {
        p.commits.iter().map(|c| c.subject.as_str()).collect()
    }

    const PAY: [&str; 3] = ["src/pay/api/client.kt", "src/pay/new.kt", "src/pay/pay.kt"];

    /// The rows of the changes, folders and files, each with the name it shows.
    fn rows(app: &App, id: ProjectId) -> Vec<String> {
        let p = app.project(id).unwrap();
        super::super::change_tree::rows_from(p.listed_from(), p.listed(), super::super::change_tree::Grouping::Directory, &Default::default(), &p.file_filter(), true, false)
            .iter()
            .map(|r| match &r.kind {
                RowKind::Directory { name, count } => format!("{}{name}/ {count}", "  ".repeat(r.depth)),
                RowKind::File(file) => format!("{}{}", "  ".repeat(r.depth), file.name()),
                _ => r.id.clone(),
            })
            .collect()
    }

    #[test]
    fn a_folder_inside_a_repository_is_all_that_shows_until_the_repository_itself_is_added() {
        let dir = tempfile::tempdir().unwrap();
        let root = shop(dir.path());
        // A repository of its own elsewhere in it.
        std::fs::create_dir_all(root.join("tools")).unwrap();
        git(&root.join("tools"), &["init", "-q"]);
        write(&root, "src/pay/pay.kt", "changed\n");
        write(&root, "readme.md", "changed\n");
        let mut app = app(dir.path());
        app.add_projects(vec![root.join("src").join("pay")]);
        settle(&mut app);
        assert_eq!(app.projects.len(), 1, "the repository, without the one elsewhere in it");
        let id = app.projects[0].id;
        assert!(super::super::same_path(&app.projects[0].url, &std::fs::canonicalize(&root).unwrap()) || app.projects[0].name == "shop");
        assert_eq!((app.selected, app.projects[0].only_folder()), (Some(id), Some("src/pay")));
        assert_eq!(app.toast.as_ref().and_then(|t| t.action.as_ref()).map(|a| a.title.clone()), Some(l("Show Whole Repository", "显示整个仓库")));
        assert_eq!((paths(app.projects[0].listed()), app.projects[0].left_out()), (vec!["src/pay/pay.kt"], 2));
        app.refresh_and_discover(id);
        settle(&mut app);
        assert_eq!(app.projects.len(), 1, "nor does Refresh list that one");

        // Kept for the next launch.
        let mut next = App::new(Settings::load(&dir.path().join("settings.ini")));
        let again = next.install(app.projects[0].url.clone());
        assert_eq!(next.project(again).unwrap().only_folder(), Some("src/pay"));

        // Another folder of it takes that one's place; its own folder, or two folders of it, are the whole of it.
        app.add_projects(vec![root.join("src").join("cart")]);
        settle(&mut app);
        assert_eq!((app.projects.len(), app.projects[0].only_folder(), app.projects[0].listed().len()), (1, Some("src/cart"), 0));
        app.add_projects(vec![root.join("src").join("cart"), root.join("src").join("pay")]);
        settle(&mut app);
        assert_eq!((app.projects.len(), app.projects[0].only_folder()), (1, None));
        app.show_only_folder(id, "/src/pay/");
        assert_eq!(app.projects[0].only_folder(), Some("src/pay"));
        app.add_projects(vec![root.clone()]);
        settle(&mut app);
        assert_eq!((app.projects.len(), app.projects[0].only_folder(), app.projects[0].left_out()), (2, None, 0), "the one elsewhere in it comes too");
        assert!(Settings::load(&dir.path().join("settings.ini")).project_folders.is_empty(), "no line left for it");
    }

    #[test]
    fn a_folder_holding_repositories_of_its_own_stays_a_group() {
        let dir = tempfile::tempdir().unwrap();
        let root = shop(dir.path());
        for name in ["services/api", "services/web"] {
            std::fs::create_dir_all(root.join(name)).unwrap();
            git(&root.join(name), &["init", "-q"]);
        }
        let mut app = app(dir.path());
        app.add_projects(vec![root.join("services")]);
        settle(&mut app);
        assert_eq!((app.projects.len(), app.settings.groups.len()), (2, 1));
        assert!(app.projects.iter().all(|p| p.only_folder().is_none()));
    }

    #[test]
    fn the_changes_and_their_counts_are_the_folders_and_a_click_brings_the_rest_back() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, id, root) = changed_shop(dir.path());
        assert_eq!((app.projects[0].listed().len(), app.projects[0].left_out()), (7, 0));
        app.projects[0].selected_change_id = Some(ChangeRow::file_id("readme.md"));
        app.sync_viewer();
        app.show_only_folder(id, "src/pay");
        let p = &app.projects[0];
        assert_eq!((paths(p.listed()), p.left_out()), (PAY.to_vec(), 4), "not the one in src/payroll");
        assert_eq!((p.changes().len(), p.listed_files().len()), (7, 3));
        // Rows start at the folder, as if it were the repository.
        assert_eq!(rows(&app, id), ["g:changes", "  api/ 1", "    client.kt", "  pay.kt", "g:unversioned", "  new.kt"]);
        // The file on screen was left out: the first that is listed takes its place.
        assert_eq!(app.viewer.request.as_ref().map(|r| r.path.as_str()), Some("src/pay/api/client.kt"));
        assert_eq!(app.projects[0].selected_change_id.as_deref(), Some("f:src/pay/api/client.kt"));
        // The filter looks at what is drawn: every path here has "src".
        app.projects[0].filter.set_text("src");
        assert!(rows(&app, id).is_empty() && app.visible_changes(id).next().is_none());
        app.projects[0].filter.set_text("API/");
        assert_eq!(app.visible_changes(id).map(|c| c.path.as_str()).collect::<Vec<_>>(), ["src/pay/api/client.kt"]);
        app.projects[0].filter.set_text("");

        // What changes later is sorted out too: a file moved out of the folder is still one of its changes.
        std::fs::rename(root.join("src/pay/pay.kt"), root.join("src/cart/pay.kt")).unwrap();
        git(&root, &["add", "-A"]);
        app.projects[0].refresh();
        settle(&mut app);
        let p = &app.projects[0];
        let gone: Vec<(&str, Option<&str>)> = p.listed().iter().map(|c| (c.path.as_str(), c.old_path.as_deref())).filter(|(path, _)| path.ends_with("pay.kt")).collect();
        assert!(gone.iter().any(|(path, old)| *path == "src/pay/pay.kt" || *old == Some("src/pay/pay.kt")), "{gone:?}");

        app.show_whole_repository(id);
        assert_eq!((app.projects[0].only_folder(), app.projects[0].left_out()), (None, 0));
        assert_eq!(app.projects[0].tree_selected_id.as_deref(), Some("d:src/pay"), "in sight in the tree");
        let back = app.toast.take().and_then(|t| t.action).expect("the way back");
        (back.handler)(&mut app);
        assert_eq!(app.projects[0].only_folder(), Some("src/pay"));
    }

    /// Only what is ticked in the folder goes in; ticks elsewhere wait for their own commit.
    #[test]
    fn a_commit_of_ticked_files_takes_the_folder_alone() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, id, root) = changed_shop(dir.path());
        app.show_only_folder(id, "src/pay");
        let new: Vec<FileChange> = app.projects[0].listed().iter().filter(|c| c.path == "src/pay/new.kt").cloned().collect();
        app.set_ticked(vec![(id, new)], true);
        settle(&mut app);
        assert_eq!(app.projects[0].included().map(|c| c.path.as_str()).collect::<std::collections::BTreeSet<_>>(), PAY.into_iter().collect());
        app.projects[0].commit_message.set_text("Pay by card");
        app.commit_current(false);
        settle(&mut app);
        assert_eq!(git(&root, &["show", "--name-only", "--format=%s", "HEAD"]).split_whitespace().collect::<Vec<_>>(), ["Pay", "by", "card", PAY[0], PAY[1], PAY[2]]);
        let p = &app.projects[0];
        assert_eq!((p.listed().len(), p.left_out(), p.changes().len()), (0, 4, 4));
    }

    #[test]
    fn a_commit_of_the_index_takes_the_folder_alone() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, id, root) = changed_shop(dir.path());
        app.set_staging_area(true);
        settle(&mut app);
        git(&root, &["add", "readme.md", "src/cart/cart.kt", "src/pay/pay.kt", "src/pay/new.kt"]);
        app.projects[0].refresh();
        settle(&mut app);
        assert!(app.projects[0].staging());
        assert_eq!(app.projects[0].staged_alone(), None, "all of the index");
        app.show_only_folder(id, "src/pay");
        let staged = app.projects[0].staged_alone().unwrap();
        assert_eq!(paths(&staged), ["src/pay/new.kt", "src/pay/pay.kt"]);
        app.projects[0].commit_message.set_text("Pay");
        app.commit_current(false);
        settle(&mut app);
        assert_eq!(git(&root, &["show", "--name-only", "--format=", "HEAD"]).split_whitespace().collect::<Vec<_>>(), ["src/pay/new.kt", "src/pay/pay.kt"]);
        assert_eq!(git(&root, &["diff", "--cached", "--name-only"]).split_whitespace().collect::<Vec<_>>(), ["readme.md", "src/cart/cart.kt"], "still staged");
        assert_eq!(app.projects[0].changes().iter().filter(|c| c.is_staged()).count(), 2);
    }

    /// A merge is the whole repository's: all of it shows, and all of it goes into the commit that ends it.
    #[test]
    fn a_merge_in_progress_shows_the_whole_repository() {
        let dir = tempfile::tempdir().unwrap();
        let root = shop(dir.path());
        git(&root, &["checkout", "-q", "-b", "other", "HEAD~1"]);
        write(&root, "src/cart/cart.kt", "other\n");
        write(&root, "src/pay/more.kt", "other\n");
        git(&root, &["add", "-A"]);
        git(&root, &["commit", "-q", "-m", "Other"]);
        git(&root, &["checkout", "-q", "main"]);
        let mut app = app(dir.path());
        app.add_projects(vec![root.join("src").join("pay")]);
        settle(&mut app);
        let id = app.projects[0].id;
        assert!(app.projects[0].narrows_changes() && app.list_is_narrowed(id));
        let merge = std::process::Command::new("git").args(["merge", "-q", "other"]).current_dir(&root).output().unwrap();
        assert!(!merge.status.success(), "in conflict");
        app.projects[0].refresh();
        settle(&mut app);
        let p = &app.projects[0];
        assert_eq!((p.only_folder(), p.narrows_changes(), p.listed_from(), p.left_out()), (Some("src/pay"), false, "", 0));
        assert_eq!(paths(p.listed()), ["src/cart/cart.kt", "src/pay/more.kt"]);
        assert!(!app.list_is_narrowed(id));
        git(&root, &["merge", "--abort"]);
        app.projects[0].refresh();
        settle(&mut app);
        assert!(app.projects[0].narrows_changes() && app.projects[0].listed().is_empty());

        // In conflict without one in progress, as a stash brought back can leave files: it is listed wherever it is.
        let conflict = |path: &str| FileChange { kind: ChangeKind::Conflicted, ..FileChange::new(path, None, ChangeKind::Modified) };
        assert!(belongs("src/pay", &conflict("readme.md")) && !belongs("src/pay", &FileChange::new("readme.md", None, ChangeKind::Modified)));
        assert!(!belongs("src/pay", &FileChange::new("src/payroll/run.kt", None, ChangeKind::Modified)));
    }

    #[test]
    fn the_log_is_the_folders_history_with_what_each_commit_changed_there() {
        let dir = tempfile::tempdir().unwrap();
        let root = shop(dir.path());
        let mut app = app(dir.path());
        app.add_projects(vec![root.clone()]);
        settle(&mut app);
        let id = app.projects[0].id;
        app.set_tab(ProjectTab::Log);
        app.projects[0].load_log(true, 0, None);
        settle(&mut app);
        assert_eq!(subjects(&app.projects[0]), ["Both", "Pay", "Cart", "Start"]);
        assert!(app.projects[0].log_graph().is_some());
        // A commit that changed nothing in the folder is on screen, with its file.
        let cart = app.projects[0].commits[2].clone();
        app.projects[0].pick_commit(Some(cart.hash.clone()));
        app.commit_selection_changed(id);
        settle(&mut app);
        assert_eq!(paths(&app.projects[0].commit_files), ["src/cart/cart.kt"]);

        app.show_only_folder(id, "src/pay");
        settle(&mut app);
        let p = &mut app.projects[0];
        assert_eq!(subjects(p), ["Both", "Pay", "Start"]);
        assert!(p.log_graph().is_none(), "commits left out leave no lines");
        assert_eq!(p.selected_commit().map(|c| c.subject.as_str()), Some("Both"), "the first, as that one is not listed");
        assert_eq!((paths(&p.commit_files), p.commit_files_from()), (vec!["src/pay/api/client.kt", "src/pay/pay.kt"], "src/pay"));
        assert_eq!(p.commit_left_out, 1);
        // What else it changed is a click away, for this commit alone.
        app.show_whole_commit(id);
        settle(&mut app);
        let p = &app.projects[0];
        assert_eq!((p.commit_files.len(), p.commit_files_from(), p.commit_left_out, subjects(p).len()), (3, "", 0, 3));
        assert_eq!(app.viewer.request.as_ref().map(|r| r.path.as_str()), Some("src/pay/api/client.kt"));

        // That one again, picked in the graph: it shows whole, whatever the Log lists.
        let p = &mut app.projects[0];
        p.graph_picks = vec![cart.clone()];
        p.pick_commit(Some(cart.hash.clone()));
        app.commit_selection_changed(id);
        settle(&mut app);
        assert_eq!((paths(&app.projects[0].commit_files), app.projects[0].commit_files_from()), (vec!["src/cart/cart.kt"], ""));
        // The next one is the folder's part again, though it has the file just shown.
        let both = app.projects[0].commits[0].clone();
        app.projects[0].pick_commit(Some(both.hash.clone()));
        app.commit_selection_changed(id);
        settle(&mut app);
        assert_eq!(paths(&app.projects[0].commit_files), ["src/pay/api/client.kt", "src/pay/pay.kt"]);
        // Asked for with a file from elsewhere, it shows whole.
        app.projects[0].ask_for_commit_file(&both.hash, "src/cart/cart.kt");
        app.projects[0].selected_commit_file_id = Some(ChangeRow::file_id("src/cart/cart.kt"));
        app.commit_selection_changed(id);
        settle(&mut app);
        let p = &app.projects[0];
        assert_eq!((p.commit_files.len(), p.commit_files_from(), p.selected_commit_file_id.as_deref()), (3, "", Some("f:src/cart/cart.kt")));

        // The whole history again, the commit on screen still picked.
        let pay = app.projects[0].commits[1].hash.clone();
        app.projects[0].pick_commit(Some(pay.clone()));
        app.commit_selection_changed(id);
        settle(&mut app);
        app.show_whole_repository(id);
        settle(&mut app);
        let p = &app.projects[0];
        assert_eq!((subjects(p).len(), p.selected_commit_id.as_ref()), (4, Some(&pay)));

        // Narrowed while the Log is not on top, it is read once it shows.
        app.set_tab(ProjectTab::Changes);
        app.show_only_folder(id, "src/cart");
        assert!(app.projects[0].commits.is_empty() && app.projects[0].commit_files.is_empty() && app.projects[0].selected_commit_id.is_none());
        // A file's history is that file's.
        app.show_history_of_path("readme.md", id);
        settle(&mut app);
        assert_eq!(subjects(&app.projects[0]), ["Start"]);
        assert_eq!(app.projects[0].commit_files.len(), 5, "whole, as that history shows it");
        app.end_history();
        settle(&mut app);
        assert_eq!(subjects(&app.projects[0]), ["Both", "Cart", "Start"]);
    }

    #[test]
    fn a_comparison_lists_the_folders_files_and_counts_the_others() {
        let dir = tempfile::tempdir().unwrap();
        let root = shop(dir.path());
        let mut app = app(dir.path());
        app.add_projects(vec![root.clone()]);
        settle(&mut app);
        let id = app.projects[0].id;
        app.compare_in("HEAD~3".into(), "Start".into(), false, id);
        settle(&mut app);
        assert_eq!((app.projects[0].compare_changes.len(), app.projects[0].compare_left_out.len()), (3, 0));
        let version = app.projects[0].compare_changes.version();
        app.show_only_folder(id, "src/pay");
        let p = &app.projects[0];
        assert_eq!((paths(&p.compare_changes), p.compare_left_out.len(), p.compared_from()), (vec!["src/pay/api/client.kt", "src/pay/pay.kt"], 1, "src/pay"));
        assert_ne!(p.compare_changes.version(), version, "the rows are made again");
        assert!(p.compared_change("src/cart/cart.kt").is_some(), "one from elsewhere still opens compared");
        assert!(app.list_is_narrowed(id));
        // Read again, it is sorted out again, and the rows stay as they are.
        let version = app.projects[0].compare_changes.version();
        app.projects[0].load_comparison();
        settle(&mut app);
        assert_eq!((app.projects[0].compare_changes.version(), app.projects[0].compare_left_out.len()), (version, 1));
        app.show_whole_repository(id);
        assert_eq!((paths(&app.projects[0].compare_changes).len(), app.projects[0].compare_left_out.len()), (3, 0));
        app.end_comparison_in(id);
        assert!(app.projects[0].compare_changes.is_empty() && app.projects[0].compare_left_out.is_empty());

        // A stash is brought back whole, so that is how it is listed.
        for path in ["readme.md", "src/pay/pay.kt"] {
            write(&root, path, "stashed\n");
        }
        git(&root, &["stash", "-q"]);
        app.show_only_folder(id, "src/pay");
        app.projects[0].refresh();
        settle(&mut app);
        let stash = crate::core::history_edits::stashes(&app.projects[0].url).remove(0);
        app.show_stash(stash);
        settle(&mut app);
        assert_eq!((paths(&app.projects[0].compare_changes), app.projects[0].compared_from()), (vec!["readme.md", "src/pay/pay.kt"], ""));
        assert!(!app.list_is_narrowed(id));
    }

    #[test]
    fn the_tree_starts_at_the_folder_and_finds_only_what_is_in_it() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, id, root) = changed_shop(dir.path());
        app.show_only_folder(id, "src/pay");
        app.projects[0].load_tree();
        settle(&mut app);
        let shown = |app: &App| app.projects[0].tree_rows().iter().map(|r| (r.depth, r.path.clone())).collect::<Vec<_>>();
        let row = |depth: usize, path: &str| (depth, path.to_string());
        assert_eq!(shown(&app), [row(0, "src/pay/api"), row(0, "src/pay/new.kt"), row(0, "src/pay/pay.kt")]);
        app.projects[0].tree_expanded.insert("src/pay/api".into());
        assert_eq!(shown(&app)[1], row(1, "src/pay/api/client.kt"));
        // The filter: "src" is on the way to all of them, and finds none.
        for (text, found) in [("pay", vec!["src/pay/pay.kt"]), ("src", vec![]), ("cart", vec![]), ("api", vec!["src/pay/api/client.kt"])] {
            app.projects[0].tree_filter.set_text(text);
            app.projects[0].update_tree_filter();
            settle(&mut app);
            let rows = app.projects[0].tree_rows();
            assert_eq!(rows.iter().map(|r| r.path.as_str()).collect::<Vec<_>>(), found, "{text}");
            // What it found is marked where it is in the whole path.
            for r in &rows {
                let marked: String = r.positions.iter().map(|&at| &r.path[at..at + 1]).collect();
                assert_eq!(marked, text);
            }
        }
        // Still "api": looked for again once the folder is another.
        for (folder, count) in [("src/cart", 0), ("src/pay", 1)] {
            app.show_only_folder(id, folder);
            settle(&mut app);
            assert_eq!(app.projects[0].tree_rows().len(), count, "{folder}");
        }
        app.projects[0].tree_filter.set_text("");
        app.projects[0].update_tree_filter();

        // Select Opened File on one from elsewhere: a click away.
        app.settings.follow_file = false;
        app.locate(id, "src/cart/cart.kt");
        assert_eq!(app.projects[0].only_folder(), Some("src/pay"));
        let action = app.toast.take().and_then(|t| t.action).expect("a way to it");
        (action.handler)(&mut app);
        assert_eq!((app.projects[0].only_folder(), app.projects[0].tree_selected_id.as_deref()), (None, Some("f:src/cart/cart.kt")));
        app.locate(id, "no/such.kt");
        assert!(app.toast.take().unwrap().action.is_none());

        // A branch without the folder: nothing to list, and nothing breaks.
        app.show_only_folder(id, "src/none");
        assert!(app.projects[0].tree_rows().is_empty() && app.projects[0].listed().is_empty());
        drop(root);
    }

    #[test]
    fn the_folder_goes_with_its_project_and_comes_back_with_the_undo() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, id, _root) = changed_shop(dir.path());
        let file = dir.path().join("settings.ini");
        app.show_only_folder(id, "src/数据 = 1");
        assert_eq!(Settings::load(&file).project_folders.values().collect::<Vec<_>>(), ["src/数据 = 1"], "whatever is in its name");
        app.show_only_folder(id, "src/pay");
        // The menu of the strip: the folders around it, then the whole.
        let titles: Vec<String> = app.wider_folders_menu(id).into_iter().filter(|m| !m.title.is_empty()).map(|m| m.title).collect();
        assert_eq!(titles, [l("Only src", "只看 src"), l("Show Whole Repository", "显示整个仓库")]);
        assert!(app.only_folder_item(id, "src/pay").is_none() && app.only_folder_item(id, "src/pay/api").is_some());

        // A window of its own shows the repository, and what is picked there stays there.
        let mut window = App::new(Settings::load(&file));
        window.open_single(SingleRepository { folder: app.projects[0].url.clone(), roots: vec![app.projects[0].url.clone()], in_repository: false });
        let there = window.install(app.projects[0].url.clone());
        assert_eq!(window.project(there).unwrap().only_folder(), None);
        window.show_only_folder(there, "src/cart");
        assert_eq!(window.project(there).unwrap().only_folder(), Some("src/cart"));
        assert_eq!(Settings::load(&file).project_folders.values().collect::<Vec<_>>(), ["src/pay"]);

        let key = app.project_tabs()[0].key.clone();
        app.close_tab(&key);
        assert!(app.projects.is_empty() && app.settings.project_folders.is_empty());
        let undo = app.toast.take().and_then(|t| t.action).expect("Undo");
        (undo.handler)(&mut app);
        assert_eq!(app.projects[0].only_folder(), Some("src/pay"));
        assert_eq!(Settings::load(&file).project_folders.len(), 1);
    }

    /// In a group's list, the repository says which of its folders it lists.
    #[test]
    fn a_group_lists_the_folder_of_a_narrowed_repository() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, id, _root) = changed_shop(dir.path());
        let folder = app.projects[0].url.parent().unwrap().to_path_buf();
        app.settings.groups.push(folder.clone());
        app.show_only_folder(id, "src/pay");
        let members = app.group_members(&folder);
        assert_eq!((members.len(), members[0].title.ends_with("shop › src/pay"), paths(members[0].changes)), (1, true, PAY.to_vec()));
        let key = app.group_listing_key(&folder);
        let before = app.group_listing(&folder, &key).rows.len();
        app.show_whole_repository(id);
        assert_ne!(app.group_listing_key(&folder), key, "made again");
        let key = app.group_listing_key(&folder);
        assert!(app.group_listing(&folder, &key).rows.len() > before);
        assert_eq!(history::commit("HEAD", &app.projects[0].url).map(|c| c.subject), Some("Both".into()));
    }
}
