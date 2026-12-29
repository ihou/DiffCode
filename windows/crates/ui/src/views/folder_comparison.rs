//! The window that compares two folders (#146): the two along the top, what differs in a list, and the file picked in
//! it as the viewer draws a comparison.

use std::collections::HashSet;
use std::path::Path;
use std::sync::atomic::Ordering;

use super::components::{self, ListView, ViewState};
use super::project_panel::{draw_file_row, hover_tip, toggle_collapsed, tree_key, RowClicks, TreeKey};
use crate::app::change_tree::{self, ChangeRow};
use crate::app::folder_comparison::{side_at, summary};
use crate::app::listing::{Listing, ListingKey, ListingPart};
use crate::app::{ids, App, MenuItem};
use crate::core::diff::Side;
use crate::core::lang::l;
use crate::core::lf;
use crate::geom::{Color, Rect, Size};
use crate::icons::Icon;
use crate::input::Key;
use crate::paint::{Overflow, Weight};
use crate::platform::Platform;
use crate::text_field::FieldOutcome;
use crate::ui::{Align, Id, Ui};
use crate::widgets::{button, button_width, icon_button, splitter, ButtonKind};

const FOLDER: u32 = 0x7C9CCB;

pub fn folder_comparison(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, bounds: Rect) {
    let t = ui.theme;
    let mut area = bounds;
    let bar = area.take_top(t.s(38.0));
    header(app, ui, bar);
    ui.hline(area.x, area.y, area.w, t.hairline);
    area.take_top(1.0);
    let Some(folders) = &app.folders else { return };
    if app.git_missing {
        // What differs in a file is worked out by git.
        super::sidebar::git_missing(app, ui, platform, area);
        return;
    }
    if folders.left.is_none() || folders.right.is_none() {
        let inside = area.inset(t.s(24.0));
        let w = (inside.w - t.s(16.0)) / 2.0;
        well(app, ui, Side::Left, Rect::new(inside.x, inside.y, w, inside.h));
        well(app, ui, Side::Right, Rect::new(inside.right() - w, inside.y, w, inside.h));
    } else {
        let most = (area.w - t.s(360.0)).clamp(t.s(200.0), t.s(640.0));
        let w = t.s(folders.list_width.unwrap_or(320.0)).clamp(t.s(200.0), most).round();
        let left = area.take_left(w);
        let line = area.take_left(1.0);
        list(app, vs, ui, platform, left);
        super::viewer_panel::viewer_panel(app, vs, ui, platform, area);
        ui.fill(line, t.border);
        // Over the edges, so a drag there resizes rather than selects.
        let mut value = w;
        splitter(ui, Id::new("split-folders"), Rect::new(line.x - 3.0, line.y, 7.0, line.h), true, &mut value, t.s(200.0), most, 1.0);
        if value != w {
            if let Some(folders) = app.folders.as_mut() {
                folders.list_width = Some(value / t.scale);
            }
        }
    }
    if app.drop_targeted {
        // The half a folder would go to lights up.
        let side = side_at(bounds, ui.mouse());
        let half = Rect::new(if side == Side::Left { bounds.x } else { bounds.center().x }, bar.bottom(), bounds.w / 2.0, bounds.h - bar.h).inset(t.s(8.0));
        ui.round(half, t.s(12.0), t.accent.alpha(0.08));
        ui.painter.stroke_round_rect(half.inset(1.0), t.s(12.0), 2.0, t.accent);
        let text = if side == Side::Left { l("Folder on the left", "作为左侧的文件夹") } else { l("Folder on the right", "作为右侧的文件夹") };
        let font = t.font_w(13.0, Weight::Semibold);
        let pill = half.centered(Size::new(ui.text_width(&text, font).ceil() + t.s(24.0), t.s(28.0)));
        ui.round(pill, pill.h / 2.0, t.elevated);
        ui.label_with(pill, &text, font, t.accent, Align::Center, Overflow::Clip);
    }
}

fn header(app: &mut App, ui: &mut Ui, rect: Rect) {
    let t = ui.theme;
    let cy = rect.center().y;
    let mut right = rect.right() - if app.caption_width > 0.0 { app.caption_width + t.s(6.0) } else { t.s(10.0) };
    let Some(folders) = &app.folders else { return };
    let (picked, both) = (folders.left.is_some() || folders.right.is_some(), folders.left.is_some() && folders.right.is_some());
    let includes = folders.includes_ignored;
    let mut next = || {
        right -= t.s(26.0);
        let r = Rect::new(right, cy - t.s(12.0), t.s(26.0), t.s(24.0));
        right -= t.s(2.0);
        r
    };
    if icon_button(ui, Id::new("folders-again"), next(), Icon::ArrowClockwise, &app.tip(l("Compare Again", "重新比较"), "git.refresh"), both, false).clicked {
        app.compare_folders();
    }
    let flat = app.settings.flat_list;
    let icon = if flat { Icon::List } else { Icon::TextBulletListTree };
    if icon_button(ui, Id::new("folders-flat"), next(), icon, &l("Toggle Tree / Flat List", "切换 目录树 / 平铺列表"), both, false).clicked {
        app.settings.flat_list = !flat;
        app.settings.save();
    }
    let tip = if includes { l("Files git ignores are compared too", "被 Git 忽略的文件也在比较") } else { l("Compare files git ignores too", "把被 Git 忽略的文件也比较进来") };
    if icon_button(ui, Id::new("folders-ignored"), next(), Icon::Eye, &tip, both, includes).clicked {
        app.toggle_ignored_in_folders();
    }

    let mut x = rect.x + t.s(14.0);
    let (title, font) = (l("Compare Folders", "比较文件夹"), t.font_w(13.0, Weight::Semibold));
    let w = ui.text_width(&title, font).ceil();
    ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &title, font, t.text, Align::Left, Overflow::Clip);
    x += w + t.s(12.0);
    if !picked {
        return;
    }
    // The two folders share what is left, each as wide as its path needs.
    let swap_w = t.s(26.0) + t.s(12.0);
    let room = (right - t.s(8.0) - x - swap_w).max(0.0);
    let path = |app: &App, side: Side| app.folders.as_ref().and_then(|f| f.folder(side)).map(|p| shown(p));
    let paths = [path(app, Side::Left), path(app, Side::Right)];
    let font = t.font(11.5);
    let wanted = paths.clone().map(|p| ui.text_width(&p.unwrap_or_else(|| l("Choose…", "选择…")), font).ceil() + t.s(36.0));
    let first = wanted[0].min((room - wanted[1]).max(room / 2.0));
    let second = wanted[1].min(room - first);
    chip(app, ui, Side::Left, paths[0].as_deref(), Rect::new(x, cy - t.s(11.0), first, t.s(22.0)));
    x += first + t.s(6.0);
    if icon_button(ui, Id::new("folders-swap"), Rect::new(x, cy - t.s(12.0), t.s(26.0), t.s(24.0)), Icon::ArrowSwap, &l("Swap Sides", "交换两侧"), true, false).clicked {
        app.swap_compared_folders();
    }
    x += t.s(26.0) + t.s(6.0);
    chip(app, ui, Side::Right, paths[1].as_deref(), Rect::new(x, cy - t.s(11.0), second, t.s(22.0)));
}

fn shown(path: &Path) -> String {
    crate::core::ssh::display(path)
}

/// A side's folder; a click picks another.
fn chip(app: &mut App, ui: &mut Ui, side: Side, path: Option<&str>, rect: Rect) {
    let t = ui.theme;
    let hit = ui.interact(Id::new("folders-chip").with(side as usize), rect);
    ui.round(rect, t.s(6.0), if hit.hovered { t.hover } else { t.chip });
    let s = t.s(12.0);
    ui.icon(Icon::Folder, Rect::new(rect.x + t.s(8.0), rect.center().y - s / 2.0, s, s), Color::hex(FOLDER));
    let text = Rect::new(rect.x + t.s(25.0), rect.y, (rect.w - t.s(33.0)).max(0.0), rect.h);
    let label = path.map_or_else(|| l("Choose…", "选择…"), str::to_string);
    ui.label_with(text, &label, t.font(11.5), if path.is_some() { t.text2 } else { t.text3 }, Align::Left, Overflow::EllipsisMiddle);
    if let Some(path) = path {
        ui.tooltip(&hit, &format!("{path}\n{}", l("Click to choose another folder", "点击换一个文件夹")));
    }
    if hit.clicked {
        app.choose_compared_folder(side);
    }
}

/// A side with no folder yet, or the one it has while the other is still missing.
fn well(app: &mut App, ui: &mut Ui, side: Side, rect: Rect) {
    let t = ui.theme;
    let folder = app.folders.as_ref().and_then(|f| f.folder(side)).cloned();
    ui.painter.stroke_round_rect(rect, t.s(12.0), 1.0, t.text3.alpha(0.45));
    let icon = t.s(34.0);
    let mut y = rect.center().y - t.s(66.0);
    let c = if folder.is_some() { Color::hex(FOLDER) } else { t.text3 };
    ui.icon(Icon::Folder, Rect::new(rect.center().x - icon / 2.0, y, icon, icon), c);
    y += icon + t.s(10.0);
    let name = folder.as_ref().and_then(|f| f.file_name()).map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| match side {
        Side::Left => l("Folder on the Left", "左侧的文件夹"),
        Side::Right => l("Folder on the Right", "右侧的文件夹"),
    });
    let inside = rect.inset_xy(t.s(20.0), 0.0);
    ui.label_with(Rect::new(inside.x, y, inside.w, t.s(20.0)), &name, t.font_w(14.0, Weight::Semibold), t.text, Align::Center, Overflow::Ellipsis);
    y += t.s(24.0);
    let detail = folder.as_deref().map_or_else(|| l("Drop a folder here", "把文件夹拖到这里"), shown);
    ui.label_with(Rect::new(inside.x, y, inside.w, t.s(18.0)), &detail, t.font(11.5), t.text3, Align::Center, Overflow::EllipsisMiddle);
    y += t.s(30.0);
    let label = if folder.is_some() { l("Choose Another…", "换一个…") } else { l("Choose Folder…", "选择文件夹…") };
    let w = button_width(ui, &label).ceil();
    let b = Rect::new(rect.center().x - w / 2.0, y, w, t.s(28.0)).snapped(ui.painter.scale());
    if button(ui, Id::new("folders-choose").with(side as usize), b, &label, ButtonKind::Secondary, true).clicked {
        app.choose_compared_folder(side);
    }
}

fn list(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect) {
    let t = ui.theme;
    ui.fill(rect, t.panel);
    let mut area = rect;
    let Some(folders) = app.folders.as_mut() else { return };
    let Some(outcome) = folders.outcome.as_ref() else {
        components::spinner(ui, area.center(), t.s(8.0), t.text3);
        let total = folders.comparing.as_ref().map_or(0, |p| p.total.load(Ordering::Relaxed));
        if total > 0 {
            let done = folders.comparing.as_ref().map_or(0, |p| p.done.load(Ordering::Relaxed));
            let text = lf!("{done} of {total} files", "已比较 {done} / {total} 个文件");
            ui.label_with(Rect::new(area.x, area.center().y + t.s(18.0), area.w, t.s(18.0)), &text, t.font(11.5), t.text3, Align::Center, Overflow::Clip);
        }
        return;
    };
    let (total, said) = (outcome.changes.len(), summary(outcome));
    let unreadable: Vec<String> = outcome.unreadable.iter().take(10).cloned().collect();
    if total > 8 || !folders.filter.text.is_empty() {
        let row = area.take_top(t.s(36.0));
        let field = Rect::new(row.x + t.s(8.0), row.y + t.s(8.0), row.w - t.s(16.0), t.s(26.0));
        let (outcome, toggled) = components::file_filter_field(ui, platform, Id::new("folders-filter"), field, &mut folders.filter, folders.filters_by_pattern);
        if matches!(outcome, FieldOutcome::Submit | FieldOutcome::Cancel) {
            if outcome == FieldOutcome::Cancel {
                folders.filter.set_text("");
            }
            app.focus_request = Some(ids::list());
        }
        if toggled {
            app.toggle_pattern_filter();
        }
    }
    let comparing = app.folders.as_ref().is_some_and(|f| f.comparing.is_some());
    if total > 0 || !unreadable.is_empty() || comparing || app.is_applying_edit {
        let foot = area.take_bottom(t.s(30.0));
        ui.hline(foot.x, foot.y, foot.w, t.hairline);
        let mut text = foot.inset_xy(t.s(12.0), 0.0);
        if comparing || app.is_applying_edit {
            let spin = text.take_left(t.s(18.0));
            components::spinner(ui, crate::geom::Point::new(spin.x + t.s(6.0), spin.center().y), t.s(5.0), t.text3);
        }
        if let Some(progress) = app.overwriting.clone() {
            let stop = text.take_right(t.s(24.0));
            let stops = progress.stopped.load(Ordering::Relaxed);
            let b = Rect::new(stop.x, stop.center().y - t.s(11.0), t.s(24.0), t.s(22.0));
            if icon_button(ui, Id::new("folders-stop"), b, Icon::Dismiss, &l("Stop after this file", "复制完这个文件就停"), !stops, false).clicked {
                app.stop_overwriting();
            }
            let (done, total) = (progress.done.load(Ordering::Relaxed), progress.total.load(Ordering::Relaxed));
            ui.label_with(text, &lf!("Copying… {done} of {total}", "正在复制… {done} / {total}"), t.font(11.0), t.text3, Align::Left, Overflow::Ellipsis);
        } else if app.is_applying_edit {
            ui.label_with(text, &l("Undoing…", "正在撤销…"), t.font(11.0), t.text3, Align::Left, Overflow::Ellipsis);
        } else {
            ui.label_with(text, &said, t.font(11.0), t.text3, Align::Left, Overflow::Ellipsis);
            let hit = ui.interact(Id::new("folders-summary"), foot);
            let tip = if unreadable.is_empty() { said.clone() } else { format!("{said}\n{}\n{}", l("Could not be read:", "无法读取："), unreadable.join("\n")) };
            ui.tooltip(&hit, &tip);
        }
    }
    let Some(folders) = app.folders.as_ref() else { return };
    if total == 0 {
        components::empty_state(ui, area, Icon::CheckmarkCircle, &l("No differences", "没有差异"), &said);
        return;
    }

    let list_id = ids::list();
    let memory = list_id.with("folders");
    let key = ListingKey {
        parts: vec![ListingPart {
            project: 0,
            version: folders.outcome.version(),
            staging: false,
            title: String::new(),
            collapsed: folders.collapsed.clone(),
            from: String::new(),
            only_conflicts: false,
            files_apart: false,
        }],
        flat: app.settings.grouping.is_flat(),
        grouping: app.settings.grouping,
        filter: folders.file_filter(),
        folded: HashSet::new(),
        chinese: crate::core::lang::is_chinese(),
    };
    let listing = vs.listing(memory, key, |key| Listing::new(change_tree::side_rows(folders.changes(), key.flat, &key.parts[0].collapsed, &key.filter), Vec::new()));
    let rows = &listing.rows;
    if rows.is_empty() {
        components::no_file_matches(ui, area, &folders.file_filter());
        return;
    }
    let (selected, several, flat, row_h) = (folders.selected.clone(), folders.picked.clone(), app.settings.flat_list, t.s(24.0));
    let mut clicks = RowClicks::default();
    let view = ListView::new(list_id, area, row_h, &listing.ids, selected.as_deref()).multi(&several);
    let result = components::list(ui, vs.list(memory), view, |ui, i, r, _, _| {
        draw_file_row(ui, list_id, &rows[i], i, r, flat.then_some(""), None, true, &mut clicks);
    });
    hover_tip(ui, vs, area, row_h, rows, memory, false);
    if let (Some(set), Some(folders)) = (result.multi.clone(), app.folders.as_mut()) {
        folders.picked = set;
    }
    let mut picked = result.select.clone();
    if let Some(i) = clicks.chevron {
        fold(app, &rows[i]);
    }
    if let Some(i) = result.double_clicked {
        if rows[i].file().is_some() {
            app.focus_viewer();
        } else {
            fold(app, &rows[i]);
        }
    }
    if let Some((i, at)) = result.menu {
        let items = menu(app, &rows[i]);
        app.open_menu(at, items);
    }
    if let Some((key, _, index)) = result.key.filter(|(_, mods, _)| mods.none()) {
        let mut handled = true;
        if key == Key::Escape {
            handled = app.folders.as_mut().is_some_and(|f| !f.filter.text.is_empty() && { f.filter.set_text(""); true });
        } else if let Some(folders) = app.folders.as_mut() {
            match tree_key(key, index.map(|i| &rows[i]), rows, |row| toggle_collapsed(&mut folders.collapsed, row)) {
                Some(TreeKey::Select(row)) => {
                    folders.picked = HashSet::from([row.clone()]);
                    picked = Some(Some(row));
                }
                Some(TreeKey::Open) => app.focus_viewer(),
                Some(TreeKey::Handled) => {}
                None => handled = false,
            }
        }
        if handled {
            ui.consume();
        }
    }
    if let Some(picked) = picked.filter(|p| *p != selected) {
        if let Some(folders) = app.folders.as_mut() {
            folders.selected = picked;
        }
        app.folder_selection_changed();
    }
}

fn fold(app: &mut App, row: &ChangeRow) {
    if let Some(folders) = app.folders.as_mut() {
        toggle_collapsed(&mut folders.collapsed, row);
    }
}

fn menu(app: &App, row: &ChangeRow) -> Vec<MenuItem> {
    let files = app.folders.as_ref().map(|f| f.files_under(&row.id)).unwrap_or_default();
    if let ([file], Some(_)) = (&files[..], row.file()) {
        return app.folder_file_items(file);
    }
    let mut items = app.overwrite_items(&files);
    items.push(MenuItem::separator());
    if row.file().is_some() {
        let paths: Vec<String> = files.into_iter().map(|f| f.path).collect();
        items.push(MenuItem::new(l("Copy Relative Paths", "复制相对路径"), move |app| app.copy_paths(&paths, None)));
        return items;
    }
    let of = row.clone();
    items.extend([
        MenuItem::new(if row.expanded { l("Collapse", "折叠") } else { l("Expand", "展开") }, move |app| fold(app, &of)),
        MenuItem::new(l("Expand All", "全部展开"), |app| {
            if let Some(folders) = app.folders.as_mut() {
                folders.collapsed.clear();
            }
        }),
    ]);
    items
}
