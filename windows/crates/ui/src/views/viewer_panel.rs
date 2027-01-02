//! The right column: the diff or file viewer, with its header, the conflict bar, the find bar and the pane titles.

use std::sync::Arc;

use super::components::{self, ViewState};
use crate::app::project::{ProjectId, ProjectTab};
use crate::app::viewer::ViewerEvent;
use crate::app::{ids, App, ClipboardCommand};
use crate::canvas::{CanvasAction, CONNECTOR, RULER};
use crate::core::diff::{Content, DiffRequest, Source};
use crate::core::git::ChangeKind;
use crate::core::lang::l;
use crate::core::lf;
use crate::core::remote::{ConflictBase, ConflictSide};
use crate::core::util::{date_time_text, relative_text};
use crate::geom::{Color, Point, Rect, Size};
use crate::icons::Icon;
use crate::input::{Event, Key};
use crate::layout::Region;
use crate::markdown::view::MdAction;
use crate::markdown::MarkdownMode;
use crate::paint::{ImageSource, Overflow, TextStyle, Weight};
use crate::platform::Platform;
use crate::text_field::FieldOutcome;
use crate::ui::{Align, Id, Ui};
use crate::widgets::icon_button;

/// The decoded-image handles of the image on screen, kept while it stays.
#[derive(Default)]
pub struct ImageCache {
    key: (usize, usize),
    old: Option<ImageSource>,
    new: Option<ImageSource>,
}

pub fn viewer_panel(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect) {
    // Two folders and a file in a window of its own show with no project.
    let id = app.selected;
    if id.is_none() && !app.has_no_projects() {
        return;
    }
    let t = ui.theme;
    ui.fill(rect, t.window);
    let mut area = rect;
    let header = area.take_top(t.s(38.0));
    // Two or more files open (#120): the header's line is their tabs, and the one on screen's path and counts go on a
    // line under it.
    let tabbed = app.tabbed_project().filter(|p| Some(*p) == id);
    viewer_header(app, ui, id, header, tabbed);
    if tabbed.is_some() && app.viewer.request.is_some() {
        let line = area.take_top(t.s(24.0));
        tab_detail_line(app, ui, line);
    }
    ui.hline(area.x, area.y, area.w, t.hairline);
    area.take_top(1.0);
    // A terminal dragged up over the viewer may leave it only its header (#99): what is under the header is cut off
    // where the viewer ends, not drawn into the header.
    ui.clipped(area, |ui| viewer_body(app, vs, ui, platform, id, area));
}

/// What is under the viewer's header: the bars, then the file or the comparison.
fn viewer_body(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, id: Option<ProjectId>, mut area: Rect) {
    let t = ui.theme;
    let url = id.and_then(|id| app.project(id)).map(|p| p.url.clone());
    let in_conflict = app
        .viewer
        .request
        .as_ref()
        .filter(|r| (app.viewer.shows_conflicts() || app.viewer.shows_staged_conflicts()) && Some(&r.root) == url.as_ref())
        .cloned();
    if let (Some(request), Some(id)) = (in_conflict, id) {
        let bar = area.take_top(t.s(36.0));
        conflict_bar(app, ui, id, &request, bar);
    }
    if app.viewer.find_visible {
        let bar = area.take_top(t.s(34.0));
        find_bar(app, ui, platform, bar);
    }
    app.viewer.text_width = area.w;
    // The canvas.
    let focused = ui.has_focus(ids::canvas());
    if app.viewer.request.is_none() && app.has_own_header() {
        return;
    }
    if app.viewer.request.is_none() {
        empty_state(app, ui, id, area);
        return;
    }
    let content = app.viewer.document().map(|d| match &d.content {
        Content::Text => 0,
        Content::Image { .. } => 1,
        Content::Message { .. } => 2,
    });
    match content {
        Some(0) => text_content(app, ui, platform, area),
        Some(1) => {
            let r = ui.interact(ids::canvas(), area);
            if r.pressed {
                ui.focus(ids::canvas());
            }
            image_diff(app, vs, ui, area);
            if focused && ui.take_key(Key::Escape, crate::input::Modifiers::NONE) {
                app.viewer.events.push(ViewerEvent::Exit);
            }
        }
        Some(_) => {
            let r = ui.interact(ids::canvas(), area);
            if r.pressed {
                ui.focus(ids::canvas());
            }
            if let Some(Content::Message { title, detail }) = app.viewer.document().map(|d| d.content.clone()) {
                components::empty_state(ui, area, Icon::Document, &title, &detail);
            }
            if focused && ui.take_key(Key::Escape, crate::input::Modifiers::NONE) {
                app.viewer.events.push(ViewerEvent::Exit);
            }
        }
        None => {
            if app.viewer.is_loading {
                components::spinner(ui, area.center(), t.s(8.0), t.text3);
            }
        }
    }
}

/// The text of a file or of a comparison: the code view, and for Markdown (#42) what it reads as, in the code's
/// place or beside it.
pub(super) fn text_content(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, area: Rect) {
    let t = ui.theme;
    app.viewer.prepare_markdown(t);
    let mode = app.viewer.markdown_mode.filter(|_| app.viewer.markdown.is_some()).unwrap_or(MarkdownMode::Source);
    // The keyboard is in a view that shows.
    if mode == MarkdownMode::Rendered && ui.has_focus(ids::canvas()) {
        ui.focus(ids::markdown());
    } else if mode == MarkdownMode::Source && ui.has_focus(ids::markdown()) {
        ui.focus(ids::canvas());
    }
    let (mut code_area, rendered_area) = match mode {
        MarkdownMode::Source => (Some(area), None),
        MarkdownMode::Rendered => (None, Some(area)),
        MarkdownMode::Split => {
            let width = (area.w / 2.0).round();
            (Some(Rect::new(area.x, area.y, area.w - width, area.h)), Some(Rect::new(area.right() - width, area.y, width, area.h)))
        }
    };

    if let Some(command) = app.pending_clipboard.take() {
        let clipboard = platform.clipboard();
        let taken = match app.viewer.markdown.as_deref_mut().filter(|_| ui.has_focus(ids::markdown())) {
            Some(view) => {
                match command {
                    ClipboardCommand::Copy => view.copy(clipboard),
                    ClipboardCommand::Cut => view.cut(&mut app.viewer.canvas, clipboard),
                    ClipboardCommand::Paste => view.paste(&mut app.viewer.canvas, clipboard),
                }
                true
            }
            None => false,
        };
        if !taken {
            match command {
                ClipboardCommand::Copy => app.viewer.canvas.copy(clipboard),
                ClipboardCommand::Cut => app.viewer.canvas.cut(ui, clipboard),
                ClipboardCommand::Paste => app.viewer.canvas.paste(clipboard),
            }
        }
    }

    let mut actions = Vec::new();
    if let Some(code) = code_area.as_mut() {
        // The canvas below is as wide as the bar: the titles follow the lines between the sides wherever they were dragged.
        if let Some(titles) = app.merge_titles() {
            let bar = code.take_top(t.s(22.0));
            let (first, second) = app.viewer.canvas.borders_in(bar.w).unwrap_or_default();
            let [ours, result, theirs] = titles;
            pane_titles(ui, bar, &[(ours, 0.0, first), (result, first + CONNECTOR, second), (theirs, second + CONNECTOR, bar.w - RULER)]);
        } else if let Some((left, right)) = app.viewer.document().filter(|d| !d.is_plain_file).map(|d| app.titles_on_screen(d)) {
            let bar = code.take_top(t.s(22.0));
            let half = app.viewer.canvas.pane_width_in(bar.w);
            if app.viewer.unified {
                pane_titles(ui, bar, &[(format!("{left} → {right}"), 0.0, bar.w)]);
            } else {
                pane_titles(ui, bar, &[(left, 0.0, half), (right, half + CONNECTOR, bar.w - RULER)]);
            }
        }
        let focused = ui.has_focus(ids::canvas());
        if focused {
            app.viewer.canvas.handle_input(ui, platform.clipboard());
        }
        // Turning the wheel on past an end moves to the file beyond it (PR #50): named as a turn reaches an end.
        app.viewer.canvas.set_pulls_into_files(app.settings.scroll_into_next_file && !app.compares_texts());
        if matches!(ui.event, Some(crate::input::Event::Wheel { .. })) && app.viewer.canvas.wheel_may_pull() {
            app.viewer.canvas.neighbour_files = (app.peek_file(-1), app.peek_file(1));
        }
        actions = app.viewer.canvas.show(ui, ids::canvas(), *code, focused);
    }
    if let Some(mut rect) = rendered_area {
        if mode == MarkdownMode::Split {
            ui.vline(rect.x, rect.y, rect.h, t.hairline);
            rect.take_left(1.0);
        }
        app.viewer.markdown_follows_canvas();
        // A commit's version shows the commit's pictures; pictures on the web come only when Settings says so.
        let web = app.picture_fetcher(&*platform);
        let revision = app.viewer.picture_revision();
        if let Some(view) = app.viewer.markdown.as_deref_mut() {
            view.set_picture_sources(revision, web, Some(platform.waker()));
        }
        let viewer = &mut app.viewer;
        let told = match viewer.markdown.as_deref_mut() {
            Some(view) => view.show(ui, ids::markdown(), rect, &mut viewer.canvas, platform.clipboard()),
            None => Vec::new(),
        };
        // What was done to the text there was done through the canvas, which tells of it too.
        actions.extend(viewer.canvas.take_actions());
        for action in told {
            match action {
                MdAction::Edited => actions.push(CanvasAction::Edited),
                MdAction::Exit => actions.push(CanvasAction::Exit),
                MdAction::Zoom(delta) => actions.push(CanvasAction::Zoom(delta)),
                MdAction::UserScrolled => actions.push(CanvasAction::UserScrolled),
                MdAction::Scrolled => {
                    viewer.canvas_follows_markdown();
                    ui.request_repaint();
                }
                MdAction::OpenLink(link) => viewer.open_markdown_link(&link),
                MdAction::ContextMenu { at, link } => viewer.markdown_menu(at, link),
            }
        }
    }

    // One edit is one thing to save and to compare, however many told of it.
    let mut edited = false;
    actions.retain(|action| !matches!(action, CanvasAction::Edited) || !std::mem::replace(&mut edited, true));
    for action in &actions {
        if let CanvasAction::DividerMoved(split) = action {
            app.settings.diff_split = *split;
            app.settings.save();
        }
    }
    let mut size = app.settings.font_size;
    if app.viewer.handle_canvas_actions(actions, &mut size) {
        app.settings.font_size = size;
        app.settings.save();
    }
    if let Some(code) = code_area {
        if let Some(note) = app.viewer.document().and_then(|d| d.note.clone()) {
            note_capsule(ui, code, &note);
        }
        if let Some((entry, anchor)) = app.viewer.canvas.annotation_hover.clone() {
            annotation_card(ui, code, &entry, anchor, (app.settings.font_size * 1.5).round());
        }
    }
}

// MARK: - Header

fn viewer_header(app: &mut App, ui: &mut Ui, id: Option<ProjectId>, rect: Rect, tabbed: Option<ProjectId>) {
    let t = ui.theme;
    let cy = rect.center().y;
    let size = Size::new(t.s(26.0), t.s(24.0));
    // The window's caption buttons take the right end of the bar when there is no system title bar, if this header
    // reaches the window's top right corner (#43).
    let caption = if app.is_top_right(Region::Viewer) { app.caption_width } else { 0.0 };
    let mut right = rect.right() - if caption > 0.0 { caption + t.s(6.0) } else { t.s(10.0) };
    let has_request = app.viewer.request.is_some();
    let is_text = app.viewer.is_text_document();
    let is_diff = is_text && app.viewer.document().is_some_and(|d| !d.is_plain_file);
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

    // Buttons, from the right; in a narrow viewer the ones further left give way to the file's name.
    let min_left = rect.x + t.s(150.0);
    let fits = |right: f32, count: f32| right - count * (size.w + t.s(2.0)) - t.s(11.0) >= min_left;
    // The switches for the terminal and for find keep a short name beside them, and go after that (their
    // shortcuts and the sidebar's terminal button stay).
    let essential = |right: f32, count: f32| right - count * (size.w + t.s(2.0)) - t.s(11.0) >= rect.x + t.s(100.0);
    // What the window shows, and the floor plan it lies by (#43): here while the viewer shows. It stays, since it is
    // what makes room.
    if app.hosts_switches(Region::Viewer) {
        right = super::layout_switches::button(app, ui, right, cy, true);
        if has_request && essential(right, 1.0) {
            divider(ui, &mut right);
        }
    }
    // From a file's own window to its changes and its history; in a narrow one without the words.
    if app.can_show_in_project() {
        let (title, tip) = (l("Show in Project", "在项目中查看"), l("Its changes and history, in the main window", "在主窗口里看它的改动和历史"));
        let id = Id::new("viewer-in-project");
        let w = super::git_graph::bar_button_width(ui, &title);
        let clicked = if right - w >= rect.x + t.s(if app.viewer.markdown_mode.is_some() { 420.0 } else { 300.0 }) {
            let mut x = right - w;
            right = x - t.s(2.0);
            super::git_graph::bar_button(ui, id, &mut x, cy, Icon::PanelLeft, &title, &tip)
        } else {
            icon_button(ui, id, next(&mut right), Icon::PanelLeft, &format!("{title}\n{tip}"), true, false).clicked
        };
        if clicked {
            app.show_in_project();
        }
        if has_request && essential(right, 1.0) {
            divider(ui, &mut right);
        }
    }
    if has_request && essential(right, 1.0) {
        let find = app.viewer.find_visible;
        if icon_button(ui, Id::new("viewer-find"), next(&mut right), Icon::Search, &app.tip(l("Find in File", "在文件中查找"), "nav.find"), is_text, find).clicked {
            if find {
                app.viewer.hide_find();
            } else {
                app.viewer.show_find();
                app.focus_request = Some(ids::find_field());
            }
        }
        // How a Markdown file shows (#42). Its three switches and the outline come last (furthest left) and keep their
        // room: in a narrow viewer the code's switches give way before them. As it reads, the code's switches have
        // nothing to act on.
        let markdown = app.viewer.markdown_mode;
        // Three panes (#178) are neither unified nor folded, nor do lines wrap in them.
        let shows_code = markdown != Some(MarkdownMode::Rendered) && app.viewer.three_way().is_none();
        let kept = if markdown.is_some() { 4.0 } else { 0.0 };
        let fits = |right: f32, count: f32| fits(right, count + kept);
        // Two folders (#146) are in no history to blame, and their list has a file picked while it has any. A file's own
        // window has neither, and closes with its own button.
        let in_project = !app.has_no_projects();
        if is_text && shows_code && in_project && fits(right, 1.0) {
            let annotating = app.viewer.annotating;
            let available = annotating || app.viewer.can_annotate();
            let r = next(&mut right);
            if icon_button(ui, Id::new("viewer-annotate"), r, Icon::Person, &l("Annotate with Git Blame", "逐行追溯 (Blame)：每行最后由谁在何时修改"), available, annotating).clicked {
                app.viewer.toggle_annotate();
            }
            if app.viewer.is_blaming {
                components::spinner(ui, Point::new(r.right() - t.s(3.0), r.bottom() - t.s(3.0)), t.s(4.0), t.text2);
            }
        }
        if is_text && shows_code && fits(right, 1.0) {
            let wraps = app.settings.wrap_lines;
            if icon_button(ui, Id::new("viewer-wrap"), next(&mut right), Icon::TextWrap, &l("Soft-Wrap Lines", "自动换行"), true, wraps).clicked {
                app.toggle_wrap();
            }
        }
        // Of what one of Codex's turns changed (#206) only those lines are there.
        let is_whole = app.viewer.document().is_some_and(|d| d.right.numbers().is_none());
        if is_diff && shows_code && is_whole && fits(right, 1.0) {
            let folds = app.settings.fold_unchanged;
            if icon_button(ui, Id::new("viewer-fold"), next(&mut right), Icon::ArrowMinimizeVertical, &l("Collapse Unchanged Lines", "折叠未变更的行"), true, folds).clicked {
                app.toggle_folding();
            }
        }
        let step_buttons = |app: &mut App, ui: &mut Ui, right: &mut f32| {
            divider(ui, right);
            if icon_button(ui, Id::new("viewer-next"), next(right), Icon::ArrowDown, &app.tip(l("Next Difference", "下一处差异"), "nav.nextDiff"), true, false).clicked {
                app.viewer.step_difference(1);
            }
            if icon_button(ui, Id::new("viewer-prev"), next(right), Icon::ArrowUp, &app.tip(l("Previous Difference", "上一处差异"), "nav.prevDiff"), true, false).clicked {
                app.viewer.step_difference(-1);
            }
        };
        if is_diff && !shows_code && fits(right, 2.0) {
            step_buttons(app, ui, &mut right);
        }
        if is_diff && shows_code && fits(right, 2.0) {
            divider(ui, &mut right);
            let ws = app.settings.ignore_whitespace;
            if icon_button(ui, Id::new("viewer-ws"), next(&mut right), Icon::TextWholeWord, &app.tip(l("Ignore Whitespace", "忽略空白差异"), "view.whitespace"), true, ws).clicked {
                app.toggle_whitespace();
            }
            // The view that shows; a click changes to the other (D#156).
            let (icon, tip) = if app.settings.unified {
                (Icon::SplitHorizontal, l("Unified · click for side by side", "合并视图 · 点击切换为并排"))
            } else {
                (Icon::SplitVertical, l("Side by side · click for unified", "并排视图 · 点击切换为合并"))
            };
            if icon_button(ui, Id::new("viewer-unified"), next(&mut right), icon, &app.tip(tip, "view.unified"), true, false).clicked {
                app.toggle_unified();
            }
            if fits(right, 2.0) {
                step_buttons(app, ui, &mut right);
            }
        }
        if let Some(mode) = markdown.filter(|_| fits(right, 0.0)) {
            divider(ui, &mut right);
            if icon_button(ui, Id::new("viewer-md-outline"), next(&mut right), Icon::TextBulletListTree, &app.tip(l("Outline", "大纲"), "nav.outline"), true, false).clicked {
                app.show_outline();
            }
            let switches = [
                (MarkdownMode::Rendered, "viewer-md-rendered", Icon::DocumentText, match app.shortcut_label("view.markdown") {
                    keys if keys.is_empty() => l("Rendered · edit as it reads", "渲染视图 · 所见即所得地编辑"),
                    keys => lf!("Rendered · edit as it reads ({keys} switches)", "渲染视图 · 所见即所得地编辑（{keys} 切换）"),
                }),
                (MarkdownMode::Split, "viewer-md-split", Icon::SplitPreview, l("Source and Rendered Side by Side", "源码与渲染并排")),
                (MarkdownMode::Source, "viewer-md-source", Icon::Code, l("Markdown Source", "Markdown 源码")),
            ];
            for (to, name, icon, tip) in switches {
                if icon_button(ui, Id::new(name), next(&mut right), icon, &tip, true, mode == to).clicked && mode != to {
                    app.set_markdown_mode(to);
                }
            }
        }
        // Closes the file on screen (#87), as the terminal's ✕ closes its tab; with tabs, their own ✕ do.
        if tabbed.is_none() && in_project && fits(right, 1.0) {
            let r = next(&mut right);
            let hover = ui.interact(Id::new("viewer-close"), r);
            if hover.hovered {
                ui.round(r, t.s(5.0), t.hover);
            }
            let g = t.s(10.0);
            ui.icon(Icon::Dismiss, r.centered(Size::new(g, g)), if hover.hovered { t.text } else { t.text2 });
            ui.tooltip(&hover, &app.tip(l("Close File", "关闭文件"), "view.closeFile"));
            if hover.clicked {
                app.close_viewer_file();
            }
        }
    }

    // The file, from the left.
    let mut x = rect.x + t.s(14.0);
    let end = right - t.s(8.0);
    if let Some(pid) = tabbed {
        tab_strip(app, ui, pid, Rect::new(rect.x + t.s(8.0), rect.y, (end - rect.x - t.s(8.0)).max(0.0), rect.h));
        return;
    }
    let Some(request) = app.viewer.request.clone() else {
        if let Some(p) = id.and_then(|id| app.project(id)) {
            ui.label(Rect::new(x, rect.y, (end - x).max(0.0), rect.h), &p.name, t.font_w(13.0, Weight::Medium), t.text2);
        }
        return;
    };
    components::file_icon(ui, Rect::new(x, rect.y, t.s(18.0), rect.h), &request.path, 13.0);
    x += t.s(18.0) + t.s(8.0);

    // What follows the name, measured first so the name gets what is left.
    let doc_stats = line_counts_on_screen(app);
    let difference = doc_stats.and_then(|_| difference_label(app));
    let small = t.font(11.0);
    let name = crate::core::util::file_name(&request.path).to_string();
    // In a window of its own the file is named with the whole folder it is in: there is no project to tell where it is.
    let alone = app.file_window.as_ref().map(|w| w.file.path.clone());
    let directory = match alone.as_ref().and_then(|file| file.parent()) {
        Some(folder) => folder.to_string_lossy().into_owned(),
        None => crate::core::util::parent_dir(&request.path).to_string(),
    };
    let name_font = t.font_w(13.0, Weight::Semibold);
    // What does not fit beside the name gives way: the difference count first, then the line counts, then the chip.
    let min_name = ui.text_width(&name, name_font).ceil().min(t.s(90.0));
    let difference_w = difference.as_ref().map_or(0.0, |d| ui.text_width(d, small).ceil() + t.s(8.0));
    let stats_w = if doc_stats.is_some() { t.s(70.0) } else { 0.0 };
    let mut reason = app.viewer.read_only_reason.clone();
    let reason_w = reason.as_ref().map_or(0.0, |r| ui.text_width(r, t.font(10.5)).ceil().min(t.s(200.0)) + t.s(30.0));
    let dirty_w = if app.viewer.is_dirty { t.s(15.0) } else { 0.0 };
    let avail = end - x - min_name;
    let mut difference = difference;
    let mut doc_stats = doc_stats;
    let mut tail = difference_w + stats_w + reason_w + dirty_w;
    if tail > avail {
        difference = None;
        tail -= difference_w;
    }
    if tail > avail {
        doc_stats = None;
        tail -= stats_w;
    }
    if tail > avail {
        reason = None;
        tail -= reason_w;
    }

    // Under the window's own buttons in a narrow window there may be none: the name goes rather than lie over a button.
    let room = (end - x - tail).max(0.0);
    let name_w = ui.text_width(&name, name_font).ceil().min(room);
    let label_start = x;
    if name_w >= t.s(20.0) {
        ui.label_with(Rect::new(x, rect.y, name_w + 1.0, rect.h), &name, name_font, t.status(request.kind), Align::Left, Overflow::EllipsisMiddle);
        x += name_w + t.s(6.0);
    }
    let mut rest = room - name_w - t.s(6.0);
    // The file as a commit has it (#119): "Cart.kt @ c90b9f8".
    let revision = match &request.source {
        Source::Revision { hash } => Some(hash.chars().take(7).collect::<String>()),
        _ => None,
    };
    if let Some(short) = &revision {
        let text = format!("@ {short}");
        let font = t.mono(11.5);
        let w = ui.text_width(&text, font).ceil().min(rest.max(0.0));
        if w > t.s(20.0) {
            ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &text, font, t.text2, Align::Left, Overflow::Ellipsis);
            x += w + t.s(6.0);
            rest -= w + t.s(6.0);
        }
    }
    if let Some(old) = request.old_path.as_ref().filter(|o| **o != request.path) {
        let text = format!("← {}", crate::core::util::file_name(old));
        let w = ui.text_width(&text, t.font(11.5)).ceil().min(rest.max(0.0));
        if w > t.s(20.0) {
            ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &text, t.font(11.5), t.text3, Align::Left, Overflow::Ellipsis);
            x += w + t.s(6.0);
            rest -= w + t.s(6.0);
        }
    }
    if !directory.is_empty() && rest > t.s(30.0) {
        let w = ui.text_width(&directory, t.font(11.5)).ceil().min(rest);
        ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &directory, t.font(11.5), t.text3, Align::Left, Overflow::EllipsisMiddle);
        x += w + t.s(8.0);
    }
    let hover = ui.interact(Id::new("viewer-path"), Rect::new(label_start, rect.y, (x - label_start).max(0.0), rect.h));
    let mut tip = match (&alone, &request.old_path) {
        (Some(file), _) => file.to_string_lossy().into_owned(),
        (_, Some(old)) => format!("{old} → {}", request.path),
        _ => request.path.clone(),
    };
    // The time taken to load, diff and highlight the file: here, not in the header, where it was a number that changed
    // with every file.
    if let Some(short) = &revision {
        tip = format!("{tip}\n{}", lf!("As commit {short} has it · read-only", "提交 {short} 里的版本 · 只读"));
    }
    let ms = app.viewer.load_milliseconds;
    if ms > 0.0 {
        let ms = format!("{ms:.0}");
        tip = format!("{tip}\n{}", lf!("Loaded in {ms} ms", "加载用时 {ms} ms"));
    }
    ui.tooltip(&hover, &tip);

    if app.viewer.is_dirty {
        // Typed and not yet written; it goes to the file a moment after typing stops.
        let d = t.s(7.0);
        let dot = Rect::new(x, cy - d / 2.0, d, d);
        ui.painter.fill_ellipse(dot.center(), d / 2.0, d / 2.0, t.text2);
        let h = ui.interact(Id::new("dirty-dot"), dot.inset(-t.s(4.0)));
        ui.tooltip(&h, &l("Not saved yet · saved when you pause, or with Ctrl+S", "尚未写入 · 停止输入片刻后自动保存，或按 Ctrl+S"));
        x += d + t.s(8.0);
    }
    if let Some(reason) = &reason {
        let font = t.font(10.5);
        let w = ui.text_width(reason, font).ceil().min(t.s(200.0));
        let icon = t.s(10.0);
        let chip = Rect::new(x, cy - t.s(9.0), t.s(6.0) + icon + t.s(3.0) + w + t.s(6.0), t.s(18.0));
        ui.round(chip, chip.h / 2.0, t.text3.alpha(0.12));
        ui.icon(Icon::LockClosed, Rect::new(chip.x + t.s(6.0), cy - icon / 2.0, icon, icon), t.text3);
        ui.label_with(Rect::new(chip.x + t.s(6.0) + icon + t.s(3.0), chip.y, w + 1.0, chip.h), reason, font, t.text3, Align::Left, Overflow::Ellipsis);
        x = chip.right() + t.s(8.0);
    }
    if let Some(counts) = doc_stats {
        x = line_counts(ui, x, rect, counts);
    }
    if let Some(d) = difference {
        ui.label(Rect::new(x, rect.y, (end - x).max(0.0), rect.h), &d, small, t.text3);
    }
}

/// "3 differences", or which of them F7 is at; None when there are none.
pub(super) fn difference_label(app: &App) -> Option<String> {
    let total = app.viewer.hunk_count();
    if total == 0 {
        return None;
    }
    Some(match app.viewer.focused_hunk() {
        Some(f) => {
            let n = f + 1;
            lf!("{n} of {total} differences", "第 {n} / {total} 处差异")
        }
        None if total == 1 => l("1 difference", "1 处差异"),
        None => lf!("{total} differences", "{total} 处差异"),
    })
}

/// The lines added and deleted, "+5 −2", in a header's line from `x`; returns where what follows them goes.
pub(super) fn line_counts(ui: &mut Ui, mut x: f32, rect: Rect, (added, deleted): (usize, usize)) -> f32 {
    let t = ui.theme;
    let font = t.mono(11.0).weight(Weight::Medium);
    let mut parts: Vec<(String, Color)> = Vec::new();
    if added > 0 {
        parts.push((format!("+{added}"), t.added));
    }
    if deleted > 0 {
        parts.push((format!("−{deleted}"), t.removed));
    }
    for (text, color) in parts {
        let w = ui.text_width(&text, font).ceil();
        ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &text, font, color, Align::Left, Overflow::Clip);
        x += w + t.s(5.0);
    }
    x + t.s(3.0)
}

// MARK: - Tabs (#120)

const TAB_LEAST: f32 = 64.0;
const TAB_MOST: f32 = 260.0;
const TAB_GAP: f32 = 2.0;

/// The files open above the viewer, in a row that scrolls sideways when they do not fit; the one on screen is kept in
/// view. A click shows a tab, a double-click keeps the preview tab open, the middle button or its ✕ closes it.
fn tab_strip(app: &mut App, ui: &mut Ui, id: ProjectId, area: Rect) {
    let t = ui.theme;
    let Some(p) = app.project(id) else { return };
    let tabs = p.viewer_tabs.clone();
    let active = p.active_tab;
    let names = crate::app::viewer_tabs::tab_names(&tabs);
    let dirty = app.viewer.is_dirty;
    let name_font = |pinned: bool, on: bool| {
        let f = t.font_w(12.0, if on { Weight::Semibold } else { Weight::Medium });
        if pinned {
            f
        } else {
            f.italic()
        }
    };
    let hash_font = t.mono(10.5);
    let folder_font = t.font(11.0);
    let close_w = t.s(18.0);
    let widths: Vec<f32> = tabs
        .iter()
        .zip(&names)
        .map(|(tab, (name, folder))| {
            let on = Some(tab.id) == active;
            let mut w = t.s(9.0) + t.s(16.0) + t.s(5.0) + ui.text_width(name, name_font(tab.pinned, on)).ceil();
            if let Some(hash) = tab.commit() {
                w += t.s(5.0) + ui.text_width(&format!("@ {}", &hash[..hash.len().min(7)]), hash_font).ceil();
            }
            if let Some(folder) = folder {
                w += t.s(5.0) + ui.text_width(folder, folder_font).ceil().min(t.s(110.0));
            }
            (w + t.s(4.0) + close_w + t.s(4.0)).clamp(t.s(TAB_LEAST), t.s(TAB_MOST))
        })
        .collect();
    let lefts: Vec<f32> = widths
        .iter()
        .scan(0.0, |x, w| {
            let at = *x;
            *x += w + t.s(TAB_GAP);
            Some(at)
        })
        .collect();
    let total = widths.iter().sum::<f32>() + t.s(TAB_GAP) * widths.len().saturating_sub(1) as f32;
    let most = (total - area.w).max(0.0);
    if let Some(delta) = ui.scroll_target(Id::new("viewer-tabs-scroll"), area) {
        app.viewer_strip.scroll += if delta.x.abs() > delta.y.abs() { delta.x } else { delta.y };
    }
    // Another tab on screen: the row scrolls to it.
    if active != app.viewer_strip.revealed {
        if let Some(i) = tabs.iter().position(|tab| Some(tab.id) == active) {
            app.viewer_strip.scroll = app.viewer_strip.scroll.min(lefts[i]).max(lefts[i] + widths[i] - area.w);
        }
        app.viewer_strip.revealed = active;
    }
    app.viewer_strip.scroll = app.viewer_strip.scroll.clamp(0.0, most);
    let offset = app.viewer_strip.scroll;

    enum Did {
        Show(u64),
        Keep(u64),
        Close(u64),
        Menu(usize, Point),
    }
    let mut did: Option<Did> = None;
    ui.clipped(area, |ui| {
        for (i, tab) in tabs.iter().enumerate() {
            let r = Rect::new(area.x + lefts[i] - offset, area.y, widths[i], area.h);
            if r.right() < area.x || r.x > area.right() {
                continue;
            }
            let on = Some(tab.id) == active;
            let pill = r.inset_xy(0.0, t.s(6.0));
            let hit = ui.interact(Id::new("viewer-tab").with(tab.id), pill);
            let close_id = Id::new("viewer-tab-close").with(tab.id);
            let hovered = hit.hovered || ui.is_hovered(close_id);
            let fill = if on { t.selection } else if hovered { t.hover } else { Color::TRANSPARENT };
            if fill.a > 0.0 {
                ui.round(pill, t.s(6.0), fill);
            }
            let cy = pill.center().y;
            components::file_icon(ui, Rect::new(pill.x + t.s(9.0), pill.y, t.s(16.0), pill.h), &tab.request.path, 12.0);
            // From the right: the ✕ (or, typed and not yet written, a dot), then the name and what goes with it.
            let close = Rect::new(pill.right() - t.s(4.0) - close_w, cy - close_w / 2.0, close_w, close_w);
            let unsaved = on && dirty;
            if hovered || on || unsaved {
                let c = ui.interact(close_id, close);
                if c.hovered {
                    ui.round(close, t.s(4.0), t.text.alpha(0.1));
                }
                if unsaved && !c.hovered {
                    let d = t.s(7.0);
                    ui.painter.fill_ellipse(close.center(), d / 2.0, d / 2.0, t.text2);
                    ui.tooltip(&c, &l("Not saved yet · saved when you pause, or with Ctrl+S", "尚未写入 · 停止输入片刻后自动保存，或按 Ctrl+S"));
                } else {
                    ui.icon(Icon::Dismiss, close.inset(t.s(4.5)), if c.hovered { t.text } else { t.text2 });
                    ui.tooltip(&c, &app.tip(l("Close", "关闭"), "view.closeFile"));
                }
                if c.clicked {
                    did = Some(Did::Close(tab.id));
                }
            }
            let mut x = pill.x + t.s(9.0) + t.s(16.0) + t.s(5.0);
            let end = close.x - t.s(4.0);
            let (name, folder) = &names[i];
            let font = name_font(tab.pinned, on);
            let w = ui.text_width(name, font).ceil().min((end - x).max(0.0));
            ui.label_with(Rect::new(x, pill.y, w + 1.0, pill.h), name, font, t.status(tab.request.kind), Align::Left, Overflow::Ellipsis);
            x += w + t.s(5.0);
            if let Some(hash) = tab.commit() {
                let text = format!("@ {}", &hash[..hash.len().min(7)]);
                let w = ui.text_width(&text, hash_font).ceil().min((end - x).max(0.0));
                if w > t.s(12.0) {
                    ui.label_with(Rect::new(x, pill.y, w + 1.0, pill.h), &text, hash_font, t.text2, Align::Left, Overflow::Clip);
                    x += w + t.s(5.0);
                }
            }
            if let Some(folder) = folder {
                let w = ui.text_width(folder, folder_font).ceil().min((end - x).max(0.0));
                if w > t.s(12.0) {
                    ui.label_with(Rect::new(x, pill.y, w + 1.0, pill.h), folder, folder_font, t.text3, Align::Left, Overflow::EllipsisMiddle);
                }
            }
            let mut tip = match &tab.request.old_path {
                Some(old) if *old != tab.request.path => format!("{old} → {}", tab.request.path),
                _ => tab.request.path.clone(),
            };
            match &tab.request.source {
                Source::Revision { hash } => {
                    let short = &hash[..hash.len().min(7)];
                    tip = format!("{tip}\n{}", lf!("As commit {short} has it · read-only", "提交 {short} 里的版本 · 只读"));
                }
                Source::Commit { hash, .. } => {
                    let short = &hash[..hash.len().min(7)];
                    tip = format!("{tip}\n{}", lf!("Its change in commit {short}", "提交 {short} 里的改动"));
                }
                _ => {}
            }
            if !tab.pinned {
                tip = format!(
                    "{tip}\n{}",
                    l("Preview · the next file picked takes its place; double-click to keep it open", "预览 · 下一个选中的文件会替换它；双击即可固定")
                );
            }
            // The time taken to load the file on screen, as the file name's tooltip has it with no tabs.
            let ms = app.viewer.load_milliseconds;
            if on && ms > 0.0 {
                let ms = format!("{ms:.0}");
                tip = format!("{tip}\n{}", lf!("Loaded in {ms} ms", "加载用时 {ms} ms"));
            }
            ui.tooltip(&hit, &tip);
            if did.is_none() {
                if hit.middle {
                    did = Some(Did::Close(tab.id));
                } else if hit.double_clicked {
                    did = Some(Did::Keep(tab.id));
                } else if hit.clicked {
                    did = Some(Did::Show(tab.id));
                } else if hit.secondary {
                    did = Some(Did::Menu(i, ui.mouse()));
                }
            }
        }
    });

    // Tabs cut off at an end fade out there, so the row reads as one that scrolls.
    let fade = t.s(16.0);
    for k in 0..6 {
        let a = 1.0 - k as f32 / 6.0;
        let w = fade / 6.0;
        if offset > 0.5 {
            ui.fill(Rect::new(area.x + k as f32 * w, area.y + 1.0, w.ceil(), area.h - 2.0), t.window.alpha(a));
        }
        if offset < most - 0.5 {
            ui.fill(Rect::new(area.right() - (k + 1) as f32 * w, area.y + 1.0, w.ceil(), area.h - 2.0), t.window.alpha(a));
        }
    }

    match did {
        Some(Did::Show(tab)) => app.activate_viewer_tab(id, tab),
        Some(Did::Keep(tab)) => {
            app.activate_viewer_tab(id, tab);
            app.pin_viewer_tab(id, tab);
        }
        Some(Did::Close(tab)) => app.close_viewer_tab(id, tab),
        Some(Did::Menu(i, at)) => {
            let items = tab_menu(app, id, &tabs, i);
            app.open_menu(at, items);
        }
        None => {}
    }
}

/// A tab's right-click.
fn tab_menu(app: &App, id: ProjectId, tabs: &[crate::app::viewer_tabs::ViewerTab], index: usize) -> Vec<crate::app::MenuItem> {
    use crate::app::MenuItem;
    let tab = &tabs[index];
    let key = tab.id;
    let mut items = vec![
        MenuItem::new(l("Close", "关闭"), move |app| app.close_viewer_tab(id, key)).shortcut(app.shortcut_label("view.closeFile")),
        MenuItem::new(l("Close Others", "关闭其他标签页"), move |app| app.close_other_viewer_tabs(id, key)).disabled(tabs.len() < 2),
        MenuItem::new(l("Close Tabs to the Right", "关闭右侧标签页"), move |app| app.close_viewer_tabs_to_the_right(id, key)).disabled(index + 1 == tabs.len()),
        MenuItem::new(l("Close All", "关闭所有标签页"), move |app| app.close_all_viewer_tabs(id)),
        MenuItem::separator(),
    ];
    if tab.pinned {
        items.push(MenuItem::new(l("Make Preview", "取消固定"), move |app| app.unpin_viewer_tab(id, key)));
    } else {
        items.push(MenuItem::new(l("Keep Open", "固定"), move |app| app.pin_viewer_tab(id, key)));
    }
    items.push(MenuItem::separator());
    items.extend(crate::app::copy_path_items(vec![tab.request.path.clone()], tab.request.root.clone()));
    let path = tab.request.path.clone();
    items.push(MenuItem::new(l("Select in File Tree", "在文件树中定位"), move |app| app.reveal_viewer_tab_in_tree(id, &path)));
    items
}

/// Under the tabs: where the file on screen is, and its counts, as the header's line shows them without tabs.
fn tab_detail_line(app: &mut App, ui: &mut Ui, rect: Rect) {
    let t = ui.theme;
    let Some(request) = app.viewer.request.clone() else { return };
    let cy = rect.center().y;
    let mut x = rect.x + t.s(14.0);
    let end = rect.right() - t.s(10.0);
    let small = t.font(11.0);
    // From the right: the counts and how far through the differences, then the read-only chip; the path takes the rest.
    let mut right = end;
    let difference = difference_text(app);
    if let Some(d) = &difference {
        let w = ui.text_width(d, small).ceil();
        if right - w > x + t.s(80.0) {
            ui.label_with(Rect::new(right - w, rect.y, w + 1.0, rect.h), d, small, t.text3, Align::Left, Overflow::Clip);
            right -= w + t.s(10.0);
        }
    }
    let stats = line_counts_on_screen(app);
    if let Some((added, deleted)) = stats {
        let font = t.mono(11.0).weight(Weight::Medium);
        let mut parts: Vec<(String, Color)> = Vec::new();
        if deleted > 0 {
            parts.push((format!("−{deleted}"), t.removed));
        }
        if added > 0 {
            parts.push((format!("+{added}"), t.added));
        }
        for (text, color) in parts {
            let w = ui.text_width(&text, font).ceil();
            if right - w < x + t.s(80.0) {
                break;
            }
            ui.label_with(Rect::new(right - w, rect.y, w + 1.0, rect.h), &text, font, color, Align::Left, Overflow::Clip);
            right -= w + t.s(5.0);
        }
        right -= t.s(5.0);
    }
    if let Some(reason) = app.viewer.read_only_reason.clone() {
        let font = t.font(10.5);
        let w = ui.text_width(&reason, font).ceil().min(t.s(200.0));
        let icon = t.s(10.0);
        let chip_w = t.s(6.0) + icon + t.s(3.0) + w + t.s(6.0);
        if right - chip_w > x + t.s(80.0) {
            let chip = Rect::new(right - chip_w, cy - t.s(8.5), chip_w, t.s(17.0));
            ui.round(chip, chip.h / 2.0, t.text3.alpha(0.12));
            ui.icon(Icon::LockClosed, Rect::new(chip.x + t.s(6.0), cy - icon / 2.0, icon, icon), t.text3);
            ui.label_with(Rect::new(chip.x + t.s(6.0) + icon + t.s(3.0), chip.y, w + 1.0, chip.h), &reason, font, t.text3, Align::Left, Overflow::Ellipsis);
            right = chip.x - t.s(8.0);
        }
    }
    let font = t.font(11.5);
    if let Some(old) = request.old_path.as_ref().filter(|o| **o != request.path) {
        let text = format!("← {}", crate::core::util::file_name(old));
        let w = ui.text_width(&text, font).ceil().min((right - x).max(0.0) / 2.0);
        if w > t.s(20.0) {
            ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &text, font, t.text3, Align::Left, Overflow::Ellipsis);
            x += w + t.s(6.0);
        }
    }
    let directory = request.path.rfind('/').map(|i| request.path[..i].to_string()).unwrap_or_else(|| request.path.clone());
    let w = ui.text_width(&directory, font).ceil().min((right - x).max(0.0));
    ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &directory, font, t.text3, Align::Left, Overflow::EllipsisMiddle);
    let hover = ui.interact(Id::new("viewer-tab-path"), Rect::new(x, rect.y, w, rect.h));
    let tip = match &request.old_path {
        Some(old) if *old != request.path => format!("{old} → {}", request.path),
        _ => request.path.clone(),
    };
    ui.tooltip(&hover, &tip);
}

/// The lines the comparison on screen adds and removes; none of a file in conflict in three panes (#178), which are two.
fn line_counts_on_screen(app: &App) -> Option<(usize, usize)> {
    let doc = app.viewer.document().filter(|d| matches!(d.content, Content::Text) && !d.is_plain_file && d.three_way.is_none())?;
    Some((doc.additions(), doc.deletions()))
}

/// How far through the differences the diff is: "第 1 / 6 处差异".
fn difference_text(app: &App) -> Option<String> {
    let total = app.viewer.hunk_count();
    if total == 0 || line_counts_on_screen(app).is_none() {
        return None;
    }
    Some(match app.viewer.focused_hunk() {
        Some(f) => {
            let n = f + 1;
            lf!("{n} of {total} differences", "第 {n} / {total} 处差异")
        }
        None if total == 1 => l("1 difference", "1 处差异"),
        None => lf!("{total} differences", "{total} 处差异"),
    })
}

// MARK: - Bars

/// Over a file git is merging: how many conflicts are left, whether it shows in three panes (#178) or in two, and which
/// version is on the left of those, and Mark as Resolved; with three, also buttons that take one side everywhere. One
/// that git could write no markers into says how the sides differ instead, and has a button for each. Over one that git
/// takes for resolved while its conflict markers are still in it (D#156): that they are.
fn conflict_bar(app: &mut App, ui: &mut Ui, id: ProjectId, request: &DiffRequest, rect: Rect) {
    let t = ui.theme;
    let count = app.viewer.conflict_count;
    let whole = app.whole_conflict(request, id);
    let is_open = count > 0 || whole.is_some();
    let tint = if is_open { Color::hex(0xF0A030) } else { t.added };
    ui.fill(rect, tint.alpha(0.1));
    ui.hline(rect.x, rect.bottom() - 1.0, rect.w, t.hairline);
    let cy = rect.center().y;
    let is_conflicted = request.kind == Some(ChangeKind::Conflicted);
    let is_staged = request.is_staged();

    // The buttons, from the right: each leaves `end` where the rest has to stop. Returns whether it was clicked.
    let mut end = rect.right() - t.s(12.0);
    let button_font = t.font_w(11.5, Weight::Semibold);
    let button_width = |ui: &mut Ui, label: &str| ui.text_width(label, button_font).ceil() + t.s(20.0);
    let button = |ui: &mut Ui, end: &mut f32, id: &str, label: &str, prominent: bool, tip: &str| {
        let w = button_width(ui, label);
        let b = Rect::new(*end - w, cy - t.s(12.0), w, t.s(24.0));
        let r = ui.interact(Id::new(id), b);
        ui.tooltip(&r, tip);
        let (fill, color) = if prominent { (t.accent, t.on_accent) } else { (t.text.alpha(0.1), t.text) };
        ui.round(b, t.s(6.0), if r.hovered { t.hover.over(fill) } else { fill });
        ui.label_with(b, label, button_font, color, Align::Center, Overflow::Clip);
        *end = b.x - t.s(8.0);
        r.clicked
    };
    if whole.is_some() {
        if button(ui, &mut end, "take-incoming", &l("Take Incoming", "采用传入的"), false, "") {
            app.take_side(ConflictSide::Theirs, request.path.clone(), id);
        }
        if button(ui, &mut end, "keep-head", &l("Keep HEAD’s", "保留 HEAD 的"), false, "") {
            app.take_side(ConflictSide::Ours, request.path.clone(), id);
        }
    } else if is_conflicted {
        if button(ui, &mut end, "mark-resolved", &l("Mark as Resolved", "标记为已解决"), count == 0, "") {
            app.mark_resolved(request.path.clone(), id);
        }
    } else if is_staged && button(ui, &mut end, "unstage-to-resolve", &l("Unstage", "取消暂存"), false, "") {
        app.unstage_to_resolve(&request.path, id);
    }

    let mut x = rect.x + t.s(12.0);
    let icon = t.s(13.0);
    ui.icon(if is_open { Icon::Warning } else { Icon::CheckmarkCircle }, Rect::new(x, cy - icon / 2.0, icon, icon), tint);
    x += icon + t.s(10.0);
    let title = match (whole.map(|sides| (sides.ours, sides.theirs)), count) {
        (Some((true, true)), _) => l("Changed on both sides", "两边都改了这个文件"),
        (Some((true, false)), _) => l("Not on the incoming side", "传入的一边没有这个文件"),
        (Some((false, true)), _) => l("Not in HEAD", "HEAD 没有这个文件"),
        (Some((false, false)), _) => l("Not on either side", "两边都没有这个文件"),
        (None, 0) => l("No conflicts left", "冲突已全部处理"),
        (None, 1) => l("1 conflict", "1 处冲突"),
        (None, n) => lf!("{n} conflicts", "{n} 处冲突"),
    };
    let font = t.font_w(12.0, Weight::Semibold);
    let w = (ui.text_width(&title, font).ceil() + 1.0).min((end - x).max(0.0));
    ui.label_with(Rect::new(x, rect.y, w, rect.h), &title, font, t.text, Align::Left, Overflow::Ellipsis);
    x += w + t.s(10.0);
    if !is_conflicted {
        let text = if is_staged {
            l("Staged with the conflict markers still in it. Unstage it to resolve them here.", "暂存时冲突标记还在文件里，取消暂存后可以在这里解决")
        } else {
            l("git takes this file for resolved, but the conflict markers are still in it", "git 已把这个文件当作解决了，但冲突标记还在里面")
        };
        ui.label_with(Rect::new(x, rect.y, (end - x).max(0.0), rect.h), &text, t.font(11.5), t.text2, Align::Left, Overflow::Ellipsis);
        return;
    }

    // Three panes, with the result between the two sides (#178), or two.
    let in_three = app.viewer.three_way().is_some();
    if whole.is_none() && app.viewer.offers_three_panes() {
        let titles = [l("3 Panes", "三栏"), l("2 Panes", "两栏")];
        let tip = l(
            "Three panes: the current branch, the result, and the branch being merged in. Two: one version and the file with git’s markers",
            "三栏：当前分支、合并结果、合并进来的分支。两栏：一个版本，和带冲突标记的文件",
        );
        let room = Rect::new(x, rect.y, segments_width(ui, &titles), rect.h);
        if room.right() <= end {
            if let Some(i) = segments(ui, Id::new("merge-panes"), room, &titles, usize::from(!in_three), &tip) {
                app.show_three_panes(i == 0);
            }
            x = room.right() + t.s(10.0);
        }
    }
    if in_three {
        // Three texts beside each other want all the width there is.
        let size = Size::new(t.s(26.0), t.s(24.0));
        if app.shown_regions() != [Region::Viewer] && x + size.w <= end {
            let tip = app.tip(l("Give the Viewer the Whole Window", "让查看器占满窗口"), "view.maximize");
            let r = Rect::new(x, cy - size.h / 2.0, size.w, size.h);
            if icon_button(ui, Id::new("merge-maximize"), r, Icon::ArrowMaximize, &tip, true, false).clicked {
                app.toggle_maximize_viewer();
            }
            x = r.right() + t.s(10.0);
        }
        let (left, right) = (l("Take All from Left", "全部采用左侧"), l("Take All from Right", "全部采用右侧"));
        if count > 0 && x + button_width(ui, &left) + t.s(8.0) + button_width(ui, &right) <= end {
            let tip = l("Every conflict still open takes the lines of the right side", "还没处理的冲突，全部采用右侧的内容");
            if button(ui, &mut end, "take-all-right", &right, false, &tip) {
                app.viewer.answer_open_conflicts(ConflictSide::Theirs);
            }
            let tip = l("Every conflict still open takes the lines of the left side", "还没处理的冲突，全部采用左侧的内容");
            if button(ui, &mut end, "take-all-left", &left, false, &tip) {
                app.viewer.answer_open_conflicts(ConflictSide::Ours);
            }
        }
        return;
    }

    // Which version the left side shows, where there is room for it.
    let current = app.project(id).map(|p| p.conflict_base).unwrap_or(ConflictBase::Head);
    let titles = ConflictBase::ALL.map(|base| base.title());
    let total = segments_width(ui, &titles);
    if x + total > end {
        return;
    }
    let left = l("Left:", "左侧：");
    let w = ui.text_width(&left, t.font(11.5)).ceil();
    if x + w + t.s(6.0) + total <= end {
        ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), &left, t.font(11.5), t.text3, Align::Left, Overflow::Clip);
        x += w + t.s(6.0);
    }
    let tip = l("What the left side shows: HEAD’s version, the common ancestor, or the incoming one", "左侧显示的版本：HEAD 的、共同祖先的，或传入的");
    let shown = ConflictBase::ALL.iter().position(|base| *base == current).unwrap_or(0);
    if let Some(i) = segments(ui, Id::new("conflict-base"), Rect::new(x, rect.y, total, rect.h), &titles, shown, &tip) {
        if let Some(p) = app.project_mut(id) {
            p.conflict_base = ConflictBase::ALL[i];
        }
        app.sync_viewer();
    }
}

fn segment_width(ui: &mut Ui, title: &str) -> f32 {
    let t = ui.theme;
    ui.text_width(title, t.font_w(11.0, Weight::Medium)).ceil() + t.s(16.0)
}

fn segments_width(ui: &mut Ui, titles: &[String]) -> f32 {
    titles.iter().map(|title| segment_width(ui, title)).sum::<f32>() + ui.theme.s(4.0)
}

/// A segmented control in a bar, each part as wide as its title. Returns the part clicked, unless it is the one shown.
fn segments(ui: &mut Ui, id: Id, room: Rect, titles: &[String], current: usize, tip: &str) -> Option<usize> {
    let t = ui.theme;
    let seg = Rect::new(room.x, room.center().y - t.s(11.0), room.w, t.s(22.0));
    ui.round(seg, t.s(6.0), t.text.alpha(0.08));
    let mut x = seg.x + t.s(2.0);
    let mut picked = None;
    for (i, title) in titles.iter().enumerate() {
        let r = Rect::new(x, seg.y + t.s(2.0), segment_width(ui, title), seg.h - t.s(4.0));
        let hit = ui.interact(id.with(i), r);
        if i == current {
            ui.round(r, t.s(5.0), t.elevated);
        } else if hit.hovered {
            ui.round(r, t.s(5.0), t.hover);
        }
        ui.label_with(r, title, t.font_w(11.0, Weight::Medium), if i == current { t.text } else { t.text2 }, Align::Center, Overflow::Clip);
        ui.tooltip(&hit, tip);
        if hit.clicked && i != current {
            picked = Some(i);
        }
        x = r.right();
    }
    picked
}

pub(super) fn find_bar(app: &mut App, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect) {
    let t = ui.theme;
    ui.fill(rect, t.panel);
    ui.hline(rect.x, rect.bottom() - 1.0, rect.w, t.hairline);
    if std::mem::take(&mut app.viewer.find_focus_request) {
        ui.focus(ids::find_field());
    }
    let cy = rect.center().y;
    let size = Size::new(t.s(26.0), t.s(24.0));
    let mut right = rect.right() - t.s(12.0);
    let mut next = || {
        right -= size.w;
        let r = Rect::new(right, cy - size.h / 2.0, size.w, size.h);
        right -= t.s(2.0);
        r
    };
    let close = next();
    let down = next();
    let up = next();
    if icon_button(ui, Id::new("find-close"), close, Icon::Dismiss, &l("Close (Esc)", "关闭 (Esc)"), true, false).clicked {
        app.viewer.hide_find();
    }
    if icon_button(ui, Id::new("find-next"), down, Icon::ArrowDown, &app.tip(l("Next", "下一个"), "nav.findNext"), true, false).clicked {
        app.viewer.step_find(1);
    }
    if icon_button(ui, Id::new("find-prev"), up, Icon::ArrowUp, &app.tip(l("Previous", "上一个"), "nav.findPrevious"), true, false).clicked {
        app.viewer.step_find(-1);
    }

    let count_text = if app.viewer.find_field.text.is_empty() {
        String::new()
    } else if app.viewer.find_count == 0 {
        l("No results", "无结果")
    } else {
        format!("{}/{}", app.viewer.find_index, app.viewer.find_count)
    };
    let font = t.font(11.0);
    let cw = ui.text_width(&count_text, font).ceil();
    let count_rect = Rect::new(up.x - t.s(8.0) - cw, rect.y, cw + 1.0, rect.h);
    ui.label_with(count_rect, &count_text, font, if app.viewer.find_count == 0 { t.removed } else { t.text3 }, Align::Left, Overflow::Clip);

    let icon = t.s(13.0);
    let x = rect.x + t.s(12.0);
    ui.icon(Icon::Search, Rect::new(x, cy - icon / 2.0, icon, icon), t.text3);
    let field = Rect::new(x + icon + t.s(8.0), cy - t.s(11.0), (count_rect.x - t.s(8.0) - x - icon - t.s(8.0)).max(t.s(40.0)), t.s(22.0));
    let id = ids::find_field();
    // Up and Down step through the matches; Enter goes on, Shift+Enter back.
    if ui.has_focus(id) {
        if let Some((key, mods)) = ui.key() {
            match key {
                Key::Down | Key::Up if mods.none() => {
                    ui.consume();
                    app.viewer.step_find(if key == Key::Down { 1 } else { -1 });
                }
                Key::Enter if mods.none() || mods == crate::input::Modifiers::SHIFT => {
                    ui.consume();
                    app.viewer.step_find(if mods.shift { -1 } else { 1 });
                }
                _ => {}
            }
        }
    }
    let outcome = components::field_input(ui, platform, id, &mut app.viewer.find_field);
    let focused = ui.has_focus(id);
    let r = ui.interact(id, field);
    if r.hovered {
        ui.set_cursor(crate::paint::CursorIcon::Text);
    }
    app.viewer.find_field.draw_text(ui, id, field, &l("Find in file", "在文件中查找"), t.font(13.0), focused, &r);
    match outcome {
        FieldOutcome::Changed => app.viewer.run_find(true),
        FieldOutcome::Cancel => app.viewer.hide_find(),
        _ => {}
    }
}

/// Revision labels, each over its pane, which goes from one place of the bar to another.
fn pane_titles(ui: &mut Ui, rect: Rect, titles: &[(String, f32, f32)]) {
    let t = ui.theme;
    ui.fill(rect, t.window);
    ui.hline(rect.x, rect.bottom() - 1.0, rect.w, t.hairline.alpha(0.6));
    let font = t.font_w(10.5, Weight::Medium);
    let pad = t.s(12.0);
    for (title, start, end) in titles {
        ui.label(Rect::new(rect.x + start + pad, rect.y, (end - start - pad * 2.0).max(0.0), rect.h), title, font, t.text3);
    }
}

// MARK: - Overlays

fn note_capsule(ui: &mut Ui, area: Rect, note: &str) {
    let t = ui.theme;
    let font = t.font_w(11.5, Weight::Medium);
    let w = ui.text_width(note, font).ceil().min(area.w - t.s(40.0)) + t.s(24.0);
    let h = t.s(24.0);
    let r = Rect::new(area.center().x - w / 2.0, area.y + t.s(10.0), w, h).snapped(ui.painter.scale());
    ui.painter.shadow(r, h / 2.0, t.s(6.0), Color::BLACK.alpha(0.2));
    ui.round(r, h / 2.0, t.elevated);
    ui.label_with(r.inset_xy(t.s(12.0), 0.0), note, font, t.text2, Align::Center, Overflow::Ellipsis);
}

/// The commit of the line under the pointer in the Annotate column: what it was, who made it and when. Placed under
/// the line, beside the column; it never takes the pointer.
fn annotation_card(ui: &mut Ui, area: Rect, entry: &crate::core::annotations::AnnotationEntry, anchor: Point, line_h: f32) {
    let t = ui.theme;
    let width = t.s(360.0).min((area.w - 24.0).max(200.0));
    let pad = Size::new(t.s(11.0), t.s(9.0));
    let mut style = TextStyle::new(t.font_w(12.5, Weight::Semibold));
    style.max_width = Some(width - pad.w * 2.0);
    style.overflow = Overflow::Wrap;
    let summary = if entry.summary.is_empty() { entry.hash.chars().take(7).collect() } else { entry.summary.clone() };
    let title = ui.text_layout(&summary, style);
    let title_h = title.size().h.min((t.font(12.5).size * 1.35 * 3.0).ceil());
    let height = pad.h * 2.0 + title_h + t.s(5.0) + t.s(15.0) + t.s(5.0) + t.s(15.0);
    let x = (anchor.x + 4.0).max(area.x + 8.0).min((area.right() - width - 8.0).max(area.x + 8.0));
    let below = anchor.y + line_h + 4.0;
    let y = if below + height > area.bottom() { (anchor.y - height - 4.0).max(area.y + 4.0) } else { below };
    let card = Rect::new(x, y, width, height).snapped(ui.painter.scale());
    ui.with_layer(crate::ui::layer::POPUP, |ui| {
        ui.painter.shadow(card, t.s(9.0), t.s(10.0), Color::BLACK.alpha(0.25));
        ui.round(card, t.s(9.0), t.elevated);
        ui.painter.stroke_round_rect(card.inset(0.5), t.s(9.0), 1.0, t.hairline);
        let mut cy = card.y + pad.h;
        ui.clipped(Rect::new(card.x, cy, card.w, title_h), |ui| {
            ui.draw_layout(&title, Rect::new(card.x + pad.w, cy, title.size().w, title.size().h), t.text, Align::Left);
        });
        cy += title_h + t.s(5.0);
        let info = format!("{} · {} ({})", entry.author, date_time_text(entry.date), relative_text(entry.date));
        ui.label(Rect::new(card.x + pad.w, cy, card.w - pad.w * 2.0, t.s(15.0)), &info, t.font(11.0), t.text2);
        cy += t.s(15.0) + t.s(5.0);
        let hash: String = entry.hash.chars().take(7).collect();
        let hf = t.mono(10.5);
        let hw = ui.text_width(&hash, hf).ceil();
        ui.label_with(Rect::new(card.x + pad.w, cy, hw + 1.0, t.s(15.0)), &hash, hf, t.accent, Align::Left, Overflow::Clip);
        ui.label(
            Rect::new(card.x + pad.w + hw + t.s(6.0), cy, card.w - pad.w * 2.0 - hw - t.s(6.0), t.s(15.0)),
            &l("Click to show this commit", "点击查看这个提交"),
            t.font(10.5),
            t.text3,
        );
    });
}

/// Shown when nothing is open: the shortcuts worth knowing, as in an empty editor of the IDE.
fn empty_state(app: &mut App, ui: &mut Ui, id: Option<ProjectId>, area: Rect) {
    let t = ui.theme;
    let r = ui.interact(ids::canvas(), area);
    if r.pressed {
        ui.focus(ids::canvas());
    }
    // The keys as they are now, the user's own included (#74); one with none is left out.
    let keys = |id: &str| app.shortcut_label(id);
    let both = |a: String, b: String| if a.is_empty() || b.is_empty() { String::new() } else { format!("{a} / {b}") };
    let hints: Vec<(String, String)> = [
        (l("Search Everywhere", "随处搜索"), keys("nav.everywhere")),
        (l("Go to File", "查找文件"), keys("nav.file")),
        (l("Find in Files", "在文件中查找"), keys("nav.findInPath")),
        (l("Recent Files", "最近的文件"), keys("nav.recent")),
        (l("Next / Previous Difference", "下一处 / 上一处差异"), both(keys("nav.nextDiff"), keys("nav.prevDiff"))),
        (l("Git Log", "提交历史"), keys("view.log")),
    ]
    .into_iter()
    .filter(|(_, k)| !k.is_empty())
    .collect();
    let project = id.and_then(|id| app.project(id)).filter(|p| p.has_loaded && p.listed().is_empty() && p.tab == ProjectTab::Changes);
    let clean = project.is_some();
    let elsewhere = project.is_some_and(|p| p.left_out() > 0);
    let font = t.font(13.0);
    let row_h = t.s(28.0);
    let label_w = hints.iter().map(|(a, _)| ui.text_width(a, font).ceil()).fold(0.0, f32::max);
    let caps_w = hints.iter().map(|(_, b)| components::key_caps_width(ui, b, 12.0)).fold(0.0, f32::max);
    let grid_w = label_w + t.s(18.0) + caps_w;
    let grid_h = row_h * hints.len() as f32;
    let head_h = if clean { t.s(34.0) + t.s(8.0) + t.s(22.0) + t.s(22.0) } else { 0.0 };
    let top = area.y + ((area.h - grid_h - head_h) / 2.0).max(t.s(20.0));
    let mut y = top;
    if clean {
        let s = t.s(34.0);
        ui.icon(Icon::CheckmarkCircle, Rect::new(area.center().x - s / 2.0, y, s, s), t.added.alpha(0.85));
        y += s + t.s(8.0);
        let title = if elsewhere { l("No changes in this folder", "这个文件夹里没有改动") } else { l("Working tree clean", "工作区很干净") };
        ui.label_with(Rect::new(area.x, y, area.w, t.s(22.0)), &title, t.font_w(15.0, Weight::Medium), t.text2, Align::Center, Overflow::Ellipsis);
        y += t.s(22.0) + t.s(22.0);
    }
    let x = area.center().x - grid_w / 2.0;
    for (label, caps) in hints {
        ui.label_with(Rect::new(x, y, label_w + 1.0, row_h), &label, font, t.text2, Align::Left, Overflow::Clip);
        components::key_caps(ui, x + label_w + t.s(18.0), y + row_h / 2.0, &caps, 12.0);
        y += row_h;
    }
    if r.hovered && matches!(ui.event, Some(Event::MouseMove(_))) {
        ui.set_cursor(crate::paint::CursorIcon::Arrow);
    }
}

/// Before and after for image files.
fn image_diff(app: &mut App, vs: &mut ViewState, ui: &mut Ui, area: Rect) {
    let t = ui.theme;
    let Some(doc) = app.viewer.document() else { return };
    let Content::Image { old, new } = &doc.content else { return };
    let key = (old.as_ref().map_or(0, |v| v.as_ptr() as usize), new.as_ref().map_or(0, |v| v.as_ptr() as usize));
    let cache = &mut vs.images;
    if cache.key != key {
        cache.key = key;
        cache.old = old.as_ref().map(|b| ImageSource::new(Arc::new(b.clone())));
        cache.new = new.as_ref().map(|b| ImageSource::new(Arc::new(b.clone())));
    }
    let left = if doc.left_title.is_empty() { l("Before", "之前") } else { doc.left_title.clone() };
    let right = if doc.right_title.is_empty() { l("Current", "当前") } else { doc.right_title.clone() };
    let panes: Vec<(ImageSource, String, Color)> = [(cache.old.clone(), left, t.removed), (cache.new.clone(), right, t.added)]
        .into_iter()
        .filter_map(|(s, title, tint)| s.map(|s| (s, title, tint)))
        .collect();
    if panes.is_empty() {
        return;
    }
    let inner = area.inset(t.s(20.0));
    let gap = t.s(16.0);
    let w = (inner.w - gap * (panes.len() as f32 - 1.0)) / panes.len() as f32;
    for (i, (source, title, tint)) in panes.into_iter().enumerate() {
        let pane = Rect::new(inner.x + i as f32 * (w + gap), inner.y, w, inner.h);
        image_pane(ui, pane, &source, &title, tint);
    }
}

fn image_pane(ui: &mut Ui, rect: Rect, source: &ImageSource, title: &str, tint: Color) {
    let t = ui.theme;
    let caption_h = t.s(26.0);
    let frame = Rect::new(rect.x, rect.y, rect.w, rect.h - caption_h);
    let pixels = ui.backend.image_size(source);
    // The transparency grid behind it.
    ui.clipped(frame, |ui| {
        ui.fill(frame, t.panel);
        let cell = 10.0;
        let mut yy = frame.y;
        let mut row = 0;
        while yy < frame.bottom() {
            let mut xx = frame.x + if row % 2 == 0 { 0.0 } else { cell };
            while xx < frame.right() {
                ui.fill(Rect::new(xx, yy, cell, cell), t.hover);
                xx += cell * 2.0;
            }
            yy += cell;
            row += 1;
        }
    });
    match pixels {
        Some(px) if px.w > 0.0 && px.h > 0.0 => {
            // Fit the pane, but never magnify beyond 4x: icons stay inspectable, nothing turns to mush.
            let dip = 1.0 / ui.painter.scale();
            let fit = ((frame.w - 24.0) / (px.w * dip)).min((frame.h - 24.0) / (px.h * dip));
            let scale = fit.clamp(0.01, 4.0);
            let size = Size::new(px.w * dip * scale, px.h * dip * scale);
            ui.painter.image(source, frame.centered(size).snapped(ui.painter.scale()));
            let pct = format!("{}%", (scale * 100.0).round() as i32);
            let font = t.font_w(10.5, Weight::Medium);
            let pw = ui.text_width(&pct, font).ceil() + t.s(12.0);
            let badge = Rect::new(frame.right() - t.s(8.0) - pw, frame.bottom() - t.s(8.0) - t.s(18.0), pw, t.s(18.0));
            ui.round(badge, badge.h / 2.0, t.elevated.alpha(0.9));
            ui.label_with(badge, &pct, font, t.text2, Align::Center, Overflow::Clip);
        }
        _ => {
            ui.label_with(frame, &l("Cannot preview this image", "无法预览该图片"), t.font(12.0), t.text3, Align::Center, Overflow::Ellipsis);
        }
    }
    ui.painter.stroke_round_rect(frame.inset(0.5), t.s(10.0), 1.0, tint.alpha(0.5));
    let mut caption = vec![title.to_string()];
    if let Some(px) = pixels {
        caption.push(format!("{} × {}", px.w as i64, px.h as i64));
    }
    caption.push(byte_size(source.bytes.len()));
    let text = caption.join("   ");
    let cap = Rect::new(rect.x, frame.bottom() + t.s(6.0), rect.w, caption_h - t.s(6.0));
    let runs = vec![crate::paint::ColorRun { range: 0..title.len() as u32, color: tint }];
    let mut style = TextStyle::new(t.font(11.5));
    style.max_width = Some(cap.w);
    style.overflow = Overflow::Ellipsis;
    let layout = ui.layout(crate::paint::TextRequest { text: Arc::from(text.as_str()), style, runs, bold_ranges: std::iter::once(0..title.len() as u32).collect() });
    ui.draw_layout(&layout, cap, t.text2, Align::Center);
}

fn byte_size(n: usize) -> String {
    let n = n as f64;
    if n < 1000.0 {
        format!("{n:.0} bytes")
    } else if n < 1_000_000.0 {
        format!("{:.1} KB", n / 1000.0)
    } else {
        format!("{:.1} MB", n / 1_000_000.0)
    }
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;
    use std::process::Command;
    use std::time::Duration;

    use super::*;
    use crate::app::change_tree::ChangeRow;
    use crate::app::project::Project;
    use crate::app::settings::Settings;
    use crate::input::Modifiers;
    use crate::markdown::export::NoPainter;
    use crate::markdown::layout::tests::FakeBackend;
    use crate::platform::desk::Desk;
    use crate::theme::Theme;
    use crate::theme_file::builtin;
    use crate::ui::UiState;

    /// A window at a repository with changed Markdown, which its settings show as it reads.
    struct Window {
        app: App,
        root: PathBuf,
        state: UiState,
        _dir: tempfile::TempDir,
    }

    const ROOM: Size = Size { w: 760.0, h: 420.0 };

    /// A page of 60 parts, with what each of `changed` says changed.
    fn parts(changed: &[usize]) -> String {
        let said = |n: usize| if changed.contains(&n) { ", said otherwise" } else { "" };
        (1..=60).map(|n| format!("## Part {n}\n\nWhat part {n} is about{}.\n\n", said(n))).collect()
    }

    /// The line that says what a part is about.
    fn line_of(part: usize) -> usize {
        part * 4 - 2
    }

    /// Files as they were committed, and as they are now.
    fn window(files: &[(&str, String, String)]) -> Option<Window> {
        if !crate::core::git::is_available() {
            return None;
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("shop");
        std::fs::create_dir_all(&root).unwrap();
        let write = |now: bool| files.iter().for_each(|(path, before, after)| std::fs::write(root.join(path), if now { after } else { before }).unwrap());
        let git = |args: &[&str]| assert!(Command::new("git").args(args).current_dir(&root).status().unwrap().success(), "git {args:?}");
        git(&["init", "-q", "-b", "main"]);
        for (key, value) in [("user.name", "Test Author"), ("user.email", "test@example.com"), ("commit.gpgsign", "false"), ("core.autocrlf", "false")] {
            git(&["config", key, value]);
        }
        write(false);
        git(&["add", "-A"]);
        git(&["commit", "-q", "-m", "first"]);
        write(true);

        let mut app = App::new(Settings::load(&dir.path().join("settings.ini")));
        app.viewer.markdown_views = (MarkdownMode::Rendered, MarkdownMode::Rendered);
        app.projects = vec![Project::new(1, root.clone())];
        app.selected = Some(1);
        app.projects[0].refresh();
        let mut window = Window { app, root, state: UiState::default(), _dir: dir };
        window.settle(|app| app.projects[0].has_loaded && !app.projects[0].is_refreshing);
        Some(window)
    }

    impl Window {
        /// Until `done`, and the file on screen is read and drawn.
        fn settle(&mut self, done: impl Fn(&App) -> bool) {
            for _ in crate::patience() {
                self.app.tick();
                self.app.drain_events();
                if done(&self.app) {
                    self.app.sync_viewer();
                    if !self.app.viewer.is_loading && self.app.viewer.document().is_some() {
                        self.draw(None);
                        return;
                    }
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            panic!("{:?}", self.app.viewer.request);
        }

        /// A frame, with something that happens to the page, which has the keyboard.
        fn draw(&mut self, event: Option<Event>) {
            if let Some(event) = &event {
                self.state.observe(event);
            }
            let theme = Theme::new(builtin("default").unwrap(), false, 13.0, 13.0);
            let mut painter = NoPainter;
            let mut ui = Ui::begin(&mut self.state, &mut painter, &FakeBackend, &theme, event, ROOM);
            ui.focus(ids::markdown());
            text_content(&mut self.app, &mut ui, &mut Desk::default(), Rect::new(0.0, 0.0, ROOM.w, ROOM.h));
            ui.finish();
        }

        /// A click on a file in the Changes list.
        fn pick(&mut self, path: &str) {
            self.app.projects[0].selected_change_id = Some(ChangeRow::file_id(path));
            self.app.change_selection_changed(1);
            self.app.picked_in_list(1);
            self.settle(|app| app.viewer.request.as_ref().is_some_and(|r| r.path == path));
        }

        /// F7, or Shift+F7.
        fn step(&mut self, delta: i32) {
            self.app.viewer.step_difference(delta);
            self.draw(None);
        }

        fn wheel(&mut self, by: f32) {
            self.draw(Some(Event::Wheel { pos: Point::new(300.0, 200.0), delta: Point::new(0.0, by), mods: Modifiers::NONE }));
        }

        fn shows(&self, line: usize) -> bool {
            self.app.viewer.markdown.as_ref().expect("a page").shows_line(line)
        }

        /// The line at the top of what shows.
        fn top(&self) -> usize {
            match self.app.viewer.markdown_mode {
                Some(MarkdownMode::Rendered) => self.app.viewer.markdown.as_ref().expect("a page").top_line_position().0,
                _ => self.app.viewer.canvas.top_line_position().0,
            }
        }

        fn shown_parts(&self) -> Vec<usize> {
            (1..=60).filter(|n| self.shows(line_of(*n))).collect()
        }

        /// Frame after frame: the code view glides to a change, and the page beside it follows.
        fn draw_until_shown(&mut self, part: usize) {
            for _ in crate::patience() {
                self.draw(None);
                if self.shows(line_of(part)) {
                    return;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            panic!("{:?}", self.shown_parts());
        }

        fn text(&self) -> String {
            self.app.viewer.document().unwrap().right.lines().join("\n")
        }
    }

    /// A narrow viewer under the window's own buttons, as in a single row: the file's name takes only what the buttons
    /// leave, and all of the layout button can be clicked.
    #[test]
    fn the_files_name_leaves_the_buttons_alone() {
        let Some(mut w) = window(&[("a-rather-long-name.txt", "one\n".into(), "two\n".into())]) else { return };
        w.pick("a-rather-long-name.txt");
        w.app.settings.layout = crate::layout::Preset::Horizontal;
        w.app.caption_width = 138.0;
        assert!(w.app.is_top_right(Region::Viewer));
        for (width, named) in [(230.0, false), (253.0, false), (300.0, true), (600.0, true)] {
            let header = Rect::new(100.0, 0.0, width, 38.0);
            let theme = Theme::new(builtin("default").unwrap(), false, 13.0, 13.0);
            let mut painter = NoPainter;
            let mut ui = Ui::begin(&mut w.state, &mut painter, &FakeBackend, &theme, None, ROOM);
            viewer_header(&mut w.app, &mut ui, Some(1), header, None);
            ui.finish();
            let count = |id: Id| (0..ROOM.w as i32).filter(|x| w.state.hit_at(Point::new(*x as f32, 19.0)) == Some(id)).count();
            assert!(count(Id::new("layout-plans")) >= 25, "{width}: {}", count(Id::new("layout-plans")));
            assert_eq!(count(Id::new("viewer-path")) > 20, named, "{width}");
        }
    }

    fn notes_and_others() -> Option<Window> {
        window(&[("notes.md", parts(&[]), parts(&[20, 50])), ("other.md", parts(&[]), parts(&[40])), ("z.txt", "one\n".into(), "two\n".into())])
    }

    /// Shown as it reads, a comparison starts at its first change, like the code view and the two side by side: it stayed at the
    /// top of the page.
    #[test]
    fn a_comparison_shown_as_it_reads_starts_at_its_first_change() {
        let Some(mut w) = notes_and_others() else { return };
        assert_eq!(w.app.viewer.request.as_ref().map(|r| r.path.as_str()), Some("notes.md"));
        assert_eq!(w.app.viewer.markdown_mode, Some(MarkdownMode::Rendered));
        assert!(w.shows(line_of(20)), "{:?}", w.shown_parts());
        assert_eq!(w.app.viewer.focused_hunk(), Some(0));
        w.step(1);
        assert!(w.shows(line_of(50)), "{:?}", w.shown_parts());
        assert_eq!(w.app.viewer.focused_hunk(), Some(1));

        // Another file, in a page of its own.
        w.pick("other.md");
        assert!(w.shows(line_of(40)) && !w.shows(line_of(50)), "{:?}", w.shown_parts());

        // Back with Shift+F7: at the last change.
        w.step(-1);
        w.step(-1);
        w.settle(|app| app.viewer.request.as_ref().is_some_and(|r| r.path == "notes.md"));
        assert!(w.shows(line_of(50)), "{:?}", w.shown_parts());
        assert_eq!(w.app.viewer.focused_hunk(), Some(1));
    }

    /// The caret is where the change is, though it does not show until it is put somewhere: what is typed goes there, and not to
    /// the start of the file, out of sight.
    #[test]
    fn typing_starts_where_the_page_does() {
        let Some(mut w) = notes_and_others() else { return };
        w.draw(Some(Event::Text("X".into())));
        let text = w.text();
        assert!(text.starts_with("## Part 1\n"), "{}", text.lines().next().unwrap());
        assert_eq!(text.lines().nth(line_of(20)), Some("XWhat part 20 is about, said otherwise."));
    }

    /// At a line asked for, be it a change or not, in a page that is made for it and in one that is there.
    #[test]
    fn a_line_asked_for_shows_in_the_page() {
        let Some(mut w) = notes_and_others() else { return };
        w.pick("z.txt");
        w.app.open_file(1, "other.md".into(), Some(line_of(30) + 1));
        w.settle(|app| app.viewer.request.as_ref().is_some_and(|r| r.path == "other.md"));
        assert!(w.shows(line_of(30)) && !w.shows(line_of(40)), "{:?}", w.shown_parts());
        w.app.open_file(1, "other.md".into(), Some(line_of(10) + 1));
        w.settle(|_| true);
        assert!(w.shows(line_of(10)) && !w.shows(line_of(30)), "{:?}", w.shown_parts());
    }

    /// A tab comes back at the place its page was left at, also one left again before it was read.
    #[test]
    fn a_tab_comes_back_to_its_place_in_the_page() {
        let Some(mut w) = notes_and_others() else { return };
        w.pick("notes.md");
        w.app.pin_preview();
        w.wheel(900.0);
        let left = w.shown_parts();
        assert!(!left.contains(&20) && !left.contains(&1), "{left:?}");
        w.pick("z.txt");
        w.pick("notes.md");
        assert_eq!(w.shown_parts(), left);
        // On the way to it, and away again.
        w.pick("z.txt");
        let tab = w.app.projects[0].viewer_tabs[0].id;
        w.app.activate_viewer_tab(1, tab);
        w.app.drain_events();
        w.pick("z.txt");
        w.pick("notes.md");
        assert_eq!(w.shown_parts(), left);
    }

    /// The way Markdown shows was changed in another tab: this one is at the same line, shown the new way.
    #[test]
    fn a_tab_comes_back_to_its_line_shown_the_other_way() {
        let Some(mut w) = notes_and_others() else { return };
        w.pick("notes.md");
        w.app.pin_preview();
        w.wheel(900.0);
        let top = w.top();
        assert!(top > line_of(20));
        w.pick("other.md");
        w.app.viewer.set_markdown_mode(MarkdownMode::Source);
        w.draw(None);
        w.pick("notes.md");
        assert_eq!((w.app.viewer.markdown_mode, w.top()), (Some(MarkdownMode::Source), top));
        w.app.viewer.canvas.scroll_to_line_top(line_of(45), 0.0);
        w.draw(None);
        w.pick("other.md");
        w.app.viewer.set_markdown_mode(MarkdownMode::Rendered);
        w.draw(None);
        w.pick("notes.md");
        assert_eq!((w.app.viewer.markdown_mode, w.top()), (Some(MarkdownMode::Rendered), line_of(45)));
    }

    /// The text and the page take turns: at the same line, with F7 going on from the same change, and typing in sight.
    #[test]
    fn the_text_goes_on_where_the_page_was_and_the_page_where_the_text_was() {
        let Some(mut w) = window(&[("notes.md", parts(&[]), parts(&[10, 30, 50]))]) else { return };
        w.step(1);
        assert_eq!(w.app.viewer.focused_hunk(), Some(1));
        let top = w.top();
        w.app.viewer.set_markdown_mode(MarkdownMode::Source);
        w.draw(None);
        assert_eq!((w.app.viewer.focused_hunk(), w.top()), (Some(1), top));
        w.app.viewer.canvas.scroll_to_line_top(line_of(40), 0.0);
        w.draw(None);
        w.app.viewer.set_markdown_mode(MarkdownMode::Rendered);
        w.draw(None);
        assert_eq!(w.top(), line_of(40));
        w.draw(Some(Event::Text("X".into())));
        assert_eq!(w.text().lines().nth(line_of(40)), Some("XWhat part 40 is about."));
        assert!(w.shows(line_of(40)), "{:?}", w.shown_parts());
    }

    /// F7 goes on from what shows, once the page was scrolled by hand.
    #[test]
    fn f7_goes_on_from_where_the_page_was_scrolled_to() {
        let Some(mut w) = window(&[("notes.md", parts(&[]), parts(&[10, 30, 50]))]) else { return };
        assert!(w.shows(line_of(10)));
        while !w.shows(line_of(40)) {
            w.wheel(120.0);
        }
        w.step(1);
        assert!(w.shows(line_of(50)), "{:?}", w.shown_parts());
        while !w.shows(line_of(40)) {
            w.wheel(-120.0);
        }
        w.step(-1);
        assert!(w.shows(line_of(30)), "{:?}", w.shown_parts());
        w.step(-1);
        assert!(w.shows(line_of(10)), "{:?}", w.shown_parts());
    }

    /// The rows of a table stand in its first line's place: a change in one further down is where that row is.
    #[test]
    fn a_change_in_a_long_table_shows() {
        let table = |changed: &[usize]| {
            let row = |n: usize| format!("| Row {n} | {} |\n", if changed.contains(&n) { "said otherwise" } else { "as ever" });
            format!("# Table\n\n| Name | Value |\n| --- | --- |\n{}\nThe end.\n", (1..=80).map(row).collect::<String>())
        };
        let Some(mut w) = window(&[("notes.md", table(&[]), table(&[60]))]) else { return };
        assert!(w.shows(3 + 60) && !w.shows(3 + 1));
        // What is typed goes into the row's first cell, not before the bar the row starts with.
        w.draw(Some(Event::Text("X".into())));
        assert_eq!(w.text().lines().nth(3 + 60), Some("| XRow 60 | said otherwise |"));
        // Scrolled by hand, F7 goes from what shows of it, not from its start.
        let Some(mut w) = window(&[("notes.md", table(&[]), table(&[10, 40, 70]))]) else { return };
        assert!(w.shows(3 + 10));
        while !w.shows(3 + 55) {
            w.wheel(60.0);
        }
        w.step(1);
        assert!(w.shows(3 + 70));
        assert_eq!(w.app.viewer.focused_hunk(), Some(2));
        while !w.shows(3 + 50) {
            w.wheel(-60.0);
        }
        w.step(-1);
        assert!(w.shows(3 + 40));
        assert_eq!(w.app.viewer.focused_hunk(), Some(1));
    }

    /// Lines taken away at the end of the file: at its last one.
    #[test]
    fn lines_taken_away_at_the_end_show_there() {
        let text = parts(&[]);
        let kept: String = text.split_inclusive('\n').take(line_of(55) + 1).collect();
        let Some(w) = window(&[("notes.md", text, kept)]) else { return };
        assert!(w.shows(line_of(55)), "{:?}", w.shown_parts());
    }

    /// Beside the text both start at the change, and a file on its own starts at its top.
    #[test]
    fn beside_the_text_and_on_its_own() {
        let Some(mut w) = notes_and_others() else { return };
        w.pick("z.txt");
        w.app.viewer.markdown_views.1 = MarkdownMode::Split;
        w.pick("notes.md");
        assert_eq!(w.app.viewer.markdown_mode, Some(MarkdownMode::Split));
        w.draw_until_shown(20);
        w.step(1);
        w.draw_until_shown(50);

        let Some(mut w) = window(&[("notes.md", parts(&[]), parts(&[])), ("z.txt", "one\n".into(), "two\n".into())]) else { return };
        w.app.open_file(1, "notes.md".into(), None);
        w.settle(|app| app.viewer.request.as_ref().is_some_and(|r| r.path == "notes.md"));
        assert_eq!(w.shown_parts()[0], 1);
        assert!(w.root.join("notes.md").is_file());
    }
}
