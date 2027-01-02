//! Which parts of the window show, and the floor plan that places them (#43).

use super::project::{ProjectId, ProjectTab};
use super::{ids, App, Popup};
use crate::core::lang::l;
use crate::geom::{Rect, Size};
use crate::layout::{self, Preset, Region, SizeKey, Sizes, Solution};

/// The widths a drag in the horizontal plan is showing (#233): the columns move together from the widths they had when it
/// began, while the settings wait until the line is let go of. They stay on screen after that, until the plan, the parts
/// shown or the window's size change: in a window too small for all of them, the settings would squeeze the columns anew.
pub(crate) struct RowPreview {
    shown: Vec<Region>,
    window: Size,
    sizes: Sizes,
    /// The widths when the drag began; None once it has ended.
    from: Option<Sizes>,
}

impl App {
    /// The parts this window can show now: the list, the terminals and the graph need a project to show.
    pub fn available_regions(&self) -> Vec<Region> {
        let project = self.current_project().is_some() && !self.needs_missing_git();
        Region::ALL
            .into_iter()
            .filter(|r| match r {
                Region::Sidebar | Region::Viewer => true,
                Region::List | Region::Graph => project,
                Region::Terminal => project && self.has_terminal(),
            })
            .collect()
    }

    /// The part's own switch.
    pub fn is_on(&self, region: Region) -> bool {
        match region {
            Region::Sidebar => self.sidebar_visible,
            Region::List => self.list_visible,
            Region::Viewer => self.viewer_visible,
            Region::Terminal => self.terminals.visible,
            Region::Graph => self.graph_visible,
        }
    }

    /// What shows: the parts switched on that can show. Without a project (or git) the viewer's place holds the
    /// welcome or the notice, whatever its switch says; and a window never shows nothing.
    pub fn shown_regions(&self) -> Vec<Region> {
        let mut shown: Vec<Region> = self.available_regions().into_iter().filter(|r| self.is_on(*r)).collect();
        if (self.needs_missing_git() || self.current_project().is_none() || shown.is_empty()) && !shown.contains(&Region::Viewer) {
            shown.push(Region::Viewer);
        }
        shown
    }

    /// What a drawing of the plan holds: the four usual parts, shown or not, and the graph while it is docked (#165).
    pub fn drawn_regions(&self) -> &'static [Region] {
        if self.graph_visible { &Region::ALL } else { &Region::USUAL }
    }

    /// The plan with what shows, at a size where everything fits: what lies in which corner does not depend on how big
    /// the window is.
    pub fn layout_shape(&self) -> Solution {
        layout::solve(self.settings.layout, &self.shown_regions(), Rect::new(0.0, 0.0, 4000.0, 3000.0), &self.settings.layout_sizes(), layout::VIEWER_HEADER)
    }

    /// The part's header carries the switches: the viewer's, or with the viewer hidden, the top right one.
    pub fn hosts_switches(&self, region: Region) -> bool {
        !self.has_no_projects() && self.layout_shape().switches_host() == Some(region)
    }

    /// The part's top edge is the window's, so its header lies in the top bar's row.
    pub fn is_at_top(&self, region: Region) -> bool {
        !self.has_no_projects() && self.layout_shape().at_top(region)
    }

    /// The part's header reaches the window's top right corner, where the caption buttons are.
    pub fn is_top_right(&self, region: Region) -> bool {
        // A file's window is its viewer.
        if self.file_window.is_some() {
            return region == Region::Viewer;
        }
        !self.has_own_header() && self.layout_shape().top_right() == Some(region)
    }

    // MARK: Switching

    /// A part's switch was clicked: shows or hides it. With Alt, shows that part alone, and a second Alt-click puts
    /// back what showed before.
    pub fn click_switch(&mut self, region: Region, alone: bool) {
        if alone {
            return self.show_alone(region);
        }
        match region {
            Region::Sidebar => self.toggle_sidebar(),
            Region::List => self.toggle_list(),
            Region::Viewer => self.toggle_viewer(),
            // A switch, unlike Alt+F12: a terminal on screen hides even when the keyboard is elsewhere.
            Region::Terminal => {
                if self.terminals.visible {
                    self.hide_terminals();
                } else {
                    self.toggle_terminal();
                }
            }
            Region::Graph => self.toggle_graph(),
        }
    }

    /// The last part that shows stays: hiding it would leave the window empty.
    pub fn can_hide(&self, region: Region) -> bool {
        let shown = self.shown_regions();
        !shown.contains(&region) || shown.len() > 1
    }

    pub(super) fn refuse_hiding(&mut self) {
        self.show_toast(l("One part of the window always stays", "窗口里至少要留一块"));
    }

    pub fn toggle_viewer(&mut self) {
        if !self.available_regions().contains(&Region::List) {
            return;
        }
        if self.viewer_visible {
            if !self.can_hide(Region::Viewer) {
                return self.refuse_hiding();
            }
            let had_focus = self.viewer_has_focus();
            self.panels_before_maximize = None;
            self.viewer_visible = false;
            if had_focus {
                self.focus_after_hiding();
            }
        } else {
            self.viewer_visible = true;
        }
    }

    /// The last part that showed went away by itself (its last terminal was closed): the viewer comes back.
    pub fn ensure_something_shows(&mut self) {
        if !self.available_regions().into_iter().any(|r| self.is_on(r)) {
            self.viewer_visible = true;
        }
    }

    pub fn hide_terminals(&mut self) {
        if !self.can_hide(Region::Terminal) {
            return self.refuse_hiding();
        }
        self.hide_terminal();
    }

    /// Shows the viewer if it was hidden, as picking a file to look at does (Enter or a double-click in a list).
    pub fn reveal_viewer(&mut self) {
        self.viewer_visible = true;
    }

    /// Only this part shows (Alt-click on its switch); again, and what showed before comes back.
    pub fn show_alone(&mut self, region: Region) {
        if !self.available_regions().contains(&region) {
            return;
        }
        let shown = self.shown_regions();
        if shown == [region] {
            let before = self.panels_before_maximize.take();
            let back = before.unwrap_or_else(|| self.available_regions().into_iter().filter(|r| *r != Region::Graph).collect());
            self.apply(&back);
        } else {
            self.panels_before_maximize = Some(shown);
            self.apply(&[region]);
        }
    }

    /// Ctrl+Shift+F12: the viewer alone, and back.
    pub fn toggle_maximize_viewer(&mut self) {
        self.show_alone(Region::Viewer);
    }

    fn apply(&mut self, regions: &[Region]) {
        let had_focus = self.keyboard_region();
        self.sidebar_visible = regions.contains(&Region::Sidebar);
        self.list_visible = regions.contains(&Region::List);
        self.viewer_visible = regions.contains(&Region::Viewer);
        self.graph_visible = regions.contains(&Region::Graph);
        self.terminals.visible = regions.contains(&Region::Terminal);
        // Brought back without taking the keyboard, with a shell if the project has none yet.
        if regions.contains(&Region::Terminal) {
            if let Some(project) = self.selected.filter(|p| !self.terminals.has_sessions(*p)) {
                self.open_terminal_with(project, None, false);
            }
        }
        if had_focus.is_some_and(|r| !regions.contains(&r)) {
            self.focus_after_hiding();
        }
    }

    /// Lays the window out by another floor plan. Every window follows the next time it starts: the plan is one
    /// setting.
    pub fn set_layout(&mut self, preset: Preset) {
        if self.settings.layout == preset {
            return;
        }
        self.settings.layout = preset;
        self.settings.save();
    }

    /// Remembers what shows, so the window comes back that way.
    pub(super) fn remember_parts(&mut self) {
        let s = &self.settings;
        let shown = (self.sidebar_visible, self.list_visible, self.viewer_visible, self.graph_visible);
        if (s.sidebar_visible, s.list_visible, s.viewer_visible, s.graph_visible) != shown {
            self.settings.sidebar_visible = self.sidebar_visible;
            self.settings.list_visible = self.list_visible;
            self.settings.viewer_visible = self.viewer_visible;
            self.settings.graph_visible = self.graph_visible;
            self.settings.save();
        }
    }

    // MARK: The lines of the horizontal plan (#233)

    /// The lengths the window is laid out by now: what a drag in the horizontal plan shows, or the settings'.
    pub(crate) fn lengths(&mut self, shown: &[Region], window: Size) -> Sizes {
        let horizontal = self.settings.layout == Preset::Horizontal;
        self.row_preview = self.row_preview.take().filter(|p| horizontal && p.shown == shown && p.window == window);
        self.row_preview.as_ref().map_or_else(|| self.settings.layout_sizes(), |p| p.sizes)
    }

    /// The line of `key` in the horizontal plan is held, `moved` from where it was taken. `layout` is what shows now.
    pub(crate) fn drag_row(&mut self, key: SizeKey, moved: f32, layout: &Solution) {
        let from = match self.row_preview.as_ref().and_then(|p| p.from) {
            Some(from) => from,
            None if moved.round() == 0.0 => return,
            None => layout::horizontal_snapshot(layout, &self.settings.layout_sizes()),
        };
        let shown: Vec<Region> = self.shown_regions();
        if let Some(sizes) = layout::horizontal_drag(key, moved, &shown, layout.bounds, &from) {
            self.row_preview = Some(RowPreview { shown, window: layout.bounds.size(), sizes, from: Some(from) });
        }
    }

    /// No line of the horizontal plan is held any more: the widths of the columns that were dragged are kept, and no
    /// other, so that what a small window squeezed for now does not become what was asked for.
    pub(crate) fn end_row_drag(&mut self) {
        let Some(preview) = &mut self.row_preview else { return };
        let Some(from) = preview.from.take() else { return };
        let sizes = preview.sizes;
        let changed = layout::horizontal_changes(&from, &sizes);
        for key in &changed {
            *self.settings.sizes.get_mut(*key) = sizes.get(*key);
        }
        if !changed.is_empty() {
            self.settings.save();
        }
    }

    // MARK: The Git graph as a part of the window (#165)

    /// The graph is on screen over the list and the viewer, maybe folded.
    pub fn graph_docked(&self) -> bool {
        self.shown_regions().contains(&Region::Graph)
    }

    /// The docked graph shows its toolbar alone. It folds only over something the room goes to.
    pub fn graph_folded(&self) -> bool {
        self.settings.graph_folded && self.can_fold_graph()
    }

    pub fn can_fold_graph(&self) -> bool {
        self.layout_shape().dividers.iter().any(|d| d.key == SizeKey::GraphHeight)
    }

    /// The graph is docked with its commits on screen.
    pub fn graph_is_open(&self) -> bool {
        self.graph_docked() && !self.graph_folded()
    }

    /// Docks the graph over the list and the viewer, or lets go of it: it drops down from a branch again.
    pub fn toggle_graph(&mut self) {
        if !self.available_regions().contains(&Region::Graph) {
            return;
        }
        if self.graph_visible {
            if !self.can_hide(Region::Graph) {
                return self.refuse_hiding();
            }
            let had_focus = self.keyboard_region() == Some(Region::Graph);
            self.panels_before_maximize = None;
            self.graph_visible = false;
            if had_focus {
                self.focus_after_hiding();
            }
            return;
        }
        self.panels_before_maximize = None;
        self.graph_visible = true;
        self.settings.graph_folded = false;
        // From the dropdown, with what it shows and the keyboard.
        if self.popup == Some(Popup::GitGraph) {
            self.dismiss_popup(false);
            self.docked_graph = self.git_graph.project.filter(|_| self.graph_is_open());
            // Only a commit picked in it takes the place of the one the Log shows (#179).
            if let Some(id) = self.docked_graph.filter(|_| !self.git_graph.picked_by_hand) {
                self.show_log_pick_in_graph(id);
            }
            self.focus_request = Some(ids::graph());
        }
    }

    /// The docked graph shows the project on screen, read anew when it opens or another project comes on screen.
    /// Called before each frame.
    pub fn sync_docked_graph(&mut self) {
        // The dropdown has it, or a question over the dropdown.
        if self.popup == Some(Popup::GitGraph) || self.graph_under_dialog {
            return;
        }
        let wanted = self.selected.filter(|_| self.graph_is_open());
        if wanted != self.docked_graph {
            self.docked_graph = wanted;
            if let Some(id) = wanted {
                self.prepare_git_graph(id, false);
                // What the Log shows already is what is picked in it.
                self.show_log_pick_in_graph(id);
            }
        }
        self.follow_docked_graph();
    }

    /// Folds the docked graph to its toolbar, or opens it as tall as it was.
    pub fn set_graph_folded(&mut self, folded: bool) {
        if self.settings.graph_folded == folded {
            return;
        }
        let had_focus = self.keyboard_region() == Some(Region::Graph);
        self.settings.graph_folded = folded;
        self.settings.save();
        if folded && had_focus {
            self.leave_graph();
        }
    }

    /// The line under the docked graph was dragged, from where it made the graph `start` tall. Under `folds_under`,
    /// little more than the toolbar, the graph folds, and opens again as tall as before the drag.
    pub fn drag_graph(&mut self, height: f32, start: f32, folds_under: f32) {
        let folds = height < folds_under;
        self.settings.graph_folded = folds;
        if !folds || start >= folds_under {
            self.settings.sizes.graph_height = if folds { start } else { height };
        }
    }

    /// The keyboard to the docked graph, opened if it was folded.
    pub fn focus_docked_graph(&mut self) {
        self.set_graph_folded(false);
        self.focus_request = Some(ids::graph());
    }

    /// Out of the docked graph, back to the list or what shows.
    pub fn leave_graph(&mut self) {
        if self.list_visible && !self.list_is_message() {
            self.focus_list();
        } else {
            self.focus_after_hiding();
        }
    }

    // MARK: The file tree as a tab (#167)

    /// The file tree is the tab on top in the list. A group's changes have no such tab.
    pub fn shows_files_tab(&self, id: ProjectId) -> bool {
        self.settings.tree_in_list && self.project(id).is_some_and(|p| p.shows_files) && self.group_in_view().is_none()
    }

    /// Which of the list's two own tabs is on top; None while the file tree is (#167).
    pub fn tab_on_top(&self, id: ProjectId) -> Option<ProjectTab> {
        self.project(id).filter(|_| !self.shows_files_tab(id)).map(|p| p.tab)
    }

    /// The file tree is on screen: in the sidebar, or as the tab on top in the list.
    pub fn tree_shows(&self) -> bool {
        if self.settings.tree_in_list {
            self.list_visible && self.selected.is_some_and(|id| self.shows_files_tab(id))
        } else {
            self.sidebar_visible
        }
    }

    /// Brings the file tree up, wherever it is.
    pub fn show_tree(&mut self) {
        if !self.settings.tree_in_list {
            self.sidebar_visible = true;
            return;
        }
        self.list_visible = true;
        if self.group_in_view().is_some() {
            self.selected_group = None;
        }
        if let Some(p) = self.current_project_mut() {
            p.shows_files = true;
        }
    }

    /// Puts the file tree beside Changes and Log, where it shows at once, or back under the projects.
    pub fn set_tree_in_list(&mut self, in_list: bool) {
        if self.settings.tree_in_list == in_list {
            return;
        }
        self.settings.tree_in_list = in_list;
        self.settings.save();
        self.show_tree();
    }

    // MARK: Focus

    /// The part the keyboard is in, as far as it can tell.
    pub fn keyboard_region(&self) -> Option<Region> {
        if self.viewer_has_focus() {
            return Some(Region::Viewer);
        }
        if self.terminal_has_focus() {
            return Some(Region::Terminal);
        }
        match self.focus {
            Some(f) if ids::is_graph(f) => (self.popup != Some(Popup::GitGraph)).then_some(Region::Graph),
            Some(f) if f == ids::tree() && self.settings.tree_in_list => Some(Region::List),
            Some(f) if f == ids::tree() || f == ids::projects() => Some(Region::Sidebar),
            Some(f) if f == ids::list() || f == ids::log_files() => Some(Region::List),
            _ => None,
        }
    }

    /// A part with the keyboard was hidden: the keyboard goes to what shows, the viewer first.
    pub fn focus_after_hiding(&mut self) {
        if self.is_comparison_window() {
            self.focus_request = Some(ids::canvas());
            return;
        }
        if self.has_no_projects() {
            return self.focus_viewer();
        }
        let shown = self.shown_regions();
        if shown.contains(&Region::Viewer) && self.viewer_visible {
            self.focus_viewer();
        } else if shown.contains(&Region::List) {
            self.focus_list();
        } else if shown.contains(&Region::Sidebar) && !self.settings.tree_in_list && self.current_project().is_some() {
            self.focus_tree();
        } else if let Some(id) = shown.contains(&Region::Terminal).then(|| self.selected.and_then(|p| self.active_terminal(p))).flatten() {
            self.focus_terminal_session(id);
        } else if shown.contains(&Region::Graph) {
            self.focus_docked_graph();
        } else {
            self.focus_request = None;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::project::Project;
    use super::super::settings::Settings;
    use super::*;
    use crate::core::git;
    use std::path::Path;
    use std::time::Duration;

    fn git(root: &Path, args: &[&str]) {
        git::cmd(root, args.iter().copied()).run().unwrap();
    }

    /// Repositories with `commits` commits each on main and a file not committed yet, the first one on screen.
    fn app_with(dir: &Path, projects: &[(&str, usize)]) -> App {
        let mut app = App::new(Settings::load(&dir.join("settings.ini")));
        for (name, commits) in projects {
            let root = dir.join(name);
            std::fs::create_dir_all(&root).unwrap();
            for line in [&["init", "-q", "-b", "main"][..], &["config", "user.name", "Test Author"], &["config", "user.email", "test@example.com"], &["config", "commit.gpgsign", "false"]] {
                git(&root, line);
            }
            for number in 1..=*commits {
                git(&root, &["commit", "-q", "--allow-empty", "-m", &format!("{name} {number}")]);
            }
            std::fs::write(root.join("notes.md"), "draft\n").unwrap();
            app.projects.push(Project::new(app.next_project_id, root));
            app.next_project_id += 1;
        }
        app.selected = Some(app.projects[0].id);
        app.projects.iter_mut().for_each(Project::refresh);
        app
    }

    /// Goes on as the window does, frame by frame, until `done`.
    fn wait(app: &mut App, what: &str, done: impl Fn(&App) -> bool) {
        for _ in crate::patience() {
            frame(app);
            if done(app) {
                return;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("timed out: {what}, with {:?}", subjects(app));
    }

    fn frame(app: &mut App) {
        app.tick();
        app.drain_events();
        app.sync_docked_graph();
    }

    fn subjects(app: &App) -> Vec<String> {
        app.git_graph.rows.iter().map(|r| r.commit.subject.clone()).collect()
    }

    fn focused(app: &mut App) -> Option<crate::ui::Id> {
        app.focus = app.focus_request.take().or(app.focus);
        app.focus
    }

    // The lines of the single row (#233).

    /// Draws nothing, but does to the layout what a frame does.
    fn laid_out(app: &mut App, window: Rect) -> Solution {
        let shown = app.shown_regions();
        let lengths = app.lengths(&shown, window.size());
        layout::solve(app.settings.layout, &shown, window, &lengths, layout::VIEWER_HEADER)
    }

    fn widths(layout: &Solution) -> Vec<f32> {
        layout.rects.iter().map(|(_, r)| r.w).collect()
    }

    #[test]
    fn a_line_of_the_single_row_is_dragged_and_kept() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 1)]);
        app.set_layout(Preset::Horizontal);
        app.terminals.visible = false;
        app.toggle_graph();
        let wide = Rect::new(0.0, 0.0, 2400.0, 1000.0);
        let first = laid_out(&mut app, wide);
        assert_eq!(widths(&first), [240.0, 656.0, 300.0, 1201.0]);
        let kept = |app: &App| SizeKey::HORIZONTAL.map(|key| app.settings.sizes.kept(key));
        assert_eq!(kept(&app), [None; 4]);

        // Held without being moved, and let go of: nothing.
        app.drag_row(SizeKey::GraphWidth, 0.0, &first);
        app.end_row_drag();
        assert_eq!((kept(&app), app.row_preview.is_none()), ([None; 4], true));

        // Each step counts from where the drag began, and nothing is kept until it ends.
        for (moved, now) in [(60.0, [240.0, 716.0, 240.0, 1201.0]), (100.0, [240.0, 756.0, 236.0, 1165.0]), (40.0, [240.0, 696.0, 260.0, 1201.0])] {
            let layout = laid_out(&mut app, wide);
            app.drag_row(SizeKey::GraphWidth, moved, &layout);
            assert_eq!(widths(&laid_out(&mut app, wide)), now, "{moved}");
            assert_eq!(kept(&app), [None; 4]);
        }
        app.end_row_drag();
        assert_eq!(kept(&app), [None, Some(696.0), Some(260.0), None]);
        assert_eq!(widths(&laid_out(&mut app, wide)), [240.0, 696.0, 260.0, 1201.0]);
        assert_eq!(Settings::load(&dir.path().join("settings.ini")).sizes.graph_width, Some(696.0), "and the next time");
        assert_eq!((app.settings.sizes.sidebar_width, app.settings.sizes.list_width), (240.0, 300.0), "the other layouts' stay");

        // Pulled back to where it was: as before, with nothing written.
        let layout = laid_out(&mut app, wide);
        app.drag_row(SizeKey::HorizontalSidebarWidth, 90.0, &layout);
        let layout = laid_out(&mut app, wide);
        app.drag_row(SizeKey::HorizontalSidebarWidth, 0.0, &layout);
        assert_eq!(widths(&laid_out(&mut app, wide)), [240.0, 696.0, 260.0, 1201.0]);
        app.end_row_drag();
        assert_eq!(kept(&app), [None, Some(696.0), Some(260.0), None]);
    }

    /// In a small window a drag keeps what it shows, and a bigger one brings back what the others had been.
    #[test]
    fn a_small_windows_squeeze_is_not_kept() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 1)]);
        app.set_layout(Preset::Horizontal);
        app.terminals.visible = false;
        app.toggle_graph();
        let (small, wide) = (Rect::new(0.0, 0.0, 1200.0, 800.0), Rect::new(0.0, 0.0, 2400.0, 1000.0));
        let before = laid_out(&mut app, small);
        assert!(widths(&before)[0] < 240.0);
        app.drag_row(SizeKey::GraphWidth, 15.0, &before);
        let held = widths(&laid_out(&mut app, small));
        app.end_row_drag();
        assert_eq!(widths(&laid_out(&mut app, small)), held, "no jump once it is let go of");
        assert_eq!(app.settings.sizes.horizontal_sidebar_width, None);
        assert_eq!(widths(&laid_out(&mut app, wide))[0], 240.0);
        assert!(app.row_preview.is_none());
        // Another layout has nothing of it either.
        let layout = laid_out(&mut app, small);
        app.drag_row(SizeKey::GraphWidth, 15.0, &layout);
        app.set_layout(Preset::Standard);
        let lengths = app.lengths(&app.shown_regions(), small.size());
        assert_eq!(lengths, app.settings.layout_sizes());
    }

    /// The graph's shortcut, pressed again in it, folds it, or where it cannot fold goes back to the list: it must not
    /// be found folded in the next layout.
    #[test]
    fn the_graph_does_not_fold_in_the_single_row() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 2)]);
        wait(&mut app, "the first look", |a| a.projects.iter().all(|p| p.has_loaded));
        app.set_layout(Preset::Horizontal);
        app.toggle_graph();
        assert!(!app.can_fold_graph());
        app.toggle_git_graph();
        assert_eq!(focused(&mut app), Some(ids::graph()));
        app.toggle_git_graph();
        assert_ne!(focused(&mut app), Some(ids::graph()));
        assert!(!app.settings.graph_folded);
        app.set_layout(Preset::Standard);
        assert!(app.graph_is_open());
        app.toggle_git_graph();
        app.focus = app.focus_request.take();
        app.toggle_git_graph();
        assert!(app.graph_folded(), "there it folds");
    }

    // The Git graph (#165).

    #[test]
    fn the_graph_is_pinned_folded_and_follows_the_project() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 3), ("blog", 2)]);
        let (shop, blog) = (app.projects[0].id, app.projects[1].id);
        wait(&mut app, "the first look", |a| a.projects.iter().all(|p| p.has_loaded));
        assert!(!app.shown_regions().contains(&Region::Graph), "until it is asked for");
        assert_eq!(app.drawn_regions(), Region::USUAL);

        app.toggle_graph();
        assert!(app.graph_docked() && app.graph_is_open());
        assert_eq!(app.focus_request, None, "the keyboard stays where it is");
        wait(&mut app, "shop's commits", |a| subjects(a) == ["shop 3", "shop 2", "shop 1"]);

        app.selected = Some(blog);
        frame(&mut app);
        assert_eq!(app.git_graph.project, Some(blog));
        assert!(!subjects(&app).iter().any(|s| s.starts_with("shop")), "never the other project's");
        wait(&mut app, "blog's commits", |a| subjects(a) == ["blog 2", "blog 1"]);

        // Folded it keeps its row and nothing else, and unfolds as tall as it was.
        app.drag_graph(410.0, 300.0, 120.0);
        app.set_graph_folded(true);
        frame(&mut app);
        assert!(app.graph_docked() && !app.graph_is_open());
        assert_eq!(app.layout_shape().rect(Region::Graph).unwrap().h, layout::VIEWER_HEADER);
        app.selected = Some(shop);
        frame(&mut app);
        assert_eq!(app.git_graph.project, Some(blog), "nothing is read for a folded graph");
        app.toggle_git_graph();
        assert!(app.graph_is_open(), "its shortcut opens it, in its place");
        assert_eq!(app.popup, None);
        assert_eq!(focused(&mut app), Some(ids::graph()));
        assert_eq!(app.layout_shape().rect(Region::Graph).unwrap().h, 410.0);
        wait(&mut app, "shop's commits again", |a| subjects(a) == ["shop 3", "shop 2", "shop 1"]);

        // Dragged to little more than its row it folds too, and keeps the height it had before.
        for height in [300.0, 180.0, 60.0] {
            app.drag_graph(height, 410.0, 120.0);
        }
        assert!(app.graph_folded());
        assert_eq!(app.settings.sizes.graph_height, 410.0);
        app.drag_graph(60.0, layout::VIEWER_HEADER, 120.0);
        assert_eq!(app.settings.sizes.graph_height, 410.0);
        app.drag_graph(200.0, layout::VIEWER_HEADER, 120.0);
        assert!(!app.graph_folded());
        assert_eq!(app.settings.sizes.graph_height, 200.0);

        app.toggle_graph();
        assert!(!app.graph_docked());
        app.toggle_git_graph();
        assert_eq!(app.popup, Some(Popup::GitGraph), "it drops down again");

        // From there the pin docks it, with what it shows.
        wait(&mut app, "the dropdown's commits", |a| subjects(a).len() == 3 && !a.git_graph.is_loading);
        app.toggle_graph();
        frame(&mut app);
        assert_eq!(app.popup, None);
        assert!(app.graph_is_open());
        assert_eq!((subjects(&app).len(), app.git_graph.is_loading), (3, false), "not read again");
        assert_eq!(focused(&mut app), Some(ids::graph()));
        app.remember_parts();
        assert!(app.settings.graph_visible, "there the next time, too");
    }

    /// Alone or with nothing below it, there is nothing to fold it for.
    #[test]
    fn a_graph_with_nothing_under_it_does_not_fold() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 1)]);
        app.toggle_graph();
        app.set_graph_folded(true);
        assert!(app.graph_folded());
        app.show_alone(Region::Graph);
        assert_eq!(app.shown_regions(), [Region::Graph]);
        assert!(!app.graph_folded() && !app.can_fold_graph());
        app.show_alone(Region::Graph);
        assert_eq!(app.shown_regions(), [Region::Sidebar, Region::List, Region::Viewer, Region::Graph], "back to what showed before");
        assert!(app.graph_folded());
        // The diff alone leaves out the graph, and brings it back.
        app.toggle_maximize_viewer();
        assert_eq!(app.shown_regions(), [Region::Viewer]);
        app.toggle_maximize_viewer();
        assert!(app.graph_docked());
        // Alone from the start: what comes back is the usual parts.
        app.panels_before_maximize = None;
        app.apply(&[Region::Viewer]);
        app.toggle_maximize_viewer();
        assert!(!app.graph_docked() && app.sidebar_visible && app.list_visible);
    }

    /// Out of the graph with the keyboard: hidden, folded, or with Escape.
    #[test]
    fn the_keyboard_leaves_a_graph_that_goes() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 1)]);
        app.toggle_graph();
        for id in [ids::graph(), ids::graph_branches(), ids::graph_search(), ids::graph_files()] {
            app.focus = Some(id);
            assert_eq!(app.keyboard_region(), Some(Region::Graph));
        }
        app.leave_graph();
        assert_eq!(focused(&mut app), Some(ids::list()));
        app.focus_docked_graph();
        assert_eq!(focused(&mut app), Some(ids::graph()));
        // Its shortcut, with the keyboard in it, folds it.
        app.toggle_git_graph();
        assert!(app.graph_folded());
        assert_eq!(focused(&mut app), Some(ids::list()));
        app.toggle_git_graph();
        assert!(app.graph_is_open());
        assert_eq!(focused(&mut app), Some(ids::graph()));
        app.toggle_graph();
        assert_ne!(focused(&mut app), Some(ids::graph()));
        // In the dropdown the keyboard is over the window, in none of its parts.
        app.toggle_git_graph();
        assert_eq!(focused(&mut app), Some(ids::graph()));
        assert_eq!(app.keyboard_region(), None);
    }

    /// A commit made elsewhere, in a terminal say, comes on top; what is picked stays picked.
    #[test]
    fn a_docked_graph_shows_new_commits_and_keeps_what_is_picked() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 3)]);
        let root = dir.path().join("shop");
        app.projects[0].start_watching();
        wait(&mut app, "the first look", |a| a.projects[0].has_loaded && a.projects[0].is_watched());
        app.toggle_graph();
        wait(&mut app, "shop's commits", |a| subjects(a).len() == 3 && !a.git_graph.refs.is_empty() && !a.git_graph.is_loading);
        let second = app.git_graph.rows[1].commit.hash.clone();
        app.git_graph.selected_commit_id = Some(second.clone());

        git(&root, &["commit", "-q", "--allow-empty", "-m", "shop 4"]);
        wait(&mut app, "the new commit", |a| subjects(a).first().is_some_and(|s| s == "shop 4"));
        assert_eq!(subjects(&app).len(), 4);
        assert_eq!(app.git_graph.selected_commit_id.as_deref(), Some(second.as_str()));

        // A commit checked out moves no branch.
        git(&root, &["checkout", "-q", "--detach", &second]);
        wait(&mut app, "HEAD on the commit", |a| a.git_graph.rows.iter().any(|r| r.commit.hash == second && r.commit.refs.iter().any(|r| r == "HEAD")));

        // The one picked is gone: the one HEAD is at takes its place.
        git(&root, &["checkout", "-q", "main"]);
        wait(&mut app, "main again", |a| a.git_graph.rows.first().is_some_and(|r| r.commit.refs.iter().any(|r| r.starts_with("HEAD -> "))));
        app.git_graph.selected_commit_id = Some(app.git_graph.rows[0].commit.hash.clone());
        git(&root, &["commit", "-q", "--amend", "--allow-empty", "-m", "shop 4, said better"]);
        wait(&mut app, "the amended commit", |a| subjects(a).first().is_some_and(|s| s == "shop 4, said better"));
        assert_eq!(subjects(&app).len(), 4);
        assert_eq!(app.git_graph.selected_commit_id, Some(app.git_graph.rows[0].commit.hash.clone()));
    }

    /// A change that comes while the commits are being read is not lost: they are read once more.
    #[test]
    fn a_change_while_the_graph_is_read_is_not_missed() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 3)]);
        app.toggle_graph();
        wait(&mut app, "shop's commits", |a| subjects(a).len() == 3 && !a.git_graph.is_loading);
        app.reload_git_graph();
        assert!(app.git_graph.is_loading);
        app.refresh_graph_if_moved();
        git(&dir.path().join("shop"), &["commit", "-q", "--allow-empty", "-m", "shop 4"]);
        wait(&mut app, "the new commit", |a| subjects(a).first().is_some_and(|s| s == "shop 4"));
    }

    /// Notifications of changes can be lost (#202), which is what a project nobody watches comes to: coming back to the
    /// window shows what changed all the same, and so do Refresh and the next look at the project's status.
    #[test]
    fn a_change_nobody_told_of_shows_in_a_docked_graph() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 2)]);
        let root = dir.path().join("shop");
        git(dir.path(), &["init", "-q", "--bare", "shop.git"]);
        git(&root, &["remote", "add", "origin", "../shop.git"]);
        git(&root, &["push", "-q", "-u", "origin", "main"]);
        git(&root, &["commit", "-q", "--allow-empty", "-m", "shop 3"]);
        app.toggle_graph();
        let main = |a: &App| a.git_graph.refs.iter().find(|r| r.name == "refs/heads/main").map(|r| (r.ahead, a.git_graph.unpushed.len()));
        app.projects[0].refresh();
        wait(&mut app, "one commit to push", |a| main(a) == Some((1, 1)) && a.projects[0].status.ahead == 1 && !a.projects[0].is_being_read());

        // Pushed in a terminal: HEAD stays where it is, and only the count goes.
        git(&root, &["push", "-q"]);
        app.projects[0].refresh();
        wait(&mut app, "nothing left to push", |a| main(a) == Some((0, 0)));

        // A branch made elsewhere changes nothing in the status.
        let lists = |a: &App, name: &str| a.git_graph.refs.iter().any(|r| r.short_name == name);
        git(&root, &["branch", "one"]);
        app.projects[0].forget_last_look();
        app.came_to_front();
        wait(&mut app, "the branch, back at the window", |a| lists(a, "one") && !a.projects[0].is_being_read());
        // Looked at a moment ago: not again.
        app.came_to_front();
        assert!(!app.projects[0].is_being_read());
        git(&root, &["branch", "two"]);
        app.refresh_current();
        wait(&mut app, "the branch, after Refresh", |a| lists(a, "two"));
    }

    // The docked graph in place of the Log's commits (#179).

    /// Commits `files`, each with a line of its own for this commit, and returns the commit.
    fn commit(root: &Path, subject: &str, files: &[&str]) -> String {
        for file in files {
            std::fs::write(root.join(file), format!("{subject}\n")).unwrap();
            git(root, &["add", file]);
        }
        git(root, &["commit", "-q", "-m", subject]);
        git::cmd(root, ["rev-parse", "HEAD"]).run_string().unwrap().trim().to_string()
    }

    /// The commit and the file whose diff is on screen.
    fn on_screen(app: &App) -> Option<(String, String)> {
        let request = app.viewer.request.as_ref()?;
        match &request.source {
            crate::core::diff::Source::Commit { hash, .. } => Some((hash.clone(), request.path.clone())),
            _ => None,
        }
    }

    /// A click on commits in the graph, the last of them with the others kept.
    fn pick(app: &mut App, hashes: &[&String]) {
        app.git_graph.selected_commit_id = hashes.last().map(|h| h.to_string());
        app.git_graph.selected_commit_ids = hashes.iter().map(|h| h.to_string()).collect();
        app.graph_commit_picked();
    }

    /// "shop" with a commit of cart.txt, one of menu.txt and price.txt, and one of cart.txt again, the graph docked.
    fn docked(dir: &Path) -> (App, [String; 3]) {
        let mut app = app_with(dir, &[("shop", 1), ("blog", 2)]);
        let root = dir.join("shop");
        let commits = [commit(&root, "Add a cart", &["cart.txt"]), commit(&root, "Add a menu", &["menu.txt", "price.txt"]), commit(&root, "Empty the cart", &["cart.txt"])];
        app.projects.iter_mut().for_each(Project::refresh);
        app.toggle_graph();
        let newest = commits[2].clone();
        wait(&mut app, "shop's commits", |a| subjects(a).len() == 4 && !a.git_graph.is_loading && a.projects[0].status.head_oid.as_ref() == Some(&newest));
        (app, commits)
    }

    #[test]
    fn a_commit_picked_in_a_docked_graph_shows_below_it() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, [cart, menu, empty]) = docked(dir.path());
        let shop = app.projects[0].id;
        assert_eq!(app.tab_on_top(shop), Some(ProjectTab::Changes), "nothing was picked yet");
        assert!(!app.shows_graph_details(), "the list below has them");

        pick(&mut app, &[&menu]);
        assert_eq!(app.focus_request, None, "the arrow keys go on through the commits");
        wait(&mut app, "the commit's first file", |a| on_screen(a) == Some((menu.clone(), "menu.txt".into())));
        assert_eq!(app.tab_on_top(shop), Some(ProjectTab::Log));
        assert!(app.graph_lists_log(shop));
        assert_eq!(app.projects[0].commit_files.len(), 2);
        // Read once, not again with each frame.
        let read = app.projects[0].commit_files.version();
        for _ in 0..20 {
            frame(&mut app);
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(app.projects[0].commit_files.version(), read);

        // Changes shows the local ones again, and the same commit is a click away.
        app.set_tab(ProjectTab::Changes);
        wait(&mut app, "the local change", |a| on_screen(a).is_none() && a.viewer.request.as_ref().is_some_and(|r| r.path == "notes.md"));
        assert_eq!(app.git_graph.selected_commit_id.as_ref(), Some(&menu));
        pick(&mut app, &[&menu]);
        assert_eq!(on_screen(&app), Some((menu.clone(), "menu.txt".into())));

        // Closed with its ×, the diff comes back with another click too.
        app.close_viewer_file();
        frame(&mut app);
        assert_eq!(on_screen(&app), None);
        pick(&mut app, &[&menu]);
        wait(&mut app, "the closed file", |a| on_screen(a) == Some((menu.clone(), "menu.txt".into())));

        // Enter goes down to its files, and Left or Escape back up.
        app.show_commit_in_log(menu.clone());
        assert_eq!(focused(&mut app), Some(ids::log_files()));
        app.focus_commits();
        assert_eq!(focused(&mut app), Some(ids::graph()));

        // Two of them: what they changed together.
        pick(&mut app, &[&cart, &menu]);
        wait(&mut app, "the files of both", |a| a.projects[0].commit_files.len() == 3);

        // Without the list, the graph has the details beside its commits, and a file picked there comes on screen.
        app.list_visible = false;
        assert!(app.shows_graph_details());
        pick(&mut app, &[&empty]);
        wait(&mut app, "its file", |a| on_screen(a) == Some((empty.clone(), "cart.txt".into())));
        pick(&mut app, &[&menu]);
        wait(&mut app, "its first file", |a| on_screen(a) == Some((menu.clone(), "menu.txt".into())));
        let price = app.projects[0].commit_files.iter().find(|f| f.path == "price.txt").cloned();
        app.show_commit_file_in_log(menu.clone(), price);
        assert_eq!(on_screen(&app), Some((menu.clone(), "price.txt".into())));
        assert!(!app.list_visible, "the list stays hidden");
    }

    /// What the Log shows and what is picked in the graph are the same commit, whichever moves.
    #[test]
    fn the_log_and_a_docked_graph_keep_to_the_same_commit() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, [cart, menu, empty]) = docked(dir.path());
        let (root, shop, blog) = (dir.path().join("shop"), app.projects[0].id, app.projects[1].id);
        app.projects[0].start_watching();
        wait(&mut app, "the watcher", |a| a.projects[0].is_watched());

        // Its tab brings up the commit picked in the graph.
        app.set_tab(ProjectTab::Log);
        assert_eq!(focused(&mut app), Some(ids::log_files()));
        wait(&mut app, "the newest commit", |a| on_screen(a) == Some((empty.clone(), "cart.txt".into())));

        // Amended, it makes way for the new one.
        git(&root, &["commit", "-q", "--amend", "-m", "Empty the cart for good"]);
        wait(&mut app, "the amended commit", |a| subjects(a).first().is_some_and(|s| s == "Empty the cart for good"));
        let amended = app.git_graph.rows[0].commit.hash.clone();
        wait(&mut app, "its file", |a| on_screen(a) == Some((amended.clone(), "cart.txt".into())));

        // Another project and back: the commit is still the one on screen.
        pick(&mut app, &[&cart]);
        wait(&mut app, "an older commit", |a| on_screen(a) == Some((cart.clone(), "cart.txt".into())));
        app.select(blog);
        wait(&mut app, "blog's commits", |a| subjects(a) == ["blog 2", "blog 1"]);
        app.select(shop);
        wait(&mut app, "shop's commits", |a| subjects(a).len() == 4 && !a.git_graph.is_loading);
        assert_eq!(app.git_graph.selected_commit_id.as_ref(), Some(&cart));
        assert_eq!(app.projects[0].selected_commit_id.as_ref(), Some(&cart));

        // Folded, the Log lists the commits itself, and what is picked there is picked in the graph once it opens.
        app.set_graph_folded(true);
        frame(&mut app);
        assert!(!app.graph_lists_log(shop));
        assert_eq!(on_screen(&app), Some((cart.clone(), "cart.txt".into())), "what was being read stays");
        app.projects[0].selected_commit_id = Some(menu.clone());
        app.projects[0].selected_commit_ids = [menu.clone()].into_iter().collect();
        app.projects[0].load_log(true, 0, None);
        wait(&mut app, "the Log's own commits", |a| a.projects[0].commits.len() == 4);
        app.set_graph_folded(false);
        frame(&mut app);
        assert_eq!(app.git_graph.selected_commit_id.as_ref(), Some(&menu));
        assert_eq!(app.projects[0].selected_commit_id.as_ref(), Some(&menu));

        // One the graph does not list shows all the same, with nothing picked in the graph.
        app.projects[0].selected_commit_id = Some(cart.clone());
        app.git_graph.rows.retain(|r| r.commit.hash != cart);
        app.mark_in_docked_graph(&cart);
        frame(&mut app);
        assert_eq!((app.git_graph.selected_commit_id.as_ref(), app.projects[0].selected_commit_id.as_ref()), (None, Some(&cart)));
    }

    /// Other branches, a search, more commits than are read at once: the Log goes with what was asked for, and otherwise
    /// keeps what it shows.
    #[test]
    fn the_log_goes_with_a_branch_or_a_search_in_a_docked_graph() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, [cart, menu, empty]) = docked(dir.path());
        let (root, shop) = (dir.path().join("shop"), app.projects[0].id);
        git(&root, &["branch", "old", &cart]);
        app.reload_git_graph();
        wait(&mut app, "the new branch", |a| a.git_graph.refs.iter().any(|r| r.short_name == "old") && !a.git_graph.is_loading);
        app.set_tab(ProjectTab::Log);
        pick(&mut app, &[&menu]);
        wait(&mut app, "the commit's file", |a| on_screen(a) == Some((menu.clone(), "menu.txt".into())));

        // A branch that does not have it: its newest commit.
        let branch = |app: &App, name: &str| app.git_graph.branch_rows().into_iter().find(|r| r.id.ends_with(name)).unwrap();
        let old = branch(&app, "refs/heads/old");
        app.pick_branch_row(&old);
        wait(&mut app, "the branch's tip", |a| on_screen(a) == Some((cart.clone(), "cart.txt".into())));
        let all = app.git_graph.branch_rows().into_iter().find(|r| r.id == "scope:all").unwrap();
        app.pick_branch_row(&all);
        wait(&mut app, "every branch", |a| subjects(a).len() == 4 && !a.git_graph.is_loading && on_screen(a) == Some((empty.clone(), "cart.txt".into())));

        // What a search finds, the first of it unless the commit is one of them.
        app.git_graph.query.set_text("cart");
        app.graph_filter_changed(false);
        wait(&mut app, "the two of the cart", |a| subjects(a).len() == 2 && on_screen(a) == Some((empty.clone(), "cart.txt".into())));
        app.git_graph.query.set_text("add a menu");
        app.graph_filter_changed(true);
        wait(&mut app, "the one of the menu", |a| subjects(a).len() == 1 && on_screen(a) == Some((menu.clone(), "menu.txt".into())));
        app.git_graph.query.set_text("");
        app.graph_filter_changed(true);
        wait(&mut app, "all of them again", |a| subjects(a).len() == 4 && !a.git_graph.is_loading);
        assert_eq!(on_screen(&app), Some((menu.clone(), "menu.txt".into())), "the one picked is listed there too");

        // Read only as far as above it, the graph lets go of it, and the Log shows it all the same.
        app.git_graph.rows.retain(|r| r.commit.hash == empty);
        app.mark_in_docked_graph(&menu);
        assert_eq!(app.git_graph.selected_commit_id, None);
        for _ in 0..5 {
            frame(&mut app);
        }
        assert_eq!(on_screen(&app), Some((menu.clone(), "menu.txt".into())));
        app.reload_git_graph();
        wait(&mut app, "the commits again", |a| subjects(a).len() == 4 && !a.git_graph.is_loading);
        assert_eq!((app.git_graph.selected_commit_id.clone(), on_screen(&app)), (None, Some((menu.clone(), "menu.txt".into()))), "nor does the list move");
        assert_eq!(app.projects[0].selected_commit_id.as_ref(), Some(&menu));
        assert!(app.graph_lists_log(shop));
    }

    /// Pinned from the dropdown, the graph takes over from the Log only with a commit picked in it.
    #[test]
    fn pinning_the_dropdown_keeps_the_commit_the_log_shows() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, [cart, menu, empty]) = docked(dir.path());
        let shop = app.projects[0].id;
        app.toggle_graph();
        app.set_tab(ProjectTab::Log);
        wait(&mut app, "the Log's commits", |a| a.projects[0].commits.len() == 4);
        app.projects[0].selected_commit_id = Some(cart.clone());
        app.projects[0].selected_commit_ids = [cart.clone()].into_iter().collect();
        app.commit_selection_changed(shop);
        wait(&mut app, "the commit's file", |a| on_screen(a) == Some((cart.clone(), "cart.txt".into())));

        app.toggle_git_graph();
        wait(&mut app, "the dropdown", |a| subjects(a).len() == 4 && !a.git_graph.is_loading && a.git_graph.selected_commit_id.as_ref() == Some(&empty));
        assert_eq!(on_screen(&app), Some((cart.clone(), "cart.txt".into())), "the dropdown leaves the Log alone");
        app.toggle_graph();
        frame(&mut app);
        assert!(app.graph_lists_log(shop));
        assert_eq!((app.git_graph.selected_commit_id.as_ref(), app.projects[0].selected_commit_id.as_ref()), (Some(&cart), Some(&cart)));

        app.toggle_graph();
        app.toggle_git_graph();
        wait(&mut app, "the dropdown again", |a| subjects(a).len() == 4 && !a.git_graph.is_loading);
        app.git_graph.selected_commit_id = Some(menu.clone());
        app.git_graph.selected_commit_ids = [menu.clone()].into_iter().collect();
        app.graph_commit_picked();
        assert_eq!(app.projects[0].selected_commit_id.as_ref(), Some(&cart), "nor does a click in it");
        app.toggle_graph();
        wait(&mut app, "what was picked in it", |a| on_screen(a) == Some((menu.clone(), "menu.txt".into())));

        // With the message alone below it, there is nothing to go down to.
        app.settings.log_details = super::super::settings::LogDetails::Message;
        app.show_commit_in_log(menu.clone());
        assert_eq!(focused(&mut app), Some(ids::graph()));
        // Escape goes on to the diff, and the Log's shortcut hides the list.
        app.leave_graph();
        assert_eq!(focused(&mut app), Some(ids::canvas()));
        app.toggle_tab(ProjectTab::Log);
        assert_eq!(focused(&mut app), Some(ids::graph()));
        app.focus = Some(ids::graph());
        app.toggle_tab(ProjectTab::Log);
        assert!(!app.list_visible);
    }

    /// The first push of a repository sends every commit there is: the graph lists them, all of them picked.
    #[test]
    fn commits_to_push_are_picked_in_a_docked_graph() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, [cart, menu, empty]) = docked(dir.path());
        let shop = app.projects[0].id;
        let review = |hashes: &[&String], exclude: Option<&String>| super::super::push_review::PushedCommits {
            hashes: hashes.iter().map(|h| h.to_string()).collect(),
            include: "HEAD".into(),
            exclude: exclude.cloned(),
            include_title: "main".into(),
            target: "origin/main".into(),
            push: None,
        };
        let first = app.git_graph.rows[3].commit.hash.clone();
        app.show_pushed_commits(review(&[&empty, &menu, &cart, &first], None), shop);
        assert!(app.graph_lists_log(shop));
        wait(&mut app, "all of them", |a| a.git_graph.selected_commit_ids.len() == 4 && a.projects[0].commit_files.len() >= 3);
        for _ in 0..5 {
            frame(&mut app);
        }
        assert_eq!((app.projects[0].selected_commit_ids.len(), app.projects[0].picked_commits().len()), (4, 4));

        // Fewer of them, and the Log lists those alone. Pushed, they are picked among all the others.
        app.show_pushed_commits(review(&[&empty, &menu], Some(&cart)), shop);
        assert!(!app.graph_lists_log(shop));
        wait(&mut app, "the two to push", |a| a.projects[0].commits.len() == 2 && a.projects[0].selected_commit_ids.len() == 2);
        app.end_pushed_commits(shop);
        frame(&mut app);
        assert!(app.graph_lists_log(shop));
        assert_eq!(app.git_graph.selected_commit_ids, [empty.clone(), menu.clone()].into_iter().collect());
        assert_eq!(app.projects[0].picked_commits().len(), 2);
    }

    /// The commits the graph does not tell apart stay the Log's, and all of them can.
    #[test]
    fn a_files_history_is_listed_below_a_docked_graph() {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, [cart, menu, empty]) = docked(dir.path());
        let shop = app.projects[0].id;
        app.show_history_of_path("cart.txt", shop);
        assert!(!app.graph_lists_log(shop) && !app.graph_has_log(shop));
        assert_eq!(focused(&mut app), Some(ids::list()));
        wait(&mut app, "the file's commits", |a| a.projects[0].commits.iter().map(|c| &c.hash).eq([&empty, &cart]));
        // Its × leads back to the commit picked in the graph.
        app.end_history();
        wait(&mut app, "the graph's commit", |a| a.graph_lists_log(shop) && on_screen(a) == Some((empty.clone(), "cart.txt".into())));

        // So does a pick in the graph, while the file's commits are still being read too.
        app.show_history_of_path("cart.txt", shop);
        pick(&mut app, &[&menu]);
        wait(&mut app, "the commit's file", |a| on_screen(a) == Some((menu.clone(), "menu.txt".into())));
        assert!(app.projects[0].history.is_none());
        wait(&mut app, "the branch's commits", |a| a.projects[0].commits.len() == 4);

        // Asked for, the list is there too, with the commit it showed.
        app.toggle_log_list_with_graph();
        assert!(app.graph_has_log(shop) && !app.graph_lists_log(shop));
        assert_eq!(focused(&mut app), Some(ids::list()));
        assert_eq!(app.projects[0].selected_commit_id.as_ref(), Some(&menu));
        app.projects[0].selected_commit_id = Some(cart.clone());
        app.toggle_log_list_with_graph();
        frame(&mut app);
        assert_eq!(app.git_graph.selected_commit_id.as_ref(), Some(&cart), "what the list had picked");
        assert_eq!(app.projects[0].selected_commit_id.as_ref(), Some(&cart));

        // One of them asked for shows alone, though it was picked together with another before.
        pick(&mut app, &[&cart, &empty]);
        assert_eq!(app.projects[0].picked_commits().len(), 2);
        let history = super::super::project::HistoryFilter { path: "cart.txt".into(), lines: None, rev: "HEAD".into(), folder: false };
        app.show_history(history, shop, Some(cart.clone()));
        wait(&mut app, "that commit's file", |a| a.projects[0].commits.len() == 2 && on_screen(a) == Some((cart.clone(), "cart.txt".into())));
        assert!(app.projects[0].picked_commits().is_empty());
    }

    // The file tree as a tab (#167).

    #[test]
    fn the_file_tree_moves_between_the_sidebar_and_the_list() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 1)]);
        let shop = app.projects[0].id;
        wait(&mut app, "the first look", |a| a.projects[0].has_loaded);
        assert!(app.tree_shows() && !app.shows_files_tab(shop));
        assert_eq!(app.tab_on_top(shop), Some(ProjectTab::Changes));

        app.set_tree_in_list(true);
        assert!(app.shows_files_tab(shop) && app.tree_shows(), "it shows where it went");
        assert_eq!(app.tab_on_top(shop), None);
        app.focus = Some(ids::tree());
        assert_eq!(app.keyboard_region(), Some(Region::List));
        app.set_tab(ProjectTab::Changes);
        assert!(!app.shows_files_tab(shop) && !app.tree_shows());
        assert_eq!(app.tab_on_top(shop), Some(ProjectTab::Changes));

        // Alt+1 brings it up, also with the list hidden, and pressed in it hides the list.
        app.list_visible = false;
        assert!(!app.tree_shows());
        app.toggle_file_tree();
        assert!(app.list_visible && app.shows_files_tab(shop));
        assert_eq!(focused(&mut app), Some(ids::tree()));
        app.toggle_file_tree();
        assert!(!app.list_visible && app.sidebar_visible);
        // The list's own way back brings back what it showed.
        app.focus_list();
        assert!(app.tree_shows());
        assert_eq!(focused(&mut app), Some(ids::tree()));

        // Whatever brings the Log or Changes up puts it away, the tab under it too.
        app.toggle_tab(ProjectTab::Changes);
        assert!(app.list_visible && !app.shows_files_tab(shop));
        app.focus_tree();
        app.show_folder_history("docs", shop);
        assert_eq!(app.tab_on_top(shop), Some(ProjectTab::Log));
        // With the sidebar hidden, too: the tab is no part of it.
        app.focus_tree();
        app.sidebar_visible = false;
        assert!(app.tree_shows());

        app.set_tree_in_list(false);
        assert!(app.sidebar_visible && app.tree_shows() && !app.shows_files_tab(shop));
    }

    /// The viewer goes from a file picked in the tree to what the tab picked shows, though the tab under it was that one.
    #[test]
    fn leaving_the_files_tab_shows_the_lists_own_file_again() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(dir.path(), &[("shop", 1)]);
        let shop = app.projects[0].id;
        let root = dir.path().join("shop");
        std::fs::write(root.join("a.txt"), "one\n").unwrap();
        git(&root, &["add", "a.txt"]);
        git(&root, &["commit", "-q", "-m", "Add a", "--", "a.txt"]);
        app.projects[0].refresh();
        wait(&mut app, "the changes", |a| a.projects[0].changes().iter().map(|c| c.path.as_str()).collect::<Vec<_>>() == ["notes.md"]);
        let shown = |a: &App| a.viewer.request.as_ref().map(|r| r.path.clone());
        app.set_tree_in_list(true);
        app.browse("a.txt".into(), shop, None);
        assert_eq!(shown(&app).as_deref(), Some("a.txt"));
        app.set_tab(ProjectTab::Changes);
        assert_eq!(app.projects[0].browsed_path, None);
        for _ in crate::patience() {
            frame(&mut app);
            app.sync_viewer();
            if shown(&app).as_deref() == Some("notes.md") {
                return;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("the viewer still shows {:?}", shown(&app));
    }
}
