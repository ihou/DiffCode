//! Every user-invocable action in one table, which feeds the keyboard, Find Action and the keymap reference, so a
//! shortcut can never be documented one way and bound another. Shortcuts follow the IDE's default Windows keymap
//! wherever an equivalent action exists.

use crate::layout::Preset;
use std::collections::HashMap;
use std::time::{Duration, Instant};

use super::git_flow::{finish_title, start_title};
use super::project::ProjectTab;
use super::search::QuickOpenMode;
use super::{ids, App, Popup};
use crate::core::git_flow::Kind;
use crate::core::lang::{is_chinese, l, speaking};
use crate::icons::Icon;
use crate::input::{Event, Key, Modifiers};
use crate::pane_tree::{PaneAxis, PaneDirection};
use crate::ui::Ui;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Group {
    File,
    View,
    Navigate,
    Git,
    Terminal,
}

impl Group {
    pub const ALL: [Group; 5] = [Group::File, Group::View, Group::Navigate, Group::Git, Group::Terminal];

    pub fn title(self) -> String {
        match self {
            Group::File => l("File", "文件"),
            Group::View => l("View", "视图"),
            Group::Navigate => l("Navigate", "导航"),
            Group::Git => "Git".into(),
            Group::Terminal => l("Terminal", "终端"),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Shortcut {
    pub key: Key,
    pub mods: Modifiers,
}

impl Shortcut {
    pub fn label(&self) -> String {
        let mut out = String::new();
        if self.mods.ctrl {
            out.push_str("Ctrl+");
        }
        if self.mods.alt {
            out.push_str("Alt+");
        }
        if self.mods.shift {
            out.push_str("Shift+");
        }
        out.push_str(&key_name(self.key));
        out
    }

    /// The shortcut a label names, as `label` writes it: "Ctrl+Shift+K", "F4", "Alt+←", "Ctrl++" (#74).
    pub fn parse(text: &str) -> Option<Shortcut> {
        let text = text.trim();
        let (front, key) = match text.strip_suffix('+') {
            Some(rest) if rest.is_empty() || rest.ends_with('+') => (rest.strip_suffix('+').unwrap_or(""), "+"),
            _ => text.rsplit_once('+').unwrap_or(("", text)),
        };
        let mut mods = NONE;
        for part in front.split('+').filter(|p| !p.is_empty()) {
            match part.to_ascii_lowercase().as_str() {
                "ctrl" | "control" => mods.ctrl = true,
                "alt" => mods.alt = true,
                "shift" => mods.shift = true,
                _ => return None,
            }
        }
        Some(Shortcut { key: key_named(key)?, mods })
    }
}

/// The key `key_name` names, also by its English name ("Left").
pub fn key_named(name: &str) -> Option<Key> {
    let key = match name {
        "Enter" => Key::Enter,
        "Esc" | "Escape" => Key::Escape,
        "Tab" => Key::Tab,
        "Backspace" => Key::Backspace,
        "Delete" | "Del" => Key::Delete,
        "Insert" | "Ins" => Key::Insert,
        "←" | "Left" => Key::Left,
        "→" | "Right" => Key::Right,
        "↑" | "Up" => Key::Up,
        "↓" | "Down" => Key::Down,
        "Home" => Key::Home,
        "End" => Key::End,
        "PgUp" | "PageUp" => Key::PageUp,
        "PgDn" | "PageDown" => Key::PageDown,
        "Space" => Key::Space,
        _ => {
            let mut chars = name.chars();
            match (chars.next(), chars.next()) {
                (Some(c), None) if !c.is_whitespace() => Key::Char(c.to_ascii_lowercase()),
                (Some('F' | 'f'), Some(_)) => match name[1..].parse::<u8>() {
                    Ok(n @ 1..=24) => Key::F(n),
                    _ => return None,
                },
                _ => return None,
            }
        }
    };
    Some(key)
}

pub fn key_name(key: Key) -> String {
    match key {
        Key::Enter => "Enter".into(),
        Key::Escape => "Esc".into(),
        Key::Tab => "Tab".into(),
        Key::Backspace => "Backspace".into(),
        Key::Delete => "Delete".into(),
        Key::Insert => "Insert".into(),
        Key::Left => "←".into(),
        Key::Right => "→".into(),
        Key::Up => "↑".into(),
        Key::Down => "↓".into(),
        Key::Home => "Home".into(),
        Key::End => "End".into(),
        Key::PageUp => "PgUp".into(),
        Key::PageDown => "PgDn".into(),
        Key::Space => "Space".into(),
        Key::Shift => "Shift".into(),
        Key::Char(c) => c.to_ascii_uppercase().to_string(),
        Key::F(n) => format!("F{n}"),
    }
}

/// "Git Flow: Start Feature…", as Find Action and the keymap list it (#116).
fn flow_title(title: String) -> String {
    format!("Git Flow{}{title}", l(": ", "："))
}

pub struct Command {
    pub id: &'static str,
    pub title: String,
    pub icon: Icon,
    pub group: Group,
    pub shortcut: Option<Shortcut>,
    /// A second key for the same thing (F5 beside Ctrl+Alt+Y), bound but not shown.
    pub also: Option<Shortcut>,
    /// Shown instead of the shortcut's own label, for keys handled elsewhere (double Shift, Delete in a list).
    pub label: Option<String>,
    pub separator_before: bool,
    /// Its key counts only while a terminal has the keyboard, and there comes before the program's and any other
    /// command's (the panes', #121).
    pub in_terminal: bool,
    pub action: fn(&mut App),
}

impl Command {
    fn new(id: &'static str, title: String, icon: Icon, group: Group, action: fn(&mut App)) -> Self {
        Command { id, title, icon, group, shortcut: None, also: None, label: None, separator_before: false, in_terminal: false, action }
    }

    fn key(mut self, key: Key, mods: Modifiers) -> Self {
        self.shortcut = Some(Shortcut { key, mods });
        self
    }

    fn also(mut self, key: Key, mods: Modifiers) -> Self {
        self.also = Some(Shortcut { key, mods });
        self
    }

    fn label(mut self, label: impl Into<String>) -> Self {
        self.label = Some(label.into());
        self
    }

    fn sep(mut self) -> Self {
        self.separator_before = true;
        self
    }

    fn in_terminal(mut self) -> Self {
        self.in_terminal = true;
        self
    }

    pub fn shortcut_label(&self) -> String {
        self.label.clone().or_else(|| self.shortcut.map(|s| s.label())).unwrap_or_default()
    }

    #[cfg(test)]
    pub fn for_test(id: &'static str, shortcut: Option<Shortcut>) -> Self {
        Command { shortcut, ..Command::new(id, String::new(), Icon::Settings, Group::File, |_| {}) }
    }

    /// Its keys are handled outside the table (double Shift, Delete in a list), so they can't be changed (#74).
    pub fn fixed(&self) -> bool {
        self.label.is_some()
    }

    pub fn matches(&self, key: Key, mods: Modifiers) -> bool {
        let hit = |s: &Option<Shortcut>| s.is_some_and(|s| s.key == key && s.mods == mods);
        hit(&self.shortcut) || hit(&self.also)
    }
}

const fn mods(ctrl: bool, alt: bool, shift: bool) -> Modifiers {
    Modifiers { ctrl, shift, alt }
}

const CTRL: Modifiers = mods(true, false, false);
const ALT: Modifiers = mods(false, true, false);
const SHIFT: Modifiers = mods(false, false, true);
const CTRL_SHIFT: Modifiers = mods(true, false, true);
const CTRL_ALT: Modifiers = mods(true, true, false);
const ALT_SHIFT: Modifiers = mods(false, true, true);
const CTRL_ALT_SHIFT: Modifiers = mods(true, true, true);
const NONE: Modifiers = mods(false, false, false);

/// Every command, in menu order.
fn layout_title(preset: Preset) -> String {
    l("Layout: ", "布局：") + &preset.title()
}

/// Every command, with the user's own shortcuts (#74) in place of the defaults.
pub fn commands(app: &App) -> Vec<Command> {
    let mut list = default_commands(app);
    super::keymap::apply_shortcuts(&mut list, &app.settings.shortcuts);
    list
}

/// Every command with its default shortcut.
pub fn default_commands(app: &App) -> Vec<Command> {
    use Group::*;
    use Key::{Char, F};
    let mut list = vec![
        // File
        Command::new("project.add", l("Add Project…", "添加项目…"), Icon::FolderOpen, File, |a| a.present_add_project()).key(Char('n'), CTRL),
        // Many at once, from a list (#227).
        Command::new("project.addPaths", l("Add by Path…", "按路径添加…"), Icon::TextBulletListSquare, File, |a| a.present_add_paths()),
        Command::new("project.clone", l("Clone Repository…", "克隆仓库…"), Icon::ArrowDownload, File, |a| a.present_clone("", None)),
        Command::new("project.addSSH", l("Add Repository over SSH…", "通过 SSH 添加仓库…"), Icon::Globe, File, |a| a.present_add_ssh_project()),
        Command::new("project.openWindow", l("Open Folder in New Window…", "在新窗口中打开文件夹…"), Icon::FolderOpen, File, |a| {
            a.present_open_window()
        }),
        // Not Ctrl+Alt+N, which types ń in Polish and ñ in US International (AltGr is Ctrl+Alt).
        Command::new("file.compareText", l("Compare Text…", "比较文本…"), Icon::ArrowSwap, File, |a| a.present_text_comparison())
            .key(Char('d'), CTRL_SHIFT),
        Command::new("file.compareFiles", l("Compare Files…", "比较文件…"), Icon::DocumentText, File, |a| a.present_file_comparison()),
        Command::new("file.compareFolders", l("Compare Folders…", "比较文件夹…"), Icon::Folder, File, |a| a.present_folder_comparison()),
        Command::new("git.refresh", l("Refresh", "刷新"), Icon::ArrowClockwise, File, |a| a.refresh_current())
            .key(Char('y'), CTRL_ALT)
            .also(F(5), NONE),
        // The name the project on screen goes by in DiffCode (#127); its folder keeps its own.
        Command::new("project.rename", l("Rename Project…", "重命名项目…"), Icon::Edit, File, |a| a.rename_current_project()),
        // And its icon (#183).
        Command::new("project.icon", l("Change Project Icon…", "更换项目图标…"), Icon::Image, File, |a| a.change_current_project_icon()),
        // Out of the folder the project on screen is narrowed to.
        Command::new("project.whole", l("Show Whole Repository", "显示整个仓库"), Icon::Folder, File, |a| a.show_whole_current_repository()),
        // #221: the file on screen gets a flag in the lists. No key of its own; one can be given in Settings (#74).
        Command::new("file.mark", l("Flag or Unflag File", "标记 / 取消标记文件"), Icon::Flag, File, |a| a.toggle_mark_of_current_file()),
        // What a file's own window has of its repository: a look at it there.
        Command::new(super::file_window::SHOW_IN_PROJECT, l("Show in Project", "在项目中查看"), Icon::PanelLeft, File, |a| a.show_in_project()),
        // Edits are written on their own a moment after typing stops; this writes them now.
        Command::new("file.save", l("Save", "保存"), Icon::ArrowDownload, File, |a| a.viewer.save_now()).key(Char('s'), CTRL),
        Command::new("file.exportHTML", l("Export as HTML…", "导出为 HTML…"), Icon::Globe, File, |a| a.present_markdown_export(false)).sep(),
        Command::new("file.exportPDF", l("Export as PDF…", "导出为 PDF…"), Icon::DocumentText, File, |a| a.present_markdown_export(true)),
        Command::new("file.reveal", l("Reveal in Explorer", "在资源管理器中显示"), Icon::Folder, File, |a| a.reveal_in_explorer()).sep(),
        // A focused terminal keeps F4 for its program (see `terminal_keeps`).
        Command::new("file.openInEditor", l("Open in Editor", "在编辑器中打开"), Icon::Edit, File, |a| a.open_in_editor()).key(F(4), NONE),
        // The whole project, as an IDE opens it; Shift+F4 too is a focused terminal's.
        Command::new("project.openInEditor", l("Open Project in Editor", "在编辑器中打开项目"), Icon::Open, File, |a| a.open_project_in_editor())
            .key(F(4), SHIFT),
        Command::new("file.copyWholePath", l("Copy Path", "复制路径"), Icon::Copy, File, |a| a.copy_whole_path()),
        // Its name before there were two (#124) was Copy Path: the id and the keys stay.
        Command::new("file.copyPath", l("Copy Relative Path", "复制相对路径"), Icon::Copy, File, |a| a.copy_path(false)).key(Char('c'), CTRL_SHIFT),
        Command::new("file.copyReference", l("Copy Path with Line Number", "复制路径和行号"), Icon::Copy, File, |a| a.copy_path(true))
            .key(Char('c'), CTRL_ALT_SHIFT),
        // #115: as `git diff` writes it, for a chat with an AI. No key of its own; one can be given in Settings (#74).
        Command::new("file.copyChange", l("Copy Current Change", "复制当前这处变更"), Icon::Copy, File, |a| a.copy_current_change()),
        Command::new("app.settings", l("Settings…", "设置…"), Icon::Settings, File, |a| a.present(Popup::Settings)).key(Char('s'), CTRL_ALT).sep(),
        // View
        // Ctrl+B, as in VS Code and the AI coding tools (#69); the Markdown editor keeps it for bold while it has the keyboard.
        Command::new("view.projects", l("Sidebar", "侧边栏"), Icon::PanelLeft, View, |a| a.toggle_sidebar()).key(Char('b'), CTRL),
        Command::new("view.files", l("Project Files", "项目文件"), Icon::Folder, View, |a| a.toggle_file_tree()).key(Char('1'), ALT),
        Command::new("view.changes", l("Local Changes", "本地变更"), Icon::TextBulletListTree, View, |a| a.toggle_tab(ProjectTab::Changes))
            .key(Char('0'), ALT),
        Command::new("view.log", l("Git Log", "提交历史"), Icon::History, View, |a| a.toggle_tab(ProjectTab::Log)).key(Char('9'), ALT),
        Command::new("view.terminal", l("Terminal", "终端"), Icon::WindowConsole, View, |a| a.toggle_terminal()).key(F(12), ALT),
        Command::new("view.viewer", l("Diff (Show/Hide)", "diff（显示 / 隐藏）"), Icon::DocumentText, View, |a| a.toggle_viewer()),
        Command::new("view.maximize", l("Diff Only", "只看 diff"), Icon::ArrowMaximize, View, |a| a.toggle_maximize_viewer())
            .key(F(12), CTRL_SHIFT),
        // Above Changes and the diff (#165), and the file tree beside Changes and Log (#167).
        Command::new("view.graph", l("Pin or Unpin the Git Graph", "固定 / 取消固定 Git 树"), Icon::Pin, View, |a| a.toggle_graph()),
        Command::new("view.treePlace", l("Move the File Tree: Sidebar / Tab Beside Changes", "切换文件树的位置：侧边栏 / 变更旁的标签"), Icon::Folder, View, |a| {
            a.set_tree_in_list(!a.settings.tree_in_list)
        }),
        // In a terminal Ctrl+W is the program's: a shell takes back a word with it. With no file open it does nothing,
        // rather than close the window as Cmd+W does on the Mac: here that would end DiffCode.
        Command::new("view.closeFile", l("Close File", "关闭文件"), Icon::Dismiss, View, |a| a.close_viewer_file()).key(Char('w'), CTRL),
        // Each floor plan (#43), by name: "Layout: Terminal Right".
        Command::new("view.layout.standard", layout_title(Preset::Standard), Icon::Window, View, |a| a.set_layout(Preset::Standard)),
        Command::new("view.layout.terminalBottom", layout_title(Preset::TerminalBottom), Icon::Window, View, |a| a.set_layout(Preset::TerminalBottom)),
        Command::new("view.layout.terminalRight", layout_title(Preset::TerminalRight), Icon::Window, View, |a| a.set_layout(Preset::TerminalRight)),
        Command::new("view.layout.listRight", layout_title(Preset::ListRight), Icon::Window, View, |a| a.set_layout(Preset::ListRight)),
        Command::new("view.layout.listTop", layout_title(Preset::ListTop), Icon::Window, View, |a| a.set_layout(Preset::ListTop)),
        Command::new("view.layout.compact", layout_title(Preset::Compact), Icon::Window, View, |a| a.set_layout(Preset::Compact)),
        Command::new("view.layout.horizontal", layout_title(Preset::Horizontal), Icon::Window, View, |a| a.set_layout(Preset::Horizontal)),
        Command::new("view.unified", l("Toggle Side-by-Side / Unified", "切换 并排 / 合并 视图"), Icon::SplitHorizontal, View, |a| a.toggle_unified())
            .key(Char('v'), CTRL_ALT)
            .sep(),
        Command::new("view.whitespace", l("Ignore Whitespace", "忽略空白差异"), Icon::TextWholeWord, View, |a| a.toggle_whitespace())
            .key(Char('w'), CTRL_ALT),
        Command::new(
            "view.markdown",
            l("Switch Markdown View: Rendered / Side by Side / Source", "切换 Markdown 视图：渲染 / 并排 / 源码"),
            Icon::DocumentText,
            View,
            |a| a.cycle_markdown_mode(),
        )
        .key(Char('m'), CTRL_SHIFT),
        Command::new("view.wrap", l("Soft-Wrap Lines", "自动换行"), Icon::TextWrap, View, |a| a.toggle_wrap()),
        Command::new("view.minimap", l("Show or Hide the Minimap", "显示 / 隐藏代码缩略图"), Icon::DocumentText, View, |a| a.toggle_minimap()),
        Command::new("view.fold", l("Collapse Unchanged Lines", "折叠未变更的行"), Icon::ArrowMinimizeVertical, View, |a| a.toggle_folding()),
        // Blocks of code (#114), with the IDE's keys. Where Shift+= types "+" and Shift+- "_" (Linux), those come too,
        // and so does the keypad's plus.
        Command::new("view.foldBlock", l("Collapse Block", "折叠代码块"), Icon::ChevronRight, View, |a| a.viewer.canvas.fold_block_at_caret())
            .key(Char('-'), CTRL),
        Command::new("view.unfoldBlock", l("Expand Block", "展开代码块"), Icon::ChevronDown, View, |a| a.viewer.canvas.unfold_block_at_caret())
            .key(Char('='), CTRL)
            .also(Char('+'), CTRL),
        Command::new("view.foldAll", l("Collapse All Blocks", "全部折叠"), Icon::ChevronRight, View, |a| a.viewer.canvas.fold_all_blocks())
            .key(Char('-'), CTRL_SHIFT)
            .also(Char('_'), CTRL_SHIFT),
        Command::new("view.unfoldAll", l("Expand All Blocks", "全部展开"), Icon::ChevronDown, View, |a| a.viewer.canvas.unfold_all_blocks())
            .key(Char('='), CTRL_SHIFT)
            .also(Char('+'), CTRL_SHIFT),
        Command::new("view.flat", l("Toggle Tree / Flat List", "切换 目录树 / 平铺列表"), Icon::List, View, |a| a.toggle_flat_list()),
        Command::new(
            "view.foldFolders",
            l("Collapse or Expand All Folders of the File List", "全部折叠 / 展开文件列表里的目录"),
            Icon::ArrowCollapseAll,
            View,
            |a| a.fold_or_open_all_on_screen(),
        ),
        Command::new("view.testsApart", l("Group Tests and Images Separately", "测试和图片单独分组"), Icon::Beaker, View, |a| a.toggle_files_apart()),
        Command::new(
            "view.newAmong",
            l("List Unversioned Files among the Changes or Separately", "未跟踪文件：和变更排在一起 / 单独分组"),
            Icon::List,
            View,
            |a| a.set_new_files_among(!a.settings.new_files_among),
        ),
        // The projects' list (#132), as its header's buttons do; during a search, what the search found.
        Command::new("projects.expandAll", l("Expand All Projects", "全部展开项目"), Icon::ArrowExpandAll, View, |a| a.expand_all_projects()),
        Command::new("projects.collapseAll", l("Collapse All Projects", "全部折叠项目"), Icon::ArrowCollapseAll, View, |a| a.collapse_all_projects()),
        Command::new("view.fontUp", l("Increase Font Size", "增大字号"), Icon::TextCaseTitle, View, |a| a.change_code_font_size(1.0))
            .key(Char('.'), CTRL_SHIFT)
            .sep(),
        Command::new("view.fontDown", l("Decrease Font Size", "减小字号"), Icon::TextCaseTitle, View, |a| a.change_code_font_size(-1.0))
            .key(Char(','), CTRL_SHIFT),
        Command::new("view.uiFontUp", l("Increase Interface Font Size", "增大界面字号"), Icon::Add, View, |a| a.change_interface_font_size(1.0)),
        Command::new("view.uiFontDown", l("Decrease Interface Font Size", "减小界面字号"), Icon::Subtract, View, |a| a.change_interface_font_size(-1.0)),
        Command::new("view.theme", l("Switch Light / Dark Theme", "切换 浅色 / 深色 主题"), Icon::Circle, View, |a| {
            a.settings.appearance = if a.is_dark() { super::settings::Appearance::Light } else { super::settings::Appearance::Dark };
            a.settings.save();
        }),
        // Navigate
        Command::new("nav.everywhere", l("Search Everywhere", "随处搜索"), Icon::Search, Navigate, |a| a.show_quick_open(QuickOpenMode::All))
            .label(l("Double Shift", "双击 Shift")),
        Command::new("nav.file", l("Go to File…", "查找文件…"), Icon::Document, Navigate, |a| a.show_quick_open(QuickOpenMode::Files))
            .key(Char('n'), CTRL_SHIFT),
        Command::new("nav.findInPath", l("Find in Files…", "在文件中查找…"), Icon::Search, Navigate, |a| a.show_find_in_path())
            .key(Char('f'), CTRL_SHIFT),
        Command::new("nav.action", l("Find Action…", "查找操作…"), Icon::Keyboard, Navigate, |a| a.show_quick_open(QuickOpenMode::Actions))
            .key(Char('a'), CTRL_SHIFT),
        Command::new("nav.recent", l("Recent Files", "最近的文件"), Icon::History, Navigate, |a| a.show_quick_open(QuickOpenMode::Recent))
            .key(Char('e'), CTRL),
        Command::new("nav.line", l("Go to Line…", "跳转到行…"), Icon::ArrowRight, Navigate, |a| a.show_go_to_line()).key(Char('g'), CTRL),
        Command::new("nav.outline", l("Markdown Outline…", "Markdown 大纲…"), Icon::TextBulletListTree, Navigate, |a| a.show_outline()).key(F(12), CTRL),
        Command::new("nav.find", l("Find in File…", "在文件中查找…"), Icon::Search, Navigate, |a| a.show_find()).key(Char('f'), CTRL),
        Command::new("nav.findNext", l("Find Next", "查找下一个"), Icon::ArrowDown, Navigate, |a| a.step_find(1)).key(F(3), NONE),
        Command::new("nav.findPrevious", l("Find Previous", "查找上一个"), Icon::ArrowUp, Navigate, |a| a.step_find(-1)).key(F(3), SHIFT),
        // #221. The IDE's keys for bookmarks.
        Command::new("nav.markLine", l("Flag or Unflag Line", "标记 / 取消标记这一行"), Icon::Flag, Navigate, |a| a.toggle_mark_of_current_line())
            .key(F(11), NONE)
            .sep(),
        Command::new("nav.nextMark", l("Next Flagged Line", "下一处标记"), Icon::ArrowDown, Navigate, |a| a.step_line_mark(1)).key(F(11), ALT),
        Command::new("nav.prevMark", l("Previous Flagged Line", "上一处标记"), Icon::ArrowUp, Navigate, |a| a.step_line_mark(-1)).key(F(11), ALT_SHIFT),
        Command::new("nav.marks", l("All Flags…", "所有标记…"), Icon::Flag, Navigate, |a| a.show_marks()).key(F(11), SHIFT),
        Command::new("nav.nextDiff", l("Next Difference", "下一处差异"), Icon::ArrowDown, Navigate, |a| a.viewer.step_difference(1))
            .key(F(7), NONE)
            .sep(),
        Command::new("nav.prevDiff", l("Previous Difference", "上一处差异"), Icon::ArrowUp, Navigate, |a| a.viewer.step_difference(-1))
            .key(F(7), SHIFT),
        // In the IDE these keys mean "next tab" wherever you are; with a terminal focused they walk the terminals.
        Command::new("nav.nextFile", l("Compare Next File", "下一个文件"), Icon::ArrowRight, Navigate, |a| {
            if !a.cycle_terminal(1) {
                a.step_file_or_toast(1);
            }
        })
        .key(Key::Right, ALT),
        Command::new("nav.prevFile", l("Compare Previous File", "上一个文件"), Icon::ArrowLeft, Navigate, |a| {
            if !a.cycle_terminal(-1) {
                a.step_file_or_toast(-1);
            }
        })
        .key(Key::Left, ALT),
        // The files open above the viewer (#120), as an editor steps its tabs; a terminal with the keyboard keeps these
        // keys for its own tabs (handle_shortcuts).
        Command::new("nav.nextFileTab", l("Next File Tab", "下一个文件标签"), Icon::ArrowRight, Navigate, |a| a.step_viewer_tab(1))
            .key(Key::Tab, CTRL),
        Command::new("nav.prevFileTab", l("Previous File Tab", "上一个文件标签"), Icon::ArrowLeft, Navigate, |a| a.step_viewer_tab(-1))
            .key(Key::Tab, CTRL_SHIFT),
        Command::new("nav.locate", l("Select Opened File in Tree", "在文件树中定位当前文件"), Icon::Target, Navigate, |a| a.locate_in_tree())
            .key(F(1), ALT),
        Command::new("view.ignoredFiles", l("Show Ignored Files in Tree", "在文件树中显示被忽略的文件"), Icon::Eye, View, |a| a.toggle_ignored_files()),
        Command::new("view.fileDetails", l("Show File Details in Tree", "在文件树中显示文件详情"), Icon::TextBulletListSquare, View, |a| a.toggle_tree_details()),
        Command::new("nav.showDiff", l("Show Diff", "查看差异"), Icon::ArrowSwap, Navigate, |a| a.focus_viewer()).key(Char('d'), CTRL).sep(),
        Command::new("nav.nextProject", l("Next Project", "下一个项目"), Icon::ChevronDown, Navigate, |a| a.select_project_offset(1))
            .key(Char(']'), CTRL_ALT),
        Command::new("nav.prevProject", l("Previous Project", "上一个项目"), Icon::ChevronRight, Navigate, |a| a.select_project_offset(-1))
            .key(Char('['), CTRL_ALT),
        // No key of its own: one can be given in Settings (#155).
        Command::new("nav.searchProjects", l("Search Projects…", "搜索项目…"), Icon::Search, Navigate, |a| a.search_projects()),
        // As in a browser, while the projects show as tabs (#64); else the keys go on to the view with the keyboard.
        Command::new("nav.nextTab", l("Next Project Tab", "下一个项目标签"), Icon::ArrowRight, Navigate, |a| a.select_tab_offset(1))
            .key(Key::PageDown, CTRL),
        Command::new("nav.prevTab", l("Previous Project Tab", "上一个项目标签"), Icon::ArrowLeft, Navigate, |a| a.select_tab_offset(-1))
            .key(Key::PageUp, CTRL),
        Command::new("help.keymap", l("Keymap…", "快捷键…"), Icon::Keyboard, Navigate, |a| a.present(Popup::Keymap))
            .key(Char('/'), CTRL)
            .sep(),
        Command::new("help.updates", l("Check for Updates…", "检查更新…"), Icon::ArrowDownload, Navigate, |a| a.check_for_updates(true)),
        // Git. DiffCode reads the repository and otherwise leaves it alone; these are the exceptions.
        Command::new("git.commit", l("Commit…", "提交…"), Icon::CheckmarkCircle, Git, |a| a.commit_shortcut()).key(Char('k'), CTRL),
        Command::new("git.commitPush", l("Commit and Push…", "提交并推送…"), Icon::ArrowUpload, Git, |a| a.commit_current(true))
            .key(Char('k'), CTRL_ALT),
        Command::new("git.amend", l("Amend Last Commit", "修改上次提交 (Amend)"), Icon::Edit, Git, |a| a.toggle_amend()),
        Command::new("git.stagingArea", l("Use the Staging Area (On/Off)", "使用暂存区（开 / 关）"), Icon::Archive, Git, |a| {
            let on = !a.settings.use_staging_area;
            a.set_staging_area(on)
        }),
        Command::new("git.undoCommit", l("Undo Last Commit", "撤销上次提交"), Icon::ArrowUndo, Git, |a| a.undo_last_commit()),
        Command::new("git.generateMessage", l("Generate Commit Message with AI", "用 AI 生成提交说明"), Icon::TextGrammarWand, Git, |a| {
            a.generate_commit_message()
        }),
        Command::new("git.reviewHead", l("Review Last Commit with AI", "用 AI 审查上次提交"), Icon::Search, Git, |a| a.review_last_commit()),
        Command::new("git.push", l("Push…", "推送…"), Icon::ArrowUp, Git, |a| a.push()).key(Char('k'), CTRL_SHIFT).sep(),
        Command::new("git.pull", l("Update Project (Pull)…", "更新项目 (拉取)…"), Icon::ArrowDown, Git, |a| {
            if let Some(id) = a.selected {
                a.ask_to_pull(None, id);
            }
        }),
        Command::new("git.fetch", l("Fetch", "获取远程更新"), Icon::ArrowSync, Git, |a| a.fetch()),
        Command::new("git.remotes", l("Manage Remotes…", "管理远程仓库…"), Icon::Globe, Git, |a| a.manage_remotes()),
        Command::new("git.newBranch", l("New Branch…", "新建分支…"), Icon::Branch, Git, |a| a.new_branch()),
        Command::new("git.renameBranch", l("Rename Current Branch…", "重命名当前分支…"), Icon::Edit, Git, |a| a.rename_current_branch()),
        // The word as well where the title is Chinese: 标签 is a tab too, and "tag" is what is typed in Find Action (#158).
        Command::new("git.newTag", l("New Tag…", "新建标签 (Tag)…"), Icon::Tag, Git, |a| a.new_tag_at_head()),
        // As the IDE's Git ▸ Merge… (#133): pick a branch, tick git's options.
        Command::new("git.merge", l("Merge…", "合并…"), Icon::Merge, Git, |a| a.show_merge_picker()),
        // Git Flow (#116): no menu bar here, so Find Action and the keymap list them under one prefix.
        Command::new("git.flow.init", flow_title(l("Initialize…", "初始化…")), Icon::BranchFork, Git, |a| a.init_git_flow()).sep(),
        Command::new("git.flow.start.feature", flow_title(start_title(Kind::Feature)), Icon::BranchFork, Git, |a| a.start_flow(Kind::Feature)),
        Command::new("git.flow.finish.feature", flow_title(finish_title(Kind::Feature)), Icon::Merge, Git, |a| a.finish_flow(Kind::Feature)),
        Command::new("git.flow.start.release", flow_title(start_title(Kind::Release)), Icon::BranchFork, Git, |a| a.start_flow(Kind::Release)),
        Command::new("git.flow.finish.release", flow_title(finish_title(Kind::Release)), Icon::Merge, Git, |a| a.finish_flow(Kind::Release)),
        Command::new("git.flow.start.hotfix", flow_title(start_title(Kind::Hotfix)), Icon::BranchFork, Git, |a| a.start_flow(Kind::Hotfix)),
        Command::new("git.flow.finish.hotfix", flow_title(finish_title(Kind::Hotfix)), Icon::Merge, Git, |a| a.finish_flow(Kind::Hotfix)),
        Command::new("git.stash", l("Stash Changes…", "Stash 改动…"), Icon::Archive, Git, |a| a.stash_changes()).sep(),
        Command::new("git.stashes", l("Stashes…", "Stash 列表…"), Icon::Archive, Git, |a| a.show_stashes()),
        Command::new("git.continue", l("Continue Merge / Rebase", "继续合并 / 变基"), Icon::ArrowRight, Git, |a| a.continue_operation()).sep(),
        Command::new("git.abort", l("Abort Merge / Rebase…", "中止合并 / 变基…"), Icon::DismissCircle, Git, |a| a.abort_operation()),
        Command::new("git.graph", l("Branches and Git Graph…", "分支与 Git 树…"), Icon::BranchFork, Git, |a| a.toggle_git_graph())
            .key(Char('`'), CTRL_SHIFT)
            .sep(),
        Command::new("git.annotate", l("Annotate with Git Blame", "逐行追溯 (Blame)"), Icon::Person, Git, |a| a.viewer.toggle_annotate()).sep(),
        Command::new("git.history", l("Show History for Current File", "查看当前文件的历史"), Icon::History, Git, |a| {
            a.show_history_for_current_file()
        }),
        Command::new("git.historySelection", l("Show History for Selection", "查看所选内容的历史"), Icon::History, Git, |a| {
            a.show_history_for_selection()
        }),
        Command::new("git.compare", l("Compare with Branch…", "与分支比较…"), Icon::ArrowSwap, Git, |a| a.show_compare_picker(None)),
        Command::new("git.endCompare", l("Stop Comparing", "退出比较"), Icon::DismissCircle, Git, |a| a.end_comparison()),
        Command::new("git.rollback", l("Rollback…", "回滚…"), Icon::ArrowUndo, Git, |a| a.rollback_in_context()).key(Char('z'), CTRL_ALT).sep(),
        Command::new("git.rollbackHunk", l("Rollback Current Change", "回滚当前这处变更"), Icon::ArrowUndo, Git, |a| a.rollback_current_hunk()),
        Command::new("git.delete", l("Delete New Files…", "删除新增的文件…"), Icon::Delete, Git, |a| a.delete_in_context()).label("Delete"),
        Command::new("git.undo", l("Undo Rollback / Delete", "撤销回滚 / 删除"), Icon::ArrowCounterclockwise, Git, |a| a.undo_edit())
            .label("Ctrl+Z")
            .sep(),
    ];
    if app.has_terminal() {
        list.extend([
            Command::new("term.new", l("New Terminal Tab", "新建终端标签"), Icon::Add, Terminal, |a| a.open_terminal_in_current_project())
                .key(Char('t'), CTRL_SHIFT),
            Command::new("term.newHome", l("New Terminal Tab in Home Folder", "在主目录新建终端标签"), Icon::Add, Terminal, |a| {
                a.open_terminal_home();
            }),
            // As in the IDE (Maximize Tool Window): the terminals fill the window, and go back. Shift+' types " on Linux.
            Command::new("term.maximize", l("Maximize Terminal", "最大化终端"), Icon::ArrowMaximize, Terminal, |a| a.toggle_maximized_terminal())
                .key(Char('\''), CTRL_SHIFT)
                .also(Char('"'), CTRL_SHIFT),
            // Ctrl+Tab and Alt+1–9 pick tabs while a terminal has the keyboard (handle_shortcuts).
            Command::new("term.nextTab", l("Next Terminal Tab", "下一个终端标签"), Icon::ArrowDown, Terminal, |a| {
                a.cycle_terminal(1);
            })
            .label(if cfg!(target_os = "linux") { "Ctrl+PgDn" } else { "Ctrl+Tab" }),
            Command::new("term.prevTab", l("Previous Terminal Tab", "上一个终端标签"), Icon::ArrowUp, Terminal, |a| {
                a.cycle_terminal(-1);
            })
            .label(if cfg!(target_os = "linux") { "Ctrl+PgUp" } else { "Ctrl+Shift+Tab" }),
            // Panes of a tab (#121), divided with Windows Terminal's keys, which Linux names by what Shift types. Its
            // Alt+arrows between panes walk the tabs here already, so Shift goes with them.
            Command::new("term.splitRight", l("Split Terminal Right", "终端向右分屏"), Icon::SplitVertical, Terminal, |a| {
                a.split_terminal(PaneAxis::Row);
            })
            .key(Char('='), ALT_SHIFT)
            .also(Char('+'), ALT_SHIFT)
            .in_terminal()
            .sep(),
            Command::new("term.splitDown", l("Split Terminal Down", "终端向下分屏"), Icon::SplitHorizontal, Terminal, |a| {
                a.split_terminal(PaneAxis::Column);
            })
            .key(Char('-'), ALT_SHIFT)
            .also(Char('_'), ALT_SHIFT)
            .in_terminal(),
            Command::new("term.paneLeft", l("Go to Terminal Pane on the Left", "切到左边的终端分屏"), Icon::ArrowLeft, Terminal, |a| {
                a.move_terminal_focus(PaneDirection::Left)
            })
            .key(Key::Left, ALT_SHIFT)
            .in_terminal(),
            Command::new("term.paneRight", l("Go to Terminal Pane on the Right", "切到右边的终端分屏"), Icon::ArrowRight, Terminal, |a| {
                a.move_terminal_focus(PaneDirection::Right)
            })
            .key(Key::Right, ALT_SHIFT)
            .in_terminal(),
            Command::new("term.paneUp", l("Go to Terminal Pane Above", "切到上边的终端分屏"), Icon::ArrowUp, Terminal, |a| {
                a.move_terminal_focus(PaneDirection::Up)
            })
            .key(Key::Up, ALT_SHIFT)
            .in_terminal(),
            Command::new("term.paneDown", l("Go to Terminal Pane Below", "切到下边的终端分屏"), Icon::ArrowDown, Terminal, |a| {
                a.move_terminal_focus(PaneDirection::Down)
            })
            .key(Key::Down, ALT_SHIFT)
            .in_terminal(),
            Command::new("term.nextPane", l("Next Terminal Pane", "下一个终端分屏"), Icon::ArrowRight, Terminal, |a| a.step_terminal_pane(1))
                .in_terminal(),
            Command::new("term.prevPane", l("Previous Terminal Pane", "上一个终端分屏"), Icon::ArrowLeft, Terminal, |a| a.step_terminal_pane(-1))
                .in_terminal(),
            Command::new("term.focus", l("Focus Terminal", "聚焦终端"), Icon::WindowConsole, Terminal, |a| a.focus_terminal()),
            Command::new("term.editScripts", l("Edit Project Scripts…", "编辑项目脚本…"), Icon::Play, Terminal, |a| a.edit_current_scripts()),
            Command::new("term.insertPath", l("Insert File Path into Terminal", "把当前文件路径插入终端"), Icon::TextExpand, Terminal, |a| {
                a.insert_reference_in_terminal()
            })
            .key(Char('t'), CTRL_ALT),
            // No key of its own: in a terminal, Ctrl+K belongs to the shell (delete to the end of the line) and Ctrl+L
            // clears the screen there already, as in Windows Terminal.
            Command::new("term.clear", l("Clear Terminal", "清空终端"), Icon::Dismiss, Terminal, |a| a.clear_terminal()).sep(),
            Command::new("term.close", l("Close Terminal Pane or Tab", "关闭终端分屏或标签"), Icon::DismissCircle, Terminal, |a| a.close_terminal())
                .label("Ctrl+Shift+W"),
        ]);
    } else {
        list.retain(|c| c.id != "view.terminal");
    }
    if !app.settings.offers_review() {
        list.retain(|c| c.id != "git.reviewHead");
    }
    list
}

/// Whether a key pressed in a terminal goes to the program running there rather than to a DiffCode command.
fn terminal_keeps(key: Key, mods: Modifiers) -> bool {
    match (mods.ctrl, mods.alt, mods.shift) {
        (true, false, true) => matches!(key, Key::Char('c') | Key::Char('v')),
        (true, true, _) => false,
        (false, true, _) => !matches!(key, Key::Char('0'..='9') | Key::Left | Key::Right | Key::F(_)),
        _ => true,
    }
}

/// What the commands are called in English while the interface is Chinese: people know git's words ("push", "fetch").
/// Empty in English, where that is the name on screen.
pub fn english_titles(app: &App) -> HashMap<&'static str, String> {
    if !is_chinese() {
        return HashMap::new();
    }
    speaking(false, || default_commands(app)).into_iter().map(|c| (c.id, c.title)).collect()
}

/// How a search finds a command for what was typed (in lower case), by its name on screen or by its English one. Lower
/// comes first: a name that begins with it, "Push…" before "Commit and Push…", then one in which a word does, "New Tag…"
/// before "Staging Area", and of those alike the one on screen. With the English name where it was found by that, to be
/// shown beside the other.
pub fn found<'a>(typed: &str, title: &str, english: Option<&'a str>) -> Option<(usize, Option<&'a str>)> {
    let shown = place(typed, title).map(|p| (p * 2, None));
    let other = english.and_then(|name| place(typed, name).map(|p| (p * 2 + 1, Some(name))));
    shown.into_iter().chain(other).min_by_key(|(place, _)| *place)
}

/// Where a name has what was typed: 0 where it begins with it, 1 where a word in it does, 2 only inside a word, None
/// nowhere. Chinese sets no words apart, so there it always begins one.
fn place(typed: &str, name: &str) -> Option<usize> {
    let latin = |c: Option<char>| c.is_some_and(|c| c.is_ascii_alphanumeric());
    let name = name.to_lowercase();
    let hits = name.char_indices().map(|(at, _)| at).filter(|&at| name[at..].starts_with(typed));
    hits.map(|at| match name[..at].chars().next_back() {
        None => 0,
        before if latin(before) && latin(typed.chars().next()) => 2,
        _ => 1,
    })
    .min()
}

/// Whether a command is for this window: one comparing two texts (#135), or showing one file, has no project for most
/// to act on.
pub fn belongs(app: &App, id: &str) -> bool {
    if app.file_window.is_some() {
        return super::file_window::COMMANDS.contains(&id) && (id != super::file_window::SHOW_IN_PROJECT || app.can_show_in_project());
    }
    if id == super::file_window::SHOW_IN_PROJECT {
        return false;
    }
    let compares = super::text_comparison::COMMANDS.contains(&id);
    if app.has_own_header() {
        return compares || super::folder_comparison::COMMANDS.contains(&id);
    }
    compares || !app.compares_texts()
}

/// Whether a command can run now; while it can't, its keys go on to the view with the keyboard.
fn ready(app: &App, id: &str) -> bool {
    if !belongs(app, id) {
        return false;
    }
    match id {
        "nav.nextTab" | "nav.prevTab" => app.has_project_tabs(),
        "nav.searchProjects" => !app.projects.is_empty(),
        "nav.nextFileTab" | "nav.prevFileTab" => app.can_step_viewer_tabs(),
        // Not a file nobody sees.
        "view.closeFile" => {
            let shown = app.file_window.is_some() || (app.shown_regions().contains(&crate::layout::Region::Viewer) && !app.terminals.maximized);
            shown && app.viewer.request.is_some()
        }
        "nav.markLine" => app.can_mark_current_line(),
        "nav.nextMark" | "nav.prevMark" => app.has_line_marks(),
        "nav.marks" => app.has_marks(),
        "view.graph" => app.available_regions().contains(&crate::layout::Region::Graph),
        "projects.expandAll" => app.can_expand_all_projects(),
        "projects.collapseAll" => app.can_collapse_all_projects(),
        "term.paneLeft" | "term.paneRight" | "term.paneUp" | "term.paneDown" | "term.nextPane" | "term.prevPane" => app.can_move_between_panes(),
        // Code folds where code shows: not in Markdown shown only as it reads.
        "view.foldBlock" | "view.unfoldBlock" | "view.foldAll" | "view.unfoldAll" => {
            app.viewer.canvas.can_fold_code() && app.viewer.markdown_mode != Some(crate::markdown::MarkdownMode::Rendered)
        }
        _ => true,
    }
}

/// How long the second Shift may follow the first.
const DOUBLE_SHIFT: Duration = Duration::from_millis(400);

/// Whether `event` makes a double Shift: Shift pressed a second time, soon, with nothing typed, pressed or clicked
/// since the first. `last_shift` is when the first was. Text counts as typed: on Linux an input method takes the keys
/// of what it commits, so the Shift of "+" and the Shift of "C" in "+ C" come with no key between them, only text.
fn double_shift(last_shift: &mut Option<Instant>, event: &Event, now: Instant, asking: bool) -> bool {
    match event {
        Event::Key { key: Key::Shift, mods, repeat } => {
            if *repeat || *mods != SHIFT || asking {
                return false;
            }
            if last_shift.is_some_and(|t| now.duration_since(t) < DOUBLE_SHIFT) {
                *last_shift = None;
                return true;
            }
            *last_shift = Some(now);
            false
        }
        Event::Key { .. } | Event::Text(_) | Event::Preedit { .. } | Event::MouseDown { .. } => {
            *last_shift = None;
            false
        }
        _ => false,
    }
}

/// Runs the command bound to this frame's key press, before any view sees it.
pub fn handle_shortcuts(app: &mut App, ui: &mut Ui) {
    let Some(event) = ui.event.clone() else { return };
    // A new shortcut being pressed in the keymap (#74) is the keymap's.
    if app.keymap_recording.is_some() && app.popup == Some(Popup::Keymap) {
        return;
    }
    if double_shift(&mut app.last_shift, &event, Instant::now(), app.popup == Some(Popup::Dialog)) {
        if belongs(app, "nav.everywhere") {
            app.show_quick_open(QuickOpenMode::All);
            ui.consume();
        }
        return;
    }
    let Event::Key { key, mods, .. } = event else { return };
    if key == Key::Shift {
        return;
    }
    // A question waits for its answer; an open menu takes the keys it knows.
    if app.popup == Some(Popup::Dialog) || app.menu.is_some() {
        return;
    }
    if ui.is_consumed() {
        return;
    }
    let in_text = ui.focus_is_text();
    let in_editor = app.viewer_has_focus() && app.viewer.canvas.editor.is_some();
    match (key, mods) {
        // In text, Ctrl+Z is the text's own; in the editor, its undo first, then the last rollback or delete. Of two files
        // compared the one just replaced comes back first.
        (Key::Char('z'), CTRL) => {
            let undoes_overwriting = app.undoes_overwriting();
            if in_text || (in_editor && !undoes_overwriting && app.viewer.canvas.can_undo()) {
                return;
            }
            ui.consume();
            if app.compares_texts() && !undoes_overwriting {
                return;
            }
            app.undo_in_context();
            return;
        }
        // Delete acts on files only where files are selected. The file tree has a Delete of its own, for any file (#81).
        (Key::Delete, NONE) => {
            if app.focus == Some(ids::list()) && !in_text {
                ui.consume();
                app.delete_in_context();
            }
            return;
        }
        (Key::Char('w'), CTRL_SHIFT) if app.terminal_has_focus() => {
            ui.consume();
            app.close_terminal();
            return;
        }
        // The tab keys, as in the platform's terminals, while a terminal has the keyboard.
        _ if app.terminal_has_focus() && super::terminal::tab_key(key, mods).is_some() => {
            ui.consume();
            match super::terminal::tab_key(key, mods) {
                Some(super::terminal::TabKey::Number(n)) => app.select_terminal_number(n),
                Some(super::terminal::TabKey::Step(delta)) => {
                    app.cycle_terminal(delta);
                }
                None => {}
            }
            return;
        }
        // The panes' keys (#121), before the program in the terminal sees them.
        _ if app.terminal_has_focus() && (!mods.none() || matches!(key, Key::F(_))) => {
            let found = commands(app).into_iter().find(|c| c.in_terminal && c.matches(key, mods) && ready(app, c.id));
            if let Some(command) = found {
                ui.consume();
                app.note_action(command.id);
                (command.action)(app);
                return;
            }
            if terminal_keeps(key, mods) {
                return;
            }
        }
        // A terminal takes typing, Ctrl+letters and F-keys for its program; Alt with a digit, an arrow or an F-key,
        // and Ctrl+Shift or Ctrl+Alt chords still reach DiffCode (Ctrl+Shift+C and V copy and paste in the terminal).
        _ if app.terminal_has_focus() && terminal_keeps(key, mods) => return,
        // Bold, in the Markdown editor; elsewhere Ctrl+B shows and hides the sidebar.
        (Key::Char('b'), CTRL) if app.focus == Some(ids::markdown()) => return,
        // Find in the file belongs to the viewer; in another field Ctrl+F is left alone.
        (Key::Char('f'), CTRL) | (Key::F(3), _) if in_text && app.focus != Some(ids::find_field()) => return,
        // A text field takes plain keys; F-keys and modified keys still reach the commands.
        _ if in_text && mods.none() && !matches!(key, Key::F(_)) => return,
        _ => {}
    }
    let list = commands(app);
    let Some(command) = list.iter().find(|c| !c.in_terminal && c.matches(key, mods)) else { return };
    // What is in front goes first: a popup, not the file behind it.
    if command.id == "view.closeFile" && app.popup.is_some() {
        ui.consume();
        app.dismiss_popup(true);
        return;
    }
    if !ready(app, command.id) {
        return;
    }
    ui.consume();
    app.note_action(command.id);
    (command.action)(app);
}

impl App {
    /// Remembers what was run from the keyboard or Find Action, for the recent list in Find Action.
    pub fn note_action(&mut self, id: &str) {
        let actions = &mut self.settings.recent_actions;
        actions.retain(|a| a != id);
        actions.insert(0, id.to_string());
        actions.truncate(8);
    }

    pub fn run_command(&mut self, id: &str) {
        let list = commands(self);
        if let Some(command) = list.iter().find(|c| c.id == id) {
            let action = command.action;
            self.note_action(id);
            self.settings.save();
            action(self);
        }
    }

    pub fn step_file_or_toast(&mut self, delta: i32) {
        if !self.step_file(delta) {
            self.say_there_is_no_more(delta);
        }
    }

    /// At either end of the list.
    pub(super) fn say_there_is_no_more(&mut self, delta: i32) {
        self.show_toast(match (self.codex_turns.is_some(), delta > 0) {
            (true, true) => l("No more turns", "没有更多记录了"),
            (true, false) => l("Already at the first turn", "已经是第一条记录"),
            (false, true) => l("No more changed files", "没有更多变更文件了"),
            (false, false) => l("Already at the first file", "已经是第一个文件"),
        });
    }

    pub fn show_find(&mut self) {
        if !self.viewer.is_text_document() {
            return;
        }
        self.viewer.show_find();
        self.focus_request = Some(ids::find_field());
    }

    pub fn step_find(&mut self, delta: i32) {
        if self.viewer.find_visible {
            self.viewer.step_find(delta);
        } else {
            self.show_find();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn double_shift_is_two_shifts_with_nothing_typed_between() {
        let t = Instant::now();
        let at = |ms: u64| t + Duration::from_millis(ms);
        let shift = Event::Key { key: Key::Shift, mods: SHIFT, repeat: false };
        let mut last = None;
        assert!(!double_shift(&mut last, &shift, at(0), false));
        assert!(double_shift(&mut last, &shift, at(200), false));
        assert!(!double_shift(&mut last, &shift, at(300), false), "a third starts again");
        // Too slow.
        let mut last = None;
        assert!(!double_shift(&mut last, &shift, at(0), false));
        assert!(!double_shift(&mut last, &shift, at(500), false));
        // "+ C" typed on Linux: the Shift of "+", the text an input method commits, the Shift of "C".
        let mut last = None;
        assert!(!double_shift(&mut last, &shift, at(0), false));
        assert!(!double_shift(&mut last, &Event::Text("+ ".into()), at(60), false));
        assert!(!double_shift(&mut last, &shift, at(120), false));
        // A key or a click between.
        let mut last = None;
        assert!(!double_shift(&mut last, &shift, at(0), false));
        assert!(!double_shift(&mut last, &Event::Key { key: Key::Char('a'), mods: SHIFT, repeat: false }, at(50), false));
        assert!(!double_shift(&mut last, &shift, at(100), false));
        // Held down, or with Ctrl, or while a question waits for its answer: none counts.
        let mut last = None;
        assert!(!double_shift(&mut last, &shift, at(0), false));
        assert!(!double_shift(&mut last, &Event::Key { key: Key::Shift, mods: SHIFT, repeat: true }, at(100), false));
        assert!(double_shift(&mut last, &shift, at(200), false));
        let mut last = None;
        assert!(!double_shift(&mut last, &shift, at(0), true));
        assert!(!double_shift(&mut last, &shift, at(100), true));
    }
}
