//! The terminal panel: the tab that shows, beside a list of every tab of every project (a tab may also belong to no
//! project, in the home folder). Maximized, the panel fills the window; back, it is where it was.
//!
//! The screen is drawn cell by cell from alacritty_terminal's grid: plain ASCII in runs, anything wider or from
//! another face one character at a time at its own column, so the columns stay true whatever the font falls back to.

use std::time::{Duration, Instant};

use super::components::key_caps;
use crate::app::project::ProjectId;
use crate::app::terminal::TabId;
use crate::app::{ids, App, MenuItem, PlatformRequest};
use crate::core::lang::l;
use crate::core::lf;
use crate::geom::{Color, Point, Rect, Size};
use crate::icons::Icon;
use crate::input::{Event, Key, Modifiers, MouseButton};
use crate::paint::{ColorRun, CursorIcon, Font, Overflow, TextRequest, TextStyle, Weight};
use crate::pane_tree::PaneAxis;
use crate::platform::Platform;
use crate::terminal::{
    fitted_icon_size, is_icon, key_bytes, mouse_report, mix, same_dir, Column, CursorShape, Dimensions, Flags, GridPoint,
    Line, Palette, Scroll, Selection, SelectionType, SessionId, Side, TermMode,
};
use crate::ui::{Align, Id, Ui};
use crate::widgets::{icon_button, splitter, vscrollbar};

const MOUSE_MODES: TermMode = TermMode::MOUSE_REPORT_CLICK.union(TermMode::MOUSE_DRAG).union(TermMode::MOUSE_MOTION);

/// Below this width the tab list shows only the projects' marks.
const COMPACT_BELOW: f32 = 560.0;

fn header_h(ui: &Ui) -> f32 {
    ui.theme.s(26.0)
}

fn orange(ui: &Ui) -> Color {
    Color::hex(if ui.theme.dark { 0xFF9F0A } else { 0xFF9500 })
}

/// The panel in `rect`: the tab list on the left, the tab that shows on the right. With `at_top` (or `maximized`) the
/// panel's top edge is the window's: it has a header in the top bar's row, as the other parts do, holding its buttons
/// (and the switches when it is the top right part); otherwise they sit in the terminal's own header. `column` is the
/// tall, narrow place (#43), whose hide button points right.
#[allow(clippy::too_many_arguments)]
pub fn terminal_panel(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect, project: ProjectId, column: bool, at_top: bool, maximized: bool) {
    let t = ui.theme;
    ui.fill(rect, t.window);
    ui.block(Id::new("terminal-panel"), rect);
    app.terminals.pane_rects.clear();
    let mut body = rect;
    let top_header = at_top || maximized;
    if top_header {
        let h = super::caption::bar_height(ui);
        let header = Rect::new(rect.x, rect.y, rect.w, h);
        if platform.caption_buttons() {
            // The top bar moves the window, here as elsewhere.
            ui.window_drag_area(header);
        }
        ui.fill(header, t.panel);
        ui.hline(rect.x, header.bottom(), rect.w, t.hairline);
        body = Rect::new(rect.x, header.bottom() + 1.0, rect.w, (rect.h - h - 1.0).max(0.0));
        panel_header(app, ui, platform, header, column, maximized);
    }
    let compact = rect.w < t.s(COMPACT_BELOW);
    let shown_tab = app.shown_tab();
    let shown = app.shown_terminal();
    // The list of tabs only while it says more than the sidebar does (#76).
    let mut left = body.x;
    if app.terminal_list_shown() {
        let list = Rect::new(body.x, body.y, t.s(if compact { 44.0 } else { 184.0 }), body.h);
        tab_list(app, ui, platform, list, shown_tab, compact);
        ui.vline(list.right(), body.y, body.h, t.hairline);
        left = list.right() + 1.0;
    }
    let right = Rect::new(left, body.y, (body.right() - left).max(0.0), body.h);
    match shown {
        Some(id) => {
            let tid = ids::terminal(id);
            let focused = ui.has_focus(tid) || app.focus == Some(tid);
            let mut screen = right;
            if !top_header {
                let header = Rect::new(right.x, right.y, right.w, header_h(ui));
                screen = Rect::new(right.x, header.bottom(), right.w, (right.h - header.h).max(0.0));
                pane_header(app, ui, platform, header, id, focused, true);
            }
            panes(app, ui, platform, screen, id);
        }
        None => empty(app, ui, right, project),
    }
    if !top_header {
        let b = t.s(22.0);
        let y = right.y + ((header_h(ui) - b) / 2.0).round();
        buttons(app, ui, right.x, right.right() - t.s(6.0), y, column, maximized);
    }
}

/// The terminals of the tab on screen: one, or several panes (#121) with a divider to drag between each two halves.
/// `active` is the one used last.
fn panes(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect, active: SessionId) {
    let t = ui.theme;
    let Some(tab) = app.terminals.tab_of(active) else { return };
    let (tab_id, layout, several) = (tab.id, tab.panes.layout(rect), tab.panes.is_split());
    if app.terminals.motion.is_none() {
        app.terminals.pane_area = rect.size();
    }
    let background = Color::hex(t.terminal.background);
    for (id, pane) in &layout.panes {
        let tid = ids::terminal(*id);
        let focused = ui.has_focus(tid) || app.focus == Some(tid);
        pane_body(app, ui, platform, *pane, *id, focused);
        // The panes that aren't used stand back a little.
        if several && *id != active {
            ui.fill(*pane, background.alpha(0.4));
        }
    }
    // After the panes, so a drag at an edge resizes rather than selects.
    let mut dragging = false;
    for d in &layout.dividers {
        ui.fill(d.line, background.lerp(t.text3, 0.4));
        let Some((least, most)) = d.range().filter(|_| app.terminals.motion.is_none()) else { continue };
        let upright = d.axis == PaneAxis::Row;
        let grip = if upright { Rect::new(d.line.x - 3.0, d.line.y, 7.0, d.line.h) } else { Rect::new(d.line.x, d.line.y - 3.0, d.line.w, 7.0) };
        let id = d.path.iter().fold(Id::new("terminal-split").with(tab_id), |id, second| id.with(*second));
        let mut length = d.length;
        let done = splitter(ui, id, grip, upright, &mut length, least, most, 1.0);
        dragging |= ui.st.is_active(id) && !done;
        if (length - d.length).abs() >= 0.5 {
            app.set_terminal_divider(tab_id, &d.path, length / d.room);
            ui.request_repaint();
        }
    }
    app.terminals.dragging_divider = dragging;
}

/// New Tab, Maximize and Hide, ending at `right`; returns where they begin.
fn buttons(app: &mut App, ui: &mut Ui, left: f32, right: f32, y: f32, column: bool, maximized: bool) -> f32 {
    let t = ui.theme;
    let b = t.s(22.0);
    let gap = t.s(2.0);
    let hide = Rect::new(right - b, y, b, b);
    let maximize = hide.offset(-(b + gap), 0.0);
    let add = maximize.offset(-(b + gap), 0.0);
    let fits = |r: Rect| r.x >= left;
    if fits(add) && icon_button(ui, Id::new("terminal-new"), add, Icon::Add, &app.tip(l("New Terminal Tab", "新建终端标签"), "term.new"), true, false).clicked {
        if maximized {
            // Maximized, the tab may go to the project of the tab on screen, or to the home folder.
            add_menu(app, Point::new(add.x, add.bottom() + t.s(2.0)));
        } else {
            app.open_terminal_in_current_project();
        }
    }
    let (icon, tip) = if maximized {
        (Icon::ArrowMinimize, app.tip(l("Restore Terminal", "还原终端"), "term.maximize"))
    } else {
        (Icon::ArrowMaximize, app.tip(l("Maximize Terminal", "最大化终端"), "term.maximize"))
    };
    if fits(maximize) && icon_button(ui, Id::new("terminal-maximize"), maximize, icon, &tip, true, false).clicked {
        app.toggle_maximized_terminal();
    }
    let icon = if column && !maximized { Icon::ChevronRight } else { Icon::ChevronDown };
    if fits(hide) && icon_button(ui, Id::new("terminal-hide"), hide, icon, &app.tip(l("Hide Terminal", "隐藏终端"), "view.terminal"), true, false).clicked {
        app.hide_terminals();
    }
    [add, maximize, hide].into_iter().find(|r| fits(*r)).map_or(right, |r| r.x)
}

/// ＋ in the maximized panel: a tab in the project of the tab on screen, or in the home folder.
fn add_menu(app: &mut App, at: Point) {
    let shown_project = app.shown_terminal().and_then(|id| app.terminals.session(id)).and_then(|s| s.project);
    let project = shown_project.or(app.selected).and_then(|p| app.project(p)).map(|p| (p.id, p.name.clone()));
    let mut items = Vec::new();
    if let Some((id, name)) = project {
        items.push(
            MenuItem::new(lf!("New Tab in {name}", "在 {name} 中新建标签"), move |app: &mut App| {
                app.open_terminal(id, None);
            })
            .shortcut("Ctrl+Shift+T"),
        );
    }
    items.push(MenuItem::new(l("New Tab in Home Folder", "在主目录新建标签"), |app: &mut App| {
        app.open_terminal_home();
    }));
    app.open_menu(at, items);
}

/// In the top bar's row: the panel's name and buttons, and the layout button when this is the top right part; a narrow
/// one drops the name. Maximized, the panel reaches the caption buttons.
fn panel_header(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, header: Rect, column: bool, maximized: bool) {
    use crate::layout::Region;
    let t = ui.theme;
    let cy = header.center().y;
    let caption = if maximized || app.is_top_right(Region::Terminal) { app.caption_width } else { 0.0 };
    let mut right = header.right() - if caption > 0.0 { caption + t.s(6.0) } else { t.s(10.0) };
    let title = l("Terminal", "终端");
    let font = t.font_w(12.0, Weight::Semibold);
    let title_w = ui.text_width(&title, font).ceil();
    let left = header.x + t.s(14.0);
    if !maximized && app.hosts_switches(Region::Terminal) {
        right = super::layout_switches::button(app, ui, right, cy, false);
        right -= t.s(5.0);
        ui.vline(right, cy - t.s(7.0), t.s(14.0), t.hairline);
        right -= t.s(6.0);
    }
    let start = buttons(app, ui, header.x + t.s(6.0), right, cy - t.s(11.0), column, maximized);
    if start - left < title_w + t.s(8.0) {
        return;
    }
    ui.label_with(Rect::new(left, header.y, title_w + 1.0, header.h), &title, font, t.text2, Align::Left, Overflow::Clip);
    // The program in the tab on screen after the name, and the button that closes that tab.
    let Some(s) = app.shown_terminal().and_then(|id| app.terminals.session(id)) else { return };
    let id = s.id;
    let x = left + title_w + t.s(8.0);
    let process = s.process_name.clone();
    let pfont = t.font(11.5);
    let close_w = t.s(18.0);
    let room = start - t.s(8.0) - x - close_w - t.s(4.0);
    if room <= t.s(24.0) {
        return;
    }
    let w = ui.text_width(&process, pfont).ceil().min(room);
    ui.label_with(Rect::new(x, header.y, w + 1.0, header.h), &process, pfont, t.text3, Align::Left, Overflow::Ellipsis);
    close_button(app, ui, platform, Rect::new(x + w + t.s(4.0), cy - close_w / 2.0, close_w, close_w), id);
}

/// ✕: closes the tab, or of several panes the one used last, asking first when a program is running in it.
fn close_button(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect, id: SessionId) {
    let t = ui.theme;
    let r = ui.interact(Id::new("terminal-close").with(id), rect);
    if r.hovered {
        ui.round(rect, t.s(5.0), t.hover);
    }
    let g = t.s(9.0);
    ui.icon(Icon::Dismiss, rect.centered(Size::new(g, g)), if r.hovered { t.text } else { t.text3 });
    let tip = if app.terminals.has_siblings(id) {
        l("Close This Pane (Ctrl+Shift+W)", "关闭这个分屏 (Ctrl+Shift+W)")
    } else {
        l("Close Terminal Tab (Ctrl+Shift+W)", "关闭终端标签 (Ctrl+Shift+W)")
    };
    ui.tooltip(&r, &tip);
    if r.clicked {
        app.close_terminal_checked(id, platform);
    }
}

/// No tab yet in this project: a line saying so and a button to open one.
fn empty(app: &mut App, ui: &mut Ui, rect: Rect, project: ProjectId) {
    let t = ui.theme;
    ui.fill(rect, Color::hex(t.terminal.background));
    let name = app.project(project).map(|p| p.name.clone()).unwrap_or_default();
    let line_h = t.s(18.0);
    let button_h = t.s(30.0);
    let gap = t.s(10.0);
    let top = rect.y + ((rect.h - line_h - gap - button_h) / 2.0).max(t.s(8.0)).round();
    let text = lf!("No terminal open in {name}", "{name} 里还没有打开终端");
    ui.label_with(Rect::new(rect.x, top, rect.w, line_h), &text, t.font(12.5), t.text3, Align::Center, Overflow::Ellipsis);

    let font = t.font_w(12.5, Weight::Medium);
    let title = l("New Terminal Tab", "新建终端标签");
    let keys = app.shortcut_label("term.new");
    let keys = keys.as_str();
    let icon = t.s(12.0);
    let gap_in = t.s(7.0);
    let title_w = ui.text_width(&title, font).ceil();
    // The keys as they are now (#74), none when the user took them away.
    let keys_w = if keys.is_empty() { 0.0 } else { gap_in + super::components::key_caps_width(ui, keys, 11.0) };
    let pad = t.s(13.0);
    let w = pad * 2.0 + icon + gap_in + title_w + keys_w;
    let button = Rect::new((rect.center().x - w / 2.0).round(), top + line_h + gap, w, button_h);
    let r = ui.interact(Id::new("terminal-empty-new"), button);
    ui.round(button, t.s(8.0), t.selection);
    if r.hovered {
        ui.round(button, t.s(8.0), t.hover);
    }
    let cy = button.center().y;
    let mut x = button.x + pad;
    ui.icon(Icon::Add, Rect::new(x, cy - icon / 2.0, icon, icon), t.text);
    x += icon + gap_in;
    ui.label(Rect::new(x, button.y, title_w + 1.0, button_h), &title, font, t.text);
    if !keys.is_empty() {
        key_caps(ui, x + title_w + gap_in, cy, keys, 11.0);
    }
    if r.clicked {
        app.open_terminal(project, None);
    }
}

// MARK: - The tab list

/// What a tab's row shows, gathered before drawing.
struct TabRow {
    id: TabId,
    project: Option<ProjectId>,
    name: String,
    detail: String,
    dot: Color,
    /// At work (running something that prints by itself), and not waiting on you: its light breathes.
    breathes: bool,
    icon: Option<(crate::paint::ImageSource, Size)>,
    avatar_name: String,
    /// What runs in each pane, when there are several (#121).
    programs: Vec<String>,
}

/// Every tab, of every project, in the sidebar's order (those of no project last), the one on screen picked.
fn tab_list(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect, shown: Option<TabId>, compact: bool) {
    let t = ui.theme;
    ui.fill(rect, t.panel);
    let rows: Vec<TabRow> = app
        .listed_terminal_tabs()
        .into_iter()
        .filter_map(|id| {
            // The row goes by the pane used last; its light sums them all up.
            let s = app.terminals.session(app.terminals.tab(id)?.active)?;
            let panes = app.terminals.panes_of(id);
            let project = s.project.and_then(|p| app.project(p));
            let dot = dot_color(ui, &panes);
            let name = match project {
                Some(p) if !same_dir(&s.directory, &p.url) => {
                    let folder = s.directory.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                    format!("{} › {folder}", p.name)
                }
                Some(p) => p.name.clone(),
                None => l("Home", "主目录"),
            };
            let subtitle = s.subtitle();
            let detail = if subtitle.is_empty() { s.process_name.clone() } else { format!("{} · {subtitle}", s.process_name) };
            Some(TabRow {
                id,
                project: s.project,
                name,
                detail,
                dot,
                breathes: breathes(&panes),
                icon: project.and_then(|p| p.icon.clone()),
                avatar_name: project.map(|p| p.name.clone()).unwrap_or_default(),
                programs: if panes.len() > 1 { panes.iter().map(|p| p.process_name.clone()).collect() } else { Vec::new() },
            })
        })
        .collect();
    let row_h = t.s(if compact { 40.0 } else { 44.0 });
    let scroll_id = Id::new("terminal-tabs-scroll");
    let content_h = rows.len() as f32 * row_h + t.s(8.0);
    let mut scroll = app.terminals.tab_scroll;
    if let Some(d) = ui.scroll_target(scroll_id, rect) {
        scroll.offset += d.y;
    }
    scroll.clamp(content_h, rect.h);
    ui.push_clip(rect);
    let mut y = rect.y + t.s(4.0) - scroll.offset;
    for row in rows {
        let r = Rect::new(rect.x, y, rect.w, row_h);
        y += row_h;
        if r.bottom() < rect.y || r.y > rect.bottom() {
            continue;
        }
        tab_row(app, ui, platform, r, &row, shown == Some(row.id), compact);
    }
    ui.pop_clip();
    // After the rows, so it takes the clicks over them.
    vscrollbar(ui, scroll_id.with("bar"), rect, content_h, &mut scroll);
    app.terminals.tab_scroll = scroll;
}

#[allow(clippy::too_many_arguments)]
fn tab_row(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect, row: &TabRow, selected: bool, compact: bool) {
    let t = ui.theme;
    let id = row.id;
    let rid = Id::new("terminal-tab").with(id);
    let close_id = Id::new("terminal-tab-close").with(id);
    let r = ui.interact(rid, rect);
    let hovering = r.hovered || ui.is_hovered(close_id);
    let card = rect.inset_by(t.s(5.0), t.s(1.0), t.s(5.0), t.s(1.0));
    if selected {
        ui.round(card, t.s(7.0), t.selection);
    } else if hovering {
        ui.round(card, t.s(7.0), t.hover);
    }
    let mark_s = t.s(20.0);
    let mark_x = if compact { card.center().x - mark_s / 2.0 } else { card.x + t.s(8.0) };
    let mark = Rect::new(mark_x, card.center().y - mark_s / 2.0, mark_s, mark_s);
    match (&row.icon, row.project) {
        (Some((image, size)), _) => super::components::project_icon(ui, mark, image, *size),
        (None, Some(_)) => super::components::avatar(ui, mark, &row.avatar_name),
        (None, None) => {
            ui.round(mark, mark_s * 0.28, t.chip);
            ui.icon(Icon::Folder, mark.inset(t.s(4.0)), t.text2);
        }
    }
    // The tab's state, at the mark's corner: running something (green; a light that breathes slowly while the program
    // is at work), or rang while out of sight.
    let d = t.s(if row.breathes { 8.0 } else { 7.0 });
    let dot_c = Point::new(mark.right() - d * 0.3, mark.bottom() - d * 0.3);
    ui.painter.fill_ellipse(dot_c, d / 2.0 + 1.5, d / 2.0 + 1.5, if selected { t.selection } else { t.panel });
    if row.breathes {
        breathing_light(ui, dot_c, d, row.dot);
    } else {
        ui.painter.fill_ellipse(dot_c, d / 2.0, d / 2.0, row.dot);
    }

    let close_w = t.s(18.0);
    let close = Rect::new(card.right() - t.s(4.0) - close_w, card.center().y - close_w / 2.0, close_w, close_w);
    if !compact {
        let x = mark.right() + t.s(8.0);
        let limit = if hovering || selected { close.x - t.s(2.0) } else { card.right() - t.s(6.0) };
        let w = (limit - x).max(0.0);
        let name_font = t.font_w(12.0, if selected { Weight::Semibold } else { Weight::Medium });
        let cy = card.center().y;
        ui.label_with(Rect::new(x, cy - t.s(15.0), w, t.s(16.0)), &row.name, name_font, if selected { t.text } else { t.text2 }, Align::Left, Overflow::Ellipsis);
        ui.label_with(Rect::new(x, cy + t.s(1.0), w, t.s(14.0)), &row.detail, t.font(10.5), t.text3, Align::Left, Overflow::Ellipsis);
    }
    let programs = row.programs.join(l(", ", "、").as_str());
    ui.tooltip(&r, &format!("{}\n{}", row.name, if programs.is_empty() { &row.detail } else { &programs }));
    // The picked tab always shows its ✕; the others when the pointer is over them.
    if !compact && (hovering || selected) {
        let cr = ui.interact(close_id, close);
        if cr.hovered {
            ui.round(close, t.s(5.0), t.hover);
        }
        let g = t.s(9.0);
        ui.icon(Icon::Dismiss, close.centered(Size::new(g, g)), t.text3);
        let n = row.programs.len();
        let tip = if n > 1 {
            lf!("Close This Tab with Its {n} Panes", "关闭这个标签和里面的 {n} 个分屏")
        } else {
            l("Close Terminal Tab (Ctrl+Shift+W)", "关闭终端标签 (Ctrl+Shift+W)")
        };
        ui.tooltip(&cr, &tip);
        if cr.clicked {
            app.close_terminal_tab_checked(id, platform);
            return;
        }
    }
    if r.pressed {
        app.select_terminal(id);
    }
    if r.secondary {
        tab_menu(app, id, ui.mouse());
    }
}

/// A tab's right-click menu.
fn tab_menu(app: &mut App, id: TabId, at: Point) {
    let Some(tab) = app.terminals.tab(id) else { return };
    let project = tab.project.filter(|p| app.project(*p).is_some());
    let close = MenuItem::new(l("Close Terminal Tab", "关闭终端标签"), move |app: &mut App| app.close_terminal_tab(id));
    // With several panes, the key closes one of them.
    let close = if tab.panes.is_split() { close } else { close.shortcut("Ctrl+Shift+W") };
    let items = vec![
        MenuItem::new(l("New Tab Here", "在这里新建标签"), move |app: &mut App| match project {
            Some(p) => {
                app.open_terminal(p, None);
            }
            None => {
                app.open_terminal_home();
            }
        }),
        MenuItem::new(l("Clear", "清屏"), move |app: &mut App| {
            if let Some(s) = app.terminals.tab(id).and_then(|t| app.terminals.session(t.active)) {
                s.clear();
            }
        }),
        MenuItem::separator(),
        close,
    ];
    app.open_menu(at, items);
}

/// How far into its breath a light is: 1 bright, 0 dim, about every 2.4 seconds.
fn breath() -> f32 {
    static START: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
    let phase = (START.get_or_init(Instant::now).elapsed().as_millis() % 2400) as f32 / 2400.0;
    0.5 + 0.5 * (phase * std::f32::consts::TAU).cos()
}

/// A light that breathes slowly, with a glow that spreads as it brightens: a tab running something. Redrawn a few
/// times a second, and only while it is in sight.
fn breathing_light(ui: &mut Ui, center: Point, d: f32, color: Color) {
    let b = breath();
    let glow = d / 2.0 * (1.0 + 0.8 * b);
    ui.painter.fill_ellipse(center, glow, glow, color.alpha(0.3 * b));
    ui.painter.fill_ellipse(center, d / 2.0, d / 2.0, color.alpha(0.35 + 0.65 * b));
    ui.repaint_after(Duration::from_millis(66));
}

/// Whether a tab's light breathes: something in one of its panes is at work, and none waits on you.
fn breathes(panes: &[&crate::terminal::Session]) -> bool {
    panes.iter().any(|s| s.is_working()) && !panes.iter().any(|s| s.needs_attention)
}

fn dot_color(ui: &Ui, panes: &[&crate::terminal::Session]) -> Color {
    let t = ui.theme;
    if panes.iter().any(|s| s.needs_attention) {
        orange(ui)
    } else if panes.iter().any(|s| s.is_busy) {
        t.added
    } else {
        t.text3.alpha(0.6)
    }
}

// MARK: - A terminal

/// Cell size for the terminal font.
fn cell_size(ui: &Ui, font: Font) -> Size {
    let m = ui.backend.metrics(font);
    Size::new(m.char_width.max(1.0), (m.ascent + m.descent).max(font.size * 1.2).ceil())
}

#[allow(clippy::too_many_arguments)]
fn pane_header(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, header: Rect, id: SessionId, focused: bool, holds_buttons: bool) {
    let t = ui.theme;
    let hid = Id::new("terminal-header").with(id);
    ui.fill(header, t.panel);
    if focused {
        ui.fill(Rect::new(header.x, header.y, header.w, 1.5), t.accent);
    }
    let r = ui.interact(hid, header);
    let Some(s) = app.terminals.session(id) else { return };
    let breathes = breathes(&[s]);
    let dot = dot_color(ui, &[s]);
    let name = s.process_name.clone();
    let subtitle = s.subtitle().to_string();
    let root = s.project.and_then(|p| app.project(p)).map(|p| p.url.clone());
    let folder = match &root {
        Some(root) if !same_dir(&s.directory, root) => s.directory.file_name().map(|n| n.to_string_lossy().into_owned()),
        _ => None,
    };

    let cy = header.center().y;
    // A pane's header may share its right end with the panel's own buttons.
    let trailing = if holds_buttons { t.s(24.0) * 3.0 + t.s(12.0) } else { t.s(6.0) };
    let close_w = t.s(18.0);
    let close = Rect::new(header.right() - trailing - close_w, cy - close_w / 2.0, close_w, close_w);
    let limit = close.x - t.s(4.0);
    let mut x = header.x + t.s(12.0);
    let d = 6.0;
    if breathes {
        breathing_light(ui, Point::new(x + d / 2.0, cy), d, dot);
    } else {
        ui.painter.fill_ellipse(Point::new(x + d / 2.0, cy), d / 2.0, d / 2.0, dot);
    }
    x += d + t.s(6.0);
    let name_font = t.font_w(11.5, if focused { Weight::Semibold } else { Weight::Medium });
    let name_w = ui.text_width(&name, name_font).ceil().min((limit - x).max(0.0));
    ui.label(Rect::new(x, header.y, name_w + 1.0, header.h), &name, name_font, if focused { t.text } else { t.text2 });
    x += name_w + t.s(6.0);
    if let Some(folder) = folder {
        let font = t.font_w(10.5, Weight::Medium);
        let w = ui.text_width(&folder, font).ceil() + t.s(10.0);
        if x + w <= limit {
            let chip = Rect::new(x, cy - t.s(8.0), w, t.s(16.0));
            ui.round(chip, chip.h / 2.0, t.chip);
            ui.label_with(chip, &folder, font, t.text2, Align::Center, Overflow::Clip);
            x += w + t.s(6.0);
        }
    }
    if !subtitle.is_empty() && limit - x > t.s(24.0) {
        ui.label(Rect::new(x, header.y, limit - x, header.h), &subtitle, t.font(11.0), t.text3);
    }
    if r.pressed {
        app.focus_terminal_session(id);
    }
    if r.secondary {
        context_menu(app, platform, id, ui.mouse());
    }

    // Always there, so a tab can be closed without knowing the shortcut.
    close_button(app, ui, platform, close, id);
}

fn context_menu(app: &mut App, platform: &mut dyn Platform, id: SessionId, at: Point) {
    let Some(s) = app.terminals.session(id) else { return };
    let project = s.project.filter(|p| app.project(*p).is_some());
    let selected = s.selected_text();
    let clip = platform.clipboard().get().filter(|c| !c.is_empty());
    let has_selection = selected.is_some();
    let has_clip = clip.is_some();
    let several = app.terminals.has_siblings(id);
    let tab = app.terminals.tab_of(id).map(|t| t.id);
    let (right_keys, down_keys) = (app.shortcut_label("term.splitRight"), app.shortcut_label("term.splitDown"));
    let mut items = vec![
        MenuItem::new(l("Copy", "复制"), move |app: &mut App| {
            if let Some(text) = selected {
                app.requests.push(PlatformRequest::Copy(text));
            }
        })
        .shortcut("Ctrl+Shift+C")
        .disabled(!has_selection),
        MenuItem::new(l("Paste", "粘贴"), move |app: &mut App| {
            if let (Some(text), Some(s)) = (clip, app.terminals.session(id)) {
                s.paste(&text);
            }
            app.focus_terminal_session(id);
        })
        .shortcut("Ctrl+Shift+V")
        .disabled(!has_clip),
        MenuItem::separator(),
        MenuItem::new(l("Split Right", "向右分屏"), move |app: &mut App| {
            app.focus_terminal_session(id);
            app.split_terminal(PaneAxis::Row);
        })
        .shortcut(right_keys),
        MenuItem::new(l("Split Down", "向下分屏"), move |app: &mut App| {
            app.focus_terminal_session(id);
            app.split_terminal(PaneAxis::Column);
        })
        .shortcut(down_keys),
        MenuItem::new(l("New Terminal Tab", "新建终端标签"), move |app: &mut App| match project {
            Some(p) => {
                app.open_terminal(p, None);
            }
            None => {
                app.open_terminal_home();
            }
        })
        .shortcut("Ctrl+Shift+T"),
        MenuItem::new(l("Clear", "清屏"), move |app: &mut App| {
            app.focus_terminal_session(id);
            if let Some(s) = app.terminals.session(id) {
                s.clear();
            }
        }),
        MenuItem::separator(),
    ];
    let close = MenuItem::new(l("Close Terminal Tab", "关闭终端标签"), move |app: &mut App| {
        if let Some(tab) = tab {
            app.close_terminal_tab(tab);
        }
    });
    if several {
        items.push(MenuItem::new(l("Close This Pane", "关闭这个分屏"), move |app: &mut App| app.close_terminal_session(id)).shortcut("Ctrl+Shift+W"));
        items.push(close);
    } else {
        items.push(close.shortcut("Ctrl+Shift+W"));
    }
    app.open_menu(at, items);
}

/// What one row of the screen draws, gathered under the lock and drawn after it is let go.
#[derive(Default)]
struct Row {
    /// Background runs: first column, columns, colour.
    backgrounds: Vec<(usize, usize, u32)>,
    /// Selected runs: first column, columns.
    selected: Vec<(usize, usize)>,
    texts: Vec<Run>,
    /// Underlines and strikeouts: first column, columns, colour, strikeout.
    lines: Vec<(usize, usize, u32, bool)>,
    /// Links a program marked (OSC 8): first column, columns, where it goes.
    links: Vec<(usize, usize, String)>,
}

struct Run {
    column: usize,
    text: String,
    bold: bool,
    italic: bool,
    colors: Vec<ColorRun>,
    /// One character drawn on its own (wide, or not ASCII): no more is added to it.
    single: bool,
}

struct Screen {
    rows: Vec<Row>,
    cursor: Option<(usize, usize, CursorShape, bool)>,
    /// Where typing goes, column and row: the cursor's cell, also while the program hides the cursor (coding agents
    /// draw one of their own); scrolled out of sight, the row nearest to it.
    typing: (usize, usize),
    /// The character under the cursor, to draw over a block cursor.
    cursor_char: Option<(String, bool, bool)>,
    display_offset: usize,
    history: usize,
    mode: TermMode,
    /// Each row's characters, one a cell ('\0' for a wide character's second), and whether it runs on into the
    /// next: where web addresses are looked for (#106).
    text: Vec<(Vec<char>, bool)>,
}

impl Screen {
    /// The link at a cell: one a program marked, else a web address written out (#106).
    fn link_at(&self, col: usize, row: usize) -> Option<crate::terminal_links::Link> {
        let marked = self.rows.get(row)?.links.iter().find(|(c, w, _)| (*c..c + w).contains(&col));
        if let Some((c, w, url)) = marked {
            return Some(crate::terminal_links::Link { url: url.clone(), spans: vec![(row, *c, *w)] });
        }
        crate::terminal_links::url_at(&self.text, row, col)
    }
}

fn read_screen(term: &crate::terminal::Session, palette: &Palette, columns: usize, lines: usize) -> Screen {
    let term = term.term.lock();
    let content = term.renderable_content();
    let display_offset = content.display_offset;
    let mut rows: Vec<Row> = (0..lines).map(|_| Row::default()).collect();
    let mut text: Vec<(Vec<char>, bool)> = (0..lines).map(|_| (vec![' '; columns], false)).collect();
    let cursor_point = content.cursor.point;
    let cursor_row = cursor_point.line.0 + display_offset as i32;
    let cursor = (content.cursor.shape != CursorShape::Hidden && cursor_row >= 0 && (cursor_row as usize) < lines)
        .then(|| {
            let wide = term.grid()[cursor_point].flags.contains(Flags::WIDE_CHAR);
            (cursor_point.column.0, cursor_row as usize, content.cursor.shape, wide)
        });
    let typing = (cursor_point.column.0.min(columns.saturating_sub(1)), cursor_row.clamp(0, lines.saturating_sub(1) as i32) as usize);
    let mut cursor_char = None;
    let selection = content.selection;
    for cell in content.display_iter {
        let row = cell.point.line.0 + display_offset as i32;
        if row < 0 || row as usize >= lines || cell.point.column.0 >= columns {
            continue;
        }
        let flags = cell.flags;
        let col = cell.point.column.0;
        let (chars, wraps) = &mut text[row as usize];
        chars[col] = if flags.intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER) {
            '\0'
        } else if cell.c == '\0' {
            ' '
        } else {
            cell.c
        };
        if col + 1 == columns && flags.contains(Flags::WRAPLINE) {
            *wraps = true;
        }
        if flags.intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER) {
            continue;
        }
        let r = &mut rows[row as usize];
        let width = if flags.contains(Flags::WIDE_CHAR) { 2 } else { 1 };
        if let Some(link) = cell.hyperlink() {
            match r.links.last_mut() {
                Some((c, w, url)) if *c + *w == col && url == link.uri() => *w += width,
                _ => r.links.push((col, width, link.uri().to_string())),
            }
        }
        let mut fg = palette.resolve(cell.fg, content.colors);
        let mut bg = palette.resolve(cell.bg, content.colors);
        if flags.contains(Flags::INVERSE) {
            std::mem::swap(&mut fg, &mut bg);
        }
        if flags.contains(Flags::DIM) {
            fg = mix(fg, bg, 0.35);
        }
        if bg != palette.background {
            match r.backgrounds.last_mut() {
                Some((c, w, color)) if *color == bg && *c + *w == col => *w += width,
                _ => r.backgrounds.push((col, width, bg)),
            }
        }
        if selection.is_some_and(|s| s.contains(cell.point)) {
            match r.selected.last_mut() {
                Some((c, w)) if *c + *w == col => *w += width,
                _ => r.selected.push((col, width)),
            }
        }
        let underline = flags.intersects(Flags::ALL_UNDERLINES);
        let strike = flags.contains(Flags::STRIKEOUT);
        for (on, is_strike) in [(underline, false), (strike, true)] {
            if on {
                let color = cell.underline_color().filter(|_| !is_strike).map(|c| palette.resolve(c, content.colors)).unwrap_or(fg);
                match r.lines.iter_mut().rev().find(|l| l.3 == is_strike) {
                    Some((c, w, lc, _)) if *lc == color && *c + *w == col => *w += width,
                    _ => r.lines.push((col, width, color, is_strike)),
                }
            }
        }
        let bold = flags.contains(Flags::BOLD);
        let italic = flags.contains(Flags::ITALIC);
        let c = cell.c;
        if cursor.is_some_and(|(cc, cr, ..)| cc == col && cr == row as usize) {
            let mut text = String::from(if flags.contains(Flags::HIDDEN) { ' ' } else { c });
            if let Some(extra) = cell.zerowidth() {
                text.extend(extra);
            }
            cursor_char = Some((text, bold, italic));
        }
        if c == ' ' || c == '\0' || flags.contains(Flags::HIDDEN) {
            continue;
        }
        let color = Color::hex(fg);
        let ascii = c.is_ascii_graphic() && width == 1 && cell.zerowidth().is_none();
        let joins = r.texts.last().is_some_and(|run| {
            !run.single && ascii && run.bold == bold && run.italic == italic && run.column + run.text.len() <= col
        });
        if joins {
            let run = r.texts.last_mut().unwrap();
            // Spaces skipped since the run's end keep the columns.
            let gap = col - (run.column + run.text.len());
            run.text.extend(std::iter::repeat_n(' ', gap));
            let start = run.text.len() as u32;
            run.text.push(c);
            match run.colors.last_mut() {
                Some(last) if last.color == color && last.range.end == start => last.range.end = start + 1,
                _ => run.colors.push(ColorRun { range: start..start + 1, color }),
            }
        } else {
            let mut text = String::from(c);
            if let Some(extra) = cell.zerowidth() {
                text.extend(extra);
            }
            let len = text.len() as u32;
            r.texts.push(Run { column: col, text, bold, italic, colors: vec![ColorRun { range: 0..len, color }], single: !ascii });
        }
    }
    Screen { rows, cursor, typing, cursor_char, display_offset, history: term.grid().history_size(), mode: *term.mode(), text }
}

fn pane_body(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, body: Rect, id: SessionId, focused: bool) {
    let t = ui.theme;
    let tid = ids::terminal(id);
    let scroll_id = Id::new("terminal-scrollbar").with(id);
    let palette = &t.terminal;
    ui.fill(body, Color::hex(palette.background));
    let inner = body.inset_by(10.0, 4.0, 4.0, 4.0);
    let font = Font::terminal(app.settings.terminal_font_size);
    let cell = cell_size(ui, font);
    let columns = ((inner.w / cell.w).floor() as usize).max(2);
    let lines = ((inner.h / cell.h).floor() as usize).max(1);
    app.terminals.pane_rects.push((id, body));
    // While the panel grows or shrinks, the program keeps its size and is told the new one once, at the end.
    let moving = app.terminals.motion.is_some();
    if !moving {
        let Some(s) = app.terminals.session_mut(id) else { return };
        if !s.is_started && !s.has_ended {
            if inner.w > 80.0 && inner.h > 40.0 {
                s.start(columns, lines, (cell.w, cell.h));
            }
        } else if !s.has_ended {
            s.resize(columns, lines, (cell.w, cell.h));
        }
    }

    let r = ui.interact(tid, body);
    let Some(s) = app.terminals.session(id) else { return };
    let (columns, lines) = s.grid;
    let screen = read_screen(s, palette, columns, lines);
    let mouse_mode = screen.mode.intersects(MOUSE_MODES);
    let to_cell = |p: Point| -> (usize, usize, Side) {
        let fx = ((p.x - inner.x) / cell.w).max(0.0);
        let col = (fx as usize).min(columns - 1);
        let side = if fx >= columns as f32 || fx.fract() > 0.5 { Side::Right } else { Side::Left };
        let row = ((p.y - inner.y) / cell.h).floor().clamp(0.0, (lines - 1) as f32) as usize;
        (col, row, side)
    };
    let grid_point = |col: usize, row: usize| GridPoint::new(Line(row as i32 - screen.display_offset as i32), Column(col));
    // With Ctrl held, the link under the pointer is underlined, and a click opens it (#106).
    let link = if r.hovered && ui.held_mods().ctrl && !r.dragging {
        let (col, row, _) = to_cell(ui.mouse());
        screen.link_at(col, row)
    } else {
        None
    };

    // Drawing.
    ui.painter.push_clip(body);
    let x_of = |col: usize| inner.x + col as f32 * cell.w;
    let y_of = |row: usize| inner.y + row as f32 * cell.h;
    let selection = Color::hexa(palette.selection.0, palette.selection.1);
    for (row, data) in screen.rows.iter().enumerate() {
        let y = y_of(row);
        for &(col, w, color) in &data.backgrounds {
            ui.fill(Rect::new(x_of(col), y, w as f32 * cell.w, cell.h), Color::hex(color));
        }
        for &(col, w) in &data.selected {
            ui.fill(Rect::new(x_of(col), y, w as f32 * cell.w, cell.h), selection);
        }
    }
    let foreground = Color::hex(palette.foreground);
    let run_font = |bold: bool, italic: bool| {
        let f = if bold { font.weight(Weight::Bold) } else { font };
        if italic {
            f.italic()
        } else {
            f
        }
    };
    for (row, data) in screen.rows.iter().enumerate() {
        let y = y_of(row);
        for (i, run) in data.texts.iter().enumerate() {
            let request = |font: Font| TextRequest {
                text: run.text.as_str().into(),
                style: TextStyle::new(font),
                runs: run.colors.clone(),
                bold_ranges: Vec::new(),
            };
            let font = run_font(run.bold, run.italic);
            let mut layout = ui.layout(request(font));
            // An icon wider than its cell is made small enough for it, or for two when a blank follows, as kitty
            // does, so it covers no text (#117).
            if run.single && run.text.chars().next().is_some_and(is_icon) {
                let blank_after = data.texts.get(i + 1).is_none_or(|next| next.column > run.column + 1);
                let room = cell.w * if blank_after { 2.0 } else { 1.0 };
                if let Some(size) = fitted_icon_size(font.size, layout.size().w, room) {
                    layout = ui.layout(request(font.size(size)));
                }
            }
            let h = layout.size().h;
            ui.painter.text(layout.as_ref(), Point::new(x_of(run.column), y + ((cell.h - h) / 2.0).round()), foreground);
        }
        for &(col, w, color, strike) in &data.lines {
            let ly = if strike { y + (cell.h / 2.0).round() } else { y + cell.h - 2.0 };
            ui.fill(Rect::new(x_of(col), ly, w as f32 * cell.w, 1.0), Color::hex(color));
        }
    }

    if let Some(link) = &link {
        for &(row, col, w) in &link.spans {
            ui.fill(Rect::new(x_of(col), y_of(row) + cell.h - 2.0, w as f32 * cell.w, 1.0), foreground);
        }
    }

    // The input method is told where typing goes whether or not the program shows its cursor: with no place given it
    // is switched off, and nothing could be composed in a program that hides it.
    let typing = Rect::new(x_of(screen.typing.0), y_of(screen.typing.1), cell.w, cell.h);
    if focused {
        ui.st.ime_area = Some(typing);
    }

    // The cursor: solid where typing goes, hollow when the keyboard is elsewhere.
    let active = focused && app.window_active;
    let preedit = s.preedit.clone();
    if let Some((col, row, shape, wide)) = screen.cursor {
        let w = if wide { cell.w * 2.0 } else { cell.w };
        let c = Rect::new(x_of(col), y_of(row), w, cell.h);
        let color = Color::hex(palette.cursor);
        if !active {
            ui.painter.stroke_rect(c.inset(0.5), 1.0, color);
        } else if preedit.is_empty() {
            match shape {
                CursorShape::Beam => ui.fill(Rect::new(c.x, c.y, 2.0, c.h), color),
                CursorShape::Underline => ui.fill(Rect::new(c.x, c.bottom() - 2.0, c.w, 2.0), color),
                CursorShape::HollowBlock => ui.painter.stroke_rect(c.inset(0.5), 1.0, color),
                _ => {
                    ui.fill(c, color);
                    if let Some((text, bold, italic)) = &screen.cursor_char {
                        let layout = ui.text_layout(text, TextStyle::new(run_font(*bold, *italic)));
                        let h = layout.size().h;
                        ui.painter.text(layout.as_ref(), Point::new(c.x, c.y + ((cell.h - h) / 2.0).round()), Color::hex(palette.background));
                    }
                }
            }
        }
    }
    // An input method's composition, over the line at the cursor; what would run past the right edge starts further left.
    if !preedit.is_empty() && focused {
        let layout = ui.text_layout(&preedit, TextStyle::new(font));
        let size = layout.size();
        let w = size.w.max(cell.w);
        let p = Rect::new(typing.x.min(inner.right() - w).max(inner.x), typing.y, w, cell.h);
        ui.fill(p, Color::hex(palette.background));
        ui.painter.text(layout.as_ref(), Point::new(p.x, p.y + ((cell.h - size.h) / 2.0).round()), foreground);
        ui.fill(Rect::new(p.x, p.bottom() - 1.0, p.w, 1.0), foreground);
    }
    ui.painter.pop_clip();

    // The scrollbar: over the right edge while the mouse is on the terminal, when there is history.
    let total = screen.history + lines;
    let track = Rect::new(body.right() - t.s(9.0), inner.y, t.s(7.0), inner.h);
    let thumb_h = (track.h * lines as f32 / total as f32).max(t.s(24.0)).min(track.h);
    let top_line = screen.history - screen.display_offset.min(screen.history);
    let thumb_y = if screen.history > 0 { track.y + (track.h - thumb_h) * top_line as f32 / screen.history as f32 } else { track.y };
    let thumb = Rect::new(track.x, thumb_y, track.w, thumb_h);
    let grab = s.scrollbar_grab;
    let mut new_grab = grab;
    // Prominent (Settings → Scroll bars): always there, wide and strong.
    if screen.history > 0 && (t.strong_scrollbars || r.hovered || ui.is_hovered(scroll_id) || grab.is_some()) {
        let sr = ui.interact(scroll_id, track);
        let strong = sr.hovered || sr.dragging;
        if t.strong_scrollbars {
            ui.round(thumb, t.s(2.0), t.text3.alpha(if strong { 0.75 } else { 0.55 }));
        } else {
            ui.round(thumb.inset_xy(if strong { 0.0 } else { 1.0 }, 0.0), t.s(3.5), t.text3.alpha(if strong { 0.55 } else { 0.35 }));
        }
        if sr.pressed {
            let m = ui.mouse().y;
            new_grab = Some(if thumb.contains(ui.mouse()) { m - thumb.y } else { thumb_h / 2.0 });
        }
        if sr.dragging {
            if let Some(g) = new_grab {
                let span = (track.h - thumb_h).max(1.0);
                let top = ((ui.mouse().y - g - track.y) / span).clamp(0.0, 1.0) * screen.history as f32;
                let offset = screen.history as i32 - top.round() as i32;
                let delta = offset - screen.display_offset as i32;
                if delta != 0 {
                    s.scroll(delta);
                }
            }
        } else {
            new_grab = None;
        }
    } else {
        new_grab = None;
    }

    // Mouse on the screen.
    if r.hovered && link.is_some() {
        ui.set_cursor(CursorIcon::Hand);
    } else if r.hovered && !(mouse_mode && !ui.mods().shift) {
        ui.set_cursor(CursorIcon::Text);
    }
    let mods = ui.mods();
    let report = mouse_mode && !mods.shift;
    if (r.pressed || r.secondary || r.middle) && !focused {
        app.focus_terminal_session(id);
        ui.focus(tid);
    }
    // The link opens in the browser; the click goes no further, to a selection or the program.
    let opens_link = r.pressed && link.is_some();
    if let (true, Some(link)) = (opens_link, &link) {
        app.requests.push(PlatformRequest::OpenUrl(link.url.clone()));
    }
    let Some(s) = app.terminals.session_mut(id) else { return };
    s.scrollbar_grab = new_grab;
    if opens_link {
        s.link_pressed = true;
    } else if r.pressed {
        let (col, row, side) = to_cell(ui.mouse());
        if report {
            if let Some(bytes) = mouse_report(screen.mode, Some(MouseButton::Left), None, true, false, col, row, mods) {
                s.write(bytes);
            }
            s.mouse_cell = Some((col, row));
        } else {
            let point = grid_point(col, row);
            let mut term = s.term.lock();
            if mods.shift && term.selection.is_some() {
                if let Some(sel) = term.selection.as_mut() {
                    sel.update(point, side);
                }
            } else {
                let kind = if r.triple_clicked {
                    SelectionType::Lines
                } else if r.double_clicked {
                    SelectionType::Semantic
                } else {
                    SelectionType::Simple
                };
                term.selection = Some(Selection::new(kind, point, side));
            }
            drop(term);
            s.selecting = true;
        }
    } else if r.dragging && !s.link_pressed {
        let m = ui.mouse();
        let (col, row, side) = to_cell(m);
        if s.selecting {
            // Past the top or bottom edge, the history scrolls under the drag.
            if m.y < inner.y {
                s.scroll(1);
                ui.repaint_after(Duration::from_millis(50));
            } else if m.y > inner.bottom() {
                s.scroll(-1);
                ui.repaint_after(Duration::from_millis(50));
            }
            let offset = s.term.lock().grid().display_offset();
            let point = GridPoint::new(Line(row as i32 - offset as i32), Column(col));
            if let Some(sel) = s.term.lock().selection.as_mut() {
                sel.update(point, side);
            }
        } else if report && screen.mode.intersects(TermMode::MOUSE_DRAG | TermMode::MOUSE_MOTION) && s.mouse_cell != Some((col, row)) {
            if let Some(bytes) = mouse_report(screen.mode, Some(MouseButton::Left), None, true, true, col, row, mods) {
                s.write(bytes);
            }
            s.mouse_cell = Some((col, row));
        }
    } else if r.hovered && report && screen.mode.contains(TermMode::MOUSE_MOTION) && matches!(ui.event, Some(Event::MouseMove(_))) {
        let (col, row, _) = to_cell(ui.mouse());
        if s.mouse_cell != Some((col, row)) {
            if let Some(bytes) = mouse_report(screen.mode, None, None, true, true, col, row, mods) {
                s.write(bytes);
            }
            s.mouse_cell = Some((col, row));
        }
    }
    if let Some(Event::MouseUp { button: MouseButton::Left, pos, mods }) = ui.event.clone() {
        if s.link_pressed {
            s.link_pressed = false;
        } else if s.selecting {
            s.selecting = false;
            let mut term = s.term.lock();
            if term.selection.as_ref().is_some_and(|sel| sel.is_empty()) {
                term.selection = None;
            }
        } else if (r.clicked || ui.st.is_active(tid)) && report {
            let (col, row, _) = to_cell(pos);
            if let Some(bytes) = mouse_report(screen.mode, Some(MouseButton::Left), None, false, false, col, row, mods) {
                s.write(bytes);
            }
        }
    }
    if r.middle && report {
        let (col, row, _) = to_cell(ui.mouse());
        for pressed in [true, false] {
            if let Some(bytes) = mouse_report(screen.mode, Some(MouseButton::Middle), None, pressed, false, col, row, mods) {
                s.write(bytes);
            }
        }
    }

    // The wheel: to the program when it asked for the mouse, as arrow keys in a full-screen program, else through
    // the history.
    if let Some(delta) = ui.scroll_target(Id::new("terminal-wheel").with(id), body) {
        s.wheel_rest += delta.y / cell.h;
        let steps = s.wheel_rest.trunc() as i32;
        s.wheel_rest -= steps as f32;
        if steps != 0 {
            let wheel_mods = ui.mods();
            if mouse_mode && !wheel_mods.shift {
                let (col, row, _) = to_cell(ui.mouse());
                for _ in 0..steps.unsigned_abs().min(10) {
                    if let Some(bytes) = mouse_report(screen.mode, None, Some(steps < 0), true, false, col, row, wheel_mods) {
                        s.write(bytes);
                    }
                }
            } else if screen.mode.contains(TermMode::ALT_SCREEN | TermMode::ALTERNATE_SCROLL) && !wheel_mods.shift {
                let key = if steps < 0 { Key::Up } else { Key::Down };
                if let Some(bytes) = key_bytes(key, Modifiers::NONE, screen.mode) {
                    s.write(bytes.repeat(steps.unsigned_abs().min(20) as usize));
                }
            } else {
                s.scroll(-steps);
            }
        }
    }

    if r.secondary {
        context_menu(app, platform, id, ui.mouse());
    }

    // The keyboard.
    if !ui.has_focus(tid) {
        return;
    }
    ui.mark_text_input(tid);
    let Some(event) = ui.event.clone() else { return };
    if ui.is_consumed() {
        return;
    }
    let Some(s) = app.terminals.session_mut(id) else { return };
    const CTRL: Modifiers = Modifiers::CTRL;
    const SHIFT: Modifiers = Modifiers::SHIFT;
    const CTRL_SHIFT: Modifiers = Modifiers { ctrl: true, shift: true, alt: false };
    match event {
        Event::Key { key, mods, .. } => {
            let selected = || s.selected_text();
            match (key, mods) {
                // Ctrl+C copies what is selected; with nothing selected it interrupts the program.
                (Key::Char('c'), CTRL) if s.term.lock().selection.is_some() => {
                    if let Some(text) = selected() {
                        app.requests.push(PlatformRequest::Copy(text));
                    }
                    s.term.lock().selection = None;
                }
                (Key::Char('c'), CTRL_SHIFT) | (Key::Insert, CTRL) => {
                    if let Some(text) = selected() {
                        app.requests.push(PlatformRequest::Copy(text));
                    }
                }
                (Key::Char('v'), CTRL) | (Key::Char('v'), CTRL_SHIFT) | (Key::Insert, SHIFT) => {
                    if let Some(text) = platform.clipboard().get() {
                        s.paste(&text);
                    }
                }
                (Key::PageUp, SHIFT) => s.term.lock().scroll_display(Scroll::PageUp),
                (Key::PageDown, SHIFT) => s.term.lock().scroll_display(Scroll::PageDown),
                (Key::Home, SHIFT) if !screen.mode.contains(TermMode::ALT_SCREEN) => s.term.lock().scroll_display(Scroll::Top),
                (Key::End, SHIFT) if !screen.mode.contains(TermMode::ALT_SCREEN) => s.term.lock().scroll_display(Scroll::Bottom),
                _ => match key_bytes(key, mods, screen.mode) {
                    Some(bytes) => s.write_input(bytes),
                    None => return,
                },
            }
            ui.consume();
        }
        Event::Text(text) => {
            s.preedit.clear();
            s.write_input(text.into_bytes());
            ui.consume();
        }
        Event::Preedit { text, .. } => {
            // Typing goes to the cursor's line, which shows again as it does for any key.
            if !text.is_empty() && screen.display_offset != 0 {
                s.term.lock().scroll_display(Scroll::Bottom);
            }
            s.preedit = text;
            ui.consume();
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BODY: Rect = Rect { x: 100.0, y: 50.0, w: 600.0, h: 300.0 };

    /// One terminal with the keyboard, drawn alone. Its program is this test.
    struct Pane {
        app: App,
        id: SessionId,
        state: crate::ui::UiState,
        _dir: tempfile::TempDir,
    }

    impl Pane {
        fn new() -> Pane {
            let dir = tempfile::tempdir().unwrap();
            let mut app = App::new(crate::app::settings::Settings::load(&dir.path().join("settings.ini")));
            app.projects = vec![crate::app::project::Project::new(1, dir.path().to_path_buf())];
            app.selected = Some(1);
            app.open_terminal_with(1, None, false);
            let id = app.shown_terminal().unwrap();
            app.terminals.session_mut(id).unwrap().is_started = true;
            let mut state = crate::ui::UiState::default();
            state.focus = Some(ids::terminal(id));
            Pane { app, id, state, _dir: dir }
        }

        fn session(&self) -> &crate::terminal::Session {
            self.app.terminals.session(self.id).unwrap()
        }

        /// One frame with `event`; where the input method is told that typing goes.
        fn frame(&mut self, event: Option<Event>) -> Option<Rect> {
            let theme = crate::theme::Theme::new(crate::theme_file::builtin("default").unwrap(), false, 13.0, 13.0);
            let mut painter = crate::markdown::export::NoPainter;
            let backend = crate::markdown::layout::tests::FakeBackend;
            let mut ui = Ui::begin(&mut self.state, &mut painter, &backend, &theme, event, crate::geom::Size::new(800.0, 400.0));
            pane_body(&mut self.app, &mut ui, &mut crate::platform::desk::Desk::default(), BODY, self.id, true);
            ui.finish();
            self.state.ime_area
        }

        fn row(&mut self) -> f32 {
            let area = self.frame(None).unwrap();
            ((area.y - BODY.y) / area.h).floor()
        }
    }

    /// A narrow column under the window's own buttons, as in a single row: what does not fit is left out, and nothing
    /// lies over the part beside it.
    #[test]
    fn a_narrow_headers_buttons_stay_inside_it() {
        let mut pane = Pane::new();
        pane.app.settings.layout = crate::layout::Preset::Horizontal;
        pane.app.settings.terminal_visible = true;
        pane.app.caption_width = 138.0;
        assert!(pane.app.is_top_right(crate::layout::Region::Terminal));
        for (width, shown) in [(140.0, 0), (180.0, 1), (200.0, 2), (230.0, 3), (400.0, 3)] {
            let header = Rect::new(300.0, 0.0, width, 38.0);
            let theme = crate::theme::Theme::new(crate::theme_file::builtin("default").unwrap(), false, 13.0, 13.0);
            let mut painter = crate::markdown::export::NoPainter;
            let backend = crate::markdown::layout::tests::FakeBackend;
            let mut ui = Ui::begin(&mut pane.state, &mut painter, &backend, &theme, None, crate::geom::Size::new(800.0, 400.0));
            panel_header(&mut pane.app, &mut ui, &mut crate::platform::desk::Desk::default(), header, true, false);
            ui.finish();
            let buttons = ["terminal-new", "terminal-maximize", "terminal-hide"].map(Id::new);
            let at: Vec<(f32, Id)> = (0..800).filter_map(|x| Some((x as f32, pane.state.hit_at(Point::new(x as f32, 19.0))?))).collect();
            let found = buttons.iter().filter(|id| at.iter().any(|(_, hit)| hit == *id)).count();
            assert_eq!(found, shown, "{width}");
            assert!(at.iter().all(|(x, id)| !buttons.contains(id) || (header.x..header.right() - 138.0).contains(x)), "{width}");
        }
    }

    /// Coding agents hide the cursor and draw one of their own: Chinese can be typed there all the same (PR #226).
    #[test]
    fn an_input_method_works_where_a_program_hides_the_cursor() {
        let mut pane = Pane::new();
        pane.frame(None);
        pane.session().feed(b"first\r\n> ");
        let shown = pane.frame(None).expect("a place for what is composed");
        pane.session().feed(b"\x1b[?25l");
        assert_eq!(pane.frame(None), Some(shown), "the same place with the cursor hidden");
        pane.session().feed(b"ab");
        let further = pane.frame(None).unwrap();
        assert_eq!((further.x, further.y), (shown.x + 2.0 * shown.w, shown.y));
        // What is composed is kept until it is typed or dropped.
        pane.frame(Some(Event::Preedit { text: "ni".into(), caret: Some(2) }));
        assert_eq!(pane.session().preedit, "ni");
        pane.frame(Some(Event::Preedit { text: String::new(), caret: None }));
        assert_eq!(pane.session().preedit, "");
    }

    /// Scrolled up, the input method stays on, and composing goes back to the cursor's line.
    #[test]
    fn composing_goes_back_to_the_cursors_line() {
        let mut pane = Pane::new();
        pane.frame(None);
        let lines = pane.session().grid.1;
        let text: String = (0..lines * 3).map(|n| format!("line {n}\r\n")).collect();
        pane.session().feed(text.as_bytes());
        let offset = |pane: &Pane| pane.session().term.lock().grid().display_offset();
        assert_eq!(pane.row(), lines as f32 - 1.0);
        pane.session().scroll(lines as i32);
        assert_eq!(offset(&pane), lines);
        assert_eq!(pane.row(), lines as f32 - 1.0, "the row nearest to the cursor's");
        pane.frame(Some(Event::Preedit { text: String::new(), caret: None }));
        assert_eq!(offset(&pane), lines, "nothing is composed");
        pane.frame(Some(Event::Preedit { text: "n".into(), caret: Some(1) }));
        assert_eq!(offset(&pane), 0);
    }
}
