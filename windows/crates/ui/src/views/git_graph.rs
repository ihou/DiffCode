//! The Git graph: the repository's branches and tags beside the commit graph of whichever is picked. It hangs under the
//! branch that opened it, over everything else, where a click outside closes it; or it is docked over the list and the
//! viewer, a part of the window like them (#165).

use std::collections::HashMap;
use std::time::Duration;

use super::caption;
use super::components::{self, ListView, ViewState};
use super::layout_switches;
use super::project_panel::{draw_change_row, flat_list_button, fold_all_button, labels_and_subject, toggle_collapsed, tree_key};
use super::project_panel::{CopiedText, RowClicks, SubjectRoom, TreeKey};
use crate::app::git_graph::{BranchRow, BranchRowKind, SEARCH_LIMIT};
use crate::app::project::{ProjectId, ProjectTab};
use crate::app::{ids, App, MenuItem, PlatformRequest, Popup};
use crate::core::git::LogAuthor;
use crate::core::history::{GitRef, GraphRow, RefKind, RefLabel, Span};
use crate::core::lang::l;
use crate::core::lf;
use crate::core::util::{branch_exact_text, branch_relative_text, commit_date_text, date_time_text};
use crate::geom::{Color, Point, Rect};
use crate::icons::Icon;
use crate::input::{Event, Key};
use crate::layout::{Preset, Region};
use crate::app::settings::AuthorAvatars;
use crate::paint::{CursorIcon, ImageSource, Overflow, Placement, TextStyle, VectorPath, Weight};
use crate::platform::Platform;
use crate::text_field::FieldOutcome;
use crate::ui::{layer, Align, Id, Response, Ui};
use crate::widgets::{icon_button, scroll_area, splitter_clicks};

/// The branch list's width (unscaled): the least it is dragged to, and what it has until it is.
pub const LEAST_BRANCHES: f32 = 140.0;
pub const USUAL_BRANCHES: f32 = 270.0;
/// What the commit graph keeps beside the branch list, at the least (unscaled).
const LEAST_GRAPH: f32 = 520.0;
/// The commit details' width (unscaled, #77): the least they are dragged to, and what they have until they are.
pub const LEAST_DETAILS: f32 = 220.0;
pub const USUAL_DETAILS: f32 = 300.0;
/// What the commits keep beside the details, at the least (unscaled).
const LEAST_COMMITS: f32 = 400.0;
/// Without this much for the commits beside its least, the branch list goes (unscaled): a docked graph can be narrow.
const LEAST_BESIDE_BRANCHES: f32 = 260.0;

/// Where the dropdown sits in `window`: under the branch that opened it (`anchor`), at most 940 × 580 (times
/// `scale`), and wider by the commit details when they show (`details`, #77); maximized, over the whole window below
/// its top bar (`top_bar` tall), with a margin.
pub fn graph_rect(window: Rect, anchor: Point, maximized: bool, top_bar: f32, scale: f32, details: bool) -> Rect {
    if maximized {
        let top = top_bar + 4.0;
        return Rect::new(8.0, top, (window.w - 16.0).max(0.0), (window.h - top - 8.0).max(0.0));
    }
    // The usual width of the details, whatever they are dragged to: a drag moves the line, not the dropdown's edge.
    let extra = if details { USUAL_DETAILS + 1.0 } else { 0.0 };
    let width = ((940.0 + extra) * scale).round().min(window.w - 16.0);
    let top = anchor.y.min(window.h * 0.4);
    let height = (580.0 * scale).round().min(window.h - top - 12.0);
    let left = anchor.x.max(8.0).min(window.w - width - 8.0);
    Rect::new(left, top, width, height)
}

/// The most the branch list may take of a graph `panel` wide (both unscaled): what leaves the commits their room.
pub fn most_branches(panel: f32) -> f32 {
    (panel - 1.0 - LEAST_GRAPH).max(LEAST_BRANCHES)
}

/// How wide the branch list is in a graph `panel` wide (both unscaled): None when it is hidden (`shown` off) or a docked
/// graph (#165) is too narrow for it; otherwise as dragged, or the usual width, within what the panel allows.
pub fn branches_width(shown: bool, chosen: Option<f32>, panel: f32) -> Option<f32> {
    (shown && panel - 1.0 - LEAST_BRANCHES >= LEAST_BESIDE_BRANCHES).then(|| chosen.unwrap_or(USUAL_BRANCHES).clamp(LEAST_BRANCHES, most_branches(panel)))
}

/// The most the details may take of a graph `panel` wide (both unscaled): what leaves the branches and the commits
/// their least.
pub fn most_details(panel: f32) -> f32 {
    (panel - 2.0 - LEAST_BRANCHES - LEAST_COMMITS).max(LEAST_DETAILS)
}

/// How wide the details are in a graph `panel` wide (both unscaled): None when they are hidden (`shown` off) or
/// there is no room for them; otherwise as dragged (`chosen`), or the usual width, within what the panel allows.
pub fn details_width(shown: bool, chosen: Option<f32>, panel: f32) -> Option<f32> {
    (shown && panel - 2.0 - LEAST_BRANCHES - LEAST_COMMITS >= LEAST_DETAILS).then(|| chosen.unwrap_or(USUAL_DETAILS).clamp(LEAST_DETAILS, most_details(panel)))
}

pub fn git_graph(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform) {
    let t = ui.theme;
    ui.with_layer(layer::POPUP, |ui| {
        let window = ui.bounds();
        ui.fill(window, Color::BLACK.alpha(0.06));
        // Under a question (#84) it only shows: the question has the keyboard and the mouse.
        let active = app.popup == Some(Popup::GitGraph);
        if ui.block(Id::new("graph-back"), window).pressed && active {
            app.dismiss_popup(true);
            return;
        }
        let anchor = app.git_graph.anchor.unwrap_or(Point::new(12.0, 4.0));
        let top_bar = caption::bar_height(ui) + app.tabs_height;
        let rect = graph_rect(window, anchor, app.settings.git_graph_maximized, top_bar, t.scale, app.settings.git_graph_details)
            .snapped(ui.painter.scale());
        components::popup_panel(ui, rect, t.s(12.0));
        ui.block(Id::new("graph-panel"), rect);

        // Escape closes from anywhere inside; a filter or the search clears itself first.
        if active && ui.key().is_some_and(|(k, m)| k == Key::Escape && m.none()) && !clears_first(app, ui) {
            ui.consume();
            app.dismiss_popup(true);
            return;
        }

        // The actions along the top (#84), the lists below.
        let bar_h = t.s(34.0);
        let bar = Rect::new(rect.x, rect.y, rect.w, bar_h);
        let body = Rect::new(rect.x, bar.bottom() + 1.0, rect.w, rect.h - bar_h - 1.0);
        parts(app, vs, ui, platform, body);
        if app.popup.is_none() {
            return;
        }
        ui.hline(rect.x, bar.bottom(), rect.w, t.hairline);
        toolbar(app, ui, bar);
    });
}

/// The Git graph docked over the list and the viewer (#165): what the dropdown shows, as a part of the window.
pub fn docked_graph(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect) {
    let t = ui.theme;
    ui.fill(rect, t.panel);
    // Escape lets go of the keyboard; a filter or the search clears itself first.
    let escape = ui.key().is_some_and(|(k, m)| k == Key::Escape && m.none());
    if escape && app.keyboard_region() == Some(Region::Graph) && !clears_first(app, ui) {
        ui.consume();
        app.leave_graph();
    }
    ui.clipped(rect, |ui| {
        let mut body = rect;
        let bar = body.take_top(caption::bar_height(ui));
        if !app.graph_folded() {
            body.take_top(1.0);
            parts(app, vs, ui, platform, body);
            ui.hline(bar.x, bar.bottom(), bar.w, t.hairline);
        }
        docked_toolbar(app, ui, bar);
    });
}

/// Whether Escape empties the filter or the search the keyboard is in.
fn clears_first(app: &App, ui: &Ui) -> bool {
    let g = &app.git_graph;
    (ui.has_focus(ids::graph_filter()) && !g.branch_filter.text.is_empty()) || (ui.has_focus(ids::graph_search()) && !g.query.text.is_empty())
}

/// Under the toolbar: the branches as wide as dragged, the commits beside them, and on the right the picked commit's
/// details (#77), as wide as dragged. (Widths are unscaled.)
fn parts(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, body: Rect) {
    let t = ui.theme;
    // What is picked in the dropdown can close it: the rest of it is not drawn then.
    let popup = app.popup;
    let scale = t.scale.max(0.5);
    let panel = body.w / scale;
    let details = details_width(app.shows_graph_details(), app.settings.git_graph_details_width, panel);
    let rest = panel - details.map_or(0.0, |d| d + 1.0);
    let branches = branches_width(app.settings.git_graph_branches, app.settings.git_graph_branches_width, rest);
    let branches_rect = branches.map(|w| Rect::new(body.x, body.y, t.s(w), body.h));
    let details_rect = details.map(|d| Rect::new(body.right() - t.s(d), body.y, t.s(d), body.h));
    let left = branches_rect.map_or(body.x, |r| r.right() + 1.0);
    let column = Rect::new(left, body.y, (details_rect.map_or(body.right(), |r| r.x - 1.0) - left).max(0.0), body.h);
    if let Some(r) = branches_rect {
        branch_list(app, vs, ui, platform, r);
        ui.vline(r.right(), body.y, body.h, t.hairline);
        if app.popup != popup {
            return;
        }
    }
    let search_h = t.s(38.0);
    search_row(app, ui, platform, Rect::new(column.x, column.y, column.w, search_h));
    commit_graph(app, vs, ui, Rect::new(column.x, column.y + search_h, column.w, (column.h - search_h).max(0.0)), branches.is_some());
    if app.popup != popup {
        return;
    }
    if let (Some(d), Some(dr)) = (details, details_rect) {
        ui.vline(dr.x - 1.0, body.y, body.h, t.hairline);
        details_pane(app, vs, ui, dr);
        if app.popup != popup {
            return;
        }
        // The details are on the right, so a drag to the left widens them.
        let mut w = d;
        let grip = Rect::new(dr.x - 4.0, body.y, 7.0, body.h);
        let split = Id::new("split-graph-details");
        let (ended, reset) = splitter_clicks(ui, split, grip, true, &mut w, LEAST_DETAILS, most_details(panel), -1.0 / scale);
        if reset {
            app.settings.git_graph_details_width = None;
            app.settings.save();
        } else if w != d && ui.st.is_active(split) && (ui.mouse().x - ui.press_pos().x).abs() >= 1.0 {
            app.settings.git_graph_details_width = Some(w);
        }
        if ended {
            app.settings.save();
        }
    }
    // Over both lists' edges, so a drag on the line between them resizes rather than selects. The width is kept; a
    // double-click puts back the usual one.
    let (Some(chosen), Some(r)) = (branches, branches_rect) else { return };
    let mut w = chosen;
    let grip = Rect::new(r.right() - 3.0, body.y, 7.0, body.h);
    let split = Id::new("split-graph-branches");
    let (ended, reset) = splitter_clicks(ui, split, grip, true, &mut w, LEAST_BRANCHES, most_branches(rest), 1.0 / scale);
    if reset {
        app.settings.git_graph_branches_width = None;
        app.settings.save();
    } else if w != chosen && ui.st.is_active(split) && (ui.mouse().x - ui.press_pos().x).abs() >= 1.0 {
        // Only a drag that moved: a click on the line leaves the width as it was.
        app.settings.git_graph_branches_width = Some(w);
    }
    if ended {
        app.settings.save();
    }
}

// MARK: - Branches

fn branch_list(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect) {
    let t = ui.theme;
    let filter_h = t.s(38.0);
    let field = Rect::new(rect.x + t.s(8.0), rect.y + t.s(8.0), rect.w - t.s(16.0), t.s(24.0));
    // Down from the filter goes into the list.
    if ui.has_focus(ids::graph_filter()) && ui.take_key(Key::Down, crate::input::Modifiers::NONE) {
        ui.focus(ids::graph_branches());
    }
    match components::filter_field(ui, platform, ids::graph_filter(), field, &mut app.git_graph.branch_filter, &l("Filter branches", "筛选分支")) {
        FieldOutcome::Submit => ui.focus(ids::graph_branches()),
        FieldOutcome::Cancel => app.git_graph.branch_filter.set_text(""),
        _ => {}
    }

    let area = Rect::new(rect.x, rect.y + filter_h, rect.w, rect.h - filter_h);
    let listing = app.git_graph.branch_listing();
    let rows = &listing.rows;
    let list_id = ids::graph_branches();
    let focused = ui.has_focus(list_id);
    if components::speed_search(ui, focused, &mut app.git_graph.branch_filter, false) {
        ui.request_repaint();
    }
    let selectable = |i: usize| rows[i].is_selectable();
    let selected = app.git_graph.selected_branch_id.clone();
    let picked = app.git_graph.selected_branch_ids.clone();
    let mem = vs.list(Id::new("graph-branches-memory"));
    mem.scroll = app.git_graph.branch_scroll;
    // Ctrl+click picks several branches, which the graph then shows together (#73).
    let view = ListView::new(list_id, area, t.s(26.0), &listing.ids, selected.as_deref()).selectable(&selectable).multi(&picked);
    // Local branches no remote has yet (#82).
    let never = |i: usize| app.is_never_pushed(&rows[i]);
    let favorite = |i: usize| matches!(&rows[i].kind, BranchRowKind::Ref(reference) if app.git_graph.is_favorite(reference));
    // In a narrow list the names come first.
    let (show_date, show_star) = (rect.w >= t.s(210.0), rect.w >= t.s(170.0));
    let result = components::list(ui, mem, view, |ui, i, r, _, _| branch_row(ui, &rows[i], r, never(i), show_star && favorite(i), show_date));
    branch_tip(ui, vs, area, rows, &never, &favorite);
    app.git_graph.branch_scroll = vs.list(Id::new("graph-branches-memory")).scroll;

    if let Some(Some(id)) = &result.select {
        if let Some(row) = rows.iter().find(|r| &r.id == id) {
            app.pick_branch_row(&row.clone());
        }
    }
    if let Some(set) = result.multi.clone() {
        app.pick_branch_rows(set, rows);
    }
    if let Some(i) = result.clicked {
        if !rows[i].is_selectable() {
            app.pick_branch_row(&rows[i].clone());
        }
    }
    // A double-click on a branch checks it out (#36), or shows what changed since it as Settings says (#131).
    if let Some(i) = result.double_clicked {
        if let BranchRowKind::Ref(r) = &rows[i].kind {
            app.graph_open(r.clone());
        }
    }
    if let Some((i, at)) = result.menu {
        let items = app.graph_branch_menu(&rows[i].clone());
        if !items.is_empty() {
            app.open_menu(at, items);
        }
    }
    if let Some((key, mods, _)) = result.key {
        if key == Key::Space && mods.none() {
            if let Some(row) = rows.iter().find(|r| Some(&r.id) == app.git_graph.selected_branch_id.as_ref()) {
                if let BranchRowKind::Ref(reference) = &row.kind { app.toggle_graph_favorite(reference); }
            }
            ui.consume();
        }
        if (key == Key::Tab || key == Key::Right) && mods.none() {
            ui.consume();
            ui.focus(ids::graph());
        }
    }
}

fn branch_row(ui: &mut Ui, row: &BranchRow, rect: Rect, never_pushed: bool, favorite: bool, show_date: bool) {
    let t = ui.theme;
    let r = rect.inset_xy(t.s(12.0), 0.0);
    let indent = t.s(row.depth as f32 * 16.0);
    let r = Rect::new(r.x + indent, r.y, (r.w - indent).max(0.0), r.h);
    let cy = r.center().y;
    match &row.kind {
        BranchRowKind::Section { title, count, expanded, .. } => {
            let s = t.s(10.0);
            let icon = if *expanded { Icon::ChevronDown } else { Icon::ChevronRight };
            ui.icon(icon, Rect::new(r.x + t.s(1.0), cy - s / 2.0, s, s), t.text3);
            let font = t.font_w(10.5, Weight::Semibold);
            let upper = title.to_uppercase();
            let x = r.x + t.s(18.0);
            let w = ui.text_width(&upper, font).ceil();
            ui.label_with(Rect::new(x, r.y, w + 1.0, r.h), &upper, font, t.text3, Align::Left, Overflow::Clip);
            ui.label(Rect::new(x + w + t.s(6.0), r.y, t.s(40.0), r.h), &count.to_string(), t.font(10.5), t.text3);
        }
        BranchRowKind::Group { title, count, expanded, .. } => {
            let arrow = if *expanded { Icon::ChevronDown } else { Icon::ChevronRight };
            ui.icon(arrow, Rect::new(r.x, cy - t.s(4.0), t.s(8.0), t.s(8.0)), t.text3);
            ui.icon(if *expanded { Icon::FolderOpen } else { Icon::Folder }, Rect::new(r.x + t.s(16.0), cy - t.s(6.0), t.s(12.0), t.s(12.0)), t.text3);
            let count = count.to_string();
            let w = ui.text_width(&count, t.font(10.5)).ceil();
            ui.label_with(Rect::new(r.x + t.s(34.0), r.y, (r.w - t.s(40.0) - w).max(0.0), r.h), title, t.font(12.5), t.text3, Align::Left, Overflow::EllipsisMiddle);
            ui.label(Rect::new(r.right() - w, r.y, w + 1.0, r.h), &count, t.font(10.5), t.text3);
        }
        BranchRowKind::Scope { title, icon, .. } => {
            let s = t.s(13.0);
            ui.icon(*icon, Rect::new(r.x + t.s(1.5), cy - s / 2.0, s, s), t.text2);
            let x = r.x + t.s(22.0);
            ui.label(Rect::new(x, r.y, r.right() - x, r.h), title, t.font_w(12.5, Weight::Medium), t.text);
        }
        BranchRowKind::Ref(gr) => {
            let s = t.s(12.0);
            let x0 = r.x + t.s(10.0);
            let (icon, color) = ref_icon(ui, gr);
            ui.icon(icon, Rect::new(x0 + t.s(2.0), cy - s / 2.0, s, s), color);
            let mut right = r.right();
            if show_date {
                let relative = branch_relative_text(gr.date);
                if !relative.is_empty() {
                    let df = t.font(10.5);
                    let dw = ui.text_width(&relative, df).ceil();
                    ui.label_with(Rect::new(right - dw, r.y, dw + 1.0, r.h), &relative, df, t.text3, Align::Left, Overflow::Clip);
                    right -= dw + t.s(6.0);
                }
            }
            if favorite {
                let size = t.s(11.0);
                ui.icon(Icon::Star, Rect::new(right - size, cy - size / 2.0, size, size), t.text2);
                right -= size + t.s(6.0);
            }
            if gr.upstream_gone {
                let gs = t.s(11.0);
                // A cloud struck through: the upstream is gone.
                let g = Rect::new(right - gs, cy - gs / 2.0, gs, gs);
                ui.icon(Icon::Cloud, g, t.text3);
                ui.painter.line(Point::new(g.x + 1.0, g.y + 1.0), Point::new(g.right() - 1.0, g.bottom() - 1.0), 1.2, t.text3);
                right -= gs + t.s(6.0);
            }
            if never_pushed {
                let mark = components::unpushed_mark(ui, Point::new(right, cy));
                right = mark.x - t.s(6.0);
            }
            let small = t.font_w(10.5, Weight::Medium);
            for text in [(gr.behind > 0).then(|| format!("↓{}", gr.behind)), (gr.ahead > 0).then(|| format!("↑{}", gr.ahead))].into_iter().flatten() {
                let w = ui.text_width(&text, small).ceil();
                ui.label_with(Rect::new(right - w, r.y, w + 1.0, r.h), &text, small, t.text2, Align::Left, Overflow::Clip);
                right -= w + t.s(6.0);
            }
            let x = x0 + t.s(22.0);
            let font = t.font_w(12.5, if gr.is_head { Weight::Semibold } else { Weight::Regular });
            let label = if row.full_name {
                gr.name.strip_prefix("refs/heads/").unwrap_or(&gr.short_name)
            } else {
                gr.short_name.rsplit('/').next().unwrap_or(&gr.short_name)
            };
            ui.label_with(Rect::new(x, r.y, (right - x - t.s(4.0)).max(0.0), r.h), label, font, t.text, Align::Left, Overflow::EllipsisMiddle);
        }
    }
}

fn ref_icon(ui: &Ui, r: &GitRef) -> (Icon, Color) {
    let t = ui.theme;
    if r.is_head {
        return (Icon::Checkmark, t.added);
    }
    let icon = match r.kind {
        RefKind::Local => Icon::Branch,
        RefKind::Remote => Icon::Cloud,
        RefKind::Tag => Icon::Tag,
    };
    (icon, t.text3)
}

fn branch_tip(ui: &mut Ui, vs: &mut ViewState, area: Rect, rows: &[BranchRow], never: &dyn Fn(usize) -> bool, favorite: &dyn Fn(usize) -> bool) {
    let Some((i, rect)) = hovered_row(ui, vs, area, Id::new("graph-branches-memory"), rows.len(), ui.theme.s(26.0)) else { return };
    let BranchRowKind::Ref(r) = &rows[i].kind else { return };
    let mut lines = vec![r.short_name.clone()];
    let exact = branch_exact_text(r.date);
    if !exact.is_empty() {
        let relative = branch_relative_text(r.date);
        lines.push(if relative.is_empty() {
            lf!("Updated {exact}", "更新于 {exact}")
        } else {
            lf!("Updated {exact} ({relative})", "更新于 {exact}（{relative}）")
        });
    }
    lines.push(if favorite(i) { l("Favorite · Space or right-click to remove", "已收藏 · 按空格或右键取消") } else { l("Space or right-click to add to favorites", "按空格或右键添加到收藏") });
    if let Some(up) = &r.upstream {
        lines.push(if r.upstream_gone { lf!("Upstream {up} is gone", "上游 {up} 已不存在") } else { lf!("Tracking {up}", "跟踪 {up}") });
    }
    if never(i) {
        lines.push(l("Not pushed: on no remote yet", "未推送：还没有推送到任何远程"));
    }
    let id = ids::graph_branches().with(("row", &rows[i].id));
    let response = Response { id, rect, hovered: ui.is_hovered(id), ..Default::default() };
    ui.tooltip(&response, &lines.join("\n"));
}

/// The row under the pointer in a list drawn by `components::list`, and where it is.
pub(super) fn hovered_row(ui: &mut Ui, vs: &mut ViewState, area: Rect, memory: Id, count: usize, row_h: f32) -> Option<(usize, Rect)> {
    let m = ui.mouse();
    if !area.contains(m) {
        return None;
    }
    let pad = ui.theme.s(components::LIST_PAD);
    let offset = vs.list(memory).scroll.offset;
    let i = ((m.y - area.y + offset - pad) / row_h).floor();
    if i < 0.0 || i as usize >= count {
        return None;
    }
    let y = area.y + pad + i * row_h - offset;
    Some((i as usize, Rect::new(area.x, y, area.w, row_h)))
}

// MARK: - Search (#78)

/// Over the commits: the search box, the author menu, and at either end the button that shows or hides what is beside
/// them, the branches (#165) and the commit details (#77).
fn search_row(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect) {
    let t = ui.theme;
    let button = |x: f32| Rect::new(x, rect.y + t.s(8.0), t.s(26.0), t.s(24.0));
    let list = button(rect.x + t.s(6.0));
    // The details' button, unless the list below shows them (#179).
    let below = app.graph_details_are_below();
    let b = button(rect.right() - t.s(8.0) - t.s(26.0));
    let who = if below { b } else { button(b.x - t.s(2.0) - t.s(26.0)) };
    let field_x = list.right() + t.s(4.0);
    let field = Rect::new(field_x, rect.y + t.s(8.0), (who.x - t.s(4.0) - field_x).max(0.0), t.s(24.0));
    let branches = app.settings.git_graph_branches;
    let tip = if branches { l("Hide branches", "隐藏分支列表") } else { l("Show branches", "显示分支列表") };
    if icon_button(ui, Id::new("graph-branches"), list, Icon::PanelLeft, &tip, true, branches).clicked {
        // The keyboard was in the list that goes: over to the commits.
        if branches && (ui.has_focus(ids::graph_branches()) || ui.has_focus(ids::graph_filter())) {
            ui.focus(ids::graph());
        }
        app.settings.git_graph_branches = !branches;
        app.settings.save();
    }
    // Down from the search goes into the commits.
    if ui.has_focus(ids::graph_search()) && ui.take_key(Key::Down, crate::input::Modifiers::NONE) {
        ui.focus(ids::graph());
    }
    let was = app.git_graph.is_filtering();
    let before = app.git_graph.query.text.clone();
    match components::filter_field_with(ui, platform, ids::graph_search(), field, &mut app.git_graph.query, &l("Search message, author or hash", "搜索提交信息、作者或哈希"), Icon::Search) {
        FieldOutcome::Submit => ui.focus(ids::graph()),
        FieldOutcome::Cancel => app.git_graph.query.set_text(""),
        _ => {}
    }
    if app.git_graph.query.text != before {
        app.graph_filter_changed(was);
    }
    let picked = app.git_graph.author.is_some();
    if icon_button(ui, Id::new("graph-author"), who, Icon::Person, &l("Filter by author", "按作者筛选"), true, picked).clicked {
        let at = Point::new(who.x, who.bottom() + t.s(2.0));
        app.with_graph_authors(move |app| {
            let items = graph_author_menu(app);
            app.open_menu(at, items);
        });
    }
    if below {
        return;
    }
    let shown = app.settings.git_graph_details;
    let tip = if shown { l("Hide commit details", "隐藏提交详情") } else { l("Show commit details", "显示提交详情") };
    if icon_button(ui, Id::new("graph-details"), b, Icon::PanelRight, &tip, true, shown).clicked {
        app.settings.git_graph_details = !shown;
        app.settings.save();
    }
}

/// How many authors the author menu names; the search box finds the rest.
const AUTHORS_SHOWN: usize = 30;

/// The graph's author menu (#78): everyone, me, then those who wrote the most of the scope's commits.
fn graph_author_menu(app: &App) -> Vec<MenuItem> {
    let g = &app.git_graph;
    let picked = |author: Option<&LogAuthor>| match (author, &g.author) {
        (None, None) => true,
        (Some(a), Some(b)) => a.is_same(b),
        _ => false,
    };
    let pick = |author: Option<LogAuthor>| move |app: &mut App| app.filter_graph_by(author);
    let mut items = vec![MenuItem::new(l("All Authors", "所有作者"), pick(None)).checked(picked(None))];
    if let Some(me) = app.graph_me() {
        let label = me.label().to_string();
        items.push(MenuItem::separator());
        let checked = picked(Some(&me));
        items.push(MenuItem::new(lf!("Me ({label})", "我（{label}）"), pick(Some(me))).checked(checked));
    }
    if !g.authors.is_empty() {
        items.push(MenuItem::separator());
    }
    for author in g.authors.iter().take(AUTHORS_SHOWN) {
        let (label, count) = (author.label(), author.commits);
        items.push(MenuItem::new(format!("{label}  ·  {count}"), pick(Some(author.clone()))).checked(picked(Some(author))));
    }
    if g.authors.len() > AUTHORS_SHOWN {
        let rest = g.authors.len() - AUTHORS_SHOWN;
        items.push(MenuItem::new(lf!("{rest} more: type a name in the search box", "还有 {rest} 位：在搜索框里输入名字"), |_| {}).disabled(true));
    }
    items
}

// MARK: - Details (#77)

/// On the right of the commits: the selected commit's whole message, who wrote it and when, its hash, and the files
/// it changed. A click on a file shows its diff in the Log.
fn details_pane(app: &mut App, vs: &mut ViewState, ui: &mut Ui, rect: Rect) {
    let t = ui.theme;
    app.load_graph_details();
    let g = &app.git_graph;
    let Some(commit) = g.selected_commit_id.as_ref().and_then(|id| g.rows.iter().find(|r| &r.commit.hash == id)).map(|r| r.commit.clone()) else {
        components::empty_state(ui, rect, Icon::DocumentText, &l("No commit selected", "未选中提交"), "");
        return;
    };
    let loaded = g.details.as_ref().filter(|d| d.hash == commit.hash);
    let raw = loaded.map_or_else(|| commit.subject.clone(), |d| d.message.trim_end().to_string());
    let message = crate::commit_emoji::display(&raw);
    let count = loaded.map(|d| d.files.len());

    // The message, laid out to the pane's width; then who, when, the hash, and what a merge joined.
    let pad = t.s(12.0);
    let max_w = (rect.w - 2.0 * pad).max(10.0);
    let mut style = TextStyle::new(t.font(12.5));
    style.max_width = Some(max_w);
    style.overflow = Overflow::Wrap;
    let text_h = ui.text_layout(&message, style).size().h;
    let line = t.s(17.0);
    // Who, when, the hash, what a merge joined, and the branches that hold it (#82).
    let meta_lines = if commit.is_merge() { 5.0 } else { 4.0 };
    let branches = loaded.map(|d| d.branches.clone()).unwrap_or(None);
    let unpushed = g.unpushed.contains(&commit.hash);
    let face = (app.settings.author_avatars != AuthorAvatars::Off).then(|| app.author_picture(&commit.email, app.git_graph.on_github));
    let content_h = t.s(10.0) + text_h + t.s(10.0) + meta_lines * line + t.s(8.0);
    // As tall as it needs, up to a little over half: the files have the rest.
    let head_h = content_h.min(rect.h * 0.55).max(0.0);
    let head = Rect::new(rect.x, rect.y, rect.w, head_h);
    let scroll_id = Id::new("graph-details-scroll");
    if vs.appeared(Id::new("graph-details-of").with(commit.hash.as_str())) {
        vs.scroll(scroll_id).offset = 0.0;
    }
    let scroll = vs.scroll(scroll_id);
    scroll_area(ui, scroll_id, head, content_h, scroll);
    let offset = scroll.offset;
    let text_rect = Rect::new(rect.x + pad, rect.y + t.s(10.0) - offset, max_w, text_h);

    // The message is text to select and copy from: a read-only field, the whole of it at its scrolled place.
    let field_id = ids::graph_message();
    let mut field = std::mem::take(&mut app.git_graph.details_view);
    (field.multiline, field.read_only) = (true, true);
    if field.text != message {
        field.set_text(&message);
    }
    if ui.has_focus(field_id) && !ui.is_consumed() {
        if let Some(event @ (Event::Key { .. } | Event::Text(_) | Event::Preedit { .. })) = ui.event.clone() {
            let mut copied = CopiedText(None);
            match field.handle(&event, &mut copied) {
                FieldOutcome::Ignored => {}
                FieldOutcome::Cancel => {
                    ui.consume();
                    ui.focus(ids::graph());
                }
                _ => {
                    ui.consume();
                    ui.request_repaint();
                }
            }
            if let Some(text) = copied.0 {
                app.requests.push(PlatformRequest::Copy(text));
            }
        }
    }
    let visible = text_rect.intersect(&head);
    let hit = ui.interact(field_id, visible);
    if hit.hovered || hit.dragging {
        ui.set_cursor(CursorIcon::Text);
    }
    if hit.secondary {
        let selected = field.text[field.selection()].to_string();
        let all = raw;
        let mut items = Vec::new();
        if !selected.is_empty() {
            items.push(MenuItem::new(l("Copy", "复制"), move |app| app.requests.push(PlatformRequest::Copy(selected.clone()))));
        }
        items.push(MenuItem::new(l("Copy Commit Message", "复制提交信息"), move |app| {
            app.requests.push(PlatformRequest::Copy(all.clone()));
            app.show_toast(l("Copied the commit message", "已复制提交信息"));
        }));
        app.open_menu(ui.mouse(), items);
    }
    let hash = commit.short_hash();
    let mut copy_hash = false;
    ui.clipped(head, |ui| {
        field.draw_text(ui, field_id, text_rect, "", t.font(12.5), ui.has_focus(field_id), &hit);
        let f = t.font(11.0);
        let mut y = text_rect.bottom() + t.s(10.0);
        let who = if commit.email.is_empty() { commit.author.clone() } else { format!("{} <{}>", commit.author, commit.email) };
        let mut wx = text_rect.x;
        if let Some(picture) = &face {
            let s = t.s(15.0);
            components::author_avatar(ui, Rect::new(wx, y + (line - s) / 2.0, s, s), &commit.author, picture.as_ref());
            wx += s + t.s(5.0);
        }
        ui.label_with(Rect::new(wx, y, (text_rect.x + max_w - wx).max(0.0), line), &who, f, t.text3, Align::Left, Overflow::EllipsisMiddle);
        y += line;
        ui.label(Rect::new(text_rect.x, y, max_w, line), &date_time_text(commit.date), f, t.text3);
        y += line;
        // The hash copies the full hash.
        let long: String = commit.hash.chars().take(12).collect();
        let hash_font = t.mono(11.0);
        let hw = ui.text_width(&long, hash_font).ceil();
        let icon = t.s(10.0);
        let b = Rect::new(text_rect.x, y, hw + t.s(4.0) + icon, line);
        let r = ui.interact(Id::new("graph-copy-hash"), b.inset(-t.s(2.0)).intersect(&head));
        let color = if r.hovered { t.text2 } else { t.text3 };
        ui.label_with(Rect::new(b.x, b.y, hw + 1.0, b.h), &long, hash_font, color, Align::Left, Overflow::Clip);
        ui.icon(Icon::Copy, Rect::new(b.right() - icon, b.center().y - icon / 2.0, icon, icon), color);
        ui.tooltip(&r, &l("Copy full hash", "复制完整哈希"));
        copy_hash = r.clicked;
        y += line;
        if commit.is_merge() {
            let parents: Vec<String> = commit.parents.iter().map(|p| p.chars().take(7).collect()).collect();
            let (en, zh) = (parents.join(", "), parents.join("、"));
            ui.label(Rect::new(text_rect.x, y, max_w, line), &lf!("Merge of {en}", "合并自 {zh}"), f, t.text3);
            y += line;
        }
        let branches_rect = Rect::new(text_rect.x, y, max_w, line);
        if branches_rect.bottom() > head.y && branches_rect.y < head.bottom() {
            components::branches_line(ui, Id::new("graph-commit-branches"), branches_rect, branches.as_deref(), unpushed);
        }
    });
    app.git_graph.details_view = field;
    if copy_hash {
        app.requests.push(PlatformRequest::Copy(commit.hash.clone()));
        app.show_toast(lf!("Copied {hash}", "已复制 {hash}"));
    }

    // The files it changed.
    ui.hline(rect.x, head.bottom(), rect.w, t.hairline);
    let header = Rect::new(rect.x + pad, head.bottom() + 1.0, rect.w - 2.0 * pad, t.s(26.0));
    let title = l("Changed files", "改动的文件");
    let hf = t.font_w(10.5, Weight::Semibold);
    let tw = ui.text_width(&title, hf).ceil();
    ui.label_with(Rect::new(header.x, header.y, tw + 1.0, header.h), &title, hf, t.text3, Align::Left, Overflow::Clip);
    let area = Rect::new(rect.x, header.bottom(), rect.w, (rect.bottom() - header.bottom()).max(0.0));
    let button = |place: f32| Rect::new(rect.right() - t.s(8.0) - t.s(26.0) * (place + 1.0), header.center().y - t.s(12.0), t.s(26.0), t.s(24.0));
    flat_list_button(app, ui, Id::new("graph-files-flat"), button(0.0), true);
    let Some(count) = count else {
        components::spinner(ui, area.center(), t.s(6.0), t.text3);
        return;
    };
    ui.label(Rect::new(header.x + tw + t.s(6.0), header.y, t.s(40.0), header.h), &count.to_string(), t.font(10.5), t.text3);
    // Docked, the file whose diff is on screen beside them (#179).
    let project = app.git_graph.project.filter(|id| app.graph_docked() && app.tab_on_top(*id) == Some(ProjectTab::Log)).and_then(|id| app.project(id));
    let on_screen = project.filter(|p| p.selected_commit_id.as_ref() == Some(&commit.hash)).and_then(|p| p.selected_commit_file_id.clone());
    app.git_graph.show_on_screen(on_screen.clone(), app.settings.files_apart);
    // The files as they are listed, kept while they are this commit's.
    let list_id = ids::graph_files();
    let kept = |app: &App, vs: &mut ViewState| Some(vs.listing(list_id.with("rows"), app.graph_files_key()?, |key| app.graph_files_listing(key)));
    let Some(mut listing) = kept(app, vs) else { return };
    if let Some(all) = listing.fold_all.filter(|all| fold_all_button(ui, Id::new("graph-files-fold-all"), button(1.0), *all)) {
        app.fold_or_open_in_graph(all);
        listing = kept(app, vs).unwrap_or(listing);
    }
    let (rows, row_ids) = (&listing.rows, &listing.ids);
    let mut clicks = RowClicks::default();
    let (docked, flat) = (app.graph_docked(), app.settings.flat_list);
    let selected = app.git_graph.picked_row.clone().or(on_screen);
    let view = ListView::new(list_id, area, t.s(24.0), row_ids, selected.as_deref()).draggable();
    let result = components::list(ui, vs.list(list_id.with("memory")), view, |ui, i, r, _, _| {
        let is_marked = app.git_graph.project.and_then(|id| app.project(id)).is_some_and(|p| rows[i].is_marked(&p.marks));
        draw_change_row(ui, list_id, &rows[i], i, r, flat.then_some(""), None, is_marked, &mut clicks);
    });
    if let Some(i) = clicks.chevron.or(result.double_clicked.filter(|i| rows[*i].file().is_none())) {
        toggle_collapsed(&mut app.git_graph.folded, &rows[i]);
    }
    if let Some((i, rect)) = hovered_row(ui, vs, area, list_id.with("memory"), rows.len(), t.s(24.0)).filter(|(i, _)| rows[*i].file().is_some()) {
        let id = list_id.with(("tip", i));
        let response = Response { id, rect, hovered: true, ..Default::default() };
        let tip = if docked { l("Show the diff", "查看差异") } else { l("Show the diff in the Log", "在「历史」中查看差异") };
        ui.tooltip(&response, &tip);
    }
    // On its own, a file leads to the Log: the arrow keys only go to it, a click or Enter opens it.
    let mut open = result.clicked.and_then(|i| rows[i].file());
    if let Some(picked) = result.select.flatten() {
        match rows.iter().find(|r| r.id == picked).and_then(|r| r.file()).filter(|_| docked) {
            Some(file) => open = Some(file),
            None => app.git_graph.picked_row = Some(picked),
        }
    }
    if let Some(i) = result.drag {
        if let Some(id) = app.git_graph.project {
            app.drag_graph_commit_changes(&rows[i].id, id, &commit.hash);
        }
    }
    if let Some((key, _, index)) = result.key.filter(|(_, mods, _)| mods.none()) {
        let row = index.map(|i| &rows[i]);
        match tree_key(key, row, rows, |row| toggle_collapsed(&mut app.git_graph.folded, row)) {
            Some(TreeKey::Select(row)) => app.git_graph.picked_row = Some(row),
            Some(TreeKey::Open) if docked => app.focus_viewer(),
            Some(TreeKey::Open) => open = row.and_then(|r| r.file()),
            _ => {}
        }
        if matches!(key, Key::Left | Key::Right | Key::Enter) {
            ui.consume();
        }
    }
    if let Some(file) = open.cloned() {
        app.git_graph.picked_row = None;
        app.show_commit_file_in_log(commit.hash.clone(), Some(file));
    }
}

// MARK: - Commit graph

/// `has_branches`: the branch list shows beside them.
fn commit_graph(app: &mut App, vs: &mut ViewState, ui: &mut Ui, area: Rect, has_branches: bool) {
    let t = ui.theme;
    let g = &app.git_graph;
    if g.rows.is_empty() {
        if g.is_loading {
            late_spinner(app, ui, area.center(), t.s(7.0));
        } else if g.is_filtering() && g.error.is_none() {
            let detail = if g.searched_part {
                if app.graph_docked() {
                    lf!(
                        "Only the latest {SEARCH_LIMIT} commits were searched; list the commits in the Log to search older ones.",
                        "只搜索了最近 {SEARCH_LIMIT} 个提交，更早的请在「历史」里列出提交后搜索。"
                    )
                } else {
                    lf!(
                        "Only the latest {SEARCH_LIMIT} commits were searched; search older ones in the Log.",
                        "只搜索了最近 {SEARCH_LIMIT} 个提交，更早的请在「历史」里搜索。"
                    )
                }
            } else {
                String::new()
            };
            components::empty_state(ui, area, Icon::Search, &l("No matching commits", "没有匹配的提交"), &detail);
        } else {
            let title = if g.error.is_none() { l("No commits yet", "还没有提交") } else { l("Could not read the history", "无法读取提交历史") };
            components::empty_state(ui, area, Icon::Branch, &title, g.error.as_deref().unwrap_or(""));
        }
        return;
    }
    let list_id = ids::graph();
    let memory = Id::new("graph-commits-memory");
    if std::mem::take(&mut app.git_graph.reveal) {
        vs.reset_list(memory);
    }
    let g = &app.git_graph;
    let row_ids: Vec<String> = g.rows.iter().map(|r| r.commit.hash.clone()).collect();
    let selected = g.selected_commit_id.clone();
    let multi = g.selected_commit_ids.clone();
    let lanes = shown_lanes(g.lane_count, area.w, t.s(14.0));
    let mem = vs.list(memory);
    if mem.scroll.offset == 0.0 {
        mem.scroll = app.git_graph.graph_scroll;
    }
    let row_h = t.s(26.0);
    // Commits that come on top of the same ones, while the graph is docked, leave those on screen where they are.
    let view = ListView::new(list_id, area, row_h, &row_ids, selected.as_deref()).multi(&multi).steady();
    let columns = Columns::fitting(area.w / t.scale.max(0.5));
    let rows = &app.git_graph.rows;
    let mut dates = HashMap::new();
    // The labels drawn this frame, where they are and what they stand for (#36).
    let mut chips: Vec<(Rect, Vec<RefLabel>)> = Vec::new();
    let (unpushed, on_github, avatars) = (&app.git_graph.unpushed, app.git_graph.on_github, app.settings.author_avatars);
    let result = components::list(ui, mem, view, |ui, i, r, _, _| {
        let commit = &rows[i].commit;
        let date = dates.entry(commit.date).or_insert_with(|| commit_date_text(commit.date)).clone();
        let avatar = (avatars != AuthorAvatars::Off).then(|| app.author_picture(&commit.email, on_github));
        chips.extend(graph_row(ui, &rows[i], lanes, r, &date, unpushed.contains(&commit.hash), avatar, columns));
    });
    let chip_at = |at: Point| chips.iter().find(|(r, _)| r.inset_xy(-2.0, -3.0).contains(at)).map(|(_, labels)| labels.clone());
    let mem = vs.list(memory);
    app.git_graph.graph_scroll = mem.scroll;
    // The whole message, who and when, on a card (#55).
    if let Some((i, rect)) = hovered_row(ui, vs, area, memory, rows.len(), row_h) {
        let commit = rows[i].commit.clone();
        let id = list_id.with(("row", &commit.hash));
        let response = Response { id, rect, hovered: ui.is_hovered(id), ..Default::default() };
        if let Some(root) = app.git_graph.project.and_then(|p| app.project(p)).map(|p| p.url.clone()) {
            let on_github = app.git_graph.on_github;
            ui.commit_card(&response, || app.commit_card(&root, &commit, on_github));
        }
    }

    let g = &mut app.git_graph;
    if let Some(set) = result.multi.clone() {
        g.selected_commit_ids = set;
    }
    if let Some(sel) = result.select.clone() {
        if result.multi.is_none() {
            g.selected_commit_ids = sel.iter().cloned().collect();
        }
        g.selected_commit_id = sel;
    }
    if result.at_end && g.has_more && !g.is_loading {
        app.load_git_graph(false, 0);
    }
    if result.select.is_some() {
        app.graph_commit_picked();
    }
    if let Some(i) = result.double_clicked {
        // On a label, the branch is checked out (or compared, #131); elsewhere the commit shows in the Log.
        match chip_at(ui.mouse()) {
            Some(labels) if labels.len() == 1 => app.graph_open_label(&labels[0]),
            _ => {
                let hash = app.git_graph.rows[i].commit.hash.clone();
                app.show_commit_in_log(hash);
            }
        }
        return;
    }
    if let Some((i, at)) = result.menu {
        // A label's menu is the branch's or tag's own; elsewhere the commit's.
        let items = match chip_at(at).map(|labels| app.graph_label_menu(&labels)) {
            Some(items) if !items.is_empty() => items,
            _ => app.graph_commit_menu(i),
        };
        if !items.is_empty() {
            app.open_menu(at, items);
        }
    }
    if let Some((key, mods, row)) = result.key {
        if key == Key::Enter && mods.none() {
            ui.consume();
            if let Some(hash) = row.and_then(|i| app.git_graph.rows.get(i)).map(|r| r.commit.hash.clone()) {
                app.show_commit_in_log(hash);
            }
        } else if (key == Key::Tab || key == Key::Left) && mods.none() {
            ui.consume();
            if has_branches {
                ui.focus(ids::graph_branches());
            }
        }
    }
}

/// A spinner for what is usually done before anyone could see it: it comes only once that has taken a while.
fn late_spinner(app: &App, ui: &mut Ui, center: Point, radius: f32) {
    const WHILE: Duration = Duration::from_millis(300);
    let Some(since) = app.git_graph.loading_since else { return };
    match WHILE.checked_sub(since.elapsed()) {
        Some(left) => ui.repaint_after(left + Duration::from_millis(1)),
        None => components::spinner(ui, center, radius, ui.theme.text3),
    }
}

/// What a commit's row shows beside its message. A docked graph (#165) can be narrow, and the message comes first: the
/// hash goes, then the date, then the author. The details have them all.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Columns {
    author: bool,
    date: bool,
    hash: bool,
}

impl Columns {
    /// In a list `width` wide (unscaled).
    fn fitting(width: f32) -> Columns {
        Columns { author: width >= 380.0, date: width >= 460.0, hash: width >= 560.0 }
    }
}

pub fn lanes_width(ui: &Ui, lanes: usize) -> f32 {
    lanes as f32 * ui.theme.s(14.0) + 6.0
}

/// Of the `needed` lanes, how many the graph column shows beside commits `width` wide, with lanes `lane` apart: all of
/// them that fit in a third of the width, and never fewer than 12, so a wider (or maximized) graph shows more. Lines in
/// the lanes beyond are cut off at the column's edge.
fn shown_lanes(needed: usize, width: f32, lane: f32) -> usize {
    let fit = ((width / 3.0 - 6.0) / lane).floor().max(0.0) as usize;
    needed.min(fit.max(12)).max(1)
}

/// The same for the Log's list (#94), narrower than the graph: what fits in a quarter of it, and at least 2.
pub fn log_lanes(needed: usize, width: f32, lane: f32) -> usize {
    let fit = ((width / 4.0 - 6.0) / lane).floor().max(0.0) as usize;
    needed.min(fit.max(2)).max(1)
}

/// Draws a commit's row: its lines, and what it says right behind them (#181), so that where there are few the text is
/// not far off, on whichever row more of them run. `unpushed`: on no remote yet (#82); `avatar`: the author's picture, or
/// None for the letter, when Settings shows one. Returns where its labels are.
#[allow(clippy::too_many_arguments)]
fn graph_row(
    ui: &mut Ui,
    row: &GraphRow,
    lanes: usize,
    rect: Rect,
    date: &str,
    unpushed: bool,
    avatar: Option<Option<ImageSource>>,
    columns: Columns,
) -> Vec<(Rect, Vec<RefLabel>)> {
    let t = ui.theme;
    let commit = &row.commit;
    let lanes_rect = Rect::new(rect.x + t.s(8.0), rect.y, lanes_width(ui, lanes.min(row.width as usize)), rect.h);
    let mut right = rect.right() - t.s(14.0);

    // From the right: hash, date, author.
    if columns.hash {
        let hash = commit.short_hash();
        let hw = t.s(58.0);
        ui.label_with(Rect::new(right - hw, rect.y, hw, rect.h), &hash, t.code_font().size(11.0 * t.scale), t.text3, Align::Right, Overflow::Clip);
        right -= hw + t.s(8.0);
    }
    if columns.date {
        // A day never loses its end, in whichever font.
        let dw = ui.text_width("0000-00-00", t.font(11.5)).ceil().max(t.s(70.0));
        ui.label_with(Rect::new(right - dw, rect.y, dw, rect.h), date, t.font(11.5), t.text3, Align::Right, Overflow::Ellipsis);
        right -= dw + t.s(8.0);
    }
    if columns.author {
        let aw = t.s(if avatar.is_some() { 84.0 } else { 68.0 });
        let mut ax = right - aw;
        if let Some(picture) = &avatar {
            let s = t.s(14.0);
            components::author_avatar(ui, Rect::new(ax, rect.center().y - s / 2.0, s, s), &commit.author, picture.as_ref());
            ax += s + t.s(5.0);
        }
        ui.label_with(Rect::new(ax, rect.y, right - ax, rect.h), &commit.author, t.font(11.5), t.text3, Align::Left, Overflow::Ellipsis);
        right -= aw + t.s(8.0);
    }
    if unpushed {
        let mark = components::unpushed_mark(ui, Point::new(right, rect.center().y));
        right = mark.x - t.s(8.0);
    }

    // From the left: the labels and the subject.
    let x = lanes_rect.right() + t.s(8.0);
    let chips = labels_and_subject(ui, &commit.refs, &commit.subject, Rect::new(x, rect.y, (right - x).max(0.0), rect.h), t.s(8.0), SubjectRoom::AfterNames, Some(t.lane(row.color)));

    ui.clipped(lanes_rect, |ui| draw_lanes(ui, row, lanes_rect.x, rect, ui.theme.elevated));
    chips
}

/// One row's slice of the graph. Rows are drawn independently; their lines meet at the row edges. `background`: what
/// the row is drawn on, which hollow dots are filled with.
pub fn draw_lanes(ui: &mut Ui, row: &GraphRow, inset: f32, rect: Rect, background: Color) {
    let t = ui.theme;
    let lane = t.s(14.0);
    let x = |i: u16| inset + 3.0 + lane * (i as f32 + 0.5);
    let top = rect.y;
    let bottom = rect.bottom();
    let mid = (rect.y + rect.h / 2.0).round();
    let mut paths: Vec<(u32, VectorPath)> = Vec::new();
    for s in &row.segments {
        let (start, end) = match s.span {
            Span::Through => (Point::new(x(s.from), top), Point::new(x(s.from), bottom)),
            Span::IntoNode => (Point::new(x(s.from), top), Point::new(x(s.to), mid)),
            Span::OutOfNode => (Point::new(x(s.from), mid), Point::new(x(s.to), bottom)),
        };
        let index = match paths.iter().position(|(c, _)| *c == s.color) {
            Some(i) => i,
            None => {
                paths.push((s.color, VectorPath::new()));
                paths.len() - 1
            }
        };
        let path = &mut paths[index].1;
        path.move_to(start.x, start.y);
        if start.x == end.x {
            path.line_to(end.x, end.y);
        } else {
            // An S-bend that leaves and arrives vertically, so lanes flow into each other.
            let bend = (end.y - start.y) * 0.6;
            path.cubic_to(Point::new(start.x, start.y + bend), Point::new(end.x, end.y - bend), end);
        }
    }
    paths.sort_by_key(|(c, _)| *c);
    let at = Placement { offset: Point::new(0.0, 0.0), scale: 1.0 };
    for (color, path) in &paths {
        ui.painter.stroke_path(path, at, 1.6, t.lane(*color));
    }

    let center = Point::new(x(row.column), mid);
    let color = t.lane(row.color);
    let is_head = row.commit.refs.iter().any(|r| r == "HEAD" || r.starts_with("HEAD -> "));
    if is_head {
        // The checked-out commit: a ring around the dot.
        ui.painter.fill_ellipse(center, 5.5, 5.5, background);
        ui.painter.stroke_ellipse(center, 4.5, 4.5, 2.0, color);
        ui.painter.fill_ellipse(center, 2.5, 2.5, color);
    } else if row.commit.parents.len() > 1 {
        ui.painter.fill_ellipse(center, 3.5, 3.5, background);
        ui.painter.stroke_ellipse(center, 2.7, 2.7, 1.6, color);
    } else {
        ui.painter.fill_ellipse(center, 4.0, 4.0, color);
    }
}

// MARK: - Footer

/// Along the top (#84), as in other Git apps: Maximize and Pin, then Fetch, Pull and Push (or what is running), what the
/// graph shows, and on the right, while there is room, the keys that work in it.
fn toolbar(app: &mut App, ui: &mut Ui, rect: Rect) {
    let t = ui.theme;
    let cy = rect.center().y;
    let s = t.s(24.0);
    let button = Rect::new(rect.x + t.s(8.0), cy - s / 2.0, s, s);
    let (icon, tip) = if app.settings.git_graph_maximized { (Icon::ArrowMinimize, l("Restore", "还原")) } else { (Icon::ArrowMaximize, l("Maximize", "最大化")) };
    if icon_button(ui, Id::new("graph-maximize"), button, icon, &tip, true, false).clicked {
        app.toggle_git_graph_maximized();
    }
    let pin = button.offset(s + t.s(2.0), 0.0);
    let tip = if app.settings.layout == Preset::Horizontal {
        l("Pin left of Changes", "固定在「变更」左侧")
    } else {
        l("Pin above Changes and the diff", "固定在「变更」和 diff 上方")
    };
    if icon_button(ui, Id::new("graph-pin"), pin, Icon::Pin, &tip, true, false).clicked {
        app.toggle_graph();
        return;
    }
    let mut x = pin.right() + t.s(4.0);
    ui.vline(x, cy - t.s(8.0), t.s(16.0), t.hairline);
    x += t.s(8.0);
    if let Some(id) = app.selected.filter(|id| Some(*id) == app.git_graph.project) {
        remote_buttons(app, ui, id, app.graph_pull_target(), &mut x, cy);
    }
    let summary = summary(app);
    let loading = app.git_graph.is_loading;

    // The keys, right-aligned, only when the summary still fits beside them.
    let hints: Vec<(&str, String)> = [
        ("↑↓", l("Select", "选择")),
        ("Enter", l("Show in Log", "在历史中查看")),
        ("Tab", l("Branches ⇄ commits", "分支 ⇄ 提交")),
        ("Esc", l("Close", "关闭")),
    ]
    .into_iter()
    .filter(|(keys, _)| *keys != "Tab" || app.settings.git_graph_branches)
    .collect();
    let f = t.font(11.0);
    let widths: Vec<(f32, f32)> = hints.iter().map(|(keys, text)| (components::key_caps_width(ui, keys, 10.0), ui.text_width(text, f).ceil())).collect();
    let hints_w: f32 = widths.iter().map(|(c, w)| c + t.s(4.0) + w).sum::<f32>() + t.s(14.0) * (hints.len() as f32 - 1.0);
    let summary_w = ui.text_width(&summary, f).ceil();
    let right = rect.right() - t.s(14.0);
    let mut summary_right = right;
    if x + summary_w + t.s(24.0) + hints_w <= right {
        let mut hx = right - hints_w;
        summary_right = hx - t.s(16.0);
        for ((keys, text), (_, w)) in hints.iter().zip(&widths) {
            let caps = components::key_caps(ui, hx, cy, keys, 10.0);
            ui.label_with(Rect::new(caps.right() + t.s(4.0), rect.y, w + 1.0, rect.h), text, f, t.text3, Align::Left, Overflow::Clip);
            hx = caps.right() + t.s(4.0) + w + t.s(14.0);
        }
    }
    let w = summary_w.min((summary_right - x).max(0.0));
    ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &summary, f, t.text3, Align::Left, Overflow::Ellipsis);
    if loading && summary_right - (x + w) > t.s(16.0) {
        late_spinner(app, ui, Point::new(x + w + t.s(12.0), cy), t.s(5.5));
    }
}

/// Docked (#165), the row is a header of the window like the list's: what folds the graph to it, Fetch, Pull and Push,
/// what the graph shows, and at the right end the pin that lets go of it. Where it is narrow, only what is about the
/// graph's place stays.
fn docked_toolbar(app: &mut App, ui: &mut Ui, rect: Rect) {
    let t = ui.theme;
    let cy = rect.center().y;
    // The window's caption buttons, when this header reaches its top right corner; the layout button when it comes here
    // (#43); and the pin.
    let caption = if app.is_top_right(Region::Graph) { app.caption_width } else { 0.0 };
    let mut right = rect.right() - t.s(8.0) - caption;
    if app.hosts_switches(Region::Graph) {
        right = layout_switches::button(app, ui, right, cy, true) - t.s(4.0);
    }
    let s = t.s(24.0);
    let pin = Rect::new(right - s, cy - s / 2.0, s, s);
    if icon_button(ui, Id::new("graph-pin"), pin, Icon::Pin, &l("Unpin: it drops down from a branch again", "取消固定：重新从分支处弹出"), true, true).clicked {
        app.toggle_graph();
        return;
    }
    let right = pin.x - t.s(4.0);

    let mut x = rect.x + t.s(8.0);
    if fold_button(app, ui, &mut x, cy) {
        return;
    }
    let Some(id) = app.selected else { return };
    // Folded, it knows of no branch picked: the one checked out.
    let folded = app.graph_folded();
    let target = if folded || app.git_graph.project != Some(id) { None } else { app.graph_pull_target() };
    x += t.s(4.0);
    let line = x;
    x += t.s(8.0);
    if x + remote_buttons_width(app, ui, id, target.as_ref()) + t.s(60.0) > right {
        return;
    }
    ui.vline(line, cy - t.s(8.0), t.s(16.0), t.hairline);
    remote_buttons(app, ui, id, target, &mut x, cy);
    let text = if folded { app.project(id).map(|p| p.branch_label()).unwrap_or_default() } else { summary(app) };
    let f = t.font(11.0);
    let w = ui.text_width(&text, f).ceil().min((right - x).max(0.0));
    ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &text, f, t.text3, Align::Left, Overflow::Ellipsis);
    if !folded && app.git_graph.is_loading && right - (x + w) > t.s(20.0) {
        late_spinner(app, ui, Point::new(x + w + t.s(12.0), cy), t.s(5.5));
    }
}

/// The docked graph's name with a chevron, which folds it to its toolbar and opens it again. Returns whether it did.
fn fold_button(app: &mut App, ui: &mut Ui, x: &mut f32, cy: f32) -> bool {
    let t = ui.theme;
    let (folded, can_fold) = (app.graph_folded(), app.can_fold_graph());
    let title = l("Git Graph", "Git 树");
    let font = t.font_w(12.0, Weight::Semibold);
    let title_w = ui.text_width(&title, font).ceil();
    let (pad, icon) = (t.s(7.0), t.s(10.0));
    let chevron = if can_fold { icon + t.s(5.0) } else { 0.0 };
    let r = Rect::new(*x, cy - t.s(12.0), pad * 2.0 + chevron + title_w, t.s(24.0));
    *x = r.right();
    if can_fold {
        let hit = ui.interact(Id::new("graph-fold"), r);
        if hit.hovered {
            ui.round(r, t.s(6.0), t.hover);
        }
        let which = if folded { Icon::ChevronRight } else { Icon::ChevronDown };
        ui.icon(which, Rect::new(r.x + pad, cy - icon / 2.0, icon, icon), t.text);
        let tip = if folded { app.tip(l("Expand the Git Graph", "展开 Git 树"), "git.graph") } else { l("Collapse the Git Graph to This Row", "把 Git 树收起成这一行") };
        ui.tooltip(&hit, &tip);
        if hit.clicked {
            app.set_graph_folded(!folded);
            return true;
        }
    }
    ui.label_with(Rect::new(r.x + pad + chevron, r.y, title_w + 1.0, r.h), &title, font, t.text, Align::Left, Overflow::Clip);
    false
}

/// What Fetch, Pull or Push is doing, beside its spinner: the font's size, and the most room it takes (unscaled).
const ACTIVITY_FONT: f32 = 11.5;
const MOST_ACTIVITY: f32 = 220.0;

/// How wide `remote_buttons` draws them.
fn remote_buttons_width(app: &App, ui: &mut Ui, id: ProjectId, target: Option<&GitRef>) -> f32 {
    let t = ui.theme;
    if let Some((p, activity)) = app.project(id).and_then(|p| Some((p, p.activity.as_ref()?))) {
        let w = ui.text_width(activity, t.font(ACTIVITY_FONT)).ceil().min(t.s(MOST_ACTIVITY));
        let stop = if p.activity_cancel.is_some() { bar_button_width(ui, &l("Stop", "停止")) + t.s(4.0) } else { 0.0 };
        return t.s(16.0) + w + t.s(6.0) + stop + t.s(8.0);
    }
    let titles = [l("Fetch", "获取"), pull_title(app, id, target), push_title(app, id)];
    titles.iter().map(|title| bar_button_width(ui, title) + t.s(4.0)).sum::<f32>() + t.s(8.0)
}

fn pull_title(app: &App, id: ProjectId, target: Option<&GitRef>) -> String {
    let behind = target.map_or_else(|| app.project(id).map_or(0, |p| p.status.behind), |r| r.behind);
    match target.map(|r| r.short_name.as_str()) {
        Some(name) if behind > 0 => lf!("Pull {name} {behind}", "拉取 {name} {behind}"),
        Some(name) => lf!("Pull {name}", "拉取 {name}"),
        None if behind > 0 => lf!("Pull {behind}", "拉取 {behind}"),
        None => l("Pull", "拉取"),
    }
}

fn push_title(app: &App, id: ProjectId) -> String {
    match app.project(id).map_or(0, |p| p.status.ahead) {
        0 => l("Push", "推送"),
        ahead => lf!("Push {ahead}", "推送 {ahead}"),
    }
}

/// Fetch, Pull and Push for the project whose graph this is, from `x` on; while one runs, what it is and a way to stop
/// it. A local branch picked in the list (`target`) is the one Pull brings up to date, without a checkout (#84).
fn remote_buttons(app: &mut App, ui: &mut Ui, id: ProjectId, target: Option<GitRef>, x: &mut f32, cy: f32) {
    let t = ui.theme;
    let Some(p) = app.project(id) else { return };
    let (activity, cancellable) = (p.activity.clone(), p.activity_cancel.is_some());
    if let Some(activity) = activity {
        components::spinner(ui, Point::new(*x + t.s(6.0), cy), t.s(5.5), t.text3);
        *x += t.s(16.0);
        let f = t.font(ACTIVITY_FONT);
        let w = ui.text_width(&activity, f).ceil().min(t.s(MOST_ACTIVITY));
        ui.label_with(Rect::new(*x, cy - t.s(12.0), w + 1.0, t.s(24.0)), &activity, f, t.text2, Align::Left, Overflow::Ellipsis);
        *x += w + t.s(6.0);
        if cancellable && bar_button(ui, Id::new("graph-stop"), x, cy, Icon::Dismiss, &l("Stop", "停止"), &l("Stop it", "停止")) {
            app.cancel_activity(id);
        }
    } else {
        let (pull, push) = (pull_title(app, id, target.as_ref()), push_title(app, id));
        if bar_button(ui, Id::new("graph-fetch"), x, cy, Icon::ArrowClockwise, &l("Fetch", "获取"), &l("Fetch every remote’s branches", "获取所有远程的分支")) {
            app.fetch();
        }
        let pull_tip = match &target {
            Some(r) => {
                let (name, upstream) = (r.short_name.as_str(), r.upstream.as_deref().unwrap_or_default());
                lf!("Bring {name} up to {upstream}, without checking it out", "把 {name} 更新到 {upstream}，不用检出")
            }
            None => l("Update the branch from its upstream", "从上游更新当前分支"),
        };
        if bar_button(ui, Id::new("graph-pull"), x, cy, Icon::ArrowDown, &pull, &pull_tip) {
            match target {
                Some(r) => app.update_branch(r, id),
                None => app.pull(),
            }
        }
        // The push's list of commits comes up over the graph, which stays (#84).
        if bar_button(ui, Id::new("graph-push"), x, cy, Icon::ArrowUp, &push, &l("Push the branch (Ctrl+Shift+K)", "推送当前分支 (Ctrl+Shift+K)")) {
            app.push();
        }
    }
    ui.vline(*x, cy - t.s(8.0), t.s(16.0), t.hairline);
    *x += t.s(8.0);
}

/// What the graph shows: whose commits, and how many.
fn summary(app: &App) -> String {
    let g = &app.git_graph;
    let scope = g.scope_title();
    let n = g.rows.len();
    if g.is_filtering() {
        // What the search found (#78): among how many, and whose.
        let mut parts = vec![scope];
        if let Some(author) = &g.author {
            parts.push(author.label().to_string());
        }
        parts.push(if g.is_capped { lf!("first {n} matches", "前 {n} 个匹配") } else { lf!("{n} matches", "{n} 个匹配") });
        if g.searched_part {
            parts.push(lf!("in the latest {SEARCH_LIMIT} commits", "在最近 {SEARCH_LIMIT} 个提交中"));
        }
        parts.join(" · ")
    } else if g.is_capped && app.graph_docked() {
        lf!("{scope} · latest {n} commits · the Log can list older ones", "{scope} · 最近 {n} 个提交 · 更早的可在「历史」里列出")
    } else if g.is_capped {
        lf!("{scope} · latest {n} commits · older ones in the Log", "{scope} · 最近 {n} 个提交 · 更早的在「历史」里")
    } else {
        let count = if g.has_more { format!("{n}+") } else { n.to_string() };
        lf!("{scope} · {count} commits", "{scope} · {count} 个提交")
    }
}

/// How wide `bar_button` draws a button.
pub(super) fn bar_button_width(ui: &mut Ui, title: &str) -> f32 {
    let t = ui.theme;
    t.s(28.0) + ui.text_width(title, t.font_w(11.5, Weight::Medium)).ceil()
}

/// A small text button in the toolbar, laid out left to right. Returns whether it was clicked.
pub(super) fn bar_button(ui: &mut Ui, id: Id, x: &mut f32, cy: f32, icon: Icon, title: &str, tip: &str) -> bool {
    let t = ui.theme;
    let f = t.font_w(11.5, Weight::Medium);
    let tw = ui.text_width(title, f).ceil();
    let is = t.s(10.0);
    let w = bar_button_width(ui, title);
    let r = Rect::new(*x, cy - t.s(11.0), w, t.s(22.0));
    *x += w + t.s(4.0);
    let hit = ui.interact(id, r);
    if hit.hovered {
        ui.round(r, t.s(5.0), t.hover);
    }
    let color = if hit.hovered { t.text } else { t.text2 };
    ui.icon(icon, Rect::new(r.x + t.s(7.0), cy - is / 2.0, is, is), color);
    ui.label_with(Rect::new(r.x + t.s(7.0) + is + t.s(4.0), r.y, tw + 1.0, r.h), title, f, color, Align::Left, Overflow::Clip);
    ui.tooltip(&hit, tip);
    hit.clicked
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_dropdown_hangs_under_its_branch_or_takes_the_window() {
        let window = Rect::new(0.0, 0.0, 1600.0, 1000.0);
        let under = graph_rect(window, Point::new(30.0, 120.0), false, 38.0, 1.0, false);
        assert_eq!(under, Rect::new(30.0, 120.0, 940.0, 580.0));
        // Near the right edge it moves in; in a short window it gets shorter.
        let small = Rect::new(0.0, 0.0, 900.0, 520.0);
        assert_eq!(graph_rect(small, Point::new(300.0, 120.0), false, 38.0, 1.0, false), Rect::new(8.0, 120.0, 884.0, 388.0));
        // Maximized: the whole window below the top bar (where Windows' caption buttons are), with a margin.
        assert_eq!(graph_rect(window, Point::new(30.0, 120.0), true, 38.0, 1.0, false), Rect::new(8.0, 42.0, 1584.0, 950.0));
        assert_eq!(graph_rect(window, Point::new(30.0, 120.0), false, 38.0, 1.5, false).w, 1410.0);
        // With the commit details (#77) it is wider by their usual width.
        assert_eq!(graph_rect(window, Point::new(30.0, 120.0), false, 38.0, 1.0, true).w, 1241.0);
    }

    /// What a row says starts behind its own lines, and a branch's name shows whole (#181). The fake text is half its
    /// size wide, 5 to a character of a label and 6.25 to one of a subject, and a full stop twice that.
    #[test]
    fn a_row_starts_behind_its_own_lines_and_names_the_branch_whole() {
        let theme = crate::theme::Theme::new(crate::theme_file::builtin("default").unwrap(), false, 13.0, 13.0);
        // Where the labels are in a row `w` wide: x, width, and how many each stands for.
        let chips = |refs: &[&str], subject: &str, width: u16, lanes: usize, w: f32| {
            let commit = crate::core::git::Commit {
                hash: "a1b2c3d4".into(),
                parents: vec![],
                author: "Test Author".into(),
                email: "test@example.com".into(),
                date: 0,
                refs: refs.iter().map(|r| r.to_string()).collect(),
                subject: subject.into(),
                body: String::new(),
            };
            let row = GraphRow { commit, column: 0, color: 0, segments: vec![], width };
            let (mut st, mut painter) = (crate::ui::UiState::default(), crate::markdown::export::NoPainter);
            let mut ui = Ui::begin(&mut st, &mut painter, &crate::markdown::layout::tests::FakeBackend, &theme, None, crate::geom::Size::new(w, 26.0));
            let drawn = graph_row(&mut ui, &row, lanes, Rect::new(0.0, 0.0, w, 26.0), "2026-12-20", false, None, Columns::fitting(w));
            drawn.into_iter().map(|(r, labels)| (r.x, r.w.round(), labels.len())).collect::<Vec<_>>()
        };
        let long = "Card payments behind a switch, with receipts sent by mail";
        // One line of nine runs through it: the text is behind that one, not behind the ninth.
        assert_eq!(chips(&["refs/heads/feature/checkout/payment"], long, 1, 9, 560.0), [(36.0, 130.0, 1)]);
        assert_eq!(chips(&["refs/heads/feature/checkout/payment"], long, 3, 9, 560.0), [(64.0, 130.0, 1)]);
        // More lines than the graph shows: behind the last of those.
        assert_eq!(chips(&["refs/heads/main"], long, 20, 12, 900.0)[0].0, 190.0);

        // The subject keeps a few words beside one label; further ones show where it keeps more.
        let refs = ["refs/heads/feature/checkout/payment", "refs/heads/feature/checkout/refund", "tag: refs/tags/v1.2.0"];
        assert_eq!(chips(&refs, long, 1, 1, 560.0), [(36.0, 130.0, 1), (174.0, 11.0, 2)]);
        assert_eq!(chips(&refs, long, 1, 1, 860.0), [(36.0, 130.0, 1), (174.0, 125.0, 1), (307.0, 50.0, 1)]);
        // A short subject needs no more than it is.
        assert_eq!(chips(&refs[..2], "Fix", 1, 1, 620.0), [(36.0, 130.0, 1), (174.0, 125.0, 1)]);
        // No room for the name whole: shortened, and the subject keeps its few words.
        assert_eq!(chips(&refs[..1], long, 1, 1, 230.0), [(36.0, 100.0, 1)]);
    }

    #[test]
    fn the_commit_details_keep_their_width_within_what_the_lists_leave() {
        assert_eq!(details_width(true, None, 1241.0), Some(USUAL_DETAILS));
        assert_eq!(details_width(false, None, 1241.0), None);
        assert_eq!(details_width(true, Some(100.0), 1241.0), Some(LEAST_DETAILS));
        // As wide as dragged while the branches and the commits keep their least.
        assert_eq!(details_width(true, Some(900.0), 1241.0), Some(1241.0 - 2.0 - LEAST_BRANCHES - 400.0));
        // No room for them at all: none.
        assert_eq!(details_width(true, None, 700.0), None);
    }

    #[test]
    fn a_narrow_graph_keeps_the_messages_and_lets_the_columns_go() {
        let shown = |width| {
            let c = Columns::fitting(width);
            (c.author, c.date, c.hash)
        };
        assert_eq!(shown(900.0), (true, true, true));
        assert_eq!(shown(559.0), (true, true, false));
        assert_eq!(shown(459.0), (true, false, false));
        assert_eq!(shown(379.0), (false, false, false));
    }

    #[test]
    fn the_graph_column_shows_as_many_lanes_as_a_third_of_the_commits_holds() {
        // Room for 16 lanes in a third of the width.
        let width = 3.0 * (6.0 + 16.0 * 14.0) + 1.0;
        assert_eq!(shown_lanes(5, width, 14.0), 5);
        // The Log's list keeps them to a quarter of it (#94), but always shows 2.
        assert_eq!(log_lanes(1, 300.0, 14.0), 1);
        assert_eq!(log_lanes(9, 300.0, 14.0), 4);
        assert_eq!(log_lanes(9, 100.0, 14.0), 2);
        assert_eq!(shown_lanes(30, width, 14.0), 16);
        // Never fewer than 12, however narrow; never more than there are.
        assert_eq!(shown_lanes(30, 200.0, 14.0), 12);
        assert_eq!(shown_lanes(30, 3.0 * (6.0 + 40.0 * 14.0), 14.0), 30);
        assert_eq!(shown_lanes(0, width, 14.0), 1);
    }

    #[test]
    fn the_branch_list_keeps_its_width_within_what_the_graph_leaves() {
        assert_eq!(branches_width(true, None, 940.0), Some(USUAL_BRANCHES));
        assert_eq!(branches_width(true, Some(320.0), 940.0), Some(320.0));
        assert_eq!(branches_width(true, Some(20.0), 940.0), Some(LEAST_BRANCHES));
        // As wide as dragged in a maximized dropdown; back in the usual one, as much as leaves the graph its room.
        assert_eq!(branches_width(true, Some(900.0), 1584.0), Some(900.0));
        assert_eq!(branches_width(true, Some(900.0), 940.0), Some(419.0));
        // A dropdown too narrow for both still shows the least of the list.
        assert_eq!(branches_width(true, Some(300.0), 600.0), Some(LEAST_BRANCHES));
        // Put away with its button, or with no room for it in a docked graph (#165).
        assert_eq!(branches_width(false, Some(300.0), 940.0), None);
        assert_eq!(branches_width(true, None, 401.0), Some(LEAST_BRANCHES));
        assert_eq!(branches_width(true, None, 400.0), None);
    }

    /// The pane beside the commits, with one commit picked and its files read.
    struct Pane {
        app: App,
        state: crate::ui::UiState,
        vs: ViewState,
        theme: crate::theme::Theme,
        _dir: tempfile::TempDir,
    }

    impl Pane {
        fn new() -> Pane {
            use crate::core::git::{ChangeKind, Commit, FileChange};
            let dir = tempfile::tempdir().unwrap();
            let mut app = App::new(crate::app::settings::Settings::load(&dir.path().join("settings.ini")));
            app.projects.push(crate::app::project::Project::new(1, "/nonexistent-dif/shop".into()));
            app.selected = Some(1);
            let commit = Commit {
                hash: "a1b2c3d4".into(),
                parents: vec![],
                author: "Test Author".into(),
                email: "test@example.com".into(),
                date: 0,
                refs: vec![],
                subject: "Checkout".into(),
                body: String::new(),
            };
            let files = ["src/shop/cart/Cart.swift", "src/shop/Order.swift", "docs/guide.md"].map(|p| FileChange::new(p, None, ChangeKind::Modified));
            let g = &mut app.git_graph;
            g.project = Some(1);
            g.selected_commit_id = Some(commit.hash.clone());
            g.details = Some(crate::app::git_graph::GraphDetails {
                hash: commit.hash.clone(),
                message: "Checkout".into(),
                files: files.to_vec().into(),
                branches: None,
                is_mixed: false,
            });
            g.rows.push(GraphRow { commit, column: 0, color: 0, segments: vec![], width: 1 });
            let theme = crate::theme::Theme::new(crate::theme_file::builtin("default").unwrap(), false, 13.0, 13.0);
            Pane { app, state: Default::default(), vs: ViewState::default(), theme, _dir: dir }
        }

        fn frame(&mut self, event: Option<Event>) {
            if let Some(event) = &event {
                self.state.observe(event);
            }
            let mut painter = crate::markdown::export::NoPainter;
            let room = crate::geom::Size::new(300.0, 600.0);
            let mut ui = Ui::begin(&mut self.state, &mut painter, &crate::markdown::layout::tests::FakeBackend, &self.theme, event, room);
            details_pane(&mut self.app, &mut self.vs, &mut ui, Rect::new(0.0, 0.0, 300.0, 600.0));
            ui.finish();
        }

        fn click(&mut self, pos: Point) {
            use crate::input::{Modifiers, MouseButton};
            self.frame(None);
            self.frame(Some(Event::MouseMove(pos)));
            self.frame(Some(Event::MouseDown { pos, button: MouseButton::Left, clicks: 1, mods: Modifiers::NONE }));
            self.frame(Some(Event::MouseUp { pos, button: MouseButton::Left, mods: Modifiers::NONE }));
        }

        fn press(&mut self, key: Key) {
            self.state.focus = Some(ids::graph_files());
            self.frame(Some(Event::Key { key, mods: crate::input::Modifiers::NONE, repeat: false }));
            self.frame(None);
        }

        fn picked(&self) -> Option<&str> {
            self.app.git_graph.picked_row.as_deref()
        }

        /// Whether the Log came up, on the file asked for.
        fn is_in_log(&self) -> bool {
            self.app.projects[0].tab == ProjectTab::Log
        }
    }

    /// The files beside the commits are a tree: the keys go over its folders, and only a click or Enter on a file leaves
    /// for the Log.
    #[test]
    fn the_details_files_are_a_tree_to_go_through() {
        let mut pane = Pane::new();
        // Down the pane until the first row is met, past its folding arrow.
        let first = (0..100).map(|i| Point::new(120.0, i as f32 * 6.0)).find(|at| {
            pane.click(*at);
            pane.picked().is_some()
        });
        let first = first.expect("the first row");
        assert_eq!(pane.picked(), Some("d:c:docs"), "a folder is picked, and stays open");
        assert!(!pane.is_in_log() && pane.app.git_graph.folded == crate::app::change_tree::apart_headers());
        for (key, wanted) in [
            (Key::Down, "f:docs/guide.md"),
            (Key::Down, "d:c:src/shop"),
            (Key::Down, "d:c:src/shop/cart"),
            (Key::Down, "f:src/shop/cart/Cart.swift"),
            (Key::Left, "d:c:src/shop/cart"),
            (Key::Left, "d:c:src/shop/cart"),
            (Key::Down, "f:src/shop/Order.swift"),
            (Key::Left, "d:c:src/shop"),
            (Key::Enter, "d:c:src/shop"),
        ] {
            pane.press(key);
            assert_eq!(pane.picked(), Some(wanted), "after {key:?}");
        }
        assert!(pane.app.git_graph.folded.contains("d:c:src/shop") && pane.app.git_graph.folded.contains("d:c:src/shop/cart"));
        pane.press(Key::Right);
        assert!(!pane.app.git_graph.folded.contains("d:c:src/shop"));
        assert!(!pane.is_in_log(), "going through them leaves nothing");
        pane.press(Key::Up);
        pane.press(Key::Enter);
        assert!(pane.is_in_log() && pane.picked().is_none());

        let mut pane = Pane::new();
        pane.click(Point::new(first.x, first.y + 24.0));
        assert!(pane.is_in_log(), "a click on a file opens it");

        // The buttons over them: tree or flat at the end, and before it the one that folds.
        let mut pane = Pane::new();
        let over = |x: f32| Point::new(x, first.y - 24.0);
        pane.click(over(300.0 - 8.0 - 26.0 - 13.0));
        assert!(pane.app.git_graph.folded.contains("d:c:docs"));
        pane.click(over(300.0 - 8.0 - 13.0));
        assert!(pane.app.settings.flat_list);
        pane.click(over(300.0 - 8.0 - 26.0 - 13.0));
        assert!(pane.app.git_graph.folded.contains("d:c:docs"), "no button to fold a flat list");
    }
}
