//! The popup layer: dims the window and floats the active popup near the top (Search Everywhere, Find in Files, Go
//! to Line, the keymap, the settings); dialogs and the Git graph have their own look.

use std::collections::HashMap;

use super::components::{self, ViewState};
use super::{dialog, git_graph};
use crate::app::commands::{commands, english_titles, Group, Shortcut};
use crate::app::keymap;
use crate::app::push_targets::RemoteBranchUse;
use crate::app::search::{QuickItem, QuickOpenMode};
use crate::ai_api::KeyPlace;
use crate::app::settings::{AiTool, AuthorAvatars, BranchDoubleClick, CodeCursor, Language, MessageStyle, ProjectOrder, ProjectPlace, SettingsSection, TerminalCursor};
use crate::app::{ids, App, MenuItem, Popup};
use crate::core::history::RefKind;
use crate::core::lang::l;
use crate::core::lf;
use crate::core::util::{file_name, relative_text};
use crate::geom::{Color, Point, Rect, Size};
use crate::icons::Icon;
use crate::input::{Event, Key, Modifiers};
use crate::paint::{ColorRun, Overflow, TextRequest, TextStyle, Weight};
use crate::platform::Platform;
use crate::text_field::{FieldOutcome, TextField};
use crate::ui::{layer, Align, Id, Ui};
use crate::widgets::{self, icon_button, scroll_area, ButtonKind};

pub fn popups(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform) {
    let Some(popup) = app.popup else { return };
    match popup {
        Popup::GitGraph => git_graph::git_graph(app, vs, ui, platform),
        Popup::Dialog => {
            // Asked from the Git graph, the question floats over it (#84).
            if app.graph_under_dialog {
                git_graph::git_graph(app, vs, ui, platform);
                if app.popup != Some(Popup::Dialog) {
                    return;
                }
            }
            dialog::dialog(app, vs, ui, platform)
        }
        _ => {
            let t = ui.theme;
            ui.with_layer(layer::POPUP, |ui| {
                let bounds = ui.bounds();
                ui.fill(bounds, Color::BLACK.alpha(0.22));
                let back = ui.block(Id::new("popup-back"), bounds);
                if back.pressed {
                    app.dismiss_popup(true);
                    return;
                }
                let width = match popup {
                    Popup::QuickOpen => 660.0,
                    Popup::GoToPath => 620.0,
                    Popup::FindInPath => 900.0,
                    Popup::GoToLine => 320.0,
                    Popup::Outline => 480.0,
                    Popup::Keymap => 720.0,
                    Popup::Settings => 660.0,
                    _ => 460.0,
                };
                let w = t.s(width).min(bounds.w - 48.0);
                let top = if popup == Popup::FindInPath { 56.0 } else { 90.0 };
                let room = Rect::new((bounds.w - w) / 2.0, top, w, (bounds.h - top - 24.0).max(100.0));
                match popup {
                    Popup::QuickOpen => quick_open(app, ui, platform, room),
                    Popup::GoToPath => go_to_path(app, ui, platform, room),
                    Popup::FindInPath => find_in_path(app, ui, platform, room),
                    Popup::GoToLine => go_to_line(app, ui, platform, room),
                    Popup::Outline => outline(app, ui, platform, room),
                    Popup::Keymap => keymap(app, vs, ui, platform, room),
                    Popup::Settings => settings(app, vs, ui, platform, room),
                    _ => {}
                }
            });
        }
    }
}

/// The panel of a popup: drawn and made to take the mouse.
fn panel(ui: &mut Ui, rect: Rect) {
    let t = ui.theme;
    components::popup_panel(ui, rect, t.s(14.0));
    ui.block(Id::new("popup-panel"), rect);
}

/// A key cap and what it does, in a popup's footer. Returns the x after it.
fn hint(ui: &mut Ui, x: f32, cy: f32, keys: &str, text: &str) -> f32 {
    let t = ui.theme;
    let caps = components::key_caps(ui, x, cy, keys, 10.0);
    let font = t.font(11.0);
    let w = ui.text_width(text, font).ceil();
    ui.label_with(Rect::new(caps.right() + t.s(4.0), cy - t.s(8.0), w + 1.0, t.s(16.0)), text, font, t.text3, Align::Left, Overflow::Clip);
    caps.right() + t.s(4.0) + w + t.s(14.0)
}

/// A small tab in a popup's header (All / Files / Actions). Returns (clicked, width).
fn scope_tab(ui: &mut Ui, id: Id, x: f32, cy: f32, title: &str, selected: bool) -> (bool, f32) {
    let t = ui.theme;
    let font = t.font_w(11.5, if selected { Weight::Semibold } else { Weight::Regular });
    let w = ui.text_width(title, font).ceil() + t.s(16.0);
    let r = Rect::new(x, cy - t.s(11.0), w, t.s(22.0));
    let hit = ui.interact(id, r);
    if selected {
        ui.round(r, t.s(5.0), t.chip);
    } else if hit.hovered {
        ui.round(r, t.s(5.0), t.hover);
    }
    ui.label_with(r, title, font, if selected { t.text } else { t.text2 }, Align::Center, Overflow::Clip);
    (hit.clicked, w)
}

fn scope_tab_width(ui: &mut Ui, title: &str, selected: bool) -> f32 {
    let t = ui.theme;
    ui.text_width(title, t.font_w(11.5, if selected { Weight::Semibold } else { Weight::Regular })).ceil() + t.s(16.0)
}

/// The query field of a popup, borderless in its header.
fn header_field(ui: &mut Ui, platform: &mut dyn Platform, field: &mut TextField, rect: Rect, placeholder: &str, size: f32) -> FieldOutcome {
    let t = ui.theme;
    let id = ids::popup_field();
    if !ui.has_focus(id) && ui.st.focus.is_none() {
        ui.focus(id);
    }
    let outcome = components::field_input(ui, platform, id, field);
    let focused = ui.has_focus(id);
    let r = ui.interact(id, rect);
    if r.hovered {
        ui.set_cursor(crate::paint::CursorIcon::Text);
    }
    field.draw_text(ui, id, rect, placeholder, t.font(size), focused, &r);
    outcome
}

// MARK: - Search Everywhere / Go to File


/// ⌘⇧G / Ctrl+Shift+G: a path typed in, the folders it could mean below it, Return going there.
fn go_to_path(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, room: Rect) {
    let t = ui.theme;
    let header_h = t.s(50.0);
    let row_h = t.s(24.0);
    let pad = t.s(6.0);
    let n = app.go_to_path.matches.len().min(8);
    let list_h = if n == 0 { 0.0 } else { n as f32 * row_h + pad * 2.0 };
    let rect = Rect::new(room.x, room.y, room.w, (header_h + 1.0 + list_h).min(room.h)).snapped(ui.painter.scale());
    panel(ui, rect);

    // The keys the field leaves to the list.
    if ui.has_focus(ids::popup_field()) {
        if let Some((key, mods)) = ui.key() {
            let handled = match key {
                Key::Down if mods.none() => {
                    app.go_to_path.move_pick(1);
                    true
                }
                Key::Up if mods.none() => {
                    app.go_to_path.move_pick(-1);
                    true
                }
                Key::Tab => {
                    if let Some(root) = app.selected.and_then(|id| app.project(id)).map(|p| p.url.clone()) {
                        app.go_to_path.complete(&root);
                    }
                    true
                }
                Key::Enter => {
                    app.commit_go_to_path();
                    true
                }
                Key::Escape => {
                    app.dismiss_popup(true);
                    true
                }
                _ => false,
            };
            if handled {
                ui.consume();
            }
        }
    }

    let header = Rect::new(rect.x, rect.y, rect.w, header_h);
    let cy = header.center().y;
    let icon = t.s(15.0);
    ui.icon(Icon::Folder, Rect::new(header.x + t.s(16.0), cy - icon / 2.0, icon, icon), t.text2);
    let fx = header.x + t.s(16.0) + icon + t.s(10.0);
    let field_rect = Rect::new(fx, cy - t.s(12.0), header.right() - t.s(16.0) - fx, t.s(24.0));
    let outcome = header_field(ui, platform, &mut app.go_to_path.field, field_rect,
                               &l("Path in this project — Tab completes, Return goes", "当前项目里的路径 — Tab 补全，回车跳转"), 15.0);
    match outcome {
        FieldOutcome::Changed => {
            if let Some(root) = app.selected.and_then(|id| app.project(id)).map(|p| p.url.clone()) {
                app.go_to_path.refresh(&root);
            }
        }
        FieldOutcome::Submit => {
            app.commit_go_to_path();
            return;
        }
        FieldOutcome::Cancel => {
            app.dismiss_popup(true);
            return;
        }
        _ => {}
    }

    if n == 0 {
        return;
    }
    ui.hline(rect.x, header.bottom(), rect.w, t.hairline);
    for (i, name) in app.go_to_path.matches.iter().take(8).enumerate() {
        let row = Rect::new(rect.x, header.bottom() + 1.0 + pad + i as f32 * row_h, rect.w, row_h);
        let picked = i == app.go_to_path.picked;
        if picked {
            ui.round(row.inset_xy(t.s(6.0), 0.0), t.s(5.0), t.accent.alpha(if t.dark { 0.16 } else { 0.10 }));
        }
        let s_icon = t.s(11.0);
        let folder = name.ends_with('/');
        ui.icon(if folder { Icon::Folder } else { Icon::Document },
                Rect::new(row.x + t.s(16.0), row.center().y - s_icon / 2.0, s_icon, s_icon), t.text3);
        ui.label_with(Rect::new(row.x + t.s(34.0), row.y, row.w - t.s(48.0), row.h),
                      name, t.font(12.0), if picked { t.text } else { t.text2 }, Align::Left, Overflow::EllipsisMiddle);
        let hit = ui.interact(Id::new("go-to-path-row").with(i), row);
        if hit.clicked {
            app.go_to_path.field.set_text(name);
            let root = app.selected.and_then(|id| app.project(id)).map(|p| p.url.clone());
            if let Some(root) = root {
                app.go_to_path.refresh(&root);
            }
            app.commit_go_to_path();
            return;
        }
    }
}

fn quick_open(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, room: Rect) {
    let t = ui.theme;
    let header_h = t.s(52.0);
    let footer_h = t.s(30.0);
    let row_h = t.s(30.0);
    let pad = t.s(6.0);
    let n = app.quick_open.items.len();
    let list_h = if n == 0 { t.s(76.0) } else { (n as f32 * row_h + pad * 2.0).min(t.s(440.0)) };
    // Git ▸ Merge…'s boxes (#133), over the footer.
    let options_h = if app.quick_open.scope == QuickOpenMode::Merge { t.s(34.0) + 1.0 } else { 0.0 };
    let h = (header_h + 1.0 + list_h + 1.0 + footer_h + options_h).min(room.h);
    let rect = Rect::new(room.x, room.y, room.w, h).snapped(ui.painter.scale());
    panel(ui, rect);
    let scope = app.quick_open.scope;

    // Keys the field leaves to the list: moving, opening, switching tabs.
    if ui.has_focus(ids::popup_field()) {
        if let Some((key, mods)) = ui.key() {
            let handled = match key {
                Key::Down if mods.none() => {
                    app.move_quick_selection(1);
                    true
                }
                Key::Up if mods.none() => {
                    app.move_quick_selection(-1);
                    true
                }
                Key::PageDown if mods.none() => {
                    app.move_quick_selection(10);
                    true
                }
                Key::PageUp if mods.none() => {
                    app.move_quick_selection(-10);
                    true
                }
                Key::Tab => {
                    app.cycle_quick_open_scope(if mods.shift { -1 } else { 1 });
                    true
                }
                _ => false,
            };
            if handled {
                ui.consume();
            }
        }
    }

    // The header: magnifier, field, spinner, scope tabs.
    let header = Rect::new(rect.x, rect.y, rect.w, header_h);
    let cy = header.center().y;
    let icon = t.s(16.0);
    ui.icon(Icon::Search, Rect::new(header.x + t.s(16.0), cy - icon / 2.0, icon, icon), t.text2);
    let mut right = header.right() - t.s(16.0);
    if matches!(scope, QuickOpenMode::All | QuickOpenMode::Files | QuickOpenMode::Actions) && !app.is_comparison_window() {
        let tabs = [(QuickOpenMode::All, l("All", "全部")), (QuickOpenMode::Files, l("Files", "文件")), (QuickOpenMode::Actions, l("Actions", "操作"))];
        let total: f32 = tabs.iter().map(|(s, title)| scope_tab_width(ui, title, *s == scope)).sum::<f32>() + t.s(2.0) * 2.0;
        let mut x = right - total;
        right = x - t.s(10.0);
        for (s, title) in tabs {
            let (clicked, w) = scope_tab(ui, Id::new("scope").with(title.as_str()), x, cy, &title, s == scope);
            if clicked {
                app.set_quick_open_scope(s);
                app.focus_request = Some(ids::popup_field());
            }
            x += w + t.s(2.0);
        }
    }
    if scope == QuickOpenMode::Merge {
        let branch = app.quick_open.merge_target.clone();
        let target = lf!("Merge into {branch}", "合并到 {branch}");
        let font = t.font_w(12.0, Weight::Semibold);
        let w = ui.text_width(&target, font).ceil().min(rect.w * 0.4);
        ui.label_with(Rect::new(right - w, header.y, w + 1.0, header.h), &target, font, t.text2, Align::Left, Overflow::EllipsisMiddle);
        right -= w + t.s(12.0);
    }
    if let (QuickOpenMode::RemoteBranches, RemoteBranchUse::Push { local }) = (scope, &app.quick_open.remote_use) {
        let title = lf!("Push {local} to", "推送 {local} 到");
        let font = t.font_w(12.0, Weight::Semibold);
        let w = ui.text_width(&title, font).ceil().min(rect.w * 0.4);
        ui.label_with(Rect::new(right - w, header.y, w + 1.0, header.h), &title, font, t.text2, Align::Left, Overflow::EllipsisMiddle);
        right -= w + t.s(12.0);
    }
    if app.quick_open.is_indexing {
        components::spinner(ui, crate::geom::Point::new(right - t.s(8.0), cy), t.s(6.0), t.text3);
        right -= t.s(24.0);
    }
    let placeholder = match scope {
        QuickOpenMode::All => l("Search files and actions", "搜索文件和操作"),
        QuickOpenMode::Files => l("Go to file — try abbreviations like \"mavm\"", "查找文件 — 支持缩写，例如 mavm"),
        QuickOpenMode::Actions => l("Find an action", "查找操作"),
        QuickOpenMode::Recent => l("Recent files", "最近的文件"),
        QuickOpenMode::Branches => l("Compare the working tree with a branch, tag or commit", "将工作区与分支、标签或提交比较"),
        QuickOpenMode::Stashes => l("Stashes", "Stash 列表"),
        QuickOpenMode::Merge => l("Pick a branch to merge", "选择要合并的分支"),
        QuickOpenMode::RemoteBranches if app.quick_open.remote_use == RemoteBranchUse::Pull => l("Pick the remote branch to pull", "选择要拉取的远程分支"),
        QuickOpenMode::RemoteBranches => l("Pick a remote branch", "选择远程分支"),
    };
    let fx = header.x + t.s(16.0) + icon + t.s(10.0);
    let field_rect = Rect::new(fx, cy - t.s(12.0), (right - fx).max(t.s(60.0)), t.s(24.0));
    let outcome = header_field(ui, platform, &mut app.quick_open.field, field_rect, &placeholder, 16.0);
    match outcome {
        FieldOutcome::Changed => app.update_quick_open(),
        FieldOutcome::Submit => {
            app.activate_quick_item(None);
            return;
        }
        FieldOutcome::Cancel => {
            app.dismiss_popup(true);
            return;
        }
        _ => {}
    }
    ui.hline(rect.x, header.bottom(), rect.w, t.hairline);

    // The list.
    let list = Rect::new(rect.x, header.bottom() + 1.0, rect.w, h - header_h - footer_h - options_h - 2.0);
    if n == 0 {
        let text = match scope {
            QuickOpenMode::Branches | QuickOpenMode::Merge | QuickOpenMode::RemoteBranches if app.quick_open.is_indexing => l("Reading branches…", "正在读取分支…"),
            QuickOpenMode::Branches | QuickOpenMode::Merge => l("No branches · type a commit hash", "没有分支 · 可输入提交哈希"),
            QuickOpenMode::RemoteBranches if app.quick_open.remote_use == RemoteBranchUse::Pull => {
                l("No such remote branch · one made just now shows after a fetch", "没有这个远程分支 · 刚新建的要先获取一次")
            }
            QuickOpenMode::RemoteBranches => l("Not a valid branch name", "不是有效的分支名"),
            QuickOpenMode::Stashes if app.quick_open.is_indexing => l("Reading stashes…", "正在读取 stash…"),
            QuickOpenMode::Stashes if app.quick_open.field.text.is_empty() => l("No stashes", "没有 stash"),
            _ if app.quick_open.is_indexing => l("Indexing files…", "正在索引文件…"),
            _ if app.quick_open.field.text.is_empty() => l("Type to search", "输入以搜索"),
            _ => l("Nothing found", "没有找到"),
        };
        ui.label_with(list, &text, t.font(12.5), t.text3, Align::Center, Overflow::Ellipsis);
    } else {
        let content = n as f32 * row_h + pad * 2.0;
        let q = &mut app.quick_open;
        if std::mem::take(&mut q.reveal) {
            q.scroll.reveal(pad + q.selected as f32 * row_h - pad, row_h + pad * 2.0, list.h);
        }
        scroll_area(ui, Id::new("quick-scroll"), list, content, &mut q.scroll);
        let offset = q.scroll.offset;
        let selected = q.selected;
        let items = q.items.clone();
        let current = app.selected;
        let mut activate = None;
        ui.clipped(list, |ui| {
            let first = ((offset - pad) / row_h).floor().max(0.0) as usize;
            let last = (((offset + list.h - pad) / row_h).ceil().max(0.0) as usize).min(n);
            for (i, item) in items.iter().enumerate().take(last).skip(first) {
                let row = Rect::new(list.x, list.y + pad + i as f32 * row_h - offset, list.w, row_h);
                let r = ui.interact(Id::new("quick-row").with(i), row);
                if i == selected {
                    ui.round(row.inset_xy(t.s(6.0), 0.0), t.s(7.0), t.selection);
                } else if r.hovered {
                    ui.round(row.inset_xy(t.s(6.0), 0.0), t.s(7.0), t.hover.alpha(0.6));
                }
                quick_row(app, ui, item, row.inset_xy(t.s(12.0), 0.0), current);
                if r.clicked {
                    activate = Some(i);
                }
            }
        });
        if let Some(i) = activate {
            app.activate_quick_item(Some(i));
            return;
        }
    }

    // The footer.
    let footer = Rect::new(rect.x, rect.bottom() - footer_h, rect.w, footer_h);
    ui.hline(rect.x, footer.y - 1.0, rect.w, t.hairline);
    if scope == QuickOpenMode::Merge {
        let row = Rect::new(rect.x, footer.y - options_h, rect.w, options_h - 1.0);
        ui.hline(rect.x, row.y - 1.0, rect.w, t.hairline);
        merge_options_row(app, ui, row);
    }
    let fcy = footer.center().y;
    let mut x = footer.x + t.s(14.0);
    x = hint(ui, x, fcy, "↑↓", &l("Navigate", "选择"));
    let tip = match scope {
        QuickOpenMode::Merge => {
            x = hint(ui, x, fcy, "Enter", &l("Merge", "合并"));
            l("Or type a tag or a commit", "也可输入标签或提交哈希")
        }
        QuickOpenMode::Branches => {
            x = hint(ui, x, fcy, "Enter", &l("Compare", "比较"));
            l("Branches compare from where they forked from HEAD · or type a commit", "分支从与 HEAD 的分叉点开始比较 · 也可输入提交哈希")
        }
        QuickOpenMode::RemoteBranches => {
            x = hint(ui, x, fcy, "Enter", &l("Choose", "确定"));
            if app.quick_open.remote_use == RemoteBranchUse::Pull {
                l("Branches as of the last fetch", "以上次获取到的分支为准")
            } else {
                l("Or type a new branch’s name", "也可输入新分支的名字")
            }
        }
        QuickOpenMode::Stashes => {
            x = hint(ui, x, fcy, "Enter", &l("View", "查看"));
            l("Apply, pop or drop it from the bar over the list", "在列表上方的横条里应用、弹出或删除")
        }
        _ => {
            x = hint(ui, x, fcy, "Enter", &l("Open", "打开"));
            if app.is_comparison_window() {
                // Only actions to find there (#135).
                String::new()
            } else {
                x = hint(ui, x, fcy, "Tab", &l("Switch tab", "切换标签"));
                l("Tip: add :42 to jump to a line", "提示：末尾加 :42 可直接跳到该行")
            }
        }
    };
    let tw = (footer.right() - t.s(14.0) - x).max(0.0);
    ui.label_with(Rect::new(x, footer.y, tw, footer.h), &tip, t.font(11.0), t.text3, Align::Right, Overflow::Ellipsis);
}

/// Git ▸ Merge…'s boxes (#133), as git's own options. The ones another decides are ticked or not, and dimmed.
fn merge_options_row(app: &mut App, ui: &mut Ui, row: Rect) {
    let t = ui.theme;
    let o = app.quick_open.merge_options;
    let boxes = [
        (l("No fast-forward", "不快进"), "--no-ff", o.shows_no_fast_forward(), o.no_fast_forward_applies()),
        (l("Squash", "压缩"), "--squash", o.squash, true),
        (l("Don't commit", "不自动提交"), "--no-commit", o.shows_no_commit(), o.no_commit_applies()),
    ];
    let font = t.font(12.0);
    let flag_font = t.mono(10.5);
    let mut x = row.x + t.s(16.0);
    for (i, (title, flag, on, enabled)) in boxes.into_iter().enumerate() {
        let tw = ui.text_width(&title, font).ceil();
        let fw = ui.text_width(flag, flag_font).ceil();
        let w = t.s(16.0) + t.s(6.0) + tw + t.s(6.0) + fw;
        let hit = ui.interact(Id::new("merge-option").with(i), Rect::new(x, row.y, w, row.h));
        let check = if on { widgets::Check::On } else { widgets::Check::Off };
        widgets::draw_checkbox(ui, Rect::new(x, row.y, t.s(16.0), row.h), check, enabled, hit.hovered && enabled);
        let alpha = if enabled { 1.0 } else { 0.45 };
        let lx = x + t.s(22.0);
        ui.label_with(Rect::new(lx, row.y, tw + 1.0, row.h), &title, font, t.text.alpha(alpha), Align::Left, Overflow::Clip);
        ui.label_with(Rect::new(lx + tw + t.s(6.0), row.y, fw + 1.0, row.h), flag, flag_font, t.text3.alpha(alpha), Align::Left, Overflow::Clip);
        if hit.clicked && enabled {
            let options = &mut app.quick_open.merge_options;
            match i {
                0 => options.no_fast_forward = !options.no_fast_forward,
                1 => options.squash = !options.squash,
                _ => options.no_commit = !options.no_commit,
            }
            app.focus_request = Some(ids::popup_field());
        }
        x += w + t.s(18.0);
    }
}

/// A command's name, and beside it the English one where a search found it by that.
fn command_name(ui: &mut Ui, rect: Rect, title: &str, english: Option<&str>) {
    let t = ui.theme;
    let font = t.font(13.0);
    ui.label(rect, title, font, t.text);
    let after = ui.text_width(title, font).ceil() + t.s(9.0);
    if let Some(name) = english.filter(|_| rect.w - after > t.s(20.0)) {
        let beside = Rect::new(rect.x + after, rect.y, rect.w - after, rect.h);
        ui.label(beside, &name.replace('…', ""), t.font(11.5), t.text3);
    }
}

fn quick_row(app: &App, ui: &mut Ui, item: &QuickItem, rect: Rect, current: Option<crate::app::project::ProjectId>) {
    let t = ui.theme;
    let cy = rect.center().y;
    let gap = t.s(9.0);
    let slot = t.s(18.0);
    let small_icon = |ui: &mut Ui, icon: Icon, color: Color| {
        let s = t.s(14.0);
        ui.icon(icon, Rect::new(rect.x + (slot - s) / 2.0, cy - s / 2.0, s, s), color);
    };
    let mut right = rect.right();
    match item {
        QuickItem::File { project, path, positions, kind } => {
            components::file_icon(ui, Rect::new(rect.x, rect.y, slot, rect.h), path, 13.0);
            if let Some(k) = kind {
                let w = t.s(12.0);
                ui.label_with(Rect::new(right - w, rect.y, w, rect.h), k.letter(), t.font_w(10.5, Weight::Bold), t.status(Some(*k)), Align::Center, Overflow::Clip);
                right -= w + t.s(6.0);
            }
            if Some(*project) != current {
                if let Some(owner) = app.project(*project) {
                    let w = ui.text_width(&owner.name, t.font(10.5)).ceil().min(t.s(140.0));
                    ui.label_with(Rect::new(right - w, rect.y, w + 1.0, rect.h), &owner.name, t.font(10.5), t.text3, Align::Left, Overflow::Ellipsis);
                    right -= w + t.s(6.0);
                }
            }
            let name = file_name(path);
            let x = rect.x + slot + gap;
            let font = t.font(13.0);
            let nw = ui.text_width(name, font).ceil().min((right - x).max(0.0));
            components::fuzzy_label(ui, Rect::new(x, rect.y, nw + 1.0, rect.h), name, positions, path.len() - name.len(), t.status(*kind), font, Overflow::EllipsisMiddle);
            let directory = path.rfind('/').map(|i| &path[..i]).unwrap_or("");
            let dx = x + nw + gap;
            if !directory.is_empty() && right - dx > t.s(20.0) {
                components::fuzzy_label(ui, Rect::new(dx, rect.y, right - dx - t.s(6.0), rect.h), directory, positions, 0, t.text3, t.font(11.5), Overflow::EllipsisMiddle);
            }
        }
        QuickItem::Action { title, english, shortcut, icon, .. } => {
            small_icon(ui, *icon, t.text2);
            if !shortcut.is_empty() {
                let w = components::key_caps_width(ui, shortcut, 11.0);
                components::key_caps(ui, right - w, cy, shortcut, 11.0);
                right -= w + t.s(6.0);
            }
            let x = rect.x + slot + gap;
            command_name(ui, Rect::new(x, rect.y, (right - x).max(0.0), rect.h), title, english.as_deref());
        }
        QuickItem::Script { title, english, .. } => {
            small_icon(ui, Icon::Play, t.text2);
            let x = rect.x + slot + gap;
            command_name(ui, Rect::new(x, rect.y, (right - x).max(0.0), rect.h), title, english.as_deref());
        }
        QuickItem::Ref { r, positions } => {
            let icon = match r.kind {
                RefKind::Tag => Icon::Tag,
                RefKind::Remote => Icon::Cloud,
                RefKind::Local => Icon::Branch,
            };
            small_icon(ui, icon, t.text2);
            let date = relative_text(r.date);
            let dw = ui.text_width(&date, t.font(11.0)).ceil();
            ui.label_with(Rect::new(right - dw, rect.y, dw + 1.0, rect.h), &date, t.font(11.0), t.text3, Align::Left, Overflow::Clip);
            right -= dw + t.s(6.0);
            let x = rect.x + slot + gap;
            let font = t.font(13.0);
            let current_label = l("current", "当前");
            let cw = if r.is_head { ui.text_width(&current_label, t.font_w(10.5, Weight::Semibold)).ceil() + gap } else { 0.0 };
            let nw = ui.text_width(&r.short_name, font).ceil().min((right - x - cw).max(0.0));
            components::fuzzy_label(ui, Rect::new(x, rect.y, nw + 1.0, rect.h), &r.short_name, positions, 0, t.text, font, Overflow::EllipsisMiddle);
            if r.is_head {
                ui.label(Rect::new(x + nw + gap, rect.y, cw, rect.h), &current_label, t.font_w(10.5, Weight::Semibold), t.added);
            }
        }
        QuickItem::Revision(text) => {
            small_icon(ui, Icon::Code, t.text2);
            let x = rect.x + slot + gap;
            let title = if app.quick_open.scope == QuickOpenMode::Merge {
                lf!("Merge “{text}”", "合并“{text}”")
            } else {
                lf!("Compare with commit “{text}”", "与提交“{text}”比较")
            };
            ui.label(Rect::new(x, rect.y, (right - x).max(0.0), rect.h), &title, t.font(13.0), t.text);
        }
        QuickItem::NewRemoteBranch(target) => {
            small_icon(ui, Icon::Add, t.accent);
            let x = rect.x + slot + gap;
            let (font, small) = (t.font(13.0), t.font_w(10.5, Weight::Semibold));
            let (name, label) = (target.name(), l("new branch", "新分支"));
            let lw = ui.text_width(&label, small).ceil() + gap;
            let nw = ui.text_width(&name, font).ceil().min((right - x - lw).max(0.0));
            ui.label_with(Rect::new(x, rect.y, nw + 1.0, rect.h), &name, font, t.text, Align::Left, Overflow::EllipsisMiddle);
            ui.label(Rect::new(x + nw + gap, rect.y, lw, rect.h), &label, small, t.accent);
        }
        QuickItem::Stash { entry, positions } => {
            small_icon(ui, Icon::Archive, t.text2);
            let date = relative_text(entry.date);
            let dw = ui.text_width(&date, t.font(11.0)).ceil();
            ui.label_with(Rect::new(right - dw, rect.y, dw + 1.0, rect.h), &date, t.font(11.0), t.text3, Align::Left, Overflow::Clip);
            right -= dw + t.s(6.0);
            let x = rect.x + slot + gap;
            let font = t.font(13.0);
            let title = entry.title();
            let nw = ui.text_width(title, font).ceil().min((right - x).max(0.0));
            components::fuzzy_label(ui, Rect::new(x, rect.y, nw + 1.0, rect.h), title, positions, 0, t.text, font, Overflow::Ellipsis);
            let mut parts = Vec::new();
            if let Some(b) = entry.branch() {
                parts.push(lf!("on {b}", "在 {b}"));
            }
            if entry.untracked.is_some() {
                parts.push(l("with new files", "含新文件"));
            }
            let dx = x + nw + gap;
            if !parts.is_empty() && right - dx > t.s(20.0) {
                ui.label(Rect::new(dx, rect.y, right - dx - t.s(6.0), rect.h), &parts.join(" · "), t.font(11.5), t.text3);
            }
        }
        QuickItem::StashChanges { count } => {
            small_icon(ui, Icon::ArrowDownload, t.accent);
            let x = rect.x + slot + gap;
            let title = l("Stash Local Changes…", "Stash 本地改动…");
            let font = t.font(13.0);
            let w = ui.text_width(&title, font).ceil();
            ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &title, font, t.text, Align::Left, Overflow::Clip);
            let files = if *count == 1 { l("1 file", "1 个文件") } else { lf!("{count} files", "{count} 个文件") };
            ui.label(Rect::new(x + w + gap, rect.y, (right - x - w - gap).max(0.0), rect.h), &files, t.font(11.5), t.text3);
        }
    }
}

// MARK: - Find in Files

fn find_in_path(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, room: Rect) {
    let t = ui.theme;
    let h = t.s(640.0).min(room.h);
    let rect = Rect::new(room.x, room.y, room.w, h).snapped(ui.painter.scale());
    panel(ui, rect);
    let row_h = t.s(24.0);
    let pad = t.s(4.0);

    if ui.has_focus(ids::popup_field()) || ui.has_focus(Id::new("find-mask")) {
        if let Some((key, mods)) = ui.key() {
            let delta = match key {
                Key::Down if mods.none() => Some(1),
                Key::Up if mods.none() => Some(-1),
                Key::PageDown if mods.none() => Some(10),
                Key::PageUp if mods.none() => Some(-10),
                _ => None,
            };
            if let Some(d) = delta {
                ui.consume();
                app.move_find_selection(d);
            }
        }
    }

    // The query and the options.
    let header = Rect::new(rect.x, rect.y, rect.w, t.s(52.0));
    let cy = header.center().y;
    let icon = t.s(16.0);
    ui.icon(Icon::Search, Rect::new(header.x + t.s(16.0), cy - icon / 2.0, icon, icon), t.text2);
    let options = [
        ("Aa", l("Match case", "区分大小写"), app.find_in_path.options.case_sensitive),
        ("W", l("Whole words", "全词匹配"), app.find_in_path.options.whole_word),
        (".*", l("Regular expression", "正则表达式"), app.find_in_path.options.regex),
    ];
    let ow = t.s(28.0);
    let mut x = header.right() - t.s(16.0) - (ow * 3.0 + t.s(10.0) * 2.0);
    let options_x = x;
    for (i, (label, tip, on)) in options.iter().enumerate() {
        let b = Rect::new(x, cy - t.s(12.0), ow, t.s(24.0));
        let r = ui.interact(Id::new("find-option").with(i), b);
        ui.round(b, t.s(6.0), if *on { t.selection } else if r.hovered { t.hover.over(t.chip) } else { t.chip });
        ui.label_with(b, label, t.mono(12.0).weight(Weight::Semibold), if *on { t.accent } else { t.text2 }, Align::Center, Overflow::Clip);
        ui.tooltip(&r, tip);
        if r.clicked {
            let o = &mut app.find_in_path.options;
            match i {
                0 => o.case_sensitive = !o.case_sensitive,
                1 => o.whole_word = !o.whole_word,
                _ => o.regex = !o.regex,
            }
            app.search_in_files();
            app.focus_request = Some(ids::popup_field());
        }
        x += ow + t.s(10.0);
    }
    let fx = header.x + t.s(16.0) + icon + t.s(10.0);
    let field_rect = Rect::new(fx, cy - t.s(12.0), (options_x - t.s(10.0) - fx).max(t.s(60.0)), t.s(24.0));
    match header_field(ui, platform, &mut app.find_in_path.field, field_rect, &l("Find in files", "在文件中查找"), 16.0) {
        FieldOutcome::Changed => app.find_in_path_changed(),
        FieldOutcome::Submit => {
            app.activate_find_hit();
            return;
        }
        FieldOutcome::Cancel => {
            app.dismiss_popup(true);
            return;
        }
        _ => {}
    }

    // The file mask, the scope and the count.
    let bar = Rect::new(rect.x + t.s(16.0), header.bottom(), rect.w - t.s(32.0), t.s(24.0));
    let mask = Rect::new(bar.x, bar.y, t.s(190.0), bar.h);
    ui.round(mask, t.s(6.0), t.chip);
    let mi = t.s(12.0);
    ui.icon(Icon::Document, Rect::new(mask.x + t.s(8.0), mask.center().y - mi / 2.0, mi, mi), t.text3);
    let mask_id = Id::new("find-mask");
    let outcome = components::field_input(ui, platform, mask_id, &mut app.find_in_path.mask);
    let inner = mask.inset_by(t.s(8.0) + mi + t.s(5.0), 0.0, t.s(8.0), 0.0);
    let focused = ui.has_focus(mask_id);
    let r = ui.interact(mask_id, inner);
    app.find_in_path.mask.draw_text(ui, mask_id, inner, &l("File mask, e.g. *.kt", "文件过滤，例如 *.kt"), t.font(12.0), focused, &r);
    match outcome {
        FieldOutcome::Submit | FieldOutcome::Changed => app.find_in_path_changed(),
        FieldOutcome::Cancel => {
            app.dismiss_popup(true);
            return;
        }
        _ => {}
    }
    let mut x = mask.right() + t.s(10.0);
    if app.projects.len() > 1 {
        let all = app.find_in_path.all_projects;
        let (a, w) = scope_tab(ui, Id::new("find-this"), x, bar.center().y, &l("This Project", "当前项目"), !all);
        x += w + t.s(2.0);
        let (b, _) = scope_tab(ui, Id::new("find-all"), x, bar.center().y, &l("All Projects", "所有项目"), all);
        if a || b {
            app.find_in_path.all_projects = b;
            app.search_in_files();
            app.focus_request = Some(ids::popup_field());
        }
    }
    let f = &app.find_in_path;
    let summary = if let Some(e) = &f.error {
        e.clone()
    } else if f.hits.is_empty() {
        String::new()
    } else {
        let count = if f.truncated { format!("{}+", f.hits.len()) } else { f.hits.len().to_string() };
        let files = f.file_count;
        match (f.hits.len() == 1 && !f.truncated, files == 1) {
            (true, _) => l("1 match in 1 file", "1 个文件中有 1 处匹配"),
            (false, true) => lf!("{count} matches in 1 file", "1 个文件中有 {count} 处匹配"),
            (false, false) => lf!("{count} matches in {files} files", "{files} 个文件中有 {count} 处匹配"),
        }
    };
    let sw = ui.text_width(&summary, t.font(11.5)).ceil();
    ui.label_with(Rect::new(bar.right() - sw, bar.y, sw + 1.0, bar.h), &summary, t.font(11.5), if f.error.is_some() { t.removed } else { t.text3 }, Align::Left, Overflow::Clip);
    if f.is_searching {
        components::spinner(ui, crate::geom::Point::new(bar.right() - sw - t.s(14.0), bar.center().y), t.s(6.0), t.text3);
    }

    // The hits.
    let list_top = bar.bottom() + t.s(10.0);
    ui.hline(rect.x, list_top, rect.w, t.hairline);
    let list = Rect::new(rect.x, list_top + 1.0, rect.w, t.s(236.0).min(rect.h * 0.4));
    let n = app.find_in_path.hits.len();
    let content = n as f32 * row_h + pad * 2.0;
    {
        let f = &mut app.find_in_path;
        if std::mem::take(&mut f.reveal) {
            f.scroll.reveal(f.selected as f32 * row_h, row_h + pad * 2.0, list.h);
        }
        scroll_area(ui, Id::new("find-scroll"), list, content, &mut f.scroll);
    }
    let offset = app.find_in_path.scroll.offset;
    let selected = app.find_in_path.selected;
    let all_projects = app.find_in_path.all_projects && app.projects.len() > 1;
    let mut pick = None;
    let mut open = false;
    ui.clipped(list, |ui| {
        let first = ((offset - pad) / row_h).floor().max(0.0) as usize;
        let last = (((offset + list.h - pad) / row_h).ceil().max(0.0) as usize).min(n);
        for i in first..last {
            let hit = &app.find_in_path.hits[i];
            let row = Rect::new(list.x, list.y + pad + i as f32 * row_h - offset, list.w, row_h);
            let r = ui.interact(Id::new("find-row").with(i), row);
            if i == selected {
                ui.round(row.inset_xy(t.s(6.0), 0.0), t.s(6.0), t.selection);
            } else if r.hovered {
                ui.round(row.inset_xy(t.s(6.0), 0.0), t.s(6.0), t.hover.alpha(0.6));
            }
            let inner = row.inset_xy(t.s(14.0), 0.0);
            let mut right = inner.right();
            let line = hit.line.to_string();
            let lw = t.s(34.0).max(ui.text_width(&line, t.mono(11.0)).ceil());
            ui.label_with(Rect::new(right - lw, row.y, lw, row.h), &line, t.mono(11.0), t.text3, Align::Right, Overflow::Clip);
            right -= lw + t.s(10.0);
            let name = file_name(&hit.path);
            let nw = ui.text_width(name, t.font(11.5)).ceil().min(t.s(240.0));
            ui.label_with(Rect::new(right - nw, row.y, nw + 1.0, row.h), name, t.font(11.5), t.text2, Align::Right, Overflow::EllipsisMiddle);
            right -= nw + t.s(10.0);
            if all_projects {
                if let Some(p) = app.project(hit.project) {
                    let pw = ui.text_width(&p.name, t.font(10.5)).ceil().min(t.s(120.0));
                    ui.label_with(Rect::new(right - pw, row.y, pw + 1.0, row.h), &p.name, t.font(10.5), t.text3, Align::Left, Overflow::Ellipsis);
                    right -= pw + t.s(10.0);
                }
            }
            snippet(ui, Rect::new(inner.x, row.y, (right - inner.x).max(0.0), row.h), &hit.text, hit.found.clone());
            ui.tooltip(&r, &hit.path);
            if r.pressed {
                pick = Some(i);
                open = r.double_clicked;
            }
        }
    });
    if let Some(i) = pick {
        app.select_find_hit(i);
        app.focus_request = Some(ids::popup_field());
        if open {
            app.activate_find_hit();
            return;
        }
    }

    // The preview.
    let path_bar = Rect::new(rect.x, list.bottom(), rect.w, t.s(26.0));
    ui.hline(rect.x, path_bar.y, rect.w, t.hairline);
    ui.fill(path_bar.inset_by(1.0, 1.0, 1.0, 0.0), t.panel.alpha(0.6));
    if !app.find_in_path.preview_path.is_empty() {
        let path = app.find_in_path.preview_path.clone();
        components::file_icon(ui, Rect::new(path_bar.x + t.s(12.0), path_bar.y, t.s(14.0), path_bar.h), &path, 11.0);
        ui.label_with(
            Rect::new(path_bar.x + t.s(32.0), path_bar.y, path_bar.w - t.s(44.0), path_bar.h),
            &path,
            t.font(11.5),
            t.text2,
            Align::Left,
            Overflow::EllipsisMiddle,
        );
    }
    let footer_h = t.s(30.0);
    let preview = Rect::new(rect.x + 1.0, path_bar.bottom(), rect.w - 2.0, rect.bottom() - footer_h - 1.0 - path_bar.bottom());
    if app.find_in_path.preview.document().is_some() && preview.h > 10.0 {
        let actions = app.find_in_path.preview.show(ui, Id::new("find-preview"), preview, false);
        let _ = actions;
    } else {
        ui.fill(preview, t.window);
        let text = if app.find_in_path.field.text.chars().count() < 2 {
            l("Type at least two characters", "至少输入两个字符")
        } else if app.find_in_path.is_searching {
            String::new()
        } else {
            l("No matches", "没有匹配项")
        };
        ui.label_with(preview, &text, t.font(12.5), t.text3, Align::Center, Overflow::Ellipsis);
    }
    let footer = Rect::new(rect.x, rect.bottom() - footer_h, rect.w, footer_h);
    ui.hline(rect.x, footer.y - 1.0, rect.w, t.hairline);
    let fcy = footer.center().y;
    let mut x = footer.x + t.s(14.0);
    x = hint(ui, x, fcy, "↑↓", &l("Navigate", "选择"));
    x = hint(ui, x, fcy, "Enter", &l("Open in viewer", "在查看器中打开"));
    hint(ui, x, fcy, "Esc", &l("Close", "关闭"));
}

/// One hit's line: the match highlighted, what comes before it trimmed so it shows.
fn snippet(ui: &mut Ui, rect: Rect, text: &str, found: Option<std::ops::Range<usize>>) {
    let t = ui.theme;
    let font = t.code_font().size(12.0 * t.scale);
    let text: String = text.chars().take(400).collect();
    let mut runs = vec![ColorRun { range: 0..text.len() as u32, color: t.text2 }];
    if let Some(f) = found.filter(|f| f.end <= text.len() && text.is_char_boundary(f.start) && text.is_char_boundary(f.end)) {
        runs.push(ColorRun { range: f.start as u32..f.end as u32, color: t.text });
        // The match's own background.
        let mut style = TextStyle::new(font);
        style.max_width = Some(rect.w.max(1.0));
        style.overflow = Overflow::Ellipsis;
        let layout = ui.layout(TextRequest { text: std::sync::Arc::from(text.as_str()), style, runs: runs.clone(), bold_ranges: Vec::new() });
        let y = rect.y + ((rect.h - layout.size().h) / 2.0).round();
        for r in layout.range_rects(f.clone()) {
            ui.round(Rect::new(rect.x + r.x, y + r.y, r.w, r.h), t.s(2.0), Color::hexa(0xE8B339, 0.38));
        }
        ui.draw_layout(&layout, rect, t.text2, Align::Left);
        return;
    }
    ui.label_runs(rect, &text, font, t.text2, runs);
}

// MARK: - Go to Line

fn go_to_line(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, room: Rect) {
    let t = ui.theme;
    let rect = Rect::new(room.x, room.y, room.w, t.s(48.0)).snapped(ui.painter.scale());
    panel(ui, rect);
    let total = app.viewer.document().map(|d| d.right.len()).unwrap_or(0);
    let cy = rect.center().y;
    let icon = t.s(15.0);
    ui.icon(Icon::ArrowRight, Rect::new(rect.x + t.s(16.0), cy - icon / 2.0, icon, icon), t.text2);
    let fx = rect.x + t.s(16.0) + icon + t.s(10.0);
    let field = Rect::new(fx, cy - t.s(11.0), rect.right() - t.s(16.0) - fx, t.s(22.0));
    match header_field(ui, platform, &mut app.go_to_line, field, &lf!("Line number (1–{total})", "行号 (1–{total})"), 15.0) {
        FieldOutcome::Submit => {
            let text = app.go_to_line.text.clone();
            let digits = text.split(':').next().unwrap_or(&text).trim().to_string();
            app.dismiss_popup(false);
            if let Ok(line) = digits.parse::<usize>() {
                app.viewer.reveal_shown(line);
            }
            app.focus_viewer();
        }
        FieldOutcome::Cancel => app.dismiss_popup(true),
        _ => {}
    }
}

// MARK: - Outline

/// The headings of the Markdown file on screen, indented by level: typing narrows the list, Enter goes to the one
/// picked (#42). It opens on the heading the reader is in.
fn outline(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, room: Rect) {
    let t = ui.theme;
    let header_h = t.s(48.0);
    let footer_h = t.s(30.0);
    let row_h = t.s(28.0);
    let pad = t.s(6.0);
    let n = app.outline.shown.len();
    let list_h = if n == 0 { t.s(64.0) } else { (n as f32 * row_h + pad * 2.0).min(t.s(440.0)) };
    let h = (header_h + 1.0 + list_h + 1.0 + footer_h).min(room.h);
    let rect = Rect::new(room.x, room.y, room.w, h).snapped(ui.painter.scale());
    panel(ui, rect);

    // Keys the field leaves to the list.
    if ui.has_focus(ids::popup_field()) {
        if let Some((key, mods)) = ui.key() {
            let step = match key {
                Key::Down if mods.none() => Some(1),
                Key::Up if mods.none() => Some(-1),
                Key::PageDown if mods.none() => Some(10),
                Key::PageUp if mods.none() => Some(-10),
                _ => None,
            };
            if let Some(step) = step {
                ui.consume();
                app.move_outline_selection(step);
            }
        }
    }

    let header = Rect::new(rect.x, rect.y, rect.w, header_h);
    let cy = header.center().y;
    let icon = t.s(15.0);
    ui.icon(Icon::TextBulletListTree, Rect::new(header.x + t.s(16.0), cy - icon / 2.0, icon, icon), t.text2);
    let fx = header.x + t.s(16.0) + icon + t.s(10.0);
    let field = Rect::new(fx, cy - t.s(11.0), header.right() - t.s(16.0) - fx, t.s(22.0));
    match header_field(ui, platform, &mut app.outline.field, field, &l("Go to heading", "跳到标题"), 15.0) {
        FieldOutcome::Changed => app.filter_outline(),
        FieldOutcome::Submit => {
            app.go_to_outline_entry(None);
            return;
        }
        FieldOutcome::Cancel => {
            app.dismiss_popup(true);
            return;
        }
        _ => {}
    }
    ui.hline(rect.x, header.bottom(), rect.w, t.hairline);

    let list = Rect::new(rect.x, header.bottom() + 1.0, rect.w, h - header_h - footer_h - 2.0);
    if n == 0 {
        let text = if app.outline.entries.is_empty() { l("No headings in this file", "这个文件里没有标题") } else { l("No heading matches", "没有匹配的标题") };
        ui.label_with(list, &text, t.font(12.5), t.text3, Align::Center, Overflow::Ellipsis);
    } else {
        let content = n as f32 * row_h + pad * 2.0;
        let o = &mut app.outline;
        if std::mem::take(&mut o.reveal) {
            o.scroll.reveal(pad + o.selected as f32 * row_h - pad, row_h + pad * 2.0, list.h);
        }
        scroll_area(ui, Id::new("outline-scroll"), list, content, &mut o.scroll);
        let offset = o.scroll.offset;
        // Filtered, the list is flat: what is left of a level says little.
        let filtered = !o.field.text.trim().is_empty();
        let top = o.entries.iter().map(|entry| entry.level).min().unwrap_or(1);
        let mut go = None;
        ui.clipped(list, |ui| {
            let first = ((offset - pad) / row_h).floor().max(0.0) as usize;
            let last = (((offset + list.h - pad) / row_h).ceil().max(0.0) as usize).min(n);
            for i in first..last {
                let entry = &o.entries[o.shown[i]];
                let row = Rect::new(list.x, list.y + pad + i as f32 * row_h - offset, list.w, row_h);
                let r = ui.interact(Id::new("outline-row").with(i), row);
                if i == o.selected {
                    ui.round(row.inset_xy(t.s(6.0), 0.0), t.s(7.0), t.selection);
                } else if r.hovered {
                    ui.round(row.inset_xy(t.s(6.0), 0.0), t.s(7.0), t.hover.alpha(0.6));
                }
                let indent = if filtered { 0 } else { (entry.level - top).min(5) };
                let x = row.x + t.s(12.0) + t.s(16.0) * indent as f32;
                let level = format!("H{}", entry.level);
                ui.label_with(Rect::new(x, row.y, t.s(22.0), row.h), &level, t.font_w(9.5, Weight::Semibold), t.text3, Align::Left, Overflow::Clip);
                let tx = x + t.s(28.0);
                let major = entry.level <= 2;
                let (title, color) = if entry.title.is_empty() {
                    (l("(untitled)", "（无标题）"), t.text3)
                } else {
                    (entry.title.clone(), if major { t.text } else { t.text2 })
                };
                let font = if major { t.font_w(13.0, Weight::Medium) } else { t.font(13.0) };
                ui.label_with(Rect::new(tx, row.y, (row.right() - t.s(12.0) - tx).max(0.0), row.h), &title, font, color, Align::Left, Overflow::Ellipsis);
                if r.clicked {
                    go = Some(i);
                }
            }
        });
        if let Some(i) = go {
            app.go_to_outline_entry(Some(i));
            return;
        }
    }

    let footer = Rect::new(rect.x, rect.bottom() - footer_h, rect.w, footer_h);
    ui.hline(rect.x, footer.y - 1.0, rect.w, t.hairline);
    let fcy = footer.center().y;
    let x = hint(ui, footer.x + t.s(14.0), fcy, "↑↓", &l("Navigate", "选择"));
    hint(ui, x, fcy, "Enter", &l("Go to", "跳转"));
    let count = app.outline.entries.len();
    let text = if count == 1 { l("1 heading", "1 个标题") } else { lf!("{count} headings", "{count} 个标题") };
    let font = t.font(11.0);
    let w = ui.text_width(&text, font).ceil();
    ui.label_with(Rect::new(footer.right() - t.s(14.0) - w, footer.y, w + 1.0, footer.h), &text, font, t.text3, Align::Left, Overflow::Clip);
}

// MARK: - Keymap

/// A line of the keymap: a command and its keys, which a click lets the user change (#74) unless it is fixed.
struct KeyRow {
    name: String,
    /// Its English name, which the search looks at too.
    english: Option<String>,
    keys: String,
    /// The command, when its keys can be changed.
    id: Option<&'static str>,
    changed: bool,
}

/// The keys pressed while the keymap waits for a command's new shortcut (#74): Esc stops, Backspace takes the
/// shortcut away, anything else becomes it unless it is a key DiffCode can't give away.
fn record_shortcut(app: &mut App, ui: &mut Ui) {
    let Some(id) = app.keymap_recording else { return };
    match ui.event.clone() {
        // A click anywhere stops it; a click on a row starts it again there.
        Some(Event::MouseDown { .. }) => app.keymap_recording = None,
        Some(Event::Text(_)) | Some(Event::Preedit { .. }) => ui.consume(),
        Some(Event::Key { key, mods, .. }) if key != Key::Shift => {
            ui.consume();
            let key = match key {
                Key::Char(c) => Key::Char(c.to_ascii_lowercase()),
                other => other,
            };
            match (key, mods.none()) {
                (Key::Escape, true) => app.keymap_recording = None,
                (Key::Backspace | Key::Delete, true) => {
                    app.keymap_recording = None;
                    app.set_shortcut(id, None);
                }
                _ => {
                    let shortcut = Shortcut { key, mods };
                    match keymap::refusal(shortcut) {
                        Some(why) => app.show_toast(why),
                        None => {
                            app.keymap_recording = None;
                            app.set_shortcut(id, Some(shortcut));
                        }
                    }
                }
            }
        }
        _ => {}
    }
}

fn keymap(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, room: Rect) {
    let t = ui.theme;
    record_shortcut(app, ui);
    let h = t.s(668.0).min(room.h);
    let rect = Rect::new(room.x, room.y, room.w, h).snapped(ui.painter.scale());
    panel(ui, rect);
    let header = Rect::new(rect.x, rect.y, rect.w, t.s(48.0));
    let cy = header.center().y;
    let title = l("Keymap", "快捷键");
    let tf = t.font_w(15.0, Weight::Semibold);
    let tw = ui.text_width(&title, tf).ceil();
    ui.label_with(Rect::new(header.x + t.s(20.0), header.y, tw + 1.0, header.h), &title, tf, t.text, Align::Left, Overflow::Clip);
    let sub = l("Click a line to change its keys", "点一行修改它的快捷键");
    let (esc, closed) = components::esc_button(ui, Id::new("keymap-esc"), header.right() - t.s(20.0), cy);
    if closed {
        app.dismiss_popup(true);
        return;
    }
    // A filter, for finding a key quickly.
    let fw = t.s(180.0);
    let field = Rect::new(esc.x - t.s(12.0) - fw, cy - t.s(13.0), fw, t.s(26.0));
    let sx = header.x + t.s(20.0) + tw + t.s(10.0);
    ui.label(Rect::new(sx, header.y, (field.x - t.s(10.0) - sx).max(0.0), header.h), &sub, t.font(11.5), t.text3);
    let id = ids::popup_field();
    if ui.st.focus.is_none() {
        ui.focus(id);
    }
    if components::search_field(ui, platform, id, field, &mut app.keymap_filter, &l("Filter", "筛选"), 12.0) == FieldOutcome::Cancel {
        app.dismiss_popup(true);
        return;
    }
    if ui.take_key(Key::Escape, Modifiers::NONE) {
        app.dismiss_popup(true);
        return;
    }
    ui.hline(rect.x, header.bottom(), rect.w, t.hairline);

    // Import, export and every default back, along the bottom; while keys are awaited, what they do.
    let footer = Rect::new(rect.x, rect.bottom() - t.s(48.0), rect.w, t.s(48.0));
    ui.hline(rect.x, footer.y, rect.w, t.hairline);
    let changed = app.settings.shortcuts.len();
    let note = if app.keymap_recording.is_some() {
        l("Press the new keys · Esc keeps the old ones · Backspace removes them", "按下新的快捷键 · Esc 取消 · Backspace 移除")
    } else if changed > 0 {
        lf!("{changed} changed · the rest follow the IDE's Windows keymap", "已改 {changed} 个 · 其余与 IDE 的 Windows 键位一致")
    } else {
        l("Aligned with the IDE's Windows keymap", "与 IDE 的 Windows 键位保持一致")
    };
    let mut bx = footer.right() - t.s(20.0);
    let mut clicked = None;
    for (i, label) in [l("Reset All", "全部恢复默认"), l("Export…", "导出…"), l("Import…", "导入…")].iter().enumerate() {
        let bw = widgets::button_width(ui, label);
        bx -= bw;
        let enabled = i == 2 || changed > 0;
        let b = Rect::new(bx, footer.center().y - t.s(13.0), bw, t.s(26.0));
        if widgets::button(ui, Id::new("keymap-footer").with(i), b, label, ButtonKind::Secondary, enabled).clicked {
            clicked = Some(i);
        }
        bx -= t.s(8.0);
    }
    let note_color = if app.keymap_recording.is_some() { t.accent } else { t.text3 };
    ui.label(Rect::new(footer.x + t.s(20.0), footer.y, (bx - footer.x - t.s(28.0)).max(0.0), footer.h), &note, t.font(11.5), note_color);
    match clicked {
        Some(0) => app.reset_all_shortcuts(),
        Some(1) => app.present_export_shortcuts(),
        Some(2) => app.present_import_shortcuts(),
        _ => {}
    }

    let filter = app.keymap_filter.text.trim().to_lowercase();
    let list = commands(app);
    let has_terminal = app.has_terminal();
    let mut english = if filter.is_empty() { HashMap::new() } else { english_titles(app) };
    let mut row_of = |c: &crate::app::commands::Command| KeyRow {
        name: c.title.replace('…', ""),
        english: english.remove(c.id),
        keys: c.shortcut_label(),
        id: (!c.fixed()).then_some(c.id),
        changed: app.shortcut_changed(c.id),
    };
    let mut rows_for = |group: Group| -> Vec<KeyRow> { list.iter().filter(|c| c.group == group).map(&mut row_of).collect() };
    let fixed = |en: &str, zh: &str, keys: &str| KeyRow { name: l(en, zh), english: Some(en.into()), keys: keys.into(), id: None, changed: false };
    let extras = vec![
        fixed("Top / Bottom of File", "文件开头 / 末尾", "Ctrl+Home / Ctrl+End"),
        fixed("Delete Line", "删除行", "Ctrl+Y"),
        fixed("Redo", "重做", "Ctrl+Shift+Z"),
        fixed("Back to the File List", "回到文件列表", "Esc"),
        fixed("Zoom Text", "缩放文字", "Ctrl+Wheel"),
    ];
    let mut left: Vec<(String, Vec<KeyRow>)> = vec![(Group::Navigate.title(), rows_for(Group::Navigate))];
    if has_terminal {
        let mut rows = rows_for(Group::Terminal);
        rows.push(fixed("Next / Previous Terminal (when focused)", "下一个 / 上一个终端（聚焦时）", "Alt+→ / Alt+←"));
        rows.push(fixed("Copy / Paste in Terminal", "终端内复制 / 粘贴", "Ctrl+Shift+C / V"));
        left.push((Group::Terminal.title(), rows));
    }
    let right = vec![
        (Group::View.title(), rows_for(Group::View)),
        (Group::Git.title(), rows_for(Group::Git)),
        (Group::File.title(), rows_for(Group::File)),
        (l("In the viewer", "查看器内"), extras),
    ];
    let keep = |sections: Vec<(String, Vec<KeyRow>)>| -> Vec<(String, Vec<KeyRow>)> {
        sections
            .into_iter()
            .map(|(title, rows)| {
                let rows: Vec<KeyRow> = if filter.is_empty() {
                    rows
                } else {
                    let has = |text: &str| text.to_lowercase().contains(&filter);
                    rows.into_iter().filter(|r| has(&r.name) || has(&r.keys) || r.english.as_deref().is_some_and(has)).collect()
                };
                (title, rows)
            })
            .filter(|(_, rows)| !rows.is_empty())
            .collect()
    };
    let left = keep(left);
    let right = keep(right);
    let row_h = t.s(25.0);
    let label_h = t.s(22.0);
    let section_gap = t.s(18.0);
    let height_of = |sections: &[(String, Vec<KeyRow>)]| -> f32 {
        sections.iter().map(|(_, rows)| label_h + rows.len() as f32 * row_h + section_gap).sum::<f32>()
    };
    let body = Rect::new(rect.x, header.bottom() + 1.0, rect.w, (footer.y - header.bottom() - 1.0).max(0.0));
    let pad = t.s(20.0);
    let content = height_of(&left).max(height_of(&right)) + pad * 2.0;
    let scroll = vs.scroll(Id::new("keymap-scroll"));
    scroll_area(ui, Id::new("keymap-scroll"), body, content, scroll);
    let offset = scroll.offset;
    let col_w = (body.w - pad * 2.0 - t.s(28.0)) / 2.0;
    let recording = app.keymap_recording;
    let mut start = None;
    let mut reset = None;
    ui.clipped(body, |ui| {
        for (c, sections) in [left, right].into_iter().enumerate() {
            let x = body.x + pad + c as f32 * (col_w + t.s(28.0));
            let mut y = body.y + pad - offset;
            for (title, rows) in sections {
                components::section_label(ui, x, y + label_h / 2.0, col_w, &title);
                y += label_h;
                for row in rows {
                    let line = Rect::new(x - t.s(6.0), y, col_w + t.s(12.0), row_h);
                    let hit = row.id.map(|id| ui.interact(Id::new("keymap-row").with(id), line));
                    let hovered = hit.as_ref().is_some_and(|h| h.hovered);
                    let waiting = row.id.is_some() && row.id == recording;
                    if waiting {
                        ui.round(line, t.s(5.0), t.selection);
                    } else if hovered {
                        ui.round(line, t.s(5.0), t.hover);
                    }
                    let cyr = y + row_h / 2.0;
                    let mut right = x + col_w;
                    if waiting {
                        let text = l("Press keys…", "按下快捷键…");
                        let f = t.font_w(11.0, Weight::Medium);
                        let w = ui.text_width(&text, f).ceil() + t.s(14.0);
                        let pill = Rect::new(right - w, cyr - t.s(10.0), w, t.s(20.0));
                        ui.painter.stroke_round_rect(pill.inset(0.5), t.s(4.0), 1.0, t.accent);
                        ui.label_with(pill, &text, f, t.accent, Align::Center, Overflow::Clip);
                        right = pill.x;
                    } else if !row.keys.is_empty() {
                        let kw = components::key_caps_width(ui, &row.keys, 11.0);
                        components::key_caps(ui, right - kw, cyr, &row.keys, 11.0);
                        right -= kw;
                    } else if hovered {
                        let text = l("Click to set", "点击设置");
                        let w = ui.text_width(&text, t.font(11.5)).ceil();
                        ui.label_with(Rect::new(right - w, y, w + 1.0, row_h), &text, t.font(11.5), t.text3, Align::Left, Overflow::Clip);
                        right -= w;
                    }
                    // A changed one goes back to its default with the arrow beside its keys.
                    if let (true, Some(id)) = (row.changed && !waiting, row.id) {
                        let b = Rect::new(right - t.s(26.0), cyr - t.s(10.0), t.s(20.0), t.s(20.0));
                        if icon_button(ui, Id::new("keymap-reset").with(id), b, Icon::ArrowUndo, &l("Back to the default", "恢复默认"), true, false).clicked {
                            reset = Some(id);
                        }
                        right = b.x;
                    }
                    let (color, weight) = if row.changed { (t.text, Weight::Medium) } else { (t.text2, Weight::Regular) };
                    ui.label_with(Rect::new(x, y, (right - x - t.s(12.0)).max(0.0), row_h), &row.name, t.font_w(12.5, weight), color, Align::Left, Overflow::Ellipsis);
                    if hit.is_some_and(|h| h.clicked) && reset.is_none() {
                        start = row.id;
                    }
                    y += row_h;
                }
                y += section_gap;
            }
        }
    });
    if let Some(id) = reset {
        app.reset_shortcut(id);
    } else if let Some(id) = start {
        app.keymap_recording = if recording == Some(id) { None } else { Some(id) };
    }
    if left_empty(&filter, content, pad) {
        ui.label_with(body, &l("No shortcut matches", "没有匹配的快捷键"), t.font(12.5), t.text3, Align::Center, Overflow::Ellipsis);
    }
}

fn left_empty(filter: &str, content: f32, pad: f32) -> bool {
    !filter.is_empty() && content <= pad * 2.0 + 0.5
}

// MARK: - Settings

fn settings(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, room: Rect) {
    let t = ui.theme;
    let restart = app.language_needs_restart();
    let updates = app.updates_supported();
    if app.font_choices.is_none() {
        app.font_choices = Some(platform.monospace_families());
    }
    // As tall as the tallest group, whichever shows: the panel keeps its size as the list on the left moves between them.
    let tallest = SettingsSection::ALL.iter().map(|s| settings_height(app, ui, *s, restart, updates)).fold(0.0, f32::max);
    let h = t.s(48.0) + 1.0 + tallest;
    let rect = Rect::new(room.x, room.y, room.w, h.min(room.h)).snapped(ui.painter.scale());
    panel(ui, rect);
    if ui.take_key(Key::Escape, Modifiers::NONE) {
        app.dismiss_popup(true);
        return;
    }
    let header = Rect::new(rect.x, rect.y, rect.w, t.s(48.0));
    ui.label(header.inset_xy(t.s(20.0), 0.0), &l("Settings", "设置"), t.font_w(15.0, Weight::Semibold), t.text);
    if components::esc_button(ui, Id::new("settings-esc"), header.right() - t.s(20.0), header.center().y).1 {
        app.dismiss_popup(true);
        return;
    }
    ui.hline(rect.x, header.bottom(), rect.w, t.hairline);

    // The groups, down the left. Its colour runs into the panel's rounded corner: a larger rounded box, cut to the side.
    let below = header.bottom() + 1.0;
    let side = Rect::new(rect.x, below, t.s(150.0), (rect.bottom() - below).max(0.0));
    let radius = t.s(14.0);
    ui.clipped(side, |ui| ui.round(Rect::new(side.x, side.y - radius, side.w + radius, side.h + radius), radius, t.sidebar.alpha(0.6)));
    ui.vline(side.right(), side.y, side.h, t.hairline);
    for (i, section) in SettingsSection::ALL.iter().copied().enumerate() {
        let r = Rect::new(side.x + t.s(10.0), side.y + t.s(10.0) + i as f32 * t.s(32.0), side.w - t.s(20.0), t.s(30.0));
        let hit = ui.interact(Id::new("set-section").with(i as u64), r);
        let selected = section == app.settings_section;
        if selected {
            ui.round(r, t.s(6.0), t.selection);
        } else if hit.hovered {
            ui.round(r, t.s(6.0), t.hover);
        }
        let icon = t.s(15.0);
        let glyph = match section {
            SettingsSection::General => Icon::Settings,
            SettingsSection::Themes => Icon::Image,
            SettingsSection::Fonts => Icon::TextCaseTitle,
            SettingsSection::Viewer => Icon::DocumentText,
            SettingsSection::Git => Icon::Branch,
        };
        ui.icon(glyph, Rect::new(r.x + t.s(9.0), r.center().y - icon / 2.0, icon, icon), if selected { t.accent } else { t.text2 });
        let font = t.font_w(13.0, if selected { Weight::Semibold } else { Weight::Regular });
        let label = Rect::new(r.x + t.s(34.0), r.y, r.w - t.s(38.0), r.h);
        ui.label_with(label, &section.title(), font, if selected { t.text } else { t.text2 }, Align::Left, Overflow::Ellipsis);
        if hit.clicked && !selected {
            app.settings_section = section;
            vs.scroll(Id::new("settings-scroll")).offset = 0.0;
            if section == SettingsSection::Themes {
                app.themes.reload_if_changed();
            }
        }
    }

    // The group's rows scroll when the window is too short for them.
    let section = app.settings_section;
    let content = settings_height(app, ui, section, restart, updates);
    let view = Rect::new(side.right() + 1.0, below, (rect.right() - side.right() - 1.0).max(0.0), side.h);
    let scroll = vs.scroll(Id::new("settings-scroll"));
    scroll_area(ui, Id::new("settings-scroll"), view, content, scroll);
    let offset = scroll.offset;
    ui.clipped(view, |ui| {
        let body = Rect::new(view.x + t.s(20.0), below + t.s(20.0) - offset, view.w - t.s(40.0), rect.h);
        let row_h = t.s(28.0);
        let mut y = body.y;
        let row = |ui: &mut Ui, y: &mut f32, title: &str| -> Rect {
            let r = Rect::new(body.x, *y, body.w, row_h);
            ui.label(Rect::new(r.x, r.y, r.w * 0.45, r.h), title, t.font(13.0), t.text2);
            *y += row_h + t.s(16.0);
            r
        };
        let control_w = t.s(240.0);

        match section {
            SettingsSection::General => {
                let r = row(ui, &mut y, &l("Language", "语言"));
                let titles: Vec<String> = Language::ALL.iter().map(|a| a.title()).collect();
                let current = Language::ALL.iter().position(|a| *a == app.settings.language).unwrap_or(0);
                if let Some(i) = segmented(ui, Id::new("set-language"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.settings.language = Language::ALL[i];
                    app.settings.save();
                }
                if restart {
                    let line = Rect::new(body.x, y - t.s(10.0), body.w, t.s(24.0));
                    let button = l("Restart Now", "立即重启");
                    let bf = t.font_w(11.0, Weight::Semibold);
                    let bw = ui.text_width(&button, bf).ceil() + t.s(18.0);
                    let b = Rect::new(line.right() - bw, line.center().y - t.s(11.0), bw, t.s(22.0));
                    let hit = ui.interact(Id::new("restart"), b);
                    ui.round(b, t.s(6.0), t.accent.alpha(if hit.hovered { 0.85 } else { 1.0 }));
                    ui.label_with(b, &button, bf, t.on_accent, Align::Center, Overflow::Clip);
                    let note = l("Shows after DiffCode restarts", "重启 DiffCode 后生效");
                    let nw = ui.text_width(&note, t.font(11.5)).ceil();
                    ui.label_with(Rect::new(b.x - t.s(8.0) - nw, line.y, nw + 1.0, line.h), &note, t.font(11.5), t.text3, Align::Left, Overflow::Clip);
                    if hit.clicked {
                        app.restart();
                        return;
                    }
                    y += t.s(32.0);

                }

                let r = row(ui, &mut y, &l("Layout", "布局"));
                super::layout_switches::settings_choices(app, ui, r.right(), r.center().y);

                // Under the projects, or a tab beside Changes and Log (#167).
                let r = row(ui, &mut y, &l("Show the file tree in", "文件树显示在"));
                super::layout_switches::file_tree_place(app, ui, Id::new("set-tree-place"), Rect::new(r.right() - control_w, r.y, control_w, r.h));

                // A list in the sidebar, tabs along the top of the window (#64), or pictures at its left edge (#148).
                let r = row(ui, &mut y, &l("Show projects as", "项目显示在"));
                let titles: Vec<String> = ProjectPlace::ALL.iter().map(|p| p.title()).collect();
                let current = ProjectPlace::ALL.iter().position(|p| *p == app.settings.project_place).unwrap_or(0);
                if let Some(i) = segmented(ui, Id::new("set-project-tabs"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.set_project_place(ProjectPlace::ALL[i]);
                }

                // As dragged, or the one changed last first, which is read again on coming back to DiffCode (#142).
                let r = row(ui, &mut y, &l("Order projects by", "项目排序"));
                let titles: Vec<String> = ProjectOrder::ALL.iter().map(|o| o.title()).collect();
                let current = ProjectOrder::ALL.iter().position(|o| *o == app.settings.project_order).unwrap_or(0);
                if let Some(i) = segmented(ui, Id::new("set-project-order"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.set_project_order(ProjectOrder::ALL[i]);
                }
                if app.settings.project_order == ProjectOrder::Recent {
                    let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                    let note = l(
                        "Counts edits not committed yet · sorted again when you come back to DiffCode",
                        "包括还没提交的修改 · 切回 DiffCode 时重新排序",
                    );
                    ui.label_with(line, &note, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                    y += t.s(28.0);
                }

                // How deep a folder added is searched for repositories (D#101).
                let r = row(ui, &mut y, &l("Search added folders", "添加文件夹时往下找"));
                let title = scan_depth_title(app.settings.scan_depth);
                if let Some(at) = dropdown_button(ui, Id::new("set-scan-depth"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &title) {
                    let current = app.settings.scan_depth;
                    let items = crate::app::settings::SCAN_DEPTHS
                        .map(|d| {
                            MenuItem::new(scan_depth_title(d), move |app| {
                                app.settings.scan_depth = d;
                                app.settings.save();
                            })
                            .checked(d == current)
                        })
                        .collect();
                    app.open_choice_menu(at, items);
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                let note = l(
                    "How deep a folder that is not a repository is searched for repositories",
                    "添加的文件夹本身不是 Git 仓库时，往里面找几级文件夹里的仓库",
                );
                ui.label_with(line, &note, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                y += t.s(28.0);

                // Any command's keys, changed in the keymap (#74).
                let r = row(ui, &mut y, &l("Keymap", "快捷键"));
                let changed = app.settings.shortcuts.len();
                let label = l("Customize…", "自定义…");
                let bw = widgets::button_width(ui, &label);
                let b = Rect::new(r.right() - bw, r.center().y - t.s(13.0), bw, t.s(26.0));
                if widgets::button(ui, Id::new("set-keymap"), b, &label, ButtonKind::Secondary, true).clicked {
                    app.present(Popup::Keymap);
                    return;
                }
                if changed > 0 {
                    let note = lf!("{changed} changed", "已改 {changed} 个");
                    let nw = ui.text_width(&note, t.font(11.5)).ceil();
                    ui.label_with(Rect::new(b.x - t.s(10.0) - nw, r.y, nw + 1.0, r.h), &note, t.font(11.5), t.text3, Align::Left, Overflow::Clip);
                }
                if updates {
                    let r = row(ui, &mut y, &l("Check for updates", "检查更新"));
                    let titles = vec![l("Automatically", "自动"), l("Manually", "手动")];
                    let current = usize::from(!app.settings.check_updates);
                    if let Some(i) = segmented(ui, Id::new("set-updates"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                        app.settings.check_updates = i == 0;
                        app.settings.save();
                        if app.settings.check_updates {
                            app.check_for_updates(false);
                        }
                    }
                    // Where things stand, and the one thing to do about it.
                    let current = crate::app::update::CURRENT;
                    // The version running always leads (#53): a failed check used to put its error in its place.
                    use crate::app::update::Install;
                    // `offer`: the button opens the update's dialog (or, while it downloads, does nothing).
                    let (note, button, enabled, offer) = if let Some(install) = &app.update.install {
                        match install {
                            Install::Downloading { version: v, .. } => {
                                let p = install.progress_text();
                                (lf!("Downloading DiffCode {v}… {p}", "正在下载 {v}… {p}"), l("Update…", "更新…"), false, true)
                            }
                            Install::Ready { version: v, installer: Some(_) } => {
                                (lf!("DiffCode {v} is downloaded · installs when DiffCode restarts", "{v} 已下载 · 重启时安装"), l("Restart…", "重启…"), true, true)
                            }
                            Install::Ready { version: v, installer: None } => {
                                (lf!("DiffCode {v} is installed · used once DiffCode restarts", "{v} 已安装 · 重启后生效"), l("Restart…", "重启…"), true, true)
                            }
                        }
                    } else if app.update.checking {
                        (lf!("DiffCode {current} · checking…", "当前版本 {current} · 正在检查…"), l("Check Now", "立即检查"), false, false)
                    } else if let Some(release) = &app.update.available {
                        let v = &release.version;
                        let button = if app.can_install(release) { l("Update…", "更新…") } else { l("Download…", "下载…") };
                        (lf!("You have {current} · DiffCode {v} is available", "当前版本 {current} · {v} 已发布"), button, true, true)
                    } else {
                        let note = match &app.update.last {
                            Some(Err(e)) => lf!("DiffCode {current} · couldn't check: {e}", "当前版本 {current} · 检查失败：{e}"),
                            Some(Ok(())) => lf!("DiffCode {current} is up to date", "DiffCode {current} 已是最新版本"),
                            None => lf!("This is DiffCode {current}", "当前版本 {current}"),
                        };
                        (note, l("Check Now", "立即检查"), true, false)
                    };
                    let line = Rect::new(body.x, y - t.s(10.0), body.w, t.s(24.0));
                    let bf = t.font_w(11.0, Weight::Semibold);
                    let bw = ui.text_width(&button, bf).ceil() + t.s(18.0);
                    let b = Rect::new(line.right() - bw, line.center().y - t.s(11.0), bw, t.s(22.0));
                    let hit = ui.interact(Id::new("check-updates"), b);
                    if offer {
                        ui.round(b, t.s(6.0), t.accent.alpha(if !enabled { 0.45 } else if hit.hovered { 0.85 } else { 1.0 }));
                        ui.label_with(b, &button, bf, t.on_accent, Align::Center, Overflow::Clip);
                    } else {
                        ui.round(b, t.s(6.0), if hit.hovered && enabled { t.hover } else { t.text.alpha(0.06) });
                        ui.label_with(b, &button, bf, if enabled { t.text } else { t.text3 }, Align::Center, Overflow::Clip);
                    }
                    let nw = (b.x - t.s(8.0) - line.x).max(0.0);
                    ui.label_with(Rect::new(line.x, line.y, nw, line.h), &note, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                    if hit.clicked && enabled {
                        if offer {
                            app.show_update_dialog();
                        } else {
                            app.check_for_updates(true);
                        }
                    }
                    y += t.s(32.0);
                }
            }
            SettingsSection::Themes => y = super::themes::page(app, vs, ui, body) + t.s(16.0),
            SettingsSection::Fonts => {
                let r = row(ui, &mut y, &l("Code font", "代码字体"));
                let picked = app.settings.code_font.clone();
                if let Some(at) = font_button(ui, Id::new("set-code-font"), Rect::new(r.right() - control_w, r.y, control_w, r.h), app.font_choices.as_ref(), picked.as_deref()) {
                    let items = font_menu(app.font_choices.as_ref(), picked.as_deref(), App::choose_code_font);
                    app.open_choice_menu(at, items);
                }
                let r = row(ui, &mut y, &l("Code font size", "代码字号"));
                if let Some(d) = stepper(ui, Id::new("set-code"), r, &points(app.settings.font_size), "Ctrl+Shift+,", "Ctrl+Shift+.") {
                    app.change_code_font_size(d);
                }
                let r = row(ui, &mut y, &l("Interface font size", "界面字号"));
                if let Some(d) = stepper(ui, Id::new("set-ui"), r, &points(app.settings.ui_font_size), &l("Smaller", "减小"), &l("Larger", "增大")) {
                    app.change_interface_font_size(d);
                }
                if app.has_terminal() {
                    let r = row(ui, &mut y, &l("Terminal font", "终端字体"));
                    let picked = app.settings.terminal_font.clone();
                    if let Some(at) = font_button(ui, Id::new("set-terminal-font"), Rect::new(r.right() - control_w, r.y, control_w, r.h), app.font_choices.as_ref(), picked.as_deref()) {
                        let items = font_menu(app.font_choices.as_ref(), picked.as_deref(), App::choose_terminal_font);
                        app.open_choice_menu(at, items);
                    }
                    let r = row(ui, &mut y, &l("Terminal font size", "终端字号"));
                    if let Some(d) = stepper(ui, Id::new("set-terminal"), r, &points(app.settings.terminal_font_size), &l("Smaller", "减小"), &l("Larger", "增大")) {
                        app.change_terminal_font_size(d);
                    }
                    let r = row(ui, &mut y, &l("Terminal cursor", "终端光标"));
                    let titles: Vec<String> = TerminalCursor::ALL.iter().map(|c| c.title()).collect();
                    let current = TerminalCursor::ALL.iter().position(|c| *c == app.settings.terminal_cursor).unwrap_or(0);
                    if let Some(i) = segmented(ui, Id::new("set-terminal-cursor"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                        app.set_terminal_cursor(TerminalCursor::ALL[i]);
                    }
                }
                // Right under the terminal's, so the two line up (#128).
                let r = row(ui, &mut y, &l("Code cursor", "代码光标"));
                let titles: Vec<String> = CodeCursor::ALL.iter().map(|c| c.title()).collect();
                let current = CodeCursor::ALL.iter().position(|c| *c == app.settings.code_cursor).unwrap_or(0);
                if let Some(i) = segmented(ui, Id::new("set-code-cursor"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.set_code_cursor(CodeCursor::ALL[i]);
                }
            }
            SettingsSection::Viewer => {
                let r = row(ui, &mut y, &l("Default view", "默认视图"));
                let titles = vec![l("Side-by-side", "并排"), l("Unified", "合并")];
                let current = usize::from(app.settings.unified);
                if let Some(i) = segmented(ui, Id::new("set-view"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    if (i == 1) != app.settings.unified {
                        app.toggle_unified();
                    }
                }

                // The title is longer than most: it takes the room the stepper leaves.
                let r = row(ui, &mut y, "");
                ui.label(Rect::new(r.x, r.y, r.w - t.s(124.0), r.h), &l("Lines kept around changes when collapsed", "折叠时变更前后保留的行数"), t.font(13.0), t.text2);
                if let Some(d) = stepper(ui, Id::new("set-fold"), r, &app.settings.fold_context.to_string(), &l("Fewer", "减少"), &l("More", "增加")) {
                    app.change_fold_context(d as isize);
                }
                let r = row(ui, &mut y, &l("Scroll bars", "滚动条"));
                let titles = vec![l("Standard", "标准"), l("Prominent", "醒目")];
                let current = usize::from(app.settings.prominent_scrollbars);
                if let Some(i) = segmented(ui, Id::new("set-scrollbars"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.set_prominent_scrollbars(i == 1);
                }

                let r = row(ui, &mut y, &l("Minimap", "代码缩略图"));
                let titles = vec![l("Off", "关"), l("On", "开")];
                let current = usize::from(app.settings.show_minimap);
                if let Some(i) = segmented(ui, Id::new("set-minimap"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    if (i == 1) != app.settings.show_minimap {
                        app.toggle_minimap();
                    }
                }

                let r = row(ui, &mut y, &l("Scroll into the next file", "滚到底时打开下一个文件"));
                let titles = vec![l("Off", "关"), l("On", "开")];
                let current = usize::from(app.settings.scroll_into_next_file);
                if let Some(i) = segmented(ui, Id::new("set-scroll-into-next"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.set_scroll_into_next_file(i == 1);
                }

                let r = row(ui, &mut y, &l("Web pictures in Markdown", "Markdown 里的网络图片"));
                let titles = vec![l("Names only", "只显示名称"), l("Load", "加载")];
                let current = usize::from(app.settings.markdown_web_pictures);
                if let Some(i) = segmented(ui, Id::new("set-web-pictures"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.settings.markdown_web_pictures = i == 1;
                    app.settings.save();
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                let note = l("Loading a picture tells the server it is on that the file was opened", "加载图片时，图片所在的服务器会知道这个文件被打开了");
                ui.label_with(line, &note, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                y += t.s(28.0);

            }
            SettingsSection::Git => {
                let r = row(ui, &mut y, &l("Commit takes", "提交的内容"));
                let titles = vec![l("Ticked files", "勾选的文件"), l("Staging area", "暂存区")];
                let current = usize::from(app.settings.use_staging_area);
                if let Some(i) = segmented(ui, Id::new("set-staging"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.set_staging_area(i == 1);
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                let note = if app.settings.use_staging_area {
                    l("Staged and unstaged changes are listed apart; a tick stages, as git add does", "已暂存和未暂存的改动分开列出；勾选即暂存，和 git add 一样")
                } else {
                    l("Ticks pick what to commit; git's staging area is left alone", "勾选决定提交哪些内容，不动 git 的暂存区")
                };
                ui.label_with(line, &note, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                y += t.s(28.0);

                let r = row(ui, &mut y, &l("Commit and Push", "提交并推送"));
                let titles = vec![l("Confirm the push", "先确认推送"), l("Push at once", "直接推送")];
                let current = usize::from(!app.settings.confirm_commit_push);
                if let Some(i) = segmented(ui, Id::new("set-commit-push"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.settings.confirm_commit_push = i == 0;
                    app.settings.save();
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                let note = if app.settings.confirm_commit_push {
                    l("The commits to push are listed first, also for the Push button above the changes", "先列出要推送的提交，确认后再推送；变更列表上方的「推送」按钮也一样")
                } else {
                    l("Pushes at once, as does the Push button above the changes; a new branch still asks", "直接推送到上游分支，变更列表上方的「推送」按钮也一样；新分支仍会先问你")
                };
                ui.label_with(line, &note, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                y += t.s(28.0);

                let r = row(ui, &mut y, &l("Fetch automatically", "自动获取"));
                let title = auto_fetch_title(app.settings.auto_fetch_minutes);
                if let Some(at) = dropdown_button(ui, Id::new("set-auto-fetch"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &title) {
                    let current = app.settings.auto_fetch_minutes;
                    let items = crate::app::settings::AUTO_FETCH_CHOICES
                        .iter()
                        .map(|&m| MenuItem::new(auto_fetch_title(m), move |app| app.set_auto_fetch(m)).checked(m == current))
                        .collect();
                    app.open_choice_menu(at, items);
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                let note = l(
                    "Fetches all projects so ↓ shows what to pull; never asks for a password",
                    "定时获取各项目的远程分支，有待拉取的提交时显示 ↓，不会弹出密码框",
                );
                ui.label_with(line, &note, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                y += t.s(28.0);

                let r = row(ui, &mut y, &l("Author pictures", "作者头像"));
                let titles: Vec<String> = AuthorAvatars::ALL.iter().map(|a| a.title()).collect();
                let current = AuthorAvatars::ALL.iter().position(|a| *a == app.settings.author_avatars).unwrap_or(0);
                if let Some(i) = segmented(ui, Id::new("set-author-avatars"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.settings.author_avatars = AuthorAvatars::ALL[i];
                    app.settings.save();
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                ui.label_with(line, &author_avatars_note(app.settings.author_avatars), t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                y += t.s(28.0);

                // What a double-click on a branch in the Git graph does (#131).
                let r = row(ui, &mut y, &l("Double-click a branch", "双击分支"));
                let titles: Vec<String> = BranchDoubleClick::ALL.iter().map(|c| c.title()).collect();
                let current = BranchDoubleClick::ALL.iter().position(|c| *c == app.settings.branch_double_click).unwrap_or(0);
                if let Some(i) = segmented(ui, Id::new("set-branch-double-click"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                    app.settings.branch_double_click = BranchDoubleClick::ALL[i];
                    app.settings.save();
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                ui.label_with(line, &branch_double_click_note(app.settings.branch_double_click), t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                y += t.s(28.0);

                let r = row(ui, &mut y, &l("Network proxy", "网络代理"));
                let title = app.settings.network_proxy.clone().unwrap_or_else(|| l("Not set", "未设置"));
                if dropdown_button(ui, Id::new("set-proxy"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &title).is_some() {
                    app.edit_network_proxy();
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                let note = l(
                    "Fetch, pull and push of HTTPS and SSH remotes go through it",
                    "HTTPS 和 SSH 远程的获取、拉取、推送都走这个代理",
                );
                ui.label_with(line, &note, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                y += t.s(28.0);

                let editor_keys = app.shortcut_label("file.openInEditor");
                let r = row(ui, &mut y, &if editor_keys.is_empty() { l("External editor", "外部编辑器") } else { lf!("External editor ({editor_keys})", "外部编辑器（{editor_keys}）") });
                let title = app.settings.editor.as_ref().map_or_else(|| l("Not set", "未设置"), |e| e.name.clone());
                if let Some(at) = dropdown_button(ui, Id::new("set-editor"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &title) {
                    // The installed editors are looked for only now, on a thread of their own.
                    app.jobs.spawn(crate::core::external_editor::installed, move |app: &mut App, editors| {
                        if app.popup == Some(Popup::Settings) {
                            let items = editor_menu(app, editors);
                            app.open_choice_menu(at, items);
                        }
                    });
                }

                // What a double-click on a file of the file tree does (#104): shown here unless a program is chosen.
                let r = row(ui, &mut y, &l("Double-click in file tree", "双击文件树里的文件"));
                let shown = l("Show in DiffCode", "在 DiffCode 里查看");
                let current = app.settings.tree_open_app.clone();
                let title = current.as_deref().map_or_else(|| shown.clone(), |p| {
                    let name = crate::app::editor_actions::tree_app_name(p);
                    lf!("Open in {name}", "用 {name} 打开")
                });
                if let Some(at) = dropdown_button(ui, Id::new("set-tree-open"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &title) {
                    let mut items = vec![MenuItem::new(shown, |app: &mut App| {
                        app.settings.tree_open_app = None;
                        app.settings.save();
                    })
                    .checked(current.is_none())];
                    if current.is_some() {
                        items.push(MenuItem::new(title, |_: &mut App| {}).checked(true));
                    }
                    items.push(MenuItem::separator());
                    items.push(MenuItem::new(l("Choose Program…", "选择程序…"), |app: &mut App| app.choose_tree_open_app()));
                    app.open_choice_menu(at, items);
                }

                let r = row(ui, &mut y, "AI");
                let title = match app.settings.ai_tool() {
                    Some(AiTool::Command(command)) => command,
                    Some(AiTool::Api(api)) => api_title(&api),
                    None => l("Not set", "未设置"),
                };
                if let Some(at) = dropdown_button(ui, Id::new("set-ai"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &title) {
                    // The tools on the PATH are looked for only now, on a thread of their own: on Linux that reads the login
                    // shell's PATH, once.
                    app.jobs.spawn(installed_ai_tools, move |app: &mut App, tools| {
                        if app.popup == Some(Popup::Settings) {
                            let items = ai_menu(app, tools);
                            app.open_choice_menu(at, items);
                        }
                    });
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                ui.label_with(
                    line,
                    &ai_note(&app.settings),
                    t.font(11.5),
                    t.text3,
                    Align::Right,
                    Overflow::Ellipsis,
                );
                y += t.s(28.0);

                let r = row(ui, &mut y, &l("Commit message format", "提交信息格式"));
                let title = app.settings.message_style.title();
                if let Some(at) = dropdown_button(ui, Id::new("set-message-style"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &title) {
                    let items = message_style_menu(app);
                    app.open_choice_menu(at, items);
                }
                let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                ui.label_with(line, &message_style_note(&app.settings), t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                y += t.s(28.0);

                if app.has_terminal() {
                    let r = row(ui, &mut y, &l("Terminal shell", "终端 shell"));
                    let usual = crate::terminal::usual_name();
                    let title = app.settings.terminal_shell.as_deref().map_or_else(|| lf!("Automatic ({usual})", "自动（{usual}）"), crate::terminal::shell_title);
                    if let Some(at) = dropdown_button(ui, Id::new("set-shell"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &title) {
                        // The shells installed are looked for only now, on a thread of their own.
                        app.jobs.spawn(crate::terminal::installed_shells, move |app: &mut App, shells| {
                            if app.popup == Some(Popup::Settings) {
                                let items = shell_menu(app, shells);
                                app.open_choice_menu(at, items);
                            }
                        });
                    }
                    let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                    let note = l(
                        "New terminals run it; repositories in WSL or on another computer use the shell there",
                        "新开的终端用它；WSL 里和其他电脑上的仓库用那边的 shell",
                    );
                    ui.label_with(line, &note, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                    y += t.s(28.0);

                    let r = row(ui, &mut y, &l("Terminal notifications", "终端通知"));
                    let titles = vec![l("Off", "关"), l("On", "开")];
                    let current = usize::from(app.settings.notify_command_end);
                    if let Some(i) = segmented(ui, Id::new("set-notify"), Rect::new(r.right() - control_w, r.y, control_w, r.h), &titles, current) {
                        app.set_notify_command_end(i == 1);
                    }
                    let line = Rect::new(body.x, y - t.s(12.0), body.w, t.s(24.0));
                    ui.label_with(line, &notify_note(), t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
                    y += t.s(28.0);
                }

            }
        }
        // The last row's gap is the bottom margin; what was worked out for the panel is what was drawn.
        debug_assert!((y - t.s(16.0) + t.s(20.0) - (body.y - t.s(20.0)) - content).abs() < 1.0, "settings height for {section:?}");
    });
}

/// How tall a group of Settings is: its rows, the lines under some of them, and the margins.
/// What a double-click on a branch does (#131), under its setting.
pub fn branch_double_click_note(choice: BranchDoubleClick) -> String {
    match choice {
        BranchDoubleClick::Checkout => l(
            "Checks it out; one checked out in another work tree opens that one",
            "在 Git 树里双击检出分支；已在别的 worktree 里检出的，切换到那个 worktree",
        ),
        BranchDoubleClick::Compare => l(
            "Lists what the current branch changed since it forked from that one",
            "在 Git 树里双击列出当前分支自与它分叉以来的变更，检出在右键菜单里",
        ),
    }
}

/// What is told about (#134, #190), under the switch.
fn notify_note() -> String {
    l(
        "When out of sight: a command over 10 s ends, a bell rings, an agent waits for you",
        "终端不在眼前时：10 秒以上的命令结束、程序响铃、agent 停下来等你",
    )
}

/// What the author pictures setting does (#82), under it.
pub fn author_avatars_note(choice: AuthorAvatars) -> String {
    match choice {
        AuthorAvatars::Off => l("The Log and the Git graph show authors by name alone", "「历史」和 Git 树里只显示作者的名字"),
        AuthorAvatars::Letters => l("A letter in a circle before each author's name", "作者名字前显示首字母圆形头像"),
        AuthorAvatars::GitHub => l(
            "For repositories on github.com, GitHub's picture of the commit email, no sign-in needed; others get initials",
            "托管在 github.com 的仓库按提交邮箱向 GitHub 取头像，不需要登录；其他仓库显示首字母",
        ),
    }
}

fn settings_height(app: &App, ui: &Ui, section: SettingsSection, restart: bool, updates: bool) -> f32 {
    let t = ui.theme;
    let (rows, notes, extra) = match section {
        // Restart Now under the language, the note under how deep added folders are searched (D#101), and the
        // version with Check Now under the updates.
        SettingsSection::General => (6 + usize::from(updates), 1, if restart { 32.0 } else { 0.0 } + if updates { 32.0 } else { 0.0 }),
        SettingsSection::Themes => return t.s(super::themes::HEIGHT + 40.0),
        SettingsSection::Fonts => (if app.has_terminal() { 7 } else { 4 }, 0, 0.0),
        // The web pictures' line.
        SettingsSection::Viewer => (6, 1, 0.0),
        // The staging area's, Commit and Push's (#62), the automatic fetch's (#51), the author pictures' (#82), the
        // branch double-click's (#131), the proxy's (#66), the AI's (#35), the message format's (#123) and, with a
        // terminal, its shell's (#92) and the notifications' (#134); the file tree double-click's row (#104) has none.
        SettingsSection::Git => (10 + if app.has_terminal() { 2 } else { 0 }, 8 + if app.has_terminal() { 2 } else { 0 }, 0.0),
    };
    let rows = rows as f32;
    t.s(20.0) * 2.0 + rows * t.s(28.0) + (rows - 1.0) * t.s(16.0) + notes as f32 * t.s(28.0) + t.s(extra)
}

/// The default monospace face and the installed ones (`App::font_choices`).
type FontChoices = (String, Vec<String>);

/// What a font setting shows: the family picked, marked when it is no longer installed, or "Default (…)".
fn font_title(choices: Option<&FontChoices>, picked: Option<&str>) -> String {
    match picked {
        None => match choices.map(|(default, _)| default.as_str()).filter(|d| !d.is_empty()) {
            Some(default) => lf!("Default ({default})", "默认（{default}）"),
            None => l("Default", "默认"),
        },
        Some(name) if choices.is_some_and(|(_, list)| !list.is_empty() && !list.iter().any(|f| f == name)) => {
            lf!("{name} (not installed)", "{name}（未安装）")
        }
        Some(name) => name.to_string(),
    }
}

/// A button that drops down the list of fonts. Returns where the menu opens, when clicked.
fn font_button(ui: &mut Ui, id: Id, rect: Rect, choices: Option<&FontChoices>, picked: Option<&str>) -> Option<Point> {
    dropdown_button(ui, id, rect, &font_title(choices, picked))
}

/// "Not set", the editors installed and the one in use, ticked, and a command of the user's own.
fn scan_depth_title(levels: u32) -> String {
    if levels == 1 { l("1 level", "1 级") } else { lf!("{levels} levels", "{levels} 级") }
}

fn auto_fetch_title(minutes: u32) -> String {
    match minutes {
        0 => l("Off", "关闭"),
        60 => l("Every hour", "每小时"),
        m => lf!("Every {m} minutes", "每 {m} 分钟"),
    }
}

fn editor_menu(app: &App, editors: Vec<crate::core::external_editor::ExternalEditor>) -> Vec<MenuItem> {
    let current = app.settings.editor.clone();
    let mut items = vec![MenuItem::new(l("Not set", "未设置"), |app| app.set_editor(None)).checked(current.is_none()), MenuItem::separator()];
    let typed = current.clone().filter(|c| !editors.iter().any(|e| e.command == c.command));
    for editor in editors.into_iter().chain(typed) {
        let checked = current.as_ref().is_some_and(|c| c.command == editor.command);
        items.push(MenuItem::new(editor.name.clone(), move |app| app.set_editor(Some(editor))).checked(checked));
    }
    if items.len() > 2 {
        items.push(MenuItem::separator());
    } else {
        items.pop();
    }
    items.push(MenuItem::new(l("Custom Command…", "自定义命令…"), |app| app.edit_editor_command(None)));
    items
}

/// The AI tools found on the PATH: the app's own on Windows, the login shell's on Linux.
fn installed_ai_tools() -> Vec<String> {
    let own = std::env::var("PATH").unwrap_or_default();
    let path = match crate::core::ai::login_path(None) {
        Some(login) => crate::core::ai::merge_paths(&[&login, &own]),
        None => own,
    };
    crate::core::ai::installed(std::ffi::OsStr::new(&path))
}

/// A service in the menu and on its button: the model and where it is.
fn api_title(api: &crate::ai_api::Endpoint) -> String {
    let (model, host) = (&api.model, api.host());
    lf!("{model} ({host})", "{model}（{host}）")
}

/// What the AI does, under the choice: for a service, what is sent where and when, and where the key is.
fn ai_note(settings: &crate::app::settings::Settings) -> String {
    let Some(AiTool::Api(api)) = settings.ai_tool() else {
        return l("Writes commit messages and reviews commits, with a local command or an API", "生成提交说明、审查提交，用本机的命令或 API");
    };
    let host = api.host();
    match settings.ai_key_place {
        None => lf!("Changes go to {host} only when you click ✨; no key is set", "只在点 ✨ 时把改动发给 {host}；没有设置密钥"),
        Some(KeyPlace::File) => lf!(
            "Changes go to {host} only when you click ✨; no keyring here, so the key is in a file only you can read",
            "只在点 ✨ 时把改动发给 {host}；系统没有密钥环，密钥存在只有你能读的文件里"
        ),
        Some(KeyPlace::System) if cfg!(target_os = "linux") => {
            lf!("Changes go to {host} only when you click ✨; the key is in your keyring", "只在点 ✨ 时把改动发给 {host}；密钥存在系统密钥环里")
        }
        Some(KeyPlace::System) => {
            lf!("Changes go to {host} only when you click ✨; the key is in Credential Manager", "只在点 ✨ 时把改动发给 {host}；密钥存在凭据管理器里")
        }
    }
}

/// "Not set", the tools found and the command in use, a command of the user's own, then the service set up and its
/// settings; the one in use is ticked.
fn ai_menu(app: &App, tools: Vec<String>) -> Vec<MenuItem> {
    let current = app.settings.ai_tool();
    let mut items = vec![MenuItem::new(l("Not set", "未设置"), |app| app.set_ai_command(None)).checked(current.is_none()), MenuItem::separator()];
    let typed = app.settings.ai_command.clone().filter(|c| !tools.contains(c));
    for tool in tools.into_iter().chain(typed) {
        let checked = current == Some(AiTool::Command(tool.clone()));
        items.push(MenuItem::new(tool.clone(), move |app| app.set_ai_command(Some(tool))).checked(checked));
    }
    items.push(MenuItem::new(l("Custom Command…", "自定义命令…"), |app| app.edit_ai_command(None)));
    items.push(MenuItem::separator());
    if let Some(api) = &app.settings.ai_api {
        items.push(MenuItem::new(api_title(api), |app| app.use_ai_api()).checked(app.settings.ai_uses_api));
    }
    items.push(MenuItem::new(l("OpenAI-Compatible API…", "OpenAI 兼容接口…"), |app| app.edit_ai_api(None)));
    items
}

/// How generated commit messages are written, and a way to write requirements of one's own (#123).
fn message_style_menu(app: &App) -> Vec<MenuItem> {
    let current = app.settings.message_style;
    let own = !app.settings.message_requirements.is_empty();
    let mut items: Vec<MenuItem> = [Some(MessageStyle::Recent), Some(MessageStyle::Conventional), own.then_some(MessageStyle::Custom)]
        .into_iter()
        .flatten()
        .map(|style| MenuItem::new(style.title(), move |app| app.set_message_style(style)).checked(style == current))
        .collect();
    items.push(MenuItem::separator());
    let edit = if own { l("Edit Requirements…", "修改要求…") } else { l("Custom…", "自定义…") };
    items.push(MenuItem::new(edit, |app| app.edit_message_requirements()));
    items
}

/// What generated messages look like, under the choice: for requirements of one's own, those.
fn message_style_note(settings: &crate::app::settings::Settings) -> String {
    match settings.message_style {
        MessageStyle::Recent => l("AI writes in the language and style of the repository's recent commits", "AI 照仓库最近几条提交的语言和写法来写"),
        MessageStyle::Conventional => l("Such as feat(login): remember the last account", "例如 feat(login): 记住上次登录的账号"),
        MessageStyle::Custom => settings.message_requirements.replace('\n', " "),
    }
}

/// The usual shell, the shells installed and the command in use, ticked, and a command of the user's own (#92).
fn shell_menu(app: &App, shells: Vec<(String, String)>) -> Vec<MenuItem> {
    let current = app.settings.terminal_shell.clone();
    let usual = crate::terminal::usual_name();
    let mut items = vec![MenuItem::new(lf!("Automatic ({usual})", "自动（{usual}）"), |app| app.set_terminal_shell(None)).checked(current.is_none())];
    let typed = current.clone().filter(|c| !shells.iter().any(|(_, command)| command == c));
    let typed = typed.map(|c| (crate::terminal::shell_title(&c), c));
    if !shells.is_empty() || typed.is_some() {
        items.push(MenuItem::separator());
    }
    for (name, command) in shells.into_iter().chain(typed) {
        let checked = current.as_deref() == Some(command.as_str());
        items.push(MenuItem::new(name, move |app| app.set_terminal_shell(Some(command))).checked(checked));
    }
    items.push(MenuItem::separator());
    items.push(MenuItem::new(l("Custom Command…", "自定义命令…"), |app| app.edit_terminal_shell()));
    items
}

/// A button showing the current choice that drops down the others. Returns where the menu opens, when clicked.
fn dropdown_button(ui: &mut Ui, id: Id, rect: Rect, title: &str) -> Option<Point> {
    let t = ui.theme;
    let rect = Rect::new(rect.x, rect.center().y - t.s(12.0), rect.w, t.s(24.0));
    let hit = ui.interact(id, rect);
    ui.round(rect, t.s(6.0), if hit.hovered { t.hover } else { t.text.alpha(0.08) });
    let chevron = t.s(12.0);
    let text = Rect::new(rect.x + t.s(10.0), rect.y, rect.w - t.s(24.0) - chevron, rect.h);
    ui.label_with(text, title, t.font(11.5), t.text, Align::Left, Overflow::Ellipsis);
    ui.icon(Icon::ChevronDown, Rect::new(rect.right() - t.s(10.0) - chevron, rect.center().y - chevron / 2.0, chevron, chevron), t.text2);
    hit.clicked.then(|| Point::new(rect.x, rect.bottom() + t.s(4.0)))
}

/// "Default" and the installed monospace families, the one in use ticked. A family picked once and uninstalled since
/// stays at the end, marked, so it can be seen and changed; the code falls back to the default face meanwhile.
fn font_menu(choices: Option<&FontChoices>, picked: Option<&str>, choose: fn(&mut App, Option<String>)) -> Vec<MenuItem> {
    let mut items = vec![MenuItem::new(font_title(choices, None), move |app| choose(app, None)).checked(picked.is_none())];
    let list = choices.map(|(_, list)| list.as_slice()).unwrap_or_default();
    let missing = picked.filter(|p| !list.iter().any(|f| f == p));
    if !list.is_empty() || missing.is_some() {
        items.push(MenuItem::separator());
    }
    for name in list.iter().map(String::as_str).chain(missing) {
        let family = name.to_string();
        items.push(MenuItem::new(font_title(choices, Some(name)), move |app| choose(app, Some(family))).checked(picked == Some(name)));
    }
    items
}

/// A segmented control. Returns the segment clicked.
pub(super) fn segmented(ui: &mut Ui, id: Id, rect: Rect, titles: &[String], current: usize) -> Option<usize> {
    let t = ui.theme;
    let rect = Rect::new(rect.x, rect.center().y - t.s(12.0), rect.w, t.s(24.0));
    ui.round(rect, t.s(6.0), t.text.alpha(0.08));
    let w = (rect.w - t.s(4.0)) / titles.len() as f32;
    let mut picked = None;
    for (i, title) in titles.iter().enumerate() {
        let r = Rect::new(rect.x + t.s(2.0) + i as f32 * w, rect.y + t.s(2.0), w, rect.h - t.s(4.0));
        let hit = ui.interact(id.with(i), r);
        if i == current {
            ui.painter.shadow(r, t.s(5.0), t.s(2.0), Color::BLACK.alpha(0.12));
            ui.round(r, t.s(5.0), t.elevated);
        } else if hit.hovered {
            ui.round(r, t.s(5.0), t.hover);
        }
        ui.label_with(r, title, t.font_w(11.5, if i == current { Weight::Medium } else { Weight::Regular }), if i == current { t.text } else { t.text2 }, Align::Center, Overflow::Ellipsis);
        if hit.clicked && i != current {
            picked = Some(i);
        }
    }
    picked
}

/// − value + . Returns the step clicked.
fn points(size: f32) -> String {
    format!("{} pt", size.round() as i32)
}

fn stepper(ui: &mut Ui, id: Id, row: Rect, value: &str, down: &str, up: &str) -> Option<f32> {
    let t = ui.theme;
    let size = Size::new(t.s(26.0), t.s(24.0));
    let cy = row.center().y;
    let plus = Rect::new(row.right() - size.w, cy - size.h / 2.0, size.w, size.h);
    let text = Rect::new(plus.x - t.s(8.0) - t.s(44.0), row.y, t.s(44.0), row.h);
    let minus = Rect::new(text.x - t.s(8.0) - size.w, cy - size.h / 2.0, size.w, size.h);
    let mut out = None;
    if icon_button(ui, id.with("minus"), minus, Icon::Subtract, down, true, false).clicked {
        out = Some(-1.0);
    }
    ui.label_with(text, value, t.font(12.5), t.text, Align::Center, Overflow::Clip);
    if icon_button(ui, id.with("plus"), plus, Icon::Add, up, true, false).clicked {
        out = Some(1.0);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn choices() -> FontChoices {
        ("Cascadia Mono".into(), vec!["Cascadia Mono".into(), "Consolas".into(), "MesloLGS NF".into()])
    }

    fn noop(_: &mut App, _: Option<String>) {}

    #[test]
    fn names_the_default_face() {
        assert!(font_title(Some(&choices()), None).contains("Cascadia Mono"));
        assert_eq!(font_title(Some(&choices()), Some("MesloLGS NF")), "MesloLGS NF");
        // Before the list is read, a picked name is shown as it is.
        assert_eq!(font_title(None, Some("MesloLGS NF")), "MesloLGS NF");
    }

    #[test]
    fn lists_the_fonts_with_the_pick_ticked() {
        let items = font_menu(Some(&choices()), Some("Consolas"), noop);
        let titles: Vec<&str> = items.iter().map(|i| i.title.as_str()).collect();
        assert_eq!(titles[2..], ["Cascadia Mono", "Consolas", "MesloLGS NF"]);
        assert!(items[1].separator);
        let ticked: Vec<usize> = items.iter().enumerate().filter(|(_, i)| i.checked).map(|(n, _)| n).collect();
        assert_eq!(ticked, [3]);
        assert!(font_menu(Some(&choices()), None, noop)[0].checked);
    }

    /// A family picked once and uninstalled since stays in the menu, marked and ticked, so it can be changed.
    #[test]
    fn keeps_an_uninstalled_pick_at_the_end() {
        let items = font_menu(Some(&choices()), Some("Fira Code"), noop);
        let last = items.last().unwrap();
        assert!(last.checked && last.title.starts_with("Fira Code") && last.title != "Fira Code");
        assert_eq!(items.iter().filter(|i| i.checked).count(), 1);
        assert_eq!(font_title(Some(&choices()), Some("Fira Code")), last.title);
    }
}
