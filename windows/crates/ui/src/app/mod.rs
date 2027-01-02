//! The app: its state, the work it runs in the background, and every view.
//!
//! `App` is the store: the project list, the viewer, the popups and the dialogs. Models that run work in the
//! background (the viewer, each project) own their jobs and report back through events, which the app drains every
//! frame; views are functions that draw the state and change it directly.

pub mod add_paths;
pub mod ai_actions;
pub mod annotation_menu;
pub mod auto_fetch;
pub mod branch_actions;
pub mod clone_actions;
pub mod codex_turns;
pub mod change_tree;
pub mod command_watch;
pub mod commands;
pub mod commit_actions;
pub mod dialog;
pub mod editor_actions;
pub mod edits;
pub mod file_details;
pub mod file_tree;
pub mod file_marks;
pub mod file_window;
pub mod git_flow;
pub mod git_graph;
pub mod group_changes;
pub mod history_actions;
pub mod history_edit_actions;
pub mod jobs;
pub mod keymap;
pub mod launch;
pub mod layout_actions;
pub mod line_endings;
pub mod line_marks;
pub mod listing;
pub mod partial;
pub mod patch_actions;
pub mod polling;
pub mod project;
pub mod project_drop;
pub mod project_groups;
pub mod project_icons;
pub mod one_folder;
pub mod overwriting;
pub mod only_conflicts;
pub mod project_names;
pub mod project_order;
pub mod project_folding;
pub mod project_picks;
pub mod project_scripts;
pub mod project_tabs;
pub mod project_tree;
pub mod pull_ways;
pub mod push_review;
pub mod push_targets;
pub mod ref_actions;
pub mod remote_actions;
pub mod search;
pub mod settings;
pub mod ssh_projects;
pub mod stash_actions;
pub mod staging_actions;
pub mod worktrees;
pub mod terminal;
pub mod terminal_request;
pub mod folder_comparison;
pub mod text_comparison;
pub mod files_apart;
pub mod fold_all;
pub mod file_filter;
pub mod compared_authors;
pub mod feature_tips;
pub mod themes;
pub mod update;
pub mod three_panes;
pub mod viewer;
pub mod viewer_tabs;

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use change_tree::ChangeRow;
use dialog::DialogRequest;
use file_tree::TreeRow;
use jobs::Jobs;
use project::{Project, ProjectEvent, ProjectId, ProjectTab, WorktreesStamp};
use settings::{Appearance, Settings};
use files_apart::FileList;
use viewer::{Viewer, ViewerEvent};

use crate::core::diff::{DiffRequest, Source};
use crate::core::git::{self, FileChange};
use crate::core::lang::l;
use crate::core::lf;
use crate::core::markdown::SpanKind;
use crate::geom::Point;
use crate::markdown::MarkdownMode;
use crate::platform::{OpeningSize, Platform, Program, WindowPlace};
use crate::theme::Theme;
use crate::ui::{Id, Ui};

/// Something to run with the whole app, handed back by a model that cannot reach it.
pub type AppCallback = Box<dyn FnOnce(&mut App)>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Popup {
    QuickOpen,
    FindInPath,
    GoToLine,
    /// The headings of the Markdown file on screen (#42).
    Outline,
    /// Every marked file and line of the project (#221).
    Marks,
    Keymap,
    Settings,
    /// Branches and the commit graph, dropped down from the branch button.
    GitGraph,
    /// A question or notice (`App::dialog`).
    Dialog,
}

/// What the outline popup shows: the headings it opened with, those the filter keeps, and the one picked.
#[derive(Default)]
pub struct OutlinePopup {
    pub field: crate::text_field::TextField,
    pub entries: Vec<viewer::OutlineEntry>,
    /// Indexes into `entries` of the headings that hold every word typed.
    pub shown: Vec<usize>,
    pub selected: usize,
    pub scroll: crate::widgets::Scroll,
    /// Scroll the picked row into view at the next draw.
    pub reveal: bool,
}

/// The widgets the app moves the keyboard to by name.
pub mod ids {
    use crate::ui::Id;

    pub fn canvas() -> Id {
        Id::new("canvas")
    }
    /// The rendered view of a Markdown file (#42), which shows in the canvas's place or beside it.
    pub fn markdown() -> Id {
        Id::new("markdown")
    }
    pub fn tree() -> Id {
        Id::new("tree")
    }
    pub fn list() -> Id {
        Id::new("list")
    }
    pub fn log_files() -> Id {
        Id::new("log-files")
    }
    pub fn commit_message() -> Id {
        Id::new("commit-message")
    }
    pub fn find_field() -> Id {
        Id::new("find-field")
    }
    /// The sidebar's search over the projects.
    pub fn project_search() -> Id {
        Id::new("project-search")
    }
    /// The projects' list in the sidebar (#132): arrows, Enter, and typing to search.
    pub fn projects() -> Id {
        Id::new("projects-list")
    }
    /// The query field of whichever popup is open.
    pub fn popup_field() -> Id {
        Id::new("popup-field")
    }
    /// A popup without a field (Settings): it holds the keyboard so nothing under it answers a key.
    pub fn popup() -> Id {
        Id::new("popup")
    }
    pub fn graph() -> Id {
        Id::new("git-graph")
    }
    pub fn graph_branches() -> Id {
        Id::new("git-graph-branches")
    }
    /// The files of the commit picked in the graph, and its message, which is read only.
    pub fn graph_files() -> Id {
        Id::new("graph-details-files")
    }
    pub fn graph_message() -> Id {
        Id::new("graph-details-text")
    }
    /// The filter over the graph's branches, and the search box over its commits (#78).
    pub fn graph_filter() -> Id {
        Id::new("graph-branch-filter")
    }
    pub fn graph_search() -> Id {
        Id::new("graph-search")
    }
    /// Whether the keyboard is in the Git graph, with it at `id`.
    pub fn is_graph(id: Id) -> bool {
        [graph(), graph_branches(), graph_files(), graph_message(), graph_filter(), graph_search()].contains(&id)
    }
    pub fn dialog() -> Id {
        Id::new("dialog")
    }
    /// A terminal pane's keyboard focus.
    pub fn terminal(id: crate::terminal::SessionId) -> Id {
        Id::new("terminal").with(id)
    }
}

/// A button offered next to a toast, e.g. "Undo".
pub struct ToastAction {
    pub title: String,
    pub handler: AppCallback,
}

pub struct Toast {
    pub text: String,
    pub action: Option<ToastAction>,
    pub until: Instant,
}

/// A context menu, or a menu dropped down from a button.
pub struct Menu {
    /// Where it opens (window coordinates, its top left).
    pub at: Point,
    pub items: Vec<MenuItem>,
    pub hovered: Option<usize>,
    /// How far a menu taller than the window is scrolled.
    pub scroll: crate::widgets::Scroll,
    /// An item to bring into view on the next frame: the one the keyboard moved to, or the current choice.
    pub reveal: Option<usize>,
    /// Opened from inside a dialog: it sits over the dialog, and goes when the dialog does (#45).
    pub over_dialog: bool,
    /// Where its bottom goes when there is no room below: the top of the button it drops from, so that it does not
    /// cover the button. None: `at`, as for a menu at the pointer.
    pub above: Option<f32>,
    /// The menu open beside one of its items (#210), by the item's place.
    pub sub: Option<(usize, Box<Menu>)>,
    /// The item the pointer came to, and when: once it has rested there, its menu opens, and one open beside another goes.
    pub going: Option<(usize, Instant)>,
}

impl Menu {
    pub fn new(at: Point, items: Vec<MenuItem>) -> Self {
        Menu {
            at,
            items,
            hovered: None,
            scroll: Default::default(),
            reveal: None,
            over_dialog: false,
            above: None,
            sub: None,
            going: None,
        }
    }
}

/// "Copy Path" and "Copy Relative Path", as VS Code has them, for files of the repository at `root` (#124).
pub fn copy_path_items(paths: Vec<String>, root: PathBuf) -> Vec<MenuItem> {
    let relative = paths.clone();
    vec![
        MenuItem::new(l("Copy Path", "复制路径"), move |app| app.copy_paths(&paths, Some(&root))),
        MenuItem::new(l("Copy Relative Path", "复制相对路径"), move |app| app.copy_paths(&relative, None)),
    ]
}

pub struct MenuItem {
    pub title: String,
    pub shortcut: String,
    pub enabled: bool,
    pub checked: bool,
    pub separator: bool,
    pub action: Option<AppCallback>,
    /// What the menu that opens beside it has (#210), made each time it opens; in place of an action.
    pub submenu: Option<Submenu>,
}

pub type Submenu = std::rc::Rc<dyn Fn(&mut App) -> Vec<MenuItem>>;

impl MenuItem {
    /// An item with a menu of its own, which opens beside it once the pointer rests on it.
    pub fn with_menu(title: impl Into<String>, items: impl Fn(&mut App) -> Vec<MenuItem> + 'static) -> Self {
        MenuItem { action: None, submenu: Some(std::rc::Rc::new(items)), ..Self::new(title, |_| {}) }
    }

    pub fn new(title: impl Into<String>, action: impl FnOnce(&mut App) + 'static) -> Self {
        MenuItem { title: title.into(), shortcut: String::new(), enabled: true, checked: false, separator: false, action: Some(Box::new(action)), submenu: None }
    }

    pub fn separator() -> Self {
        MenuItem { title: String::new(), shortcut: String::new(), enabled: false, checked: false, separator: true, action: None, submenu: None }
    }

    pub fn disabled(mut self, disabled: bool) -> Self {
        self.enabled = !disabled;
        self
    }

    pub fn checked(mut self, checked: bool) -> Self {
        self.checked = checked;
        self
    }

    pub fn shortcut(mut self, shortcut: impl Into<String>) -> Self {
        self.shortcut = shortcut.into();
        self
    }
}

/// What the app needs the window or the system for, done at the end of the frame.
pub enum PlatformRequest {
    PickFolder { title: String, then: Box<dyn FnOnce(&mut App, PathBuf)> },
    /// One or several folders at once (#227), the picker opening in `folder`.
    PickFolders { title: String, folder: Option<PathBuf>, then: Box<dyn FnOnce(&mut App, Vec<PathBuf>)> },
    /// The folder picker, opening in a folder (#112).
    PickFolderIn { title: String, folder: PathBuf, then: Box<dyn FnOnce(&mut App, PathBuf)> },
    /// A file of one kind; the picker opens in `folder`.
    PickFile { title: String, folder: Option<PathBuf>, kind: crate::platform::FileKind, then: Box<dyn FnOnce(&mut App, PathBuf)> },
    /// Files of any kind, one or `several` at once (#174); the picker opens in `folder`.
    PickFiles { title: String, folder: Option<PathBuf>, several: bool, then: Box<dyn FnOnce(&mut App, Vec<PathBuf>)> },
    SaveFile { title: String, name: String, kind: crate::platform::FileKind, then: Box<dyn FnOnce(&mut App, PathBuf)> },
    /// The save dialog, starting in a folder.
    SaveFileIn { title: String, folder: Option<PathBuf>, name: String, kind: crate::platform::FileKind, then: Box<dyn FnOnce(&mut App, PathBuf)> },
    /// Writes a PDF file, then says how that went.
    WritePdf { path: PathBuf, document: Box<dyn crate::platform::PdfDocument>, then: Box<dyn FnOnce(&mut App, Result<(), String>)> },
    /// A Markdown page written as HTML; its diagrams' text is measured as the screen's is.
    WriteHtml { path: PathBuf, document: Box<crate::markdown::export::MarkdownExport>, then: Box<dyn FnOnce(&mut App, Result<(), String>)> },
    OpenFolder(PathBuf),
    /// A folder's repositories in a window of their own, or a file.
    NewWindow(PathBuf),
    /// Folders for the main window's project list, or a file to show in its repository there.
    InMainWindow(Vec<PathBuf>),
    /// Two texts to compare, in a window of their own (#135); the files they are read from, if they are files (#174).
    NewTextComparison(Vec<PathBuf>),
    /// A window that compares two folders (#146), those named if they were chosen already.
    NewFolderComparison(Vec<PathBuf>),
    /// The turns of Codex's that changed a file (#206), in a window of their own: the project's folder, and the file in it.
    NewCodexTurns(PathBuf, String),
    OpenUrl(String),
    Reveal(PathBuf),
    Copy(String),
    /// Files themselves onto the clipboard, as Explorer's Ctrl+C does.
    CopyFiles(Vec<PathBuf>),
    /// Flash the taskbar button: a terminal rang while DiffCode was behind other windows.
    Attention,
    /// Drag these files out of the window.
    DragFiles(Vec<PathBuf>),
    Quit,
}

/// One rollback or delete that can still be taken back.
pub struct UndoItem {
    /// What it changed in each project: one, or several for a group's list (#32), all taken back at once.
    pub parts: Vec<UndoPart>,
    /// What it was, for the toast: "Rolled back 3 files".
    pub summary: String,
}

pub struct UndoPart {
    pub record: crate::core::working_tree::Record,
    pub project: ProjectId,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecentFile {
    pub project: ProjectId,
    pub path: String,
}

pub struct App {
    pub settings: Settings,
    /// The combined colour scheme and theme previews.
    pub themes: themes::Themes,
    pub viewer: Viewer,
    pub projects: Vec<Project>,
    pub selected: Option<ProjectId>,
    /// The group whose repositories' changes the list column shows together (#32); the current project is then the
    /// one of them the viewer shows a file of.
    pub selected_group: Option<PathBuf>,
    /// The group's list: the row picked, every row selected, the repositories folded, the filter.
    pub group_selection: Option<String>,
    pub group_selected_ids: HashSet<String>,
    pub group_folds: fold_all::SearchedFolds,
    pub group_filter: crate::text_field::TextField,
    /// "Show Only Flagged Files" was clicked over a group's list (#221): `group_shows_only_marked` says whether there are any.
    pub group_only_marked: bool,
    /// The message under each group's list, by its folder's key.
    pub group_messages: HashMap<String, crate::text_field::TextField>,
    pub is_group_committing: bool,
    /// The AI writing commit messages (#35), while it runs: one for every box that asked (#161).
    pub message_generations: Vec<ai_actions::MessageGeneration>,
    /// What the AI's runs have to ask or to report, each with its run, until nothing else is asked (#161).
    waiting_questions: VecDeque<(u64, AppCallback)>,
    /// Commits' whole messages, for their cards (#55); None while one is read.
    pub commit_messages: HashMap<String, Option<String>>,
    next_project_id: ProjectId,
    /// The work tree that was selected when DiffCode last quit, until git lists it again.
    awaited_selection: Option<PathBuf>,
    pub jobs: Jobs<App>,
    /// Fetches every project's remotes now and then (#51).
    pub auto_fetch: auto_fetch::AutoFetch,
    pub popup: Option<Popup>,
    /// A question was asked while the Git graph was open (#84): the graph stays under it, and comes back when it is
    /// answered.
    pub graph_under_dialog: bool,
    pub sidebar_visible: bool,
    pub list_visible: bool,
    /// The viewer's own switch (#43): hidden, the other parts share its room.
    pub viewer_visible: bool,
    /// The Git graph is docked over the list and the viewer (#165).
    pub graph_visible: bool,
    /// The project the docked graph was read for; None while it is not open.
    pub(crate) docked_graph: Option<ProjectId>,
    /// The widths a drag in the horizontal plan is showing (#233).
    pub(crate) row_preview: Option<layout_actions::RowPreview>,
    /// The floor plans dropped from the switches' last button, under that button (#43).
    pub layout_picker: Option<crate::geom::Rect>,
    pub toast: Option<Toast>,
    pub dialog: Option<DialogRequest>,
    pub dialog_focus: bool,
    pub menu: Option<Menu>,
    /// The repositories being cloned (#196), in the order they were asked for.
    pub clones: Vec<clone_actions::CloneJob>,
    pub memory_mb: f64,
    memory_read: Option<Instant>,
    pub recent: Vec<RecentFile>,
    /// Rollbacks and deletes that can still be undone, oldest first.
    pub undo_stack: Vec<UndoItem>,
    /// One edit at a time: a second click while git is still working is ignored.
    pub is_applying_edit: bool,
    /// Ticks on new files waiting to be carried out (`set_tracked`), and whether one is under way.
    pub tracking: std::collections::VecDeque<staging_actions::TrackingTick>,
    pub tracking_busy: bool,
    pub requests: Vec<PlatformRequest>,
    /// Where the keyboard goes at the start of the next frame.
    pub focus_request: Option<Id>,
    /// A file tree row being dragged inside the tree (#81).
    pub tree_drag: Option<file_tree::TreeDrag>,
    /// The projects as tabs along the top (#64): the row's state.
    pub tabs: project_tabs::TabsState,
    /// This window compares two folders (#146), and has no projects; None for every other.
    pub folders: Option<folder_comparison::Folders>,
    /// This window shows one file, and has no projects; None for every other.
    pub file_window: Option<file_window::FileWindow>,
    /// This window lists the turns of Codex's that changed a file (#206), and has no projects either; None for every other.
    pub codex_turns: Option<codex_turns::CodexTurns>,
    /// Where Codex keeps its records.
    pub codex_home: PathBuf,
    /// How large the window came up, in points.
    opened_size: Option<(i32, i32)>,
    /// Files being copied over those of the other side of a comparison (#201).
    pub overwriting: Option<std::sync::Arc<crate::core::folder_comparison::Progress>>,
    /// Closing was asked for meanwhile: once that is done, or undone.
    closes_after_edit: bool,
    /// The row of files open above the viewer (#120).
    pub viewer_strip: viewer_tabs::StripState,
    /// The height of that row this frame (0 without it).
    pub tabs_height: f32,
    /// The widget with the keyboard, as of the start of this frame.
    pub focus: Option<Id>,
    /// Where the keyboard was before a popup opened, to give it back.
    focus_before_popup: Option<Id>,
    /// What showed before a part was shown alone (#43), to put it back.
    panels_before_maximize: Option<Vec<crate::layout::Region>>,
    /// The change under the pointer when the viewer's context menu opened.
    pub context_hunk: Option<usize>,
    pub system_dark: bool,
    pub window_visible: bool,
    started: bool,
    pub go_to_line: crate::text_field::TextField,
    pub outline: OutlinePopup,
    pub marks: line_marks::MarksPopup,
    /// Marked lines (#221) went along with typing: they are saved with the file.
    line_marks_unsaved: bool,
    /// What fetches pictures on the web for Markdown pages, asked of the platform the first time it is needed.
    picture_fetcher: Option<Option<crate::platform::HttpBytes>>,
    /// What asks GitHub for authors' pictures (#82), and what to wake when one arrives; set at the first frame.
    pub avatar_web: Option<Option<(crate::platform::HttpBytes, crate::platform::Waker)>>,
    /// What reaches the AI service (#123); set at the first frame.
    pub ai_web: Option<ai_actions::AiWeb>,
    pub settings_open_section: usize,
    pub quick_open: search::QuickOpen,
    pub find_in_path: search::FindInPath,
    pub git_graph: git_graph::GitGraph,
    /// The branches of the projects whose graph was open before, the last one at the end (#162).
    read_branches: Vec<(ProjectId, git_graph::ReadBranches)>,
    pub terminals: terminal::Terminals,
    /// Where each project's branch label sits in the sidebar, for the Git graph to hang from.
    pub branch_label_anchors: HashMap<ProjectId, Point>,
    /// When Shift was last pressed on its own, for double Shift.
    pub last_shift: Option<Instant>,
    /// A clipboard command picked in a menu, for the canvas to run where the clipboard is.
    pub pending_clipboard: Option<ClipboardCommand>,
    /// The keymap reference's filter.
    pub keymap_filter: crate::text_field::TextField,
    /// The command whose new shortcut the keymap is waiting for (#74).
    pub keymap_recording: Option<&'static str>,
    /// Each command's keys as tooltips show them, for the user's shortcuts they were worked out for.
    pub keymap_labels: std::cell::RefCell<Option<keymap::Labels>>,
    /// The user agreed to quit and lose what could not be saved.
    pub quit_confirmed: bool,
    /// Quitting waits for the writes to other computers still on their way (#13), until then at the latest.
    quit_after_remote_writes: Option<Instant>,
    /// Quitting waited once for those writes: the next try asks about any that were answered no.
    waited_for_remote_writes: bool,
    /// The window is closing: its shells are ending, which is no reason to forget that the terminals were shown (#40).
    closing: bool,
    /// No Git was found on this computer: a project that needs it shows how to get it (`needs_missing_git`).
    pub git_missing: bool,
    /// The WSL distros there are, read when the need for Git is shown and again on Check Again (#112).
    pub wsl_distros: Option<Vec<String>>,
    /// What the views remember between frames (scroll positions and the like).
    pub views: crate::views::ViewState,
    /// A folder is being dragged over the window.
    pub drop_targeted: bool,
    /// Width the window's caption buttons take at the right of the top bar (0 with a system title bar).
    pub caption_width: f32,
    /// Newer releases (Windows only).
    pub update: update::Updates,
    /// The default monospace face and the installed ones, for the font settings; read when Settings opens.
    pub font_choices: Option<(String, Vec<String>)>,
    /// The group of Settings looked at last, shown again the next time it opens.
    pub settings_section: settings::SettingsSection,
    /// The app's icon for the welcome screen, with the pixel size it was picked for.
    pub app_icon: Option<(u32, crate::paint::ImageSource)>,
    /// What makes project icons small (`Platform::thumbnailer`), once asked for.
    pub icon_thumbnailer: Option<Option<crate::platform::Thumbnailer>>,
    /// When to search the Log, once typing in its search field pauses.
    pub log_search_at: Option<(ProjectId, Instant)>,
    /// What the sidebar's projects are searched for; None while there is no search field.
    pub project_search: Option<crate::text_field::TextField>,
    /// What was folded during the search (#132), by key: it goes with the search, the list's own folding stays.
    pub search_collapsed: Vec<String>,
    /// The search was opened by typing in the projects' list, so Escape takes the keyboard back there.
    pub project_search_from_list: bool,
    /// Bring the selected project into sight in the sidebar's list (once a search ends).
    pub reveal_selected_project: bool,
    /// A project or group being dragged in the sidebar's list (#64), once it has moved.
    pub project_drag: Option<ProjectDrag>,
    /// The projects' order is about to be read again (#142).
    reorder: Option<project_order::Reorder>,
    /// Several rows of the list picked at once, to remove them together (#121).
    pub project_picks: project_picks::ProjectPicks,
    /// The system's language is Chinese (for the Language setting's System choice).
    pub system_chinese: bool,
    /// The window has the keyboard (a bell elsewhere flashes the taskbar).
    pub window_active: bool,
    pub tips: feature_tips::FeatureTips,
    /// Notifications of finished commands on their way to the system (#134).
    pub notes: Vec<crate::platform::Note>,
    /// What earlier ones told was looked at.
    pub(crate) clears_notes: bool,
    /// The quit under way is a restart: DiffCode opens again once it has closed.
    pub restarting: bool,
    /// This window lists one folder's repositories alone (#27).
    pub single: Option<launch::SingleRepository>,
    /// Folders handed to the window before it started, added once it has.
    pending_folders: Vec<PathBuf>,
    /// The same for terminals asked for (#226).
    pending_terminals: Vec<terminal_request::TerminalRequest>,
}

impl App {
    pub fn new(settings: Settings) -> Self {
        crate::core::git::set_proxy(settings.network_proxy.as_deref());
        crate::terminal::set_chosen_shell(settings.terminal_shell.as_deref());
        let mut viewer = Viewer::default();
        viewer.unified = settings.unified;
        viewer.three_pane_merge = settings.three_pane_merge;
        viewer.markdown_views = (settings.markdown_file_view, settings.markdown_diff_view);
        viewer.canvas.set_wraps_lines(settings.wrap_lines);
        viewer.canvas.set_shows_minimap(settings.show_minimap);
        viewer.canvas.set_caret_style(settings.code_cursor.caret());
        viewer.canvas.set_fold_context(settings.fold_context);
        viewer.canvas.set_folds_unchanged(settings.fold_unchanged);
        viewer.canvas.set_split(settings.diff_split.unwrap_or(0.5));
        let themes = themes::Themes::load(&settings.light_scheme, &settings.dark_scheme, settings.themes_dir().as_deref());
        let (sidebar_visible, list_visible, viewer_visible) = (settings.sidebar_visible, settings.list_visible, settings.viewer_visible);
        let graph_visible = settings.graph_visible;
        App {
            settings,
            themes,
            viewer,
            projects: Vec::new(),
            selected: None,
            selected_group: None,
            group_selection: None,
            group_selected_ids: HashSet::new(),
            group_folds: Default::default(),
            group_filter: Default::default(),
            group_only_marked: false,
            group_messages: HashMap::new(),
            is_group_committing: false,
            message_generations: Vec::new(),
            waiting_questions: VecDeque::new(),
            next_project_id: 1,
            awaited_selection: None,
            jobs: Jobs::default(),
            commit_messages: HashMap::new(),
            auto_fetch: Default::default(),
            popup: None,
            graph_under_dialog: false,
            sidebar_visible,
            list_visible,
            viewer_visible,
            graph_visible,
            docked_graph: None,
            row_preview: None,
            layout_picker: None,
            toast: None,
            dialog: None,
            dialog_focus: false,
            menu: None,
            clones: Vec::new(),
            memory_mb: 0.0,
            memory_read: None,
            recent: Vec::new(),
            undo_stack: Vec::new(),
            is_applying_edit: false,
            tracking: Default::default(),
            tracking_busy: false,
            requests: Vec::new(),
            focus_request: None,
            tree_drag: None,
            tabs: Default::default(),
            folders: None,
            file_window: None,
            codex_turns: None,
            // A test never goes through what Codex did on the computer it runs on.
            codex_home: if cfg!(test) { "no-codex-in-tests".into() } else { crate::core::codex_records::home() },
            opened_size: None,
            overwriting: None,
            closes_after_edit: false,
            viewer_strip: Default::default(),
            tabs_height: 0.0,
            focus: None,
            focus_before_popup: None,
            panels_before_maximize: None,
            context_hunk: None,
            system_dark: true,
            window_visible: true,
            started: false,
            go_to_line: Default::default(),
            outline: Default::default(),
            marks: Default::default(),
            line_marks_unsaved: false,
            picture_fetcher: None,
            avatar_web: None,
            ai_web: None,
            settings_open_section: 0,
            quick_open: Default::default(),
            find_in_path: Default::default(),
            git_graph: Default::default(),
            read_branches: Vec::new(),
            terminals: Default::default(),
            branch_label_anchors: HashMap::new(),
            last_shift: None,
            pending_clipboard: None,
            keymap_filter: Default::default(),
            keymap_recording: None,
            keymap_labels: Default::default(),
            quit_confirmed: false,
            quit_after_remote_writes: None,
            waited_for_remote_writes: false,
            closing: false,
            git_missing: false,
            wsl_distros: None,
            views: Default::default(),
            drop_targeted: false,
            caption_width: 0.0,
            update: Default::default(),
            font_choices: None,
            settings_section: settings::SettingsSection::General,
            app_icon: None,
            icon_thumbnailer: None,
            log_search_at: None,
            project_search: None,
            search_collapsed: Vec::new(),
            project_search_from_list: false,
            reveal_selected_project: false,
            project_drag: None,
            reorder: None,
            project_picks: Default::default(),
            system_chinese: false,
            single: None,
            pending_folders: Vec::new(),
            pending_terminals: Vec::new(),
            window_active: true,
            tips: Default::default(),
            notes: Vec::new(),
            clears_notes: false,
            restarting: false,
        }
    }

    pub fn current_project(&self) -> Option<&Project> {
        let id = self.selected?;
        self.projects.iter().find(|p| p.id == id)
    }

    /// The window shows how to get Git instead of the project: there is none on this computer, and the project (or
    /// the welcome, with none) needs it. A repository inside WSL does not: its git is the distro's own (#112).
    pub fn needs_missing_git(&self) -> bool {
        self.git_missing && self.current_project().is_none_or(|p| git::needs_local_git(&p.url))
    }

    pub fn current_project_mut(&mut self) -> Option<&mut Project> {
        let id = self.selected?;
        self.projects.iter_mut().find(|p| p.id == id)
    }

    pub fn project(&self, id: ProjectId) -> Option<&Project> {
        self.projects.iter().find(|p| p.id == id)
    }

    pub fn project_mut(&mut self, id: ProjectId) -> Option<&mut Project> {
        self.projects.iter_mut().find(|p| p.id == id)
    }

    /// Runs `f` with the current project and the rest of the app.
    pub fn with_current<R>(&mut self, f: impl FnOnce(&mut App, ProjectId) -> R) -> Option<R> {
        let id = self.selected?;
        Some(f(self, id))
    }

    pub fn is_dark(&self) -> bool {
        match self.settings.appearance {
            Appearance::System => self.system_dark,
            Appearance::Light => false,
            Appearance::Dark => true,
        }
    }

    // MARK: Lifecycle

    fn bootstrap(&mut self, platform: &mut dyn Platform) {
        let waker = platform.waker();
        self.jobs.set_waker(waker.clone());
        self.terminals.set_waker(waker.clone());
        self.viewer.jobs.set_waker(waker);
        if self.compares_texts() {
            // Two texts and nothing else: no projects, terminals or update checks.
            self.start_text_comparison();
            return;
        }
        if self.folders.is_some() {
            self.start_folder_comparison();
            return;
        }
        if self.file_window.is_some() {
            self.start_file_window();
            return;
        }
        if self.codex_turns.is_some() {
            self.start_codex_turns();
            return;
        }
        // A window of one folder lists its repositories alone, and none of the project list; no more of them than a
        // folder adds (#113), saying so when there were more.
        let (listed, cut) = match &self.single {
            Some(single) => single.listed(),
            None => (self.settings.projects.clone(), false),
        };
        if cut {
            let most = git::DISCOVERY_LIMIT;
            self.show_toast(lf!("Only the first {most} repositories are shown · one folder shows at most {most}", "只显示前 {most} 个仓库 · 一个文件夹最多显示 {most} 个"));
        }
        for path in listed {
            // A repository on another computer (#13) is listed as it is; it says so if it cannot be reached.
            if path.is_dir() || crate::core::ssh::is_remote(&path) {
                self.install(path);
            }
        }
        let last = if self.single.is_some() { None } else { self.settings.selected_project.clone() };
        // A work tree was selected: it is listed once its repository has been asked for its work trees.
        if last.as_ref().is_some_and(|l| !self.projects.iter().any(|p| same_path(&p.url, l))) {
            self.awaited_selection = last.clone();
        }
        self.selected = self.projects.iter().find(|p| Some(&p.url) == last.as_ref()).or(self.projects.first()).map(|p| p.id);
        // The project on screen first: the others wait their turns to read their status (#113).
        let selected = self.selected;
        for p in self.projects.iter_mut().filter(|p| Some(p.id) == selected) {
            p.refresh();
        }
        for p in self.projects.iter_mut().filter(|p| Some(p.id) != selected) {
            p.refresh();
        }
        self.check_for_codex(selected);
        self.reorder_projects(Duration::ZERO, Duration::from_secs(5));
        self.sync_viewer();
        // Without Git a project here has nothing to show: the panels make way for how to get it. One inside WSL has its
        // distro's git, and shows (#112).
        self.git_missing = !git::is_available();
        // The terminals were on screen when DiffCode last quit (#40): they come back, as Alt+F12 would bring them; the
        // keyboard stays where it is. The main window's tabs from then open again, each project's the first time its
        // terminal shows (#88); without them (saved by an older version), a shell in the current project.
        if !self.needs_missing_git() && self.has_terminal() {
            match self.settings.terminal_tabs.clone().filter(|_| self.single.is_none()) {
                Some(tabs) => {
                    self.terminals.pending_tabs = tabs;
                    if self.settings.terminal_visible {
                        self.terminals.visible = true;
                        if let Some(project) = self.selected {
                            self.restore_terminal_tabs(project);
                        }
                    }
                }
                None if self.settings.terminal_visible => {
                    if let Some(project) = self.selected {
                        self.open_terminal_with(project, None, false);
                    }
                }
                None => {}
            }
        }
        self.start_updates(platform.http_get(), platform.http_download(), platform.update_installer());
        // The repositories inside a window's own: looking for them takes git a while, so they come a moment later.
        if self.single.is_some() {
            let depth = self.settings.scan_depth as usize;
            for (id, url) in self.projects.iter().map(|p| (p.id, p.url.clone())).collect::<Vec<_>>() {
                self.jobs.spawn(
                    {
                        let url = url.clone();
                        move || git::repositories_for(&url, depth)
                    },
                    move |app: &mut App, found: Vec<PathBuf>| {
                        app.list_inside(id, &url, found);
                    },
                );
            }
        }
        let folders = std::mem::take(&mut self.pending_folders);
        if !folders.is_empty() {
            self.add_projects(folders);
        }
        for request in std::mem::take(&mut self.pending_terminals) {
            self.take_terminal_request(request);
        }
    }

    /// Lists the repositories `found` in project `id` (at `url`) that are not listed yet, right below it and the
    /// repositories of its already listed; how many.
    fn list_inside(&mut self, id: ProjectId, url: &Path, found: Vec<PathBuf>) -> usize {
        if self.project(id).is_none() {
            return 0;
        }
        let below = |p: &Path| {
            let norm = |p: &Path| p.to_string_lossy().replace('\\', "/").trim_end_matches('/').to_lowercase();
            norm(p).starts_with(&(norm(url) + "/"))
        };
        let mut added = 0;
        for root in found {
            if self.projects.iter().any(|p| same_path(&p.url, &root)) || self.was_removed(&root) {
                continue;
            }
            let inner = self.install(root);
            // Below the project and the repositories of its already listed.
            let count = self.projects.len();
            if let Some(last) = self.projects[..count - 1].iter().rposition(|p| p.id == id || below(&p.url)) {
                let project = self.projects.remove(count - 1);
                self.projects.insert(last + 1, project);
            }
            if let Some(p) = self.project_mut(inner) {
                p.refresh();
            }
            added += 1;
        }
        added
    }

    /// This window lists `single`'s repositories alone (#27).
    pub fn open_single(&mut self, single: launch::SingleRepository) {
        self.single = Some(single);
        self.settings.single_repository = true;
    }

    /// Looks for Git again (after installing it).
    pub fn check_git_again(&mut self) {
        git::relocate_executable();
        self.wsl_distros = None;
        self.git_missing = !git::is_available();
        if !self.git_missing {
            for p in &mut self.projects {
                p.refresh();
            }
        }
    }

    /// Whether the user took the repository out of the list: what looks for repositories leaves it out (#121).
    fn was_removed(&self, url: &Path) -> bool {
        self.settings.removed.iter().any(|r| same_path(r, url))
    }

    /// The folder was asked for: what is in it is listed again, taken out before or not.
    fn list_again(&mut self, folder: &Path) {
        let inside = project_tree::key(folder) + "/";
        self.settings.removed.retain(|r| !project_tree::key(r).starts_with(&inside));
    }

    fn install(&mut self, url: PathBuf) -> ProjectId {
        self.settings.removed.retain(|r| !same_path(r, &url));
        let id = self.next_project_id;
        self.next_project_id += 1;
        let mut project = Project::new(id, url);
        if let Some(waker) = self.jobs.waker() {
            project.jobs.set_waker(waker);
        }
        project.shows_ignored = self.settings.show_ignored_files;
        project.shows_file_details = self.settings.tree_file_details;
        project.uses_staging_area = self.settings.use_staging_area;
        project.sets_files_apart = self.settings.files_apart;
        project.lists_new_among = self.settings.new_files_among;
        project.filters_by_pattern = self.settings.filters_by_pattern;
        project.tracks_last_change = !self.orders_projects_by_hand();
        self.apply_display_name(&mut project);
        self.apply_own_icon(&mut project);
        self.apply_only_folder(&mut project);
        self.apply_marks(&mut project);
        project.start_watching();
        self.projects.push(project);
        id
    }

    pub fn persist_projects(&mut self) {
        // A window of one folder's repositories leaves the list alone: what is added there is for that window.
        if !self.is_main_window() {
            return;
        }
        // Work trees listed by git are not the user's list: they come back from git.
        self.settings.projects = self.projects.iter().filter(|p| !p.is_derived).map(|p| p.url.clone()).collect();
        self.settings.selected_project = self.current_project().map(|p| p.url.clone());
        let mut listed = self.project_keys();
        self.forget_gone_groups(&listed);
        listed.extend(self.group_keys());
        // With the folder it was found in gone too, nothing would bring it back.
        self.settings.removed.retain(|r| {
            let key = project_tree::key(r);
            listed.iter().any(|k| key.starts_with(&(k.clone() + "/")))
        });
        // Only what is still listed, so the setting does not grow with every folder ever collapsed.
        self.settings.collapsed.retain(|c| listed.contains(&project_tree::key(c)));
        self.settings.inactive.retain(|c| listed.contains(&project_tree::key(c)));
        self.settings.save();
    }

    /// Runs what finished in the background and what models asked for. Returns when something next wants to run.
    pub(crate) fn tick(&mut self) -> Option<Instant> {
        Jobs::run(self, |a| &mut a.jobs);
        self.ask_next();
        self.tick_updates();
        let mut next = self.viewer.tick();
        let visible = self.window_visible;
        for p in &mut self.projects {
            if let Some(t) = p.tick(visible) {
                next = Some(next.map_or(t, |n| n.min(t)));
            }
        }
        if let Some(t) = visible.then(|| self.poll_repositories()).flatten() {
            next = Some(next.map_or(t, |n| n.min(t)));
        }
        if let Some(t) = self.tick_auto_fetch(visible, Instant::now()) {
            next = Some(next.map_or(t, |n| n.min(t)));
        }
        if let Some(t) = self.tick_file_window(visible, Instant::now()) {
            next = Some(next.map_or(t, |n| n.min(t)));
        }
        self.drain_events();
        if self.closes_after_edit && !self.is_applying_edit {
            self.closes_after_edit = false;
            // Not over what could not be done.
            if self.dialog.is_none() && self.quit_requested() {
                self.quit_agreed();
            }
        }
        if let Some(toast) = &self.toast {
            if toast.until <= Instant::now() {
                self.toast = None;
            } else {
                next = Some(next.map_or(toast.until, |n| n.min(toast.until)));
            }
        }
        if let Some(deadline) = self.quit_after_remote_writes {
            if self.viewer.remote_writes_on_their_way().is_empty() || Instant::now() >= deadline {
                // Answered (or waited for long enough): the quit carries on, asking about what was not saved.
                self.quit_after_remote_writes = None;
                self.waited_for_remote_writes = true;
                if self.quit_requested() {
                    self.quit_agreed();
                }
            } else {
                let soon = Instant::now() + Duration::from_millis(50);
                next = Some(next.map_or(soon, |n| n.min(soon)));
            }
        }
        next
    }

    /// Handles what the viewer and the projects reported.
    pub fn drain_events(&mut self) {
        for _ in 0..4 {
            let viewer_events = std::mem::take(&mut self.viewer.events);
            let mut project_events = Vec::new();
            for p in &mut self.projects {
                for e in std::mem::take(&mut p.events) {
                    project_events.push((p.id, e));
                }
            }
            if viewer_events.is_empty() && project_events.is_empty() {
                break;
            }
            for e in viewer_events {
                self.viewer_event(e);
            }
            for (id, e) in project_events {
                match e {
                    ProjectEvent::Refreshed => self.project_did_refresh(id),
                    ProjectEvent::Callback(f) => f(self),
                }
            }
        }
    }

    fn viewer_event(&mut self, event: ViewerEvent) {
        match event {
            ViewerEvent::Toast(text) => self.show_toast(text),
            // Comparing two texts, there is nowhere to go back to.
            ViewerEvent::Exit if self.compares_texts() => {}
            ViewerEvent::Exit if self.file_window.is_some() => {}
            ViewerEvent::Exit => {
                // Escape returns to wherever the file was picked: the tree, the commit's file list in Log, else the
                // changes list.
                let (browsing, log) = self.current_project().map_or((false, false), |p| (p.browsed_path.is_some(), p.tab == ProjectTab::Log));
                let in_tree = browsing || self.selected.is_some_and(|id| self.shows_files_tab(id));
                if in_tree && self.tree_shows() {
                    self.focus_tree();
                } else if log && self.list_visible {
                    self.focus_log_files();
                } else {
                    self.focus_list();
                }
            }
            ViewerEvent::StepFile(delta) => {
                self.viewer.steps_in = true;
                let steps = self.step_file(delta);
                self.viewer.steps_in = false;
                if !steps {
                    self.viewer.land_on_last_hunk = false;
                    self.say_there_is_no_more(delta);
                }
            }
            ViewerEvent::DocumentChanged => {
                self.document_took_marks();
                self.viewer_document_changed();
            }
            ViewerEvent::MarkGone(asked) => self.say_mark_is_gone(asked),
            ViewerEvent::FileWritten(root) => {
                self.save_line_marks();
                // A save shows in the Changes list straight away, without waiting for the file watcher.
                if let Some(p) = self.projects.iter_mut().find(|p| p.url == root) {
                    p.refresh();
                }
            }
            ViewerEvent::RevertHunk(index) => self.rollback_hunk(index),
            ViewerEvent::ToggleCommitHunk(index) => self.toggle_commit_hunk(index),
            ViewerEvent::RunFile { root, path, first_line } => {
                if let Some(id) = self.projects.iter().find(|p| p.url == root).map(|p| p.id) {
                    self.run_file(path, first_line, id);
                }
            }
            ViewerEvent::OpenAnnotation(entry) => self.open_annotation(entry),
            ViewerEvent::AnnotationMenu { at, line } => {
                // The Annotate column has a menu of its own (#119).
                let items = self.annotation_menu(line, self.viewer.canvas.annotations());
                self.menu = Some(Menu::new(at, items));
            }
            ViewerEvent::ContextMenu { at, hunk } => {
                self.context_hunk = hunk;
                let items = self.viewer_context_menu();
                if !items.is_empty() {
                    self.menu = Some(Menu::new(at, items));
                }
            }
            ViewerEvent::MarkdownMenu { at, link } => {
                self.context_hunk = None;
                self.viewer.canvas.context_mark_line = None;
                let items = self.markdown_context_menu(link);
                if !items.is_empty() {
                    self.menu = Some(Menu::new(at, items));
                }
            }
            ViewerEvent::FocusCanvas => self.focus_viewer(),
            ViewerEvent::OpenAddress(address) => self.requests.push(PlatformRequest::OpenUrl(address)),
            ViewerEvent::OpenLinkedFile(path) => self.open_linked_file(path),
            ViewerEvent::OpenRepositoryFile(path) => {
                let root = self.viewer.request.as_ref().map(|r| r.root.clone());
                if let Some(id) = self.projects.iter().find(|p| Some(&p.url) == root.as_ref()).map(|p| p.id) {
                    self.open_file(id, path, None);
                }
            }
            // Typing in the preview tab keeps it open (#120); each tab comes back scrolled where it was left.
            ViewerEvent::Edited => self.pin_preview(),
            ViewerEvent::Left(request, place) => self.note_tab_place(&request, place),
        }
    }

    /// The memory readout: how much the process holds right now, read every few seconds.
    fn update_memory(&mut self, platform: &dyn Platform) {
        if self.memory_read.is_some_and(|t| t.elapsed() < Duration::from_secs(3)) {
            return;
        }
        self.memory_read = Some(Instant::now());
        let value = platform.memory_mb();
        if (value - self.memory_mb).abs() >= 0.5 {
            self.memory_mb = value;
        }
    }

    // MARK: Projects

    pub fn present_add_project(&mut self) {
        self.requests.push(PlatformRequest::PickFolders {
            title: l("Choose Git repositories, or a folder containing several", "选择 Git 仓库（可多选），或包含多个仓库的文件夹"),
            folder: None,
            then: Box::new(|app, folders| app.add_projects(folders)),
        });
    }

    /// The same, with the picker opening on the distro's files (#112): without Git for Windows, the repositories
    /// inside WSL are the ones that work.
    pub fn present_add_wsl_project(&mut self, distro: &str) {
        self.requests.push(PlatformRequest::PickFolders {
            title: l("Choose Git repositories in WSL, or a folder containing several", "选择 WSL 里的 Git 仓库（可多选），或包含多个仓库的文件夹"),
            folder: Some(PathBuf::from(format!(r"\\wsl.localhost\{distro}"))),
            then: Box::new(|app, folders| app.add_projects(folders)),
        });
    }

    /// File > Open Folder in New Window: the folder's repositories in a window of their own (#27).
    pub fn present_open_window(&mut self) {
        self.requests.push(PlatformRequest::PickFolder {
            title: l("Choose a folder to open in a new window", "选择要在新窗口中打开的文件夹"),
            then: Box::new(|app, folder| app.open_window(folder)),
        });
    }

    /// The folder's repositories in a window of their own; with none there, this window says so.
    pub fn open_window(&mut self, folder: PathBuf) {
        let depth = self.settings.scan_depth as usize;
        self.jobs.spawn(
            {
                let folder = folder.clone();
                move || match launch::SingleRepository::find(folder.clone(), depth) {
                    Some(_) => (true, None),
                    None => (false, git::refusal(&folder, &[])),
                }
            },
            move |app: &mut App, (found, refusal): (bool, Option<git::Refusal>)| {
                if found {
                    app.requests.push(PlatformRequest::NewWindow(folder));
                } else if let Some(refusal) = refusal {
                    app.show_refusal(refusal);
                } else {
                    app.show_toast(l("No Git repository found there", "这里没有找到 Git 仓库"));
                }
            },
        );
    }

    /// Adds the folders chosen or dropped on the window: the repositories they stand for, with a plain folder as their
    /// group. Of the files among them (a file's own window asks for it, `show_in_project`), the first opens in the
    /// repository it is in, which is added with it.
    pub fn add_projects(&mut self, paths: Vec<PathBuf>) {
        self.add_and_select(paths, true);
    }

    /// The same, and the project on screen stays there when not `selecting` (#196).
    pub fn add_and_select(&mut self, paths: Vec<PathBuf>, selecting: bool) {
        self.add_folders(paths, selecting, None);
    }

    /// The same for a list of folders, when `report` is given: it hears what became of each, in place of the toasts, and
    /// files among them are not opened (#227).
    fn add_folders(&mut self, paths: Vec<PathBuf>, selecting: bool, report: Option<add_paths::Report>) {
        let depth = self.settings.scan_depth as usize;
        let removed = self.settings.removed.clone();
        let listed = report.is_some();
        self.jobs.spawn(
            move || {
                let mut added = AddedProjects::default();
                // A folder on a server that is gone answers late: not asked while the window waits.
                let (folders, file) = if listed {
                    let (folders, missing) = paths.into_iter().partition(|p| p.is_dir());
                    added.outcome.missing = missing;
                    (folders, None)
                } else {
                    dropped_paths(paths)
                };
                for (directory, add_paths::Looked { chosen, place, found, cut, refusal }) in add_paths::look_at(folders, depth) {
                    added.cut |= cut;
                    if found.is_empty() {
                        added.rejected += 1;
                        if refusal.is_some() { &mut added.outcome.refused } else { &mut added.outcome.empty }.push(directory);
                        added.refusal = added.refusal.take().or(refusal);
                    } else if !chosen {
                        // A plain folder stays in the list as the group of its repositories (#32), as does one inside
                        // a repository that holds repositories of its own (#111).
                        added.groups.push(directory.clone());
                    }
                    added.chosen.extend(place);
                    added.roots.extend(found);
                }
                // A file never brings the repositories beside it: only the one it is in, as adding that one would. In
                // one git will not open (another user's), git's reason, as for a folder.
                if let Some(file) = file {
                    added.file = git::file_in_repository(&file);
                    match &added.file {
                        // Those in it that were taken out of the list stay out: it is the file that was asked for.
                        Some((root, _)) => added.roots.extend(
                            git::repositories_for(root, depth).into_iter().filter(|r| same_path(r, root) || !removed.iter().any(|out| same_path(out, r))),
                        ),
                        None => {
                            added.rejected += 1;
                            added.refusal = added.refusal.take().or_else(|| git::refusal(file.parent()?, &[]));
                        }
                    }
                }
                added
            },
            move |app: &mut App, AddedProjects { roots, chosen, rejected, refusal, groups, file, cut, mut outcome }: AddedProjects| {
                // In the main window: a window of one folder is that group already.
                if app.single.is_none() {
                    for folder in groups {
                        if !app.settings.groups.iter().any(|g| same_path(g, &folder)) {
                            app.settings.groups.push(folder);
                        }
                    }
                }
                let mut landed = None;
                for root in roots {
                    if let Some(existing) = app.projects.iter_mut().find(|p| same_path(&p.url, &root)) {
                        // A work tree git listed, now added by hand: it stays whatever happens to the list.
                        existing.is_derived = false;
                        landed = landed.or(Some(existing.id));
                        continue;
                    }
                    let id = app.install(root);
                    outcome.added += 1;
                    if let Some(p) = app.project_mut(id) {
                        p.refresh();
                    }
                    landed = landed.or(Some(id));
                }
                // A work tree just added goes under its repository now, not at that one's next look. All are on this
                // computer: no other is asked.
                let mains: Vec<ProjectId> = app
                    .projects
                    .iter()
                    .filter(|p| p.worktree_of.is_none() && !crate::core::ssh::is_remote(&p.url))
                    .map(|p| p.id)
                    .collect();
                for main in mains {
                    app.sync_worktrees(main, true);
                }
                app.narrow_to_chosen(chosen);
                match file {
                    // Its repository, with the file picked in its tree and shown as a pick there shows it.
                    Some((root, path)) => {
                        if let Some(id) = app.projects.iter().find(|p| same_path(&p.url, &root)).map(|p| p.id).or(landed) {
                            app.select(id);
                            app.open_in_tree(id, path);
                        }
                    }
                    None => {
                        if let Some(id) = landed {
                            if selecting {
                                app.select(id);
                            }
                        } else if listed {
                            // `report` says so.
                        } else if let Some(refusal) = &refusal {
                            app.show_refusal(refusal.clone());
                        } else if rejected > 0 {
                            app.show_toast(l("No Git repository found there", "这里没有找到 Git 仓库"));
                        }
                    }
                }
                if let Some(report) = report {
                    outcome.refusal = refusal;
                    report(app, outcome);
                }
                if cut {
                    let most = git::DISCOVERY_LIMIT;
                    app.show_toast(lf!(
                        "Only the first {most} repositories were added · one folder adds at most {most}",
                        "只添加了前 {most} 个仓库 · 一个文件夹最多添加 {most} 个"
                    ));
                }
                app.persist_projects();
            },
        );
    }

    /// The file at `path` in project `id`: picked in the file tree, its folders opened and it scrolled into sight, and
    /// shown as a pick there shows it, with the keyboard in it.
    fn open_in_tree(&mut self, id: ProjectId, path: String) {
        if let Some(p) = self.project_mut(id) {
            p.reveal_in_tree(&path, false);
        }
        self.browse(path, id, None);
        self.focus_viewer();
    }

    /// Git's reason for not opening a folder, in place of "No Git repository found there".
    fn show_refusal(&mut self, refusal: git::Refusal) {
        if let Some(command) = refusal.trust_command {
            self.show_toast_action(
                l("Git won't open this repository: it belongs to another user", "Git 拒绝打开这个仓库：它属于另一个用户"),
                l("Copy the command that trusts it", "复制信任它的命令"),
                move |app| app.copy_text(command),
            );
        } else {
            let message = refusal.message;
            self.show_toast_action(
                format!("{}{message}", l("Git can't open this folder: ", "Git 无法打开这个文件夹：")),
                l("Copy", "复制"),
                move |app| app.copy_text(message),
            );
        }
    }

    /// The sidebar's Refresh: the project's changes, and the repositories that appeared inside it since it was
    /// added, put right below it. Only this one looks for repositories; the other refreshes stay as light as they were.
    pub fn refresh_and_discover(&mut self, id: ProjectId) {
        let thumbnailer = self.icon_thumbnailer.clone().flatten();
        let Some(p) = self.project_mut(id) else { return };
        if let Some(at) = crate::core::ssh::location(&p.url) {
            // On another computer (#13): asked for now, so a login that failed is tried again.
            crate::core::ssh::retry(&at.target);
            p.refresh();
            self.sync_worktrees(id, true);
            self.look_inside(vec![id]);
            return;
        }
        p.refresh();
        p.look_for_icon(thumbnailer, true);
        self.sync_worktrees(id, true);
        self.look_inside(vec![id]);
    }

    /// Looks for repositories inside projects, in the background, and lists those that are not yet, each right below
    /// the project it is in.
    pub(crate) fn look_inside(&mut self, ids: Vec<ProjectId>) {
        let projects: Vec<(ProjectId, PathBuf)> = ids.iter().filter_map(|id| Some((*id, self.project(*id)?.url.clone()))).collect();
        let depth = self.settings.scan_depth as usize;
        self.jobs.spawn(
            move || projects.into_iter().map(|(id, url)| (id, git::repositories_for(&url, depth), url)).collect(),
            move |app: &mut App, found: Vec<(ProjectId, Vec<PathBuf>, PathBuf)>| {
                let added: usize = found.into_iter().map(|(id, inside, url)| app.list_inside(id, &url, app.shown_of(id, &url, inside))).sum();
                if added == 0 {
                    return;
                }
                app.persist_projects();
                app.show_toast(if added == 1 {
                    l("Added 1 repository found inside", "已添加新发现的 1 个子仓库")
                } else {
                    lf!("Added {added} repositories found inside", "已添加新发现的 {added} 个子仓库")
                });
            },
        );
    }

    pub fn remove_project(&mut self, id: ProjectId) {
        // The work trees listed under it go with it; those the user added stay, on their own.
        let linked: Vec<(ProjectId, bool)> = self.projects.iter().filter(|p| p.worktree_of == Some(id)).map(|p| (p.id, p.is_derived)).collect();
        for (worktree, derived) in linked {
            if let Some(p) = self.project_mut(worktree) {
                p.worktree_of = None;
            }
            if derived {
                self.remove_project(worktree);
            }
        }
        let owner = self.project(id).and_then(|p| p.worktree_of);
        if let Some(p) = self.project_mut(id) {
            p.stop_watching();
            file_details::forget(&p.url);
        }
        self.remove_terminals_for(id);
        self.stop_generating_message(&ai_actions::MessageTarget::Project(id));
        // Its name in DiffCode goes with it (#127), and an icon of its own (#183); a window of one folder's repositories
        // leaves what the user gave them alone.
        if let Some((url, icon)) = self.project(id).map(|p| (p.url.clone(), p.own_icon_file.clone())).filter(|_| self.single.is_none()) {
            self.settings.project_names.remove(&project_tree::key(&url));
            self.settings.project_folders.remove(&project_tree::key(&url));
            self.settings.project_groups.remove(&project_tree::key(&url));
            if let Some(icon) = icon {
                let _ = std::fs::remove_file(icon);
            }
        }
        if let Some(p) = self.project(id).filter(|p| !p.is_derived) {
            let url = p.url.clone();
            self.settings.removed.push(url);
        }
        self.projects.retain(|p| p.id != id);
        if self.selected == Some(id) {
            // A work tree that went: back to its repository.
            self.selected = owner.filter(|o| self.project(*o).is_some()).or(self.projects.first().map(|p| p.id));
            self.sync_viewer();
        }
        self.persist_projects();
    }

    // Linked work trees.

    /// A work tree git lists is watched and asked for its status only while its row is in sight or it is selected:
    /// an agent can leave dozens behind, and each would cost a watcher and a `git status` at every change.
    fn update_dormancy(&mut self) {
        let visible: Vec<ProjectId> = self
            .visible_project_lines()
            .iter()
            .filter_map(|line| match line {
                project_tree::Line::Project(r) => Some(self.projects[r.index].id),
                project_tree::Line::Group { .. } => None,
            })
            .collect();
        let selected = self.selected;
        for p in self.projects.iter_mut().filter(|p| p.is_derived) {
            let dormant = !visible.contains(&p.id) && Some(p.id) != selected;
            if dormant == p.is_dormant {
                continue;
            }
            p.is_dormant = dormant;
            if dormant {
                p.stop_watching();
            } else {
                p.start_watching();
                p.refresh();
            }
        }
    }

    /// Looks at the repository's work trees again when what git keeps of them has changed (or `force`), and lists them
    /// under it: new ones appear, removed ones go. Nothing is created, removed or switched in git.
    pub fn sync_worktrees(&mut self, id: ProjectId, force: bool) {
        let Some(main) = self.project(id) else { return };
        if main.worktree_of.is_some() {
            return;
        }
        let Some(git_directory) = main.git_directory().map(Path::to_path_buf) else { return };
        let url = main.url.clone();
        let seen = main.worktrees_stamp.clone();
        let remote = crate::core::ssh::is_remote(&url);
        let stamp = if remote {
            // On another computer (#166) the look at its status found them, their folders too.
            let Some(found) = main.status.worktrees.clone() else { return };
            WorktreesStamp::Listed(found)
        } else {
            // Work trees whose folder was deleted without telling git: the folder is the truth.
            let gone: Vec<ProjectId> =
                self.projects.iter().filter(|p| p.is_derived && p.worktree_of == Some(id) && !p.url.is_dir()).map(|p| p.id).collect();
            for worktree in gone {
                self.remove_project(worktree);
            }
            WorktreesStamp::Folder(std::fs::metadata(git_directory.join("worktrees")).and_then(|m| m.modified()).ok())
        };
        if !force && seen.as_ref() == Some(&stamp) {
            return;
        }
        // Never had any, and has none: nothing to ask git. A linked one added there on its own (git keeps it in its
        // repository's `worktrees`) is asked for once: that repository may be listed.
        let alone = stamp.is_none() && !self.projects.iter().any(|p| p.worktree_of == Some(id));
        let linked = remote && seen.is_none() && git_directory.parent().is_some_and(|p| p.ends_with("worktrees"));
        if let Some(p) = self.project_mut(id) {
            p.worktrees_stamp = Some(stamp);
        }
        if alone && !linked {
            return;
        }
        self.jobs.spawn(
            move || git::worktrees(&url),
            move |app: &mut App, list: Vec<git::Worktree>| {
                let Some(main) = app.project_mut(id) else { return };
                let Some(first) = list.first() else {
                    // The connection dropped: asked again after the next look.
                    if remote {
                        main.worktrees_stamp = None;
                    }
                    return;
                };
                // Only the main work tree lists the others: opened alone, a linked one stays alone, or goes under its
                // repository when that is listed.
                if !same_path(&first.path, &main.url) {
                    let owner = app.projects.iter().find(|p| p.worktree_of.is_none() && same_path(&p.url, &first.path)).map(|p| p.id);
                    if let Some(p) = app.project_mut(id).filter(|_| remote && owner.is_some()) {
                        p.worktree_of = owner;
                    }
                    return;
                }
                let wanted: Vec<PathBuf> = list
                    .iter()
                    .skip(1)
                    .filter(|w| !w.is_bare && !w.is_prunable && (remote || w.path.is_dir()))
                    .map(|w| w.path.clone())
                    .collect();
                let stale: Vec<(ProjectId, bool)> = app
                    .projects
                    .iter()
                    .filter(|p| p.worktree_of == Some(id) && !wanted.iter().any(|w| same_path(w, &p.url)))
                    .map(|p| (p.id, p.is_derived))
                    .collect();
                for (worktree, derived) in stale {
                    if let Some(p) = app.project_mut(worktree) {
                        p.worktree_of = None;
                    }
                    if derived {
                        app.remove_project(worktree);
                    }
                }
                for path in wanted {
                    if let Some(existing) = app.projects.iter_mut().find(|p| same_path(&p.url, &path)) {
                        // One the user added: shown under its repository, and still theirs.
                        if existing.id != id {
                            existing.worktree_of = Some(id);
                        }
                        continue;
                    }
                    let awaited = app.awaited_selection.as_ref().is_some_and(|a| same_path(a, &path));
                    let worktree = app.install_dormant(path, id);
                    if awaited {
                        app.select(worktree);
                    }
                }
                app.update_dormancy();
            },
        );
    }

    /// A work tree git lists: awake for its first status; `update_dormancy` puts it to sleep when out of sight.
    fn install_dormant(&mut self, url: PathBuf, owner: ProjectId) -> ProjectId {
        let id = self.next_project_id;
        self.next_project_id += 1;
        let mut project = Project::new(id, url);
        if let Some(waker) = self.jobs.waker() {
            project.jobs.set_waker(waker);
        }
        project.shows_ignored = self.settings.show_ignored_files;
        project.shows_file_details = self.settings.tree_file_details;
        project.uses_staging_area = self.settings.use_staging_area;
        project.sets_files_apart = self.settings.files_apart;
        project.lists_new_among = self.settings.new_files_among;
        project.filters_by_pattern = self.settings.filters_by_pattern;
        project.tracks_last_change = !self.orders_projects_by_hand();
        project.worktree_of = Some(owner);
        project.is_derived = true;
        self.apply_display_name(&mut project);
        self.apply_own_icon(&mut project);
        self.apply_only_folder(&mut project);
        self.apply_marks(&mut project);
        // Its status once, so that a folded repository counts its changes; then asleep unless in sight.
        project.start_watching();
        project.refresh();
        self.projects.push(project);
        id
    }

    // The projects as a tree.

    fn project_keys(&self) -> Vec<String> {
        self.projects.iter().map(|p| project_tree::key(&p.url)).collect()
    }

    /// For each project, the one it sits under: the repository of a work tree, or the listed folder it is inside.
    fn project_parents(&self) -> Vec<Option<usize>> {
        project_tree::parents(&self.project_keys(), &self.project_owners())
    }

    fn project_owners(&self) -> Vec<Option<usize>> {
        self.projects.iter().map(|p| p.worktree_of.and_then(|o| self.projects.iter().position(|q| q.id == o))).collect()
    }

    fn collapsed_keys(&self) -> Vec<String> {
        self.settings.collapsed.iter().map(|p| project_tree::key(p)).collect()
    }

    /// The sidebar's rows: a repository inside another one listed sits under it.
    pub fn project_rows(&self) -> Vec<project_tree::Row> {
        project_tree::rows_in(&self.project_keys(), &self.project_owners(), &self.collapsed_keys(), self.project_reading_order().as_deref())
    }

    /// The projects a search for `query` finds (indices): those whose name has it. A repository inside another one
    /// also goes by its path from there ("services/core"), as its row shows it, and one in a group by its path from
    /// the group's folder, and by the group's name.
    pub fn project_matches(&self, query: &str) -> HashSet<usize> {
        let keys = self.project_keys();
        let parents = self.project_parents();
        let groups = self.groups();
        (0..self.projects.len())
            .filter(|&i| {
                let p = &self.projects[i];
                let mut names = vec![p.name.clone()];
                // Named in DiffCode (#127): found by its folder's name too.
                if p.display_name.is_some() {
                    names.push(p.folder_name.clone());
                }
                let full = p.url.to_string_lossy().replace('\\', "/");
                let under = |folder: &str| full.trim_end_matches('/').chars().skip(folder.chars().count() + 1).collect::<String>();
                if let Some(parent) = parents[i].filter(|_| p.worktree_of.is_none()) {
                    if keys[i].starts_with(&(keys[parent].clone() + "/")) {
                        names.push(under(&keys[parent]));
                    }
                } else if let Some(g) = parents[i].is_none().then(|| groups.of(&keys[i])).flatten() {
                    if keys[i].starts_with(&(groups.keys[g].clone() + "/")) {
                        names.push(under(&groups.keys[g]));
                    }
                    names.push(self.group_name(&self.settings.groups[g]));
                }
                project_tree::matches(&names.iter().map(String::as_str).collect::<Vec<_>>(), query)
            })
            .collect()
    }

    /// The sidebar's rows while searching: the projects `found`, and those above them; folded as `collapsed`.
    pub fn project_rows_matching(&self, found: &HashSet<usize>, collapsed: &[String]) -> Vec<project_tree::Row> {
        let order = self.project_reading_order();
        project_tree::rows_matching(&self.project_keys(), &self.project_owners(), |i| found.contains(&i), collapsed, order.as_deref())
    }

    // Groups (#32).

    fn group_keys(&self) -> Vec<String> {
        self.settings.groups.iter().map(|g| project_tree::key(g)).collect()
    }

    /// The sidebar's lines: the rows, with the groups of plain folders among them.
    pub fn project_lines(&self) -> Vec<project_tree::Line> {
        project_tree::lines(&self.project_rows(), &self.project_keys(), &self.groups(), &self.collapsed_keys())
    }

    /// The sidebar's lines while searching: the projects `found`, those above them, and their groups; folded as the
    /// search has folded them (#132), the list's own folding aside.
    pub fn project_lines_matching(&self, found: &HashSet<usize>) -> Vec<project_tree::Line> {
        self.project_lines_matching_folded(found, &self.search_collapsed)
    }

    pub fn project_lines_matching_folded(&self, found: &HashSet<usize>, collapsed: &[String]) -> Vec<project_tree::Line> {
        project_tree::lines(&self.project_rows_matching(found, collapsed), &self.project_keys(), &self.groups(), collapsed)
    }

    // Less used, below the divider (#64).

    /// The key of the block a top-level line starts: its project's, or its group's folder's.
    pub fn line_key(&self, line: &project_tree::Line) -> String {
        match line {
            project_tree::Line::Group { index, .. } => project_tree::key(&self.settings.groups[*index]),
            project_tree::Line::Project(r) => project_tree::key(&self.projects[r.index].url),
        }
    }

    /// The folder a top-level line stands for: what is kept in `settings.inactive`.
    pub fn line_path(&self, line: &project_tree::Line) -> PathBuf {
        match line {
            project_tree::Line::Group { index, .. } => self.settings.groups[*index].clone(),
            project_tree::Line::Project(r) => self.projects[r.index].url.clone(),
        }
    }

    pub fn is_set_aside(&self, path: &Path) -> bool {
        self.is_key_set_aside(&project_tree::key(path))
    }

    pub fn is_key_set_aside(&self, key: &str) -> bool {
        self.settings.inactive.iter().any(|p| project_tree::key(p) == key)
    }

    /// The lines in the two parts of the list: above the divider, and below it (all of them, folded or not).
    pub fn project_sections(&self, lines: Vec<project_tree::Line>) -> (Vec<project_tree::Line>, Vec<project_tree::Line>) {
        let aside: Vec<String> = self.settings.inactive.iter().map(|p| project_tree::key(p)).collect();
        project_tree::sections(lines, |line| aside.contains(&self.line_key(line)))
    }

    /// The lines on screen: those below the divider only while it is unfolded.
    pub fn visible_project_lines(&self) -> Vec<project_tree::Line> {
        let (mut kept, aside) = self.project_sections(self.project_lines());
        if !self.settings.inactive_folded {
            kept.extend(aside);
        }
        kept
    }

    /// Below the divider, or back above it, at the end of its part unless moved there by a drag.
    pub fn set_aside(&mut self, path: PathBuf, aside: bool) {
        let key = project_tree::key(&path);
        self.settings.inactive.retain(|p| project_tree::key(p) != key);
        if aside {
            self.settings.inactive.push(path);
        }
        if self.active_tab().as_deref() == Some(key.as_str()) {
            // On screen: its picture comes into sight where it is now (#177).
            self.tabs.revealed = None;
        }
        self.settings.save();
        self.update_dormancy();
    }

    /// Everything below the divider back above it; the divider goes with the last.
    pub fn bring_all_back(&mut self) {
        self.settings.inactive.clear();
        self.settings.save();
        self.update_dormancy();
    }

    pub fn toggle_inactive_folded(&mut self) {
        self.settings.inactive_folded = !self.settings.inactive_folded;
        self.settings.save();
        self.update_dormancy();
    }

    /// The changes in the projects below the divider, counted on it while they are folded away.
    pub fn set_aside_changes(&self) -> usize {
        let (_, aside) = self.project_sections(self.project_lines());
        let mut ids: Vec<ProjectId> = Vec::new();
        for line in &aside {
            match line {
                project_tree::Line::Project(r) => ids.push(self.projects[r.index].id),
                project_tree::Line::Group { members, .. } => ids.extend(self.projects_in_group(members)),
            }
        }
        ids.sort();
        ids.dedup();
        ids.iter().filter_map(|id| self.project(*id)).map(|p| p.listed_files().len()).sum()
    }

    /// Moves top-level projects (one, or a group's) together before `before`, or to the end of the list; what is under
    /// them follows, being shown under them wherever they are.
    pub fn move_projects_before(&mut self, roots: &[ProjectId], before: Option<ProjectId>) {
        if before.is_some_and(|b| roots.contains(&b)) {
            return;
        }
        let mut moved = Vec::new();
        for id in roots {
            if let Some(i) = self.projects.iter().position(|p| p.id == *id) {
                moved.push(self.projects.remove(i));
            }
        }
        let at = before.and_then(|b| self.projects.iter().position(|p| p.id == b)).unwrap_or(self.projects.len());
        for (k, p) in moved.into_iter().enumerate() {
            self.projects.insert(at + k, p);
        }
        self.persist_projects();
    }

    /// The group a top-level project is in (an index in `settings.groups`).
    pub fn group_of_project(&self, id: ProjectId) -> Option<usize> {
        let index = self.projects.iter().position(|p| p.id == id)?;
        if self.project_parents()[index].is_some() {
            return None;
        }
        self.groups().of(&project_tree::key(&self.projects[index].url))
    }

    /// The projects of a group (its top-level ones, given as `members`) and everything under them.
    pub fn projects_in_group(&self, members: &[usize]) -> Vec<ProjectId> {
        let parents = self.project_parents();
        let mut all: Vec<usize> = members.to_vec();
        for m in members {
            all.extend(project_tree::descendants(*m, &parents));
        }
        all.into_iter().filter_map(|i| self.projects.get(i).map(|p| p.id)).collect()
    }

    pub fn is_group_collapsed(&self, folder: &Path) -> bool {
        self.is_key_collapsed(&project_tree::key(folder))
    }

    pub fn toggle_group_collapsed(&mut self, folder: PathBuf) {
        let key = project_tree::key(&folder);
        // During a search, only for the search (#132).
        if self.is_searching_projects() {
            if !self.search_collapsed.contains(&key) {
                self.search_collapsed.push(key);
            } else {
                self.search_collapsed.retain(|k| *k != key);
            }
            return;
        }
        if self.is_group_collapsed(&folder) {
            self.settings.collapsed.retain(|c| project_tree::key(c) != key);
        } else {
            self.settings.collapsed.push(folder);
        }
        self.update_dormancy();
        self.persist_projects();
    }

    /// The group's Refresh: its repositories' changes, and the repositories that appeared in its folder since, added
    /// to it.
    pub fn refresh_group(&mut self, folder: PathBuf) {
        for id in self.group_projects(&folder) {
            if let Some(p) = self.project_mut(id) {
                p.refresh();
            }
        }
        // One of the user's own (#180) has no folder to look in.
        if project_tree::is_own_group(&project_tree::key(&folder)) {
            return;
        }
        let depth = self.settings.scan_depth as usize;
        self.jobs.spawn(
            move || git::repositories_for(&folder, depth),
            move |app: &mut App, found: Vec<PathBuf>| {
                let mut added = 0;
                for root in found {
                    if app.projects.iter().any(|p| same_path(&p.url, &root)) || app.was_removed(&root) {
                        continue;
                    }
                    let id = app.install(root);
                    if let Some(p) = app.project_mut(id) {
                        p.refresh();
                    }
                    added += 1;
                }
                if added == 0 {
                    return;
                }
                app.persist_projects();
                app.show_toast(if added == 1 {
                    l("Added 1 repository found in the folder", "已添加文件夹里新发现的 1 个仓库")
                } else {
                    lf!("Added {added} repositories found in the folder", "已添加文件夹里新发现的 {added} 个仓库")
                });
            },
        );
    }

    /// The repositories stay, each on its own in the list; only the group goes.
    pub fn ungroup(&mut self, folder: PathBuf) {
        let key = project_tree::key(&folder);
        self.stop_generating_message(&ai_actions::MessageTarget::Group(folder));
        if self.selected_group.as_ref().is_some_and(|g| project_tree::key(g) == key) {
            self.selected_group = None;
        }
        self.settings.groups.retain(|g| project_tree::key(g) != key);
        self.settings.collapsed.retain(|c| project_tree::key(c) != key);
        self.settings.project_groups.retain(|_, group| *group != key);
        self.update_dormancy();
        self.persist_projects();
    }

    /// Takes the group and its repositories out of the list, once confirmed. Nothing on disk changes.
    pub fn remove_group(&mut self, folder: PathBuf, members: Vec<usize>) {
        let inside = self.projects_in_group(&members);
        let name = self.group_name(&folder);
        let n = inside.len();
        let mut request = dialog::DialogRequest::new(
            dialog::DialogStyle::Destructive,
            crate::icons::Icon::Folder,
            lf!("Remove “{name}” and its {n} projects from DiffCode?", "从 DiffCode 中移除“{name}”及其中的 {n} 个项目？"),
            l("Remove", "移除"),
        )
        .message(l("Only the list changes: the folders and their files stay as they are.", "只是从列表中移除：文件夹和其中的文件都不会改动。"));
        request.items = inside
            .iter()
            .take(8)
            .filter_map(|id| self.project(*id))
            .map(|p| dialog::DialogItem { title: p.name.clone(), detail: p.url.display().to_string(), kind: None, icon: Some(crate::icons::Icon::Folder), ..Default::default() })
            .collect();
        request.hidden_count = n.saturating_sub(8);
        let request = request.confirm(move |app| {
            for id in inside {
                if app.project(id).is_some_and(|p| !p.is_derived) {
                    app.remove_project(id);
                }
            }
            app.ungroup(folder);
        });
        self.ask(request);
    }

    /// What the sidebar's search looks for, trimmed; empty without a search.
    pub fn project_query(&self) -> String {
        self.project_search.as_ref().map(|f| f.text.trim().to_string()).unwrap_or_default()
    }

    /// The projects the sidebar's search finds, in the order it shows them.
    fn projects_found(&self) -> Vec<ProjectId> {
        let query = self.project_query();
        if query.is_empty() {
            return Vec::new();
        }
        // Not those folded away during the search (#132).
        let found = self.project_matches(&query);
        self.project_lines_matching(&found)
            .into_iter()
            .filter_map(|line| match line {
                project_tree::Line::Project(r) if found.contains(&r.index) => Some(self.projects[r.index].id),
                _ => None,
            })
            .collect()
    }

    /// Up or Down in the sidebar's search field: the project found above or below the selected one.
    pub fn step_project_found(&mut self, delta: isize) {
        let found = self.projects_found();
        if found.is_empty() {
            return;
        }
        let next = match found.iter().position(|id| Some(*id) == self.selected) {
            Some(at) => (at as isize + delta).clamp(0, found.len() as isize - 1) as usize,
            None if delta > 0 => 0,
            None => found.len() - 1,
        };
        self.select(found[next]);
    }

    /// Enter in the sidebar's search field: the selected project if the search found it, else the first one found;
    /// then the search ends.
    pub fn pick_project_found(&mut self) {
        let found = self.projects_found();
        let Some(first) = found.first().copied() else { return };
        let id = self.selected.filter(|s| found.contains(s)).unwrap_or(first);
        self.select(id);
        // On to the project's changes, wherever the search was opened from.
        self.project_search_from_list = false;
        self.end_project_search();
    }

    /// Closes the sidebar's search field, and brings the selected project into sight in the whole list. The
    /// keyboard, if it was in the field, goes back to the projects if typing there opened the search (#132), else to
    /// the list of changes.
    pub fn end_project_search(&mut self) {
        let from_list = std::mem::take(&mut self.project_search_from_list);
        self.project_search = None;
        self.search_collapsed.clear();
        self.reveal_selected_project = true;
        if self.focus == Some(ids::project_search()) {
            if from_list {
                self.focus_request = Some(ids::projects());
            } else if self.list_visible {
                self.focus_list();
            }
        }
    }

    /// Whether the row of a project or a group (by its key) is folded, in the list as it is: during a search, as the
    /// search has folded it (#132).
    pub fn is_key_collapsed(&self, key: &str) -> bool {
        if self.is_searching_projects() {
            self.search_collapsed.iter().any(|k| k == key)
        } else {
            self.collapsed_keys().iter().any(|k| k == key)
        }
    }

    pub fn is_collapsed(&self, id: ProjectId) -> bool {
        self.project(id).is_some_and(|p| self.is_key_collapsed(&project_tree::key(&p.url)))
    }

    /// The projects next to this one under the same parent (or in the same group), in order (itself included).
    fn siblings(&self, id: ProjectId) -> Vec<ProjectId> {
        let parents = self.project_parents();
        let (keys, groups) = (self.project_keys(), self.groups());
        let Some(index) = self.projects.iter().position(|p| p.id == id) else { return Vec::new() };
        let group = |i: usize| if parents[i].is_none() { groups.of(&keys[i]) } else { None };
        let own = group(index);
        // At the top level, those on the same side of the divider (#64).
        let aside = |i: usize| parents[i].is_none() && group(i).is_none() && self.is_set_aside(&self.projects[i].url);
        (0..self.projects.len())
            .filter(|i| parents[*i] == parents[index] && group(*i) == own && aside(*i) == aside(index))
            .map(|i| self.projects[i].id)
            .collect()
    }

    pub fn can_move_project(&self, id: ProjectId, delta: isize) -> bool {
        if !self.orders_projects_by_hand() {
            return false;
        }
        let siblings = self.siblings(id);
        siblings.iter().position(|s| *s == id).is_some_and(|p| {
            let target = p as isize + delta;
            target >= 0 && target < siblings.len() as isize
        })
    }

    /// Up or down among the projects at its level; those inside it follow, being shown under it wherever it is.
    pub fn move_project(&mut self, id: ProjectId, delta: isize) {
        if !self.can_move_project(id, delta) {
            return;
        }
        let siblings = self.siblings(id);
        let position = siblings.iter().position(|s| *s == id).unwrap_or(0);
        let other = siblings[(position as isize + delta) as usize];
        let Some(from) = self.projects.iter().position(|p| p.id == id) else { return };
        let p = self.projects.remove(from);
        let to = self.projects.iter().position(|p| p.id == other).unwrap_or(0);
        self.projects.insert(if delta < 0 { to } else { to + 1 }, p);
        self.persist_projects();
    }

    /// The changes in the repositories folded away under a collapsed project, to count with its own.
    pub fn hidden_changes(&self, id: ProjectId) -> usize {
        if !self.is_collapsed(id) {
            return 0;
        }
        let Some(index) = self.projects.iter().position(|p| p.id == id) else { return 0 };
        project_tree::descendants(index, &self.project_parents()).into_iter().map(|i| self.projects[i].listed_files().len()).sum()
    }

    pub fn toggle_collapsed(&mut self, id: ProjectId) {
        let Some(url) = self.project(id).map(|p| p.url.clone()) else { return };
        let key = project_tree::key(&url);
        // During a search, only for the search (#132); the selection still never goes out of sight.
        if self.is_searching_projects() {
            if self.search_collapsed.contains(&key) {
                self.search_collapsed.retain(|k| *k != key);
            } else {
                self.search_collapsed.push(key);
                self.select_if_folded_into(id);
            }
            return;
        }
        if self.is_collapsed(id) {
            self.settings.collapsed.retain(|c| project_tree::key(c) != key);
        } else {
            self.settings.collapsed.push(url);
            // The selection would vanish with the rows: it moves to the project folded.
            let index = self.projects.iter().position(|p| p.id == id).unwrap_or(0);
            let under = project_tree::descendants(index, &self.project_parents());
            if under.iter().any(|i| Some(self.projects[*i].id) == self.selected) {
                self.select(id);
            }
        }
        self.update_dormancy();
        self.persist_projects();
    }

    pub fn select(&mut self, id: ProjectId) {
        // Picked while the work tree selected last time was still to be listed (#166): this one stays.
        let awaited = self.awaited_selection.take();
        // Chosen from elsewhere (Quick Open, a new repository found): it must be in sight.
        if let Some(index) = self.projects.iter().position(|p| p.id == id) {
            let keys = self.project_keys();
            let ancestors = project_tree::ancestors(index, &self.project_parents());
            let top = ancestors.last().copied().unwrap_or(index);
            let mut above: Vec<String> = ancestors.into_iter().map(|i| keys[i].clone()).collect();
            let group = self.groups().key_of(&keys[top]);
            above.extend(group.clone());
            self.settings.collapsed.retain(|c| !above.contains(&project_tree::key(c)));
            // Below a folded divider (#64): it unfolds.
            let top_key = group.unwrap_or_else(|| keys[top].clone());
            if self.settings.inactive_folded && self.is_key_set_aside(&top_key) {
                self.settings.inactive_folded = false;
            }
            // In the column of pictures too, unless it is only the one selected last time coming back.
            if awaited.is_none_or(|a| !same_path(&a, &self.projects[index].url)) {
                self.unfold_rail_for(&top_key);
            }
        }
        self.selected_group = None;
        self.project_picks.clear();
        if self.selected != Some(id) {
            self.selected = Some(id);
            self.persist_projects();
        }
        self.update_dormancy();
        if let Some(p) = self.project_mut(id) {
            p.refresh();
        }
        self.check_for_codex([id]);
        self.sync_viewer();
    }

    pub fn select_project_offset(&mut self, offset: isize) {
        if self.projects.is_empty() {
            return;
        }
        let listed = self.projects_as_listed();
        let n = listed.len() as isize;
        let index = listed.iter().position(|id| Some(*id) == self.selected).unwrap_or(0) as isize;
        self.select(listed[((index + offset) % n + n) as usize % n as usize]);
    }

    pub fn refresh_current(&mut self) {
        if self.folders.is_some() {
            return self.compare_folders();
        }
        if self.codex_turns.is_some() {
            return self.look_for_codex_turns(false);
        }
        if self.file_window.is_some() {
            return self.read_file_again();
        }
        if let Some(folder) = self.group_in_view() {
            self.refresh_group_changes(&folder);
            return;
        }
        let Some(p) = self.current_project_mut() else { return };
        // Asked for now: a computer that could not be reached is tried again (#13).
        if let Some(at) = crate::core::ssh::location(&p.url) {
            crate::core::ssh::retry(&at.target);
        }
        p.invalidate_files();
        p.graph_stale = true;
        p.refresh();
        if p.tab == ProjectTab::Log {
            p.load_log(true, 0, None);
        }
        self.viewer.reload();
    }

    fn project_did_refresh(&mut self, id: ProjectId) {
        self.sync_worktrees(id, false);
        if Some(id) != self.selected {
            return;
        }
        let tree = self.tree_shows();
        if let Some(p) = self.project_mut(id) {
            if tree {
                p.load_tree();
            }
            if std::mem::take(&mut p.graph_stale) && self.graph_is_open() && self.git_graph.project == Some(id) {
                self.refresh_graph_if_moved();
            }
        }
        self.sync_viewer();
        self.move_on_in_group(id);
    }

    // MARK: Viewer synchronisation

    /// Points the viewer at whatever the current project's selection implies: the file being browsed by path if there
    /// is one, otherwise the selection of the list column.
    pub fn sync_viewer(&mut self) {
        // A file's window has nothing to follow but the file.
        if self.file_window.is_some() {
            return self.read_file_again();
        }
        let Some(id) = self.selected else {
            self.viewer.clear();
            return;
        };
        let merging = self.project(id).is_some_and(|p| p.status.operation.is_some());
        self.viewer.set_merging(merging);
        // Closed with the header's × (#87): nothing until a file is picked again, not even the list's first one.
        if let Some(p) = self.project_mut(id) {
            if p.viewer_stays_closed() {
                self.viewer.clear();
                return;
            }
            p.viewer_closed = None;
            // A tab chosen on its own (#120): a file kept open, or the preview tab clicked. The lists' picks wait.
            if !p.follows_list {
                self.show_active_tab(id, None);
                return;
            }
        }
        // A file as a commit had it, from the Annotate column (#119): it stays until something else is picked.
        if let Some(request) = self.project(id).and_then(|p| p.revision_view.clone()) {
            if self.kept_tab_takes(&request, id, None) {
                return;
            }
            if self.viewer.request.as_ref() != Some(&request) {
                self.viewer.open(request, None, false);
            }
            self.note_preview(id);
            return;
        }
        let head = self.project(id).and_then(|p| p.status.head_oid.clone());
        self.viewer.set_base_stamp(head.clone());
        let ignore_ws = self.settings.ignore_whitespace;
        let p = self.project(id).expect("project");
        if let Some(path) = p.browsed_path.clone() {
            let request = self.worktree_request(&path, p);
            // On another computer (#13) the file is not looked for from here: the viewer says so if it is gone.
            let remote = crate::core::ssh::is_remote(&p.url);
            if request.source == Source::File && !remote && !crate::core::diff::join_repo_path(&p.url, &path).exists() {
                // Deleted and committed, or gone with a checkout: nothing left to follow.
                self.project_mut(id).expect("project").browsed_path = None;
            } else {
                // The same file, as a diff while it has local changes (an agent or an editor touched it) and as a
                // plain file once it has none.
                if self.kept_tab_takes(&request, id, None) {
                    return;
                }
                self.mark_in_changes(&path, id);
                if Some(&request) == self.viewer.request.as_ref() {
                    self.viewer.reload_if_stale(head);
                } else {
                    let same = self.viewer.request.as_ref().is_some_and(|r| r.path == path && r.root == request.root);
                    self.viewer.open(request, None, same);
                }
                self.note_preview(id);
                return;
            }
        }
        let p = self.project(id).expect("project");
        match p.tab {
            ProjectTab::Changes => {
                if p.comparison.is_some() {
                    self.sync_comparison(id);
                    return;
                }
                if let Some(sel) = p.selected_change_id.clone() {
                    if !sel.starts_with("f:") {
                        return; // a folder or group row; leave the viewer alone
                    }
                    if let Some(change) = p.listed().iter().find(|c| ChangeRow::is_for(&sel, c)).cloned() {
                        self.show_change(&change, id);
                        return;
                    }
                    // Staged whole, or unstaged (#35): the file's other half takes the highlight.
                    let path = ChangeRow::path_of(&sel);
                    if p.staging() {
                        if let Some(other) = p.listed().iter().find(|c| c.path == path).cloned() {
                            let other_id = ChangeRow::change_id(&other);
                            let p = self.project_mut(id).expect("project");
                            p.selected_change_id = Some(other_id.clone());
                            p.selected_change_ids = [other_id].into_iter().collect();
                            self.show_change(&other, id);
                            return;
                        }
                    }
                    // The file being edited left the list (typed back to what HEAD has): it stays on screen, and comes
                    // back into the list with the next keystroke that changes it.
                    if self.viewer.is_editing(&p.url, path) {
                        self.viewer.reload_if_stale(head);
                        return;
                    }
                }
                let ordered = p.in_order(FileList::Changes, self.settings.flat_list);
                if let Some(first) = ordered.first().cloned() {
                    self.project_mut(id).expect("project").selected_change_id = Some(ChangeRow::change_id(&first));
                    self.show_change(&first, id);
                } else {
                    let (loaded, url) = (p.has_loaded, p.url.clone());
                    self.project_mut(id).expect("project").selected_change_id = None;
                    if loaded || self.viewer.request.as_ref().is_none_or(|r| r.root != url) {
                        self.clear_followed(id);
                    }
                }
            }
            ProjectTab::Log => {
                if p.commits.is_empty() && !p.is_loading_log {
                    self.project_mut(id).expect("project").load_log(true, 0, None);
                }
                let p = self.project(id).expect("project");
                let shown = p.selected_commit().and_then(|commit| {
                    let file_id = p.selected_commit_file_id.as_ref()?;
                    let change = p.commit_files.iter().find(|c| ChangeRow::change_id(c) == *file_id)?;
                    Some(p.request_in_commit(change, commit, ignore_ws))
                });
                match shown {
                    Some(request) => {
                        if !self.kept_tab_takes(&request, id, None) {
                            self.viewer.open(request, None, false);
                            self.note_preview(id);
                        }
                    }
                    None => {
                        // Keep showing the previous commit's diff while the next one loads.
                        let showing_commit = self.viewer.request.as_ref().is_some_and(|r| r.root == p.url && matches!(r.source, Source::Commit { .. }));
                        if !showing_commit || p.selected_commit().is_none() {
                            self.clear_followed(id);
                        }
                    }
                }
            }
        }
    }

    fn show_change(&mut self, change: &FileChange, id: ProjectId) {
        let Some(p) = self.project(id) else { return };
        let request = p.request_for(change, self.settings.ignore_whitespace);
        let head = p.status.head_oid.clone();
        if self.kept_tab_takes(&request, id, None) {
            return;
        }
        if Some(&request) == self.viewer.request.as_ref() {
            self.viewer.reload_if_stale(head);
        } else {
            // Same file, different status (e.g. untracked → added): keep the reader's place.
            let same = self.viewer.request.as_ref().is_some_and(|r| r.path == request.path && r.root == request.root);
            self.viewer.open(request, None, same);
        }
        self.note_preview(id);
    }

    pub fn change_selection_changed(&mut self, id: ProjectId) {
        if Some(id) != self.selected {
            return;
        }
        let Some(p) = self.project(id) else { return };
        if p.tab != ProjectTab::Changes {
            return;
        }
        let Some(sel) = p.selected_change_id.clone() else { return };
        let Some(change) = p.listed().iter().find(|c| ChangeRow::is_for(&sel, c)).cloned() else { return };
        let p = self.project_mut(id).expect("project");
        p.revision_view = None;
        // A pick: the viewer follows the list again, in the preview tab (#120).
        p.follows_list = true;
        let p = self.project(id).expect("project");
        // Picking another change ends browsing; the highlight following the browsed file does not.
        if p.browsed_path.as_deref() != Some(change.path.as_str()) {
            self.project_mut(id).expect("project").browsed_path = None;
        }
        self.show_change(&change, id);
        self.note_recent(id, &change.path);
        self.follow(&change.path, id);
    }

    pub fn commit_selection_changed(&mut self, id: ProjectId) {
        let Some(p) = self.project_mut(id) else { return };
        p.load_selected_commit(Box::new(move |app: &mut App| {
            if Some(id) == app.selected && app.project(id).is_some_and(|p| p.tab == ProjectTab::Log) {
                app.sync_viewer();
            }
        }));
    }

    pub fn commit_file_selection_changed(&mut self, id: ProjectId) {
        if Some(id) != self.selected || self.project(id).is_none_or(|p| p.tab != ProjectTab::Log) {
            return;
        }
        if let Some(p) = self.project_mut(id) {
            p.follows_list = true;
        }
        self.sync_viewer();
        if self.project(id).is_some_and(|p| p.browsed_path.is_none()) {
            if let Some(path) = self.viewer.request.as_ref().map(|r| r.path.clone()) {
                self.follow(&path, id);
            }
        }
    }

    /// The user picked a commit or one of its files: the viewer goes back to following the Log.
    pub fn picked_in_log(&mut self, id: ProjectId, commit_changed: bool) {
        let Some(p) = self.project_mut(id) else { return };
        if p.browsed_path.is_none() && p.revision_view.is_none() && p.follows_list {
            return;
        }
        // (Ends a file at a commit opened from the Annotate column too, and a tab chosen on its own, #120.)
        p.browsed_path = None;
        p.revision_view = None;
        p.follows_list = true;
        // A click on the row that is already selected changes nothing, so nothing else would bring its diff back.
        if commit_changed {
            self.commit_selection_changed(id);
        } else {
            self.commit_file_selection_changed(id);
        }
    }

    /// Keeps the Changes list's highlight on the file the viewer shows, or on nothing when that file has no changes.
    fn mark_in_changes(&mut self, path: &str, id: ProjectId) {
        let Some(p) = self.project_mut(id) else { return };
        if p.tab != ProjectTab::Changes {
            return;
        }
        let file_id = ChangeRow::file_id(path);
        if p.comparison.is_some() {
            if let Some(change) = p.compare_changes.iter().find(|c| c.path == path).cloned() {
                p.unfold(&change, FileList::Compared);
                p.compare_selected_id = Some(file_id);
            } else {
                p.compare_selected_id = None;
            }
            return;
        }
        // In the staging-area mode (#35), the row of the half the viewer shows.
        let staged = self.viewer.request.as_ref().is_some_and(|r| r.is_staged());
        let Some(p) = self.project_mut(id) else { return };
        let found = p.listed().iter().find(|c| c.path == path && c.is_staged() == staged).or_else(|| p.listed().iter().find(|c| c.path == path));
        if let Some(change) = found.cloned() {
            p.unfold(&change, FileList::Changes);
            p.selected_change_id = Some(ChangeRow::change_id(&change));
        } else {
            p.selected_change_id = None;
        }
    }

    /// "Always Select Opened File": the tree follows whatever the viewer shows.
    pub(super) fn follow(&mut self, path: &str, id: ProjectId) {
        if !self.settings.follow_file || !self.tree_shows() {
            return;
        }
        let Some(p) = self.project_mut(id) else { return };
        if p.tree_selected_id.as_deref() != Some(TreeRow::file_id(path).as_str()) {
            p.reveal_in_tree(path, false);
        }
    }

    // MARK: File tree

    /// How `path` is shown from the working tree: a diff while it has local changes, otherwise the file itself. While
    /// the Changes tab compares with another commit, the diff is against that commit.
    fn worktree_request(&self, path: &str, p: &Project) -> DiffRequest {
        let ignore_ws = self.settings.ignore_whitespace;
        if p.tab == ProjectTab::Changes {
            if let Some(comparison) = &p.comparison {
                if let Some(change) = p.compared_change(path) {
                    return p.request_compared(change, comparison, ignore_ws);
                }
                return p.file_request(path);
            }
        }
        if let Some(change) = p.changes().iter().find(|c| c.path == path) {
            return p.request_for(change, ignore_ws);
        }
        p.file_request(path)
    }

    /// The user picked a row in the tree.
    pub fn tree_selection_changed(&mut self, id: ProjectId) {
        if Some(id) != self.selected {
            return;
        }
        let Some(sel) = self.project(id).and_then(|p| p.tree_selected_id.clone()) else { return };
        if let Some(path) = sel.strip_prefix("f:") {
            self.browse(path.to_string(), id, None);
        }
    }

    /// Shows the files `.gitignore` leaves out in the file tree, or hides them again (#24, #34).
    pub fn toggle_ignored_files(&mut self) {
        self.settings.show_ignored_files = !self.settings.show_ignored_files;
        self.settings.save();
        let on = self.settings.show_ignored_files;
        for p in &mut self.projects {
            p.shows_ignored = on;
            p.invalidate_tree();
        }
        // Only the tree on screen lists again now; the others do when they are shown.
        if let Some(p) = self.selected.and_then(|id| self.project_mut(id)) {
            p.load_tree();
        }
    }

    /// Shows each file's size, last change and last commit in the file tree, or hides them again.
    pub fn toggle_tree_details(&mut self) {
        self.settings.tree_file_details = !self.settings.tree_file_details;
        self.settings.save();
        let on = self.settings.tree_file_details;
        for p in &mut self.projects {
            p.shows_file_details = on;
            if !on {
                file_details::forget(&p.url);
            }
        }
    }

    /// Alt+F1: select the file on screen in the tree, with its folders opened and scrolled into view.
    pub fn locate_in_tree(&mut self) {
        let Some(id) = self.selected else { return };
        let url = self.project(id).map(|p| p.url.clone());
        let path = self.viewer.request.as_ref().filter(|r| Some(&r.root) == url.as_ref()).map(|r| r.path.clone());
        let Some(path) = path else {
            self.focus_tree();
            return;
        };
        self.locate(id, &path);
    }

    /// Picks a file in the tree, its folders opened. One outside the folder the project is narrowed to is a click away.
    pub(super) fn locate(&mut self, id: ProjectId, path: &str) {
        let Some(p) = self.project_mut(id) else { return };
        if p.reveal_in_tree(path, true) {
            return self.focus_tree();
        }
        let elsewhere = p.only_folder().filter(|folder| !one_folder::is_under(folder, path)).map(str::to_string);
        if let Some(folder) = elsewhere.filter(|_| p.tree_index().is_none_or(|index| index.contains(path))) {
            let path = path.to_string();
            self.show_toast_action(lf!("This file is outside {folder}", "这个文件在 {folder} 之外"), l("Show Whole Repository", "显示整个仓库"), move |app| {
                app.show_whole_repository(id);
                app.locate(id, &path);
            });
        } else {
            self.show_toast(l("This file is not in the working tree", "这个文件不在当前工作区里"));
        }
    }

    pub fn set_tab(&mut self, tab: ProjectTab) {
        self.list_visible = true;
        // A group's list has no Log: the repository on screen's own is shown.
        if tab == ProjectTab::Log && self.group_in_view().is_some() {
            self.selected_group = None;
        }
        // The viewer follows the list from one tab to another, from the file tree's too (#167).
        let files = self.selected.is_some_and(|id| self.shows_files_tab(id));
        if let Some(p) = self.current_project_mut() {
            if p.tab != tab || files {
                p.show_tab(tab);
                p.browsed_path = None;
                p.revision_view = None;
                p.follows_list = true;
                self.sync_viewer();
            }
        }
        self.focus_list();
    }

    /// Where Next or Previous File would go in the active list, worked out without moving there; None at either end.
    fn file_step_target(&self, delta: i32) -> Option<FileStep> {
        let id = self.selected?;
        if let Some(folder) = self.group_in_view() {
            if self.project(id).is_some_and(|p| p.browsed_path.is_none()) {
                return self.group_step_target(&folder, delta).map(|(member, change)| FileStep::Group(member, change));
            }
        }
        let flat = self.settings.flat_list;
        let p = self.project(id)?;
        let listed = if p.comparison.is_some() { &p.compare_changes[..] } else { p.listed_files() };
        if let Some(path) = p.browsed_path.clone() {
            if !(p.tab == ProjectTab::Changes && listed.iter().any(|c| c.path == path)) {
                // Browsing a file the list column does not hold: walk the files the tree shows.
                let files: Vec<TreeRow> = p.tree_rows().into_iter().filter(|r| !r.is_directory).collect();
                if files.is_empty() {
                    return None;
                }
                let current = files.iter().position(|r| r.path == path).or_else(|| files.iter().position(|r| Some(&r.id) == p.tree_selected_id.as_ref()));
                let index = current.map_or(if delta > 0 { 0 } else { files.len() as i64 - 1 }, |c| c as i64 + delta as i64);
                if index < 0 || index >= files.len() as i64 {
                    return None;
                }
                let row = &files[index as usize];
                return Some(FileStep::Tree { id: row.id.clone(), path: row.path.clone() });
            }
        }
        match p.tab {
            ProjectTab::Changes if p.comparison.is_some() => {
                neighbour(&p.in_order(FileList::Compared, flat), p.compare_selected_id.as_deref(), delta).map(FileStep::Compare)
            }
            ProjectTab::Changes => {
                neighbour(&p.in_order(FileList::Changes, flat), p.selected_change_id.as_deref(), delta).map(FileStep::Changes)
            }
            ProjectTab::Log => {
                neighbour(&p.in_order(FileList::Commit, flat), p.selected_commit_file_id.as_deref(), delta).map(FileStep::Log)
            }
        }
    }

    /// The path of the file Next (1) or Previous (-1) File would show, for a hint before moving; None at either end.
    pub fn peek_file(&self, delta: i32) -> Option<String> {
        if self.folders.is_some() {
            return self.folder_step_target(delta).map(|c| c.path);
        }
        if let Some(codex) = &self.codex_turns {
            return codex.step(delta).map(|turn| if turn.title().is_empty() { codex.path.clone() } else { turn.title().to_string() });
        }
        self.file_step_target(delta).map(|step| match step {
            FileStep::Group(_, change) | FileStep::Compare(change) | FileStep::Changes(change) | FileStep::Log(change) => change.path,
            FileStep::Tree { path, .. } => path,
        })
    }

    /// Moves to the next/previous file in the active list. Returns false at either end.
    pub fn step_file(&mut self, delta: i32) -> bool {
        if self.folders.is_some() {
            return self.step_folder_file(delta);
        }
        if self.codex_turns.is_some() {
            return self.step_codex_turn(delta);
        }
        let (Some(id), Some(target)) = (self.selected, self.file_step_target(delta)) else { return false };
        if let Some(p) = self.project_mut(id) {
            p.follows_list = true;
        }
        match target {
            FileStep::Group(member, change) => self.show_in_group(member, &change),
            FileStep::Tree { id: row, .. } => {
                self.project_mut(id).expect("project").tree_selected_id = Some(row);
                self.tree_selection_changed(id);
            }
            FileStep::Compare(target) => {
                let p = self.project_mut(id).expect("project");
                p.unfold(&target, FileList::Compared);
                p.compare_selected_id = Some(ChangeRow::change_id(&target));
                self.compare_selection_changed(id);
            }
            FileStep::Changes(target) => {
                let p = self.project_mut(id).expect("project");
                p.unfold(&target, FileList::Changes);
                p.selected_change_id = Some(ChangeRow::change_id(&target));
                p.selected_change_ids = [ChangeRow::change_id(&target)].into_iter().collect();
                self.change_selection_changed(id);
            }
            FileStep::Log(target) => {
                let p = self.project_mut(id).expect("project");
                p.unfold(&target, FileList::Commit);
                p.selected_commit_file_id = Some(ChangeRow::change_id(&target));
                self.commit_file_selection_changed(id);
            }
        }
        true
    }

    /// Opens a file by path (from a search): as a diff when it has local changes, otherwise as a plain file.
    pub fn open_file(&mut self, id: ProjectId, path: String, line: Option<usize>) {
        // A file of a project outside the group on screen: the group's list gives way.
        if let Some(folder) = self.selected_group.clone() {
            if !self.group_projects(&folder).contains(&id) {
                self.selected_group = None;
            }
        }
        if self.selected != Some(id) {
            self.selected = Some(id);
            self.persist_projects();
        }
        self.browse(path.clone(), id, line);
        self.follow(&path, id);
    }

    /// The × in the viewer's header (#87): closes the file on screen, whether it was opened from the tree, a search or a
    /// list. The viewer shows nothing until a file is picked again; the lists keep everything else as it was.
    pub fn close_viewer_file(&mut self) {
        // A file's window goes with it.
        if self.file_window.is_some() {
            if self.quit_requested() {
                self.quit_agreed();
            }
            return;
        }
        let Some(id) = self.selected else { return };
        if self.viewer.request.is_none() || !self.viewer.save_edits() {
            return;
        }
        let had_focus = self.viewer_has_focus();
        // Its tab (#120): with others open, the one next to it shows.
        if let Some(tab) = self.project(id).and_then(|p| p.active_tab) {
            self.close_viewer_tab(id, tab);
        } else {
            self.close_shown_file(id);
        }
        // With nothing left to read, the keyboard goes back to the list, for the next file to be picked.
        if had_focus && self.viewer.request.is_none() && self.shown_regions().contains(&crate::layout::Region::List) {
            self.focus_list();
        }
    }

    /// The file on screen goes, and the viewer stays empty until a file is picked again (#87).
    pub(super) fn close_shown_file(&mut self, id: ProjectId) {
        let Some(p) = self.project_mut(id) else { return };
        // What had the file on screen picked lets go of it, so that picking it again opens it.
        p.revision_view = None;
        if let Some(path) = p.browsed_path.take() {
            if p.tree_selected_id.as_deref() == Some(TreeRow::file_id(&path).as_str()) {
                p.tree_selected_id = None;
            }
        }
        match p.tab {
            ProjectTab::Changes if p.comparison.is_some() => p.compare_selected_id = None,
            ProjectTab::Changes => {
                p.selected_change_id = None;
                p.selected_change_ids.clear();
            }
            ProjectTab::Log => p.selected_commit_file_id = None,
        }
        p.viewer_closed = Some(p.tab);
        self.viewer.clear();
    }

    fn browse(&mut self, path: String, id: ProjectId, line: Option<usize>) {
        self.note_recent(id, &path);
        let head = self.project(id).and_then(|p| p.status.head_oid.clone());
        if let Some(p) = self.project_mut(id) {
            p.browsed_path = Some(path.clone());
            p.revision_view = None;
            // Into the preview tab (#120), or the tab kept open that has it.
            p.follows_list = true;
        }
        self.viewer.set_base_stamp(head);
        let Some(p) = self.project(id) else { return };
        let request = self.worktree_request(&path, p);
        let merging = p.status.operation.is_some();
        self.viewer.set_merging(merging);
        if self.kept_tab_takes(&request, id, line) {
            return;
        }
        self.mark_in_changes(&path, id);
        let Some(p) = self.project(id) else { return };
        let same = self.viewer.request.as_ref().is_some_and(|r| r.path == path && r.root == p.url);
        self.viewer.open(request, line, same && line.is_none());
        self.note_preview(id);
    }

    pub fn note_recent(&mut self, id: ProjectId, path: &str) {
        let entry = RecentFile { project: id, path: path.to_string() };
        self.recent.retain(|r| *r != entry);
        self.recent.insert(0, entry);
        self.recent.truncate(40);
    }

    // MARK: Panels and focus

    pub fn change_interface_font_size(&mut self, delta: f32) {
        let (lo, hi) = settings::UI_FONT_RANGE;
        let size = (self.settings.ui_font_size + delta).clamp(lo, hi);
        if size != self.settings.ui_font_size {
            self.settings.ui_font_size = size;
            self.settings.save();
        }
    }

    /// A font family picked in Settings for code; None puts back the default face.
    pub fn choose_code_font(&mut self, family: Option<String>) {
        if family != self.settings.code_font {
            self.settings.code_font = family;
            self.settings.save();
        }
    }

    pub fn change_code_font_size(&mut self, delta: f32) {
        let (lo, hi) = settings::CODE_FONT_RANGE;
        let size = (self.settings.font_size + delta).clamp(lo, hi);
        if size != self.settings.font_size {
            self.settings.font_size = size;
            self.settings.save();
        }
    }

    /// Settings → Scroll bars: prominent, as VS Code draws them, or the standard thin ones.
    pub fn set_prominent_scrollbars(&mut self, on: bool) {
        self.settings.prominent_scrollbars = on;
        self.settings.save();
    }

    /// Settings › Fonts › Code cursor (#128): the editing caret's shape in code.
    pub fn set_code_cursor(&mut self, cursor: settings::CodeCursor) {
        if cursor != self.settings.code_cursor {
            self.settings.code_cursor = cursor;
            self.settings.save();
            self.viewer.canvas.set_caret_style(cursor.caret());
        }
    }

    /// The card for `commit` of the repository at `root` (#55), once its message is known: it is read in the
    /// background the first time, and the card shows when it has been. Its title is the message's first line, not
    /// git's subject, which is the whole first paragraph (#129).
    pub fn commit_card(&mut self, root: &Path, commit: &git::Commit, on_github: bool) -> Option<crate::widgets::CommitCard> {
        let message = match self.commit_messages.get(&commit.hash) {
            Some(known) => known.clone()?,
            None => {
                if self.commit_messages.len() > 500 {
                    self.commit_messages.clear();
                }
                self.commit_messages.insert(commit.hash.clone(), None);
                let (root, hash) = (root.to_path_buf(), commit.hash.clone());
                let key = hash.clone();
                self.jobs.spawn(
                    move || git::commit_body(&hash, &root),
                    move |app: &mut App, message| {
                        app.commit_messages.insert(key, Some(message));
                    },
                );
                return None;
            }
        };
        let (title, details) = git::message_title_and_body(&message);
        let subject = if title.is_empty() { commit.subject.clone() } else { title };
        let author = if commit.email.is_empty() { commit.author.clone() } else { format!("{} <{}>", commit.author, commit.email) };
        let when = format!("{} ({})", crate::core::util::date_time_text(commit.date), crate::core::util::relative_text(commit.date));
        let avatar = (self.settings.author_avatars != crate::app::settings::AuthorAvatars::Off).then(|| self.author_picture(&commit.email, on_github));
        Some(crate::widgets::CommitCard { subject, details, author, when, hash: commit.hash.clone(), name: commit.author.clone(), avatar })
    }

    /// Whether turning the wheel on past the end of a diff moves to the next or previous file (PR #50).
    pub fn set_scroll_into_next_file(&mut self, on: bool) {
        self.settings.scroll_into_next_file = on;
        self.settings.save();
    }

    pub fn toggle_unified(&mut self) {
        self.settings.unified = !self.settings.unified;
        self.settings.save();
        self.viewer.set_unified(self.settings.unified);
    }

    /// Shows the Markdown file on screen as its source, as it reads, or both (#42); files and comparisons each
    /// keep the view last picked for them.
    pub fn set_markdown_mode(&mut self, mode: MarkdownMode) {
        let Some(plain) = self.viewer.set_markdown_mode(mode) else { return };
        if plain {
            self.settings.markdown_file_view = mode;
        } else {
            self.settings.markdown_diff_view = mode;
        }
        self.settings.save();
    }

    pub fn cycle_markdown_mode(&mut self) {
        if let Some(mode) = self.viewer.markdown_mode {
            self.set_markdown_mode(mode.next());
        }
    }

    pub fn toggle_wrap(&mut self) {
        self.settings.wrap_lines = !self.settings.wrap_lines;
        self.settings.save();
        self.viewer.canvas.set_wraps_lines(self.settings.wrap_lines);
    }

    /// Shows or hides the file in miniature beside the code (#126).
    pub fn toggle_minimap(&mut self) {
        self.settings.show_minimap = !self.settings.show_minimap;
        self.settings.save();
        self.viewer.canvas.set_shows_minimap(self.settings.show_minimap);
    }

    /// Folds unchanged code away, or shows it all again (#22); the line being looked at stays in view.
    pub fn toggle_folding(&mut self) {
        self.settings.fold_unchanged = !self.settings.fold_unchanged;
        self.settings.save();
        self.viewer.canvas.set_folds_unchanged(self.settings.fold_unchanged);
    }

    /// Keeps more or fewer unchanged lines around each change when folding.
    pub fn change_fold_context(&mut self, delta: isize) {
        let (lo, hi) = settings::FOLD_CONTEXT_RANGE;
        let context = self.settings.fold_context.saturating_add_signed(delta).clamp(lo, hi);
        if context != self.settings.fold_context {
            self.settings.fold_context = context;
            self.settings.save();
            self.viewer.canvas.set_fold_context(context);
        }
    }

    pub fn toggle_whitespace(&mut self) {
        self.settings.ignore_whitespace = !self.settings.ignore_whitespace;
        self.settings.save();
        self.viewer.set_ignore_whitespace(self.settings.ignore_whitespace);
        // White space counts in which files differ, too.
        self.compare_folders();
    }

    pub fn toggle_sidebar(&mut self) {
        // The last part on screen stays (#43).
        if self.sidebar_visible && !self.can_hide(crate::layout::Region::Sidebar) {
            return self.refuse_hiding();
        }
        // Hidden with the keyboard in its file tree, the sidebar hands it to what shows, the diff first.
        let had_focus = self.sidebar_visible && self.keyboard_region() == Some(crate::layout::Region::Sidebar);
        self.sidebar_visible = !self.sidebar_visible;
        if had_focus {
            self.focus_after_hiding();
        }
    }

    /// The diff header's list switch: shows or hides the middle column, on whichever tab it is.
    pub fn toggle_list(&mut self) {
        if self.current_project().is_none() {
            return;
        }
        if self.list_visible && !self.can_hide(crate::layout::Region::List) {
            return self.refuse_hiding();
        }
        let had_focus = self.list_visible && self.keyboard_region() == Some(crate::layout::Region::List);
        self.list_visible = !self.list_visible;
        if had_focus {
            self.focus_after_hiding();
        }
    }

    /// Alt+0 / Alt+9: show that tool window, or hide the list if it is already showing it.
    pub fn toggle_tab(&mut self, tab: ProjectTab) {
        let Some(id) = self.current_project().map(|p| p.id) else { return };
        if self.list_visible && self.tab_on_top(id) == Some(tab) {
            // As in the IDE: the first press brings the keyboard to the tool window, the next one hides it. Over a commit's
            // message alone, the docked graph has the keyboard (#179).
            let region = self.keyboard_region();
            let in_list = region == Some(crate::layout::Region::List) || self.list_is_message() && region == Some(crate::layout::Region::Graph);
            if in_list && !self.can_hide(crate::layout::Region::List) {
                self.refuse_hiding();
            } else if in_list {
                self.list_visible = false;
                self.focus_after_hiding();
            } else {
                self.focus_list();
            }
        } else {
            self.list_visible = true;
            self.set_tab(tab);
        }
    }

    /// Alt+1, the IDE's Project tool window: the file tree. Pressed again with the tree focused, it hides the sidebar, or
    /// with the tree as a tab (#167) the list.
    pub fn toggle_file_tree(&mut self) {
        if self.current_project().is_none() {
            self.toggle_sidebar();
            return;
        }
        let in_list = self.settings.tree_in_list;
        if self.tree_shows() && self.focus == Some(ids::tree()) {
            if !self.can_hide(if in_list { crate::layout::Region::List } else { crate::layout::Region::Sidebar }) {
                return self.refuse_hiding();
            }
            *(if in_list { &mut self.list_visible } else { &mut self.sidebar_visible }) = false;
            self.focus_after_hiding();
        } else {
            self.focus_tree();
        }
    }

    pub fn focus_tree(&mut self) {
        self.show_tree();
        if let Some(p) = self.current_project_mut() {
            p.load_tree();
            p.tree_reveal = true;
        }
        self.focus_request = Some(ids::tree());
    }

    pub fn focus_list(&mut self) {
        self.list_visible = true;
        // The file tree is what the list shows (#167).
        if self.selected.is_some_and(|id| self.shows_files_tab(id)) {
            return self.focus_tree();
        }
        // The docked graph lists the commits (#179): the Log has the files of the one picked.
        let one_commit = self.selected.is_some_and(|id| self.tab_on_top(id) == Some(ProjectTab::Log) && self.graph_lists_log(id));
        let at = if self.list_is_message() { ids::graph() } else if one_commit { ids::log_files() } else { ids::list() };
        self.focus_request = Some(at);
    }

    /// The keyboard goes to the files of the commit the Log shows, or where its message shows alone, to the commits.
    pub fn focus_log_files(&mut self) {
        if self.settings.log_details == settings::LogDetails::Message {
            self.focus_list();
        } else {
            self.focus_request = Some(ids::log_files());
        }
    }

    /// From a commit's files up to the commits: the Log's, or the docked graph's that stand in for them (#179).
    pub fn focus_commits(&mut self) {
        if self.selected.is_some_and(|id| self.graph_lists_log(id)) {
            self.focus_docked_graph();
        } else {
            self.focus_list();
        }
    }

    /// The keyboard goes to the file on screen: to what its Markdown reads as when that is all that shows.
    pub fn focus_viewer(&mut self) {
        // Given the keyboard, a hidden viewer shows again (#43).
        self.reveal_viewer();
        self.focus_request = Some(self.viewer_focus_id());
    }

    fn viewer_focus_id(&self) -> Id {
        if self.viewer.markdown_mode == Some(MarkdownMode::Rendered) {
            ids::markdown()
        } else {
            ids::canvas()
        }
    }

    /// Whether the keyboard is in the file on screen: its code, or what its Markdown reads as.
    pub fn viewer_has_focus(&self) -> bool {
        self.focus == Some(ids::canvas()) || self.focus == Some(ids::markdown())
    }

    // MARK: Popups

    pub fn present(&mut self, kind: Popup) {
        if self.popup.is_none() {
            self.focus_before_popup = self.focus;
        }
        // Another popup over an unanswered question cancels the question, so whoever asked hears back.
        if self.popup == Some(Popup::Dialog) && kind != Popup::Dialog {
            if let Some(cancel) = self.dialog.take().and_then(|d| d.on_cancel) {
                cancel(self);
            }
        }
        // A question over the Git graph leaves it open beneath (#84); anything else takes its place.
        if kind == Popup::Dialog {
            self.graph_under_dialog |= self.popup == Some(Popup::GitGraph);
        } else {
            self.graph_under_dialog = false;
        }
        self.menu = None;
        if kind == Popup::Settings {
            // Fonts installed since it was last open show too, and theme files copied in while DiffCode stayed in front.
            self.font_choices = None;
            self.themes.reload_if_changed();
        }
        // The popup takes the keyboard: the views are drawn before it, so the diff, a list or a terminal that kept it
        // would answer Escape (or take the digits typed for Go to Line) first. A dialog takes it as it draws.
        match kind {
            Popup::Dialog => {}
            Popup::Settings => self.focus_request = Some(ids::popup()),
            _ => self.focus_request = Some(ids::popup_field()),
        }
        self.popup = Some(kind);
    }

    pub fn dismiss_popup(&mut self, restore_focus: bool) {
        if self.popup.is_none() {
            return;
        }
        let unanswered = if self.popup == Some(Popup::Dialog) { self.dialog.take() } else { None };
        let back_to_graph = self.popup == Some(Popup::Dialog) && self.graph_under_dialog;
        self.graph_under_dialog = false;
        self.dialog = None;
        self.keymap_recording = None;
        self.popup = None;
        if back_to_graph {
            // The graph the question was asked over is back, with the keyboard.
            self.popup = Some(Popup::GitGraph);
            self.focus_request = Some(ids::graph());
        } else if restore_focus {
            match self.focus_before_popup {
                Some(f) => self.focus_request = Some(f),
                None => self.focus_after_hiding(),
            }
        }
        if let Some(cancel) = unanswered.and_then(|d| d.on_cancel) {
            cancel(self);
        }
    }

    pub fn show_toast(&mut self, text: impl Into<String>) {
        self.toast = Some(Toast { text: text.into(), action: None, until: Instant::now() + Duration::from_millis(2600) });
    }

    pub fn show_toast_action(&mut self, text: impl Into<String>, title: impl Into<String>, handler: impl FnOnce(&mut App) + 'static) {
        // Long enough to reach for the button.
        self.toast = Some(Toast {
            text: text.into(),
            action: Some(ToastAction { title: title.into(), handler: Box::new(handler) }),
            until: Instant::now() + Duration::from_secs(6),
        });
    }

    pub fn dismiss_toast(&mut self) {
        self.toast = None;
    }

    pub fn show_go_to_line(&mut self) {
        if !self.viewer.is_text_document() {
            return;
        }
        let line = self.viewer.canvas.current_line_number();
        self.go_to_line.set_text(&line.to_string());
        self.go_to_line.select_all();
        self.present(Popup::GoToLine);
    }

    /// An author's picture from GitHub (#82), where Settings and the repository allow it, once it has arrived.
    pub fn author_picture(&self, email: &str, on_github: bool) -> Option<crate::paint::ImageSource> {
        if !self.settings.author_avatars.github(on_github) {
            return None;
        }
        let (fetch, wake) = self.avatar_web.as_ref()?.as_ref()?;
        crate::avatars::picture(email, fetch, wake)
    }

    /// What fetches pictures on the web for Markdown pages, when Settings says they are fetched.
    pub fn picture_fetcher(&mut self, platform: &dyn Platform) -> Option<crate::platform::HttpBytes> {
        if !self.settings.markdown_web_pictures {
            return None;
        }
        self.picture_fetcher.get_or_insert_with(|| platform.http_bytes()).clone()
    }

    /// Export as HTML or as PDF (#42): the save dialog, in the file's folder, then the file.
    pub fn present_markdown_export(&mut self, pdf: bool) {
        let code_family = self.settings.code_font.as_deref().map(Arc::from);
        let Some((export, folder)) = self.viewer.markdown_export(self.settings.font_size, code_family) else { return };
        let (extension, kind) = if pdf { ("pdf", l("PDF document", "PDF 文档")) } else { ("html", l("Web page", "网页")) };
        self.requests.push(PlatformRequest::SaveFileIn {
            title: if pdf { l("Export as PDF", "导出为 PDF") } else { l("Export as HTML", "导出为 HTML") },
            folder,
            name: export.file_name(extension),
            kind: crate::platform::FileKind { name: kind, extension: extension.into() },
            then: Box::new(move |app, path| {
                let path = if path.extension().is_none() { path.with_extension(extension) } else { path };
                if pdf {
                    app.requests.push(PlatformRequest::WritePdf {
                        path: path.clone(),
                        document: Box::new(export),
                        then: Box::new(move |app, result| app.exported(path, result)),
                    });
                } else {
                    app.requests.push(PlatformRequest::WriteHtml {
                        path: path.clone(),
                        document: Box::new(export),
                        then: Box::new(move |app, result| app.exported(path, result)),
                    });
                }
            }),
        });
    }

    fn exported(&mut self, path: PathBuf, result: Result<(), String>) {
        let file = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        match result {
            Ok(()) => self.show_toast_action(lf!("Exported {file}", "已导出 {file}"), l("Reveal in File Explorer", "在资源管理器中显示"), move |app| {
                app.requests.push(PlatformRequest::Reveal(path))
            }),
            Err(e) => self.show_failure_text(lf!("Couldn't export {file}", "无法导出 {file}"), e),
        }
    }

    /// The outline of the Markdown file on screen, opened on the heading the reader is in.
    pub fn show_outline(&mut self) {
        if self.viewer.markdown_mode.is_none() {
            return;
        }
        let (entries, current) = self.viewer.markdown_outline();
        self.outline = OutlinePopup { shown: (0..entries.len()).collect(), entries, selected: current.unwrap_or(0), reveal: true, ..Default::default() };
        self.present(Popup::Outline);
    }

    /// Keeps the headings that hold every word typed, in any case.
    pub fn filter_outline(&mut self) {
        let query = self.outline.field.text.to_lowercase();
        let words: Vec<&str> = query.split_whitespace().collect();
        let shown = self.outline.entries.iter().enumerate().filter(|(_, entry)| {
            let title = entry.title.to_lowercase();
            words.iter().all(|word| title.contains(word))
        });
        self.outline.shown = shown.map(|(index, _)| index).collect();
        self.outline.selected = 0;
        self.outline.reveal = true;
    }

    pub fn move_outline_selection(&mut self, delta: isize) {
        let n = self.outline.shown.len() as isize;
        if n > 0 {
            self.outline.selected = (self.outline.selected as isize + delta).clamp(0, n - 1) as usize;
            self.outline.reveal = true;
        }
    }

    /// Goes to a heading of the outline (the picked one when None).
    pub fn go_to_outline_entry(&mut self, index: Option<usize>) {
        let pick = index.unwrap_or(self.outline.selected);
        let Some(line) = self.outline.shown.get(pick).and_then(|&i| self.outline.entries.get(i)).map(|entry| entry.line) else { return };
        self.dismiss_popup(false);
        self.viewer.go_to_heading(line);
        self.focus_viewer();
    }

    // MARK: File actions

    pub fn current_file_path(&self) -> Option<PathBuf> {
        self.viewer.request.as_ref().map(|r| crate::core::diff::join_repo_path(&r.root, &r.path))
    }

    /// The path of the file on screen from the root of the disk.
    pub fn copy_whole_path(&mut self) {
        if let Some((root, path)) = self.viewer.request.as_ref().map(|r| (r.root.clone(), r.path.clone())) {
            self.copy_paths(&[path], Some(&root));
        }
    }

    /// Copies paths, one on each line: the whole ones with `root` (`me@server:/srv/app/a.txt` for a file on another
    /// computer, as Copy Path on a project has it), else those from the repository's folder.
    pub fn copy_paths(&mut self, paths: &[String], root: Option<&Path>) {
        let whole = |path: &String| root.map(|root| crate::core::ssh::display(&crate::core::diff::join_repo_path(root, path)));
        let texts: Vec<String> = paths.iter().map(|path| whole(path).unwrap_or_else(|| path.clone())).collect();
        let toast = match texts.as_slice() {
            [] => return,
            [text] => lf!("Copied {text}", "已复制 {text}"),
            texts => {
                let count = texts.len();
                lf!("Copied {count} paths", "已复制 {count} 个路径")
            }
        };
        self.requests.push(PlatformRequest::Copy(texts.join("\n")));
        self.show_toast(toast);
    }

    /// Copies the files at `paths` themselves, as Ctrl+C does in Explorer. A path that is no longer on disk (a deleted
    /// file) is left out; a repository on another computer has no files here to copy.
    pub fn copy_files(&mut self, paths: &[String], id: ProjectId) {
        let Some(p) = self.project(id).filter(|p| !crate::core::ssh::is_remote(&p.url)) else { return };
        let files: Vec<PathBuf> = paths.iter().map(|path| crate::core::diff::join_repo_path(&p.url, path)).filter(|path| path.exists()).collect();
        if files.is_empty() {
            self.show_toast(l("Nothing to copy: these files are gone", "没有可复制的：这些文件已经不在了"));
            return;
        }
        let toast = if files.len() == 1 {
            let path = files[0].file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
            lf!("Copied {path}", "已复制 {path}")
        } else {
            let count = files.len();
            lf!("Copied {count} items", "已复制 {count} 项")
        };
        self.requests.push(PlatformRequest::CopyFiles(files));
        self.show_toast(toast);
    }

    /// The path of the file on screen in its repository, with the line at the caret if asked.
    pub fn copy_path(&mut self, with_line: bool) {
        let Some(request) = &self.viewer.request else { return };
        // A file outside any repository has nothing to be relative to.
        let outside = self.file_window.is_some() && !self.can_show_in_project();
        let mut text = if outside { crate::core::diff::join_repo_path(&request.root, &request.path).to_string_lossy().into_owned() } else { request.path.clone() };
        if with_line {
            text = format!("{text}:{}", self.viewer.canvas.current_file_line());
        }
        self.requests.push(PlatformRequest::Copy(text.clone()));
        self.show_toast(lf!("Copied {text}", "已复制 {text}"));
    }

    /// "Copy This Change" (#115): change `index` of the diff on screen, as `git diff -U0` writes it (the file, the
    /// lines on each side, `-` and `+` before the old and the new), to paste into a chat with an AI or a review.
    pub fn copy_change(&mut self, index: usize) -> bool {
        let (Some(text), Some(request)) = (self.viewer.change_text(index), &self.viewer.request) else { return false };
        let name = request.path.rsplit('/').next().unwrap_or_default().to_string();
        self.requests.push(PlatformRequest::Copy(text));
        self.show_toast(lf!("Copied a change in {name}", "已复制 {name} 里的一处变更"));
        true
    }

    /// The command: the change the caret is in (a click there puts it there), else the highlighted one (where F7
    /// went, as Rollback Current Change takes it; the first change when a file opens).
    pub fn copy_current_change(&mut self) {
        let index = self.viewer.canvas.caret_hunk().or(self.viewer.focused_hunk());
        if !index.is_some_and(|i| self.copy_change(i)) {
            self.show_toast(l("No change is highlighted in the diff", "diff 里没有选中的变更"));
        }
    }

    pub fn reveal_in_explorer(&mut self) {
        let Some(path) = self.current_file_path() else { return };
        if crate::core::ssh::is_remote(&path) {
            self.show_toast(l("The file is on another computer", "这个文件在另一台电脑上"));
            return;
        }
        self.requests.push(PlatformRequest::Reveal(path));
    }

    /// Whether project `id` is a repository on another computer, reached over SSH (#13).
    pub fn is_remote(&self, id: ProjectId) -> bool {
        self.project(id).is_some_and(|p| crate::core::ssh::is_remote(&p.url))
    }

    /// The local change the viewer is showing, if that is what it shows.
    pub fn viewer_change(&self, id: ProjectId) -> Option<FileChange> {
        let p = self.project(id)?;
        let request = self.viewer.request.as_ref()?;
        if request.root != p.url || !(request.is_against_head() || request.is_staged()) {
            return None;
        }
        // In the staging-area mode (#35), the half on screen.
        p.changes().iter().find(|c| c.path == request.path && c.is_staged() == request.is_staged()).cloned()
    }

    pub fn viewer_context_menu(&mut self) -> Vec<MenuItem> {
        if self.compares_texts() {
            return self.text_context_menu();
        }
        if self.folders.is_some() {
            return self.folder_viewer_menu();
        }
        if self.codex_turns.is_some() {
            return self.codex_viewer_menu();
        }
        if self.viewer.request.is_none() {
            return Vec::new();
        }
        let mut items = Vec::new();
        if self.viewer.canvas.edit_selection().is_some() && !self.viewer.canvas.reads_incoming() {
            items.push(MenuItem::new(l("Cut", "剪切"), |app| app.canvas_clipboard(ClipboardCommand::Cut)).shortcut("Ctrl+X"));
            items.push(MenuItem::new(l("Copy", "复制"), |app| app.canvas_clipboard(ClipboardCommand::Copy)).shortcut("Ctrl+C"));
            items.push(MenuItem::new(l("Paste", "粘贴"), |app| app.canvas_clipboard(ClipboardCommand::Paste)).shortcut("Ctrl+V"));
            items.push(MenuItem::separator());
        } else if self.viewer.canvas.selected_text().is_some() {
            items.push(MenuItem::new(l("Copy", "复制"), |app| app.canvas_clipboard(ClipboardCommand::Copy)).shortcut("Ctrl+C"));
            items.push(MenuItem::separator());
        }
        self.add_file_menu_items(&mut items);
        items
    }

    /// The context menu of the rendered Markdown: the link under the pointer, editing and formatting, then what
    /// the file's own menu offers.
    pub fn markdown_context_menu(&mut self, link: Option<String>) -> Vec<MenuItem> {
        let Some(view) = self.viewer.markdown.as_deref().filter(|_| self.viewer.request.is_some()) else { return Vec::new() };
        let editable = view.is_editable();
        let selected = !view.selection().is_empty();
        let mut items = Vec::new();
        if let Some(link) = link {
            let target = link.clone();
            items.push(MenuItem::new(l("Open Link", "打开链接"), move |app| app.viewer.open_markdown_link(&target)));
            items.push(MenuItem::new(l("Copy Link Address", "复制链接地址"), move |app| app.requests.push(PlatformRequest::Copy(link))));
            items.push(MenuItem::separator());
        }
        if editable {
            items.push(MenuItem::new(l("Cut", "剪切"), |app| app.canvas_clipboard(ClipboardCommand::Cut)).shortcut("Ctrl+X").disabled(!selected));
        }
        items.push(MenuItem::new(l("Copy", "复制"), |app| app.canvas_clipboard(ClipboardCommand::Copy)).shortcut("Ctrl+C").disabled(!selected));
        if editable {
            items.push(MenuItem::new(l("Paste", "粘贴"), |app| app.canvas_clipboard(ClipboardCommand::Paste)).shortcut("Ctrl+V"));
        }
        items.push(
            MenuItem::new(l("Select All", "全选"), |app| {
                let viewer = &mut app.viewer;
                if let Some(view) = viewer.markdown.as_deref_mut() {
                    view.select_all(&mut viewer.canvas);
                }
            })
            .shortcut("Ctrl+A"),
        );
        items.push(MenuItem::separator());
        if editable {
            let formats = [
                (l("Bold", "加粗"), SpanKind::Strong, "**", "Ctrl+B"),
                (l("Italic", "斜体"), SpanKind::Emphasis, "*", "Ctrl+I"),
                (l("Strikethrough", "删除线"), SpanKind::Strike, "~~", ""),
                (l("Inline Code", "行内代码"), SpanKind::Code, "`", ""),
            ];
            for (title, kind, marker, shortcut) in formats {
                let item = MenuItem::new(title, move |app| {
                    let viewer = &mut app.viewer;
                    if let Some(view) = viewer.markdown.as_deref_mut() {
                        view.format(&mut viewer.canvas, kind, marker);
                    }
                });
                items.push(if shortcut.is_empty() { item } else { item.shortcut(shortcut) });
            }
            items.push(MenuItem::separator());
        }
        // The table the caret is in (#42).
        if let Some(spot) = view.table_spot() {
            use crate::core::markdown::Alignment;
            use crate::markdown::view::TableChange;
            fn change(change: TableChange) -> impl FnOnce(&mut App) {
                move |app| {
                    let viewer = &mut app.viewer;
                    if let Some(view) = viewer.markdown.as_deref_mut() {
                        view.change_table(&mut viewer.canvas, change);
                    }
                }
            }
            items.push(MenuItem::new(l("Insert Row Above", "在上方插入行"), change(TableChange::RowAbove)).disabled(spot.row == 0));
            items.push(MenuItem::new(l("Insert Row Below", "在下方插入行"), change(TableChange::RowBelow)).shortcut("Ctrl+Enter"));
            items.push(MenuItem::new(l("Insert Column Left", "在左侧插入列"), change(TableChange::ColumnLeft)));
            items.push(MenuItem::new(l("Insert Column Right", "在右侧插入列"), change(TableChange::ColumnRight)));
            items.push(MenuItem::new(l("Delete Row", "删除行"), change(TableChange::DeleteRow)).disabled(spot.row == 0));
            items.push(MenuItem::new(l("Delete Column", "删除列"), change(TableChange::DeleteColumn)).disabled(spot.columns < 2));
            items.push(MenuItem::separator());
            let aligned = |alignment: Alignment| spot.alignment == alignment || (alignment == Alignment::Left && spot.alignment == Alignment::None);
            items.push(MenuItem::new(l("Align Left", "左对齐"), change(TableChange::Align(Alignment::Left))).checked(aligned(Alignment::Left)));
            items.push(MenuItem::new(l("Align Center", "居中对齐"), change(TableChange::Align(Alignment::Center))).checked(aligned(Alignment::Center)));
            items.push(MenuItem::new(l("Align Right", "右对齐"), change(TableChange::Align(Alignment::Right))).checked(aligned(Alignment::Right)));
            items.push(MenuItem::separator());
        }
        items.push(MenuItem::new(l("Outline…", "大纲…"), |app| app.show_outline()).shortcut("Ctrl+F12"));
        items.push(MenuItem::new(l("Export as HTML…", "导出为 HTML…"), |app| app.present_markdown_export(false)));
        items.push(MenuItem::new(l("Export as PDF…", "导出为 PDF…"), |app| app.present_markdown_export(true)));
        items.push(MenuItem::separator());
        self.add_file_menu_items(&mut items);
        items
    }

    /// What the context menu of the file on screen offers in either view: its changes, its history, where else
    /// to open or find it.
    fn add_file_menu_items(&mut self, items: &mut Vec<MenuItem>) {
        // The change under the pointer, as `git diff` writes it (#115): from any comparison, a commit's as well.
        let copiable = self.context_hunk.filter(|&hunk| self.viewer.change_text(hunk).is_some());
        if let Some(hunk) = copiable {
            items.push(MenuItem::new(l("Copy This Change", "复制这一处变更"), move |app| {
                app.copy_change(hunk);
            }));
        }
        if let Some(id) = self.selected {
            if let Some(change) = self.viewer_change(id) {
                let mut added = copiable.is_some();
                if self.viewer.can_revert_hunks() {
                    if let Some(hunk) = self.context_hunk {
                        items.push(MenuItem::new(l("Rollback This Change", "回滚这一处变更"), move |app| app.rollback_hunk(hunk)));
                        added = true;
                    }
                }
                if edits::can_rollback(&change) {
                    let c = change.clone();
                    items.push(MenuItem::new(l("Rollback File…", "回滚整个文件…"), move |app| app.rollback(vec![c], id, true)));
                    added = true;
                }
                if edits::can_delete(&change) {
                    let c = change.clone();
                    items.push(MenuItem::new(l("Delete File…", "删除文件…"), move |app| app.delete(vec![c], id, true)));
                    added = true;
                }
                if added {
                    items.push(MenuItem::separator());
                }
                if self.add_commit_pick_items(items, id) {
                    items.push(MenuItem::separator());
                }
            } else if copiable.is_some() {
                items.push(MenuItem::separator());
            }
            if self.add_line_mark_items(items) {
                items.push(MenuItem::separator());
            }
            self.add_history_items(items, id);
        } else if copiable.is_some() {
            items.push(MenuItem::separator());
        }
        if let Some(request) = &self.viewer.request {
            let (root, path) = (request.root.clone(), request.path.clone());
            // At the line the menu was opened on, not where the caret happens to be.
            let place = self.viewer.canvas.context_location.take();
            let mut open = self.open_in_editor_items(&root, &path, move |app| place.unwrap_or_else(|| app.viewer.canvas.editor_location()));
            let first = open.remove(0).shortcut("F4");
            items.push(first);
            items.append(&mut open);
        }
        if self.can_show_in_project() {
            items.push(MenuItem::new(l("Show in Project", "在项目中查看"), |app| app.show_in_project()));
        }
        if self.file_window.is_none() {
            items.push(MenuItem::new(l("Select in File Tree", "在文件树中定位"), |app| app.locate_in_tree()).shortcut("Alt+F1"));
            if self.has_terminal() {
                items.push(MenuItem::new(l("Insert Path into Terminal", "把路径插入终端"), |app| app.insert_reference_in_terminal()).shortcut("Ctrl+Alt+T"));
            }
        }
        if !self.current_file_path().is_some_and(|p| crate::core::ssh::is_remote(&p)) {
            items.push(MenuItem::new(l("Reveal in File Explorer", "在资源管理器中显示"), |app| app.reveal_in_explorer()));
        }
        items.push(MenuItem::separator());
        items.push(MenuItem::new(l("Copy Path", "复制路径"), |app| app.copy_whole_path()));
        if self.file_window.is_none() || self.can_show_in_project() {
            items.push(MenuItem::new(l("Copy Relative Path", "复制相对路径"), |app| app.copy_path(false)).shortcut("Ctrl+Shift+C"));
        }
        items.push(MenuItem::new(l("Copy Path with Line Number", "复制路径和行号"), |app| app.copy_path(true)).shortcut("Ctrl+Alt+Shift+C"));
    }

    /// A clipboard command from a menu, run on the canvas at the end of the frame (where the clipboard is).
    pub fn canvas_clipboard(&mut self, command: ClipboardCommand) {
        self.pending_clipboard = Some(command);
    }

}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ClipboardCommand {
    Cut,
    Copy,
    Paste,
}

fn same_path(a: &Path, b: &Path) -> bool {
    // Folders on other computers (#13) by their whole address, case and all.
    if crate::core::ssh::is_remote(a) || crate::core::ssh::is_remote(b) {
        return crate::core::ssh::location(a) == crate::core::ssh::location(b);
    }
    let norm = |p: &Path| p.to_string_lossy().replace('\\', "/").trim_end_matches('/').to_lowercase();
    norm(a) == norm(b)
}

/// What adding folders found.
#[derive(Default)]
struct AddedProjects {
    /// The repositories.
    roots: Vec<PathBuf>,
    /// The folders that stand for the repository they are in, with that and their path there ("" for its own folder).
    chosen: Vec<(PathBuf, String)>,
    /// How many folders had none, and git's reason for one.
    rejected: usize,
    refusal: Option<git::Refusal>,
    /// The plain folders that become groups.
    groups: Vec<PathBuf>,
    /// The file to show: its repository, and its path there.
    file: Option<(PathBuf, String)>,
    /// A folder held more repositories than one adds.
    cut: bool,
    /// What became of each, for a list of folders (#227).
    outcome: add_paths::Outcome,
}

/// What is to be added, split: the folders, and the first file, opened. The other files are left, and what is gone is
/// passed over.
fn dropped_paths(paths: Vec<PathBuf>) -> (Vec<PathBuf>, Option<PathBuf>) {
    let mut folders = Vec::new();
    let mut file = None;
    for path in paths {
        if path.is_dir() {
            folders.push(path);
        } else if path.exists() && file.is_none() {
            file = Some(path);
        }
    }
    (folders, file)
}

/// Where Next or Previous File goes, worked out before going there.
enum FileStep {
    /// A file of one of a group's repositories (#32).
    Group(ProjectId, FileChange),
    /// A file of the tree, by its row's id.
    Tree { id: String, path: String },
    Compare(FileChange),
    Changes(FileChange),
    Log(FileChange),
}

fn neighbour(files: &[FileChange], selected: Option<&str>, delta: i32) -> Option<FileChange> {
    if files.is_empty() {
        return None;
    }
    let index = match files.iter().position(|f| Some(ChangeRow::change_id(f).as_str()) == selected) {
        Some(current) => current as i64 + delta as i64,
        None if delta > 0 => 0,
        None => files.len() as i64 - 1,
    };
    (index >= 0 && index < files.len() as i64).then(|| files[index as usize].clone())
}

impl Program for App {
    fn theme(&mut self, system_dark: bool) -> Theme {
        self.system_dark = system_dark;
        let mut theme = Theme::new(self.themes.spec(), self.is_dark(), self.settings.ui_font_size, self.settings.font_size);
        theme.code_family = self.settings.code_font.as_deref().map(Arc::from);
        theme.terminal_family = self.settings.terminal_font.as_deref().map(Arc::from);
        theme.strong_scrollbars = self.settings.prominent_scrollbars;
        theme
    }

    fn frame(&mut self, ui: &mut Ui, platform: &mut dyn Platform) {
        if !self.started {
            self.started = true;
            self.bootstrap(platform);
        }
        self.tips.note_typing(ui.event.as_ref());
        if let Some(Event::FocusChanged(active)) = &ui.event {
            if self.window_active && !active {
                self.left_front(platform);
            }
            self.window_active = *active;
        }
        if let Some(Event::FocusChanged(true)) = &ui.event {
            self.came_to_front();
        }
        if let Some(Event::FocusChanged(false)) = &ui.event {
            // Typing goes to the file when the window loses the keyboard, as the IDE does.
            self.viewer.save_edits();
        }
        if let Some(Event::FilesHover(at)) = &ui.event {
            self.drop_targeted = at.is_some();
        }
        if let Some(Event::Files(paths)) = &ui.event {
            self.drop_targeted = false;
            let mut paths = paths.clone();
            if self.compares_texts() {
                self.drop_texts(std::mem::take(&mut paths), ui.mouse());
            }
            if self.folders.is_some() {
                let side = folder_comparison::side_at(ui.bounds(), ui.mouse());
                self.drop_folders(std::mem::take(&mut paths), side);
            }
            // Dropped on a terminal: typed in as quoted paths. Pictures dropped on a Markdown page: shown there (#42).
            // Anywhere else: folders are added as projects, files open in windows of their own.
            let mouse = ui.mouse();
            let pane = self.terminals.visible.then(|| self.terminals.pane_rects.iter().find(|(_, r)| r.contains(mouse)).map(|(id, _)| *id)).flatten();
            let viewer = &mut self.viewer;
            let on_page = pane.is_none()
                && viewer.markdown.as_deref_mut().is_some_and(|view| view.contains(mouse) && view.drop_pictures(&mut viewer.canvas, &paths, mouse));
            if on_page {
                self.focus_request = Some(ids::markdown());
            } else {
                match pane.and_then(|id| self.terminals.session(id)) {
                    Some(s) => {
                        let text: Vec<String> = paths.iter().map(|p| s.shell.quote(&s.shell_path(&p.to_string_lossy()))).collect();
                        let id = s.id;
                        s.write_input(format!("{} ", text.join(" ")).into_bytes());
                        self.focus_terminal_session(id);
                    }
                    None if paths.is_empty() => {}
                    None => self.take_given(paths),
                }
            }
        }
        if let Some(id) = self.focus_request.take() {
            ui.focus(id);
        }
        self.focus = ui.st.focus;
        let mut next = self.tick();
        if self.find_in_path.search_at.is_some_and(|t| t <= Instant::now()) {
            self.search_in_files();
            next = self.tick().or(next);
        }
        if let Some((id, at)) = self.log_search_at {
            if at <= Instant::now() {
                self.log_search_at = None;
                if let Some(p) = self.project_mut(id) {
                    p.load_log(true, 0, None);
                }
            }
        }
        self.step_project_order(ui.st.buttons.contains(&true));
        self.update_memory(platform);
        self.update_commit_ticks();
        self.drain_terminal_events();
        self.start_scripts(platform);
        self.open_asked_terminals();
        self.poll_terminals(platform);
        self.send_notes(platform);
        if self.step_terminal_motion() {
            // The terminals are growing to fill the window, or shrinking back.
            ui.request_repaint();
        }
        commands::handle_shortcuts(self, ui);
        crate::views::root(self, ui, platform);
        self.drain_events();
        if self.asks_next() {
            // What was asked is answered: the next frame asks what waited for it.
            ui.request_repaint();
        }
        if let Some(id) = self.focus_request.take() {
            ui.focus(id);
            ui.request_repaint();
        }
        if let Some(t) = self.next_frame_at(next) {
            ui.repaint_after(t.saturating_duration_since(Instant::now()).max(Duration::from_millis(1)));
        }
        if self.jobs.busy() || self.viewer.jobs.busy() || self.viewer.is_loading {
            // Spinners keep turning while work runs.
            ui.repaint_after(Duration::from_millis(80));
        }
        for request in std::mem::take(&mut self.requests) {
            match request {
                PlatformRequest::PickFolder { title, then } => {
                    if let Some(path) = platform.pick_folder(&title) {
                        then(self, path);
                    }
                }
                PlatformRequest::PickFolders { title, folder, then } => {
                    let folders = platform.pick_folders(&title, folder.as_deref());
                    if !folders.is_empty() {
                        then(self, folders);
                    }
                }
                PlatformRequest::PickFolderIn { title, folder, then } => {
                    if let Some(path) = platform.pick_folder_in(&title, &folder) {
                        then(self, path);
                    }
                }
                PlatformRequest::PickFile { title, folder, kind, then } => {
                    if let Some(path) = platform.pick_file(&title, folder.as_deref(), &kind) {
                        then(self, path);
                    }
                }
                PlatformRequest::PickFiles { title, folder, several, then } => {
                    let files = platform.pick_files(&title, folder.as_deref(), several);
                    if !files.is_empty() {
                        then(self, files);
                    }
                }
                PlatformRequest::SaveFile { title, name, kind, then } => {
                    if let Some(path) = platform.save_file(&title, &name, &kind) {
                        then(self, path);
                    }
                }
                PlatformRequest::SaveFileIn { title, folder, name, kind, then } => {
                    if let Some(path) = platform.save_file_in(&title, folder.as_deref(), &name, &kind) {
                        then(self, path);
                    }
                }
                PlatformRequest::WritePdf { path, mut document, then } => {
                    let result = platform.write_pdf(&path, &mut *document);
                    then(self, result);
                }
                PlatformRequest::WriteHtml { path, document, then } => {
                    let result = std::fs::write(&path, document.html(ui.backend)).map_err(|e| e.to_string());
                    then(self, result);
                }
                PlatformRequest::CopyFiles(paths) => platform.clipboard().put_files(&paths),
                PlatformRequest::OpenFolder(path) => platform.open_folder(&path),
                PlatformRequest::NewWindow(path) => platform.open_window(&path),
                PlatformRequest::InMainWindow(paths) => platform.open_in_main_window(&paths),
                PlatformRequest::NewTextComparison(files) => platform.open_text_comparison(&files),
                PlatformRequest::NewFolderComparison(folders) => platform.open_folder_comparison(&folders),
                PlatformRequest::NewCodexTurns(root, path) => platform.open_codex_turns(&root, &path),
                PlatformRequest::OpenUrl(url) => platform.open_url(&url),
                PlatformRequest::Reveal(path) => platform.reveal(&path),
                PlatformRequest::Copy(text) => platform.clipboard().set(&text),
                PlatformRequest::Attention => platform.request_attention(),
                PlatformRequest::DragFiles(paths) => platform.drag_files(paths),
                PlatformRequest::Quit => {
                    self.closing = true;
                    self.stop_clones();
                    self.terminals.terminate_all();
                    platform.quit();
                }
            }
        }
        // A request made by one just run (a folder picked for a new window) runs in the next frame.
        if !self.requests.is_empty() {
            ui.request_repaint();
        }
        if self.compares_texts() {
            platform.set_title(&format!("{} — DiffCode", self.text_comparison_title()));
            return;
        }
        if self.folders.is_some() {
            platform.set_title(&format!("{} — DiffCode", l("Compare Folders", "比较文件夹")));
            return;
        }
        if let Some(title) = self.file_window.as_ref().map(|window| window.file.title()).or(self.codex_turns.as_ref().map(|codex| codex.title())) {
            platform.set_title(&format!("{title} — DiffCode"));
            return;
        }
        let file = self.viewer.request.as_ref().map(|r| crate::core::util::file_name(&r.path));
        let title = launch::window_title(file, self.current_project().map(|p| p.name.as_str()), self.single.as_ref());
        platform.set_title(&title);
        // A project whose terminal shows gets its tabs from last time (#88), whatever brought it on screen.
        if self.terminals.visible {
            if let Some(project) = self.selected {
                if self.restore_terminal_tabs(project) {
                    ui.request_repaint();
                }
            }
        }
        // Remembered, so the terminals come back when DiffCode starts again (#40), and the main window's tabs (#88).
        if !self.closing && self.terminals.visible != self.settings.terminal_visible {
            self.settings.terminal_visible = self.terminals.visible;
            self.settings.save();
        }
        // A divider between panes is saved where it is let go.
        if !self.closing && self.single.is_none() && !self.terminals.dragging_divider {
            let tabs = Some(self.terminal_tabs_to_save());
            if tabs != self.settings.terminal_tabs {
                self.settings.terminal_tabs = tabs;
                self.settings.save();
            }
        }
        // And what else shows (#43).
        if !self.closing {
            self.remember_parts();
        }
    }

    fn close_requested(&mut self, platform: &mut dyn Platform) -> bool {
        let _ = platform;
        let allowed = self.quit_requested();
        if allowed {
            self.closing = true;
            self.stop_clones();
            self.terminals.terminate_all();
        }
        allowed
    }

    fn window_placement(&self) -> Option<WindowPlace> {
        // A window of one folder, of two texts or of a file opens where the system puts new windows, not over the main one.
        if self.is_main_window() { self.settings.window } else { None }
    }

    fn window_size(&self) -> OpeningSize {
        if self.file_window.is_none() {
            return OpeningSize::Content(1280, 820);
        }
        let (width, height) = self.settings.file_window.unwrap_or(file_window::USUAL_SIZE);
        OpeningSize::Whole(width, height)
    }

    fn least_size(&self) -> (i32, i32) {
        if self.file_window.is_some() { file_window::LEAST_SIZE } else { (720, 480) }
    }

    fn window_opened(&mut self, size: (i32, i32)) {
        self.opened_size = Some(size);
    }

    fn save_window_placement(&mut self, placement: WindowPlace) {
        if self.is_main_window() {
            self.settings.window = Some(placement);
        } else if self.file_window.is_some() {
            // The next one opens as large as this one was made by hand, not as small as a small screen left it.
            let (width, height) = placement.size_in_points();
            let as_it_opened = self.opened_size.is_some_and(|(w, h)| (w - width).abs() <= 1 && (h - height).abs() <= 1);
            if placement.maximized || as_it_opened {
                return;
            }
            self.settings.file_window = Some((width, height));
        } else {
            return;
        }
        self.settings.save();
    }

    fn open_folders(&mut self, folders: Vec<PathBuf>) {
        if self.started {
            self.add_projects(folders);
        } else {
            self.pending_folders.extend(folders);
        }
    }

    fn open_terminal(&mut self, request: terminal_request::TerminalRequest) {
        self.take_terminal_request(request);
    }

    fn serve_terminals(&mut self) -> bool {
        self.serve_asked_terminals()
    }

    fn note_clicked(&mut self, note: &crate::platform::Note) {
        self.show_noted(note);
    }

    fn background(&mut self, platform: &mut dyn Platform) -> bool {
        self.watch_in_background(platform)
    }
}

impl App {
    /// The window came back to the front: what may have changed meanwhile is looked at.
    pub(crate) fn came_to_front(&mut self) {
        // Back from editing the theme file in use: its new colours.
        self.themes.reload_if_changed();
        // Back from installing Git: no need to look for the button.
        if self.git_missing {
            self.check_git_again();
        }
        for p in &mut self.projects {
            p.poll_soon();
        }
        if let Some(p) = self.current_project_mut() {
            p.look_again();
        }
        self.reorder_projects(Duration::from_millis(300), Duration::from_secs(2));
        self.read_written_texts();
        self.read_file_again();
        self.look_again_for_codex_turns();
        self.check_for_codex(self.selected);
    }

    /// The next moment something is due without an event: a search after typing stops.
    /// When the next frame is due if nothing happens: what `tick` asked for or a deadline of ours, whichever comes first.
    /// The next automatic fetch is minutes away, and a look at the terminals does not wait for it.
    pub(super) fn next_frame_at(&self, ticked: Option<Instant>) -> Option<Instant> {
        [ticked, self.tick_deadline()].into_iter().flatten().min()
    }

    fn tick_deadline(&self) -> Option<Instant> {
        let log = self.log_search_at.map(|(_, at)| at);
        [self.find_in_path.search_at, log, self.terminal_deadline(), self.project_order_deadline()].into_iter().flatten().min()
    }

    /// The language picked differs from the one the interface was started in.
    pub fn language_needs_restart(&self) -> bool {
        // Not one comparing two texts, which would be lost: the next such window is in it.
        if self.is_comparison_window() {
            return false;
        }
        self.settings.language.is_chinese(self.system_chinese) != crate::core::lang::is_chinese()
    }

    /// Starts DiffCode again (to show another language), once what is unsaved is saved.
    pub fn restart(&mut self) {
        // Not to finish an update, unless that is what it is for (`restart_to_update`).
        self.update.restart_into = None;
        self.restart_now();
    }

    pub(crate) fn restart_now(&mut self) {
        self.restarting = true;
        if self.quit_requested() {
            self.quit_agreed();
        }
    }

    /// The quit (or restart) was agreed to: close without asking twice, and open again for a restart.
    pub fn quit_agreed(&mut self) {
        if std::mem::take(&mut self.restarting) {
            if let Some((program, arguments)) = self.update.restart_into.take() {
                // The update's installer, once this copy has closed: it opens DiffCode again (#67).
                update::run_once_closed(program, arguments);
            } else if let Some(exe) = update::own_program() {
                // Tells the new copy to wait for this one to close rather than hand over to it; a window of one
                // folder comes back as one.
                let mut command = std::process::Command::new(exe);
                command.arg("--relaunch");
                if let Some(single) = &self.single {
                    command.arg(&single.folder);
                }
                if let Some(window) = &self.file_window {
                    command.arg(&window.file.path);
                }
                if let Some(codex) = &self.codex_turns {
                    command.arg(codex_turns::ARGUMENT).arg(&codex.root).arg(&codex.path);
                }
                let _ = command.spawn();
            }
        }
        self.quit_confirmed = true;
        self.requests.push(PlatformRequest::Quit);
    }

    /// The window is closing. Typing not yet written goes to the file; if it cannot (or could not, in a file left
    /// since), the window stays open and asks rather than lose it.
    pub fn quit_requested(&mut self) -> bool {
        if self.quit_confirmed {
            return true;
        }
        // Asked again while the writes to other computers are being waited for: the wait asks when it ends.
        if self.quit_after_remote_writes.is_some() {
            return false;
        }
        // Files are not left half copied.
        if self.is_comparison_window() && self.is_applying_edit {
            self.closes_after_edit = true;
            self.show_toast(l("The window closes once the files are copied", "文件复制完就关闭窗口"));
            return false;
        }
        let mut unsaved: Vec<dialog::DialogItem> = self
            .viewer
            .unsaved_names()
            .into_iter()
            .map(|name| dialog::DialogItem { title: name, icon: Some(crate::icons::Icon::DocumentText), ..Default::default() })
            .collect();
        if !self.viewer.save_edits() {
            if let Some(path) = self.viewer.request.as_ref().map(|r| r.path.clone()) {
                let name = crate::core::util::file_name(&path).to_string();
                unsaved.insert(0, dialog::DialogItem { title: name, icon: Some(crate::icons::Icon::DocumentText), ..Default::default() });
            }
        }
        // Writes to other computers (#13) still on their way are answered first; one answered no is asked about.
        if !self.waited_for_remote_writes && !self.viewer.remote_writes_on_their_way().is_empty() {
            self.viewer.remote_writes_refused.clear();
            self.quit_after_remote_writes = Some(Instant::now() + Duration::from_secs(15));
            return false;
        }
        if std::mem::take(&mut self.waited_for_remote_writes) {
            let mut names = std::mem::take(&mut self.viewer.remote_writes_refused);
            names.extend(self.viewer.remote_writes_on_their_way());
            for name in names {
                if !unsaved.iter().any(|item| item.title == name) {
                    unsaved.push(dialog::DialogItem { title: name, icon: Some(crate::icons::Icon::DocumentText), ..Default::default() });
                }
            }
        }
        let restarting = self.restarting;
        if unsaved.is_empty() {
            // Terminals still running a program are asked about next, and repositories still being cloned.
            if let Some(request) = self.busy_terminals_question(restarting).or_else(|| self.clones_question(restarting)) {
                self.ask(request.confirm(|app| app.quit_agreed()).cancel(|app| app.restarting = false));
                return false;
            }
            self.persist_projects();
            return true;
        }
        let (title, message, confirm) = if restarting {
            (
                l("Restart DiffCode? Your latest changes could not be saved.", "重启 DiffCode？最近的修改没能保存。"),
                l("Restarting discards them.", "重启会丢弃这些修改。"),
                l("Restart Anyway", "仍然重启"),
            )
        } else {
            (
                l("Quit DiffCode? Your latest changes could not be saved.", "退出 DiffCode？最近的修改没能保存。"),
                l("Quitting discards them.", "退出会丢弃这些修改。"),
                l("Quit Anyway", "仍然退出"),
            )
        };
        let mut request = DialogRequest::new(dialog::DialogStyle::Caution, crate::icons::Icon::Warning, title, confirm)
            .message(message)
            .confirm(|app| app.quit_agreed())
            .cancel(|app| app.restarting = false);
        request.items = unsaved;
        self.ask(request);
        false
    }
}

use crate::input::Event;

/// A project or a group dragged in the sidebar's list: up or down among the others, across the divider into the less used
/// ones or back (#64), and a project into a group or out of one (#180). Not one under another project.
#[derive(Clone, Debug)]
pub struct ProjectDrag {
    /// The row's widget, which holds the press.
    pub row: crate::ui::Id,
    /// What a drop moves: the project, or the group's top-level projects, in order.
    pub roots: Vec<ProjectId>,
    /// The project dragged; None for a group.
    pub project: Option<ProjectId>,
    /// What `settings.inactive` keeps for it.
    pub path: PathBuf,
    /// Where it would go now.
    pub to: project_drop::Drop,
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    fn git(root: &Path, args: &[&str]) {
        assert!(Command::new("git").args(args).current_dir(root).status().unwrap().success(), "git {args:?}");
    }

    /// Without Git for Windows (#112), a project in a Windows folder (or the welcome, with none chosen) shows how to
    /// get it; one inside WSL shows its changes, its git being the distro's own. With Git, every project shows.
    #[cfg(windows)]
    #[test]
    fn without_git_for_windows_only_a_wsl_repository_works() {
        use crate::layout::Region;
        let dir = tempfile::tempdir().unwrap();
        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        app.projects = vec![Project::new(1, PathBuf::from(r"\\wsl.localhost\Ubuntu\home\me\app")), Project::new(2, PathBuf::from(r"C:\work\shop"))];
        app.git_missing = true;
        assert!(app.needs_missing_git());
        app.selected = Some(1);
        assert!(!app.needs_missing_git());
        assert!(app.available_regions().contains(&Region::List));
        app.selected = Some(2);
        assert!(app.needs_missing_git());
        assert!(!app.available_regions().contains(&Region::List));
        assert!(app.shown_regions().contains(&Region::Viewer));
        app.git_missing = false;
        assert!(!app.needs_missing_git());
    }

    /// The × in the viewer's header (#87): it closes the file on screen, and the viewer stays empty, even as the lists
    /// are read again, until a file is picked again.
    #[test]
    fn the_viewer_stays_closed_until_a_file_is_picked_again() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("repo");
        std::fs::create_dir_all(&root).unwrap();
        for args in [&["init", "-q", "-b", "main"][..], &["config", "user.name", "Test Author"], &["config", "user.email", "test@example.com"],
                     &["config", "commit.gpgsign", "false"]] {
            git(&root, args);
        }
        std::fs::write(root.join("app.txt"), "x\n").unwrap();
        std::fs::write(root.join("notes.md"), "# Notes\n").unwrap();
        git(&root, &["add", "-A"]);
        git(&root, &["commit", "-q", "-m", "first"]);
        std::fs::write(root.join("app.txt"), "changed\n").unwrap();

        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        let mut p = Project::new(1, root);
        p.refresh();
        app.projects = vec![p];
        app.next_project_id = 2;
        app.selected = Some(1);
        for _ in crate::patience() {
            app.tick();
            app.drain_events();
            if app.projects[0].has_loaded && !app.projects[0].is_refreshing {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        app.sync_viewer();
        assert_eq!(app.viewer.request.as_ref().map(|r| r.path.as_str()), Some("app.txt"), "the list's first change is on screen");

        app.close_viewer_file();
        assert!(app.viewer.request.is_none());
        assert!(app.projects[0].selected_change_id.is_none());
        app.sync_viewer();
        assert!(app.viewer.request.is_none(), "reading the lists again does not bring the first change back");

        // A file from the tree opens, and closing it leaves the viewer empty again.
        app.browse("notes.md".into(), 1, None);
        assert_eq!(app.viewer.request.as_ref().map(|r| r.path.as_str()), Some("notes.md"));
        app.projects[0].tree_selected_id = Some(TreeRow::file_id("notes.md"));
        app.close_viewer_file();
        assert!(app.viewer.request.is_none() && app.projects[0].browsed_path.is_none());
        assert!(app.projects[0].tree_selected_id.is_none(), "the tree's highlight goes with it");
        app.sync_viewer();
        assert!(app.viewer.request.is_none());

        // Picking the change again opens it.
        let first = app.projects[0].changes()[0].clone();
        app.projects[0].selected_change_id = Some(ChangeRow::change_id(&first));
        app.sync_viewer();
        assert_eq!(app.viewer.request.as_ref().map(|r| r.path.as_str()), Some("app.txt"));
        assert!(app.projects[0].viewer_closed.is_none());

        // Ctrl+W closes one thing at a time, from the front, and never the window.
        fn ctrl_w(app: &mut App) -> Option<String> {
            let (mut state, mut painter, theme) = (
                crate::ui::UiState::default(),
                crate::markdown::export::NoPainter,
                crate::theme::Theme::new(crate::theme_file::builtin("default").unwrap(), false, 13.0, 13.0),
            );
            let key = crate::input::Event::Key {
                key: crate::input::Key::Char('w'),
                mods: crate::input::Modifiers { ctrl: true, ..crate::input::Modifiers::NONE },
                repeat: false,
            };
            let room = crate::geom::Size::new(1200.0, 800.0);
            let mut ui = Ui::begin(&mut state, &mut painter, &crate::markdown::layout::tests::FakeBackend, &theme, Some(key), room);
            commands::handle_shortcuts(app, &mut ui);
            ui.finish();
            app.viewer.request.as_ref().map(|r| r.path.clone())
        }
        let tab = app.projects[0].active_tab.unwrap();
        app.pin_viewer_tab(1, tab);
        app.browse("notes.md".into(), 1, None);
        app.popup = Some(Popup::Settings);
        assert_eq!(ctrl_w(&mut app).as_deref(), Some("notes.md"), "the file behind the popup stays");
        assert_eq!(app.popup, None);
        assert_eq!(ctrl_w(&mut app).as_deref(), Some("app.txt"), "the tab beside it shows");
        app.viewer_visible = false;
        assert_eq!(ctrl_w(&mut app).as_deref(), Some("app.txt"), "a file nobody sees");
        app.viewer_visible = true;
        (app.focus, app.focus_request) = (Some(ids::canvas()), None);
        assert_eq!(ctrl_w(&mut app), None);
        assert_eq!(app.focus_request, Some(ids::list()), "the keyboard is back in the list");
        app.requests.clear();
        assert_eq!(ctrl_w(&mut app), None);
        assert!(app.requests.is_empty(), "the window stays");
    }

    /// The folder picker takes several repositories at once (#227), also when it opens on a WSL distro's files.
    #[test]
    fn several_folders_are_added_at_once() {
        let dir = tempfile::tempdir().unwrap();
        let folders: Vec<PathBuf> = ["shop", "blog"].iter().map(|name| dir.path().join(name)).collect();
        for folder in &folders {
            std::fs::create_dir_all(folder).unwrap();
            assert!(crate::core::git::run(folder, ["init", "-q"]).is_ok());
        }
        let mut app = App::new(settings::Settings::load(&dir.path().join("settings.ini")));
        app.present_add_wsl_project("Ubuntu");
        assert!(matches!(&app.requests[0], PlatformRequest::PickFolders { folder: Some(f), .. } if f.to_string_lossy().ends_with("Ubuntu")));
        app.requests.clear();
        app.present_add_project();
        let Some(PlatformRequest::PickFolders { folder: None, then, .. }) = app.requests.pop() else { panic!("one folder at most") };
        then(&mut app, folders.clone());
        for _ in crate::patience() {
            app.tick();
            app.drain_events();
            if app.projects.len() == 2 {
                break;
            }
        }
        let names: Vec<String> = app.projects.iter().map(|p| p.name.clone()).collect();
        assert_eq!(names.len(), 2, "{names:?}");
    }

    /// Several rows picked in the file tree (#124): what a menu acts on, the paths copied, and moving them and taking
    /// that back as one step.
    #[test]
    fn several_rows_of_the_tree_go_together() {
        fn settle(app: &mut App, done: impl Fn(&App) -> bool) {
            for _ in crate::patience() {
                app.tick();
                app.drain_events();
                if done(app) {
                    return;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            panic!("timed out");
        }
        fn row(path: &str, is_directory: bool) -> TreeRow {
            let id = if is_directory { TreeRow::directory_id(path) } else { TreeRow::file_id(path) };
            let name = path.rsplit('/').next().unwrap().to_string();
            TreeRow { id, path: path.into(), name, depth: 0, is_directory, expanded: false, change: None, changed_below: 0, positions: Vec::new(), ignored: false, detail: None }
        }
        let ids = |rows: &[&str]| rows.iter().map(|r| r.to_string()).collect::<HashSet<String>>();
        let paths = |rows: Vec<TreeRow>| rows.into_iter().map(|r| r.path).collect::<Vec<_>>();

        // A menu acts on every picked row, as shown, when the row clicked is one of them; else on that row.
        let rows = [row("cart", true), row("cart/Cart.kt", false), row("a.txt", false), row("b.txt", false)];
        let picked = ids(&["f:b.txt", "f:cart/Cart.kt", "f:hidden.txt"]);
        assert_eq!(paths(file_tree::targets(&rows[1], &picked, &rows)), ["cart/Cart.kt", "b.txt"]);
        assert_eq!(paths(file_tree::targets(&rows[2], &picked, &rows)), ["a.txt"]);
        assert_eq!(paths(file_tree::outermost(&[rows[0].clone(), rows[1].clone(), rows[3].clone(), row("cart2/x.kt", false)])), ["cart", "b.txt", "cart2/x.kt"]);

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("repo");
        for folder in ["cart", "order/old"] {
            std::fs::create_dir_all(root.join(folder)).unwrap();
        }
        for args in [&["init", "-q", "-b", "main"][..], &["config", "user.name", "Test Author"], &["config", "user.email", "test@example.com"],
                     &["config", "commit.gpgsign", "false"]] {
            git(&root, args);
        }
        for path in ["a.txt", "b.txt", "cart/Cart.kt", "order/Cart.kt", "order/old/First.kt"] {
            std::fs::write(root.join(path), path).unwrap();
        }
        git(&root, &["add", "-A"]);
        git(&root, &["commit", "-q", "-m", "first"]);
        std::fs::write(root.join("new.txt"), "new").unwrap();

        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        let mut p = Project::new(1, root.clone());
        p.refresh();
        app.projects = vec![p];
        app.next_project_id = 2;
        app.selected = Some(1);
        settle(&mut app, |a| a.projects[0].has_loaded && !a.projects[0].is_refreshing);

        // The main row moved from elsewhere: the others no longer count.
        app.projects[0].tree_selected_ids = ids(&["f:a.txt", "f:b.txt"]);
        app.projects[0].tree_selected_id = Some("f:b.txt".into());
        assert_eq!(app.projects[0].picked_in_tree().len(), 2);
        app.projects[0].tree_selected_id = Some("f:cart/Cart.kt".into());
        assert_eq!(app.projects[0].picked_in_tree(), ids(&["f:cart/Cart.kt"]));

        let copied = |app: &mut App, paths: &[&str], root: Option<&Path>| {
            app.requests.clear();
            app.copy_paths(&paths.iter().map(|p| p.to_string()).collect::<Vec<_>>(), root);
            app.requests.iter().find_map(|r| if let PlatformRequest::Copy(text) = r { Some(text.clone()) } else { None }).unwrap()
        };
        assert_eq!(copied(&mut app, &["a.txt", "cart/Cart.kt"], None), "a.txt\ncart/Cart.kt");
        let whole = format!("{}\n{}", root.join("a.txt").display(), root.join("cart").join("Cart.kt").display());
        assert_eq!(copied(&mut app, &["a.txt", "cart/Cart.kt"], Some(&root)), whole);
        assert_eq!(copied(&mut app, &["src/a b.txt"], Some(Path::new("ssh://me@server/srv/app"))), "me@server:/srv/app/src/a b.txt");

        // The files themselves: one that is gone is left out, and they are named as the system writes paths.
        let copied_files = |app: &mut App, paths: &[&str]| {
            app.requests.clear();
            app.copy_files(&paths.iter().map(|p| p.to_string()).collect::<Vec<_>>(), 1);
            app.requests.drain(..).find_map(|r| if let PlatformRequest::CopyFiles(files) = r { Some(files) } else { None })
        };
        let first = copied_files(&mut app, &["gone.txt", "order/old/First.kt"]).unwrap();
        assert_eq!(first.iter().map(|f| f.as_os_str()).collect::<Vec<_>>(), [root.join("order").join("old").join("First.kt").as_os_str()]);
        assert!(app.toast.as_ref().unwrap().text.contains("First.kt"));
        assert_eq!(copied_files(&mut app, &["cart", "a.txt"]), Some(vec![root.join("cart"), root.join("a.txt")]));
        assert_eq!(copied_files(&mut app, &["gone.txt"]), None);

        // Deleting asks once: a folder takes along what is also picked in it.
        app.delete_from_tree(&[row("order/old", true), row("order/old/First.kt", false), row("a.txt", false)], 1);
        let dialog = app.dialog.take().expect("it asks");
        assert!(dialog.title.contains('2'), "{}", dialog.title);
        assert_eq!(dialog.items.iter().map(|i| i.title.as_str()).collect::<Vec<_>>(), ["old/", "a.txt"]);

        // Two files of the same name cannot both go there: neither does.
        let old = row("order/old", true);
        app.move_in_tree(file_tree::drop_moves(&[row("cart/Cart.kt", false), row("order/Cart.kt", false)], &old), 1);
        assert!(!app.is_applying_edit && root.join("cart/Cart.kt").exists() && root.join("order/Cart.kt").exists());

        let dragged = [row("a.txt", false), old, row("new.txt", false), row("cart/Cart.kt", false)];
        let moves = file_tree::drop_moves(&dragged, &row("cart", true));
        assert_eq!(moves.len(), 3, "the one already there stays");
        app.browse("new.txt".into(), 1, None);
        app.move_in_tree(moves, 1);
        settle(&mut app, |a| a.can_undo_edit());
        assert_eq!(app.viewer.request.as_ref().map(|r| r.path.as_str()), Some("cart/new.txt"), "the viewer follows it");
        for path in ["cart/a.txt", "cart/old/First.kt", "cart/new.txt"] {
            assert!(root.join(path).exists(), "{path}");
        }
        assert_eq!(app.projects[0].picked_in_tree(), ids(&["f:cart/a.txt", "d:cart/old", "f:cart/new.txt"]), "still picked where they are now");
        app.undo_edit();
        settle(&mut app, |a| !a.is_applying_edit);
        for path in ["a.txt", "order/old/First.kt", "new.txt"] {
            assert!(root.join(path).exists(), "{path}");
        }
        assert!(!root.join("cart/a.txt").exists());
    }

    /// A file its own window asks for ("Show in Project"): the repository it is in is added, never those beside it, and
    /// the file picked in its tree and shown. A listed project is switched to. Outside any repository it is refused.
    #[test]
    fn a_file_asked_for_opens_in_its_repository() {
        fn settle(app: &mut App, done: impl Fn(&App) -> bool) {
            for _ in crate::patience() {
                app.tick();
                app.drain_events();
                if done(app) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        }
        let shown = |app: &App| app.viewer.request.as_ref().map(|r| r.path.clone());
        let dir = tempfile::tempdir().unwrap();
        // As a file manager hands paths over: on Windows without the `\\?\` that `canonicalize` puts in front.
        let base = PathBuf::from(dir.path().canonicalize().unwrap().to_string_lossy().trim_start_matches(r"\\?\").to_string());
        let shop = base.join("shop");
        for root in [base.join("site"), shop.clone()] {
            std::fs::create_dir_all(&root).unwrap();
            for args in [&["init", "-q", "-b", "main"][..], &["config", "user.name", "Test Author"], &["config", "user.email", "test@example.com"],
                         &["config", "commit.gpgsign", "false"]] {
                git(&root, args);
            }
        }
        std::fs::create_dir_all(shop.join("docs")).unwrap();
        std::fs::write(shop.join("docs").join("plan.md"), "# Plan\n").unwrap();
        std::fs::write(shop.join("README.md"), "# Shop\n").unwrap();
        git(&shop, &["add", "-A"]);
        git(&shop, &["commit", "-q", "-m", "first"]);
        std::fs::write(base.join("design.md"), "# Design\n").unwrap();

        let (folders, file) = dropped_paths(vec![base.join("missing.md"), base.join("design.md"), shop.clone(), shop.join("README.md")]);
        assert_eq!(folders, vec![shop.clone()]);
        assert_eq!(file, Some(base.join("design.md")), "the first file there is");

        let mut app = App::new(Settings::load(&base.join("settings.ini")));
        app.add_projects(vec![base.join("design.md")]);
        settle(&mut app, |a| a.toast.is_some());
        assert!(app.toast.is_some() && app.projects.is_empty(), "neither the file nor the repositories beside it");
        assert_eq!(shown(&app), None);

        app.add_projects(vec![shop.join("docs").join("plan.md")]);
        settle(&mut app, |a| a.projects.len() == 1 && a.viewer.document().is_some());
        assert_eq!(app.projects.len(), 1);
        assert!(same_path(&app.projects[0].url, &shop), "{:?}", app.projects[0].url);
        let id = app.projects[0].id;
        assert_eq!(app.selected, Some(id));
        assert_eq!(app.projects[0].tree_selected_id, Some(TreeRow::file_id("docs/plan.md")));
        assert!(app.projects[0].tree_expanded.contains("docs"));
        assert_eq!(shown(&app).as_deref(), Some("docs/plan.md"));

        // Asked for again, a project already listed is switched to rather than added again.
        app.add_projects(vec![shop.join("README.md")]);
        settle(&mut app, |a| a.viewer.request.as_ref().is_some_and(|r| r.path == "README.md"));
        assert_eq!(app.projects.len(), 1);
        assert_eq!(shown(&app).as_deref(), Some("README.md"));
    }

    #[test]
    fn a_question_over_the_git_graph_goes_back_to_it_unless_conflicts_close_it() {
        use crate::app::dialog::{DialogRequest, DialogStyle};
        use crate::icons::Icon;
        let dir = tempfile::tempdir().unwrap();
        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        let question = || DialogRequest::new(DialogStyle::Caution, Icon::Warning, "Push?", "Push");
        app.present(Popup::GitGraph);
        app.ask(question());
        assert!(app.graph_under_dialog);
        app.answer_dialog(true);
        assert_eq!(app.popup, Some(Popup::GitGraph));
        assert_eq!(app.focus_request, Some(ids::graph()));
        app.ask(question());
        app.answer_dialog(false);
        assert_eq!(app.popup, Some(Popup::GitGraph), "cancelled, too");
        // Conflicts are resolved in the window: the graph under the question goes, and the question stays.
        app.ask(question());
        app.close_git_graph();
        assert_eq!(app.popup, Some(Popup::Dialog));
        app.answer_dialog(true);
        assert_eq!(app.popup, None);
        // Another popup takes the graph's place for good.
        app.present(Popup::GitGraph);
        app.present(Popup::Settings);
        app.dismiss_popup(true);
        assert_eq!(app.popup, None);
    }

    /// "Copy This Change" (#115): the menu of a change offers it, beside Rollback for a local change and on its own
    /// for a commit's; it and the command (the change the caret is in) copy the change as `git diff -U0` writes it.
    #[test]
    fn a_change_is_copied_as_git_writes_it() {
        use crate::canvas::TextSel;
        use crate::core::diff::Side;
        use crate::core::text_editing::TextPosition;

        fn settle(app: &mut App) {
            for _ in crate::patience() {
                app.viewer.tick();
                if !app.viewer.is_loading && app.viewer.document().is_some() {
                    return;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            panic!("the diff did not load");
        }
        fn copied(app: &App) -> Option<&str> {
            match app.requests.last() {
                Some(PlatformRequest::Copy(text)) => Some(text.as_str()),
                _ => None,
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("repo");
        std::fs::create_dir_all(root.join("src")).unwrap();
        for args in [&["init", "-q", "-b", "main"][..], &["config", "user.name", "Test Author"], &["config", "user.email", "test@example.com"],
                     &["config", "commit.gpgsign", "false"], &["config", "core.autocrlf", "false"]] {
            git(&root, args);
        }
        std::fs::write(root.join("src/Cart.kt"), "class Cart {\n    fun total() = 0\n    fun count() = 1\n}\n").unwrap();
        git(&root, &["add", "-A"]);
        git(&root, &["commit", "-q", "-m", "first"]);
        std::fs::write(root.join("src/Cart.kt"), "class Cart {\n    fun total() = 1\n    fun count() = 1\n    fun empty() = true\n}\n").unwrap();

        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        let mut p = Project::new(1, root.clone());
        p.refresh();
        app.projects = vec![p];
        app.next_project_id = 2;
        app.selected = Some(1);
        for _ in crate::patience() {
            app.tick();
            app.drain_events();
            if app.projects[0].has_loaded && !app.projects[0].is_refreshing {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        app.sync_viewer();
        settle(&mut app);
        assert_eq!(app.viewer.hunk_count(), 2);

        let copy = l("Copy This Change", "复制这一处变更");
        app.context_hunk = Some(1);
        let mut items = app.viewer_context_menu();
        let at = items.iter().position(|i| i.title == copy).expect("the menu of a change offers it");
        assert_eq!(items[at + 1].title, l("Rollback This Change", "回滚这一处变更"));
        (items[at].action.take().unwrap())(&mut app);
        assert_eq!(copied(&app), Some("--- a/src/Cart.kt\n+++ b/src/Cart.kt\n@@ -3,0 +4 @@ class Cart {\n+    fun empty() = true\n"));
        assert_eq!(app.toast.as_ref().map(|t| t.text.clone()), Some(l("Copied a change in Cart.kt", "已复制 Cart.kt 里的一处变更")));
        // Not on a change: not offered.
        app.context_hunk = None;
        assert!(!app.viewer_context_menu().iter().any(|i| i.title == copy));

        // The command: the change the caret is in, else the highlighted one, else none.
        app.viewer.canvas.selection = Some(TextSel::caret(Side::Right, TextPosition::new(1, 4)));
        app.copy_current_change();
        assert_eq!(copied(&app), Some("--- a/src/Cart.kt\n+++ b/src/Cart.kt\n@@ -2 +2 @@ class Cart {\n-    fun total() = 0\n+    fun total() = 1\n"));
        app.viewer.canvas.selection = Some(TextSel::caret(Side::Right, TextPosition::new(0, 0)));
        app.viewer.canvas.focused_hunk = Some(1);
        app.requests.clear();
        app.copy_current_change();
        assert_eq!(copied(&app), Some("--- a/src/Cart.kt\n+++ b/src/Cart.kt\n@@ -3,0 +4 @@ class Cart {\n+    fun empty() = true\n"));
        app.viewer.canvas.focused_hunk = None;
        app.requests.clear();
        app.copy_current_change();
        assert!(app.requests.is_empty());
        assert_eq!(app.toast.as_ref().map(|t| t.text.clone()), Some(l("No change is highlighted in the diff", "diff 里没有选中的变更")));

        // A commit's diff: offered on its own, nothing to roll back.
        git(&root, &["commit", "-q", "-a", "-m", "second"]);
        let rev = |name: &str| {
            let out = Command::new("git").args(["rev-parse", name]).current_dir(&root).output().unwrap();
            String::from_utf8(out.stdout).unwrap().trim().to_string()
        };
        let request = DiffRequest {
            root: root.clone(),
            path: "src/Cart.kt".into(),
            old_path: None,
            kind: Some(git::ChangeKind::Modified),
            source: Source::Commit { hash: rev("HEAD"), parent: Some(rev("HEAD~1")) },
            ignore_whitespace: false,
            index_version: None,
        };
        app.viewer.open(request, None, false);
        settle(&mut app);
        app.context_hunk = Some(0);
        let mut items = app.viewer_context_menu();
        assert_eq!(items[0].title, copy);
        assert!(items[1].separator, "a line under it");
        assert!(!items.iter().any(|i| i.title == l("Rollback This Change", "回滚这一处变更")));
        (items[0].action.take().unwrap())(&mut app);
        assert_eq!(copied(&app), Some("--- a/src/Cart.kt\n+++ b/src/Cart.kt\n@@ -2 +2 @@ class Cart {\n-    fun total() = 0\n+    fun total() = 1\n"));
    }
}
