//! The window that compares two texts (#135): a header with what differs and what to do with it, over the two sides as
//! the viewer draws a comparison.

use crate::app::App;
use crate::core::diff::Side;
use crate::core::lang::l;
use crate::geom::{Rect, Size};
use crate::icons::Icon;
use crate::paint::{Overflow, Weight};
use crate::platform::Platform;
use crate::ui::{Align, Id, Ui};
use crate::widgets::icon_button;

use super::viewer_panel::{difference_label, find_bar, line_counts, text_content};

pub fn text_comparison(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, bounds: Rect) {
    let t = ui.theme;
    let mut area = bounds;
    let bar = area.take_top(t.s(38.0));
    header(app, ui, bar);
    ui.hline(area.x, area.y, area.w, t.hairline);
    area.take_top(1.0);
    if app.git_missing {
        // What differs is worked out by git.
        super::sidebar::git_missing(app, ui, platform, area);
        return;
    }
    if app.viewer.find_visible {
        let bar = area.take_top(t.s(34.0));
        find_bar(app, ui, platform, bar);
    }
    text_content(app, ui, platform, area);
    if app.drop_targeted {
        // The side the files would go to lights up.
        if let Some(side) = app.viewer.canvas.text_side_at(ui.mouse()) {
            let r = app.viewer.canvas.side_rect(side).inset(4.0);
            ui.round(r, t.s(8.0), t.accent.alpha(0.08));
            ui.painter.stroke_round_rect(r.inset(1.0), t.s(8.0), 2.0, t.accent);
        }
    }
}

fn overwrite_tip(to: Side) -> String {
    match to {
        Side::Right => l("Replace Right with Left…", "用左侧覆盖右侧…"),
        Side::Left => l("Replace Left with Right…", "用右侧覆盖左侧…"),
    }
}

fn header(app: &mut App, ui: &mut Ui, rect: Rect) {
    let t = ui.theme;
    let cy = rect.center().y;
    let size = Size::new(t.s(26.0), t.s(24.0));
    let mut right = rect.right() - if app.caption_width > 0.0 { app.caption_width + t.s(6.0) } else { t.s(10.0) };
    // From the right; in a narrow window the ones further left give way to the title.
    let fits = |right: f32, count: f32| right - count * (size.w + t.s(2.0)) - t.s(11.0) >= rect.x + t.s(150.0);
    let next = |right: &mut f32| {
        *right -= size.w;
        let r = Rect::new(*right, cy - size.h / 2.0, size.w, size.h);
        *right -= t.s(2.0);
        r
    };
    let divider = |ui: &mut Ui, right: &mut f32| {
        *right -= t.s(5.0);
        ui.vline(*right, cy - t.s(7.0), t.s(14.0), t.hairline);
        *right -= t.s(6.0);
    };
    let filled = app.viewer.document().is_some_and(|d| [Side::Left, Side::Right].iter().any(|&s| !d.buffer(s).is_blank()));
    let find = app.viewer.find_visible;
    if icon_button(ui, Id::new("texts-find"), next(&mut right), Icon::Search, &app.tip(l("Find", "查找"), "nav.find"), true, find).clicked {
        if find {
            app.viewer.hide_find();
        } else {
            app.show_find();
        }
    }
    if fits(right, 2.0) {
        divider(ui, &mut right);
        if icon_button(ui, Id::new("texts-clear"), next(&mut right), Icon::Delete, &l("Clear Both Sides", "清空两侧"), filled, false).clicked {
            app.clear_texts();
        }
        if icon_button(ui, Id::new("texts-swap"), next(&mut right), Icon::ArrowSwap, &l("Swap Sides", "交换两侧"), filled, false).clicked {
            app.swap_texts();
        }
    }
    if app.viewer.compares_files() && fits(right, 2.0) {
        divider(ui, &mut right);
        // The one further right is for the right side.
        for (to, icon) in [(Side::Right, Icon::ArrowRightToLine), (Side::Left, Icon::ArrowLeftToLine)] {
            let can = app.can_overwrite_file(to);
            let tip = overwrite_tip(to);
            if icon_button(ui, Id::new("texts-overwrite").with(to as usize), next(&mut right), icon, &tip, can, false).clicked {
                app.ask_to_overwrite_file(to);
            }
        }
    }
    if fits(right, 3.0) {
        divider(ui, &mut right);
        let wraps = app.settings.wrap_lines;
        if icon_button(ui, Id::new("texts-wrap"), next(&mut right), Icon::TextWrap, &l("Soft-Wrap Lines", "自动换行"), true, wraps).clicked {
            app.toggle_wrap();
        }
        let folds = app.settings.fold_unchanged;
        if icon_button(ui, Id::new("texts-fold"), next(&mut right), Icon::ArrowMinimizeVertical, &l("Collapse Unchanged Lines", "折叠未变更的行"), true, folds).clicked {
            app.toggle_folding();
        }
        let ws = app.settings.ignore_whitespace;
        if icon_button(ui, Id::new("texts-ws"), next(&mut right), Icon::TextWholeWord, &app.tip(l("Ignore Whitespace", "忽略空白差异"), "view.whitespace"), true, ws).clicked {
            app.toggle_whitespace();
        }
    }
    let differences = app.viewer.hunk_count() > 0;
    if fits(right, 2.0) {
        divider(ui, &mut right);
        if icon_button(ui, Id::new("texts-next"), next(&mut right), Icon::ArrowDown, &app.tip(l("Next Difference", "下一处差异"), "nav.nextDiff"), differences, false).clicked {
            app.viewer.step_difference(1);
        }
        if icon_button(ui, Id::new("texts-prev"), next(&mut right), Icon::ArrowUp, &app.tip(l("Previous Difference", "上一处差异"), "nav.prevDiff"), differences, false).clicked {
            app.viewer.step_difference(-1);
        }
    }

    let mut x = rect.x + t.s(14.0);
    let end = right - t.s(8.0);
    let icon = t.s(15.0);
    ui.icon(Icon::ArrowSwap, Rect::new(x, cy - icon / 2.0, icon, icon), t.text2);
    x += icon + t.s(8.0);
    let title = if app.viewer.compares_files() { l("Compare Files", "比较文件") } else { l("Compare Text", "比较文本") };
    let font = t.font_w(13.0, Weight::Semibold);
    let w = ui.text_width(&title, font).ceil().min((end - x).max(0.0));
    ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &title, font, t.text, Align::Left, Overflow::Ellipsis);
    x += w + t.s(10.0);
    let counts = app.viewer.document().map(|d| (d.additions(), d.deletions()));
    if let (Some(counts), Some(label)) = (counts.filter(|_| x + t.s(80.0) < end), difference_label(app)) {
        x = line_counts(ui, x, rect, counts);
        ui.label(Rect::new(x, rect.y, (end - x).max(0.0), rect.h), &label, t.font(11.0), t.text3);
    }
}
