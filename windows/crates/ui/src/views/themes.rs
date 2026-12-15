//! The two independent scheme pickers in Settings.
use super::ViewState;
use crate::app::App;
use crate::core::lang::l;
use crate::geom::{Color, Rect};
use crate::icons::Icon;
use crate::input::{Key, Modifiers};
use crate::paint::{Overflow, Weight};
use crate::theme_file::{Colors, Slot, BUILTIN_KEYS};
use crate::ui::{Align, Id, Ui};
use crate::widgets::hscrollbar;

const GROUP_HEIGHT: f32 = 157.0;
const ACTIONS_HEIGHT: f32 = 105.0;
pub const HEIGHT: f32 = GROUP_HEIGHT * 2.0 + ACTIONS_HEIGHT;

pub fn page(app: &mut App, vs: &mut ViewState, ui: &mut Ui, body: Rect) -> f32 {
    let t = ui.theme;
    let group = |dark| Id::new("theme-strip").with(dark);
    if ui.take_key(Key::Tab, Modifiers::NONE) {
        ui.focus(group(ui.has_focus(group(false))));
    }
    for dark in [false, true] {
        let id = group(dark);
        let y = body.y + if dark { t.s(GROUP_HEIGHT) } else { 0.0 };
        let mut title = if dark { l("Dark Mode", "深色模式") } else { l("Light Mode", "浅色模式") };
        if dark == app.is_dark() {
            title.push_str(&l(" — Active", " — 使用中"));
        }
        ui.label(Rect::new(body.x, y, body.w, t.s(18.0)), &title, t.font_w(13.0, Weight::Semibold), if ui.has_focus(id) { t.accent } else { t.text });
        let current = if dark { &app.settings.dark_scheme } else { &app.settings.light_scheme };
        let mut keys = BUILTIN_KEYS.to_vec();
        keys.extend(app.themes.custom.iter().map(|c| c.key.as_str()));
        let index = keys.iter().position(|k| *k == current).unwrap_or_else(|| {
            keys.push(current);
            keys.len() - 1
        });
        let mut pick = None;
        if ui.has_focus(id) {
            if ui.take_key(Key::Left, Modifiers::NONE) {
                pick = index.checked_sub(1);
            }
            if ui.take_key(Key::Right, Modifiers::NONE) && index + 1 < keys.len() {
                pick = Some(index + 1);
            }
        }
        let step = t.s(120.0);
        let width = step * keys.len() as f32 + t.s(12.0);
        let overflow = width > body.w + 0.5;
        let strip = Rect::new(body.x, y + t.s(23.0), body.w, t.s(if overflow { 128.0 } else { 120.0 }));
        ui.round(strip, t.s(10.0), t.sidebar);
        let first = vs.appeared(id);
        let scroll = vs.scroll(id);
        if first {
            scroll.offset = ((index + 1) as f32 * step + t.s(12.0) - strip.w).max(0.0);
        }
        if overflow {
            if let Some(delta) = ui.scroll_target(id, strip) {
                scroll.offset += if delta.x.abs() > delta.y.abs() { delta.x } else { delta.y };
            }
        }
        scroll.clamp(width, strip.w);
        if overflow {
            let track = Rect::new(strip.x + t.s(10.0), strip.bottom() - t.s(12.0), strip.w - t.s(20.0), t.s(12.0));
            hscrollbar(ui, id.with("bar"), track, strip.w, width, scroll);
        }
        ui.clipped(strip.inset_xy(t.s(4.0), 0.0), |ui| {
            for (i, &key) in keys.iter().enumerate() {
                let x = strip.x + t.s(12.0) + step * i as f32 - scroll.offset;
                let r = Rect::new(x, strip.y + t.s(27.0), t.s(108.0), t.s(64.0));
                if r.right() < strip.x || x > strip.right() {
                    continue;
                }
                let category = match i {
                    0 => l("Default", "默认"),
                    1 => l("Built-in", "内置"),
                    n if n == BUILTIN_KEYS.len() => l("Custom", "自定义"),
                    _ => String::new(),
                };
                ui.label(Rect::new(x, strip.y + t.s(6.0), r.w, t.s(15.0)), &category, t.font(10.5), t.text3);
                let hit = ui.interact(id.with(key), Rect::new(x, r.y, r.w, t.s(90.0)));
                if hit.clicked {
                    ui.focus(id);
                    pick = Some(i);
                }
                let source = app.themes.preview(key);
                let spec = source.unwrap_or(app.themes.spec());
                let title = if i == 0 {
                    "DiffCode"
                } else if source.is_none() {
                    key.trim_start_matches("custom:")
                } else {
                    &spec.name
                };
                preview(ui, r, spec.side(dark));
                if index == i || hit.hovered {
                    ui.painter.stroke_round_rect(r.inset(-t.s(3.0)), t.s(12.0), t.s(2.0), if index == i { t.accent } else { t.accent.alpha(0.5) });
                }
                let label = Rect::new(x, r.bottom() + t.s(4.0), r.w, t.s(21.0));
                let font = t.font_w(11.5, if index == i { Weight::Semibold } else { Weight::Regular });
                ui.label_with(label, title, font, if index == i { t.text } else { t.text2 }, Align::Center, Overflow::Ellipsis);
            }
        });
        if let Some(i) = pick {
            scroll.offset = scroll.offset.min(i as f32 * step).max((i + 1) as f32 * step + t.s(12.0) - strip.w);
            app.choose_scheme(keys[i].to_owned(), dark);
            ui.request_repaint();
        }
    }
    let panel = Rect::new(body.x, body.y + t.s(GROUP_HEIGHT * 2.0), body.w, t.s(ACTIONS_HEIGHT));
    ui.round(panel, t.s(10.0), t.sidebar);
    let actions = [
        (Icon::ArrowDownload, l("Import Theme…", "导入主题…")),
        (Icon::ArrowUpload, l("Export Current Theme…", "导出当前主题…")),
        (Icon::Folder, l("Show Themes Folder", "打开主题文件夹")),
    ];
    for (i, (icon, title)) in actions.iter().enumerate() {
        let r = Rect::new(panel.x + t.s(6.0), panel.y + t.s(3.0 + i as f32 * 33.0), panel.w - t.s(12.0), t.s(33.0));
        let hit = ui.interact(Id::new("theme-action").with(i), r);
        if hit.hovered {
            ui.round(r, t.s(6.0), t.hover);
        }
        if i > 0 {
            ui.hline(r.x, r.y, r.w, t.hairline);
        }
        ui.icon(*icon, Rect::new(r.x + t.s(6.0), r.y + t.s(9.0), t.s(15.0), t.s(15.0)), t.text2);
        ui.label(r.inset_xy(t.s(28.0), 0.0), title, t.font(12.5), t.text);
        ui.icon(Icon::ChevronRight, Rect::new(r.right() - t.s(20.0), r.y + t.s(10.0), t.s(13.0), t.s(13.0)), t.text3);
        if hit.clicked {
            match i {
                0 => app.present_import_theme(),
                1 => app.present_export_theme(),
                _ => app.show_themes_folder(),
            }
        }
    }
    panel.bottom()
}

fn preview(ui: &mut Ui, r: Rect, colors: &Colors) {
    let t = ui.theme;
    let c = |slot| Color::rgba(colors[slot]);
    let rect = |x, y, w, h| Rect::new(r.x + t.s(x), r.y + t.s(y), t.s(w), t.s(h));
    ui.round(r, t.s(10.0), c(Slot::Window));
    ui.painter.stroke_round_rect(r, t.s(10.0), 1.0, t.border);
    ui.label(rect(14.0, 7.0, 32.0, 26.0), "Aa", t.font_w(19.0, Weight::Semibold), c(Slot::Text));
    let terminal = rect(47.0, 9.0, 25.0, 22.0);
    ui.round(terminal, t.s(4.0), c(Slot::TerminalBackground));
    ui.label_with(terminal, "~/", t.font_w(13.0, Weight::Semibold), c(Slot::TerminalForeground), Align::Center, Overflow::Ellipsis);
    ui.round(rect(80.0, 9.0, 12.0, 22.0), t.s(4.0), c(Slot::Accent));
    let slots = [Slot::EditorText, Slot::GitRemoved, Slot::String, Slot::Number, Slot::Function, Slot::Keyword, Slot::Constant, Slot::Comment];
    for (i, slot) in slots.into_iter().enumerate() {
        ui.round(rect(9.5 + i as f32 * 11.0, 41.0, 12.0, 12.0), t.s(6.0), c(slot));
    }
}
