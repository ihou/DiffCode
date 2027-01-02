//! The layout button, and behind it the switches that show and hide the parts of the window and the floor plans to lay
//! it out by (#43). It sits at the right end of the viewer's header, or with the viewer hidden, of the header in the
//! window's top right corner, so it can always be clicked.
//!
//! The button draws the floor plan in use with the parts that show solid. Laying out the window is rare, so the header
//! keeps only this one button (the user's ruling): a click opens the switches and the plans.

use super::popups::segmented;
use crate::app::project::ProjectTab;
use crate::app::App;
use crate::core::lang::{is_chinese, l};
use crate::geom::{Color, Point, Rect, Size};
use crate::icons::Icon;
use crate::input::{Event, Key};
use crate::layout::{self, Preset, Region, SizeKey};
use crate::paint::Overflow;
use crate::ui::{layer, Align, Id, Ui};
use crate::widgets::icon_button;

/// The key held while clicking a switch to show that part alone: Alt, except on Linux, where many window managers
/// (Xfce, MATE, Plasma 5) take Alt+click to move the window and the click never arrives. Either key works anywhere.
fn alone_key() -> &'static str {
    if cfg!(target_os = "linux") { "Ctrl" } else { "Alt" }
}

fn wants_alone(mods: crate::input::Modifiers) -> bool {
    mods.alt || mods.ctrl
}

fn button_size(ui: &Ui) -> Size {
    Size::new(ui.theme.s(26.0), ui.theme.s(24.0))
}

/// Whether the terminal's button goes beside the layout button: showing the terminal is done all the time, unlike
/// changing the layout, so it keeps a button of its own. The terminal's own header goes without (`terminal` false):
/// it has its own to hide them.
fn terminal_button(app: &App, terminal: bool) -> bool {
    terminal && app.has_terminal() && app.selected.is_some()
}

/// How wide the layout button is, with the terminal's button beside it when it has one.
pub fn width(app: &App, ui: &Ui, terminal: bool) -> f32 {
    let w = button_size(ui).w;
    if terminal_button(app, terminal) { w * 2.0 + ui.theme.s(2.0) } else { w }
}

/// Draws the layout button, and the terminal's button right of it unless `terminal` is false, ending at `right`,
/// centred on `cy`. Returns where they begin.
pub fn button(app: &mut App, ui: &mut Ui, right: f32, cy: f32, terminal: bool) -> f32 {
    let size = button_size(ui);
    let mut right = right;
    if terminal_button(app, terminal) {
        let r = Rect::new(right - size.w, cy - size.h / 2.0, size.w, size.h);
        let visible = app.terminals.visible;
        let tip = if visible { app.tip(l("Hide Terminal", "隐藏终端"), "view.terminal") } else { app.tip(l("Show Terminal", "显示终端"), "view.terminal") };
        if icon_button(ui, Id::new("terminal-toggle"), r, Icon::WindowConsole, &tip, true, visible).clicked {
            app.toggle_terminal();
        }
        if !visible && app.selected.is_some_and(|p| app.terminals.needs_attention(p)) {
            attention_dot(ui, r);
        }
        right = r.x - ui.theme.s(2.0);
    }
    let rect = Rect::new(right - size.w, cy - size.h / 2.0, size.w, size.h);
    let open = app.layout_picker.is_some();
    let shown = app.shown_regions();
    let tip = l("Layout and the parts shown…", "布局与显示的区域…");
    if plan_button(ui, Id::new("layout-plans"), rect, app.settings.layout, &shown, app.drawn_regions(), None, &tip, open).clicked {
        app.layout_picker = if open { None } else { Some(rect) };
    }
    rect.x
}

/// The orange dot of a terminal that rang while hidden.
fn attention_dot(ui: &mut Ui, rect: Rect) {
    let t = ui.theme;
    let d = 6.0;
    let color = Color::hex(if t.dark { 0xFF9F0A } else { 0xFF9500 });
    ui.painter.fill_ellipse(Point::new(rect.right() - 3.0 - d / 2.0, rect.y + 3.0 + d / 2.0), d / 2.0, d / 2.0, color);
}

/// What a part's switch is called in the picker.
fn region_title(app: &App, region: Region) -> String {
    match region {
        Region::Sidebar => l("Sidebar", "侧边栏"),
        Region::List => match app.selected.map(|id| app.tab_on_top(id)) {
            Some(None) if app.settings.tree_in_list => l("Files", "文件"),
            Some(Some(ProjectTab::Log)) => l("Log", "提交历史"),
            _ => l("Changes", "变更"),
        },
        Region::Viewer => l("Diff", "diff"),
        Region::Terminal => l("Terminal", "终端"),
        Region::Graph => l("Graph", "Git 树"),
    }
}

fn region_tip(app: &App, region: Region, on: bool) -> String {
    let log = app.current_project().is_some_and(|p| p.tab == ProjectTab::Log);
    let what = match (region, on) {
        (Region::Sidebar, true) => l("Hide Sidebar", "隐藏侧边栏"),
        (Region::Sidebar, false) => l("Show Sidebar", "显示侧边栏"),
        (Region::List, true) if log => l("Hide Log", "隐藏提交历史"),
        (Region::List, true) => l("Hide Changes", "隐藏变更列表"),
        (Region::List, false) if log => l("Show Log", "显示提交历史"),
        (Region::List, false) => l("Show Changes", "显示变更列表"),
        (Region::Viewer, true) => l("Hide Diff", "隐藏 diff"),
        (Region::Viewer, false) => l("Show Diff", "显示 diff"),
        (Region::Terminal, true) => app.tip(l("Hide Terminal", "隐藏终端"), "view.terminal"),
        (Region::Terminal, false) => app.tip(l("Show Terminal", "显示终端"), "view.terminal"),
        (Region::Graph, true) => l("Unpin the Git graph: it drops down from a branch again", "取消固定 Git 树：重新从分支处弹出"),
        (Region::Graph, false) if app.settings.layout == Preset::Horizontal => l("Pin the Git graph left of Changes", "把 Git 树固定在「变更」左侧"),
        (Region::Graph, false) => l("Pin the Git graph above Changes and the diff", "把 Git 树固定在「变更」和 diff 上方"),
    };
    let key = alone_key();
    what + &l(&format!(" · {key}-click: this alone"), &format!(" · {key}+单击：只显示这一块"))
}

/// A button whose icon is a little floor plan.
#[allow(clippy::too_many_arguments)]
fn plan_button(ui: &mut Ui, id: Id, rect: Rect, preset: Preset, solid: &[Region], drawn: &[Region], focus: Option<Region>, tip: &str, on: bool) -> crate::ui::Response {
    let r = ui.interact(id, rect);
    let t = ui.theme;
    let radius = t.s(5.0);
    if on {
        ui.round(rect, radius, t.accent.alpha(if t.dark { 0.28 } else { 0.16 }));
    } else if r.dragging || r.hovered {
        ui.round(rect, radius, if r.dragging { t.pressed } else { t.hover });
    }
    let color = if on { t.accent } else { t.text2 };
    let area = rect.centered(Size::new(t.s(18.0), t.s(13.0))).snapped(ui.painter.scale());
    draw_icon(ui, preset, solid, drawn, focus, area, color);
    ui.tooltip(&r, tip);
    r
}

/// How wide `chip` draws a switch with this title.
fn chip_width(ui: &mut Ui, title: &str, on: bool) -> f32 {
    let t = ui.theme;
    let font = t.font_w(12.0, if on { crate::paint::Weight::Semibold } else { crate::paint::Weight::Medium });
    t.s(8.0) + t.s(18.0) + t.s(5.0) + ui.text_width(title, font).ceil() + t.s(8.0)
}

/// A switch in the picker: a little floor plan and a name, lit while on.
#[allow(clippy::too_many_arguments)]
fn chip(ui: &mut Ui, id: Id, rect: Rect, preset: Preset, solid: &[Region], drawn: &[Region], focus: Option<Region>, title: &str, tip: &str, on: bool) -> crate::ui::Response {
    let r = ui.interact(id, rect);
    let t = ui.theme;
    let radius = t.s(7.0);
    if on {
        ui.round(rect, radius, t.accent.alpha(if t.dark { 0.28 } else { 0.16 }));
    } else if r.dragging || r.hovered {
        ui.round(rect, radius, if r.dragging { t.pressed } else { t.hover });
    }
    let icon = Rect::new(rect.x + t.s(8.0), rect.center().y - t.s(6.5), t.s(18.0), t.s(13.0)).snapped(ui.painter.scale());
    draw_icon(ui, preset, solid, drawn, focus, icon, if on { t.accent } else { t.text2 });
    let font = t.font_w(12.0, if on { crate::paint::Weight::Semibold } else { crate::paint::Weight::Medium });
    let text = Rect::new(icon.right() + t.s(5.0), rect.y, rect.right() - icon.right() - t.s(5.0), rect.h);
    ui.label_with(text, title, font, if on { t.text } else { t.text2 }, Align::Left, Overflow::Clip);
    ui.tooltip(&r, tip);
    r
}

/// A floor plan drawn small in one colour: the parts in `drawn` as outlines, those in `solid` filled. With a `focus`,
/// the other parts are drawn faint, so the plan says which part the button is about.
fn draw_icon(ui: &mut Ui, preset: Preset, solid: &[Region], drawn: &[Region], focus: Option<Region>, area: Rect, color: Color) {
    for (region, rect) in plan_rects(preset, drawn, area, 1.5) {
        let c = if focus.is_some_and(|f| f != region) { color.alpha(0.4) } else { color };
        if solid.contains(&region) {
            ui.painter.fill_round_rect(rect, 1.2, c);
        } else {
            ui.painter.stroke_round_rect(rect.inset(0.5), 1.2, 1.0, c);
        }
    }
}

/// Where the parts of a plan lie when it is drawn in `area`: laid out at a size where everything fits, then scaled down,
/// so the drawing has the plan's proportions rather than the parts' least sizes.
pub fn plan_rects(preset: Preset, drawn: &[Region], area: Rect, gap: f32) -> Vec<(Region, Rect)> {
    let big = Rect::new(0.0, 0.0, 1500.0, 940.0);
    let mut sizes = layout::Sizes::default();
    // One more part over the others (#165): each a little lower, so that the viewer is still to be seen.
    if drawn.contains(&Region::Graph) {
        for key in [SizeKey::GraphHeight, SizeKey::ListHeight, SizeKey::TerminalHeight] {
            *sizes.get_mut(key) *= 0.75;
        }
    }
    let solution = layout::solve(preset, drawn, big, &sizes, layout::VIEWER_HEADER);
    let (sx, sy) = (area.w / big.w, area.h / big.h);
    solution
        .rects
        .iter()
        .map(|(region, r)| {
            // Each part keeps clear of the next by `gap`, and the outer ones meet the drawing's edge.
            let (x0, y0, x1, y1) = (area.x + r.x * sx, area.y + r.y * sy, area.x + r.right() * sx, area.y + r.bottom() * sy);
            let left = if r.x > 0.5 { x0 + gap / 2.0 } else { x0 };
            let top = if r.y > 0.5 { y0 + gap / 2.0 } else { y0 };
            let right = if r.right() < big.w - 0.5 { x1 - gap / 2.0 } else { x1 };
            let bottom = if r.bottom() < big.h - 0.5 { y1 - gap / 2.0 } else { y1 };
            (*region, Rect::new(left, top, (right - left).max(0.0), (bottom - top).max(0.0)))
        })
        .collect()
}

/// What the picture of a plan holds, with the graph docked or not. The single row (#233) has a column for the graph all
/// the same, drawn faint until it is docked: where it will go is what tells that plan from the others.
fn picture_regions(preset: Preset, docked: bool) -> &'static [Region] {
    if docked || preset == Preset::Horizontal { &Region::ALL } else { &Region::USUAL }
}

/// Said of the single row while the graph is not docked.
fn graph_hint() -> String {
    l("Once the Git graph is pinned, it shows left of Changes", "固定 Git 树后，它会显示在「变更」左侧")
}

/// A floor plan in shades of the text colour, outlined: the viewer faintest, then the sidebar, the list, a docked graph,
/// and the terminals strongest. Shades of the text read on any background; the window's own colours all but vanished
/// on a dark one. `docked` is whether the graph is: a column it does not fill yet is an outline.
pub fn draw_picture(ui: &mut Ui, preset: Preset, drawn: &[Region], docked: bool, area: Rect) {
    let t = ui.theme;
    for (region, rect) in plan_rects(preset, drawn, area, 2.0) {
        if region == Region::Graph && !docked {
            ui.round(rect.inset(1.0), t.s(2.0), t.text.alpha(0.06));
            ui.painter.stroke_round_rect(rect.inset(1.5), t.s(2.0), 1.0, t.text.alpha(0.3));
            continue;
        }
        let strength = match region {
            Region::Viewer => 0.18,
            Region::Sidebar => 0.32,
            Region::List => 0.48,
            Region::Graph => 0.61,
            Region::Terminal => 0.74,
        };
        ui.round(rect.inset(1.0), t.s(2.0), t.text.alpha(strength));
    }
    ui.painter.stroke_round_rect(area.inset(0.5), t.s(4.0), 1.0, t.text.alpha(0.55));
}

/// The seven floor plans in a row, small, for Settings: the one in use outlined.
pub fn settings_choices(app: &mut App, ui: &mut Ui, right: f32, cy: f32) {
    let t = ui.theme;
    let size = Size::new(t.s(36.0), t.s(26.0));
    let gap = t.s(4.0);
    let mut x = right - (size.w + gap) * Preset::ALL.len() as f32 + gap;
    for preset in Preset::ALL {
        let rect = Rect::new(x, cy - size.h / 2.0, size.w, size.h);
        let r = ui.interact(Id::new("set-layout").with(preset.key()), rect);
        let selected = app.settings.layout == preset;
        if r.hovered && !selected {
            ui.round(rect, t.s(6.0), t.hover);
        }
        let waits = preset == Preset::Horizontal && !app.graph_visible;
        draw_picture(ui, preset, picture_regions(preset, false), !waits, rect.inset(t.s(3.0)));
        if selected {
            ui.painter.stroke_round_rect(rect.inset(0.75), t.s(6.0), 1.5, t.accent);
        }
        let tip = if waits { format!("{} · {}", preset.title(), graph_hint()) } else { preset.title() };
        ui.tooltip(&r, &tip);
        if r.clicked {
            app.set_layout(preset);
        }
        x += size.w + gap;
    }
}

/// Where the file tree shows (#167), picked in `rect`: in the sidebar, or as a tab beside Changes and Log.
pub fn file_tree_place(app: &mut App, ui: &mut Ui, id: Id, rect: Rect) {
    let titles = [l("Sidebar", "侧边栏"), l("Tab beside Changes", "变更旁的标签")];
    if let Some(i) = segmented(ui, id, rect, &titles, usize::from(app.settings.tree_in_list)) {
        app.set_tree_in_list(i == 1);
    }
}

/// Dropped from the layout button: a switch for each part there is, "the diff alone", the seven floor plans, to pick one
/// by clicking it, and where the file tree shows.
pub fn picker(app: &mut App, ui: &mut Ui) {
    let Some(anchor) = app.layout_picker else { return };
    let t = ui.theme;
    // English names five parts longer than Chinese does.
    let card = Size::new(t.s(if is_chinese() { 132.0 } else { 140.0 }), t.s(76.0));
    let gap = t.s(10.0);
    let pad = t.s(14.0);
    let title_h = t.s(26.0);
    let chip_h = t.s(26.0);
    let name_h = t.s(22.0);
    let tree_h = t.s(26.0);
    let w = card.w * 3.0 + gap * 2.0 + pad * 2.0;
    let rows = Preset::ALL.len().div_ceil(3) as f32;
    // In the single row without the graph, where that will go (#233).
    let hint_h = if app.settings.layout == Preset::Horizontal && !app.graph_visible { t.s(24.0) } else { 0.0 };
    let h = pad + title_h + gap + chip_h + gap + (card.h + name_h + t.s(14.0)) * rows + hint_h + tree_h + gap + t.s(32.0) + pad;
    let bounds = ui.bounds().inset(6.0);
    let rect = Rect::new(anchor.right() - w, anchor.bottom() + t.s(6.0), w, h).clamped_into(&bounds).snapped(ui.painter.scale());
    let mut close = false;
    let mut picked: Option<Preset> = None;
    let mut switch: Option<(Region, bool)> = None;
    let mut alone = false;
    ui.with_layer(layer::MENU, |ui| {
        // A press anywhere outside closes it, and goes no further, except on the button that opened it, which closes it
        // as well.
        let back = ui.block(Id::new("layout-picker-back"), ui.bounds());
        if back.pressed || back.secondary || back.middle {
            close = true;
        }
        ui.painter.shadow(rect, t.s(10.0), t.s(16.0), t.shadow);
        ui.round(rect, t.s(10.0), t.elevated);
        ui.painter.stroke_round_rect(rect.inset(0.5), t.s(10.0), 1.0, t.hairline);
        ui.block(Id::new("layout-picker-panel"), rect);
        let title = Rect::new(rect.x + pad, rect.y + pad, rect.w - pad * 2.0, title_h);
        ui.label(title, &l("Layout", "布局"), t.font_w(13.0, crate::paint::Weight::Semibold), t.text);
        let preset = app.settings.layout;
        let shown = app.shown_regions();
        // "The diff alone", at the title's right.
        let only = l("Diff Only", "只看 diff");
        let on = shown == [Region::Viewer];
        let cw = chip_width(ui, &only, on);
        let r = Rect::new(title.right() - cw, title.center().y - chip_h / 2.0, cw, chip_h);
        let tip = app.tip(l("Diff Only", "只看 diff"), "view.maximize") + &l(" · again to put the rest back", " · 再按一次恢复");
        if chip(ui, Id::new("picker-diff-only"), r, preset, &[Region::Viewer], &[Region::Viewer], None, &only, &tip, on).clicked {
            alone = true;
        }
        // A switch for each part, under the title.
        let mut x = title.x;
        let cy = title.bottom() + gap + chip_h / 2.0;
        let docked = app.drawn_regions();
        for region in app.available_regions() {
            let on = app.is_on(region);
            let name = region_title(app, region);
            let cw = chip_width(ui, &name, on);
            let r = Rect::new(x, cy - chip_h / 2.0, cw, chip_h);
            let solid: &[Region] = if on { std::slice::from_ref(&region) } else { &[] };
            let tip = region_tip(app, region, on);
            // The graph's place shows on its own switch, and on all of them once it is docked (#165).
            let drawn: &[Region] = if region == Region::Graph { &Region::ALL } else { docked };
            let response = chip(ui, Id::new("picker-switch").with(region.key()), r, preset, solid, drawn, Some(region), &name, &tip, on);
            if region == Region::Terminal && !on && app.selected.is_some_and(|p| app.terminals.needs_attention(p)) {
                attention_dot(ui, r);
            }
            if response.clicked {
                switch = Some((region, wants_alone(response.mods)));
            }
            x += cw + t.s(4.0);
        }
        // The plans, three to a row.
        let top = cy + chip_h / 2.0 + gap;
        for (i, p) in Preset::ALL.into_iter().enumerate() {
            let (col, row) = ((i % 3) as f32, (i / 3) as f32);
            let cell = Rect::new(rect.x + pad + col * (card.w + gap), top + row * (card.h + name_h + t.s(14.0)), card.w, card.h + name_h + t.s(8.0));
            let r = ui.interact(Id::new("picker-plan").with(p.key()), cell);
            let selected = p == preset;
            if selected {
                ui.round(cell, t.s(9.0), t.selection);
                ui.painter.stroke_round_rect(cell.inset(0.75), t.s(9.0), 1.5, t.accent);
            } else if r.hovered {
                ui.round(cell, t.s(9.0), t.hover);
            }
            let picture = Rect::new(cell.x + t.s(7.0), cell.y + t.s(7.0), cell.w - t.s(14.0), card.h - t.s(7.0));
            draw_picture(ui, p, picture_regions(p, app.graph_visible), app.graph_visible, picture);
            let weight = if selected { crate::paint::Weight::Semibold } else { crate::paint::Weight::Medium };
            let name = Rect::new(cell.x + t.s(7.0), cell.y + card.h + t.s(2.0), cell.w - t.s(14.0), name_h);
            ui.label_with(name, &p.title(), t.font_w(12.0, weight), if selected { t.text } else { t.text2 }, Align::Left, Overflow::Ellipsis);
            if p == Preset::Horizontal && !app.graph_visible {
                ui.tooltip(&r, &graph_hint());
            }
            if r.clicked {
                picked = Some(p);
            }
        }
        let below = top + (card.h + name_h + t.s(14.0)) * rows;
        if hint_h > 0.0 {
            ui.label(Rect::new(title.x, below, title.w, t.s(16.0)), &graph_hint(), t.font(11.5), t.text3);
        }
        // Under the projects, or a tab beside Changes and Log (#167).
        let tree = Rect::new(title.x, below + hint_h, title.w, tree_h);
        ui.label(tree, &l("File tree", "文件树"), t.font(12.5), t.text);
        let choice = t.s(240.0);
        file_tree_place(app, ui, Id::new("picker-tree-place"), Rect::new(tree.right() - choice, tree.y, choice, tree.h));
        let note_y = tree.bottom() + gap;
        let key = alone_key();
        let note = l(
            &format!("{key}-click a part to show it alone; {key}-click it again to put the rest back."),
            &format!("{key}+单击一块区域，只显示那一块；再 {key}+单击，其余的回来。"),
        );
        ui.label_with(Rect::new(rect.x + pad, note_y, rect.w - pad * 2.0, t.s(32.0)), &note, t.font(11.5), t.text3, Align::Left, Overflow::Wrap);
    });
    if let Some(p) = picked {
        app.set_layout(p);
        close = true;
    }
    if let Some((region, solo)) = switch {
        app.click_switch(region, solo);
    }
    if alone {
        app.toggle_maximize_viewer();
    }
    if close {
        app.layout_picker = None;
    }
}

/// Escape closes the floor plans, before anything under them sees it.
pub fn picker_keys(app: &mut App, ui: &mut Ui) {
    if app.layout_picker.is_none() {
        return;
    }
    if let Some((Key::Escape, _)) = ui.key() {
        ui.consume();
        app.layout_picker = None;
    } else if matches!(ui.event, Some(Event::Key { .. })) {
        // Any other key closes them too and goes on to whatever it is for.
        app.layout_picker = None;
    }
}
