//! The middle column: a project's local changes (or a comparison, or a stash), its commit log, or with the setting on,
//! its files (#167).

use std::collections::HashSet;
use std::time::{Duration, Instant};

use super::commit_panel;
use super::components::{self, ListView, ViewState};
use super::file_tree;
use crate::app::branch_actions::side_items;
use crate::app::change_tree::{self, ChangeRow, RowKind};
use crate::app::edits::{can_delete, can_rollback};
use crate::app::listing::{FilesByPlace, Listing, ListingKey, ListingPart};
use crate::app::patch_actions::PatchSource;
use crate::app::project::{CompareCounts, Comparison, ProjectId, ProjectTab};
use crate::app::settings::{AuthorAvatars, LogDetails};
use crate::app::feature_tips::FeatureTip;
use crate::app::files_apart::FileList;
use crate::app::{ids, App, MenuItem, PlatformRequest};
use crate::commit_message::MessageAct;
use crate::canvas::Inclusion;
use crate::core::git::{ChangeKind, Commit, FileChange, IndexShare, LogAuthor};
use crate::core::history::{GitRef, GraphRow, RefKind, RefLabel, RefLabelKind};
use crate::core::history_edits::StashEntry;
use crate::core::lang::l;
use crate::core::lf;
use crate::core::remote::{PullMode, RepoOperation};
use crate::core::util::{date_time_text, relative_text};
use crate::geom::{Color, Point, Rect, Size};
use crate::icons::Icon;
use crate::input::Key;
use crate::paint::{ImageSource, Overflow, Weight};
use crate::text_field::Clipboard;
use crate::platform::Platform;
use crate::text_field::FieldOutcome;
use crate::ui::{Align, Id, Ui};
use crate::layout::Region;
use crate::widgets::{icon_button, splitter, splitter_clicks, Check};

pub fn project_panel(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, rect: Rect) {
    let Some(id) = app.selected else { return };
    let t = ui.theme;
    ui.fill(rect, t.panel);
    let mut area = rect;
    let tabs_rect = area.take_top(t.s(38.0));
    tabs(app, ui, id, tabs_rect);
    ui.hline(area.x, area.y, area.w, t.hairline);
    area.take_top(1.0);
    let comparing = app.project(id).is_some_and(|p| p.comparison.is_some());
    if app.project(id).is_some_and(|p| p.only_folder().is_some()) {
        let strip = area.take_top(t.s(30.0));
        only_folder_strip(app, ui, id, strip);
    }
    match app.tab_on_top(id) {
        Some(ProjectTab::Changes) if comparing => comparison_list(app, vs, ui, platform, id, area),
        Some(ProjectTab::Changes) => changes_list(app, vs, ui, platform, id, area),
        Some(ProjectTab::Log) => log_panel(app, vs, ui, platform, id, area),
        None => ui.clipped(area, |ui| file_tree::file_tree(app, vs, ui, platform, area)),
    }
}

// MARK: - Tabs

/// The top row: the two tabs, and the files' when they are one (#167), then the list's own buttons. With little room it
/// sheds the buttons that have a shortcut elsewhere, least needed first.
fn tabs(app: &mut App, ui: &mut Ui, id: ProjectId, rect: Rect) {
    let t = ui.theme;
    let tab = app.tab_on_top(id);
    let Some(p) = app.project(id) else { return };
    let comparing = p.comparison.is_some();
    let count = if comparing { p.compare_changes.len() } else { p.listed_files().len() };
    let refreshing = p.is_refreshing;
    let mut x = rect.x + t.s(8.0);
    let cy = rect.center().y;
    let (changes, log) = (l("Changes", "变更"), l("Log", "历史"));
    // The window's caption buttons, when this header reaches its top right corner; and the layout button when it is
    // here (#43). The tabs stop short of them, and the list's own buttons get what is left.
    let caption = if app.is_top_right(Region::List) { app.caption_width } else { 0.0 };
    let mut right = rect.right() - t.s(8.0) - caption;
    let hosts = app.hosts_switches(Region::List);
    let tabs_stop = if hosts { right - super::layout_switches::width(app, ui, true) - t.s(4.0) } else { rect.right() };
    ui.push_clip(Rect::new(rect.x, rect.y, (tabs_stop - rect.x).max(0.0), rect.h));
    let (changes_keys, log_keys) = (app.shortcut_label("view.changes"), app.shortcut_label("view.log"));
    // Three tabs stand closer, so that the buttons still fit beside them in a list of the usual width.
    let three = app.settings.tree_in_list;
    let (pad, gap) = if three { (TIGHT_TAB_PAD, 2.0) } else { (TAB_PAD, 4.0) };
    if padded_tab_button(ui, &mut x, cy, &changes, Some(count), &changes_keys, tab == Some(ProjectTab::Changes), pad) {
        app.set_tab(ProjectTab::Changes);
    }
    x += t.s(gap);
    if padded_tab_button(ui, &mut x, cy, &log, None, &log_keys, tab == Some(ProjectTab::Log), pad) {
        app.set_tab(ProjectTab::Log);
    }
    if three {
        x += t.s(gap);
        let keys = app.shortcut_label("view.files");
        if padded_tab_button(ui, &mut x, cy, &l("Files", "文件"), None, &keys, tab.is_none(), pad) {
            app.focus_tree();
        }
    }
    ui.pop_clip();

    let size = Size::new(t.s(26.0), t.s(24.0));
    if hosts {
        right = super::layout_switches::button(app, ui, right, cy, true) - t.s(8.0);
    }
    let room = right - x;
    let wide = |buttons: f32| room >= size.w * buttons + t.s(4.0 * buttons);
    let all = wide(4.0);
    // Where the button for the tests and the images would leave no room for another, the stashes' gives way.
    let tests = all && app.project(id).is_some_and(|p| p.shows_mixed_files()) && (tab == Some(ProjectTab::Changes) || app.settings.log_details != LogDetails::Message);
    let stashes = !tests || comparing || wide(5.0);
    let some = room >= size.w + t.s(8.0);
    let next = |right: &mut f32| {
        *right -= size.w;
        let r = Rect::new(*right, cy - size.h / 2.0, size.w, size.h);
        *right -= t.s(4.0);
        r
    };
    if all && tab.is_some() {
        // The three ways the list can be laid out, one after another; the tooltip names what comes next.
        let (icon, tip) = match app.settings.grouping {
            crate::app::change_tree::Grouping::Directory => (Icon::TextBulletListTree, l("Grouped by folders — click for a flat list", "按目录分组 — 点一下切成平铺")),
            crate::app::change_tree::Grouping::Flat => (Icon::List, l("A flat list — click to group by modules", "平铺列表 — 点一下按模块分组")),
            crate::app::change_tree::Grouping::Module => (Icon::Cube, l("Grouped by modules — click to group by folders", "按模块分组 — 点一下按目录分组")),
        };
        let r = next(&mut right);
        if icon_button(ui, Id::new("tab-grouping"), r, icon, &tip, true, false).clicked {
            app.cycle_grouping();
        }
        // The groups, all closed or all open, beside the way they are grouped.
        let r = next(&mut right);
        if icon_button(ui, Id::new("tab-fold"), r, Icon::ArrowCollapseAll, &l("Close every group", "收起所有分组"), true, false).clicked {
            app.fold_all_groups();
        }
        let r = next(&mut right);
        if icon_button(ui, Id::new("tab-unfold"), r, Icon::ArrowExpandAll, &l("Open every group", "展开所有分组"), true, false).clicked {
            app.unfold_all_groups();
        }
        if tests {
            files_apart_button(app, ui, Id::new("tab-tests"), next(&mut right));
        }
        if tab == Some(ProjectTab::Changes) && stashes {
            let r = next(&mut right);
            if icon_button(ui, Id::new("tab-stashes"), r, Icon::Archive, &l("Stashes…", "Stash 列表…"), true, false).clicked {
                app.show_stashes();
            }
        }
    }
    // Below a docked graph the Log leaves the list of commits to it (#179), and has it here for the older ones.
    if tab == Some(ProjectTab::Log) && app.graph_has_log(id) && (all || room >= size.w * 2.0 + t.s(12.0)) {
        let r = next(&mut right);
        let listed = app.settings.log_list_with_graph;
        let tip = if listed { l("Hide the list of commits: pick them in the Git graph", "收起提交列表：在 Git 树里选提交") } else { l("List the commits here too, older ones included", "在这里也列出提交，包括更早的") };
        if icon_button(ui, Id::new("tab-log-list"), r, Icon::TextBulletListSquare, &tip, true, listed).clicked {
            app.toggle_log_list_with_graph();
        }
    }
    if some {
        // The spinner takes the button's place, so nothing shifts while a refresh runs.
        let r = next(&mut right);
        if refreshing {
            components::spinner(ui, r.center(), t.s(6.0), t.text2);
        } else if icon_button(ui, Id::new("tab-refresh"), r, Icon::ArrowClockwise, &l("Refresh (Ctrl+Alt+Y)", "刷新 (Ctrl+Alt+Y)"), true, false).clicked {
            app.refresh_current();
        }
    }
    if all && tab == Some(ProjectTab::Changes) && !comparing {
        let r = next(&mut right);
        if icon_button(ui, Id::new("tab-rollback"), r, Icon::ArrowUndo, &l("Rollback… (Ctrl+Alt+Z)", "回滚… (Ctrl+Alt+Z)"), app.can_rollback_selection(id), false).clicked {
            let targets = app.selected_changes(id).into_iter().filter(can_rollback).collect();
            app.rollback(targets, id, true);
        }
    }
}

/// The room beside a tab's title (unscaled), and what it is with three of them.
const TAB_PAD: f32 = 9.0;
const TIGHT_TAB_PAD: f32 = 7.0;

/// How wide `padded_tab_button` draws a tab.
fn tab_width(ui: &mut Ui, title: &str, count: Option<usize>, selected: bool, pad: f32) -> f32 {
    let t = ui.theme;
    let font = t.font_w(12.0, if selected { Weight::Semibold } else { Weight::Medium });
    let count_font = t.font_w(10.5, Weight::Semibold);
    let title_w = ui.text_width(title, font).ceil();
    let count_w = count.filter(|c| *c > 0).map(|c| ui.text_width(&c.to_string(), count_font).ceil() + t.s(5.0)).unwrap_or(0.0);
    t.s(pad) * 2.0 + title_w + count_w
}

pub(super) fn tab_button(ui: &mut Ui, x: &mut f32, cy: f32, title: &str, count: Option<usize>, shortcut: &str, selected: bool) -> bool {
    padded_tab_button(ui, x, cy, title, count, shortcut, selected, TAB_PAD)
}

#[allow(clippy::too_many_arguments)]
fn padded_tab_button(ui: &mut Ui, x: &mut f32, cy: f32, title: &str, count: Option<usize>, shortcut: &str, selected: bool, pad: f32) -> bool {
    let t = ui.theme;
    let font = t.font_w(12.0, if selected { Weight::Semibold } else { Weight::Medium });
    let count_font = t.font_w(10.5, Weight::Semibold);
    let title_w = ui.text_width(title, font).ceil();
    let count_text = count.filter(|c| *c > 0).map(|c| c.to_string());
    let count_w = count_text.as_ref().map(|c| ui.text_width(c, count_font).ceil() + t.s(5.0)).unwrap_or(0.0);
    let w = tab_width(ui, title, count, selected, pad);
    let h = t.s(24.0);
    let rect = Rect::new(*x, cy - h / 2.0, w, h);
    let r = ui.interact(Id::new("tab").with(title), rect);
    if selected {
        ui.round(rect, t.s(6.0), t.chip);
    } else if r.hovered {
        ui.round(rect, t.s(6.0), t.hover);
    }
    let tx = rect.x + t.s(pad);
    ui.label_with(Rect::new(tx, rect.y, title_w + 1.0, h), title, font, if selected { t.text } else { t.text2 }, Align::Left, Overflow::Clip);
    if let Some(c) = count_text {
        ui.label_with(
            Rect::new(tx + title_w + t.s(5.0), rect.y, count_w, h),
            &c,
            count_font,
            if selected { t.accent } else { t.text3 },
            Align::Left,
            Overflow::Clip,
        );
    }
    ui.tooltip(&r, &if shortcut.is_empty() { title.to_string() } else { format!("{title} ({shortcut})") });
    *x += w;
    r.clicked
}

// MARK: - Change rows

/// Where a click on a row landed besides selecting it.
#[derive(Default)]
pub(super) struct RowClicks {
    pub chevron: Option<usize>,
    pub tick: Option<usize>,
}

/// One row of a list of changed files: a group, a folder or a file. `directories_from`: a flat list's files say the
/// folder they are in, from this one on. `tick`: the commit tick, where there is something to commit, and whether it
/// stages (the staging-area mode, #35).
#[allow(clippy::too_many_arguments)]
pub(super) fn draw_change_row(
    ui: &mut Ui,
    list: Id,
    row: &ChangeRow,
    index: usize,
    rect: Rect,
    directories_from: Option<&str>,
    tick: Option<(Inclusion, bool)>,
    clicks: &mut RowClicks,
) {
    draw_file_row(ui, list, row, index, rect, directories_from, tick, false, clicks);
}

/// `between_folders`: two folders compared (#146), where a file only one of them has was not deleted or added, and its
/// group says where it is.
#[allow(clippy::too_many_arguments)]
pub(super) fn draw_file_row(
    ui: &mut Ui,
    list: Id,
    row: &ChangeRow,
    index: usize,
    rect: Rect,
    directories_from: Option<&str>,
    tick: Option<(Inclusion, bool)>,
    between_folders: bool,
    clicks: &mut RowClicks,
) {
    let t = ui.theme;
    // Ticking files to commit, not staging them.
    let ticking = matches!(tick, Some((_, false)));
    let cy = rect.center().y;
    let gap = t.s(5.0);
    let mut x = rect.x + row.depth as f32 * t.s(12.0) + t.s(6.0) + gap;
    let right = rect.right() - t.s(14.0);
    let slot = t.s(12.0);
    let chevron = |ui: &mut Ui, x: &mut f32, clicks: &mut RowClicks| {
        let s = t.s(10.0);
        let r = Rect::new(*x, cy - t.s(8.0), slot, t.s(16.0));
        let hit = ui.interact(list.with(("chevron", &row.id)), r.inset(-t.s(2.0)));
        ui.icon(if row.expanded { Icon::ChevronDown } else { Icon::ChevronRight }, r.centered(Size::new(s, s)), if hit.hovered { t.text2 } else { t.text3 });
        if hit.pressed {
            clicks.chevron = Some(index);
        }
        *x += slot + gap;
    };
    let tick = |ui: &mut Ui, x: &mut f32, clicks: &mut RowClicks| {
        if let Some((state, staging)) = tick {
            let r = Rect::new(*x - t.s(3.0), cy - t.s(9.0), t.s(18.0), t.s(18.0));
            let hit = ui.interact(list.with(("tick", &row.id)), r);
            let check = match state {
                Inclusion::On => Check::On,
                Inclusion::Off => Check::Off,
                Inclusion::Mixed => Check::Mixed,
            };
            crate::widgets::draw_checkbox(ui, r, check, true, hit.hovered);
            let tip = match (staging, state != Inclusion::Off) {
                (true, true) => l("Unstage (Space)", "取消暂存 (空格)"),
                (true, false) => l("Stage (Space)", "暂存 (空格)"),
                (false, true) => l("Leave out of the commit (Space)", "不提交 (空格)"),
                (false, false) => l("Include in the commit (Space)", "提交 (空格)"),
            };
            ui.tooltip(&hit, &tip);
            if hit.pressed {
                clicks.tick = Some(index);
            }
            *x += t.s(12.0) + gap;
        }
    };
    match &row.kind {
        RowKind::Repository { title, branch, count } => {
            chevron(ui, &mut x, clicks);
            tick(ui, &mut x, clicks);
            let s = t.s(13.0);
            ui.icon(Icon::Cube, Rect::new(x, cy - s / 2.0, s, s), t.text2);
            x += s + gap;
            let files = if *count == 1 { l("1 file", "1 个文件") } else { lf!("{count} files", "{count} 个文件") };
            let fw = ui.text_width(&files, t.font(11.0)).ceil();
            ui.label_with(Rect::new(right - fw, rect.y, fw + 1.0, rect.h), &files, t.font(11.0), t.text3, Align::Left, Overflow::Clip);
            let end = right - fw - gap;
            let font = t.font_w(12.0, Weight::Semibold);
            let w = ui.text_width(title, font).ceil().min((end - x).max(0.0));
            ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), title, font, t.text, Align::Left, Overflow::EllipsisMiddle);
            x += w + gap;
            if let Some(branch) = branch.as_deref().filter(|_| end - x > t.s(16.0)) {
                ui.label_with(Rect::new(x, rect.y, end - x, rect.h), branch, t.font(11.0), t.text3, Align::Left, Overflow::EllipsisMiddle);
            }
        }
        RowKind::Group { title, count } => {
            chevron(ui, &mut x, clicks);
            tick(ui, &mut x, clicks);
            // A regular weight: the Windows font backend draws a semibold it has no face for twice over, which read as a
            // ghost of the first letters on a long module name.
            let font = t.font(12.0);
            let w = ui.text_width(title, font).ceil().min((right - x).max(0.0));
            ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), title, font, t.text, Align::Left, Overflow::Ellipsis);
            x += w + gap;
            let files = if *count == 1 { l("1 file", "1 个文件") } else { lf!("{count} files", "{count} 个文件") };
            ui.label(Rect::new(x, rect.y, (right - x).max(0.0), rect.h), &files, t.font(11.0), t.text3);
        }
        RowKind::Directory { name, count } => {
            chevron(ui, &mut x, clicks);
            tick(ui, &mut x, clicks);
            let s = t.s(13.0);
            ui.icon(Icon::Folder, Rect::new(x, cy - s / 2.0, s, s), Color::hex(0x7C9CCB));
            x += s + gap;
            let count_text = count.to_string();
            let cw = ui.text_width(&count_text, t.font(10.5)).ceil();
            let font = t.font(12.5);
            let w = ui.text_width(name, font).ceil().min((right - x - cw - gap).max(0.0));
            ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), name, font, t.text2, Align::Left, Overflow::EllipsisMiddle);
            x += w + gap;
            ui.label_with(Rect::new(x, rect.y, cw + 1.0, rect.h), &count_text, t.font(10.5), t.text3, Align::Left, Overflow::Clip);
        }
        RowKind::File(change) => {
            x += slot + gap;
            tick(ui, &mut x, clicks);
            components::file_icon(ui, Rect::new(x, rect.y, t.s(17.0), rect.h), &change.path, 12.0);
            x += t.s(17.0) + gap;
            // The end of the row: the counts and the status letter.
            let letter_w = if between_folders { 0.0 } else { t.s(14.0) };
            if !between_folders {
                ui.label_with(Rect::new(right - letter_w, rect.y, letter_w, rect.h), change.kind.letter(), t.font_w(10.5, Weight::Bold), t.status(Some(change.kind)), Align::Center, Overflow::Clip);
            }
            let stats = components::stat_badge(ui, right - letter_w - t.s(4.0), cy, change.additions, change.deletions, 10.5);
            let end = stats - gap;
            let font = t.font(12.5);
            let name = change.name();
            let w = ui.text_width(name, font).ceil().min((end - x).max(0.0));
            let layout = ui.label_with(Rect::new(x, rect.y, w + 1.0, rect.h), name, font, t.status(Some(change.kind)), Align::Left, Overflow::EllipsisMiddle);
            if change.kind == ChangeKind::Deleted && !between_folders {
                ui.hline(x, cy, layout.size().w, t.status(Some(ChangeKind::Deleted)).alpha(0.7));
            }
            x += w + gap;
            // Ticking files to commit: what `git add` put in the index already shows beside the name (#57).
            if let Some(share) = change.index_share().filter(|_| ticking) {
                let d = t.s(7.0);
                if end - x >= d {
                    let dot = Rect::new(x + t.s(1.0), cy - d / 2.0, d, d);
                    match share {
                        IndexShare::All => {
                            ui.round(dot, d / 2.0, t.added);
                        }
                        IndexShare::Part => {
                            ui.painter.stroke_round_rect(dot.inset(0.75 * t.scale), d / 2.0, 1.5 * t.scale, t.added);
                        }
                    }
                    x += d + t.s(1.0) + gap;
                }
            }
            let directory = directories_from.and_then(|from| change_tree::path_from(&change.path, from).rsplit_once('/')).map_or("", |(d, _)| d);
            if !directory.is_empty() && end - x > t.s(16.0) {
                ui.label_with(Rect::new(x, rect.y, end - x, rect.h), directory, t.font(11.0), t.text3, Align::Left, Overflow::EllipsisMiddle);
            }
        }
    }
}

/// How many authors the Log's author menu names (#58); the search field finds the rest.
const AUTHORS_SHOWN: usize = 30;

/// The Log's author menu (#58): everyone, me, then those who wrote the most of what it lists.
fn log_author_menu(app: &App, id: ProjectId) -> Vec<MenuItem> {
    let Some(p) = app.project(id) else { return Vec::new() };
    let is_picked = |author: &LogAuthor| p.log_author.as_ref().is_some_and(|a| a.is_same(author));
    author_menu(&p.log_authors, p.me.as_ref(), p.log_author.is_none(), is_picked, AUTHORS_SHOWN, move |app, author| {
        if let Some(p) = app.project_mut(id) {
            p.filter_log(author);
        }
    })
}

/// Who changed the files of a comparison, with how many of them (#213).
pub(crate) fn compared_author_menu(app: &App, id: ProjectId) -> Vec<MenuItem> {
    let Some(p) = app.project(id) else { return Vec::new() };
    let is_picked = |author: &LogAuthor| p.compared_author().is_some_and(|a| p.is_same_in_comparison(a, author));
    author_menu(p.compared_authors(), p.me_in_comparison(), p.compared_author().is_none(), is_picked, usize::MAX, move |app, author| app.show_compared_by(author, id))
}

fn author_menu(
    authors: &[LogAuthor],
    me: Option<&LogAuthor>,
    everyone: bool,
    is_picked: impl Fn(&LogAuthor) -> bool,
    shown: usize,
    pick_author: impl Fn(&mut App, Option<LogAuthor>) + Clone + 'static,
) -> Vec<MenuItem> {
    let pick = |author: Option<LogAuthor>| {
        let pick_author = pick_author.clone();
        move |app: &mut App| pick_author(app, author)
    };
    let mut items = vec![MenuItem::new(l("All Authors", "所有作者"), pick(None)).checked(everyone)];
    if let Some(me) = me {
        let label = me.label();
        items.push(MenuItem::separator());
        items.push(MenuItem::new(lf!("Me ({label})", "我（{label}）"), pick(Some(me.clone()))).checked(is_picked(me)));
    }
    items.push(MenuItem::separator());
    if authors.is_empty() {
        items.push(MenuItem::new(l("Reading the authors…", "正在读取作者…"), |_| {}).disabled(true));
    }
    for author in authors.iter().take(shown) {
        let (label, count) = (author.label(), author.commits);
        items.push(MenuItem::new(format!("{label}  ·  {count}"), pick(Some(author.clone()))).checked(is_picked(author)));
    }
    if authors.len() > shown {
        let rest = authors.len() - shown;
        items.push(MenuItem::new(lf!("{rest} more: type a name in the search field", "还有 {rest} 位：在搜索框里输入名字"), |_| {}).disabled(true));
    }
    items
}

/// How many branches of each kind the Log's branch menu names (#73), the most recently changed first.
const BRANCHES_SHOWN: usize = 30;

/// The Log's branch menu (#73): the current branch, every branch, or the branches ticked, one more at each pick.
fn log_branch_menu(app: &App, id: ProjectId, refs: &[GitRef]) -> Vec<MenuItem> {
    let Some(p) = app.project(id) else { return Vec::new() };
    let current = !p.log_all_branches && p.log_refs.is_empty() && p.log_range.is_none();
    let mut items = vec![
        MenuItem::new(l("Current Branch", "当前分支"), move |app| {
            if let Some(p) = app.project_mut(id) {
                (p.log_all_branches, p.log_range) = (false, None);
                p.log_refs.clear();
                p.load_log(true, 0, None);
            }
        })
        .checked(current),
        MenuItem::new(l("All Branches", "所有分支"), move |app| {
            if let Some(p) = app.project_mut(id) {
                (p.log_all_branches, p.log_range) = (true, None);
                p.log_refs.clear();
                p.load_log(true, 0, None);
            }
        })
        .checked(p.log_all_branches),
    ];
    for (kind, title) in [(RefKind::Local, l("Local Branches", "本地分支")), (RefKind::Remote, l("Remote Branches", "远程分支"))] {
        let list: Vec<&GitRef> = refs.iter().filter(|r| r.kind == kind).collect();
        if list.is_empty() {
            continue;
        }
        items.push(MenuItem::separator());
        items.push(MenuItem::new(title, |_| {}).disabled(true));
        for r in list.iter().take(BRANCHES_SHOWN) {
            let name = r.name.clone();
            let ticked = p.log_refs.contains(&r.name);
            items.push(
                MenuItem::new(r.short_name.clone(), move |app| {
                    if let Some(p) = app.project_mut(id) {
                        p.toggle_log_ref(&name);
                    }
                })
                .checked(ticked),
            );
        }
        if list.len() > BRANCHES_SHOWN {
            let rest = list.len() - BRANCHES_SHOWN;
            items.push(MenuItem::new(lf!("{rest} more: Ctrl+click branches in the Git graph", "还有 {rest} 个：在 Git 树的分支列表里按 Ctrl 点选"), |_| {}).disabled(true));
        }
    }
    items
}

/// The file's path (or where it was renamed from); ticking files to commit, also how much of it is staged (#57).
fn row_tip(row: &ChangeRow, ticking: bool) -> String {
    let Some(c) = row.file() else { return String::new() };
    let path = match &c.old_path {
        Some(old) => format!("{old} → {}", c.path),
        None => c.path.clone(),
    };
    match c.index_share().filter(|_| ticking) {
        Some(share) => format!("{path}\n{}", index_share_tip(share)),
        None => path,
    }
}

pub(super) fn index_share_tip(share: IndexShare) -> String {
    match share {
        IndexShare::All => l("Staged", "已暂存（Staged）"),
        IndexShare::Part => l("Partly staged: the working tree has changed since", "部分已暂存（工作区仍有未暂存的新修改）"),
    }
}

/// Sets the tests and the images of the lists apart, or puts them back among the other files: beside a list that has both.
pub(super) fn files_apart_button(app: &mut App, ui: &mut Ui, id: Id, rect: Rect) {
    let on = app.settings.files_apart;
    let tip = if on {
        l("Put tests and images back among the other files", "测试和图片放回其他文件之间")
    } else {
        l("Group tests and images separately, folded", "测试和图片单独分组并折叠")
    };
    app.tips.button(FeatureTip::FilesApart, rect);
    if icon_button(ui, id, rect, Icon::Beaker, &tip, true, on).clicked {
        app.toggle_files_apart();
    }
}

/// ← collapses (or moves to the parent row), → expands, Enter opens; shared by the lists of changed files.
pub(super) fn tree_key(key: Key, row: Option<&ChangeRow>, rows: &[ChangeRow], toggle: impl FnOnce(&ChangeRow)) -> Option<TreeKey> {
    match key {
        Key::Left => {
            let row = row?;
            if row.file().is_none() && row.expanded {
                toggle(row);
            } else if let Some(index) = rows.iter().position(|r| r.id == row.id) {
                if let Some(parent) = rows[..index].iter().rev().find(|r| r.depth < row.depth) {
                    return Some(TreeKey::Select(parent.id.clone()));
                }
            }
            Some(TreeKey::Handled)
        }
        Key::Right => {
            if let Some(row) = row.filter(|r| r.file().is_none() && !r.expanded) {
                toggle(row);
            }
            Some(TreeKey::Handled)
        }
        Key::Enter => match row {
            Some(r) if r.file().is_none() => {
                toggle(r);
                Some(TreeKey::Handled)
            }
            _ => Some(TreeKey::Open),
        },
        _ => None,
    }
}

pub(super) enum TreeKey {
    Handled,
    Select(String),
    Open,
}

pub(super) fn toggle_collapsed(collapsed: &mut HashSet<String>, row: &ChangeRow) {
    if row.file().is_some() {
        return;
    }
    if !collapsed.remove(&row.id) {
        collapsed.insert(row.id.clone());
    }
}

// MARK: - Local changes

fn changes_list(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, id: ProjectId, rect: Rect) {
    let t = ui.theme;
    let mut area = rect;
    let Some(p) = app.project(id) else { return };
    let has_changes = !p.listed().is_empty();
    let show_commit = has_changes || p.amend;
    let column_h = rect.h;

    // The commit box goes at the bottom, or with the list across the window at its right (#43); the list takes what is
    // left.
    if show_commit && app.settings.layout.list_across() {
        let most = (rect.w - 300.0).max(commit_panel::LEAST_WIDTH);
        let w = app.settings.commit_box_width.clamp(commit_panel::LEAST_WIDTH, most).min(area.w);
        let side = area.take_right(w);
        commit_panel::commit_panel(app, vs, ui, platform, id, side, column_h, Some(rect.w));
    } else if show_commit {
        let h = commit_panel::height(app, ui, id, column_h);
        let bottom = area.take_bottom(h.min(area.h));
        commit_panel::commit_panel(app, vs, ui, platform, id, bottom, column_h, None);
    }
    let left_out = app.project(id).map_or(0, |p| p.left_out());
    if left_out > 0 {
        let text = if left_out == 1 {
            l("1 more change outside this folder", "这个文件夹之外还有 1 个改动")
        } else {
            lf!("{left_out} more changes outside this folder", "这个文件夹之外还有 {left_out} 个改动")
        };
        let row = area.take_bottom(t.s(LEFT_OUT_ROW).min(area.h));
        left_out_row(app, ui, id, row, &text, false);
    }
    let Some(p) = app.project(id) else { return };
    let operation = p.status.operation;
    let conflicts = p.status.conflict_count();
    let has_sync_bar = operation.is_none() && p.status.upstream.is_some() && (p.status.ahead > 0 || p.status.behind > 0);
    // What the banner's link shows when clicked (#195); there is none when every file is in conflict.
    let link = (conflicts > 0 && conflicts < p.listed().len()).then(|| {
        if p.shows_only_conflicts() {
            let count = p.listed_files().len();
            lf!("Show all {count} files", "显示全部 {count} 个文件")
        } else {
            l("Show only conflicts", "只看冲突")
        }
    });
    // Not over the commit box, in a list too low for more than that.
    let mut banner = |app: &mut App, ui: &mut Ui, h: f32, draw: &dyn Fn(&mut App, &mut Ui, Rect)| {
        if area.h >= h {
            let rect = area.take_top(h).inset_by(t.s(8.0), t.s(8.0), t.s(8.0), 0.0);
            draw(app, ui, rect);
        }
    };
    // Conflicts without an operation: a stash brought back, or a squashed merge.
    if operation.is_some() || conflicts > 0 {
        let h = t.s(if link.is_some() { 69.0 } else { 52.0 });
        banner(app, ui, h, &|app, ui, rect| operation_banner(app, ui, id, operation, link.as_deref(), rect));
    }
    if has_sync_bar {
        banner(app, ui, t.s(42.0), &|app, ui, rect| sync_bar(app, ui, id, rect));
    }
    let Some(p) = app.project(id) else { return };
    if p.listed().len() > 8 || !p.filter.text.is_empty() {
        let row = area.take_top(t.s(36.0));
        let field = Rect::new(row.x + t.s(8.0), row.y + t.s(8.0), row.w - t.s(16.0), t.s(26.0));
        if let Some(p) = app.project_mut(id) {
            let (outcome, toggled) = components::file_filter_field(ui, platform, Id::new("changes-filter").with(id), field, &mut p.filter, p.filters_by_pattern);
            if matches!(outcome, FieldOutcome::Submit | FieldOutcome::Cancel) {
                if outcome == FieldOutcome::Cancel {
                    p.filter.set_text("");
                }
                app.focus_request = Some(ids::list());
            }
            if toggled {
                app.toggle_pattern_filter();
            }
        }
    }
    forget_search_folding(app, id);
    let Some(p) = app.project(id) else { return };
    if let (Some(message), false) = (&p.error_message, has_changes) {
        components::empty_state(ui, area, Icon::Warning, &l("Could not read repository", "无法读取仓库"), message);
        return;
    }
    if !has_changes {
        if p.has_loaded {
            components::empty_state(
                ui,
                area,
                Icon::CheckmarkCircle,
                &if p.narrows_changes() { l("No changes in this folder", "这个文件夹里没有改动") } else { l("Working tree clean", "工作区很干净") },
                &match app.shortcut_label("view.log") {
                    keys if keys.is_empty() => l("Nothing to compare.", "没有改动。"),
                    keys => lf!("Nothing to compare. Press {keys} to browse history.", "没有改动。按 {keys} 查看提交历史。"),
                },
            );
        }
        return;
    }
    let list_id = ids::list();
    let from = p.listed_from().to_string();
    let mut key = listing_key(app, id, p.listed_version(), FileList::Changes, &from);
    key.parts[0].only_conflicts = p.shows_only_conflicts();
    let files_apart = key.parts[0].files_apart;
    let shown = p.shown();
    let listing = vs.listing(list_id.with(("changes", id)), key, |key| file_listing(&shown, key, true));
    let rows = &listing.rows;
    if rows.is_empty() {
        components::no_file_matches(ui, area, &p.file_filter());
        return;
    }
    // A row's tick: a file's own, or for a folder or group whether all, some or none of the files under it go in.
    let tick = |row: &ChangeRow| match row.file() {
        Some(file) => p.inclusion(file),
        None => listing.files[0].inclusion(Some(&row.id), &shown, |c| p.inclusion(c)),
    };
    let selected = p.selected_change_id.clone();
    let multi = p.selected_change_ids.clone();
    let flat = app.settings.flat_list;
    let staging = p.staging();
    let mut clicks = RowClicks::default();
    let row_h = t.s(24.0);
    let view = ListView::new(list_id, area, row_h, &listing.ids, selected.as_deref()).multi(&multi).draggable().steady();
    let result = components::list(ui, vs.list(list_id.with(("changes", id))), view, |ui, i, r, _, _| {
        draw_change_row(ui, list_id, &rows[i], i, r, flat.then_some(from.as_str()), Some((tick(&rows[i]), staging)), &mut clicks);
    });
    hover_tip(ui, vs, area, row_h, rows, list_id.with(("changes", id)), !staging);

    let mut selection_changed = false;
    if let Some(p) = app.project_mut(id) {
        if let Some(set) = result.multi.clone() {
            p.selected_change_ids = set;
        }
        if let Some(sel) = result.select.clone() {
            selection_changed = p.selected_change_id != sel;
            p.selected_change_id = sel;
        }
        if let Some(i) = clicks.chevron {
            p.toggle_fold(&rows[i], FileList::Changes);
        }
    }
    if let Some(i) = clicks.tick {
        // A partly ticked file or folder becomes wholly ticked, as a mixed checkbox does.
        let files = change_tree::files_for(&HashSet::from([rows[i].id.clone()]), app.visible_changes(id), files_apart);
        if let Some(p) = app.project(id) {
            if !files.is_empty() {
                let all_on = files.iter().all(|f| p.inclusion(f) == Inclusion::On);
                app.set_ticked(vec![(id, files)], !all_on);
            }
        }
    }
    if selection_changed {
        app.change_selection_changed(id);
    }
    if result.select.is_some() {
        // The row already selected too: a file at a commit (#119) makes way for it.
        app.picked_in_list(id);
    }
    if let Some(i) = result.drag {
        app.drag_changes(&rows[i].id, id);
    }
    if let Some(i) = result.double_clicked {
        // A file's row: its tab is kept open (#120), and the diff takes the keyboard.
        if rows[i].file().is_some() {
            app.pin_preview();
            app.focus_viewer();
        } else if let Some(p) = app.project_mut(id) {
            p.toggle_fold(&rows[i], FileList::Changes);
        }
    }
    if let Some((i, at)) = result.menu {
        let items = change_menu(app, id, &rows[i]);
        app.open_menu(at, items);
    }
    if let Some((key, mods, index)) = result.key {
        if !mods.none() {
            return;
        }
        let row = index.map(|i| &rows[i]);
        let handled = match key {
            Key::Escape => {
                let had = app.project(id).is_some_and(|p| !p.filter.text.is_empty());
                let only_conflicts = app.project(id).is_some_and(|p| p.shows_only_conflicts());
                if had {
                    if let Some(p) = app.project_mut(id) {
                        p.filter.set_text("");
                    }
                } else if only_conflicts {
                    app.show_only_conflicts(false, id);
                }
                had || only_conflicts
            }
            // Backspace and Delete: new files go to the Recycle Bin.
            Key::Backspace => {
                app.delete_in_context();
                true
            }
            // Space ticks or unticks the selection for the commit, as in the IDE.
            Key::Space => {
                app.toggle_included_selection(id);
                true
            }
            _ => {
                let Some(p) = app.project_mut(id) else { return };
                match tree_key(key, row, rows, |row| p.toggle_fold(row, FileList::Changes)) {
                    Some(TreeKey::Select(s)) => {
                        p.selected_change_id = Some(s);
                        app.change_selection_changed(id);
                        true
                    }
                    Some(TreeKey::Open) => {
                        app.focus_viewer();
                        true
                    }
                    Some(TreeKey::Handled) => true,
                    None => false,
                }
            }
        };
        if handled {
            ui.consume();
        }
    }
}

/// What one repository's list is made from: files of the value numbered `version`.
/// `from`: the folder its rows start at.
fn listing_key(app: &App, id: ProjectId, version: u64, list: FileList, from: &str) -> ListingKey {
    let p = app.project(id);
    let apart = p.map(|p| p.apart_in(list)).unwrap_or_default();
    let part = ListingPart {
        project: id,
        version,
        staging: p.is_some_and(|p| p.staging()),
        title: String::new(),
        collapsed: apart.collapsed,
        from: from.to_string(),
        only_conflicts: false,
        files_apart: apart.is_on,
    };
    ListingKey {
        parts: vec![part],
        flat: app.settings.grouping.is_flat(),
        grouping: app.settings.grouping,
        filter: p.filter(|_| list != FileList::Commit).map(|p| p.file_filter()).unwrap_or_default(),
        folded: HashSet::new(),
        chinese: crate::core::lang::is_chinese(),
    }
}

fn file_listing(changes: &[FileChange], key: &ListingKey, split: bool) -> Listing {
    let part = &key.parts[0];
    let rows = change_tree::rows_from(&part.from, changes, key.grouping, &part.collapsed, &key.filter, split, part.files_apart);
    Listing::new(rows, vec![FilesByPlace::new(changes, &key.filter, split, &part.from, part.files_apart)])
}

/// A tooltip for the row under the pointer (the file's path, or where it was renamed from).
/// `ticking`: the list ticks files to commit, so a staged file says so.
pub(super) fn hover_tip(ui: &mut Ui, vs: &mut ViewState, area: Rect, row_h: f32, rows: &[ChangeRow], memory: Id, ticking: bool) {
    let m = ui.mouse();
    if !area.contains(m) {
        return;
    }
    let t = ui.theme;
    let offset = vs.list(memory).scroll.offset;
    let i = ((m.y - area.y + offset - t.s(components::LIST_PAD)) / row_h).floor();
    if i < 0.0 {
        return;
    }
    let Some(row) = rows.get(i as usize) else { return };
    let tip = row_tip(row, ticking);
    if tip.is_empty() {
        return;
    }
    let y = area.y + t.s(components::LIST_PAD) + i * row_h - offset;
    let r = crate::ui::Response { id: ids::list().with(("row", &row.id)), rect: Rect::new(area.x, y, area.w, row_h), hovered: ui.is_hovered(ids::list().with(("row", &row.id))), ..Default::default() };
    ui.tooltip(&r, &tip);
}

/// "Rollback…" and "Delete…" for whatever the menu applies to: the selection if the row is in it, else the row.
fn add_edit_items(app: &App, id: ProjectId, row: &ChangeRow, items: &mut Vec<MenuItem>) {
    let targets = app.edit_targets(&row.id, id);
    let rollback: Vec<FileChange> = targets.iter().filter(|c| can_rollback(c)).cloned().collect();
    let delete: Vec<FileChange> = targets.iter().filter(|c| can_delete(c)).cloned().collect();
    if !rollback.is_empty() {
        let n = rollback.len();
        let title = if n == 1 { l("Rollback…", "回滚…") } else { lf!("Rollback {n} Files…", "回滚 {n} 个文件…") };
        items.push(MenuItem::new(title, move |app| app.rollback(rollback, id, true)).shortcut("Ctrl+Alt+Z"));
    }
    if !delete.is_empty() {
        let n = delete.len();
        let title = if n == 1 { l("Delete…", "删除…") } else { lf!("Delete {n} Files…", "删除 {n} 个文件…") };
        items.push(MenuItem::new(title, move |app| app.delete(delete, id, true)).shortcut("Delete"));
    }
    if !items.is_empty() {
        items.push(MenuItem::separator());
    }
}

/// "Add to .gitignore" and "Add to .git/info/exclude" for the untracked files and folders the menu applies to.
fn add_ignore_items(app: &App, id: ProjectId, row: &ChangeRow, items: &mut Vec<MenuItem>) {
    let ignore = app.ignore_menu_items(app.ignore_targets(&row.id, id), id);
    if !ignore.is_empty() {
        items.extend(ignore);
        items.push(MenuItem::separator());
    }
}

/// "Create Patch…" and "Copy as Patch" (#141) for whatever the menu applies to.
pub(super) fn add_patch_items(app: &App, id: ProjectId, changes: Vec<FileChange>, items: &mut Vec<MenuItem>) {
    let source = PatchSource::Changes(changes);
    if source.count() > 0 {
        items.extend(app.patch_items(source, id));
        items.push(MenuItem::separator());
    }
}

pub(super) fn reveal_items(app: &App, id: ProjectId, path: &str, items: &mut Vec<MenuItem>) {
    let Some(p) = app.project(id) else { return };
    let full = crate::core::diff::join_repo_path(&p.url, path);
    // On another computer (#13): no editor or file manager here can open it.
    if !crate::core::ssh::is_remote(&p.url) {
        items.push(app.open_in_editor_item(&p.url, path));
        items.push(MenuItem::new(l("Reveal in File Explorer", "在资源管理器中显示"), move |app| app.requests.push(PlatformRequest::Reveal(full))));
    }
    items.extend(crate::app::copy_path_items(vec![path.to_string()], p.url.clone()));
}

fn change_menu(app: &mut App, id: ProjectId, row: &ChangeRow) -> Vec<MenuItem> {
    let mut items = Vec::new();
    let row_id = row.id.clone();
    if let Some(file) = row.file().filter(|f| f.kind == ChangeKind::Conflicted) {
        let r = row_id.clone();
        items.push(MenuItem::new(l("Resolve…", "解决冲突…"), move |app| {
            if let Some(p) = app.project_mut(id) {
                p.selected_change_id = Some(r);
            }
            app.change_selection_changed(id);
            app.focus_viewer();
        }));
        let path = file.path.clone();
        items.push(MenuItem::new(l("Mark as Resolved", "标记为已解决"), move |app| app.mark_resolved(path, id)));
        items.push(MenuItem::separator());
        items.extend(side_items(file, id));
        items.push(MenuItem::separator());
        reveal_items(app, id, &file.path, &mut items);
        return items;
    }
    if let Some(file) = row.file() {
        let r = row_id.clone();
        items.push(
            MenuItem::new(l("Show Diff", "查看差异"), move |app| {
                if let Some(p) = app.project_mut(id) {
                    p.selected_change_id = Some(r);
                }
                app.change_selection_changed(id);
                app.focus_viewer();
            })
            .shortcut("Ctrl+D"),
        );
        if !matches!(file.kind, ChangeKind::Untracked | ChangeKind::Added) {
            let path = file.path.clone();
            items.push(MenuItem::new(l("Show History", "查看历史"), move |app| app.show_history_of_path(&path, id)));
        }
        app.add_codex_item(&mut items, &file.path, id);
        items.push(MenuItem::separator());
        // Added since it was in conflict, which git takes for resolved: until the merge is done, that can be changed.
        if file.conflict.is_some() {
            items.extend(side_items(file, id));
            items.push(MenuItem::separator());
        }
        let mut edits = Vec::new();
        add_edit_items(app, id, row, &mut edits);
        items.extend(edits);
        add_ignore_items(app, id, row, &mut items);
        add_patch_items(app, id, app.edit_targets(&row.id, id), &mut items);
        reveal_items(app, id, &file.path, &mut items);
    } else {
        add_edit_items(app, id, row, &mut items);
        add_ignore_items(app, id, row, &mut items);
        add_patch_items(app, id, app.edit_targets(&row.id, id), &mut items);
        let r = row.clone();
        items.push(MenuItem::new(if row.expanded { l("Collapse", "折叠") } else { l("Expand", "展开") }, move |app| {
            if let Some(p) = app.project_mut(id) {
                p.toggle_fold(&r, FileList::Changes);
            }
        }));
        items.push(MenuItem::new(l("Expand All", "全部展开"), move |app| {
            if let Some(p) = app.project_mut(id) {
                p.unfold_all(FileList::Changes);
            }
        }));
        if let Some(only) = row.folder().and_then(|folder| app.only_folder_item(id, folder)) {
            items.push(MenuItem::separator());
            items.push(only);
        }
    }
    items
}

// MARK: - Banners

/// A small button inside a banner.
#[allow(clippy::too_many_arguments)]
fn banner_button(ui: &mut Ui, id: Id, x: f32, cy: f32, title: &str, prominent: bool, enabled: bool, tip: &str) -> (bool, f32) {
    let t = ui.theme;
    let font = t.font_w(11.0, Weight::Semibold);
    let w = ui.text_width(title, font).ceil() + t.s(18.0);
    let h = t.s(22.0);
    let rect = Rect::new(x, cy - h / 2.0, w, h);
    let r = ui.interact(id, rect);
    let fill = if prominent {
        t.accent.alpha(if r.hovered && enabled { 0.85 } else { 1.0 })
    } else {
        t.text.alpha(if r.hovered && enabled { 0.16 } else { 0.09 })
    };
    let alpha = if enabled { 1.0 } else { 0.45 };
    ui.round(rect, t.s(6.0), fill.alpha(alpha));
    ui.label_with(rect, title, font, (if prominent { t.on_accent } else { t.text }).alpha(alpha), Align::Center, Overflow::Clip);
    ui.tooltip(&r, tip);
    (r.clicked && enabled, w)
}

fn banner_width(ui: &mut Ui, title: &str) -> f32 {
    let t = ui.theme;
    ui.text_width(title, t.font_w(11.0, Weight::Semibold)).ceil() + t.s(18.0)
}

/// How far the branch is from its upstream, at the top of the Changes list (#35) and of the Log (#61): commits to push,
/// commits to pull (as of the last fetch), and the buttons for each. Shown only while there is something to do. Pull is
/// there whenever the bar is: whether there is something to pull, only a fetch can tell (#171).
fn sync_bar(app: &mut App, ui: &mut Ui, id: ProjectId, rect: Rect) {
    let t = ui.theme;
    let Some(p) = app.project(id) else { return };
    let (ahead, behind) = (p.status.ahead, p.status.behind);
    let upstream = p.status.upstream.clone().unwrap_or_default();
    let busy = p.activity.is_some();
    ui.round(rect, t.s(8.0), t.chip);
    let cy = rect.center().y;
    let icon = t.s(12.0);
    let mut x = rect.x + t.s(10.0);
    ui.icon(Icon::Branch, Rect::new(x, cy - icon / 2.0, icon, icon), t.text3);
    x += icon + t.s(8.0);
    // Buttons from the right.
    let mut right = rect.right() - t.s(10.0);
    if ahead > 0 {
        let push = l("Push", "推送");
        right -= banner_width(ui, &push);
        if banner_button(ui, Id::new("sync-push"), right, cy, &push, true, !busy, "").0 {
            app.push_from_panel(id);
            return;
        }
        right -= t.s(6.0);
    }
    let pull = l("Pull", "拉取");
    right -= banner_width(ui, &pull);
    let tip = if behind == 0 { l("Fetches, and pulls what is new", "先获取，有新提交就拉取") } else { String::new() };
    if banner_button(ui, Id::new("sync-pull"), right, cy, &pull, ahead == 0, !busy, &tip).0 {
        app.pull_project(id, PullMode::Configured, false);
        return;
    }
    right -= t.s(6.0);
    // "↑2 to push  ↓1 to pull", then the upstream as far as there is room.
    let bold = t.font_w(11.5, Weight::Semibold);
    let mut counts = Vec::new();
    if ahead > 0 {
        counts.push(lf!("↑{ahead} to push", "↑{ahead} 待推送"));
    }
    if behind > 0 {
        counts.push(lf!("↓{behind} to pull", "↓{behind} 待拉取"));
    }
    let counts = counts.join("  ");
    let room = (right - x).max(0.0);
    let cw = ui.text_width(&counts, bold).ceil().min(room);
    ui.label_with(Rect::new(x, rect.y, cw + 1.0, rect.h), &counts, bold, t.text, Align::Left, Overflow::Ellipsis);
    x += cw + t.s(8.0);
    if right - x > t.s(24.0) {
        ui.label_with(Rect::new(x, rect.y, right - x, rect.h), &upstream, t.font(11.0), t.text3, Align::Left, Overflow::Ellipsis);
    }
    let r = ui.interact(Id::new("sync-bar-text").with(id), Rect::new(rect.x, rect.y, (right - rect.x).max(0.0), rect.h));
    ui.tooltip(&r, &lf!("Compared with {upstream} as of the last fetch", "与 {upstream} 比较，以上次获取为准"));
}

/// Over the Changes list while git is in the middle of a merge or rebase, or files are in conflict without one: how many
/// still are, the `link` to those alone in the list (#195), and the way out either side (Continue, or Abort back to the
/// start).
fn operation_banner(app: &mut App, ui: &mut Ui, id: ProjectId, operation: Option<RepoOperation>, link: Option<&str>, rect: Rect) {
    let t = ui.theme;
    let Some(p) = app.project(id) else { return };
    let conflicts = p.status.conflict_count();
    let busy = p.activity.is_some();
    let tint = if conflicts > 0 { Color::hex(0xF0A030) } else { t.added };
    ui.round(rect, t.s(8.0), tint.alpha(0.13));
    let icon = t.s(13.0);
    let x = rect.x + t.s(10.0);
    ui.icon(if conflicts > 0 { Icon::Warning } else { Icon::CheckmarkCircle }, Rect::new(x, rect.center().y - icon / 2.0, icon, icon), tint);
    let detail = if conflicts > 0 {
        if conflicts == 1 {
            l("1 file in conflict · open it to pick a side", "1 个文件有冲突 · 打开它选择保留哪一边")
        } else {
            lf!("{conflicts} files in conflict · open each to pick a side", "{conflicts} 个文件有冲突 · 逐个打开选择保留哪一边")
        }
    } else if operation == Some(RepoOperation::Merge) {
        l("All resolved · commit to finish the merge", "冲突已全部解决 · 提交即可完成合并")
    } else {
        l("All resolved · continue", "冲突已全部解决 · 可以继续")
    };
    // Buttons from the right.
    let cy = rect.center().y;
    let mut right = rect.right() - t.s(10.0);
    if operation.is_some() {
        let abort = l("Abort", "中止");
        let w = banner_width(ui, &abort);
        right -= w;
        if banner_button(ui, Id::new("op-abort"), right, cy, &abort, false, !busy, "").0 {
            app.abort_operation_in(id);
            return;
        }
    }
    if operation.is_some_and(|o| o != RepoOperation::Merge) {
        let skip = l("Skip", "跳过");
        let w = banner_width(ui, &skip);
        right -= w + t.s(6.0);
        if banner_button(ui, Id::new("op-skip"), right, cy, &skip, false, !busy, &l("Leave out the commit it stopped at, and go on", "略过停下的这个提交，继续后面的")).0 {
            app.skip_operation_in(id, false);
            return;
        }
        let cont = l("Continue", "继续");
        let w = banner_width(ui, &cont);
        right -= w + t.s(6.0);
        if banner_button(ui, Id::new("op-continue"), right, cy, &cont, true, conflicts == 0 && !busy, "").0 {
            app.continue_operation_in(id);
            return;
        }
    }
    let tx = x + icon + t.s(8.0);
    let tw = (right - t.s(6.0) - tx).max(0.0);
    let title = operation.map_or_else(|| l("Unresolved conflicts", "有冲突没有解决"), |o| o.title());
    ui.label(Rect::new(tx, rect.y + t.s(6.0), tw, t.s(16.0)), &title, t.font_w(11.5, Weight::Semibold), t.text);
    ui.label(Rect::new(tx, rect.y + t.s(23.0), tw, t.s(15.0)), &detail, t.font(10.5), t.text2);
    // On a line of its own, which the buttons leave no room for beside them.
    let Some(link) = link else { return };
    let font = t.font_w(10.5, Weight::Medium);
    let room = (rect.right() - t.s(10.0) - tx).max(0.0);
    let at = Rect::new(tx, rect.y + t.s(40.0), ui.text_width(link, font).ceil().min(room), t.s(15.0));
    let r = ui.interact(Id::new("only-conflicts").with(id), at);
    ui.label(at, link, font, t.accent);
    if r.hovered {
        ui.hline(at.x, at.bottom() - 1.0, at.w, t.accent);
    }
    if r.clicked {
        let only = app.project(id).is_some_and(|p| p.shows_only_conflicts());
        app.show_only_conflicts(!only, id);
    }
}

const LEFT_OUT_ROW: f32 = 28.0;

/// Below a list that leaves out what is not in the folder its project is narrowed to: how much there is, which a click
/// shows with the rest. For a commit's files that is only that commit.
fn left_out_row(app: &mut App, ui: &mut Ui, id: ProjectId, rect: Rect, text: &str, of_commit: bool) {
    let t = ui.theme;
    ui.hline(rect.x, rect.y, rect.w, t.hairline);
    let r = ui.interact(Id::new("left-out").with((id, of_commit)), rect);
    if r.hovered {
        ui.fill(rect.inset_by(0.0, 1.0, 0.0, 0.0), t.hover);
    }
    let color = if r.hovered { t.text } else { t.text2 };
    let s = t.s(10.0);
    let arrow = Rect::new(rect.right() - t.s(12.0) - s, rect.center().y - s / 2.0, s, s);
    ui.icon(Icon::ChevronRight, arrow, color);
    let x = rect.x + t.s(14.0);
    ui.label_with(Rect::new(x, rect.y, (arrow.x - t.s(6.0) - x).max(0.0), rect.h), text, t.font(11.5), color, Align::Left, Overflow::EllipsisMiddle);
    if of_commit {
        ui.tooltip(&r, &l("Show everything the commit changed", "显示这个提交改动的所有文件"));
    } else {
        ui.tooltip(&r, &l("Show Whole Repository", "显示整个仓库"));
    }
    if r.clicked && of_commit {
        app.show_whole_commit(id);
    } else if r.clicked {
        app.show_whole_repository(id);
    }
}

/// Under the tabs, the folder the project is narrowed to: a click has the folders around it, ✕ shows the whole
/// repository. Beside it, that the list on top is not narrowed.
fn only_folder_strip(app: &mut App, ui: &mut Ui, id: ProjectId, rect: Rect) {
    let t = ui.theme;
    let Some(folder) = app.project(id).and_then(|p| p.only_folder()).map(str::to_string) else { return };
    let narrowed = app.list_is_narrowed(id);
    let why = l(
        "A merge or rebase in progress, a stash, and the commits of a comparison or a push are the whole repository's",
        "正在进行的合并或变基、Stash，以及比较和推送的提交，都是整个仓库的",
    );
    let tip = if narrowed { folder.clone() } else { format!("{folder}\n{why}") };
    // The other's words first: the chip gets what they leave.
    let note = l("The whole repository's here", "这里显示的是整个仓库");
    let font = t.font(11.0);
    let note_w = if narrowed { 0.0 } else { ui.text_width(&note, font).ceil() + t.s(8.0) };
    let room = Rect::new(rect.x, rect.y + t.s(4.0), (rect.w - note_w).max(rect.w / 2.0), rect.h - t.s(4.0));
    let (chip, hit) = chip(ui, Id::new("only-folder"), room, Icon::Folder, &lf!("Only {folder}", "只看 {folder}"), &tip, &l("Show Whole Repository", "显示整个仓库"), !narrowed);
    if !narrowed {
        let x = chip.right() + t.s(8.0);
        let label = Rect::new(x, room.y, (rect.right() - t.s(8.0) - x).max(0.0), room.h);
        ui.label_with(label, &note, font, t.text3, Align::Left, Overflow::Ellipsis);
        let r = ui.interact(Id::new("only-folder-note"), label);
        ui.tooltip(&r, &why);
    }
    match hit {
        Some(ChipHit::Clear) => app.show_whole_repository(id),
        Some(ChipHit::Text) => {
            let items = app.wider_folders_menu(id);
            app.open_menu(Point::new(chip.x, chip.bottom() + t.s(3.0)), items);
        }
        None => {}
    }
}

/// What of a chip was clicked.
enum ChipHit {
    Text,
    Clear,
}

/// A filter the list is under, with ✕ to drop it: the branch the Log lists, or the file whose history it lists.
/// Returns true when ✕ was clicked.
fn filter_chip(ui: &mut Ui, id: Id, rect: Rect, icon: Icon, text: &str, tip: &str, clear_tip: &str) -> bool {
    matches!(chip(ui, id, rect, icon, text, tip, clear_tip, false).1, Some(ChipHit::Clear))
}

/// The chip itself and where it is. `idle`: in the list's own greys, as what it says does not go for the list on top.
#[allow(clippy::too_many_arguments)]
fn chip(ui: &mut Ui, id: Id, rect: Rect, icon: Icon, text: &str, tip: &str, clear_tip: &str, idle: bool) -> (Rect, Option<ChipHit>) {
    let t = ui.theme;
    let (fill, color) = if idle { (t.chip, t.text2) } else { (t.selection, t.accent) };
    let font = t.font_w(11.5, Weight::Medium);
    let h = t.s(22.0);
    let x = rect.x + t.s(10.0);
    let max_w = rect.w - t.s(20.0);
    let text_w = ui.text_width(text, font).ceil().min(max_w - t.s(48.0)).max(t.s(20.0));
    let w = (t.s(8.0) + t.s(11.0) + t.s(5.0) + text_w + t.s(5.0) + t.s(14.0) + t.s(6.0)).min(max_w);
    let chip = Rect::new(x, rect.center().y - h / 2.0, w, h);
    let r = ui.interact(id, chip);
    ui.round(chip, h / 2.0, fill);
    let mut cx = chip.x + t.s(8.0);
    let s = t.s(11.0);
    ui.icon(icon, Rect::new(cx, chip.center().y - s / 2.0, s, s), color);
    cx += s + t.s(5.0);
    ui.label_with(Rect::new(cx, chip.y, text_w, h), text, font, color, Align::Left, Overflow::EllipsisMiddle);
    cx += text_w + t.s(3.0);
    let close = Rect::new(cx, chip.center().y - t.s(8.0), t.s(16.0), t.s(16.0));
    let c = ui.interact(id.with("clear"), close);
    if c.hovered {
        ui.round(close, t.s(8.0), color.alpha(0.15));
    }
    ui.icon(Icon::Dismiss, close.inset(t.s(3.5)), color);
    ui.tooltip(&c, clear_tip);
    if !c.hovered {
        ui.tooltip(&r, tip);
    }
    let hit = if c.clicked { Some(ChipHit::Clear) } else { (r.clicked && !c.hovered).then_some(ChipHit::Text) };
    (chip, hit)
}

fn short(hash: &str) -> String {
    hash.chars().take(7).collect()
}

/// What the two sides of a comparison say of their own commits (#37), the newer side first.
fn count_texts(sides: &(String, String), counts: CompareCounts) -> [String; 2] {
    let (up, newer) = (counts.newer, &sides.0);
    let (down, older) = (counts.older, &sides.1);
    [lf!("↑{up} only on {newer}", "↑{up} 只在 {newer} 上"), lf!("↓{down} only on {older}", "↓{down} 只在 {older} 上")]
}

const PILL_LINE: f32 = 22.0;

/// How much height `count_pills` takes in a row `width` wide: a second line where the two do not fit beside each other.
fn count_pills_height(ui: &mut Ui, sides: &(String, String), counts: CompareCounts, width: f32) -> f32 {
    let t = ui.theme;
    let font = t.font_w(11.0, Weight::Semibold);
    let natural: f32 = count_texts(sides, counts).iter().map(|text| ui.text_width(text, font).ceil() + t.s(14.0)).sum();
    t.s(PILL_LINE) * if natural + t.s(6.0) <= width { 1.0 } else { 2.0 }
}

/// "↑5 only on feature  ↓3 only on main": how many commits each side of a comparison has that the other does not
/// (#37), in `row`, `count_pills_height` high. `picked` is the side the Log lists, if it does. Returns the side clicked.
fn count_pills(ui: &mut Ui, key: &str, row: Rect, sides: &(String, String), counts: CompareCounts, picked: Option<bool>) -> Option<bool> {
    let t = ui.theme;
    let font = t.font_w(11.0, Weight::Semibold);
    let h = t.s(20.0);
    let line = t.s(PILL_LINE);
    let pills = [(true, counts.newer, &sides.0, &sides.1), (false, counts.older, &sides.1, &sides.0)];
    let texts = count_texts(sides, counts);
    let two_lines = row.h > line * 1.5;
    let mut x = row.x;
    let mut clicked = None;
    for (i, (newer, n, title, other)) in pills.iter().enumerate() {
        let w = (ui.text_width(&texts[i], font).ceil() + t.s(14.0)).min(row.w);
        let y = row.y + if two_lines { line * i as f32 } else { 0.0 };
        let pill = Rect::new(x, y + (line - h) / 2.0, w, h);
        let r = ui.interact(Id::new(key).with(i), pill);
        let is_picked = picked == Some(*newer);
        let fill = if is_picked { t.accent } else if r.hovered { t.hover } else { t.window.alpha(0.7) };
        ui.round(pill, h / 2.0, fill);
        let color = if is_picked { t.on_accent } else if *n == 0 { t.text3 } else { t.accent };
        ui.label_with(pill.inset_by(t.s(7.0), 0.0, t.s(7.0), 0.0), &texts[i], font, color, Align::Left, Overflow::EllipsisMiddle);
        ui.tooltip(&r, &lf!("{n} commits on {title} that {other} does not have · show them in the Log", "{title} 上有、{other} 上没有的 {n} 个提交 · 在提交历史里查看"));
        if r.clicked {
            clicked = Some(*newer);
        }
        if !two_lines {
            x += w + t.s(6.0);
        }
    }
    clicked
}

/// What the Changes tab compares with, over its list; with the commit counts of each side under it (#37).
fn comparison_banner(app: &mut App, ui: &mut Ui, id: ProjectId, comparison: &Comparison, rect: Rect) {
    let t = ui.theme;
    ui.round(rect, t.s(8.0), t.selection);
    let r = ui.interact(Id::new("compare-banner"), rect);
    let icon = t.s(12.0);
    let x = rect.x + t.s(10.0);
    let arrows = Rect::new(x, rect.y + t.s(8.0), icon, icon);
    // Between two commits or branches, the arrows change which is on the left.
    let mut on_arrows = false;
    if comparison.other.is_some() {
        let s = ui.interact(Id::new("compare-swap"), arrows.inset(t.s(-3.0)));
        if s.hovered {
            ui.round(arrows.inset(t.s(-3.0)), t.s(4.0), t.hover);
        }
        ui.tooltip(&s, &l("Swap the two sides", "交换两边"));
        on_arrows = s.hovered;
        if s.clicked {
            app.swap_comparison(id);
            return;
        }
    }
    ui.icon(Icon::ArrowSwap, arrows, t.accent);
    let title = &comparison.title;
    let headline = match &comparison.other {
        Some(other) => {
            let o = &other.title;
            if comparison.fork_point {
                lf!("{o} since forking from {title}", "{o} 自与 {title} 分叉以来")
            } else {
                lf!("Comparing {title} with {o}", "比较 {title} 与 {o}")
            }
        }
        None if comparison.fork_point => lf!("Since forking from {title}", "自从与 {title} 分叉以来"),
        None => lf!("Compared with {title}", "与 {title} 比较"),
    };
    let base = short(&comparison.base);
    let counts = app.project(id).and_then(|p| p.compare_counts);
    let detail = match &comparison.other {
        Some(other) => {
            let o = short(&other.hash);
            // With commits of its own on the left, the difference is not only what those on the right changed.
            if comparison.fork_point || counts.is_some_and(|c| c.older == 0) {
                lf!("{base} → {o}, what the later commits changed", "{base} → {o}，其间提交的全部改动")
            } else {
                lf!("{base} → {o}, all that differs", "{base} → {o}，两边的全部差异")
            }
        }
        None => lf!("{base} → working tree, commits included", "{base} → 工作区，含其间的提交"),
    };
    let close = Rect::new(rect.right() - t.s(26.0), rect.y + t.s(5.0), t.s(18.0), t.s(18.0));
    let tx = x + icon + t.s(7.0);
    let tw = (close.x - t.s(4.0) - tx).max(0.0);
    ui.label_with(Rect::new(tx, rect.y + t.s(5.0), tw, t.s(17.0)), &headline, t.font_w(11.5, Weight::Semibold), t.accent, Align::Left, Overflow::EllipsisMiddle);
    ui.label(Rect::new(tx, rect.y + t.s(22.0), tw, t.s(15.0)), &detail, t.font(10.5), t.text3);
    let pills = app.project(id).and_then(|p| Some((p.comparison_sides()?, counts?)));
    if let Some((sides, counts)) = pills {
        let row = Rect::new(tx, rect.y + t.s(41.0), (rect.right() - t.s(10.0) - tx).max(0.0), rect.h - t.s(48.0));
        if let Some(newer) = count_pills(ui, "compare-pill", row, &sides, counts, None) {
            app.show_comparison_commits(newer, id);
            return;
        }
    }
    let c = ui.interact(Id::new("compare-close"), close);
    if c.hovered {
        ui.round(close, t.s(4.0), t.hover);
    }
    ui.icon(Icon::Dismiss, close.inset(t.s(4.0)), t.text2);
    ui.tooltip(&c, &l("Stop comparing · back to the local changes", "退出比较 · 回到本地变更"));
    if !c.hovered && !on_arrows {
        let tip = match &comparison.other {
            Some(o) => format!("{}\n{}", comparison.base, o.hash),
            None => comparison.base.clone(),
        };
        ui.tooltip(&r, &tip);
    }
    if c.clicked {
        app.end_comparison();
    }
}

/// Over the list while it shows what a stash holds: the stash, and what to do with it.
fn stash_banner(app: &mut App, ui: &mut Ui, id: ProjectId, entry: &StashEntry, rect: Rect) {
    let t = ui.theme;
    let busy = app.project(id).is_some_and(|p| p.activity.is_some());
    ui.round(rect, t.s(8.0), t.selection);
    let r = ui.interact(Id::new("stash-banner"), rect);
    let icon = t.s(12.0);
    let x = rect.x + t.s(10.0);
    ui.icon(Icon::Archive, Rect::new(x, rect.y + t.s(8.0), icon, icon), t.accent);
    let close = Rect::new(rect.right() - t.s(26.0), rect.y + t.s(5.0), t.s(18.0), t.s(18.0));
    let tx = x + icon + t.s(7.0);
    let tw = (close.x - t.s(4.0) - tx).max(0.0);
    ui.label(Rect::new(tx, rect.y + t.s(5.0), tw, t.s(17.0)), entry.title(), t.font_w(11.5, Weight::Semibold), t.accent);
    let mut parts = vec![entry.name()];
    if let Some(b) = entry.branch() {
        parts.push(lf!("on {b}", "在 {b} 上"));
    }
    parts.push(relative_text(entry.date));
    ui.label(Rect::new(tx, rect.y + t.s(22.0), tw, t.s(15.0)), &parts.join(" · "), t.font(10.5), t.text3);
    let c = ui.interact(Id::new("stash-close"), close);
    if c.hovered {
        ui.round(close, t.s(4.0), t.hover);
    }
    ui.icon(Icon::Dismiss, close.inset(t.s(4.0)), t.text2);
    ui.tooltip(&c, &l("Close · back to the local changes", "关闭 · 回到本地变更"));
    if !c.hovered {
        ui.tooltip(&r, &format!("{} {}", entry.name(), entry.hash));
    }
    if c.clicked {
        app.end_comparison_in(id);
        return;
    }
    let cy = rect.bottom() - t.s(18.0);
    let mut bx = tx;
    let (apply, w) = banner_button(ui, Id::new("stash-apply"), bx, cy, &l("Apply", "应用"), true, !busy, &l("Bring its changes back; it stays in the list", "恢复它的改动；它仍留在列表里"));
    bx += w + t.s(6.0);
    let (pop, _) = banner_button(ui, Id::new("stash-pop"), bx, cy, &l("Pop", "弹出"), false, !busy, &l("Bring its changes back, then drop it", "恢复它的改动，然后从列表删除"));
    let drop_title = l("Drop…", "删除…");
    let dw = banner_width(ui, &drop_title);
    let (drop, _) = banner_button(ui, Id::new("stash-drop"), rect.right() - t.s(10.0) - dw, cy, &drop_title, false, !busy, &l("Delete it from the list without applying it", "不应用，直接从列表删除"));
    if apply {
        app.apply_stash(entry.clone(), false, id);
    } else if pop {
        app.apply_stash(entry.clone(), true, id);
    } else if drop {
        app.drop_stash(entry.clone(), id);
    }
}

// MARK: - Comparison

/// The Changes tab while it compares the working tree with another commit or branch: every file that differs from
/// it, committed since or not. Nothing here rolls back or commits; ✕ goes back to the local changes.
fn comparison_list(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, id: ProjectId, rect: Rect) {
    let t = ui.theme;
    let mut area = rect;
    let Some(p) = app.project(id) else { return };
    let Some(comparison) = p.comparison.clone() else { return };
    if let Some(stash) = &comparison.stash {
        let banner = area.take_top(t.s(84.0));
        stash_banner(app, ui, id, stash, banner.inset_by(t.s(8.0), t.s(8.0), t.s(8.0), 0.0));
    } else {
        let pills = match (p.comparison_sides(), p.compare_counts) {
            // Beside the icon, within the banner's own margins.
            (Some(sides), Some(counts)) => count_pills_height(ui, &sides, counts, area.w - t.s(16.0 + 39.0)) + t.s(4.0),
            _ => 0.0,
        };
        let banner = area.take_top(t.s(52.0) + pills);
        comparison_banner(app, ui, id, &comparison, banner.inset_by(t.s(8.0), t.s(8.0), t.s(8.0), 0.0));
    }
    let left_out = app.project(id).map_or(0, |p| p.compare_left_out.len());
    if left_out > 0 {
        let text = if left_out == 1 {
            l("1 more file differs outside this folder", "这个文件夹之外还有 1 个文件不同")
        } else {
            lf!("{left_out} more files differ outside this folder", "这个文件夹之外还有 {left_out} 个文件不同")
        };
        let row = area.take_bottom(t.s(LEFT_OUT_ROW).min(area.h));
        left_out_row(app, ui, id, row, &text, false);
    }
    let Some(p) = app.project(id) else { return };
    // With the button for the authors there, the field costs no room.
    let has_authors = p.offers_compared_authors() && !p.compare_changes.is_empty();
    if p.compare_changes.len() > 8 || !p.filter.text.is_empty() || has_authors {
        let row = area.take_top(t.s(36.0));
        let who = Rect::new(row.right() - t.s(6.0) - t.s(26.0), row.y + t.s(9.0), t.s(26.0), t.s(24.0));
        if has_authors {
            // Whose files are listed (#213).
            let tip = l("Show only the files one person changed", "只看某个人改过的文件");
            if icon_button(ui, Id::new("compare-author"), who, Icon::Person, &tip, true, p.compared_author().is_some()).clicked {
                app.ask_who_changed(id);
                let items = compared_author_menu(app, id);
                app.open_menu(Point::new(who.x, who.bottom() + t.s(2.0)), items);
            }
        }
        let end = if has_authors { who.x - t.s(4.0) } else { row.right() - t.s(8.0) };
        let field = Rect::new(row.x + t.s(8.0), row.y + t.s(8.0), end - row.x - t.s(8.0), t.s(26.0));
        if let Some(p) = app.project_mut(id) {
            let (outcome, toggled) = components::file_filter_field(ui, platform, Id::new("compare-filter").with(id), field, &mut p.filter, p.filters_by_pattern);
            if matches!(outcome, FieldOutcome::Submit | FieldOutcome::Cancel) {
                if outcome == FieldOutcome::Cancel {
                    p.filter.set_text("");
                }
                app.focus_request = Some(ids::list());
            }
            if toggled {
                app.toggle_pattern_filter();
            }
        }
    }
    let Some(p) = app.project(id) else { return };
    if let Some(author) = p.compared_author().cloned() {
        // ✕ lists everyone's files again.
        let chip = area.take_top(t.s(28.0));
        let label = author.label().to_string();
        let is_me = p.me_in_comparison().is_some_and(|me| p.is_same_in_comparison(&author, me));
        let text = if is_me { l("Changed by me", "我改过的文件") } else { lf!("Changed by {label}", "{label} 改过的文件") };
        let who = if author.email.is_empty() { author.name.clone() } else { format!("{} <{}>", author.name, author.email) };
        let what = l(
            "The files of their commits, and of commits that name them as a co-author. Others may have changed the same files.",
            "此人的提交改过的文件，提交说明里写为共同作者的也算。文件里可能也有别人的改动。",
        );
        if filter_chip(ui, Id::new("compared-author-chip"), chip, Icon::Person, &text, &format!("{who}\n{what}"), &l("Everyone's files", "所有人的文件")) {
            return app.show_compared_by(None, id);
        }
    }
    forget_search_folding(app, id);
    let Some(p) = app.project(id) else { return };
    if p.compare_changes.is_empty() {
        if p.is_loading_compare {
            components::spinner(ui, area.center(), t.s(8.0), t.text3);
        } else if let Some(error) = &p.compare_error {
            components::empty_state(ui, area, Icon::Warning, error, "");
        } else {
            let title = &comparison.title;
            let detail = match (comparison.other.as_ref().map(|o| &o.title), comparison.fork_point) {
                _ if left_out > 0 => l("No file differs in this folder.", "这个文件夹里的文件都相同。"),
                (Some(o), true) => lf!("Nothing has changed on {o} since it forked from {title}.", "{o} 自与 {title} 分叉以来没有改动。"),
                (Some(o), false) => lf!("{title} and {o} have the same files.", "{title} 与 {o} 的文件完全相同。"),
                (None, true) => lf!("Nothing has changed since forking from {title}.", "自与 {title} 分叉以来没有改动。"),
                (None, false) => lf!("The working tree is the same as {title}.", "工作区与 {title} 完全相同。"),
            };
            components::empty_state(ui, area, Icon::CheckmarkCircle, &l("No differences", "没有差异"), &detail);
        }
        return;
    }
    let list_id = ids::list();
    let memory = list_id.with(("compare", id));
    let from = p.compared_from().to_string();
    let key = listing_key(app, id, p.compared_shown().version(), FileList::Compared, &from);
    let listing = vs.listing(memory, key, |key| file_listing(p.compared_shown(), key, true));
    let rows = &listing.rows;
    if rows.is_empty() {
        components::no_file_matches(ui, area, &p.file_filter());
        return;
    }
    let selected = p.compare_selected_id.clone();
    let flat = app.settings.flat_list;
    let mut clicks = RowClicks::default();
    let row_h = t.s(24.0);
    // Only a comparison with the working tree has its files on disk to drag out.
    let on_disk = p.comparison.as_ref().is_none_or(|c| c.head().is_none());
    let mut view = ListView::new(list_id, area, row_h, &listing.ids, selected.as_deref());
    if on_disk {
        view = view.draggable();
    }
    let result = components::list(ui, vs.list(memory), view, |ui, i, r, _, _| {
        draw_change_row(ui, list_id, &rows[i], i, r, flat.then_some(from.as_str()), None, &mut clicks);
    });
    hover_tip(ui, vs, area, row_h, rows, memory, false);
    let mut changed = false;
    if let Some(p) = app.project_mut(id) {
        if let Some(sel) = result.select.clone() {
            changed = p.compare_selected_id != sel;
            p.compare_selected_id = sel;
        }
        if let Some(i) = clicks.chevron {
            p.toggle_fold(&rows[i], FileList::Compared);
        }
    }
    if changed {
        app.compare_selection_changed(id);
    }
    if result.select.is_some() {
        app.picked_in_list(id);
    }
    if let Some(file) = result.drag.and_then(|i| rows[i].file()) {
        if file.kind != crate::core::git::ChangeKind::Deleted {
            app.drag_out(id, vec![file.path.clone()]);
        }
    }
    if let Some(i) = result.double_clicked {
        if rows[i].file().is_some() {
            app.pin_preview();
            app.focus_viewer();
        } else if let Some(p) = app.project_mut(id) {
            p.toggle_fold(&rows[i], FileList::Compared);
        }
    }
    if let Some((i, at)) = result.menu {
        let items = compare_menu(app, id, &rows[i]);
        app.open_menu(at, items);
    }
    if let Some((key, mods, index)) = result.key {
        if !mods.none() {
            return;
        }
        let handled = if key == Key::Escape {
            let had = app.project(id).is_some_and(|p| !p.filter.text.is_empty());
            let by_author = app.project(id).is_some_and(|p| p.compared_author().is_some());
            if let Some(p) = app.project_mut(id).filter(|_| had) {
                p.filter.set_text("");
            } else if by_author {
                app.show_compared_by(None, id);
            }
            had || by_author
        } else {
            let Some(p) = app.project_mut(id) else { return };
            match tree_key(key, index.map(|i| &rows[i]), rows, |row| p.toggle_fold(row, FileList::Compared)) {
                Some(TreeKey::Select(s)) => {
                    p.compare_selected_id = Some(s);
                    app.compare_selection_changed(id);
                    true
                }
                Some(TreeKey::Open) => {
                    app.focus_viewer();
                    true
                }
                Some(TreeKey::Handled) => true,
                None => false,
            }
        };
        if handled {
            ui.consume();
        }
    }
}

/// Tests folded while something was typed over the list are open again the next time.
fn forget_search_folding(app: &mut App, id: ProjectId) {
    if let Some(p) = app.project_mut(id).filter(|p| p.filter.text.is_empty()) {
        p.apart_folded_in_search.clear();
    }
}

fn compare_menu(app: &mut App, id: ProjectId, row: &ChangeRow) -> Vec<MenuItem> {
    let mut items = Vec::new();
    let Some(file) = row.file() else {
        let r = row.clone();
        items.push(MenuItem::new(if row.expanded { l("Collapse", "折叠") } else { l("Expand", "展开") }, move |app| {
            if let Some(p) = app.project_mut(id) {
                p.toggle_fold(&r, FileList::Compared);
            }
        }));
        items.push(MenuItem::new(l("Expand All", "全部展开"), move |app| {
            if let Some(p) = app.project_mut(id) {
                p.unfold_all(FileList::Compared);
            }
        }));
        return items;
    };
    let r = row.id.clone();
    items.push(MenuItem::new(l("Show Diff", "查看差异"), move |app| {
        if let Some(p) = app.project_mut(id) {
            p.compare_selected_id = Some(r);
        }
        app.compare_selection_changed(id);
        app.focus_viewer();
    }));
    if file.kind != ChangeKind::Untracked {
        let path = file.path.clone();
        items.push(MenuItem::new(l("Show History", "查看历史"), move |app| app.show_history_of_path(&path, id)));
    }
    app.add_codex_item(&mut items, &file.path, id);
    items.push(MenuItem::separator());
    reveal_items(app, id, &file.path, &mut items);
    items
}

// MARK: - Log

fn log_panel(app: &mut App, vs: &mut ViewState, ui: &mut Ui, platform: &mut dyn Platform, id: ProjectId, rect: Rect) {
    let t = ui.theme;
    let mut area = rect;
    // The docked graph lists the commits (#179): here is what is picked in it.
    if app.graph_lists_log(id) {
        if app.project(id).is_some_and(|p| p.selected_commit().is_some()) {
            commit_detail(app, vs, ui, id, area);
        } else if app.git_graph.is_loading || app.project(id).is_some_and(|p| p.is_loading_log) {
            components::spinner(ui, area.center(), t.s(8.0), t.text3);
        } else {
            components::empty_state(ui, area, Icon::History, &l("No commit selected", "未选中提交"), &l("Pick one in the Git graph.", "在 Git 树里选一个提交。"));
        }
        return;
    }
    if vs.appeared(Id::new("log").with(id)) {
        // A load already running (one asked for by the Git graph) is not replaced by a plain one.
        let empty_files = app.project(id).is_some_and(|p| !p.commits.is_empty() && p.commit_files.is_empty());
        if let Some(p) = app.project_mut(id) {
            if p.commits.is_empty() && !p.is_loading_log {
                p.load_log(true, 0, None);
            }
        }
        if empty_files {
            app.commit_selection_changed(id);
        }
    }

    // Commits to pull can be pulled from here, without going to the Changes list and back (#61).
    let syncing = app.project(id).is_some_and(|p| p.status.operation.is_none() && p.status.upstream.is_some() && (p.status.ahead > 0 || p.status.behind > 0));
    if syncing {
        let bar = area.take_top(t.s(42.0));
        sync_bar(app, ui, id, bar.inset_by(t.s(8.0), t.s(8.0), t.s(8.0), 0.0));
    }

    // The search field, the author menu (#58) and the all-branches toggle.
    let top = area.take_top(t.s(36.0));
    let b = Rect::new(top.right() - t.s(6.0) - t.s(26.0), top.y + t.s(9.0), t.s(26.0), t.s(24.0));
    let who = Rect::new(b.x - t.s(2.0) - t.s(26.0), b.y, t.s(26.0), t.s(24.0));
    let field = Rect::new(top.x + t.s(8.0), top.y + t.s(8.0), who.x - t.s(4.0) - top.x - t.s(8.0), t.s(26.0));
    if let Some(p) = app.project_mut(id) {
        p.load_log_authors();
    }
    let picked = app.project(id).is_some_and(|p| p.log_author.is_some());
    if icon_button(ui, Id::new("log-author"), who, Icon::Person, &l("Filter by author", "按作者筛选"), true, picked).clicked {
        let items = log_author_menu(app, id);
        app.open_menu(Point::new(who.x, who.bottom() + t.s(2.0)), items);
    }
    // Which branches the Log lists: the current one, all, or those ticked (#73).
    let scoped = app.project(id).is_some_and(|p| p.log_all_branches || !p.log_refs.is_empty());
    if icon_button(ui, Id::new("log-all"), b, Icon::Branch, &l("Branches to show", "要显示的分支"), true, scoped).clicked {
        let at = Point::new(b.x, b.bottom() + t.s(2.0));
        if let Some(p) = app.project_mut(id) {
            p.with_branches(move |app, refs| {
                let items = log_branch_menu(app, id, &refs);
                app.open_menu(at, items);
            });
        }
    }
    if let Some(p) = app.project_mut(id) {
        let outcome = components::filter_field(ui, platform, Id::new("log-query").with(id), field, &mut p.log_query, &l("Search message, author or hash", "搜索提交信息、作者或哈希"));
        match outcome {
            FieldOutcome::Changed => app.log_search_at = Some((id, Instant::now() + Duration::from_millis(250))),
            FieldOutcome::Submit => {
                app.log_search_at = Some((id, Instant::now()));
                app.focus_request = Some(ids::list());
            }
            FieldOutcome::Cancel => app.focus_request = Some(ids::list()),
            _ => {}
        }
    }

    let Some(p) = app.project(id) else { return };
    if let Some(history) = p.history.clone() {
        // The Log lists one file's commits (or its lines'); ✕ goes back to the branch.
        let chip = area.take_top(t.s(28.0));
        let label = history.label();
        let path = if history.folder { format!("{}/", history.path) } else { history.path.clone() };
        let tip = if history.rev == "HEAD" { path } else { format!("{path} @ {}", short(&history.rev)) };
        let icon = if history.folder {
            Icon::Folder
        } else if history.lines.is_none() {
            Icon::History
        } else {
            Icon::TextExpand
        };
        if filter_chip(ui, Id::new("history-chip"), chip, icon, &lf!("History of {label}", "{label} 的历史"), &tip, &l("Back to the whole Log", "回到完整历史")) {
            app.end_history();
            return;
        }
    }
    let Some(p) = app.project(id) else { return };
    if let Some(range) = p.log_range.clone() {
        // The Log lists one side of a comparison (#37): which, the two sides to switch between, ✕ back to HEAD's. What a
        // push sends (#96) has no sides to switch between.
        let pills = app.project(id).and_then(|p| Some((p.comparison_sides()?, p.compare_counts?))).filter(|_| range.heading.is_none());
        let pills_h = pills.as_ref().map_or(0.0, |(sides, counts)| count_pills_height(ui, sides, *counts, area.w - t.s(16.0 + 20.0)) + t.s(6.0));
        let bar = area.take_top(t.s(34.0) + pills_h).inset_by(t.s(8.0), t.s(6.0), t.s(8.0), 0.0);
        ui.round(bar, t.s(8.0), t.selection);
        let s = t.s(11.0);
        let x = bar.x + t.s(10.0);
        ui.icon(Icon::ArrowSwap, Rect::new(x, bar.y + t.s(8.0), s, s), t.accent);
        let close = Rect::new(bar.right() - t.s(24.0), bar.y + t.s(5.0), t.s(16.0), t.s(16.0));
        let (inc, exc) = (&range.include_title, &range.exclude_title);
        let headline = range.heading.clone().unwrap_or_else(|| lf!("Commits only on {inc}, not on {exc}", "只在 {inc} 上、不在 {exc} 上的提交"));
        let tx = x + s + t.s(6.0);
        // A push that is not the plain one (#143) goes from here, asked about again.
        let mut right = close.x;
        if let Some((local, target)) = range.push.clone() {
            let push = l("Push", "推送");
            let busy = p.activity.is_some();
            right -= banner_width(ui, &push) + t.s(4.0);
            if banner_button(ui, Id::new("range-push"), right, bar.y + t.s(14.0), &push, true, !busy, "").0 {
                app.push_to(local, target, id);
                return;
            }
        }
        ui.label_with(Rect::new(tx, bar.y + t.s(4.0), (right - t.s(4.0) - tx).max(0.0), t.s(18.0)), &headline, t.font_w(11.5, Weight::Medium), t.accent, Align::Left, Overflow::EllipsisMiddle);
        let c = ui.interact(Id::new("range-close"), close);
        if c.hovered {
            ui.round(close, t.s(8.0), t.accent.alpha(0.15));
        }
        ui.icon(Icon::Dismiss, close.inset(t.s(3.5)), t.accent);
        ui.tooltip(&c, &l("Back to the whole Log", "回到完整历史"));
        if c.clicked {
            app.end_comparison_commits(id);
            return;
        }
        if let Some((sides, counts)) = pills {
            let row = Rect::new(x, bar.y + t.s(28.0), bar.w - t.s(20.0), bar.h - t.s(34.0));
            if let Some(newer) = count_pills(ui, "range-pill", row, &sides, counts, Some(range.newer_side)) {
                if newer != range.newer_side {
                    app.show_comparison_commits(newer, id);
                }
                return;
            }
        }
    }
    let Some(p) = app.project(id) else { return };
    if let Some(author) = p.log_author.clone() {
        // The Log lists one author's commits (#58); ✕ lists everyone's again.
        let chip = area.take_top(t.s(28.0));
        let label = author.label().to_string();
        let text = if p.me.as_ref().is_some_and(|me| me.is_same(&author)) { l("Author: me", "作者：我") } else { lf!("Author: {label}", "作者：{label}") };
        let tip = if author.email.is_empty() { author.name.clone() } else { format!("{} <{}>", author.name, author.email) };
        if filter_chip(ui, Id::new("author-chip"), chip, Icon::Person, &text, &tip, &l("All authors", "所有作者")) {
            if let Some(p) = app.project_mut(id) {
                p.filter_log(None);
            }
            return;
        }
    }
    let Some(p) = app.project(id) else { return };
    if let Some(label) = p.log_refs_label() {
        // The Log lists the branches ticked (#73) or picked in the Git graph; ✕ goes back to the current branch.
        let chip = area.take_top(t.s(28.0));
        let tip = p.log_refs.iter().map(|r| crate::app::project::short_ref_name(r)).collect::<Vec<_>>().join("\n");
        if filter_chip(ui, Id::new("ref-chip"), chip, Icon::Branch, &label, &tip, &l("Back to the current branch", "回到当前分支")) {
            if let Some(p) = app.project_mut(id) {
                p.log_refs.clear();
                p.load_log(true, 0, None);
            }
            return;
        }
    }

    let Some(p) = app.project(id) else { return };
    if p.commits.is_empty() {
        if p.is_loading_log {
            components::spinner(ui, area.center(), t.s(8.0), t.text3);
        } else if let Some(history) = p.history.clone().or_else(|| p.log_folder()) {
            let title = if history.folder {
                l("No commits changed this folder", "没有提交改动过这个文件夹")
            } else if history.lines.is_none() {
                l("No commits changed this file", "没有提交改动过这个文件")
            } else {
                l("No commits changed these lines", "没有提交改动过这些行")
            };
            let detail = if p.log_query.text.is_empty() { String::new() } else { l("Nothing matches the search.", "没有符合搜索条件的提交。") };
            components::empty_state(ui, area, Icon::History, &title, &detail);
        } else if let Some(range) = &p.log_range {
            let (inc, exc) = (&range.include_title, &range.exclude_title);
            let detail = if p.log_query.text.is_empty() {
                lf!("Every commit on {inc} is on {exc} too.", "{inc} 上的提交，{exc} 上都有。")
            } else {
                l("Nothing matches the search.", "没有符合搜索条件的提交。")
            };
            components::empty_state(ui, area, Icon::History, &lf!("No commits only on {inc}", "没有只在 {inc} 上的提交"), &detail);
        } else {
            components::empty_state(ui, area, Icon::History, &l("No commits", "没有提交"), "");
        }
        return;
    }

    // The commit list over the selected commit's details. Dragged up, the details take all but two and a half
    // commits, and show that many more of the commit's files. The height is kept; a double-click puts back the
    // usual one. (Heights here are unscaled.)
    // Across the window (#43), the details stand beside the commits, as tall as they are.
    let across = app.settings.layout.list_across();
    let room = area.h / t.scale.max(0.5);
    let files_h = details_height(app.settings.log_details_height, room);
    let row_w = area.w;
    let most_w = (row_w - 320.0).max(LEAST_DETAILS_W);
    let detail = if across {
        area.take_right(app.settings.log_details_width.clamp(LEAST_DETAILS_W, most_w).min(area.w))
    } else {
        area.take_bottom(t.s(files_h).min(area.h).max(0.0))
    };
    let line_y = detail.y;
    let commits = p.commits.clone();
    let row_ids: Vec<String> = commits.iter().map(|c| c.hash.clone()).collect();
    let selected = p.selected_commit_id.clone();
    let multi = p.selected_commit_ids.clone();
    let row_h = t.s(44.0);
    let list_id = ids::list();
    let view = ListView::new(list_id, area, row_h, &row_ids, selected.as_deref()).multi(&multi);
    let (unpushed, on_github, avatars) = (p.unpushed.clone(), p.on_github, app.settings.author_avatars);
    // The lines between the commits (#94), when the Log lists commits that join up.
    let graph = app.project_mut(id).and_then(|p| p.log_graph()).filter(|g| g.len() == commits.len());
    let lanes = graph.as_ref().map(|g| super::git_graph::log_lanes(g.iter().map(|r| r.width as usize).max().unwrap_or(1), area.w, t.s(14.0)));
    let result = components::list(ui, vs.list(list_id.with(("log", id))), view, |ui, i, r, selected, focused| {
        let commit = &commits[i];
        let avatar = (avatars != AuthorAvatars::Off).then(|| app.author_picture(&commit.email, on_github));
        // A hollow dot is filled with what the row is drawn on.
        let under = if selected && focused { t.selection.over(t.panel) } else if selected { t.hover.over(t.panel) } else { t.panel };
        let lines = graph.as_ref().zip(lanes).map(|(g, n)| (&g[i], n, under));
        commit_row(ui, commit, r, unpushed.contains(&commit.hash), avatar, lines);
    });
    // The whole message, who and when, on a card (#55).
    if let Some((i, rect)) = super::git_graph::hovered_row(ui, vs, area, list_id.with(("log", id)), commits.len(), row_h) {
        let row = list_id.with(("row", &commits[i].hash));
        let response = crate::ui::Response { id: row, rect, hovered: ui.is_hovered(row), ..Default::default() };
        if let Some((root, on_github)) = app.project(id).map(|p| (p.url.clone(), p.on_github)) {
            ui.commit_card(&response, || app.commit_card(&root, &commits[i], on_github));
        }
    }
    let mut changed = false;
    if let Some(p) = app.project_mut(id) {
        if let Some(set) = result.multi.clone() {
            // Several commits picked, or one more or fewer of them: what they changed together comes next (#72).
            changed = set != p.selected_commit_ids && (set.len() > 1 || p.selected_commit_ids.len() > 1);
            p.selected_commit_ids = set;
        }
        if let Some(sel) = result.select.clone() {
            changed |= p.selected_commit_id != sel;
            p.selected_commit_id = sel;
        }
        if result.at_end && p.has_more_commits && !p.is_loading_log {
            p.load_log(false, 0, None);
        }
    }
    if changed {
        // Back to following the Log, then the commit's files and message (`picked_in_log` loads them only when a
        // browsed file was on screen).
        let browsing = app.project(id).is_some_and(|p| p.browsed_path.is_some() || p.revision_view.is_some() || !p.follows_list);
        app.picked_in_log(id, true);
        if !browsing {
            app.commit_selection_changed(id);
        }
    } else if result.select.is_some() {
        app.picked_in_list(id);
    }
    if result.double_clicked.is_some() {
        app.focus_log_files();
    }
    if let Some((i, at)) = result.menu {
        let items = app.log_commit_menu(&commits[i], id);
        app.open_menu(at, items);
    }
    if let Some((key, mods, _)) = result.key {
        if mods.none() && matches!(key, Key::Right | Key::Enter) {
            ui.consume();
            app.focus_log_files();
        }
    }

    if across {
        ui.vline(detail.x, detail.y, detail.h, t.hairline);
        commit_detail(app, vs, ui, id, detail.inset_by(1.0, 0.0, 0.0, 0.0));
        let mut w = detail.w;
        let grip = Rect::new(detail.x - 3.0, detail.y, 7.0, detail.h);
        if splitter(ui, Id::new("split-log-details-width"), grip, true, &mut w, LEAST_DETAILS_W, most_w, -1.0) {
            app.settings.save();
        }
        if (w - detail.w).abs() >= 0.5 {
            app.settings.log_details_width = w;
        }
        return;
    }
    ui.hline(detail.x, line_y, detail.w, t.hairline);
    commit_detail(app, vs, ui, id, detail.inset_by(0.0, 1.0, 0.0, 0.0));
    let mut h = files_h;
    let grip = Rect::new(detail.x, line_y - 3.0, detail.w, 7.0);
    let split = Id::new("split-log-files");
    let (ended, reset) = splitter_clicks(ui, split, grip, false, &mut h, LEAST_DETAILS, most_details(room), -1.0 / t.scale.max(0.5));
    if reset {
        app.settings.log_details_height = None;
        app.settings.save();
    } else if h != files_h && ui.st.is_active(split) && (ui.mouse().y - ui.press_pos().y).abs() >= 1.0 {
        // Only a drag that moved: a click on the line leaves the height as it was.
        app.settings.log_details_height = Some(h);
    }
    if ended {
        app.settings.save();
    }
}

const LEAST_DETAILS: f32 = 120.0;
/// The narrowest the details get beside the commits (#43).
const LEAST_DETAILS_W: f32 = 300.0;
const USUAL_DETAILS: f32 = 260.0;
/// A commit's row in the Log (unscaled).
const COMMIT_ROW: f32 = 44.0;

/// The most the details may take of the `room` they share with the commits: what leaves two and a half commits.
fn most_details(room: f32) -> f32 {
    (room - 1.0 - COMMIT_ROW * 2.5).floor().max(LEAST_DETAILS)
}

/// How tall the details are: as dragged, or the usual height, within what `room` allows. In a window too short for
/// even the least, a row of commits stays.
fn details_height(chosen: Option<f32>, room: f32) -> f32 {
    let h = chosen.unwrap_or(USUAL_DETAILS).max(LEAST_DETAILS).min(most_details(room));
    h.min(room - 1.0 - COMMIT_ROW).max(0.0)
}

/// The least a message may be dragged to: two lines (unscaled).
const LEAST_MESSAGE: f32 = 36.0;

/// What the details take around the message: the padding above and below, the author's line and the hairline under
/// them. `s` scales a length as the theme does.
fn message_frame(s: impl Fn(f32) -> f32) -> f32 {
    // Under the message: who, when and the hash, then the branches that hold the commit (#82).
    s(8.0) + s(4.0) + s(16.0) + s(18.0) + s(8.0) + 1.0
}

/// The most a long message may take of the details `panel`: as dragged (`chosen`, unscaled), or else what the
/// commit's files leave, but half at least. `s` scales a length as the theme does.
fn message_room(panel: f32, file_rows: usize, chosen: Option<f32>, s: impl Fn(f32) -> f32) -> f32 {
    if let Some(h) = chosen {
        return s(h).max(s(LEAST_MESSAGE)).min(most_message(panel, file_rows, &s));
    }
    // All the files' rows.
    let files = s(24.0) * file_rows.max(1) as f32 + s(8.0);
    s(68.0).max(panel * 0.5).max(panel - message_frame(&s) - files)
}

/// The most the line under a message may be dragged down to in the details `panel`: what leaves two of the commit's
/// files (one when it has one), but two lines of the message at least.
fn most_message(panel: f32, file_rows: usize, s: impl Fn(f32) -> f32) -> f32 {
    let files = s(24.0) * file_rows.clamp(1, 2) as f32 + s(8.0);
    (panel - message_frame(&s) - files).max(s(LEAST_MESSAGE))
}

/// The line between a commit's message and its files, at `line_y` in the details `rect`, under a message showing
/// `shown` of its height and able to show `longest`. Dragged, it sets the most a message takes, for every commit:
/// a shorter one still takes only what it needs. A double-click shares the details out by themselves again.
fn message_divider(app: &mut App, ui: &mut Ui, rect: Rect, line_y: f32, shown: f32, longest: f32) {
    let unscale = 1.0 / ui.theme.scale.max(0.5);
    let shown = shown * unscale;
    // A message too short to scroll in two lines cannot be made shorter.
    let least = LEAST_MESSAGE.min(shown);
    let mut h = shown;
    let grip = Rect::new(rect.x, line_y - 3.0, rect.w, 7.0);
    let split = Id::new("split-log-message");
    let (ended, reset) = splitter_clicks(ui, split, grip, false, &mut h, least, (longest * unscale).max(least), unscale);
    if reset {
        app.settings.log_message_height = None;
        app.settings.save();
    } else if (h - shown).abs() >= 1.0 && ui.st.is_active(split) && (ui.mouse().y - ui.press_pos().y).abs() >= 1.0 {
        // Only a drag that moved the line: one past the end of a short message leaves the setting as it was.
        app.settings.log_message_height = Some(h);
    }
    if ended {
        app.settings.save();
    }
}

/// The tabs over a commit's details (D#102): all of them, the message alone or the files alone. The one picked,
/// kept for every commit.
fn detail_tabs(app: &mut App, ui: &mut Ui, row: Rect) -> LogDetails {
    let t = ui.theme;
    let shows = app.settings.log_details;
    let h = t.s(20.0);
    let mut x = row.x + t.s(10.0);
    for item in LogDetails::ALL {
        let selected = item == shows;
        let font = t.font_w(11.0, if selected { Weight::Semibold } else { Weight::Regular });
        let title = item.title();
        let w = ui.text_width(&title, font).ceil() + t.s(16.0);
        let tab = Rect::new(x, row.center().y - h / 2.0, w, h);
        let r = ui.interact(Id::new("log-details-tab").with(item.title()), tab);
        if selected {
            ui.round(tab, t.s(5.0), t.chip);
        } else if r.hovered {
            ui.round(tab, t.s(5.0), t.hover);
        }
        ui.label_with(tab, &title, font, if selected { t.text } else { t.text3 }, Align::Center, Overflow::Clip);
        if r.clicked && !selected {
            app.settings.log_details = item;
            app.settings.save();
        }
        x += w + t.s(2.0);
    }
    shows
}

/// A commit of the Log: its labels and subject, then who, when and its hash. `unpushed`: on no remote yet (#82);
/// `avatar`: the author's picture, or None for the letter, when Settings shows one.
/// `graph`: the row's slice of the lines between the commits (#94), how many lanes show, and what the row is drawn on.
fn commit_row(ui: &mut Ui, commit: &Commit, rect: Rect, unpushed: bool, avatar: Option<Option<ImageSource>>, graph: Option<(&GraphRow, usize, Color)>) {
    let t = ui.theme;
    let mut x0 = rect.x + t.s(14.0);
    if let Some((row, lanes, under)) = graph {
        let lanes_rect = Rect::new(rect.x + t.s(6.0), rect.y, super::git_graph::lanes_width(ui, lanes), rect.h);
        ui.clipped(lanes_rect, |ui| super::git_graph::draw_lanes(ui, row, lanes_rect.x, rect, under));
        x0 = lanes_rect.right() + t.s(4.0);
    }
    let right = rect.right() - t.s(14.0);
    let line1 = Rect::new(x0, rect.y + t.s(5.0), right - x0, t.s(18.0));
    labels_and_subject(ui, &commit.refs, &commit.subject, line1, t.s(5.0), SubjectRoom::Half);
    let line2 = Rect::new(x0, rect.y + t.s(23.0), right - x0, t.s(16.0));
    let hash = commit.short_hash();
    let hash_font = t.mono(10.5);
    let hw = ui.text_width(&hash, hash_font).ceil();
    ui.label_with(Rect::new(right - hw, line2.y, hw + 1.0, line2.h), &hash, hash_font, t.text3, Align::Left, Overflow::Clip);
    let mut end = right - hw - t.s(6.0);
    if unpushed {
        let mark = components::unpushed_mark(ui, Point::new(end, line2.center().y));
        end = mark.x - t.s(6.0);
    }
    if commit.is_merge() {
        let s = t.s(11.0);
        ui.icon(Icon::Merge, Rect::new(end - s, line2.center().y - s / 2.0, s, s), t.text3);
        end -= s + t.s(6.0);
    }
    if let Some(picture) = avatar {
        let s = t.s(14.0);
        components::author_avatar(ui, Rect::new(x0, line2.center().y - s / 2.0, s, s), &commit.author, picture.as_ref());
        x0 += s + t.s(5.0);
    }
    let text = format!("{}  ·  {}", commit.author, relative_text(commit.date));
    ui.label(Rect::new(x0, line2.y, (end - x0).max(0.0), line2.h), &text, t.font(11.0), t.text3);
}

/// How much of its line a commit's subject keeps beside its labels, or all it needs when that is less.
#[derive(Clone, Copy, PartialEq)]
pub enum SubjectRoom {
    /// Half of it: the Log's list, which is narrow.
    Half,
    /// A few words beside one label, more beside several, so that a branch's name shows whole: the Git graph (#181).
    AfterNames,
}

/// A commit's branch and tag labels, then its subject, in `line`. The labels never crowd the subject out, which keeps
/// `room`. Of the labels, up to three show, as many as fit whole in the rest, and "+N" counts the others; when not even
/// the first fits whole, it is shortened. Returns where the labels are and what each stands for (the "+N", the labels it
/// counts), for the Git Graph's menus and double-clicks (#36).
pub fn labels_and_subject(ui: &mut Ui, refs: &[String], subject: &str, line: Rect, gap: f32, room: SubjectRoom) -> Vec<(Rect, Vec<RefLabel>)> {
    let t = ui.theme;
    let font = t.font(12.5);
    let mut x = line.x;
    let subject = crate::commit_emoji::display(subject);
    let subject = subject.as_ref();
    let mut chips = Vec::new();
    if !refs.is_empty() {
        let whole = ui.text_width(subject, font).ceil();
        let end = |most: f32| line.right() - whole.min(most) - gap;
        let ends = match room {
            SubjectRoom::Half => (end(line.w / 2.0), end(line.w / 2.0)),
            SubjectRoom::AfterNames => (end(t.s(72.0)), end(t.s(200.0))),
        };
        x = ref_chips(ui, &RefLabel::labels(refs), x, line.center().y, ends, gap, &mut chips);
    }
    if line.right() - x > t.s(8.0) {
        ui.label(Rect::new(x, line.y, line.right() - x, line.h), subject, font, t.text);
    }
    chips
}

/// Draws the labels from `x`, noting each in `chips`: the first alone ends by the first of `ends`, several by the second.
/// Returns where the subject starts: past what was drawn and a `gap`, or `x` when nothing was.
fn ref_chips(ui: &mut Ui, labels: &[RefLabel], x: f32, cy: f32, ends: (f32, f32), gap: f32, chips: &mut Vec<(Rect, Vec<RefLabel>)>) -> f32 {
    let t = ui.theme;
    let more_font = t.font_w(10.0, Weight::Semibold);
    // The "+N" after the first `shown`, with the gap before it.
    let more_width = |ui: &mut Ui, shown: usize| {
        if shown == labels.len() {
            0.0
        } else {
            gap + ui.text_width(&format!("+{}", labels.len() - shown), more_font).ceil()
        }
    };
    let widths: Vec<f32> = labels.iter().take(3).map(|l| ref_chip_width(ui, l)).collect();
    // As many as fit whole, with the "+N" after them.
    let mut shown = 0;
    let mut used = 0.0;
    for (i, w) in widths.iter().enumerate() {
        let next = if i == 0 { *w } else { used + gap + w };
        if x + next + more_width(ui, i + 1) > if i == 0 { ends.0 } else { ends.1 } {
            break;
        }
        used = next;
        shown = i + 1;
    }
    let h = t.s(16.0);
    let mut cx = x;
    let end = if shown > 1 { ends.1 } else { ends.0 };
    if shown == 0 {
        // Not even the first fits whole: it is shortened, when there is room for a few letters.
        let room = end - x - more_width(ui, 1);
        if room >= t.s(30.0) {
            // Without its remotes it may fit after all, and needs no more than its name.
            let room = room.min(ui.text_width(&labels[0].name, t.font_w(10.0, Weight::Semibold)).ceil() + t.s(10.0));
            ref_chip(ui, cx, cy, &labels[0], room);
            chips.push((Rect::new(cx, cy - h / 2.0, room, h), vec![labels[0].clone()]));
            cx += room + gap;
            shown = 1;
        }
    } else {
        for (label, w) in labels.iter().zip(&widths).take(shown) {
            ref_chip(ui, cx, cy, label, *w);
            chips.push((Rect::new(cx, cy - h / 2.0, *w, h), vec![label.clone()]));
            cx += w + gap;
        }
    }
    if shown < labels.len() {
        let more = format!("+{}", labels.len() - shown);
        let w = ui.text_width(&more, more_font).ceil();
        if cx + w <= end {
            let rect = Rect::new(cx, cy - h / 2.0, w + 1.0, h);
            ui.label_with(rect, &more, more_font, t.text3, Align::Left, Overflow::Clip);
            chips.push((rect, labels[shown..].to_vec()));
            cx += w + gap;
        }
    }
    cx
}

/// How wide a label is: its name and, after a line each, the remotes that have the branch at the same commit.
fn ref_chip_width(ui: &mut Ui, label: &RefLabel) -> f32 {
    let t = ui.theme;
    let font = t.font_w(10.0, Weight::Semibold);
    let remotes: f32 = label.remotes.iter().map(|r| t.s(9.0) + 1.0 + ui.text_width(r, font).ceil()).sum();
    ui.text_width(&label.name, font).ceil() + remotes + t.s(10.0)
}

/// Remote branches in a quieter colour than local ones; the checked-out one in green.
fn ref_tint(ui: &Ui, kind: RefLabelKind) -> Color {
    match kind {
        RefLabelKind::Tag => Color::hex(0xD9A520),
        RefLabelKind::Head => ui.theme.added,
        RefLabelKind::Remote => Color::hex(0x9A7FE0),
        RefLabelKind::Local | RefLabelKind::Other => ui.theme.accent,
    }
}

/// A branch or tag on a commit, `w` wide: "main", or with its copies on remotes at the same commit, "main │ origin".
fn ref_chip(ui: &mut Ui, x: f32, cy: f32, label: &RefLabel, w: f32) {
    let t = ui.theme;
    let tint = ref_tint(ui, label.kind);
    let font = t.font_w(10.0, Weight::Semibold);
    let h = t.s(16.0);
    let rect = Rect::new(x, cy - h / 2.0, w, h);
    ui.round(rect, t.s(4.0), tint.alpha(0.16));
    let inner = rect.inset_xy(t.s(5.0), 0.0);
    // Shortened, the name keeps the room and the remotes go.
    let name_w = ui.text_width(&label.name, font).ceil();
    let whole = w >= ref_chip_width(ui, label);
    if !whole || label.remotes.is_empty() {
        // Names of one kind start alike, "feature/checkout/…": the end is what tells them apart.
        ui.label_with(inner, &label.name, font, tint, Align::Left, Overflow::EllipsisMiddle);
        return;
    }
    ui.label_with(Rect::new(inner.x, inner.y, name_w + 1.0, inner.h), &label.name, font, tint, Align::Left, Overflow::Clip);
    let remote_tint = ref_tint(ui, RefLabelKind::Remote);
    let mut cx = inner.x + name_w + t.s(4.0);
    for remote in &label.remotes {
        let line_h = t.s(10.0);
        ui.fill(Rect::new(cx, cy - line_h / 2.0, 1.0, line_h), tint.alpha(0.35));
        cx += 1.0 + t.s(4.0);
        let rw = ui.text_width(remote, font).ceil();
        ui.label_with(Rect::new(cx, inner.y, rw + 1.0, inner.h), remote, font, remote_tint, Align::Left, Overflow::Clip);
        cx += rw + t.s(4.0);
    }
}

/// The selected commit's message and changed files.
fn commit_detail(app: &mut App, vs: &mut ViewState, ui: &mut Ui, id: ProjectId, rect: Rect) {
    let t = ui.theme;
    let mut area = rect;
    let shows = detail_tabs(app, ui, area.take_top(t.s(28.0)));
    let left_out = app.project(id).map_or(0, |p| p.commit_left_out);
    if left_out > 0 && shows != LogDetails::Message {
        let text = if left_out == 1 {
            l("1 more file outside this folder", "这个文件夹之外还有 1 个文件")
        } else {
            lf!("{left_out} more files outside this folder", "这个文件夹之外还有 {left_out} 个文件")
        };
        let row = area.take_bottom(t.s(LEFT_OUT_ROW));
        left_out_row(app, ui, id, row, &text, true);
    }
    // What the message and the files share: the panel under the tabs.
    let panel = area;
    let Some(p) = app.project(id) else { return };
    let file_rows = p.commit_files.len();
    // Where the line under the message is, how tall the message shows, and the most it could show.
    let mut message_line = None;
    if let Some(commit) = p.selected_commit().cloned().filter(|_| shows != LogDetails::Files) {
        let message = if p.commit_body.is_empty() { commit.subject.clone() } else { p.commit_body.clone() };
        let single = p.selected_commit_ids.len() <= 1;
        let max_w = (area.w - t.s(28.0)).max(10.0);
        // As it reads, some Markdown drawn (#129); selected, it is copied as written.
        let mut view = app.project_mut(id).map(|p| std::mem::take(&mut p.commit_message_view)).unwrap_or_default();
        view.set(message.trim_end());
        let look = crate::commit_message::Look::new(ui, t.font(12.0), t.text);
        let text_h = view.height(ui, max_w, &look);
        // The whole message. A short one takes the room it needs. A long one gets what the files below leave, but
        // half the panel at least, and scrolls there, fading at the foot so that it shows there is more. So many
        // files get the other half, and the taller the panel is dragged, the more of them show. The line under the
        // message moves that share: dragged, it sets the most every message takes.
        // Alone, the message takes the whole panel but for the lines under it.
        let room = if shows == LogDetails::Message {
            (panel.h - t.s(58.0)).max(t.s(LEAST_MESSAGE))
        } else {
            message_room(panel.h, file_rows, app.settings.log_message_height, |v| t.s(v))
        };
        let view_h = text_h.min(room);
        let branches_h = if single { t.s(18.0) } else { 0.0 };
        let head = area.take_top(t.s(8.0) + view_h + t.s(4.0) + t.s(16.0) + branches_h + t.s(8.0));
        let text_rect = Rect::new(head.x, head.y + t.s(8.0), head.w, view_h);
        let scroll_id = Id::new("commit-message").with(id);
        // Another commit's message starts at its top.
        if vs.appeared(Id::new("commit-message-of").with((id, commit.hash.as_str()))) {
            vs.scroll(scroll_id).offset = 0.0;
        }
        match view.show(ui, Id::new("commit-message-text").with(id), scroll_id, vs.scroll(scroll_id), text_rect, &look) {
            Some(MessageAct::Leave) => app.focus_commits(),
            Some(MessageAct::Copy(text)) => app.requests.push(PlatformRequest::Copy(text)),
            Some(MessageAct::Menu(selected)) => {
                let all = message.trim_end().to_string();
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
            None => {}
        }
        if let Some(p) = app.project_mut(id) {
            p.commit_message_view = view;
        }
        let info = Rect::new(head.x + t.s(14.0), text_rect.bottom() + t.s(4.0), head.w - t.s(28.0), t.s(16.0));
        let picked = app.project(id).map_or(0, |p| p.selected_commit_ids.len());
        if picked > 1 {
            // Several commits picked together (#72): how many, and their subjects above.
            ui.label(info, &lf!("{picked} commits picked: what they changed together", "选中了 {picked} 个提交：合在一起的改动"), t.font(11.0), t.text3);
        } else {
            // The hash at the right copies the full hash.
            let hash = commit.short_hash();
            let hash_font = t.mono(10.5);
            let hw = ui.text_width(&hash, hash_font).ceil();
            let icon = t.s(10.0);
            let b = Rect::new(info.right() - hw - icon - t.s(3.0), info.y, hw + icon + t.s(3.0), info.h);
            let r = ui.interact(Id::new("copy-hash"), b.inset(-t.s(2.0)));
            let color = if r.hovered { t.text2 } else { t.text3 };
            ui.label_with(Rect::new(b.x, b.y, hw + 1.0, b.h), &hash, hash_font, color, Align::Left, Overflow::Clip);
            ui.icon(Icon::Copy, Rect::new(b.right() - icon, b.center().y - icon / 2.0, icon, icon), color);
            ui.tooltip(&r, &l("Copy full hash", "复制完整哈希"));
            if r.clicked {
                app.requests.push(PlatformRequest::Copy(commit.hash.clone()));
                app.show_toast(lf!("Copied {hash}", "已复制 {hash}"));
            }
            let mut x = info.x;
            let (on_github, unpushed, branches) = app
                .project(id)
                .map(|p| (p.on_github, p.unpushed.contains(&commit.hash), p.commit_branches.clone()))
                .unwrap_or((false, false, None));
            if app.settings.author_avatars != AuthorAvatars::Off {
                let s = t.s(14.0);
                let picture = app.author_picture(&commit.email, on_github);
                components::author_avatar(ui, Rect::new(x, info.center().y - s / 2.0, s, s), &commit.author, picture.as_ref());
                x += s + t.s(5.0);
            }
            let text = format!("{}   {}", commit.author, date_time_text(commit.date));
            ui.label(Rect::new(x, info.y, (b.x - t.s(6.0) - x).max(0.0), info.h), &text, t.font(11.0), t.text3);
            let line = Rect::new(info.x, info.bottom() + t.s(2.0), info.w, t.s(16.0));
            components::branches_line(ui, Id::new("commit-branches").with(id), line, branches.as_deref(), unpushed);
        }
        if shows == LogDetails::All {
            ui.hline(area.x, area.y, area.w, t.hairline);
        }
        message_line = Some((area.y, view_h, text_h.min(most_message(panel.h, file_rows, |v| t.s(v)))));
        area.take_top(1.0);
    }
    if shows == LogDetails::Message {
        return;
    }

    let Some(p) = app.project(id) else { return };
    let list_id = ids::log_files();
    let memory = list_id.with(("files", id));
    let from = p.commit_files_from().to_string();
    let key = listing_key(app, id, p.commit_files.version(), FileList::Commit, &from);
    let listing = vs.listing(memory, key, |key| file_listing(&p.commit_files, key, false));
    let rows = &listing.rows;
    let selected = p.selected_commit_file_id.clone();
    let flat = app.settings.flat_list;
    let mut clicks = RowClicks::default();
    let row_h = t.s(24.0);
    let view = ListView::new(list_id, area, row_h, &listing.ids, selected.as_deref());
    let result = components::list(ui, vs.list(memory), view, |ui, i, r, _, _| {
        draw_change_row(ui, list_id, &rows[i], i, r, flat.then_some(from.as_str()), None, &mut clicks);
    });
    // After the files, so that it takes the clicks on the line over their first row.
    if let Some((line_y, shown, longest)) = message_line {
        message_divider(app, ui, rect, line_y, shown, longest);
    }
    let mut changed = false;
    if let Some(p) = app.project_mut(id) {
        if let Some(sel) = result.select.clone() {
            changed = p.selected_commit_file_id != sel;
            p.selected_commit_file_id = sel;
        }
        if let Some(i) = clicks.chevron {
            p.toggle_fold(&rows[i], FileList::Commit);
        }
    }
    if changed {
        // As above: the file's diff, which `picked_in_log` shows only when a browsed file was on screen.
        let browsing = app.project(id).is_some_and(|p| p.browsed_path.is_some() || p.revision_view.is_some() || !p.follows_list);
        app.picked_in_log(id, false);
        if !browsing {
            app.commit_file_selection_changed(id);
        }
    } else if result.select.is_some() {
        app.picked_in_list(id);
    }
    if let Some(i) = result.double_clicked {
        if rows[i].file().is_some() {
            app.pin_preview();
            app.focus_viewer();
        } else if let Some(p) = app.project_mut(id) {
            p.toggle_fold(&rows[i], FileList::Commit);
        }
    }
    if let Some((i, at)) = result.menu {
        let commit = app.project(id).and_then(|p| p.selected_commit().cloned());
        if let (Some(file), Some(commit)) = (rows[i].file().cloned(), commit) {
            let items = app.commit_file_menu(&file, &commit, id);
            app.open_menu(at, items);
        }
    }
    if let Some((key, mods, index)) = result.key {
        if !mods.none() {
            return;
        }
        let row = index.map(|i| &rows[i]);
        let handled = match key {
            Key::Left => {
                match row {
                    Some(r) if r.file().is_none() && r.expanded => {
                        if let Some(p) = app.project_mut(id) {
                            p.toggle_fold(r, FileList::Commit);
                        }
                    }
                    _ => app.focus_commits(),
                }
                true
            }
            Key::Right => {
                if let Some(r) = row.filter(|r| r.file().is_none() && !r.expanded) {
                    if let Some(p) = app.project_mut(id) {
                        p.toggle_fold(r, FileList::Commit);
                    }
                }
                true
            }
            Key::Enter => {
                match row {
                    Some(r) if r.file().is_none() => {
                        if let Some(p) = app.project_mut(id) {
                            p.toggle_fold(r, FileList::Commit);
                        }
                    }
                    _ => app.focus_viewer(),
                }
                true
            }
            Key::Escape => {
                app.focus_commits();
                true
            }
            _ => false,
        };
        if handled {
            ui.consume();
        }
    }
}

/// A clipboard that only keeps what a read-only field copies, to hand to the platform.
pub(super) struct CopiedText(pub Option<String>);

impl Clipboard for CopiedText {
    fn get(&mut self) -> Option<String> {
        None
    }
    fn set(&mut self, text: &str) {
        self.0 = Some(text.to_string());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The details under the commits go as high as leaves two and a half commits, and keep the height dragged to.
    #[test]
    fn the_details_take_what_they_were_dragged_to() {
        let room = 800.0;
        let most = most_details(room);
        assert_eq!(most, (room - 1.0 - 44.0 * 2.5).floor());
        assert_eq!(details_height(None, room), USUAL_DETAILS);
        assert_eq!(details_height(Some(600.0), room), 600.0);
        assert_eq!(details_height(Some(5000.0), room), most);
        assert_eq!(details_height(Some(0.0), room), LEAST_DETAILS);
        // In a short window the height dragged to waits for the room, and a row of commits stays.
        assert_eq!(details_height(Some(600.0), 400.0), most_details(400.0));
        assert_eq!(details_height(Some(600.0), 100.0), 100.0 - 1.0 - 44.0);
    }

    /// A long message keeps half the details; a commit with few files gives it the rest, one with many takes the
    /// other half, so a taller panel shows more of them.
    #[test]
    fn many_files_share_the_details_with_a_long_message() {
        // Around the message: 55 for who, when and the hash, the branches line (#82) and the gaps.
        let same = |v: f32| v;
        assert_eq!(message_room(600.0, 2, None, same), 600.0 - 55.0 - 24.0 * 2.0 - 8.0);
        assert_eq!(message_room(600.0, 40, None, same), 300.0);
        assert_eq!(message_room(100.0, 40, None, same), 68.0);
    }

    /// Dragged, the line under the message sets its room, between two lines and what leaves two files (#28).
    #[test]
    fn the_message_takes_what_its_line_was_dragged_to() {
        let same = |v: f32| v;
        assert_eq!(message_room(600.0, 40, Some(120.0), same), 120.0);
        assert_eq!(message_room(600.0, 40, Some(550.0), same), 600.0 - 55.0 - 24.0 * 2.0 - 8.0);
        assert_eq!(message_room(600.0, 1, Some(5000.0), same), 600.0 - 55.0 - 24.0 - 8.0);
        assert_eq!(message_room(600.0, 40, Some(0.0), same), LEAST_MESSAGE);
        // In details too short to leave two files, the message keeps its two lines.
        assert_eq!(message_room(100.0, 40, Some(80.0), same), LEAST_MESSAGE);
        // Heights are kept unscaled.
        let double = |v: f32| v * 2.0;
        assert_eq!(message_room(1200.0, 40, Some(120.0), double), 240.0);
    }
}
