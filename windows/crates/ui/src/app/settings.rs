//! User preferences, kept in a small `key=value` file (on Windows, `%APPDATA%\DiffCode\settings.ini`).

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Path, PathBuf};

use super::project_scripts::ProjectScript;
use crate::ai_api::{Endpoint, KeyPlace};
use crate::core::ai::{self, MessageFormat};
use crate::core::external_editor::{self, ExternalEditor, KeptEditors};
use crate::core::lang::l;
use crate::core::line_mark::LineMark;
use crate::layout::{Preset, SizeKey, Sizes};
use crate::markdown::MarkdownMode;
use crate::pane_tree::PaneTree;
use crate::platform::WindowPlace;

pub const UI_FONT_RANGE: (f32, f32) = (11.0, 17.0);
pub const CODE_FONT_RANGE: (f32, f32) = (9.0, 24.0);
pub const TERMINAL_FONT_RANGE: (f32, f32) = (9.0, 24.0);
/// Unchanged lines kept on each side of a change when unchanged code is folded.
pub const FOLD_CONTEXT_RANGE: (usize, usize) = (0, 20);
/// The sidebar holds the project list and the file tree, so it may grow wider than a plain list.
pub const SIDEBAR_RANGE: (f32, f32) = (200.0, 480.0);
/// The commit message box with its button row; dragged by the line above it.
pub const COMMIT_BOX_RANGE: (f32, f32) = (96.0, 640.0);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Appearance {
    System,
    Light,
    Dark,
}

impl Appearance {
    pub const ALL: [Appearance; 3] = [Appearance::System, Appearance::Light, Appearance::Dark];

    pub fn title(self) -> String {
        match self {
            Appearance::System => l("System", "跟随系统"),
            Appearance::Light => l("Light", "浅色"),
            Appearance::Dark => l("Dark", "深色"),
        }
    }

    fn key(self) -> &'static str {
        match self {
            Appearance::System => "system",
            Appearance::Light => "light",
            Appearance::Dark => "dark",
        }
    }
}

/// What the Log's details show (D#102): the message over the files, as always, or only one of them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LogDetails {
    All,
    Message,
    Files,
}

impl LogDetails {
    pub const ALL: [LogDetails; 3] = [LogDetails::All, LogDetails::Message, LogDetails::Files];

    pub fn title(self) -> String {
        match self {
            LogDetails::All => l("All", "全部"),
            LogDetails::Message => l("Message", "信息"),
            LogDetails::Files => l("Files", "文件"),
        }
    }

    fn key(self) -> &'static str {
        match self {
            LogDetails::All => "all",
            LogDetails::Message => "message",
            LogDetails::Files => "files",
        }
    }

    fn from_key(key: &str) -> Option<LogDetails> {
        LogDetails::ALL.into_iter().find(|d| d.key() == key)
    }
}

/// The cursor's shape in terminals (#121), unless the program in one chooses its own.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TerminalCursor {
    Block,
    Bar,
    Underline,
}

impl TerminalCursor {
    pub const ALL: [TerminalCursor; 3] = [TerminalCursor::Block, TerminalCursor::Bar, TerminalCursor::Underline];

    pub fn title(self) -> String {
        match self {
            TerminalCursor::Block => l("Block", "方块"),
            TerminalCursor::Bar => l("Bar", "竖线"),
            TerminalCursor::Underline => l("Underline", "下划线"),
        }
    }

    pub fn shape(self) -> crate::terminal::CursorShape {
        match self {
            TerminalCursor::Block => crate::terminal::CursorShape::Block,
            TerminalCursor::Bar => crate::terminal::CursorShape::Beam,
            TerminalCursor::Underline => crate::terminal::CursorShape::Underline,
        }
    }

    fn key(self) -> &'static str {
        match self {
            TerminalCursor::Block => "block",
            TerminalCursor::Bar => "bar",
            TerminalCursor::Underline => "underline",
        }
    }

    fn from_key(key: &str) -> Option<TerminalCursor> {
        TerminalCursor::ALL.into_iter().find(|c| c.key() == key)
    }
}

/// The editing caret's shape in code (#128): a bar between characters, as it always was, or a block or an underline
/// on the character after it. In the order of the terminal's, so the two rows of Settings line up.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CodeCursor {
    Block,
    Bar,
    Underline,
}

impl CodeCursor {
    pub const ALL: [CodeCursor; 3] = [CodeCursor::Block, CodeCursor::Bar, CodeCursor::Underline];

    pub fn title(self) -> String {
        match self {
            CodeCursor::Block => TerminalCursor::Block.title(),
            CodeCursor::Bar => TerminalCursor::Bar.title(),
            CodeCursor::Underline => TerminalCursor::Underline.title(),
        }
    }

    pub fn caret(self) -> crate::canvas::CaretStyle {
        match self {
            CodeCursor::Block => crate::canvas::CaretStyle::Block,
            CodeCursor::Bar => crate::canvas::CaretStyle::Bar,
            CodeCursor::Underline => crate::canvas::CaretStyle::Underline,
        }
    }

    fn key(self) -> &'static str {
        match self {
            CodeCursor::Block => "block",
            CodeCursor::Bar => "bar",
            CodeCursor::Underline => "underline",
        }
    }

    fn from_key(key: &str) -> Option<CodeCursor> {
        CodeCursor::ALL.into_iter().find(|c| c.key() == key)
    }
}

/// What stands for a commit's author in the Log and the Git graph (#82).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AuthorAvatars {
    /// Their name alone.
    Off,
    /// A letter in a circle, coloured by the name.
    Letters,
    /// GitHub's picture for the commit email, for a repository on github.com; else the letter.
    GitHub,
}

impl AuthorAvatars {
    pub const ALL: [AuthorAvatars; 3] = [AuthorAvatars::Off, AuthorAvatars::Letters, AuthorAvatars::GitHub];

    pub fn title(self) -> String {
        match self {
            AuthorAvatars::Off => l("Off", "不显示"),
            AuthorAvatars::Letters => l("Initials", "首字母"),
            AuthorAvatars::GitHub => l("GitHub", "GitHub 头像"),
        }
    }

    fn key(self) -> &'static str {
        match self {
            AuthorAvatars::Off => "off",
            AuthorAvatars::Letters => "letters",
            AuthorAvatars::GitHub => "github",
        }
    }

    fn from_key(key: &str) -> Option<AuthorAvatars> {
        AuthorAvatars::ALL.into_iter().find(|a| a.key() == key)
    }

    /// Whether GitHub's picture may be asked for in a repository: the setting says so and GitHub hosts it.
    pub fn github(self, on_github: bool) -> bool {
        self == AuthorAvatars::GitHub && on_github
    }
}

/// Where the projects show: a list in the sidebar, tabs along the top (#64), or pictures at the left edge (#148).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProjectPlace {
    List,
    Tabs,
    Rail,
}

impl ProjectPlace {
    pub const ALL: [ProjectPlace; 3] = [ProjectPlace::List, ProjectPlace::Tabs, ProjectPlace::Rail];

    pub fn title(self) -> String {
        match self {
            ProjectPlace::List => l("List", "左侧列表"),
            ProjectPlace::Tabs => l("Top Tabs", "顶部标签"),
            ProjectPlace::Rail => l("Icons", "左侧图标栏"),
        }
    }

    fn key(self) -> &'static str {
        match self {
            ProjectPlace::List => "list",
            ProjectPlace::Tabs => "tabs",
            ProjectPlace::Rail => "rail",
        }
    }

    fn from_key(key: &str) -> Option<ProjectPlace> {
        ProjectPlace::ALL.into_iter().find(|p| p.key() == key)
    }
}

/// How the projects are listed (#142): as the user dragged them, or the one changed last first.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProjectOrder {
    Manual,
    Recent,
}

impl ProjectOrder {
    pub const ALL: [ProjectOrder; 2] = [ProjectOrder::Manual, ProjectOrder::Recent];

    pub fn title(self) -> String {
        match self {
            ProjectOrder::Manual => l("My Order", "手动"),
            ProjectOrder::Recent => l("Last Change", "最近修改"),
        }
    }

    fn key(self) -> &'static str {
        match self {
            ProjectOrder::Manual => "manual",
            ProjectOrder::Recent => "recent",
        }
    }

    fn from_key(key: &str) -> Option<ProjectOrder> {
        ProjectOrder::ALL.into_iter().find(|o| o.key() == key)
    }
}

/// What a double-click on a branch in the Git graph does (#131): check it out, as it always did, or list what the
/// current branch changed since it forked from that one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BranchDoubleClick {
    Checkout,
    Compare,
    /// Nothing at all: a double-click is easy to land by accident, and both of the others are in the right-click menu.
    Nothing,
}

impl BranchDoubleClick {
    pub const ALL: [BranchDoubleClick; 3] = [BranchDoubleClick::Checkout, BranchDoubleClick::Compare, BranchDoubleClick::Nothing];

    pub fn title(self) -> String {
        match self {
            BranchDoubleClick::Checkout => l("Check out", "检出"),
            BranchDoubleClick::Compare => l("Show changes", "查看变更"),
            BranchDoubleClick::Nothing => l("None", "无"),
        }
    }

    fn key(self) -> &'static str {
        match self {
            BranchDoubleClick::Checkout => "checkout",
            BranchDoubleClick::Compare => "compare",
            BranchDoubleClick::Nothing => "none",
        }
    }

    fn from_key(key: &str) -> Option<BranchDoubleClick> {
        BranchDoubleClick::ALL.into_iter().find(|c| c.key() == key)
    }
}

/// How the Git graph's branch list of one repository was folded (#131): the sections closed and the folders open.
/// Kept once the user folds or unfolds anything there; until then the list opens as it always did.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BranchFolds {
    /// "local", "remote", "tags", "recent".
    pub closed_sections: Vec<String>,
    /// "local:feature", "remote:origin", "remote:origin/release".
    pub open_folders: Vec<String>,
}

impl BranchFolds {
    /// One line of the file: `s:tags p:remote:origin`. Neither can hold a space: section keys are ours, and folder
    /// keys are made of branch and remote names, which git never lets have one.
    fn to_line(&self) -> String {
        let mut sections = self.closed_sections.clone();
        sections.sort();
        let mut folders = self.open_folders.clone();
        folders.sort();
        sections.iter().map(|k| format!("s:{k}")).chain(folders.iter().map(|k| format!("p:{k}"))).collect::<Vec<_>>().join(" ")
    }

    fn from_line(line: &str) -> BranchFolds {
        let mut folds = BranchFolds::default();
        for word in line.split_whitespace() {
            if let Some(k) = word.strip_prefix("s:") {
                folds.closed_sections.push(k.to_string());
            } else if let Some(k) = word.strip_prefix("p:") {
                folds.open_folders.push(k.to_string());
            }
        }
        folds
    }
}

/// What writes commit messages (#35, #123).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AiTool {
    /// A command line of the user's own.
    Command(String),
    /// A service with an OpenAI-compatible API.
    Api(Endpoint),
}

impl AiTool {
    /// For the menus and the tooltips: the command's program, or the service's model.
    pub fn name(&self) -> String {
        match self {
            AiTool::Command(command) => ai::name_of(command),
            AiTool::Api(api) => api.model.clone(),
        }
    }
}

/// How generated commit messages are written (#123).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MessageStyle {
    /// As the repository's recent commits are.
    Recent,
    Conventional,
    /// To the user's own requirements (`Settings::message_requirements`).
    Custom,
}

impl MessageStyle {
    const ALL: [MessageStyle; 3] = [MessageStyle::Recent, MessageStyle::Conventional, MessageStyle::Custom];

    pub fn title(self) -> String {
        match self {
            MessageStyle::Recent => l("Like recent commits", "跟随仓库最近的提交"),
            MessageStyle::Conventional => "Conventional Commits".to_string(),
            MessageStyle::Custom => l("Custom", "自定义"),
        }
    }

    fn key(self) -> &'static str {
        match self {
            MessageStyle::Recent => "recent",
            MessageStyle::Conventional => "conventional",
            MessageStyle::Custom => "custom",
        }
    }

    fn from_key(key: &str) -> Option<MessageStyle> {
        MessageStyle::ALL.into_iter().find(|s| s.key() == key)
    }
}

/// The interface language; read once at launch, so a change shows after a restart.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Language {
    System,
    English,
    Chinese,
}

impl Language {
    pub const ALL: [Language; 3] = [Language::System, Language::English, Language::Chinese];

    /// Language names in their own language, so people find theirs whatever the interface shows.
    pub fn title(self) -> String {
        match self {
            Language::System => l("System", "跟随系统"),
            Language::English => "English".into(),
            Language::Chinese => "简体中文".into(),
        }
    }

    pub fn is_chinese(self, system_chinese: bool) -> bool {
        match self {
            Language::System => system_chinese,
            Language::English => false,
            Language::Chinese => true,
        }
    }

    fn key(self) -> &'static str {
        match self {
            Language::System => "system",
            Language::English => "en",
            Language::Chinese => "zh-Hans",
        }
    }
}

/// The intervals, in minutes, Settings offers for the automatic fetch (#51); 0 off.
pub const AUTO_FETCH_CHOICES: [u32; 5] = [0, 5, 10, 30, 60];

/// The levels Settings offers for searching a chosen folder for repositories (D#101), and the usual one.
pub const SCAN_DEPTHS: std::ops::RangeInclusive<u32> = 1..=8;
pub const DEFAULT_SCAN_DEPTH: u32 = 3;

/// The groups Settings is in, listed down its left side.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SettingsSection {
    General,
    Themes,
    Fonts,
    Viewer,
    Git,
    Tools,
}

impl SettingsSection {
    pub const ALL: [SettingsSection; 6] = [
        SettingsSection::General,
        SettingsSection::Themes,
        SettingsSection::Fonts,
        SettingsSection::Viewer,
        SettingsSection::Git,
        SettingsSection::Tools,
    ];

    pub fn title(self) -> String {
        match self {
            SettingsSection::General => l("General", "通用"),
            SettingsSection::Themes => l("Themes", "主题"),
            SettingsSection::Fonts => l("Fonts", "字体"),
            SettingsSection::Viewer => l("Code View", "代码视图"),
            SettingsSection::Git => "Git".to_string(),
            SettingsSection::Tools => l("Tools", "工具"),
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Settings {
    pub appearance: Appearance,
    /// The colours the window is drawn in, `appearance` picking their light or dark side: a built-in scheme
    /// ("default", "solarized", "dracula") or `custom:` and the name of a file in the themes folder (#26). Kept as
    /// written even when unknown (a later version's, a file since removed): it then draws in the default colours.
    pub light_scheme: String,
    pub dark_scheme: String,
    pub language: Language,
    /// Code size in the viewer.
    pub font_size: f32,
    /// Interface text (lists, headers, popups); everything in the chrome scales from it.
    pub ui_font_size: f32,
    pub terminal_font_size: f32,
    /// Font families picked for code and for terminals; None: the default monospace face.
    pub code_font: Option<String>,
    pub terminal_font: Option<String>,
    /// The cursor's shape in terminals, unless the program there chooses one (#121).
    pub terminal_cursor: TerminalCursor,
    /// The editing caret's shape in code (#128).
    pub code_cursor: CodeCursor,
    pub unified: bool,
    /// Soft-wrap long lines in the viewer instead of scrolling sideways.
    pub wrap_lines: bool,
    /// How a Markdown file opens (#42), and how a comparison of one does: each keeps the view last picked for it.
    pub markdown_file_view: MarkdownMode,
    pub markdown_diff_view: MarkdownMode,
    /// Whether rendered Markdown fetches the pictures it names on the web; off, they show as their names.
    pub markdown_web_pictures: bool,
    /// Fold unchanged code away, keeping `fold_context` lines on each side of every change (#22).
    pub fold_unchanged: bool,
    pub fold_context: usize,
    pub ignore_whitespace: bool,
    pub flat_list: bool,
    /// The tests and the images of a list of files under headers of their own (`FilesApart`). Saved as "testsApart": it was
    /// for the tests alone at first.
    pub files_apart: bool,
    /// Untracked files are listed among the changes instead of under a header of their own (#222).
    pub new_files_among: bool,
    /// What is typed over a list of files is a regular expression (#213).
    pub filters_by_pattern: bool,
    /// The features pointed out already, or in use without that (`FeatureTip`).
    pub seen_tips: Vec<String>,
    /// The floor plan the window is laid out by (#43), and the lengths of its parts as dragged (unscaled).
    pub layout: Preset,
    pub sizes: Sizes,
    /// Which parts show: the sidebar, the list, the viewer. The terminals' switch is `terminal_visible`.
    pub sidebar_visible: bool,
    pub list_visible: bool,
    pub viewer_visible: bool,
    /// The Git graph is docked over the list and the viewer (#165), rather than dropping down from a branch; and folded
    /// there to its toolbar.
    pub graph_visible: bool,
    pub graph_folded: bool,
    /// The Log lists the commits below a docked graph too (#179), rather than only what is picked in the graph.
    pub log_list_with_graph: bool,
    /// The file tree is a tab beside Changes and Log (#167), rather than under the projects in the sidebar.
    pub tree_in_list: bool,
    pub commit_box_height: f32,
    /// With the list across the top of the viewer (#43), the commit box stands at its right, this wide; and so do the
    /// selected commit's details in the Log (unscaled).
    pub commit_box_width: f32,
    pub log_details_width: f32,
    /// How tall the projects may grow above the file tree, as the user dragged it (unscaled); None is automatic.
    pub projects_height: Option<f32>,
    /// How tall the selected commit's details are under the Log's commits, as the user dragged them (unscaled); None
    /// is the usual height.
    pub log_details_height: Option<f32>,
    /// The most a commit's message may take of those details, as the user dragged the line under it (unscaled); None
    /// shares them out by itself.
    pub log_message_height: Option<f32>,
    /// What the selected commit's details show (D#102).
    pub log_details: LogDetails,
    /// Repository path → full ref name → explicit choice, including unstarred defaults.
    pub branch_favorites: HashMap<String, HashMap<String, bool>>,
    /// Each project's scripts in their order (#121), by the project's folder (`project_tree::key`).
    pub project_scripts: BTreeMap<String, Vec<ProjectScript>>,
    /// The scripts every project has (#136), in their order.
    pub global_scripts: Vec<ProjectScript>,
    /// The names the user gave projects in DiffCode (#127), by the project's folder (`project_tree::key`); the folders
    /// keep their own.
    pub project_names: BTreeMap<String, String>,
    /// The folder of its repository a project is narrowed to ("src/pay"), by the project's folder (`project_tree::key`).
    pub project_folders: BTreeMap<String, String>,
    /// The files the user marked (#221), as paths in the repository, by the project's folder (`project_tree::key`).
    pub file_marks: BTreeMap<String, BTreeSet<String>>,
    /// The lines of files the user marked (#221), by the project's key and the file's path, from the top of each file down.
    pub line_marks: BTreeMap<String, BTreeMap<String, Vec<LineMark>>>,
    /// The Git graph dropdown over the whole window (its Maximize button).
    pub git_graph_maximized: bool,
    /// The Git graph shows its branch list, on its left (#165).
    pub git_graph_branches: bool,
    /// How wide the Git graph's branch list is, as the user dragged it (unscaled); None is the usual width.
    pub git_graph_branches_width: Option<f32>,
    /// The Git graph shows the selected commit's message and files on its right (#77).
    pub git_graph_details: bool,
    /// How wide those details are, as the user dragged them (unscaled); None is the usual width.
    pub git_graph_details_width: Option<f32>,
    /// A file in conflict shows in three panes (#178): HEAD's version, the result and the incoming one; off, in two.
    pub three_pane_merge: bool,
    /// How much of the side-by-side diff the left side takes, as the user dragged the line between them; None is half.
    pub diff_split: Option<f32>,
    /// Keep the file tree's selection on whatever file the viewer shows.
    pub follow_file: bool,
    /// The file tree lists files `.gitignore` leaves out as well (#24, #34).
    pub show_ignored_files: bool,
    /// The file tree shows each file's size, write time and last commit beside its name.
    pub tree_file_details: bool,
    /// The Changes list is git's index, staged and unstaged, and Commit commits what is staged (#35); off, ticks pick
    /// what to commit and the index is left alone.
    pub use_staging_area: bool,
    /// Commit and Push shows the push dialog before pushing (#62); off, it pushes to the upstream at once.
    pub confirm_commit_push: bool,
    /// main and master can be force-pushed like other branches (#228).
    pub force_push_protected: bool,
    /// The commit button pushes after the commit, and says so (#121): the way last picked in its menu.
    pub commit_then_push: bool,
    /// What git's settings said about pulls ("none", "merge", "rebase") when the other way was picked last (`pull_way`).
    pub pulls_otherwise: Vec<String>,
    /// The proxy git uses for remotes over HTTPS and SSH, such as http://127.0.0.1:7890 (#66); None: git's own settings.
    pub network_proxy: Option<String>,
    /// The command new terminals in this computer's folders run, such as Git Bash (#92); None: the usual shell.
    pub terminal_shell: Option<String>,
    /// The program a double-click opens the file tree's files in (#104); None: DiffCode shows them.
    pub tree_open_app: Option<PathBuf>,
    /// The terminals were on screen when DiffCode last quit, so they come back with it (#40).
    pub terminal_visible: bool,
    /// Every terminal tab open when DiffCode last quit, to open again (#88); None: saved by a version without them.
    pub terminal_tabs: Option<Vec<SavedTerminalTab>>,
    /// Projects in the sidebar, in order, and the one selected.
    pub projects: Vec<PathBuf>,
    pub selected_project: Option<PathBuf>,
    /// The projects whose repositories inside are folded away in the sidebar, and the groups folded away.
    pub collapsed: Vec<PathBuf>,
    /// Plain folders the user added (not repositories themselves): the repositories in each are listed under it as
    /// a group (#32).
    pub groups: Vec<PathBuf>,
    /// What the user calls groups (#180), by their keys: every group of the user's own, which `groups` has as "own:" and
    /// something unique, and folders with a name given in DiffCode.
    pub group_names: BTreeMap<String, String>,
    /// Projects put in a group by the user, or out of the one their folder is in (`project_tree::Groups::chosen`).
    pub project_groups: BTreeMap<String, String>,
    /// Repositories taken out of the list that are inside a project or a group still there: a refresh, which lists
    /// what it finds in it, leaves these out (#121). Adding one again takes it off this list.
    pub removed: Vec<PathBuf>,
    /// Projects and groups set aside below the sidebar's divider, as less used (#64), and whether they are folded away.
    pub inactive: Vec<PathBuf>,
    pub inactive_folded: bool,
    /// Whether the column of pictures shows them too (#177): its own, folded away until asked for.
    pub rail_less_used: bool,
    /// Where the projects show: the sidebar's list, tabs (#64) or pictures at the left edge (#148).
    pub project_place: ProjectPlace,
    /// The projects as the user dragged them, or the one changed last first (#142).
    pub project_order: ProjectOrder,
    /// When each project last changed, in seconds since 1970, by its folder (`project_tree::key`), as the list goes by it
    /// when it is ordered so: taken now and then from the projects themselves.
    pub project_changes: BTreeMap<String, f64>,
    /// What stands for a commit's author in the Log and the Git graph (#82).
    pub author_avatars: AuthorAvatars,
    /// What a double-click on a branch in the Git graph does (#131).
    pub branch_double_click: BranchDoubleClick,
    /// A system notification when a command that ran for a while in a terminal finishes in the background (#134).
    pub notify_command_end: bool,
    /// Whether `DiffCode terminal` opens terminal tabs (#226): off until the user allows it, as other programs run commands
    /// that way.
    pub terminal_from_command_line: bool,
    /// How each repository's branch list in the Git graph was last folded (#131), by the repository's folder.
    pub branch_folds: HashMap<String, BranchFolds>,
    /// The window's place when it last closed.
    pub window: Option<WindowPlace>,
    /// How large the window of a single file was when the last one closed, in points.
    pub file_window: Option<(i32, i32)>,
    pub recent_actions: Vec<String>,
    /// The user's own shortcuts (#74): a command and its keys ("Ctrl+Shift+K"), empty for none. Those not here are the
    /// defaults.
    pub shortcuts: Vec<(String, String)>,
    /// Look for a newer release at launch and daily (Windows).
    pub check_updates: bool,
    /// A release the user chose to skip: not offered again until a newer one.
    pub skipped_update: Option<String>,
    /// The editors files are opened in (#215): F4's, and others for a file's menu.
    pub editors: KeptEditors,
    /// The AI tool that writes commit messages and reviews commits (#35), a command line such as `claude -p`; None
    /// until one is chosen.
    pub ai_command: Option<String>,
    /// A service with an OpenAI-compatible API (#123), kept while a command is used.
    pub ai_api: Option<Endpoint>,
    /// The service writes the commit messages, not the command.
    pub ai_uses_api: bool,
    /// Where its key was put, when it has one. The key itself is never in the settings.
    pub ai_key_place: Option<KeyPlace>,
    /// How generated commit messages are written (#123).
    pub message_style: MessageStyle,
    /// The user's own requirements for them, kept while another style is chosen.
    pub message_requirements: String,
    /// How often, in minutes, the remotes of every project are fetched (#51); 0 never.
    pub auto_fetch_minutes: u32,
    /// How many levels down a chosen folder that is not a repository is searched for repositories (D#101).
    pub scan_depth: u32,
    /// Scroll bars drawn wide and strong, as VS Code draws them, so they are easy to find and to grab.
    pub prominent_scrollbars: bool,
    /// The file in miniature beside the code (#126).
    pub show_minimap: bool,
    /// Turning the wheel on past the end of a diff moves to the next or previous file (PR #50); off, it just stops.
    pub scroll_into_next_file: bool,
    /// What was last typed to add a repository over SSH (#13): `me@server:/srv/app`.
    pub last_ssh_location: Option<String>,
    /// The two files last compared, when one of them was a server's (#197): proposed the next time.
    pub compared_files: Option<[String; 2]>,
    /// The folder the last clone went in (#196), where the next one is proposed.
    pub clone_folder: Option<PathBuf>,
    /// A window of one folder's repositories: what it saves leaves the project list, the selected and folded
    /// projects and the window's place to the main window.
    pub single_repository: bool,
    file: Option<PathBuf>,
    /// The values as this program last read or wrote them (see `save`).
    written: Written,
}

/// Each key's values as last read from or written to the file, in the file's order. Not compared: two settings are
/// equal when their values are.
#[derive(Clone, Debug, Default)]
struct Written(RefCell<Vec<(String, Vec<String>)>>);

impl PartialEq for Written {
    fn eq(&self, _: &Self) -> bool {
        true
    }
}

/// Lines grouped by key, keys in the order they first appear (`project` and the like take a line per value).
fn grouped(lines: Vec<(String, String)>) -> Vec<(String, Vec<String>)> {
    let mut groups: Vec<(String, Vec<String>)> = Vec::new();
    for (k, v) in lines {
        match groups.iter_mut().find(|(key, _)| *key == k) {
            Some((_, values)) => values.push(v),
            None => groups.push((k, vec![v])),
        }
    }
    groups
}

fn values<'a>(groups: &'a [(String, Vec<String>)], key: &str) -> &'a [String] {
    groups.iter().find(|(k, _)| k == key).map_or(&[], |(_, v)| v.as_slice())
}

/// What a window of one folder's repositories never writes.
const MAIN_WINDOW_KEYS: [&str; 12] = [
    "project",
    "selectedProject",
    "collapsed",
    "group",
    "removed",
    "inactive",
    "inactiveFolded",
    "railLessUsed",
    "window",
    "terminalTab",
    "terminalTabsSaved",
    "projectChange",
];

/// A terminal tab to open again when DiffCode starts (#88): the project it belongs to (its folder; empty for a tab of
/// the home folder), the folder it was opened in, and whether it was the one last used there. One divided into panes
/// (#121) has their layout too, with each pane's folder, and which was used last; `directory` is then that pane's.
#[derive(Clone, Debug, PartialEq)]
pub struct SavedTerminalTab {
    pub project: String,
    pub directory: PathBuf,
    pub active: bool,
    /// None for a tab of one pane, as every tab was before there were panes.
    pub panes: Option<PaneTree<String>>,
    pub active_pane: usize,
}

impl SavedTerminalTab {
    /// A line of the settings file: what it is, and for a tab with panes the one used last and their layout after it.
    fn line(&self) -> String {
        let mut out = format!("{}\t{}\t{}", if self.active { "1" } else { "0" }, self.project, self.directory.display());
        if let Some(panes) = &self.panes {
            out += &format!("\t{}\t{}", self.active_pane, panes.encoded().join("\t"));
        }
        out
    }

    fn parse(line: &str) -> Option<SavedTerminalTab> {
        let mut parts = line.splitn(3, '\t');
        let (active, project, rest) = (parts.next()?, parts.next()?, parts.next()?);
        let mut tab = SavedTerminalTab { project: project.to_string(), directory: PathBuf::from(rest), active: active == "1", panes: None, active_pane: 0 };
        let words: Vec<&str> = rest.split('\t').collect();
        if let [directory, pane, layout @ ..] = words.as_slice() {
            if let (Ok(pane), Some(panes)) = (pane.parse(), PaneTree::decode(layout).filter(PaneTree::is_split)) {
                tab.directory = PathBuf::from(directory);
                tab.panes = Some(panes);
                tab.active_pane = pane;
            }
        }
        Some(tab)
    }
}

fn clamp(v: f32, (lo, hi): (f32, f32)) -> f32 {
    v.clamp(lo, hi)
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            // First launch is dark; a choice made in Settings is kept.
            appearance: Appearance::Dark,
            light_scheme: "default".into(),
            dark_scheme: "default".into(),
            language: Language::System,
            font_size: 12.0,
            ui_font_size: 13.0,
            terminal_font_size: 12.0,
            code_font: None,
            terminal_font: None,
            terminal_cursor: TerminalCursor::Block,
            code_cursor: CodeCursor::Bar,
            unified: false,
            wrap_lines: false,
            markdown_file_view: MarkdownMode::Rendered,
            markdown_diff_view: MarkdownMode::Source,
            markdown_web_pictures: false,
            fold_unchanged: false,
            fold_context: 3,
            ignore_whitespace: false,
            flat_list: false,
            files_apart: false,
            new_files_among: false,
            filters_by_pattern: false,
            seen_tips: Vec::new(),
            layout: Preset::Standard,
            sizes: Sizes::default(),
            sidebar_visible: true,
            list_visible: true,
            viewer_visible: true,
            graph_visible: false,
            graph_folded: false,
            log_list_with_graph: false,
            tree_in_list: false,
            commit_box_height: 140.0,
            commit_box_width: 380.0,
            log_details_width: 460.0,
            projects_height: None,
            log_details_height: None,
            log_message_height: None,
            log_details: LogDetails::All,
            branch_favorites: HashMap::new(),
            project_scripts: BTreeMap::new(),
            global_scripts: Vec::new(),
            project_names: BTreeMap::new(),
            project_folders: BTreeMap::new(),
            file_marks: BTreeMap::new(),
            line_marks: BTreeMap::new(),
            git_graph_maximized: false,
            git_graph_branches: true,
            git_graph_branches_width: None,
            git_graph_details: true,
            git_graph_details_width: None,
            three_pane_merge: true,
            diff_split: None,
            follow_file: false,
            show_ignored_files: false,
            tree_file_details: false,
            use_staging_area: false,
            confirm_commit_push: true,
            force_push_protected: false,
            commit_then_push: false,
            pulls_otherwise: Vec::new(),
            network_proxy: None,
            terminal_shell: None,
            tree_open_app: None,
            terminal_visible: false,
            terminal_tabs: None,
            inactive: Vec::new(),
            inactive_folded: false,
            rail_less_used: false,
            project_place: ProjectPlace::List,
            project_order: ProjectOrder::Manual,
            project_changes: BTreeMap::new(),
            author_avatars: AuthorAvatars::GitHub,
            branch_double_click: BranchDoubleClick::Checkout,
            notify_command_end: false,
            terminal_from_command_line: false,
            branch_folds: HashMap::new(),
            projects: Vec::new(),
            selected_project: None,
            collapsed: Vec::new(),
            groups: Vec::new(),
            group_names: BTreeMap::new(),
            project_groups: BTreeMap::new(),
            removed: Vec::new(),
            window: None,
            file_window: None,
            recent_actions: Vec::new(),
            shortcuts: Vec::new(),
            check_updates: true,
            skipped_update: None,
            editors: KeptEditors::default(),
            ai_command: None,
            ai_api: None,
            ai_uses_api: false,
            ai_key_place: None,
            message_style: MessageStyle::Recent,
            message_requirements: String::new(),
            auto_fetch_minutes: 10,
            scan_depth: DEFAULT_SCAN_DEPTH,
            prominent_scrollbars: false,
            show_minimap: false,
            scroll_into_next_file: false,
            last_ssh_location: None,
            compared_files: None,
            clone_folder: None,
            single_repository: false,
            file: None,
            written: Written::default(),
        }
    }
}

// Encode both components so spaces, Unicode and '=' in repository paths round-trip through INI keys.
/// Several lines of text on one line of the file, and back.
fn escape_lines(text: &str) -> String {
    text.replace('\\', "\\\\").replace('\n', "\\n")
}

fn unescape_lines(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars();
    while let Some(c) = chars.next() {
        match (c, if c == '\\' { chars.next() } else { None }) {
            (_, Some('n')) => out.push('\n'),
            (_, Some(escaped)) => out.push(escaped),
            (c, None) => out.push(c),
        }
    }
    out
}

fn script_line(text: &str) -> Option<ProjectScript> {
    text.split_once('\t').map(|(name, command)| ProjectScript::new(name, command))
}

fn encode_favorite_key(text: &str) -> String {
    text.as_bytes().iter().map(|byte| format!("{byte:02x}")).collect()
}

fn decode_favorite_key(text: &str) -> Option<String> {
    if !text.len().is_multiple_of(2) || !text.is_ascii() { return None; }
    let bytes: Option<Vec<u8>> = (0..text.len()).step_by(2).map(|i| u8::from_str_radix(&text[i..i + 2], 16).ok()).collect();
    String::from_utf8(bytes?).ok()
}

/// "<line>.<path>.<text>.<before>.<after>", the texts as `encode_favorite_key` writes them.
fn encode_line_mark(path: &str, mark: &LineMark) -> String {
    let texts = [path, &mark.text, &mark.before, &mark.after].map(encode_favorite_key);
    format!("{}.{}", mark.line, texts.join("."))
}

fn decode_line_mark(value: &str) -> Option<(String, LineMark)> {
    let mut parts = value.split('.');
    let line = parts.next()?.parse().ok()?;
    let mut text = || decode_favorite_key(parts.next()?);
    let path = text().filter(|p| !p.is_empty())?;
    let mark = LineMark { line, text: text()?, before: text()?, after: text()? };
    parts.next().is_none().then_some((path, mark))
}

impl Settings {
    /// Reads the settings in `file`; missing or unreadable values keep their defaults.
    pub fn load(file: &Path) -> Settings {
        let mut s = Settings { file: Some(file.to_path_buf()), ..Settings::default() };
        let text = std::fs::read_to_string(file).unwrap_or_default();
        // Notepad may have saved it with a byte order mark, which would hide the first key.
        let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
        let mut map: HashMap<&str, &str> = HashMap::new();
        for line in text.lines() {
            let Some((k, v)) = line.split_once('=') else { continue };
            let (k, v) = (k.trim(), v.trim());
            match k {
                "project" => s.projects.push(PathBuf::from(v)),
                "collapsed" => s.collapsed.push(PathBuf::from(v)),
                "group" => s.groups.push(PathBuf::from(v)),
                "removed" => s.removed.push(PathBuf::from(v)),
                "inactive" => s.inactive.push(PathBuf::from(v)),
                "seenTip" => s.seen_tips.push(v.to_string()),
                "pullOtherwise" => s.pulls_otherwise.push(v.to_string()),
                "recentAction" => s.recent_actions.push(v.to_string()),
                "terminalTabsSaved" => {
                    s.terminal_tabs.get_or_insert_with(Vec::new);
                }
                "terminalTab" => {
                    if let Some(tab) = SavedTerminalTab::parse(v) {
                        s.terminal_tabs.get_or_insert_with(Vec::new).push(tab);
                    }
                }
                "shortcut" => {
                    let (id, keys) = v.split_once(' ').unwrap_or((v, ""));
                    s.shortcuts.push((id.to_string(), keys.trim().to_string()));
                }
                _ if k.starts_with("branchFolds.") => {
                    if let Some(repo) = decode_favorite_key(&k[12..]) {
                        s.branch_folds.insert(repo, BranchFolds::from_line(v));
                    }
                }
                _ if k.starts_with("branchFavorite.") => {
                    if let Some((repo, reference)) = k[15..].split_once('.') {
                        if let (Some(repo), Some(reference), Ok(choice)) = (decode_favorite_key(repo), decode_favorite_key(reference), v.parse::<bool>()) {
                            s.branch_favorites.entry(repo).or_default().insert(reference, choice);
                        }
                    }
                }
                // One line an editor, as a script has.
                "editor" => {
                    if let Some((name, command)) = v.split_once('\t').filter(|(_, command)| !command.is_empty()) {
                        s.editors.add(ExternalEditor { name: name.into(), command: command.into() });
                    }
                }
                // One line a script: its name, a tab, its command.
                "globalScript" => s.global_scripts.extend(script_line(v)),
                "projectChange" => {
                    if let Some((time, project)) = v.split_once('\t').and_then(|(t, p)| Some((t.parse::<f64>().ok()?, p))) {
                        s.project_changes.insert(project.to_string(), time);
                    }
                }
                _ if k.starts_with("script.") => {
                    if let (Some(project), Some(script)) = (decode_favorite_key(&k[7..]), script_line(v)) {
                        s.project_scripts.entry(project).or_default().push(script);
                    }
                }
                _ if k.starts_with("projectName.") => {
                    if let Some(project) = decode_favorite_key(&k[12..]).filter(|_| !v.is_empty()) {
                        s.project_names.insert(project, v.to_string());
                    }
                }
                _ if k.starts_with("projectFolder.") => {
                    if let (Some(project), Some(folder)) = (decode_favorite_key(&k[14..]), decode_favorite_key(v).filter(|f| !f.is_empty())) {
                        s.project_folders.insert(project, folder);
                    }
                }
                _ if k.starts_with("mark.") => {
                    if let (Some(project), Some(path)) = (decode_favorite_key(&k[5..]), decode_favorite_key(v).filter(|p| !p.is_empty())) {
                        s.file_marks.entry(project).or_default().insert(path);
                    }
                }
                _ if k.starts_with("lineMark.") => {
                    if let Some((project, (path, mark))) = decode_favorite_key(&k[9..]).zip(decode_line_mark(v)) {
                        s.line_marks.entry(project).or_default().entry(path).or_default().push(mark);
                    }
                }
                _ if k.starts_with("groupName.") => {
                    if let Some(group) = decode_favorite_key(&k[10..]).filter(|_| !v.is_empty()) {
                        s.group_names.insert(group, v.to_string());
                    }
                }
                _ if k.starts_with("projectGroup.") => {
                    if let Some(project) = decode_favorite_key(&k[13..]) {
                        s.project_groups.insert(project, v.to_string());
                    }
                }
                _ => {
                    map.insert(k, v);
                }
            }
        }
        let f = |k: &str| map.get(k).and_then(|v| v.parse::<f32>().ok());
        let b = |k: &str| map.get(k).map(|v| *v == "true");
        if let Some(v) = map.get("appearance") {
            s.appearance = Appearance::ALL.into_iter().find(|a| a.key() == *v).unwrap_or(Appearance::Dark);
        }
        let scheme = |key: &str| {
            map.get(key).filter(|v| !v.is_empty()).or_else(|| map.get("colorScheme").filter(|v| !v.is_empty()))
                .map(|v| v.to_string()).unwrap_or_else(|| "default".into())
        };
        s.light_scheme = scheme("lightColorScheme");
        s.dark_scheme = scheme("darkColorScheme");
        if let Some(v) = map.get("language") {
            s.language = Language::ALL.into_iter().find(|a| a.key() == *v).unwrap_or(Language::System);
        }
        if let Some(v) = f("fontSize") {
            s.font_size = clamp(v, CODE_FONT_RANGE);
        }
        if let Some(v) = f("uiFontSize") {
            s.ui_font_size = clamp(v, UI_FONT_RANGE);
        }
        if let Some(v) = f("terminalFontSize") {
            s.terminal_font_size = clamp(v, TERMINAL_FONT_RANGE);
        }
        let name = |k: &str| map.get(k).filter(|v| !v.is_empty()).map(|v| v.to_string());
        s.code_font = name("codeFont");
        s.terminal_font = name("terminalFont");
        s.terminal_cursor = map.get("terminalCursor").and_then(|v| TerminalCursor::from_key(v)).unwrap_or(TerminalCursor::Block);
        s.code_cursor = map.get("codeCursor").and_then(|v| CodeCursor::from_key(v)).unwrap_or(CodeCursor::Bar);
        s.unified = b("unified").unwrap_or(false);
        s.wrap_lines = b("wrapLines").unwrap_or(false);
        let view = |k: &str| map.get(k).and_then(|v| MarkdownMode::named(v));
        s.markdown_file_view = view("markdownFileView").unwrap_or(MarkdownMode::Rendered);
        s.markdown_diff_view = view("markdownDiffView").unwrap_or(MarkdownMode::Source);
        s.markdown_web_pictures = b("markdownWebPictures").unwrap_or(false);
        s.fold_unchanged = b("foldUnchanged").unwrap_or(false);
        if let Some(v) = map.get("foldContext").and_then(|v| v.parse::<usize>().ok()) {
            s.fold_context = v.clamp(FOLD_CONTEXT_RANGE.0, FOLD_CONTEXT_RANGE.1);
        }
        s.ignore_whitespace = b("ignoreWhitespace").unwrap_or(false);
        s.flat_list = b("flatList").unwrap_or(false);
        s.files_apart = b("testsApart").unwrap_or(false);
        s.new_files_among = b("newFilesAmong").unwrap_or(false);
        s.filters_by_pattern = b("filtersByPattern").unwrap_or(false);
        for key in SizeKey::ALL {
            if let Some(v) = f(key.name()) {
                let (lo, hi) = key.range();
                *s.sizes.get_mut(key) = v.clamp(lo, hi);
            }
        }
        // The terminals' placement before the floor plans (#38) picks the plan: under the diff is the standard one.
        s.layout = map.get("layout").and_then(|v| Preset::from_key(v)).unwrap_or(match b("terminalUnderDiff") {
            Some(false) => Preset::TerminalBottom,
            _ => Preset::Standard,
        });
        s.sidebar_visible = b("sidebarVisible").unwrap_or(true);
        s.list_visible = b("listVisible").unwrap_or(true);
        s.viewer_visible = b("viewerVisible").unwrap_or(true);
        s.graph_visible = b("graphVisible").unwrap_or(false);
        s.graph_folded = b("graphFolded").unwrap_or(false);
        s.log_list_with_graph = b("logListWithGraph").unwrap_or(false);
        s.tree_in_list = b("treeInList").unwrap_or(false);
        if let Some(v) = f("commitBoxHeight") {
            s.commit_box_height = clamp(v, COMMIT_BOX_RANGE);
        }
        if let Some(v) = f("commitBoxWidth") {
            s.commit_box_width = v.max(0.0);
        }
        if let Some(v) = f("logDetailsWidth") {
            s.log_details_width = v.max(0.0);
        }
        s.projects_height = f("projectsHeight").map(|v| v.max(0.0));
        s.log_details_height = f("logDetailsHeight").map(|v| v.max(0.0));
        s.log_message_height = f("logMessageHeight").map(|v| v.max(0.0));
        s.log_details = map.get("logDetails").and_then(|v| LogDetails::from_key(v)).unwrap_or(LogDetails::All);
        s.git_graph_maximized = b("gitGraphMaximized").unwrap_or(false);
        s.git_graph_branches = b("gitGraphBranches").unwrap_or(true);
        s.git_graph_branches_width = f("gitGraphBranchesWidth").map(|v| v.max(0.0));
        s.git_graph_details = b("gitGraphDetails").unwrap_or(true);
        s.git_graph_details_width = f("gitGraphDetailsWidth").map(|v| v.max(0.0));
        s.three_pane_merge = b("threePaneMerge").unwrap_or(true);
        s.diff_split = f("diffSplit").map(|v| v.clamp(0.05, 0.95));
        s.follow_file = b("followFile").unwrap_or(false);
        s.show_ignored_files = b("showIgnoredFiles").unwrap_or(false);
        s.tree_file_details = b("treeFileDetails").unwrap_or(false);
        s.use_staging_area = b("useStagingArea").unwrap_or(false);
        s.confirm_commit_push = b("confirmCommitPush").unwrap_or(true);
        s.force_push_protected = b("forcePushProtected").unwrap_or(false);
        s.commit_then_push = b("commitThenPush").unwrap_or(false);
        s.network_proxy = name("networkProxy");
        s.terminal_shell = name("terminalShell");
        s.tree_open_app = name("treeOpenApp").map(PathBuf::from);
        s.prominent_scrollbars = b("prominentScrollbars").unwrap_or(false);
        s.show_minimap = b("showMinimap").unwrap_or(false);
        s.notify_command_end = b("notifyCommandEnd").unwrap_or(false);
        s.terminal_from_command_line = b("terminalFromCommandLine").unwrap_or(false);
        s.scroll_into_next_file = b("scrollIntoNextFile").unwrap_or(false);
        s.terminal_visible = b("terminalVisible").unwrap_or(false);
        s.inactive_folded = b("inactiveFolded").unwrap_or(false);
        s.rail_less_used = b("railLessUsed").unwrap_or(false);
        // Before 0.54 there were only the list and the tabs.
        let tabs = if b("projectTabs").unwrap_or(false) { ProjectPlace::Tabs } else { ProjectPlace::List };
        s.project_place = map.get("projectPlace").and_then(|v| ProjectPlace::from_key(v)).unwrap_or(tabs);
        s.project_order = map.get("projectOrder").and_then(|v| ProjectOrder::from_key(v)).unwrap_or(ProjectOrder::Manual);
        s.author_avatars = map.get("authorAvatars").and_then(|v| AuthorAvatars::from_key(v)).unwrap_or(AuthorAvatars::GitHub);
        s.branch_double_click = map.get("branchDoubleClick").and_then(|v| BranchDoubleClick::from_key(v)).unwrap_or(BranchDoubleClick::Checkout);
        s.check_updates = b("checkUpdates").unwrap_or(true);
        s.skipped_update = map.get("skippedUpdate").filter(|v| !v.is_empty()).map(|v| v.to_string());
        let first = name("editorCommand").map(|command| ExternalEditor { name: name("editorName").unwrap_or_else(|| external_editor::name_of(&command)), command });
        s.editors = KeptEditors::new(first, s.editors.all().to_vec());
        s.ai_command = name("aiCommand");
        s.ai_api = name("aiAddress").zip(name("aiModel")).map(|(address, model)| Endpoint { address, model });
        s.ai_uses_api = s.ai_api.is_some() && map.get("aiSource").is_some_and(|v| *v == "api");
        s.ai_key_place = match map.get("aiKey").map(|v| v.to_string()).as_deref() {
            Some("system") => Some(KeyPlace::System),
            Some("file") => Some(KeyPlace::File),
            _ => None,
        };
        s.message_style = map.get("messageStyle").and_then(|v| MessageStyle::from_key(v)).unwrap_or(MessageStyle::Recent);
        s.message_requirements = map.get("messageRequirements").map(|v| unescape_lines(v)).unwrap_or_default();
        s.auto_fetch_minutes = map
            .get("autoFetchMinutes")
            .and_then(|v| v.parse::<u32>().ok())
            .filter(|m| AUTO_FETCH_CHOICES.contains(m))
            .unwrap_or(10);
        s.scan_depth = map
            .get("scanDepth")
            .and_then(|v| v.parse::<u32>().ok())
            .filter(|d| SCAN_DEPTHS.contains(d))
            .unwrap_or(DEFAULT_SCAN_DEPTH);
        s.last_ssh_location = name("lastSSHLocation");
        s.compared_files = name("comparedLeft").zip(name("comparedRight")).map(|(left, right)| [left, right]);
        s.clone_folder = name("cloneFolder").map(PathBuf::from);
        s.selected_project = map.get("selectedProject").map(PathBuf::from);
        if let Some(v) = map.get("window") {
            let parts: Vec<&str> = v.split(',').collect();
            // x, y, width, height, maximised and, since #103, the DPI of the monitor it was on.
            if parts.len() == 5 || parts.len() == 6 {
                let n = |i: usize| parts[i].trim().parse::<i32>().ok();
                if let (Some(x), Some(y), Some(width), Some(height)) = (n(0), n(1), n(2), n(3)) {
                    let maximized = parts[4].trim() == "1";
                    let dpi = parts.get(5).and_then(|d| d.trim().parse().ok()).unwrap_or(0);
                    s.window = Some(WindowPlace { x, y, width, height, maximized, dpi });
                }
            }
        }
        s.file_window = map.get("fileWindow").and_then(|v| v.split_once(',')).and_then(|(w, h)| Some((w.trim().parse().ok()?, h.trim().parse().ok()?)));
        *s.written.0.borrow_mut() = grouped(s.lines());
        s
    }

    /// What writes commit messages: the command or the service, whichever is in use.
    pub fn ai_tool(&self) -> Option<AiTool> {
        match (&self.ai_api, &self.ai_command) {
            (Some(api), _) if self.ai_uses_api => Some(AiTool::Api(api.clone())),
            (_, Some(command)) => Some(AiTool::Command(command.clone())),
            _ => None,
        }
    }

    /// Whether commits can be reviewed: that takes a command, in a terminal. With only a service there is no review;
    /// with nothing chosen yet, the review asks for a command.
    pub fn offers_review(&self) -> bool {
        self.ai_command.is_some() || !self.ai_uses_api
    }

    /// What the prompt for a commit message asks for: requirements left empty ask for nothing of their own.
    pub fn message_format(&self) -> MessageFormat {
        match self.message_style {
            MessageStyle::Conventional => MessageFormat::Conventional,
            MessageStyle::Custom if !self.message_requirements.is_empty() => MessageFormat::Custom(self.message_requirements.clone()),
            MessageStyle::Recent | MessageStyle::Custom => MessageFormat::Recent,
        }
    }

    /// Where imported theme files are kept: `themes` beside settings.ini.
    pub fn themes_dir(&self) -> Option<PathBuf> {
        Some(self.file.as_ref()?.parent()?.join("themes"))
    }

    /// Where the icons the user gave projects are kept (#183): `icons` beside settings.ini.
    pub fn icons_dir(&self) -> Option<PathBuf> {
        Some(self.file.as_ref()?.parent()?.join("icons"))
    }

    /// The file's lines for these settings, key and value.
    fn lines(&self) -> Vec<(String, String)> {
        let mut out = Vec::new();
        let mut put = |k: &str, v: String| out.push((k.to_string(), v));
        put("appearance", self.appearance.key().into());
        put("lightColorScheme", self.light_scheme.clone());
        put("darkColorScheme", self.dark_scheme.clone());
        put("language", self.language.key().into());
        put("fontSize", self.font_size.to_string());
        put("uiFontSize", self.ui_font_size.to_string());
        put("terminalFontSize", self.terminal_font_size.to_string());
        if let Some(v) = &self.code_font {
            put("codeFont", v.clone());
        }
        if let Some(v) = &self.terminal_font {
            put("terminalFont", v.clone());
        }
        put("terminalCursor", self.terminal_cursor.key().into());
        put("codeCursor", self.code_cursor.key().into());
        put("unified", self.unified.to_string());
        put("wrapLines", self.wrap_lines.to_string());
        put("markdownFileView", self.markdown_file_view.name().to_string());
        put("markdownDiffView", self.markdown_diff_view.name().to_string());
        put("markdownWebPictures", self.markdown_web_pictures.to_string());
        put("foldUnchanged", self.fold_unchanged.to_string());
        put("foldContext", self.fold_context.to_string());
        put("ignoreWhitespace", self.ignore_whitespace.to_string());
        put("flatList", self.flat_list.to_string());
        put("testsApart", self.files_apart.to_string());
        put("newFilesAmong", self.new_files_among.to_string());
        put("filtersByPattern", self.filters_by_pattern.to_string());
        put("layout", self.layout.key().to_string());
        for key in SizeKey::ALL {
            if let Some(length) = self.sizes.kept(key) {
                put(key.name(), length.to_string());
            }
        }
        put("sidebarVisible", self.sidebar_visible.to_string());
        put("listVisible", self.list_visible.to_string());
        put("viewerVisible", self.viewer_visible.to_string());
        put("graphVisible", self.graph_visible.to_string());
        put("graphFolded", self.graph_folded.to_string());
        put("logListWithGraph", self.log_list_with_graph.to_string());
        put("treeInList", self.tree_in_list.to_string());
        put("commitBoxHeight", self.commit_box_height.to_string());
        put("commitBoxWidth", self.commit_box_width.to_string());
        put("logDetailsWidth", self.log_details_width.to_string());
        if let Some(v) = self.projects_height {
            put("projectsHeight", v.to_string());
        }
        if let Some(v) = self.log_details_height {
            put("logDetailsHeight", v.to_string());
        }
        if let Some(v) = self.log_message_height {
            put("logMessageHeight", v.to_string());
        }
        put("logDetails", self.log_details.key().into());
        for (repo, refs) in &self.branch_favorites {
            for (reference, choice) in refs {
                put(&format!("branchFavorite.{}.{}", encode_favorite_key(repo), encode_favorite_key(reference)), choice.to_string());
            }
        }
        for (repo, folds) in &self.branch_folds {
            put(&format!("branchFolds.{}", encode_favorite_key(repo)), folds.to_line());
        }
        for (project, scripts) in &self.project_scripts {
            for script in scripts {
                put(&format!("script.{}", encode_favorite_key(project)), format!("{}\t{}", script.name, script.command));
            }
        }
        for script in &self.global_scripts {
            put("globalScript", format!("{}\t{}", script.name, script.command));
        }
        for (project, name) in &self.project_names {
            put(&format!("projectName.{}", encode_favorite_key(project)), name.clone());
        }
        for (project, folder) in &self.project_folders {
            put(&format!("projectFolder.{}", encode_favorite_key(project)), encode_favorite_key(folder));
        }
        for (project, paths) in &self.file_marks {
            for path in paths {
                put(&format!("mark.{}", encode_favorite_key(project)), encode_favorite_key(path));
            }
        }
        for (project, files) in &self.line_marks {
            for (path, mark) in files.iter().flat_map(|(path, marks)| marks.iter().map(move |mark| (path, mark))) {
                put(&format!("lineMark.{}", encode_favorite_key(project)), encode_line_mark(path, mark));
            }
        }
        for (group, name) in &self.group_names {
            put(&format!("groupName.{}", encode_favorite_key(group)), name.clone());
        }
        for (project, group) in &self.project_groups {
            put(&format!("projectGroup.{}", encode_favorite_key(project)), group.clone());
        }
        put("gitGraphMaximized", self.git_graph_maximized.to_string());
        put("gitGraphBranches", self.git_graph_branches.to_string());
        if let Some(v) = self.git_graph_branches_width {
            put("gitGraphBranchesWidth", v.to_string());
        }
        put("gitGraphDetails", self.git_graph_details.to_string());
        if let Some(v) = self.git_graph_details_width {
            put("gitGraphDetailsWidth", v.to_string());
        }
        put("threePaneMerge", self.three_pane_merge.to_string());
        if let Some(v) = self.diff_split {
            put("diffSplit", v.to_string());
        }
        put("followFile", self.follow_file.to_string());
        put("showIgnoredFiles", self.show_ignored_files.to_string());
        put("treeFileDetails", self.tree_file_details.to_string());
        put("useStagingArea", self.use_staging_area.to_string());
        put("confirmCommitPush", self.confirm_commit_push.to_string());
        put("forcePushProtected", self.force_push_protected.to_string());
        put("commitThenPush", self.commit_then_push.to_string());
        if let Some(p) = &self.network_proxy {
            put("networkProxy", p.clone());
        }
        if let Some(program) = &self.tree_open_app {
            put("treeOpenApp", program.to_string_lossy().into_owned());
        }
        if let Some(shell) = &self.terminal_shell {
            put("terminalShell", shell.clone());
        }
        put("prominentScrollbars", self.prominent_scrollbars.to_string());
        put("showMinimap", self.show_minimap.to_string());
        put("notifyCommandEnd", self.notify_command_end.to_string());
        put("terminalFromCommandLine", self.terminal_from_command_line.to_string());
        put("scrollIntoNextFile", self.scroll_into_next_file.to_string());
        put("terminalVisible", self.terminal_visible.to_string());
        if let Some(tabs) = &self.terminal_tabs {
            put("terminalTabsSaved", "true".to_string());
            for tab in tabs {
                put("terminalTab", tab.line());
            }
        }
        put("checkUpdates", self.check_updates.to_string());
        if let Some(v) = &self.skipped_update {
            put("skippedUpdate", v.clone());
        }
        let first = self.editors.first();
        if let Some(e) = first {
            put("editorName", e.name.clone());
            put("editorCommand", e.command.clone());
        }
        // Only what the two before leave out.
        if self.editors.all().iter().ne(first) {
            for e in self.editors.all() {
                put("editor", format!("{}\t{}", e.name.replace('\t', " "), e.command));
            }
        }
        if let Some(c) = &self.ai_command {
            put("aiCommand", c.clone());
        }
        if let Some(api) = &self.ai_api {
            put("aiAddress", api.address.clone());
            put("aiModel", api.model.clone());
            put("aiSource", if self.ai_uses_api { "api" } else { "command" }.into());
            // Where the key is, not the key.
            if let Some(place) = self.ai_key_place {
                put("aiKey", if place == KeyPlace::File { "file" } else { "system" }.into());
            }
        }
        put("messageStyle", self.message_style.key().into());
        if !self.message_requirements.is_empty() {
            put("messageRequirements", escape_lines(&self.message_requirements));
        }
        put("autoFetchMinutes", self.auto_fetch_minutes.to_string());
        put("scanDepth", self.scan_depth.to_string());
        if let Some(t) = &self.last_ssh_location {
            put("lastSSHLocation", t.clone());
        }
        if let Some([left, right]) = &self.compared_files {
            put("comparedLeft", left.clone());
            put("comparedRight", right.clone());
        }
        if let Some(p) = &self.clone_folder {
            put("cloneFolder", p.display().to_string());
        }
        if let Some(p) = &self.selected_project {
            put("selectedProject", p.display().to_string());
        }
        if let Some(p) = self.window {
            let (x, y, w, h, max) = (p.x, p.y, p.width, p.height, if p.maximized { 1 } else { 0 });
            put("window", if p.dpi > 0 { format!("{x},{y},{w},{h},{max},{}", p.dpi) } else { format!("{x},{y},{w},{h},{max}") });
        }
        if let Some((w, h)) = self.file_window {
            put("fileWindow", format!("{w},{h}"));
        }
        for p in &self.projects {
            put("project", p.display().to_string());
        }
        for p in &self.collapsed {
            put("collapsed", p.display().to_string());
        }
        for p in &self.groups {
            put("group", p.display().to_string());
        }
        for p in &self.removed {
            put("removed", p.display().to_string());
        }
        for p in &self.inactive {
            put("inactive", p.display().to_string());
        }
        put("inactiveFolded", self.inactive_folded.to_string());
        put("railLessUsed", self.rail_less_used.to_string());
        put("projectPlace", self.project_place.key().to_string());
        put("projectTabs", (self.project_place == ProjectPlace::Tabs).to_string());
        put("projectOrder", self.project_order.key().to_string());
        for (project, time) in &self.project_changes {
            put("projectChange", format!("{time}\t{project}"));
        }
        put("authorAvatars", self.author_avatars.key().into());
        put("branchDoubleClick", self.branch_double_click.key().into());
        for kind in &self.pulls_otherwise {
            put("pullOtherwise", kind.clone());
        }
        for tip in &self.seen_tips {
            put("seenTip", tip.clone());
        }
        for a in &self.recent_actions {
            put("recentAction", a.clone());
        }
        for (id, keys) in &self.shortcuts {
            put("shortcut", if keys.is_empty() { id.clone() } else { format!("{id} {keys}") });
        }
        out
    }

    /// Whether `DiffCode terminal` is allowed (#226), as the file has it now: any DiffCode window may have changed it since.
    pub fn read_terminal_from_command_line(&mut self) -> bool {
        const KEY: &str = "terminalFromCommandLine";
        if let Some(text) = self.file.as_ref().and_then(|file| std::fs::read_to_string(file).ok()) {
            let lines = text.trim_start_matches('\u{feff}').lines().filter_map(|line| line.split_once('='));
            self.terminal_from_command_line = lines.filter(|(k, _)| k.trim() == KEY).any(|(_, v)| v.trim() == "true");
            let now = vec![self.terminal_from_command_line.to_string()];
            for (key, values) in self.written.0.borrow_mut().iter_mut() {
                if key == KEY {
                    *values = now.clone();
                }
            }
        }
        self.terminal_from_command_line
    }

    /// The scripts every project has (#136) as the file has them now: another DiffCode window may have changed them since,
    /// and saving a list made from the old ones would undo that.
    pub fn read_global_scripts(&mut self) {
        let Some(text) = self.file.as_ref().and_then(|file| std::fs::read_to_string(file).ok()) else { return };
        let lines = text.trim_start_matches('\u{feff}').lines().filter_map(|line| line.split_once('='));
        self.global_scripts = lines.filter(|(k, _)| k.trim() == "globalScript").filter_map(|(_, v)| script_line(v.trim())).collect();
        let read = grouped(self.lines());
        let mut written = self.written.0.borrow_mut();
        written.retain(|(k, _)| k != "globalScript");
        written.extend(read.into_iter().filter(|(k, _)| k == "globalScript"));
    }

    /// The lengths the window is laid out by. Folded, the docked graph is as low as it goes: its toolbar.
    pub fn layout_sizes(&self) -> Sizes {
        Sizes { graph_height: if self.graph_folded { 0.0 } else { self.sizes.graph_height }, ..self.sizes }
    }

    /// Writes what changed since this program last read or wrote the file, over what the file holds now: several
    /// DiffCode windows share the file, and each keeps the others' changes. Keys this version does not know stay.
    pub fn save(&self) {
        let Some(file) = &self.file else { return };
        let now = grouped(self.lines());
        let mut changed: Vec<String> = {
            let before = self.written.0.borrow();
            let mut keys: Vec<String> = now.iter().chain(before.iter()).map(|(k, _)| k.clone()).collect();
            keys.sort();
            keys.dedup();
            keys.retain(|k| values(&now, k) != values(&before, k));
            keys
        };
        if self.single_repository {
            let main = |k: &str| MAIN_WINDOW_KEYS.contains(&k) || ["groupName.", "projectGroup.", "projectFolder."].iter().any(|p| k.starts_with(p));
            changed.retain(|k| !main(k));
        }
        *self.written.0.borrow_mut() = now.clone();
        if changed.is_empty() {
            return;
        }
        let text = std::fs::read_to_string(file).unwrap_or_default();
        let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
        let mut out = String::new();
        let mut put = |k: &str, v: &str| {
            out.push_str(k);
            out.push('=');
            out.push_str(v);
            out.push('\n');
        };
        // The file's keys in their order, each changed one with this program's values; then the new ones.
        let mut done: Vec<String> = Vec::new();
        for line in text.lines() {
            let Some((k, v)) = line.split_once('=') else { continue };
            let (k, v) = (k.trim(), v.trim());
            if !changed.iter().any(|c| c == k) {
                put(k, v);
            } else if !done.iter().any(|d| d == k) {
                for v in values(&now, k) {
                    put(k, v);
                }
                done.push(k.to_string());
            }
        }
        for k in changed.iter().filter(|k| !done.contains(*k)) {
            for v in values(&now, k) {
                put(k, v);
            }
        }
        if let Some(dir) = file.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        // Written beside and moved over, so a crash mid-write never leaves half a file.
        let temp = file.with_extension("ini.tmp");
        if std::fs::write(&temp, out).is_ok() {
            let _ = std::fs::rename(&temp, file);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scripts_keep_their_order_and_the_other_windows_ones() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let script = ProjectScript::new;
        let mut s = Settings::load(&file);
        let shop = vec![script("Dev server", "npm run dev -- --port=3000"), script("编译", "printf '%s\\n' \"a\tb\" ; make #x"), script("A", "a")];
        s.project_scripts.insert("/w/我的 shop=1".into(), shop.clone());
        s.save();
        let mut other = Settings::load(&file);
        assert_eq!(other.project_scripts, s.project_scripts);
        // Each window keeps the other's changes, and a project whose last script went has no line.
        other.project_scripts.insert("/w/blog".into(), vec![script("Build", "make")]);
        other.save();
        s.project_scripts.clear();
        s.save();
        let read = Settings::load(&file).project_scripts;
        assert_eq!(read.keys().collect::<Vec<_>>(), ["/w/blog"]);
        assert_eq!(script(" a\tb\n", " make\nall "), ProjectScript { name: "a b".into(), command: "make all".into() });
    }

    /// #215. An older version knows only the first two keys.
    #[test]
    fn several_editors_are_remembered() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let editor = |name: &str, command: &str| ExternalEditor { name: name.into(), command: command.into() };
        let (one, two, three) = (editor("One", "one {file}"), editor("二 = 2", "two --at={line} {file}"), editor("Three", "three\t{file}"));
        let mut s = Settings::load(&file);
        assert_eq!(s.editors, KeptEditors::default());
        let all = [
            KeptEditors::new(Some(one.clone()), vec![]),
            KeptEditors::new(Some(two.clone()), vec![one.clone(), two.clone(), three.clone()]),
            KeptEditors::new(None, vec![one.clone(), two.clone()]),
            KeptEditors::new(None, vec![three.clone()]),
            KeptEditors::default(),
        ];
        for (editors, lines) in all.into_iter().zip([0, 3, 2, 1, 0]) {
            s.editors = editors;
            s.save();
            let text = std::fs::read_to_string(&file).unwrap();
            assert_eq!(text.lines().filter(|l| l.starts_with("editor=")).count(), lines, "{text}");
            assert_eq!(Settings::load(&file).editors, s.editors, "{text}");
        }
        std::fs::write(&file, "editorName=Three\neditorCommand=three\t{file}\neditor=One\tone {file}\neditor=nothing\neditor=None\t\n").unwrap();
        assert_eq!(Settings::load(&file).editors, KeptEditors::new(Some(three.clone()), vec![three, one]));
    }

    #[test]
    fn the_scripts_of_every_project_are_kept_once_and_the_others_stay_with_their_project() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        // As written before there were scripts for every project: they are the project's still.
        std::fs::write(&file, format!("script.{}=Dev\tnpm run dev\n", encode_favorite_key("/w/shop"))).unwrap();
        let script = ProjectScript::new;
        let mut s = Settings::load(&file);
        assert_eq!((s.global_scripts.len(), &s.project_scripts["/w/shop"]), (0, &vec![script("Dev", "npm run dev")]));
        s.global_scripts = vec![script("拉取", "git pull --rebase --autostash=1"), script("A", "a")];
        s.save();
        let mut other = Settings::load(&file);
        assert_eq!((&other.global_scripts, &other.project_scripts), (&s.global_scripts, &s.project_scripts));
        assert_eq!(std::fs::read_to_string(&file).unwrap().matches("globalScript=").count(), 2);

        // Another window's change is read before this one's is made.
        other.global_scripts.push(script("B", "b"));
        other.save();
        s.read_global_scripts();
        assert_eq!(s.global_scripts, other.global_scripts);
        s.global_scripts.remove(0);
        s.save();
        other.read_global_scripts();
        assert_eq!(other.global_scripts.iter().map(|s| s.name.as_str()).collect::<Vec<_>>(), ["A", "B"]);
        s.global_scripts.clear();
        s.save();
        assert!(Settings::load(&file).global_scripts.is_empty() && !Settings::load(&file).project_scripts.is_empty());
    }

    #[test]
    fn favorites_round_trip_per_repository_and_preserve_explicit_false() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let mut s = Settings::load(&file);
        let repo = "/tmp/项目 = one".to_string();
        s.branch_favorites.insert(repo.clone(), [("refs/heads/main".into(), false), ("refs/heads/feature/task".into(), true)].into_iter().collect());
        s.branch_favorites.insert("ssh://user@host/repo".into(), [("refs/heads/main".into(), true)].into_iter().collect());
        s.save();
        let restored = Settings::load(&file);
        assert_eq!(restored.branch_favorites, s.branch_favorites);
        assert!(!restored.branch_favorites[&repo]["refs/heads/main"]);
        let mut other = Settings::load(&file);
        other.branch_favorites.entry("other".into()).or_default().insert("refs/tags/v1".into(), true);
        other.save();
        s.branch_favorites.get_mut(&repo).unwrap().insert("refs/heads/main".into(), true);
        s.save();
        let merged = Settings::load(&file);
        assert!(merged.branch_favorites["other"]["refs/tags/v1"]);
        assert!(merged.branch_favorites[&repo]["refs/heads/main"]);
    }

    #[test]
    fn branch_folds_and_the_branch_double_click_are_kept() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let mut s = Settings::load(&file);
        assert_eq!(s.branch_double_click, BranchDoubleClick::Checkout);
        assert!(s.branch_folds.is_empty());
        s.branch_double_click = BranchDoubleClick::Compare;
        let shop = BranchFolds { closed_sections: vec!["local".into(), "tags".into()], open_folders: vec!["remote:origin/release".into(), "local:feature".into()] };
        s.branch_folds.insert("/w/项目 = shop".into(), shop.clone());
        // Everything open and nothing kept closed is something kept too: not the first look.
        s.branch_folds.insert("ssh://me@host/srv/app".into(), BranchFolds::default());
        s.save();
        let t = Settings::load(&file);
        assert_eq!(t.branch_double_click, BranchDoubleClick::Compare);
        let mut kept = t.branch_folds["/w/项目 = shop"].clone();
        kept.closed_sections.sort();
        kept.open_folders.sort();
        let mut want = shop;
        want.open_folders.sort();
        assert_eq!(kept, want);
        assert_eq!(t.branch_folds["ssh://me@host/srv/app"], BranchFolds::default());
        for choice in BranchDoubleClick::ALL {
            s.branch_double_click = choice;
            s.save();
            assert_eq!(Settings::load(&file).branch_double_click, choice);
        }
        std::fs::write(&file, "branchDoubleClick=twice\n").unwrap();
        assert_eq!(Settings::load(&file).branch_double_click, BranchDoubleClick::Checkout);
    }

    #[test]
    fn round_trips() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let mut s = Settings::load(&file);
        assert_eq!(s.appearance, Appearance::Dark);
        assert_eq!(s.light_scheme, "default");
        assert_eq!(s.author_avatars, AuthorAvatars::GitHub);
        s.author_avatars = AuthorAvatars::Letters;
        s.light_scheme = "custom:My Theme".into();
        s.unified = true;
        s.wrap_lines = true;
        s.fold_unchanged = true;
        s.fold_context = 5;
        s.ui_font_size = 15.0;
        s.projects = vec![PathBuf::from("C:\\work\\a"), PathBuf::from("D:\\b c")];
        s.selected_project = Some(PathBuf::from("D:\\b c"));
        s.window = Some(WindowPlace { x: 10, y: 20, width: 1200, height: 800, maximized: true, dpi: 144 });
        s.check_updates = false;
        s.log_details_height = Some(480.0);
        s.log_message_height = Some(96.0);
        assert_eq!(s.log_details, LogDetails::All);
        s.log_details = LogDetails::Files;
        s.git_graph_maximized = true;
        s.git_graph_branches = false;
        s.git_graph_branches_width = Some(312.0);
        s.git_graph_details = false;
        s.git_graph_details_width = Some(280.0);
        s.three_pane_merge = false;
        s.diff_split = Some(0.375);
        s.groups = vec![PathBuf::from("C:\\work"), PathBuf::from("D:\\x y")];
        s.skipped_update = Some("0.3.1".into());
        s.code_font = Some("JetBrainsMono Nerd Font Mono".into());
        s.terminal_font = Some("Cascadia Mono NF".into());
        assert_eq!(s.terminal_cursor, TerminalCursor::Block);
        s.terminal_cursor = TerminalCursor::Bar;
        assert_eq!(s.code_cursor, CodeCursor::Bar);
        s.code_cursor = CodeCursor::Block;
        s.editors.choose(Some(ExternalEditor {
            name: "GoLand".into(),
            command: r#""C:\Program Files\JetBrains\GoLand 2024.1\bin\goland64.exe" --line {line} --column {column} {file}"#.into(),
        }));
        s.ai_command = Some("codex exec -".into());
        assert_eq!(s.ai_tool(), Some(AiTool::Command("codex exec -".into())));
        s.ai_api = Some(Endpoint { address: "https://api.example.com/v1".into(), model: "small-1".into() });
        s.ai_uses_api = true;
        s.ai_key_place = Some(KeyPlace::File);
        assert_eq!(s.message_format(), MessageFormat::Recent);
        s.message_style = MessageStyle::Custom;
        assert_eq!(s.message_format(), MessageFormat::Recent, "nothing written yet");
        s.message_requirements = "Start with the issue number\nand C:\\new = x".into();
        assert_eq!(s.terminal_shell, None);
        s.terminal_shell = Some(r#""D:\Git\bin\bash.exe" --login -i"#.into());
        s.tree_open_app = Some(PathBuf::from(r"C:\Program Files\Typora\Typora.exe"));
        assert_eq!(s.scan_depth, 3);
        s.scan_depth = 6;
        s.save();
        let t = Settings::load(&file);
        assert_eq!(t, s);
        assert_eq!(t.message_format(), MessageFormat::Custom("Start with the issue number\nand C:\\new = x".into()));
        // A depth Settings does not offer is the usual one.
        std::fs::write(&file, "scanDepth=40\n").unwrap();
        assert_eq!(Settings::load(&file).scan_depth, 3);
        // As are details the Log does not offer (D#102).
        std::fs::write(&file, "logDetails=someday\n").unwrap();
        assert_eq!(Settings::load(&file).log_details, LogDetails::All);
        // And a terminal cursor it does not offer (#121).
        std::fs::write(&file, "terminalCursor=star\n").unwrap();
        assert_eq!(Settings::load(&file).terminal_cursor, TerminalCursor::Block);
        // Or a code cursor (#128).
        std::fs::write(&file, "codeCursor=star\n").unwrap();
        assert_eq!(Settings::load(&file).code_cursor, CodeCursor::Bar);
    }

    #[test]
    fn requirements_of_several_lines_keep_to_one_line_of_the_file() {
        for text in ["a\nb", "C:\\new\\n", "\\", "line\n\n\\n\n提交"] {
            assert!(!escape_lines(text).contains('\n'));
            assert_eq!(unescape_lines(&escape_lines(text)), text);
        }
        // As typed by hand in the file.
        assert_eq!(unescape_lines("a\\"), "a\\");
    }

    /// GitHub is asked for authors' pictures only when the setting says so and the repository is there (#82).
    #[test]
    fn github_pictures_need_the_setting_and_a_github_remote() {
        assert!(AuthorAvatars::GitHub.github(true));
        assert!(!AuthorAvatars::GitHub.github(false));
        assert!(!AuthorAvatars::Letters.github(true));
        assert!(!AuthorAvatars::Off.github(true));
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        std::fs::write(&file, "authorAvatars=off\n").unwrap();
        assert_eq!(Settings::load(&file).author_avatars, AuthorAvatars::Off);
        std::fs::write(&file, "authorAvatars=someday\n").unwrap();
        assert_eq!(Settings::load(&file).author_avatars, AuthorAvatars::GitHub);
    }

    /// Two windows share the file: each writes only what it changed, over what the other wrote (#27).
    #[test]
    fn two_windows_keep_each_others_changes() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        std::fs::write(&file, "fontSize=14\nproject=C:\\a\nproject=C:\\b\nfutureKey=kept\n").unwrap();
        let mut main = Settings::load(&file);
        let mut other = Settings::load(&file);
        main.light_scheme = "solarized".into();
        main.projects.push(PathBuf::from("C:\\c"));
        main.save();
        other.font_size = 16.0;
        other.save();
        let both = Settings::load(&file);
        assert_eq!(both.light_scheme, "solarized");
        assert_eq!(both.font_size, 16.0);
        assert_eq!(both.projects, vec![PathBuf::from("C:\\a"), PathBuf::from("C:\\b"), PathBuf::from("C:\\c")]);
        // A key a later version wrote stays; nothing changed, nothing is written.
        let text = std::fs::read_to_string(&file).unwrap();
        assert!(text.contains("futureKey=kept"), "{text}");
        let before = std::fs::metadata(&file).unwrap().modified().unwrap();
        both.save();
        assert_eq!(std::fs::metadata(&file).unwrap().modified().unwrap(), before);
        assert_eq!(std::fs::read_to_string(&file).unwrap(), text);
    }

    /// A window of one folder's repositories keeps its settings but leaves the main window's own (#27).
    #[test]
    fn a_repository_window_leaves_the_project_list() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        std::fs::write(&file, "project=C:\\a\nselectedProject=C:\\a\nwindow=1,2,800,600,0\n").unwrap();
        let mut main = Settings::load(&file);
        main.group_names.insert("own:1".into(), "Web".into());
        main.project_groups.insert("C:/a".into(), "own:1".into());
        main.save();
        let mut repo = Settings::load(&file);
        repo.single_repository = true;
        repo.group_names.clear();
        repo.project_groups.clear();
        repo.projects = vec![PathBuf::from("D:\\work\\app")];
        repo.selected_project = Some(PathBuf::from("D:\\work\\app"));
        repo.collapsed = vec![PathBuf::from("D:\\work\\app")];
        repo.groups = vec![PathBuf::from("D:\\work")];
        repo.window = Some(WindowPlace { x: 50, y: 60, width: 900, height: 700, maximized: true, dpi: 96 });
        repo.light_scheme = "dracula".into();
        repo.save();
        let t = Settings::load(&file);
        assert_eq!(t.projects, vec![PathBuf::from("C:\\a")]);
        assert_eq!(t.selected_project, Some(PathBuf::from("C:\\a")));
        assert!(t.collapsed.is_empty());
        assert!(t.groups.is_empty());
        assert_eq!((&t.group_names, &t.project_groups), (&main.group_names, &main.project_groups));
        assert_eq!(t.window, Some(WindowPlace { x: 1, y: 2, width: 800, height: 600, maximized: false, dpi: 0 }));
        assert_eq!(t.light_scheme, "dracula");
    }

    /// The floor plan starts where the terminals were (#43): under the diff is the standard plan, full width the one
    /// with the terminals across the bottom. The old key stays for an older version to read.
    #[test]
    fn the_layout_starts_where_the_terminals_were() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        assert_eq!(Settings::load(&file).layout, Preset::Standard);
        std::fs::write(&file, "terminalUnderDiff=false\n").unwrap();
        let mut s = Settings::load(&file);
        assert_eq!(s.layout, Preset::TerminalBottom);
        std::fs::write(&file, "terminalUnderDiff=true\n").unwrap();
        assert_eq!(Settings::load(&file).layout, Preset::Standard);
        std::fs::write(&file, "terminalUnderDiff=false\n").unwrap();
        s.layout = Preset::TerminalRight;
        s.save();
        let text = std::fs::read_to_string(&file).unwrap();
        assert!(text.contains("terminalUnderDiff=false"), "{text}");
        assert_eq!(Settings::load(&file).layout, Preset::TerminalRight);
    }

    /// What shows and how long each part is come back, each length within its range.
    #[test]
    fn what_shows_and_the_lengths_are_kept() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let mut s = Settings::load(&file);
        assert!(s.sidebar_visible && s.list_visible && s.viewer_visible);
        // Until they are asked for (#165, #167).
        assert!(!s.graph_visible && !s.graph_folded && !s.tree_in_list);
        s.viewer_visible = false;
        (s.graph_visible, s.tree_in_list) = (true, true);
        s.sizes.graph_height = 420.0;
        s.sizes.terminal_width = 520.0;
        s.sizes.sidebar_width = 9000.0;
        s.save();
        let mut back = Settings::load(&file);
        assert!(!back.viewer_visible);
        assert!(back.graph_visible && !back.graph_folded && back.tree_in_list);
        assert_eq!(back.layout_sizes().graph_height, 420.0);
        back.graph_folded = true;
        assert_eq!((back.layout_sizes().graph_height, back.sizes.graph_height), (0.0, 420.0));
        assert_eq!(back.sizes.terminal_width, 520.0);
        assert_eq!(back.sizes.sidebar_width, SizeKey::SidebarWidth.range().1);
        assert_eq!(back.sizes.list_width, SizeKey::ListWidth.default_value());
    }

    /// The single row's columns are as wide as the same parts elsewhere until they are dragged there (#233), and never
    /// the other way round.
    #[test]
    fn the_single_rows_widths_are_kept_apart() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let mut s = Settings::load(&file);
        s.layout = Preset::Horizontal;
        s.sizes.sidebar_width = 260.0;
        s.sizes.list_width = 340.0;
        s.sizes.terminal_width = 500.0;
        s.save();
        let mut back = Settings::load(&file);
        assert_eq!(back.layout, Preset::Horizontal);
        let widths = |s: &Settings| SizeKey::HORIZONTAL.map(|key| s.sizes.get(key));
        assert_eq!(widths(&back), [260.0, 656.0, 340.0, 500.0]);
        *back.sizes.get_mut(SizeKey::SidebarWidth) = 280.0;
        assert_eq!(widths(&back)[0], 280.0, "it still follows");
        *back.sizes.get_mut(SizeKey::HorizontalSidebarWidth) = 900.0;
        *back.sizes.get_mut(SizeKey::GraphWidth) = 700.0;
        back.save();
        let back = Settings::load(&file);
        assert_eq!(widths(&back), [900.0, 700.0, 340.0, 500.0]);
        assert_eq!((back.sizes.sidebar_width, back.sizes.list_width), (280.0, 340.0));
        let text = std::fs::read_to_string(&file).unwrap();
        assert!(!text.contains("horizontalListWidth") && !text.contains("horizontalTerminalWidth"), "{text}");
    }

    /// Edited by hand and saved by Notepad as UTF-8 with a byte order mark.
    #[test]
    fn reads_a_file_saved_with_a_byte_order_mark() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        std::fs::write(&file, "\u{feff}language=en\r\nterminalFont=MesloLGS NF\r\n").unwrap();
        let s = Settings::load(&file);
        assert_eq!(s.language, Language::English);
        assert_eq!(s.terminal_font.as_deref(), Some("MesloLGS NF"));
        assert_eq!(s.code_font, None);
    }

    /// A scheme this version does not know (written by a later one) stays as written; `Themes` draws it in the
    /// default colours.
    #[test]
    fn reads_the_color_scheme() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        std::fs::write(&file, "colorScheme=solarized\n").unwrap();
        assert_eq!(Settings::load(&file).light_scheme, "solarized");
        assert_eq!(Settings::load(&file).dark_scheme, "solarized");
        std::fs::write(&file, "colorScheme=solarized\ndarkColorScheme=dracula\n").unwrap();
        assert_eq!(Settings::load(&file).light_scheme, "solarized");
        assert_eq!(Settings::load(&file).dark_scheme, "dracula");
        std::fs::write(&file, "colorScheme=monokai\n").unwrap();
        assert_eq!(Settings::load(&file).light_scheme, "monokai");
        std::fs::write(&file, "colorScheme=\n").unwrap();
        assert_eq!(Settings::load(&file).light_scheme, "default");
        assert_eq!(Settings::load(&file).themes_dir(), Some(dir.path().join("themes")));
    }

    #[test]
    fn terminal_tabs_are_kept_in_order_and_an_empty_list_is_told_from_none() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let mut s = Settings::load(&file);
        assert_eq!(s.terminal_tabs, None);
        s.terminal_tabs = Some(Vec::new());
        s.save();
        assert_eq!(Settings::load(&file).terminal_tabs, Some(Vec::new()));
        let tabs = vec![
            SavedTerminalTab { project: "/work/shop".into(), directory: "/work/shop/app".into(), active: false, panes: None, active_pane: 0 },
            SavedTerminalTab { project: "/work/shop".into(), directory: "/work/shop".into(), active: true, panes: None, active_pane: 0 },
            SavedTerminalTab { project: String::new(), directory: "/home/test".into(), active: true, panes: None, active_pane: 0 },
        ];
        s.terminal_tabs = Some(tabs.clone());
        s.save();
        assert_eq!(Settings::load(&file).terminal_tabs, Some(tabs));
    }

    #[test]
    fn prominent_scroll_bars_are_off_by_default_and_kept() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = crate::app::App::new(Settings::load(&dir.path().join("settings.ini")));
        assert!(!app.settings.prominent_scrollbars);
        app.set_prominent_scrollbars(true);
        assert!(Settings::load(&dir.path().join("settings.ini")).prominent_scrollbars);
    }

    #[test]
    fn the_minimap_is_off_by_default_and_kept() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = crate::app::App::new(Settings::load(&dir.path().join("settings.ini")));
        assert!(!app.settings.show_minimap);
        app.toggle_minimap();
        assert!(Settings::load(&dir.path().join("settings.ini")).show_minimap);
    }

    /// The editing caret in code (#128) is the bar it always was until another is picked; the pick is kept, and the
    /// viewer's canvas draws it.
    #[test]
    fn the_code_cursor_is_a_bar_by_default_and_kept() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("settings.ini");
        let mut app = crate::app::App::new(Settings::load(&file));
        assert_eq!(app.settings.code_cursor, CodeCursor::Bar);
        assert_eq!(app.viewer.canvas.caret_style(), crate::canvas::CaretStyle::Bar);
        app.set_code_cursor(CodeCursor::Bar);
        app.toggle_minimap();
        assert!(!std::fs::read_to_string(&file).unwrap().contains("codeCursor"), "only written once changed");
        app.set_code_cursor(CodeCursor::Underline);
        assert_eq!(app.viewer.canvas.caret_style(), crate::canvas::CaretStyle::Underline);
        assert_eq!(Settings::load(&file).code_cursor, CodeCursor::Underline);
        let app = crate::app::App::new(Settings::load(&file));
        assert_eq!(app.viewer.canvas.caret_style(), crate::canvas::CaretStyle::Underline);
    }

    #[test]
    fn scrolling_into_the_next_file_is_off_by_default_and_kept() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = crate::app::App::new(Settings::load(&dir.path().join("settings.ini")));
        assert!(!app.settings.scroll_into_next_file);
        app.set_scroll_into_next_file(true);
        assert!(Settings::load(&dir.path().join("settings.ini")).scroll_into_next_file);
    }
}
