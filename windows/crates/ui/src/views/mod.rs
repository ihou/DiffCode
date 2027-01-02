//! Every view, as functions that draw the app state and change it directly.
//!
//! The window: the sidebar (projects over the file tree), the project panel (Changes or Log), the viewer and the
//! terminals, placed by the floor plan picked (#43). Over them, in layers: popups, menus, the toast.

mod caption;
mod codex_turns;
pub mod components;
mod dialog;
mod feature_tip;
mod file_tree;
mod folder_comparison;
mod git_graph;
mod menu;
mod popups;
mod project_rail;
mod project_tabs;
mod group_panel;
mod layout_switches;
pub(crate) mod project_panel;
mod commit_panel;
mod sidebar;
mod terminal_panel;
mod text_comparison;
mod themes;
mod viewer_panel;

pub use components::ViewState;

use crate::app::App;
use crate::geom::{Color, Rect, Size};
use crate::layout::{self, Axis, Preset, Region, SizeKey};
use crate::paint::{Overflow, Weight};
use crate::platform::Platform;
use crate::ui::{layer, Align, Id, Ui};
use crate::widgets::splitter;

/// Width of the Project panel's range, as on the Mac.
pub const LIST_RANGE: (f32, f32) = (236.0, 620.0);

pub fn root(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform) {
    if app.avatar_web.is_none() {
        app.avatar_web = Some(platform.http_bytes().map(|fetch| (fetch, platform.waker())));
    }
    if app.ai_web.is_none() {
        app.ai_web = Some(crate::app::ai_actions::AiWeb { post: platform.http_post(), keys: platform.key_store() });
    }
    let mut vs = std::mem::take(&mut app.views);
    layout_switches::picker_keys(app, ui);
    menu::menu_keys(app, ui);
    let t = ui.theme;
    let bounds = ui.bounds();
    ui.fill(bounds, t.window);
    // With no system title bar, the top bar's empty space moves the window; everything drawn later sits over it.
    let caption = platform.caption_buttons();
    let caption_w = if caption { caption::BUTTON_W * 3.0 } else { 0.0 };
    // The projects as tabs (#64): a row of their own over everything, the caption buttons at its end, so the panels'
    // headers below leave them no room.
    let tabs = app.uses_tabs();
    app.tabs_height = if tabs { project_tabs::height(ui) } else { 0.0 };
    app.caption_width = if tabs { 0.0 } else { caption_w };
    if caption {
        ui.window_drag_area(Rect::new(0.0, 0.0, bounds.w, caption::bar_height(ui)));
    }
    if app.has_no_projects() {
        // Two texts (#135), two folders (#146), one file or what Codex did to it (#206), and nothing of a project's.
        if app.compares_texts() {
            text_comparison::text_comparison(app, ui, platform, bounds);
        } else if app.folders.is_some() {
            folder_comparison::folder_comparison(app, &mut vs, ui, platform, bounds);
        } else if app.codex_turns.is_some() {
            codex_turns::codex_turns(app, &mut vs, ui, platform, bounds);
        } else {
            viewer_panel::viewer_panel(app, &mut vs, ui, platform, bounds);
        }
        popups::popups(app, &mut vs, ui, platform);
        menu::menu(app, ui);
        if caption {
            caption::caption_buttons(app, ui, platform);
        }
        toast(app, ui);
        if app.drop_targeted && !app.is_comparison_window() {
            drop_frame(ui);
        }
        vs.end_frame();
        app.views = vs;
        return;
    }
    // Or their pictures (#148): a column at the left edge, beside every panel.
    let rail = if app.uses_rail() { project_rail::width(ui) } else { 0.0 };
    let content = Rect::new(bounds.x + rail, bounds.y + app.tabs_height, (bounds.w - rail).max(0.0), (bounds.h - app.tabs_height).max(0.0));
    if tabs {
        project_tabs::tab_bar(app, &mut vs, ui, platform, Rect::new(bounds.x, bounds.y, bounds.w, app.tabs_height), caption_w);
    }
    if rail > 0.0 {
        project_rail::rail(app, ui, platform, Rect::new(bounds.x, bounds.y, rail, bounds.h));
    }

    // The parts that show, where the floor plan puts them (#43).
    app.sync_docked_graph();
    let preset = app.settings.layout;
    let shown = app.shown_regions();
    let lengths = app.lengths(&shown, content.size());
    // The viewer's header is as tall as the interface is big (#99): `viewer_panel` takes it, and the line under it.
    let layout = layout::solve(preset, &shown, content, &lengths, ui.theme.s(38.0) + 1.0);
    let project = app.current_project().map(|p| p.id);
    // Maximized (or on its way there and back), the terminal panel is drawn over everything else, after it.
    let over = project.is_some() && (app.terminals.maximized || app.terminals.motion.is_some());
    if layout.rect(Region::Terminal).is_none() && !over {
        app.terminals.pane_rects.clear();
        app.terminals.dragging_divider = false;
    }
    for (region, rect) in layout.rects.clone() {
        match region {
            Region::Sidebar => sidebar::sidebar(app, &mut vs, ui, platform, rect),
            Region::List => match app.group_in_view() {
                Some(folder) => group_panel::group_panel(app, &mut vs, ui, platform, folder, rect),
                None => project_panel::project_panel(app, &mut vs, ui, platform, rect),
            },
            Region::Graph => git_graph::docked_graph(app, &mut vs, ui, platform, rect),
            Region::Viewer if app.needs_missing_git() => sidebar::git_missing(app, ui, platform, rect),
            Region::Viewer if project.is_some() => viewer_panel::viewer_panel(app, &mut vs, ui, platform, rect),
            Region::Viewer => sidebar::welcome(app, ui, platform, rect),
            Region::Terminal if over => {}
            Region::Terminal => {
                if let Some(project) = project {
                    terminal_panel::terminal_panel(app, ui, platform, rect, project, preset.terminal_column(), layout.at_top(Region::Terminal), false);
                }
            }
        }
    }
    for d in &layout.dividers {
        ui.fill(d.line, t.border);
    }

    // Over the panels' edges, so a drag there resizes rather than selects. The drag starts from the length on screen,
    // which a small window may have made shorter than the one kept.
    let mut row_held = false;
    for d in layout.dividers.clone().into_iter().filter(|_| !over) {
        let vertical = d.axis == Axis::Row;
        let rect = if vertical { Rect::new(d.line.x - 3.0, d.line.y, 7.0, d.line.h) } else { Rect::new(d.line.x, d.line.y - 3.0, d.line.w, 7.0) };
        let id = Id::new("split").with(d.key.name());
        if preset == Preset::Horizontal {
            // A line here passes its push on from column to column (#233): how far it was moved counts, not one length.
            let mut moved = 0.0;
            let done = splitter(ui, id, rect, vertical, &mut moved, f32::NEG_INFINITY, f32::INFINITY, 1.0);
            if ui.st.is_active(id) && !done {
                row_held = true;
                app.drag_row(d.key, moved, &layout);
            }
            continue;
        }
        let mut value = d.length;
        let done = splitter(ui, id, rect, vertical, &mut value, d.least, d.most, d.sign);
        if (value - d.length).abs() >= 0.5 {
            match d.key {
                SizeKey::GraphHeight => {
                    let start = ui.st.drag_value.filter(|(dragged, _)| *dragged == id).map_or(d.length, |(_, start)| start);
                    app.drag_graph(value, start, t.s(120.0));
                }
                key => *app.settings.sizes.get_mut(key) = value,
            }
        }
        if done {
            app.settings.save();
        }
    }
    if !row_held {
        app.end_row_drag();
    }

    if let Some(project) = project.filter(|_| over) {
        // From its place to the whole window (below the tabs), or back; with no place to come from, it is simply there.
        let docked = layout.rect(Region::Terminal).unwrap_or(content);
        let k = app.terminals.maximized_amount();
        let lerp = |a: f32, b: f32| a + (b - a) * k;
        let rect = Rect::new(lerp(docked.x, content.x), lerp(docked.y, content.y), lerp(docked.w, content.w), lerp(docked.h, content.h)).snapped(ui.painter.scale());
        let growing = app.terminals.motion.map_or(app.terminals.maximized, |m| m.1);
        if k < 1.0 {
            ui.painter.shadow(rect, 0.0, t.s(18.0), Color::BLACK.alpha(0.25 * k.min(1.0 - k) * 2.0));
        }
        let at_top = layout.at_top(Region::Terminal);
        terminal_panel::terminal_panel(app, ui, platform, rect, project, preset.terminal_column(), at_top, growing);
    }

    feature_tip::feature_tip(app, ui);
    project_tabs::all_projects(app, &mut vs, ui, platform);
    popups::popups(app, &mut vs, ui, platform);
    layout_switches::picker(app, ui);
    menu::menu(app, ui);
    if caption {
        caption::caption_buttons(app, ui, platform);
    }
    toast(app, ui);
    if app.drop_targeted {
        // Over a terminal, the paths are typed there: that terminal lights up. Anywhere else they are opened.
        let mouse = ui.mouse();
        match app.terminals.pane_rects.iter().find(|(_, r)| r.contains(mouse)) {
            Some((_, pane)) => {
                ui.fill(*pane, t.accent.alpha(0.06));
                ui.painter.stroke_rect(pane.inset(1.0), 2.0, t.accent);
            }
            None => drop_frame(ui),
        }
    }
    vs.end_frame();
    app.views = vs;
}

/// The frame around the window while files are held over it.
fn drop_frame(ui: &mut Ui) {
    let t = ui.theme;
    let r = ui.bounds().inset(10.0);
    ui.round(r, t.s(12.0), t.accent.alpha(0.08));
    ui.painter.stroke_round_rect(r.inset(1.5), t.s(12.0), 3.0, t.accent);
}

/// The capsule at the bottom. Only a toast with a button takes clicks; a plain one never gets in the way.
fn toast(app: &mut App, ui: &mut Ui) {
    let Some(toast) = &app.toast else { return };
    let t = ui.theme;
    let text_font = t.font_w(12.5, Weight::Medium);
    let action_font = t.font_w(12.5, Weight::Semibold);
    let bounds = ui.bounds();
    let max_text = (bounds.w * 0.7).min(t.s(640.0));
    let text_w = ui.text_width(&toast.text, text_font).min(max_text).ceil();
    let action_w = toast.action.as_ref().map(|a| ui.text_width(&a.title, action_font).ceil() + t.s(12.0)).unwrap_or(0.0);
    let pad = t.s(14.0);
    let h = t.s(32.0);
    let w = pad * 2.0 + text_w + action_w;
    let rect = Rect::new((bounds.w - w) / 2.0, bounds.bottom() - t.s(28.0) - h, w, h).snapped(ui.painter.scale());
    let text = toast.text.clone();
    let action_title = toast.action.as_ref().map(|a| a.title.clone());
    let mut fire = false;
    ui.with_layer(layer::DIALOG, |ui| {
        ui.painter.shadow(rect, h / 2.0, t.s(12.0), Color::BLACK.alpha(0.3));
        ui.round(rect, h / 2.0, t.elevated);
        ui.painter.stroke_round_rect(rect.inset(0.5), h / 2.0, 1.0, t.hairline);
        ui.label_with(Rect::new(rect.x + pad, rect.y, text_w + 1.0, h), &text, text_font, t.text, Align::Left, Overflow::Ellipsis);
        if let Some(title) = action_title {
            let b = Rect::new(rect.x + pad + text_w + t.s(6.0), rect.y, action_w, h);
            let r = ui.interact(Id::new("toast-action"), b);
            let color = if r.hovered { t.accent.lerp(t.text, 0.2) } else { t.accent };
            ui.label_with(b, &title, action_font, color, Align::Center, Overflow::Clip);
            if r.clicked {
                fire = true;
            }
        }
    });
    if fire {
        if let Some(action) = app.toast.take().and_then(|t| t.action) {
            (action.handler)(app);
        }
    }
}

/// A centred notice with a big glyph, a title, a line of detail and buttons under it (welcome, Git missing).
pub(crate) fn notice_layout(ui: &mut Ui, area: Rect, title: &str, detail: &str, buttons_h: f32) -> (Rect, f32) {
    let t = ui.theme;
    let title_font = t.font_w(22.0, Weight::Semibold);
    let mut style = crate::paint::TextStyle::new(t.font(13.0));
    style.max_width = Some(t.s(420.0).min(area.w - t.s(40.0)).max(100.0));
    style.overflow = Overflow::Wrap;
    let detail_layout = ui.text_layout(detail, style);
    let glyph = t.s(54.0);
    let title_h = t.s(30.0);
    let d = detail_layout.size();
    let total = glyph + t.s(18.0) + title_h + t.s(6.0) + d.h + t.s(18.0) + buttons_h;
    let top = area.y + ((area.h - total) / 2.0).max(t.s(20.0));
    let glyph_rect = Rect::new(area.center().x - glyph / 2.0, top, glyph, glyph);
    let y = top + glyph + t.s(18.0);
    ui.label_with(Rect::new(area.x, y, area.w, title_h), title, title_font, t.text, Align::Center, Overflow::Ellipsis);
    let y = y + title_h + t.s(6.0);
    let size = Size::new(d.w, d.h);
    ui.draw_layout(&detail_layout, Rect::new(area.center().x - size.w / 2.0, y, size.w, size.h), t.text2, Align::Left);
    (glyph_rect, y + d.h + t.s(18.0))
}
