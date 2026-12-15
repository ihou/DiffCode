//! Small widgets every view uses: buttons, icon buttons, checkboxes, badges, scrollbars, splitters, tooltips.

use crate::geom::{Color, Point, Rect, Size};
use crate::icons::Icon;
use crate::input::Event;
use crate::paint::{CursorIcon, Font, Overflow, Placement, TextStyle, Weight};
use crate::ui::{layer, Align, Id, Response, Ui};

impl Ui<'_> {
    pub fn icon(&mut self, icon: Icon, rect: Rect, color: Color) {
        let path = icon.path();
        let scale = rect.w.min(rect.h) / 20.0;
        let offset = Point::new(rect.x + (rect.w - 20.0 * scale) / 2.0, rect.y + (rect.h - 20.0 * scale) / 2.0);
        self.painter.fill_path(path, Placement { offset, scale }, color);
    }

    pub fn hline(&mut self, x: f32, y: f32, w: f32, color: Color) {
        let px = 1.0 / self.painter.scale();
        self.painter.fill_rect(Rect::new(x, y, w, px.max(1.0 / 1.5)), color);
    }

    pub fn vline(&mut self, x: f32, y: f32, h: f32, color: Color) {
        let px = 1.0 / self.painter.scale();
        self.painter.fill_rect(Rect::new(x, y, px.max(1.0 / 1.5), h), color);
    }

    pub fn fill(&mut self, rect: Rect, color: Color) {
        self.painter.fill_rect(rect, color);
    }

    pub fn round(&mut self, rect: Rect, radius: f32, color: Color) {
        self.painter.fill_round_rect(rect, radius, color);
    }
}

/// A square button with an icon; `on` draws it pressed in (a toggle that is on).
pub fn icon_button(ui: &mut Ui, id: Id, rect: Rect, icon: Icon, tip: &str, enabled: bool, on: bool) -> Response {
    let mut r = ui.interact(id, rect);
    let t = ui.theme;
    let radius = t.s(5.0);
    if on {
        ui.round(rect, radius, t.accent.alpha(if t.dark { 0.28 } else { 0.16 }));
    } else if enabled && (r.dragging || r.hovered) {
        ui.round(rect, radius, if r.dragging { t.pressed } else { t.hover });
    }
    let color = if !enabled {
        t.text3.alpha(0.6)
    } else if on {
        t.accent
    } else {
        t.text2
    };
    let size = t.s(16.0);
    ui.icon(icon, rect.centered(Size::new(size, size)), color);
    if enabled && r.hovered {
        ui.set_cursor(CursorIcon::Arrow);
    }
    ui.tooltip(&r, tip);
    if !enabled {
        r.clicked = false;
        r.pressed = false;
    }
    r
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ButtonKind {
    /// Filled with the accent colour: the action a dialog is for.
    Primary,
    /// Outlined: the other choices.
    Secondary,
    /// Red: an action that throws something away.
    Danger,
    /// Text only.
    Plain,
}

/// Width a text button needs for its label.
pub fn button_width(ui: &mut Ui, label: &str) -> f32 {
    let font = ui.theme.font_w(12.5, Weight::Medium);
    ui.text_width(label, font) + ui.theme.s(24.0)
}

pub fn button(ui: &mut Ui, id: Id, rect: Rect, label: &str, kind: ButtonKind, enabled: bool) -> Response {
    let mut r = ui.interact(id, rect);
    let t = ui.theme;
    let radius = t.s(5.0);
    let font = t.font_w(12.5, Weight::Medium);
    let (fill, text, border) = match kind {
        ButtonKind::Primary => (t.accent, t.on_accent, None),
        ButtonKind::Danger => (Color::hex(if t.dark { 0xC94F4F } else { 0xD13B3B }), Color::WHITE, None),
        ButtonKind::Secondary => (t.elevated, t.text, Some(t.hairline.lerp(t.text3, 0.35))),
        ButtonKind::Plain => (Color::TRANSPARENT, t.accent, None),
    };
    let fill = if !enabled {
        fill.alpha(0.5)
    } else if r.dragging {
        t.pressed.over(fill)
    } else if r.hovered {
        t.hover.over(fill)
    } else {
        fill
    };
    if fill.a > 0.0 {
        ui.round(rect, radius, fill);
    }
    if let Some(b) = border {
        ui.painter.stroke_round_rect(rect.inset(0.5), radius, 1.0, b);
    }
    let color = if enabled { text } else { text.alpha(0.6) };
    ui.label_with(rect.inset_xy(t.s(6.0), 0.0), label, font, color, Align::Center, Overflow::Ellipsis);
    if !enabled {
        r.clicked = false;
        r.pressed = false;
    }
    r
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Check {
    Off,
    On,
    /// Some of what it stands for is ticked.
    Mixed,
}

/// Draws a checkbox in `rect` (its box is centred) and reports clicks on the whole rect.
pub fn checkbox(ui: &mut Ui, id: Id, rect: Rect, state: Check, enabled: bool) -> Response {
    let r = ui.interact(id, rect);
    draw_checkbox(ui, rect, state, enabled, r.hovered);
    r
}

pub fn draw_checkbox(ui: &mut Ui, rect: Rect, state: Check, enabled: bool, hovered: bool) {
    let t = ui.theme;
    let size = t.s(14.0);
    let b = rect.centered(Size::new(size, size)).snapped(ui.painter.scale());
    let radius = t.s(3.0);
    let alpha = if enabled { 1.0 } else { 0.5 };
    match state {
        Check::Off => {
            ui.round(b, radius, if t.dark { t.panel } else { t.window }.alpha(alpha));
            let border = if hovered { t.accent } else { t.text3 };
            ui.painter.stroke_round_rect(b.inset(0.5), radius, 1.0, border.alpha(alpha));
        }
        Check::On | Check::Mixed => {
            ui.round(b, radius, t.accent.alpha(alpha));
            if state == Check::On {
                ui.icon(Icon::Checkmark, b.inset(t.s(1.0)), t.on_accent.alpha(alpha));
            } else {
                let bar = Rect::new(b.x + size * 0.25, b.center().y - t.s(1.0), size * 0.5, t.s(2.0).max(1.5));
                ui.round(bar, 1.0, t.on_accent.alpha(alpha));
            }
        }
    }
}

/// A small rounded count, as next to a project or a tab.
pub fn badge(ui: &mut Ui, right: f32, center_y: f32, text: &str, fill: Color, color: Color) -> Rect {
    let t = ui.theme;
    let font = t.font_w(11.0, Weight::Semibold);
    let w = ui.text_width(text, font).max(t.s(8.0)) + t.s(10.0);
    let h = t.s(17.0);
    let rect = Rect::new(right - w, center_y - h / 2.0, w, h);
    ui.round(rect, h / 2.0, fill);
    ui.label_with(rect, text, font, color, Align::Center, Overflow::Clip);
    rect
}

/// A rounded tag (a branch name on a commit, a key in a hint).
pub fn chip(ui: &mut Ui, x: f32, center_y: f32, text: &str, font: Font, fill: Color, color: Color) -> Rect {
    let t = ui.theme;
    let w = ui.text_width(text, font) + t.s(10.0);
    let h = (font.size * 1.45).round();
    let rect = Rect::new(x, center_y - h / 2.0, w, h);
    ui.round(rect, t.s(4.0), fill);
    ui.label_with(rect, text, font, color, Align::Center, Overflow::Clip);
    rect
}

// MARK: Scrolling

/// The scroll position of one area, in DIPs from the top.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Scroll {
    pub offset: f32,
    /// Where the thumb was grabbed, while it is being dragged.
    grab: Option<f32>,
}

impl Scroll {
    pub fn clamp(&mut self, content: f32, view: f32) {
        self.offset = self.offset.clamp(0.0, (content - view).max(0.0));
    }

    /// Scrolls the least distance that brings `top..top + height` into a view of `view` height.
    pub fn reveal(&mut self, top: f32, height: f32, view: f32) {
        if top < self.offset {
            self.offset = top;
        } else if top + height > self.offset + view {
            self.offset = top + height - view;
        }
    }
}

/// Handles the wheel over `rect` and draws a scrollbar when the content is taller than the view.
/// Returns whether the offset changed.
pub fn scroll_area(ui: &mut Ui, id: Id, rect: Rect, content: f32, scroll: &mut Scroll) -> bool {
    let before = scroll.offset;
    if let Some(delta) = ui.scroll_target(id, rect) {
        scroll.offset += delta.y;
    }
    scroll.clamp(content, rect.h);
    vscrollbar(ui, id.with("bar"), rect, content, scroll);
    scroll.offset != before
}

/// A thin overlay scrollbar along the right edge of `rect`.
pub fn vscrollbar(ui: &mut Ui, id: Id, rect: Rect, content: f32, scroll: &mut Scroll) {
    if content <= rect.h + 0.5 {
        return;
    }
    let t = ui.theme;
    let width = t.s(10.0);
    let track = Rect::new(rect.right() - width, rect.y, width, rect.h);
    let r = ui.interact_bar(id, track);
    let thumb_h = (rect.h * rect.h / content).max(t.s(24.0)).min(rect.h);
    let max_offset = content - rect.h;
    let travel = rect.h - thumb_h;
    let thumb_y = rect.y + if max_offset > 0.0 { scroll.offset / max_offset * travel } else { 0.0 };
    let inset = if t.strong_scrollbars { t.s(1.0) } else { t.s(2.0) };
    let thumb = Rect::new(track.x + inset, thumb_y, width - inset * 2.0, thumb_h);
    if r.pressed {
        let y = ui.mouse().y;
        if y >= thumb.y && y < thumb.bottom() {
            scroll.grab = Some(y - thumb.y);
        } else {
            // A click on the track jumps there.
            scroll.grab = Some(thumb_h / 2.0);
        }
    }
    if r.dragging {
        if let Some(grab) = scroll.grab {
            let y = ui.mouse().y - grab - rect.y;
            scroll.offset = if travel > 0.0 { (y / travel).clamp(0.0, 1.0) * max_offset } else { 0.0 };
        }
    } else {
        scroll.grab = None;
    }
    let hot = r.hovered || r.dragging;
    let ink = if t.dark { Color::WHITE } else { Color::BLACK };
    if t.strong_scrollbars {
        ui.round(thumb, t.s(2.0), ink.alpha(if hot { 0.5 } else { 0.35 }));
    } else {
        ui.round(thumb, thumb.w / 2.0, ink.alpha(if hot { 0.32 } else { 0.18 }));
    }
}

/// A horizontal scrollbar with an inset track. The visible width includes the margins outside the track.
pub fn hscrollbar(ui: &mut Ui, id: Id, track: Rect, visible: f32, content: f32, scroll: &mut Scroll) {
    let t = ui.theme;
    let limit = content - visible;
    let width = (track.w * visible / content).max(t.s(24.0));
    let travel = track.w - width;
    if limit <= 0.5 || travel <= 0.0 {
        return;
    }
    let hit = ui.interact_bar(id, track);
    let left = |offset: f32| track.x + offset / limit * travel;
    if hit.pressed {
        let start = ui.mouse().x - left(scroll.offset);
        scroll.grab = Some(if (0.0..=width).contains(&start) { start } else { width / 2.0 });
    }
    if hit.dragging {
        if let Some(grab) = scroll.grab {
            scroll.offset = ((ui.mouse().x - track.x - grab) / travel).clamp(0.0, 1.0) * limit;
        }
    } else {
        scroll.grab = None;
    }
    let active = hit.hovered || hit.dragging;
    let h = t.s(if active || t.strong_scrollbars { 7.0 } else { 5.0 });
    let thumb = Rect::new(left(scroll.offset), track.center().y - h / 2.0, width, h);
    ui.round(thumb, h / 2.0, t.text.alpha(if active { 0.55 } else if t.strong_scrollbars { 0.42 } else { 0.26 }));
}

// MARK: Splitters

/// A draggable edge between two panes. `value` is the size it controls; `sign` is +1 when dragging right/down grows
/// it. Returns true when a drag ended (time to save the setting).
#[allow(clippy::too_many_arguments)]
pub fn splitter(ui: &mut Ui, id: Id, rect: Rect, vertical_bar: bool, value: &mut f32, min: f32, max: f32, sign: f32) -> bool {
    splitter_clicks(ui, id, rect, vertical_bar, value, min, max, sign).0
}

/// `splitter`, and whether the edge was double-clicked this frame (where that puts something back).
#[allow(clippy::too_many_arguments)]
pub fn splitter_clicks(ui: &mut Ui, id: Id, rect: Rect, vertical_bar: bool, value: &mut f32, min: f32, max: f32, sign: f32) -> (bool, bool) {
    let r = ui.interact(id, rect);
    if r.double_clicked {
        return (false, true);
    }
    let cursor = if vertical_bar { CursorIcon::ResizeHorizontal } else { CursorIcon::ResizeVertical };
    if r.hovered || r.dragging {
        ui.set_cursor(cursor);
    }
    if r.pressed {
        ui.st.drag_value = Some((id, *value));
    }
    if r.dragging {
        let m = ui.mouse();
        let p = ui.press_pos();
        let start = match ui.st.drag_value {
            Some((i, v)) if i == id => v,
            _ => *value,
        };
        let d = if vertical_bar { m.x - p.x } else { m.y - p.y };
        *value = (start + sign * d).clamp(min, max.max(min)).round();
    }
    (matches!(ui.event, Some(Event::MouseUp { .. })) && ui.st.is_active(id), false)
}

// MARK: Tooltips

/// What a commit's card says (#55): its whole message, who wrote it and when, and the hash.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct CommitCard {
    pub subject: String,
    /// The message after its first paragraph; empty while it is read, or when there is none.
    pub details: String,
    pub author: String,
    pub when: String,
    pub hash: String,
    /// The author's name, for the letter in their circle (#82).
    pub name: String,
    /// The author's picture before their name, or None for the letter, when Settings shows one (#82).
    pub avatar: Option<Option<crate::paint::ImageSource>>,
}

/// Below the row at the pointer (`anchor` is the row's height at the pointer's x), or above it without room.
pub(crate) fn draw_commit_card(ui: &mut Ui, card: &CommitCard, anchor: Rect) {
    let t = ui.theme;
    ui.with_layer(layer::TOOLTIP, |ui| {
        let pad = Size::new(t.s(12.0), t.s(10.0));
        let w = t.s(420.0).min(ui.size.w - 8.0).max(t.s(160.0));
        let inner = w - pad.w * 2.0;
        let gap = t.s(6.0);
        let wrapped = |ui: &mut Ui, text: &str, font: Font| {
            let mut style = TextStyle::new(font);
            style.max_width = Some(inner);
            style.overflow = Overflow::Wrap;
            ui.text_layout(text, style)
        };
        let title = wrapped(ui, if card.subject.is_empty() { &card.hash } else { &card.subject }, t.font_w(12.5, Weight::Semibold));
        // At most 24 lines of the rest, as the Mac's card.
        let details: String = card.details.lines().take(24).collect::<Vec<_>>().join("\n");
        let details = (!details.is_empty()).then(|| wrapped(ui, &details, t.font(12.0)));
        let line = |ui: &mut Ui, text: &str, font: Font| {
            let mut style = TextStyle::new(font);
            style.max_width = Some(inner);
            style.overflow = Overflow::EllipsisMiddle;
            ui.text_layout(text, style)
        };
        let face = card.avatar.is_some().then(|| t.s(16.0));
        let author = {
            let mut style = TextStyle::new(t.font(11.0));
            style.max_width = Some(inner - face.map_or(0.0, |s| s + t.s(6.0)));
            style.overflow = Overflow::EllipsisMiddle;
            ui.text_layout(&card.author, style)
        };
        let when = line(ui, &card.when, t.font(11.0));
        let hash = line(ui, &card.hash, t.mono(10.5));
        let details_h = details.as_ref().map_or(0.0, |d| d.size().h.min(t.s(400.0)) + gap);
        let rule = t.s(3.0);
        let h = pad.h * 2.0 + title.size().h + details_h + gap + rule + author.size().h + when.size().h + hash.size().h + gap * 2.0;
        let mut rect = Rect::new(anchor.x - t.s(8.0), anchor.bottom() + t.s(4.0), w, h);
        if rect.bottom() > ui.size.h - 4.0 {
            rect.y = anchor.y - h - t.s(4.0);
        }
        let rect = rect.clamped_into(&ui.bounds().inset(4.0)).snapped(ui.painter.scale());
        let radius = t.s(9.0);
        ui.painter.shadow(rect, radius, t.s(10.0), t.shadow);
        ui.round(rect, radius, t.elevated);
        ui.painter.stroke_round_rect(rect.inset(0.5), radius, 1.0, t.hairline);
        let x = rect.x + pad.w;
        let mut y = rect.y + pad.h;
        ui.painter.text(title.as_ref(), Point::new(x, y), t.text);
        y += title.size().h + gap;
        if let Some(d) = &details {
            let shown = d.size().h.min(t.s(400.0));
            ui.push_clip(Rect::new(x, y, inner, shown));
            ui.painter.text(d.as_ref(), Point::new(x, y), t.text2);
            ui.pop_clip();
            y += shown + gap;
        }
        ui.hline(x, y + rule / 2.0, inner, t.hairline);
        y += rule + gap;
        let mut ax = x;
        if let (Some(s), Some(picture)) = (face, &card.avatar) {
            let mid = y + author.size().h / 2.0;
            crate::views::components::author_avatar(ui, Rect::new(x, mid - s / 2.0, s, s), &card.name, picture.as_ref());
            ax += s + t.s(6.0);
        }
        ui.painter.text(author.as_ref(), Point::new(ax, y), t.text2);
        y += author.size().h + gap / 2.0;
        ui.painter.text(when.as_ref(), Point::new(x, y), t.text3);
        y += when.size().h + gap / 2.0;
        ui.painter.text(hash.as_ref(), Point::new(x, y), t.accent);
    });
}

pub(crate) fn draw_tooltip(ui: &mut Ui, text: &str, anchor: Rect) {
    let t = ui.theme;
    ui.with_layer(layer::TOOLTIP, |ui| {
        let font = t.font(12.0);
        let mut style = TextStyle::new(font);
        style.max_width = Some(t.s(360.0));
        style.overflow = Overflow::Wrap;
        let layout = ui.text_layout(text, style);
        let pad = Size::new(t.s(8.0), t.s(5.0));
        let size = layout.size();
        let w = size.w + pad.w * 2.0;
        let h = size.h + pad.h * 2.0;
        let mut rect = Rect::new(anchor.x + (anchor.w - w) / 2.0, anchor.bottom() + t.s(6.0), w, h);
        if rect.bottom() > ui.size.h - 4.0 {
            rect.y = anchor.y - h - t.s(6.0);
        }
        let rect = rect.clamped_into(&ui.bounds().inset(4.0)).snapped(ui.painter.scale());
        ui.painter.shadow(rect, t.s(5.0), t.s(8.0), t.shadow);
        ui.round(rect, t.s(5.0), t.elevated);
        ui.painter.stroke_round_rect(rect.inset(0.5), t.s(5.0), 1.0, t.hairline);
        ui.painter.text(layout.as_ref(), Point::new(rect.x + pad.w, rect.y + pad.h), t.text);
    });
}
