//! The projects as tabs along the top of the window (#64), the other way to show them than the sidebar's list: one
//! tab for each project or group at the top level, in the list's order. What is under it (repositories inside it,
//! linked work trees, a group's repositories) shows at the top of the sidebar. Both ways keep the same list: its
//! order, its groups and what is set aside as less used.

use std::collections::HashMap;
use std::path::PathBuf;

use super::project::ProjectId;
use super::{project_tree, App};
use crate::core::lang::l;
use crate::core::lf;
use crate::geom::Rect;

/// What a tab stands for.
#[derive(Clone, Debug)]
pub enum TabKind {
    Project(ProjectId),
    /// A plain folder the user added, and the projects at its top level (indices, as in `project_tree::Line`).
    Group(PathBuf, Vec<usize>),
}

#[derive(Clone, Debug)]
pub struct Tab {
    /// Its block's key (`App::line_key`).
    pub key: String,
    /// The folder it stands for (what `settings.inactive` keeps).
    pub path: PathBuf,
    pub kind: TabKind,
    /// The top-level projects it moves with: the project, or the group's.
    pub roots: Vec<ProjectId>,
    /// Every project in it, those under the others included.
    pub projects: Vec<ProjectId>,
    /// Set aside as less used.
    pub aside: bool,
}

/// What a tab goes back to when clicked: the project last on screen in it, or a group's changes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TabPick {
    Project(ProjectId),
    Group,
}

/// A tab being dragged along the row, to put it elsewhere in the list or among the less used.
#[derive(Clone, Debug)]
pub struct TabDrag {
    pub key: String,
    pub roots: Vec<ProjectId>,
    pub path: PathBuf,
    pub aside: bool,
}

#[derive(Default)]
pub struct TabsState {
    /// How far the row is scrolled when the tabs do not fit.
    pub scroll: f32,
    pub drag: Option<TabDrag>,
    /// Every project, searched, dropped down from the button at the row's end: the button's place while open.
    pub list: Option<Rect>,
    pub last: HashMap<String, TabPick>,
    /// The tab last brought into sight: another one coming active scrolls the row to it.
    pub revealed: Option<String>,
}

impl App {
    /// Whether the projects show as tabs: as set, in the main window (a window of one folder keeps its list).
    pub fn uses_tabs(&self) -> bool {
        self.settings.project_tabs && self.single.is_none()
    }

    pub fn set_project_tabs(&mut self, on: bool) {
        if self.settings.project_tabs == on {
            return;
        }
        self.settings.project_tabs = on;
        self.settings.save();
        self.tabs.list = None;
        self.tabs.drag = None;
        self.tabs.revealed = None;
        self.end_project_search();
    }

    /// The tabs: the blocks not set aside, then those that are, each in the list's order.
    pub fn project_tabs(&self) -> Vec<Tab> {
        let (kept, aside) = self.project_sections(self.project_lines());
        let parents = self.project_parents();
        let tab = |line: &project_tree::Line, aside: bool| -> Tab {
            let (kind, roots, projects) = match line {
                project_tree::Line::Group { index, members } => {
                    let roots = members.iter().map(|i| self.projects[*i].id).collect();
                    (TabKind::Group(self.settings.groups[*index].clone(), members.clone()), roots, self.projects_in_group(members))
                }
                project_tree::Line::Project(r) => {
                    let id = self.projects[r.index].id;
                    let mut all = vec![id];
                    all.extend(project_tree::descendants(r.index, &parents).into_iter().map(|i| self.projects[i].id));
                    (TabKind::Project(id), vec![id], all)
                }
            };
            Tab { key: self.line_key(line), path: self.line_path(line), kind, roots, projects, aside }
        };
        let mut tabs: Vec<Tab> = kept.iter().filter(|l| project_tree::top_level(l)).map(|l| tab(l, false)).collect();
        tabs.extend(aside.iter().filter(|l| project_tree::top_level(l)).map(|l| tab(l, true)));
        tabs
    }

    /// The key of the tab a project is in: its top-level project's, or that one's group's.
    pub fn tab_key_of(&self, id: ProjectId) -> Option<String> {
        let index = self.projects.iter().position(|p| p.id == id)?;
        let keys = self.project_keys();
        let top = project_tree::ancestors(index, &self.project_parents()).last().copied().unwrap_or(index);
        let groups = self.group_keys();
        Some(project_tree::group_of(&keys[top], &groups).map(|g| groups[g].clone()).unwrap_or_else(|| keys[top].clone()))
    }

    /// The tab on screen: the group whose changes show, or the current project's.
    pub fn active_tab(&self) -> Option<String> {
        if let Some(folder) = self.group_in_view() {
            return Some(project_tree::key(&folder));
        }
        self.selected.and_then(|id| self.tab_key_of(id))
    }

    /// The tabs in the row, in its order: those not set aside, and the one on screen if it is.
    pub fn shown_tabs(&self) -> Vec<Tab> {
        let active = self.active_tab();
        self.project_tabs().into_iter().filter(|t| !t.aside || Some(&t.key) == active.as_ref()).collect()
    }

    /// The tab beside the one on screen, as a browser's Ctrl+PgDn and Ctrl+PgUp go: from the last round to the first.
    pub fn select_tab_offset(&mut self, delta: i32) {
        let tabs = self.shown_tabs();
        if tabs.is_empty() {
            return;
        }
        let count = tabs.len() as i32;
        let active = self.active_tab();
        let next = match tabs.iter().position(|t| Some(&t.key) == active.as_ref()) {
            Some(at) => (at as i32 + delta).rem_euclid(count),
            None if delta > 0 => 0,
            None => count - 1,
        };
        let key = tabs[next as usize].key.clone();
        self.pick_tab(&key);
    }

    /// The sidebar's lines for a tab: its top-level line and what is under it, as the list would show them.
    pub fn tab_lines(&self, key: &str) -> Vec<project_tree::Line> {
        let mut out = Vec::new();
        let mut inside = false;
        for line in self.project_lines() {
            if project_tree::top_level(&line) {
                inside = self.line_key(&line) == key;
            }
            if inside {
                out.push(line);
            }
        }
        out
    }

    /// A click on a tab: back to what was on screen in it, else its project, or a group's changes.
    pub fn pick_tab(&mut self, key: &str) {
        let current = self.active_tab();
        if current.as_deref() == Some(key) {
            return;
        }
        if let Some(current) = current {
            let pick = if self.group_in_view().is_some() { TabPick::Group } else { self.selected.map_or(TabPick::Group, TabPick::Project) };
            self.tabs.last.insert(current, pick);
        }
        let Some(tab) = self.project_tabs().into_iter().find(|t| t.key == key) else { return };
        let last = self.tabs.last.get(key).copied();
        match (last, &tab.kind) {
            (Some(TabPick::Project(id)), _) if tab.projects.contains(&id) => self.select(id),
            (Some(TabPick::Group) | None, TabKind::Group(folder, _)) => self.select_group(folder.clone()),
            (_, TabKind::Group(folder, _)) => self.select_group(folder.clone()),
            (_, TabKind::Project(id)) => self.select(*id),
        }
    }

    /// The tab's × (#64): out of DiffCode, as the list's Remove does; nothing on disk changes. What the tab holds goes
    /// with it, the repositories inside the project too (else each would come up as a tab of its own); the work trees
    /// git lists go with their repository, as they always do. The toast's Undo puts them back where they were.
    pub fn close_tab(&mut self, key: &str) {
        let Some(tab) = self.project_tabs().into_iter().find(|t| t.key == key) else { return };
        match tab.kind {
            TabKind::Group(folder, members) => self.remove_group(folder, members),
            TabKind::Project(id) => {
                let Some(root) = self.project(id) else { return };
                let (root_url, name) = (root.url.clone(), root.name.clone());
                let gone: Vec<(usize, PathBuf, ProjectId)> = self
                    .projects
                    .iter()
                    .enumerate()
                    .filter(|(_, p)| tab.projects.contains(&p.id) && !p.is_derived)
                    .map(|(i, p)| (i, p.url.clone(), p.id))
                    .collect();
                let next = self.active_tab().as_deref() == Some(key);
                // The tab beside it comes on screen, as a browser does: the next one, or at the end the one before.
                let neighbour = if next {
                    let tabs: Vec<Tab> = self.project_tabs().into_iter().filter(|t| !t.aside || t.key == key).collect();
                    let at = tabs.iter().position(|t| t.key == key).unwrap_or(0);
                    tabs.get(at + 1).or(at.checked_sub(1).and_then(|i| tabs.get(i))).map(|t| t.key.clone())
                } else {
                    None
                };
                for (_, _, id) in &gone {
                    self.remove_project(*id);
                }
                self.tabs.last.remove(key);
                if let Some(neighbour) = neighbour {
                    self.pick_tab(&neighbour);
                }
                let inside = gone.len().saturating_sub(1);
                let message = if inside == 0 {
                    lf!("Removed {name} from DiffCode", "已从 DiffCode 中移除 {name}")
                } else {
                    let repositories = if inside == 1 { l("repository", "个仓库") } else { l("repositories", "个仓库") };
                    lf!("Removed {name} and the {inside} {repositories} in it from DiffCode", "已从 DiffCode 中移除 {name} 和里面的 {inside} {repositories}")
                };
                let places: Vec<(PathBuf, usize)> = gone.into_iter().map(|(i, url, _)| (url, i)).collect();
                self.show_toast_action(message, l("Undo", "撤销"), move |app| app.restore_projects(places, root_url));
            }
        }
    }

    /// Projects removed by a tab's ×, back in the list where each was, `root` on screen.
    pub fn restore_projects(&mut self, mut places: Vec<(PathBuf, usize)>, root: PathBuf) {
        places.sort_by_key(|(_, index)| *index);
        let mut back = Vec::new();
        for (url, index) in places {
            if self.projects.iter().any(|p| super::same_path(&p.url, &url)) {
                continue;
            }
            let id = self.install(url);
            if let Some(i) = self.projects.iter().position(|p| p.id == id) {
                let p = self.projects.remove(i);
                self.projects.insert(index.min(self.projects.len()), p);
            }
            if let Some(p) = self.project_mut(id) {
                p.refresh();
            }
            back.push(id);
        }
        // Their work trees once they are all in place: those found come in after them.
        for id in back {
            self.sync_worktrees(id, true);
        }
        if let Some(id) = self.projects.iter().find(|p| super::same_path(&p.url, &root)).map(|p| p.id) {
            self.select(id);
        }
        self.persist_projects();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::project::Project;
    use crate::app::settings::Settings;

    /// Projects in plain folders: what the tabs are made of is worked out from the paths alone.
    fn app_with(base: &std::path::Path, names: &[&str]) -> App {
        let mut app = App::new(Settings::load(&base.join("settings.ini")));
        app.projects = names
            .iter()
            .enumerate()
            .map(|(i, name)| {
                let path = base.join(name);
                std::fs::create_dir_all(&path).unwrap();
                let mut p = Project::new(i as ProjectId + 1, path);
                p.has_loaded = true;
                p
            })
            .collect();
        app.next_project_id = names.len() as ProjectId + 1;
        app
    }

    #[test]
    fn a_tab_holds_a_top_level_project_or_a_group_with_what_is_under_it() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path();
        let mut app = app_with(base, &["shop", "shop/plugins/payments", "billing", "tools/cli", "tools/linter", "mobile"]);
        app.settings.groups = vec![base.join("tools")];
        app.settings.inactive = vec![base.join("mobile")];
        let tabs = app.project_tabs();
        let names: Vec<String> = tabs.iter().map(|t| t.path.file_name().unwrap().to_string_lossy().to_string()).collect();
        assert_eq!(names, ["shop", "billing", "tools", "mobile"]);
        assert_eq!(tabs[0].projects, vec![1, 2], "the repository inside goes with its tab");
        assert!(matches!(&tabs[2].kind, TabKind::Group(_, members) if members.len() == 2));
        assert_eq!(tabs[2].roots, vec![4, 5]);
        assert!(tabs[3].aside && !tabs[0].aside);
        assert_eq!(app.tab_key_of(2), Some(tabs[0].key.clone()));
        assert_eq!(app.tab_key_of(5), Some(tabs[2].key.clone()));
        assert_eq!(app.tab_lines(&tabs[0].key).len(), 2);
        assert_eq!(app.tab_lines(&tabs[2].key).len(), 3, "the group and its two repositories");
    }

    #[test]
    fn a_tab_goes_back_to_the_project_last_on_screen_in_it() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path();
        let mut app = app_with(base, &["shop", "shop/plugins/payments", "billing"]);
        let shop = app.tab_key_of(1).unwrap();
        let billing = app.tab_key_of(3).unwrap();
        app.select(2);
        assert_eq!(app.active_tab(), Some(shop.clone()));
        app.pick_tab(&billing);
        assert_eq!(app.selected, Some(3));
        app.pick_tab(&shop);
        assert_eq!(app.selected, Some(2), "the repository inside shop, not shop itself");
    }

    #[test]
    fn the_keys_step_through_the_tabs_in_the_row_and_go_round() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path();
        let mut app = app_with(base, &["shop", "billing", "docs", "mobile"]);
        app.settings.inactive = vec![base.join("mobile")];
        let name = |app: &App| app.current_project().map(|p| p.name.clone());
        app.select(1);
        app.select_tab_offset(1);
        assert_eq!(name(&app).as_deref(), Some("billing"));
        app.select_tab_offset(1);
        app.select_tab_offset(1);
        assert_eq!(name(&app).as_deref(), Some("shop"), "from the last round to the first, past the less used");
        app.select_tab_offset(-1);
        assert_eq!(name(&app).as_deref(), Some("docs"));
        // One set aside is in the row, at its end, while it is on screen.
        app.select(4);
        app.select_tab_offset(1);
        assert_eq!(name(&app).as_deref(), Some("shop"));
    }

    #[test]
    fn closing_a_tab_shows_the_next_one_and_undo_puts_the_project_back() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path();
        let mut app = app_with(base, &["shop", "billing", "docs"]);
        app.select(2);
        let billing = app.tab_key_of(2).unwrap();
        app.close_tab(&billing);
        assert_eq!(app.projects.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["shop", "docs"]);
        assert_eq!(app.current_project().map(|p| p.name.as_str()), Some("docs"), "the tab after it");
        let undo = app.toast.as_mut().and_then(|t| t.action.take()).expect("an Undo in the toast");
        (undo.handler)(&mut app);
        assert_eq!(app.projects.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["shop", "billing", "docs"]);
        assert_eq!(app.current_project().map(|p| p.name.as_str()), Some("billing"));
    }

    #[test]
    fn closing_a_tab_takes_the_repositories_inside_with_it() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path();
        let mut app = app_with(base, &["shop", "billing", "shop/plugins/payments"]);
        app.select(1);
        let shop = app.tab_key_of(1).unwrap();
        app.close_tab(&shop);
        assert_eq!(app.projects.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["billing"], "no tab of its own for payments");
        assert_eq!(app.project_tabs().len(), 1);
        let undo = app.toast.as_mut().and_then(|t| t.action.take()).expect("an Undo in the toast");
        (undo.handler)(&mut app);
        assert_eq!(app.projects.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["shop", "billing", "payments"]);
        assert_eq!(app.current_project().map(|p| p.name.as_str()), Some("shop"));
    }
}
