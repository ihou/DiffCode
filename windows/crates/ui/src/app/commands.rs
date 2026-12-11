//! Every user-invocable action in one table, which feeds the keyboard, Find Action and the keymap reference, so a
//! shortcut can never be documented one way and bound another. Shortcuts follow the IDE's default Windows keymap
//! wherever an equivalent action exists.

use crate::layout::Preset;
use std::time::{Duration, Instant};

use super::project::ProjectTab;
use super::search::QuickOpenMode;
use super::{ids, App, Popup};
use crate::core::lang::l;
use crate::icons::Icon;
use crate::input::{Event, Key, Modifiers};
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
    pub action: fn(&mut App),
}

impl Command {
    fn new(id: &'static str, title: String, icon: Icon, group: Group, action: fn(&mut App)) -> Self {
        Command { id, title, icon, group, shortcut: None, also: None, label: None, separator_before: false, action }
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
        Command::new("project.addSSH", l("Add Repository over SSH…", "通过 SSH 添加仓库…"), Icon::Globe, File, |a| a.present_add_ssh_project()),
        Command::new("project.openWindow", l("Open Folder in New Window…", "在新窗口中打开文件夹…"), Icon::FolderOpen, File, |a| {
            a.present_open_window()
        }),
        Command::new("git.refresh", l("Refresh", "刷新"), Icon::ArrowClockwise, File, |a| a.refresh_current())
            .key(Char('y'), CTRL_ALT)
            .also(F(5), NONE),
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
        Command::new("file.copyPath", l("Copy Path", "复制路径"), Icon::Copy, File, |a| a.copy_path(false)).key(Char('c'), CTRL_SHIFT),
        Command::new("file.copyReference", l("Copy Path with Line Number", "复制路径和行号"), Icon::Copy, File, |a| a.copy_path(true))
            .key(Char('c'), CTRL_ALT_SHIFT),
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
        // Each floor plan (#43), by name: "Layout: Terminal Right".
        Command::new("view.layout.standard", layout_title(Preset::Standard), Icon::Window, View, |a| a.set_layout(Preset::Standard)),
        Command::new("view.layout.terminalBottom", layout_title(Preset::TerminalBottom), Icon::Window, View, |a| a.set_layout(Preset::TerminalBottom)),
        Command::new("view.layout.terminalRight", layout_title(Preset::TerminalRight), Icon::Window, View, |a| a.set_layout(Preset::TerminalRight)),
        Command::new("view.layout.listRight", layout_title(Preset::ListRight), Icon::Window, View, |a| a.set_layout(Preset::ListRight)),
        Command::new("view.layout.listTop", layout_title(Preset::ListTop), Icon::Window, View, |a| a.set_layout(Preset::ListTop)),
        Command::new("view.layout.compact", layout_title(Preset::Compact), Icon::Window, View, |a| a.set_layout(Preset::Compact)),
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
        Command::new("view.fold", l("Collapse Unchanged Lines", "折叠未变更的行"), Icon::ArrowMinimizeVertical, View, |a| a.toggle_folding()),
        Command::new("view.flat", l("Toggle Tree / Flat List", "切换 目录树 / 平铺列表"), Icon::List, View, |a| {
            a.settings.flat_list = !a.settings.flat_list;
            a.settings.save();
        }),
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
        Command::new("nav.locate", l("Select Opened File in Tree", "在文件树中定位当前文件"), Icon::Target, Navigate, |a| a.locate_in_tree())
            .key(F(1), ALT),
        Command::new("view.ignoredFiles", l("Show Ignored Files in Tree", "在文件树中显示被忽略的文件"), Icon::Eye, View, |a| a.toggle_ignored_files()),
        Command::new("nav.showDiff", l("Show Diff", "查看差异"), Icon::ArrowSwap, Navigate, |a| a.focus_viewer()).key(Char('d'), CTRL).sep(),
        Command::new("nav.nextProject", l("Next Project", "下一个项目"), Icon::ChevronDown, Navigate, |a| a.select_project_offset(1))
            .key(Char(']'), CTRL_ALT),
        Command::new("nav.prevProject", l("Previous Project", "上一个项目"), Icon::ChevronRight, Navigate, |a| a.select_project_offset(-1))
            .key(Char('['), CTRL_ALT),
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
        Command::new("git.pull", l("Update Project (Pull)", "更新项目 (拉取)"), Icon::ArrowDown, Git, |a| a.pull()),
        Command::new("git.fetch", l("Fetch", "获取远程更新"), Icon::ArrowSync, Git, |a| a.fetch()),
        Command::new("git.remotes", l("Manage Remotes…", "管理远程仓库…"), Icon::Globe, Git, |a| a.manage_remotes()),
        Command::new("git.newBranch", l("New Branch…", "新建分支…"), Icon::Branch, Git, |a| a.new_branch()),
        Command::new("git.renameBranch", l("Rename Current Branch…", "重命名当前分支…"), Icon::Edit, Git, |a| a.rename_current_branch()),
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
        Command::new("git.compare", l("Compare with Branch…", "与分支比较…"), Icon::ArrowSwap, Git, |a| a.show_compare_picker()),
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
            Command::new("term.focus", l("Focus Terminal", "聚焦终端"), Icon::WindowConsole, Terminal, |a| a.focus_terminal()),
            Command::new("term.insertPath", l("Insert File Path into Terminal", "把当前文件路径插入终端"), Icon::TextExpand, Terminal, |a| {
                a.insert_reference_in_terminal()
            })
            .key(Char('t'), CTRL_ALT),
            // No key of its own: in a terminal, Ctrl+K belongs to the shell (delete to the end of the line) and Ctrl+L
            // clears the screen there already, as in Windows Terminal.
            Command::new("term.clear", l("Clear Terminal", "清空终端"), Icon::Dismiss, Terminal, |a| a.clear_terminal()).sep(),
            Command::new("term.close", l("Close Terminal Tab", "关闭终端标签"), Icon::DismissCircle, Terminal, |a| a.close_terminal()).label("Ctrl+Shift+W"),
        ]);
    } else {
        list.retain(|c| c.id != "view.terminal");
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

/// Whether a command can run now; while it can't, its keys go on to the view with the keyboard.
fn ready(app: &App, id: &str) -> bool {
    match id {
        "nav.nextTab" | "nav.prevTab" => app.uses_tabs(),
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
        app.show_quick_open(QuickOpenMode::All);
        ui.consume();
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
        // In text, Ctrl+Z is the text's own; in the editor, its undo first, then the last rollback or delete.
        (Key::Char('z'), CTRL) => {
            if in_text || (in_editor && app.viewer.canvas.can_undo()) {
                return;
            }
            ui.consume();
            app.undo_in_context();
            return;
        }
        // Delete acts on files only where files are selected.
        (Key::Delete, NONE) => {
            let in_list = app.focus == Some(ids::list()) || app.focus == Some(ids::tree());
            if in_list && !in_text {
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
    let Some(command) = list.iter().find(|c| c.matches(key, mods)) else { return };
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
            self.show_toast(if delta > 0 { l("No more changed files", "没有更多变更文件了") } else { l("Already at the first file", "已经是第一个文件") });
        }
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
