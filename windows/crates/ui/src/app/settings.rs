//! User preferences, kept in a small `key=value` file (on Windows, `%APPDATA%\DiffCode\settings.ini`).

use std::cell::RefCell;
use std::collections::HashMap;
use std::path::{Path, PathBuf};

use crate::core::external_editor::{self, ExternalEditor};
use crate::core::lang::l;
use crate::layout::{Preset, SizeKey, Sizes};
use crate::markdown::MarkdownMode;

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

/// The groups Settings is in, listed down its left side.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SettingsSection {
    General,
    Themes,
    Fonts,
    Viewer,
    Git,
}

impl SettingsSection {
    pub const ALL: [SettingsSection; 5] = [SettingsSection::General, SettingsSection::Themes, SettingsSection::Fonts, SettingsSection::Viewer, SettingsSection::Git];

    pub fn title(self) -> String {
        match self {
            SettingsSection::General => l("General", "通用"),
            SettingsSection::Themes => l("Themes", "主题"),
            SettingsSection::Fonts => l("Fonts", "字体"),
            SettingsSection::Viewer => l("Code View", "代码视图"),
            SettingsSection::Git => l("Git & Tools", "Git 与工具"),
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
    /// The floor plan the window is laid out by (#43), and the lengths of its parts as dragged (unscaled).
    pub layout: Preset,
    pub sizes: Sizes,
    /// Which parts show: the sidebar, the list, the viewer. The terminals' switch is `terminal_visible`.
    pub sidebar_visible: bool,
    pub list_visible: bool,
    pub viewer_visible: bool,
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
    /// Repository path → full ref name → explicit choice, including unstarred defaults.
    pub branch_favorites: HashMap<String, HashMap<String, bool>>,
    /// The Git graph dropdown over the whole window (its Maximize button).
    pub git_graph_maximized: bool,
    /// How wide the Git graph's branch list is, as the user dragged it (unscaled); None is the usual width.
    pub git_graph_branches_width: Option<f32>,
    /// The Git graph shows the selected commit's message and files on its right (#77).
    pub git_graph_details: bool,
    /// How wide those details are, as the user dragged them (unscaled); None is the usual width.
    pub git_graph_details_width: Option<f32>,
    /// How much of the side-by-side diff the left side takes, as the user dragged the line between them; None is half.
    pub diff_split: Option<f32>,
    /// Keep the file tree's selection on whatever file the viewer shows.
    pub follow_file: bool,
    /// The file tree lists files `.gitignore` leaves out as well (#24, #34).
    pub show_ignored_files: bool,
    /// The Changes list is git's index, staged and unstaged, and Commit commits what is staged (#35); off, ticks pick
    /// what to commit and the index is left alone.
    pub use_staging_area: bool,
    /// Commit and Push shows the push dialog before pushing (#62); off, it pushes to the upstream at once.
    pub confirm_commit_push: bool,
    /// The proxy git uses for remotes over HTTPS and SSH, such as http://127.0.0.1:7890 (#66); None: git's own settings.
    pub network_proxy: Option<String>,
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
    /// Projects and groups set aside below the sidebar's divider, as less used (#64), and whether they are folded away.
    pub inactive: Vec<PathBuf>,
    pub inactive_folded: bool,
    /// The projects as a row of tabs along the top of the window rather than the list in the sidebar (#64).
    pub project_tabs: bool,
    /// What stands for a commit's author in the Log and the Git graph (#82).
    pub author_avatars: AuthorAvatars,
    /// The window's place: x, y, width, height in pixels, and whether maximised.
    pub window: Option<(i32, i32, i32, i32, bool)>,
    pub recent_actions: Vec<String>,
    /// The user's own shortcuts (#74): a command and its keys ("Ctrl+Shift+K"), empty for none. Those not here are the
    /// defaults.
    pub shortcuts: Vec<(String, String)>,
    /// Look for a newer release at launch and daily (Windows).
    pub check_updates: bool,
    /// A release the user chose to skip: not offered again until a newer one.
    pub skipped_update: Option<String>,
    /// The editor F4 opens files in; None until the user picks one.
    pub editor: Option<ExternalEditor>,
    /// The AI tool that writes commit messages and reviews commits (#35), a command line such as `claude -p`; None
    /// until one is chosen.
    pub ai_command: Option<String>,
    /// How often, in minutes, the remotes of every project are fetched (#51); 0 never.
    pub auto_fetch_minutes: u32,
    /// Scroll bars drawn wide and strong, as VS Code draws them, so they are easy to find and to grab.
    pub prominent_scrollbars: bool,
    /// Turning the wheel on past the end of a diff moves to the next or previous file (PR #50); off, it just stops.
    pub scroll_into_next_file: bool,
    /// What was last typed to add a repository over SSH (#13): `me@server:/srv/app`.
    pub last_ssh_location: Option<String>,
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
const MAIN_WINDOW_KEYS: [&str; 9] =
    ["project", "selectedProject", "collapsed", "group", "inactive", "inactiveFolded", "window", "terminalTab", "terminalTabsSaved"];

/// A terminal tab to open again when DiffCode starts (#88): the project it belongs to (its folder; empty for a tab of
/// the home folder), the folder it was opened in, and whether it was the one last used there.
#[derive(Clone, Debug, PartialEq)]
pub struct SavedTerminalTab {
    pub project: String,
    pub directory: PathBuf,
    pub active: bool,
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
            unified: false,
            wrap_lines: false,
            markdown_file_view: MarkdownMode::Rendered,
            markdown_diff_view: MarkdownMode::Source,
            markdown_web_pictures: false,
            fold_unchanged: false,
            fold_context: 3,
            ignore_whitespace: false,
            flat_list: false,
            layout: Preset::Standard,
            sizes: Sizes::default(),
            sidebar_visible: true,
            list_visible: true,
            viewer_visible: true,
            commit_box_height: 140.0,
            commit_box_width: 380.0,
            log_details_width: 460.0,
            projects_height: None,
            log_details_height: None,
            log_message_height: None,
            branch_favorites: HashMap::new(),
            git_graph_maximized: false,
            git_graph_branches_width: None,
            git_graph_details: true,
            git_graph_details_width: None,
            diff_split: None,
            follow_file: false,
            show_ignored_files: false,
            use_staging_area: false,
            confirm_commit_push: true,
            network_proxy: None,
            terminal_visible: false,
            terminal_tabs: None,
            inactive: Vec::new(),
            inactive_folded: false,
            project_tabs: false,
            author_avatars: AuthorAvatars::GitHub,
            projects: Vec::new(),
            selected_project: None,
            collapsed: Vec::new(),
            groups: Vec::new(),
            window: None,
            recent_actions: Vec::new(),
            shortcuts: Vec::new(),
            check_updates: true,
            skipped_update: None,
            editor: None,
            ai_command: None,
            auto_fetch_minutes: 10,
            prominent_scrollbars: false,
            scroll_into_next_file: false,
            last_ssh_location: None,
            single_repository: false,
            file: None,
            written: Written::default(),
        }
    }
}

// Encode both components so spaces, Unicode and '=' in repository paths round-trip through INI keys.
fn encode_favorite_key(text: &str) -> String {
    text.as_bytes().iter().map(|byte| format!("{byte:02x}")).collect()
}

fn decode_favorite_key(text: &str) -> Option<String> {
    if text.len() % 2 != 0 || !text.is_ascii() { return None; }
    let bytes: Option<Vec<u8>> = (0..text.len()).step_by(2).map(|i| u8::from_str_radix(&text[i..i + 2], 16).ok()).collect();
    String::from_utf8(bytes?).ok()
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
                "inactive" => s.inactive.push(PathBuf::from(v)),
                "recentAction" => s.recent_actions.push(v.to_string()),
                "terminalTabsSaved" => {
                    s.terminal_tabs.get_or_insert_with(Vec::new);
                }
                "terminalTab" => {
                    let mut parts = v.splitn(3, '\t');
                    if let (Some(active), Some(project), Some(directory)) = (parts.next(), parts.next(), parts.next()) {
                        let tab = SavedTerminalTab { project: project.to_string(), directory: PathBuf::from(directory), active: active == "1" };
                        s.terminal_tabs.get_or_insert_with(Vec::new).push(tab);
                    }
                }
                "shortcut" => {
                    let (id, keys) = v.split_once(' ').unwrap_or((v, ""));
                    s.shortcuts.push((id.to_string(), keys.trim().to_string()));
                }
                _ if k.starts_with("branchFavorite.") => {
                    if let Some((repo, reference)) = k[15..].split_once('.') {
                        if let (Some(repo), Some(reference), Ok(choice)) = (decode_favorite_key(repo), decode_favorite_key(reference), v.parse::<bool>()) {
                            s.branch_favorites.entry(repo).or_default().insert(reference, choice);
                        }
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
        s.git_graph_maximized = b("gitGraphMaximized").unwrap_or(false);
        s.git_graph_branches_width = f("gitGraphBranchesWidth").map(|v| v.max(0.0));
        s.git_graph_details = b("gitGraphDetails").unwrap_or(true);
        s.git_graph_details_width = f("gitGraphDetailsWidth").map(|v| v.max(0.0));
        s.diff_split = f("diffSplit").map(|v| v.clamp(0.05, 0.95));
        s.follow_file = b("followFile").unwrap_or(false);
        s.show_ignored_files = b("showIgnoredFiles").unwrap_or(false);
        s.use_staging_area = b("useStagingArea").unwrap_or(false);
        s.confirm_commit_push = b("confirmCommitPush").unwrap_or(true);
        s.network_proxy = name("networkProxy");
        s.prominent_scrollbars = b("prominentScrollbars").unwrap_or(false);
        s.scroll_into_next_file = b("scrollIntoNextFile").unwrap_or(false);
        s.terminal_visible = b("terminalVisible").unwrap_or(false);
        s.inactive_folded = b("inactiveFolded").unwrap_or(false);
        s.project_tabs = b("projectTabs").unwrap_or(false);
        s.author_avatars = map.get("authorAvatars").and_then(|v| AuthorAvatars::from_key(v)).unwrap_or(AuthorAvatars::GitHub);
        s.check_updates = b("checkUpdates").unwrap_or(true);
        s.skipped_update = map.get("skippedUpdate").filter(|v| !v.is_empty()).map(|v| v.to_string());
        if let Some(command) = name("editorCommand") {
            let name = name("editorName").unwrap_or_else(|| external_editor::name_of(&command));
            s.editor = Some(ExternalEditor { name, command });
        }
        s.ai_command = name("aiCommand");
        s.auto_fetch_minutes = map
            .get("autoFetchMinutes")
            .and_then(|v| v.parse::<u32>().ok())
            .filter(|m| AUTO_FETCH_CHOICES.contains(m))
            .unwrap_or(10);
        s.last_ssh_location = name("lastSSHLocation");
        s.selected_project = map.get("selectedProject").map(PathBuf::from);
        if let Some(v) = map.get("window") {
            let parts: Vec<&str> = v.split(',').collect();
            if parts.len() == 5 {
                let n = |i: usize| parts[i].trim().parse::<i32>().ok();
                if let (Some(x), Some(y), Some(w), Some(h)) = (n(0), n(1), n(2), n(3)) {
                    s.window = Some((x, y, w, h, parts[4].trim() == "1"));
                }
            }
        }
        *s.written.0.borrow_mut() = grouped(s.lines());
        s
    }

    /// Where imported theme files are kept: `themes` beside settings.ini.
    pub fn themes_dir(&self) -> Option<PathBuf> {
        Some(self.file.as_ref()?.parent()?.join("themes"))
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
        put("unified", self.unified.to_string());
        put("wrapLines", self.wrap_lines.to_string());
        put("markdownFileView", self.markdown_file_view.name().to_string());
        put("markdownDiffView", self.markdown_diff_view.name().to_string());
        put("markdownWebPictures", self.markdown_web_pictures.to_string());
        put("foldUnchanged", self.fold_unchanged.to_string());
        put("foldContext", self.fold_context.to_string());
        put("ignoreWhitespace", self.ignore_whitespace.to_string());
        put("flatList", self.flat_list.to_string());
        put("layout", self.layout.key().to_string());
        for key in SizeKey::ALL {
            put(key.name(), self.sizes.get(key).to_string());
        }
        put("sidebarVisible", self.sidebar_visible.to_string());
        put("listVisible", self.list_visible.to_string());
        put("viewerVisible", self.viewer_visible.to_string());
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
        for (repo, refs) in &self.branch_favorites {
            for (reference, choice) in refs {
                put(&format!("branchFavorite.{}.{}", encode_favorite_key(repo), encode_favorite_key(reference)), choice.to_string());
            }
        }
        put("gitGraphMaximized", self.git_graph_maximized.to_string());
        if let Some(v) = self.git_graph_branches_width {
            put("gitGraphBranchesWidth", v.to_string());
        }
        put("gitGraphDetails", self.git_graph_details.to_string());
        if let Some(v) = self.git_graph_details_width {
            put("gitGraphDetailsWidth", v.to_string());
        }
        if let Some(v) = self.diff_split {
            put("diffSplit", v.to_string());
        }
        put("followFile", self.follow_file.to_string());
        put("showIgnoredFiles", self.show_ignored_files.to_string());
        put("useStagingArea", self.use_staging_area.to_string());
        put("confirmCommitPush", self.confirm_commit_push.to_string());
        if let Some(p) = &self.network_proxy {
            put("networkProxy", p.clone());
        }
        put("prominentScrollbars", self.prominent_scrollbars.to_string());
        put("scrollIntoNextFile", self.scroll_into_next_file.to_string());
        put("terminalVisible", self.terminal_visible.to_string());
        if let Some(tabs) = &self.terminal_tabs {
            put("terminalTabsSaved", "true".to_string());
            for tab in tabs {
                put("terminalTab", format!("{}\t{}\t{}", if tab.active { "1" } else { "0" }, tab.project, tab.directory.display()));
            }
        }
        put("checkUpdates", self.check_updates.to_string());
        if let Some(v) = &self.skipped_update {
            put("skippedUpdate", v.clone());
        }
        if let Some(e) = &self.editor {
            put("editorName", e.name.clone());
            put("editorCommand", e.command.clone());
        }
        if let Some(c) = &self.ai_command {
            put("aiCommand", c.clone());
        }
        put("autoFetchMinutes", self.auto_fetch_minutes.to_string());
        if let Some(t) = &self.last_ssh_location {
            put("lastSSHLocation", t.clone());
        }
        if let Some(p) = &self.selected_project {
            put("selectedProject", p.display().to_string());
        }
        if let Some((x, y, w, h, max)) = self.window {
            put("window", format!("{x},{y},{w},{h},{}", if max { 1 } else { 0 }));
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
        for p in &self.inactive {
            put("inactive", p.display().to_string());
        }
        put("inactiveFolded", self.inactive_folded.to_string());
        put("projectTabs", self.project_tabs.to_string());
        put("authorAvatars", self.author_avatars.key().into());
        for a in &self.recent_actions {
            put("recentAction", a.clone());
        }
        for (id, keys) in &self.shortcuts {
            put("shortcut", if keys.is_empty() { id.clone() } else { format!("{id} {keys}") });
        }
        out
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
            changed.retain(|k| !MAIN_WINDOW_KEYS.contains(&k.as_str()));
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
        s.window = Some((10, 20, 1200, 800, true));
        s.check_updates = false;
        s.log_details_height = Some(480.0);
        s.log_message_height = Some(96.0);
        s.git_graph_maximized = true;
        s.git_graph_branches_width = Some(312.0);
        s.git_graph_details = false;
        s.git_graph_details_width = Some(280.0);
        s.diff_split = Some(0.375);
        s.groups = vec![PathBuf::from("C:\\work"), PathBuf::from("D:\\x y")];
        s.skipped_update = Some("0.3.1".into());
        s.code_font = Some("JetBrainsMono Nerd Font Mono".into());
        s.terminal_font = Some("Cascadia Mono NF".into());
        s.editor = Some(ExternalEditor {
            name: "GoLand".into(),
            command: r#""C:\Program Files\JetBrains\GoLand 2024.1\bin\goland64.exe" --line {line} --column {column} {file}"#.into(),
        });
        s.ai_command = Some("codex exec -".into());
        s.save();
        let t = Settings::load(&file);
        assert_eq!(t, s);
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
        let mut repo = Settings::load(&file);
        repo.single_repository = true;
        repo.projects = vec![PathBuf::from("D:\\work\\app")];
        repo.selected_project = Some(PathBuf::from("D:\\work\\app"));
        repo.collapsed = vec![PathBuf::from("D:\\work\\app")];
        repo.groups = vec![PathBuf::from("D:\\work")];
        repo.window = Some((50, 60, 900, 700, true));
        repo.light_scheme = "dracula".into();
        repo.save();
        let t = Settings::load(&file);
        assert_eq!(t.projects, vec![PathBuf::from("C:\\a")]);
        assert_eq!(t.selected_project, Some(PathBuf::from("C:\\a")));
        assert!(t.collapsed.is_empty());
        assert!(t.groups.is_empty());
        assert_eq!(t.window, Some((1, 2, 800, 600, false)));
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
        s.viewer_visible = false;
        s.sizes.terminal_width = 520.0;
        s.sizes.sidebar_width = 9000.0;
        s.save();
        let back = Settings::load(&file);
        assert!(!back.viewer_visible);
        assert_eq!(back.sizes.terminal_width, 520.0);
        assert_eq!(back.sizes.sidebar_width, SizeKey::SidebarWidth.range().1);
        assert_eq!(back.sizes.list_width, SizeKey::ListWidth.default_value());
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
            SavedTerminalTab { project: "/work/shop".into(), directory: "/work/shop/app".into(), active: false },
            SavedTerminalTab { project: "/work/shop".into(), directory: "/work/shop".into(), active: true },
            SavedTerminalTab { project: String::new(), directory: "/home/test".into(), active: true },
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
    fn scrolling_into_the_next_file_is_off_by_default_and_kept() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = crate::app::App::new(Settings::load(&dir.path().join("settings.ini")));
        assert!(!app.settings.scroll_into_next_file);
        app.set_scroll_into_next_file(true);
        assert!(Settings::load(&dir.path().join("settings.ini")).scroll_into_next_file);
    }
}
