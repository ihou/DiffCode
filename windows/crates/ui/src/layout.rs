//! Where each part of the window goes (#43): the sidebar, the list (Changes or Log), the viewer, the terminals, and the
//! Git graph once it is docked (#165).
//!
//! A window is laid out by one of seven plans, each a small tree of splits side by side or one above another, with a
//! part of the window at every leaf. Any part may be hidden: it leaves the tree, and a split left with one child gives
//! it all its room. One function places the parts that show, and the lines between them that resize them. The
//! horizontal plan (#233) is a single row whose columns remember their own widths and share a squeeze between them.
//!
//! The Mac app does the same in `WindowLayout.swift`, checked against the same `Tests/Layout/cases.txt`.

use crate::geom::Rect;

/// A part of the window, shown or hidden on its own.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Region {
    /// The projects over the file tree.
    Sidebar,
    /// Changes or Log, with the commit box or the selected commit's details.
    List,
    /// The diff or the file.
    Viewer,
    Terminal,
    /// The Git graph, docked over the list and the viewer (#165). Until it is, it drops down from a branch.
    Graph,
}

impl Region {
    pub const ALL: [Region; 5] = [Region::Sidebar, Region::List, Region::Viewer, Region::Terminal, Region::Graph];
    /// The parts every window has. The graph is one only while it is docked, and drawings of a plan leave it out.
    pub const USUAL: [Region; 4] = [Region::Sidebar, Region::List, Region::Viewer, Region::Terminal];

    pub fn key(self) -> &'static str {
        match self {
            Region::Sidebar => "sidebar",
            Region::List => "list",
            Region::Viewer => "viewer",
            Region::Terminal => "terminal",
            Region::Graph => "graph",
        }
    }

    /// The least it is given across the split it is in: wide in a row, tall in a column. Above or below another part
    /// the viewer may be as short as its `header` (#99): a terminal dragged up over it leaves the file's name and the
    /// buttons. The graph folds to its own, as tall.
    fn least(self, axis: Axis, header: f32) -> f32 {
        match (self, axis) {
            (Region::Sidebar, Axis::Row) => 200.0,
            (Region::Sidebar, Axis::Column) => 140.0,
            (Region::List, Axis::Row) => 236.0,
            (Region::List, Axis::Column) => 120.0,
            (Region::Viewer | Region::Graph, Axis::Row) => 280.0,
            (Region::Viewer | Region::Graph, Axis::Column) => header,
            (Region::Terminal, Axis::Row) => 200.0,
            (Region::Terminal, Axis::Column) => 120.0,
        }
    }
}

/// How a split lays its children: side by side, left to right, or one above another.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Axis {
    Row,
    Column,
}

/// A length the user sets by dragging a line, kept in the settings under `name`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum SizeKey {
    SidebarWidth,
    ListWidth,
    /// The list above the viewer (plan `ListTop`).
    ListHeight,
    TerminalHeight,
    /// The terminals as a column on the right (plan `TerminalRight`).
    TerminalWidth,
    /// The sidebar above the list (plan `Compact`).
    SidebarHeight,
    /// The column of the sidebar and the list (plan `Compact`).
    ColumnWidth,
    /// The docked Git graph (#165). Less than its header folds it to that.
    GraphHeight,
    /// The columns of the horizontal plan (#233). Kept apart from the other plans' lengths, so dragging a line there
    /// never changes another plan, and no column has a fixed upper limit there.
    HorizontalSidebarWidth,
    /// The Git graph as a column, left of Changes, in the horizontal plan (#233).
    GraphWidth,
    HorizontalListWidth,
    HorizontalTerminalWidth,
}

impl SizeKey {
    pub const ALL: [SizeKey; 12] = [
        SizeKey::SidebarWidth,
        SizeKey::ListWidth,
        SizeKey::ListHeight,
        SizeKey::TerminalHeight,
        SizeKey::TerminalWidth,
        SizeKey::SidebarHeight,
        SizeKey::ColumnWidth,
        SizeKey::GraphHeight,
        SizeKey::HorizontalSidebarWidth,
        SizeKey::GraphWidth,
        SizeKey::HorizontalListWidth,
        SizeKey::HorizontalTerminalWidth,
    ];

    /// What a drag in the horizontal plan may change, from the sidebar across to the terminals.
    pub const HORIZONTAL: [SizeKey; 4] =
        [SizeKey::HorizontalSidebarWidth, SizeKey::GraphWidth, SizeKey::HorizontalListWidth, SizeKey::HorizontalTerminalWidth];

    /// Its name in the settings, and in the cases.
    pub fn name(self) -> &'static str {
        match self {
            SizeKey::SidebarWidth => "sidebarWidth",
            SizeKey::ListWidth => "listWidth",
            SizeKey::ListHeight => "listHeight",
            SizeKey::TerminalHeight => "terminalHeight",
            SizeKey::TerminalWidth => "terminalWidth",
            SizeKey::SidebarHeight => "sidebarHeight",
            SizeKey::ColumnWidth => "columnWidth",
            SizeKey::GraphHeight => "graphHeight",
            SizeKey::HorizontalSidebarWidth => "horizontalSidebarWidth",
            SizeKey::GraphWidth => "graphWidth",
            SizeKey::HorizontalListWidth => "horizontalListWidth",
            SizeKey::HorizontalTerminalWidth => "horizontalTerminalWidth",
        }
    }

    pub fn from_name(name: &str) -> Option<SizeKey> {
        SizeKey::ALL.into_iter().find(|k| k.name() == name)
    }

    /// The least and the most it may be, whatever room the window has.
    pub fn range(self) -> (f32, f32) {
        match self {
            SizeKey::SidebarWidth => (200.0, 480.0),
            SizeKey::ListWidth | SizeKey::ColumnWidth => (236.0, 620.0),
            SizeKey::ListHeight | SizeKey::TerminalHeight => (120.0, f32::INFINITY),
            SizeKey::TerminalWidth | SizeKey::HorizontalSidebarWidth | SizeKey::HorizontalTerminalWidth => (200.0, f32::INFINITY),
            SizeKey::GraphWidth => (280.0, f32::INFINITY),
            SizeKey::HorizontalListWidth => (236.0, f32::INFINITY),
            SizeKey::SidebarHeight => (140.0, f32::INFINITY),
            SizeKey::GraphHeight => (0.0, f32::INFINITY),
        }
    }

    /// The most it may be where the parts of its split share `space`. The graph leaves what is under it room for a few
    /// changes over the commit box, or in a low window half the height.
    fn most(self, space: f32) -> f32 {
        match self {
            SizeKey::GraphHeight => (space - 240.0).max((space / 2.0).floor()),
            _ => self.range().1,
        }
    }

    pub fn default_value(self) -> f32 {
        match self {
            SizeKey::SidebarWidth | SizeKey::HorizontalSidebarWidth => 240.0,
            SizeKey::ListWidth | SizeKey::ColumnWidth | SizeKey::HorizontalListWidth => 300.0,
            SizeKey::ListHeight => 260.0,
            SizeKey::TerminalHeight => 280.0,
            SizeKey::TerminalWidth | SizeKey::HorizontalTerminalWidth => 460.0,
            SizeKey::SidebarHeight => 320.0,
            SizeKey::GraphHeight => 300.0,
            SizeKey::GraphWidth => 656.0,
        }
    }
}

/// Every length the user may set, as last set (unclamped: `solve` keeps each to what the window has room for).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Sizes {
    pub sidebar_width: f32,
    pub list_width: f32,
    pub list_height: f32,
    pub terminal_height: f32,
    pub terminal_width: f32,
    pub sidebar_height: f32,
    pub column_width: f32,
    pub graph_height: f32,
    /// The columns of the horizontal plan (#233). None until dragged there: the plan then takes the widths the sidebar,
    /// the list and the terminals have in the others.
    pub horizontal_sidebar_width: Option<f32>,
    pub graph_width: Option<f32>,
    pub horizontal_list_width: Option<f32>,
    pub horizontal_terminal_width: Option<f32>,
}

impl Default for Sizes {
    fn default() -> Self {
        Sizes {
            sidebar_width: SizeKey::SidebarWidth.default_value(),
            list_width: SizeKey::ListWidth.default_value(),
            list_height: SizeKey::ListHeight.default_value(),
            terminal_height: SizeKey::TerminalHeight.default_value(),
            terminal_width: SizeKey::TerminalWidth.default_value(),
            sidebar_height: SizeKey::SidebarHeight.default_value(),
            column_width: SizeKey::ColumnWidth.default_value(),
            graph_height: SizeKey::GraphHeight.default_value(),
            horizontal_sidebar_width: None,
            graph_width: None,
            horizontal_list_width: None,
            horizontal_terminal_width: None,
        }
    }
}

impl Sizes {
    pub fn get(&self, key: SizeKey) -> f32 {
        match key {
            SizeKey::SidebarWidth => self.sidebar_width,
            SizeKey::ListWidth => self.list_width,
            SizeKey::ListHeight => self.list_height,
            SizeKey::TerminalHeight => self.terminal_height,
            SizeKey::TerminalWidth => self.terminal_width,
            SizeKey::SidebarHeight => self.sidebar_height,
            SizeKey::ColumnWidth => self.column_width,
            SizeKey::GraphHeight => self.graph_height,
            SizeKey::HorizontalSidebarWidth => self.horizontal_sidebar_width.unwrap_or(self.sidebar_width),
            SizeKey::GraphWidth => self.graph_width.unwrap_or(SizeKey::GraphWidth.default_value()),
            SizeKey::HorizontalListWidth => self.horizontal_list_width.unwrap_or(self.list_width),
            SizeKey::HorizontalTerminalWidth => self.horizontal_terminal_width.unwrap_or(self.terminal_width),
        }
    }

    pub fn get_mut(&mut self, key: SizeKey) -> &mut f32 {
        match key {
            SizeKey::SidebarWidth => &mut self.sidebar_width,
            SizeKey::ListWidth => &mut self.list_width,
            SizeKey::ListHeight => &mut self.list_height,
            SizeKey::TerminalHeight => &mut self.terminal_height,
            SizeKey::TerminalWidth => &mut self.terminal_width,
            SizeKey::SidebarHeight => &mut self.sidebar_height,
            SizeKey::ColumnWidth => &mut self.column_width,
            SizeKey::GraphHeight => &mut self.graph_height,
            SizeKey::HorizontalSidebarWidth => self.horizontal_sidebar_width.get_or_insert(self.sidebar_width),
            SizeKey::GraphWidth => self.graph_width.get_or_insert(SizeKey::GraphWidth.default_value()),
            SizeKey::HorizontalListWidth => self.horizontal_list_width.get_or_insert(self.list_width),
            SizeKey::HorizontalTerminalWidth => self.horizontal_terminal_width.get_or_insert(self.terminal_width),
        }
    }

    /// The length as it is kept in the settings: None while it follows another.
    pub fn kept(&self, key: SizeKey) -> Option<f32> {
        match key {
            SizeKey::HorizontalSidebarWidth => self.horizontal_sidebar_width,
            SizeKey::GraphWidth => self.graph_width,
            SizeKey::HorizontalListWidth => self.horizontal_list_width,
            SizeKey::HorizontalTerminalWidth => self.horizontal_terminal_width,
            key => Some(self.get(key)),
        }
    }
}

/// One of the seven ways the window is laid out, picked from little floor plans.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Preset {
    /// The sidebar, the list, and the viewer with the terminals under it: the layout before there was a choice.
    #[default]
    Standard,
    /// The terminals across the whole bottom of the window, under the sidebar too.
    TerminalBottom,
    /// The terminals as a column on the right, the whole height of the window (#43).
    TerminalRight,
    /// The list on the right of the viewer.
    ListRight,
    /// The list across the top of the viewer.
    ListTop,
    /// The sidebar over the list in one column, for small screens.
    Compact,
    /// The sidebar, the Git graph, the list, the viewer and the terminals in one row, each the full height (#233).
    Horizontal,
}

impl Preset {
    pub const ALL: [Preset; 7] = [
        Preset::Standard,
        Preset::TerminalBottom,
        Preset::TerminalRight,
        Preset::ListRight,
        Preset::ListTop,
        Preset::Compact,
        Preset::Horizontal,
    ];

    /// Its name in the settings, and in the cases.
    pub fn key(self) -> &'static str {
        match self {
            Preset::Standard => "standard",
            Preset::TerminalBottom => "terminalBottom",
            Preset::TerminalRight => "terminalRight",
            Preset::ListRight => "listRight",
            Preset::ListTop => "listTop",
            Preset::Compact => "compact",
            Preset::Horizontal => "horizontal",
        }
    }

    pub fn from_key(key: &str) -> Option<Preset> {
        Preset::ALL.into_iter().find(|p| p.key() == key)
    }

    /// Its name where it is picked.
    pub fn title(self) -> String {
        use crate::core::lang::l;
        match self {
            Preset::Standard => l("Standard", "标准"),
            Preset::TerminalBottom => l("Full-Width Terminal", "终端通栏"),
            Preset::TerminalRight => l("Terminal Right", "终端在右"),
            Preset::ListRight => l("Changes Right", "变更在右"),
            Preset::ListTop => l("Changes on Top", "变更在上"),
            Preset::Compact => l("Compact", "紧凑"),
            Preset::Horizontal => l("Single Row", "横排"),
        }
    }

    /// The list lies across the window, wide and low: its commit box and a commit's details go to its right.
    pub fn list_across(self) -> bool {
        self == Preset::ListTop
    }

    /// The terminals stand in a column, narrow and tall: side by side they would be too narrow, so they stack.
    pub fn terminal_column(self) -> bool {
        matches!(self, Preset::TerminalRight | Preset::Horizontal)
    }

    fn plan(self) -> Node {
        use Node::{Leaf, Split};
        use Size::{Flex, Length};
        let sidebar = || (Leaf(Region::Sidebar), Length(SizeKey::SidebarWidth));
        let list = || (Leaf(Region::List), Length(SizeKey::ListWidth));
        let viewer = || (Leaf(Region::Viewer), Flex);
        let terminal = || (Leaf(Region::Terminal), Length(SizeKey::TerminalHeight));
        let graph = || (Leaf(Region::Graph), Length(SizeKey::GraphHeight));
        let viewer_over_terminal = || (Split(Axis::Column, vec![viewer(), terminal()]), Flex);
        // Docked, the graph lies over the list and the viewer (#165).
        let under_graph = |children| (Split(Axis::Column, vec![graph(), (Split(Axis::Row, children), Flex)]), Flex);
        match self {
            Preset::Standard => Split(Axis::Row, vec![sidebar(), under_graph(vec![list(), viewer_over_terminal()])]),
            Preset::TerminalBottom => Split(
                Axis::Column,
                vec![(Split(Axis::Row, vec![sidebar(), under_graph(vec![list(), viewer()])]), Flex), terminal()],
            ),
            Preset::TerminalRight => Split(
                Axis::Row,
                vec![sidebar(), under_graph(vec![list(), viewer()]), (Leaf(Region::Terminal), Length(SizeKey::TerminalWidth))],
            ),
            Preset::ListRight => Split(Axis::Row, vec![sidebar(), under_graph(vec![viewer_over_terminal(), list()])]),
            Preset::ListTop => Split(
                Axis::Row,
                vec![
                    sidebar(),
                    (
                        Split(
                            Axis::Column,
                            vec![graph(), (Leaf(Region::List), Length(SizeKey::ListHeight)), viewer(), terminal()],
                        ),
                        Flex,
                    ),
                ],
            ),
            Preset::Compact => Split(
                Axis::Row,
                vec![
                    (
                        Split(
                            Axis::Column,
                            vec![(Leaf(Region::Sidebar), Length(SizeKey::SidebarHeight)), (Leaf(Region::List), Flex)],
                        ),
                        Length(SizeKey::ColumnWidth),
                    ),
                    under_graph(vec![viewer_over_terminal()]),
                ],
            ),
            // Laid out by `place_horizontal` (#233), which also lets a line push its neighbours in turn.
            Preset::Horizontal => Split(
                Axis::Row,
                HORIZONTAL_ORDER.into_iter().map(|region| (Leaf(region), horizontal_key(region).map_or(Flex, Length))).collect(),
            ),
        }
    }
}

enum Node {
    Leaf(Region),
    Split(Axis, Vec<(Node, Size)>),
}

/// How much of a split a child takes: a length the user sets, or what the others leave. Each split has one child
/// that takes what is left; when it is hidden, the last child that shows takes it instead.
#[derive(Clone, Copy)]
enum Size {
    Length(SizeKey),
    Flex,
}

/// A line between two parts of the window, which resizes the one it belongs to.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Divider {
    /// The length it sets.
    pub key: SizeKey,
    /// The line itself, a pixel wide.
    pub line: Rect,
    /// The split it divides: in a row the line stands upright and moves sideways, in a column it lies flat.
    pub axis: Axis,
    /// +1 when the part it sizes lies before the line (dragging right or down makes it bigger), -1 after.
    pub sign: f32,
    /// The length as laid out, and the least and the most it may be in this window.
    pub length: f32,
    pub least: f32,
    pub most: f32,
}

impl Divider {
    /// The length after dragging the line `moved` (rightwards or downwards) from where it was when it was `start`.
    pub fn dragged(&self, start: f32, moved: f32) -> f32 {
        (start + self.sign * moved).clamp(self.least, self.most)
    }
}

/// Where everything that shows goes.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Solution {
    pub bounds: Rect,
    pub rects: Vec<(Region, Rect)>,
    pub dividers: Vec<Divider>,
}

impl Solution {
    pub fn rect(&self, region: Region) -> Option<Rect> {
        self.rects.iter().find(|(r, _)| *r == region).map(|(_, rect)| *rect)
    }

    /// Its top edge is the window's: its header is in the title bar's row.
    pub fn at_top(&self, region: Region) -> bool {
        self.rect(region).is_some_and(|r| (r.y - self.bounds.y).abs() < 0.5)
    }

    /// The part in the window's top left corner, under the Mac's traffic lights.
    pub fn top_left(&self) -> Option<Region> {
        let b = self.bounds;
        self.rects.iter().find(|(_, r)| (r.x - b.x).abs() < 0.5 && (r.y - b.y).abs() < 0.5).map(|(region, _)| *region)
    }

    /// The part in the window's top right corner, under the window buttons of Windows and Linux.
    pub fn top_right(&self) -> Option<Region> {
        let b = self.bounds;
        self.rects.iter().find(|(_, r)| (r.right() - b.right()).abs() < 0.5 && (r.y - b.y).abs() < 0.5).map(|(region, _)| *region)
    }

    /// Whose header carries the switches that show and hide the parts: the viewer's, or with the viewer hidden, the
    /// header in the window's top right corner.
    pub fn switches_host(&self) -> Option<Region> {
        if self.rect(Region::Viewer).is_some() { Some(Region::Viewer) } else { self.top_right() }
    }
}

/// The viewer's header and the line under it, at the interface's usual size.
pub const VIEWER_HEADER: f32 = 39.0;

/// Lays out `preset` in `bounds` with the parts in `shown`, at the lengths in `sizes` as far as there is room.
/// `header` is how tall the viewer's header is, with the line under it: the least the viewer is given.
pub fn solve(preset: Preset, shown: &[Region], bounds: Rect, sizes: &Sizes, header: f32) -> Solution {
    let mut solution = Solution { bounds, ..Solution::default() };
    if preset == Preset::Horizontal {
        place_horizontal(bounds, shown, sizes, header, &mut solution);
    } else {
        place(&preset.plan(), bounds, shown, sizes, header, &mut solution);
    }
    solution
}

// MARK: The horizontal plan (#233)

/// The columns of the horizontal plan, left to right, before the hidden ones leave.
const HORIZONTAL_ORDER: [Region; 5] = [Region::Sidebar, Region::Graph, Region::List, Region::Viewer, Region::Terminal];

/// The length a column keeps in the horizontal plan. The viewer has none: it takes what is left.
fn horizontal_key(region: Region) -> Option<SizeKey> {
    match region {
        Region::Sidebar => Some(SizeKey::HorizontalSidebarWidth),
        Region::Graph => Some(SizeKey::GraphWidth),
        Region::List => Some(SizeKey::HorizontalListWidth),
        Region::Viewer => None,
        Region::Terminal => Some(SizeKey::HorizontalTerminalWidth),
    }
}

/// The columns that show, left to right, with their widths and their leasts.
struct Columns {
    regions: Vec<Region>,
    widths: Vec<f32>,
    minima: Vec<f32>,
    /// The one that takes what is left: the viewer, or the rightmost one that shows when the viewer is hidden.
    flex: usize,
    /// The window is narrower than the leasts together: they share the room in proportion to them, and no line moves.
    narrow: bool,
}

impl Columns {
    /// How much the columns in `range` could still give up.
    fn spare(&self, range: std::ops::Range<usize>) -> f32 {
        range.map(|i| (self.widths[i] - self.minima[i]).max(0.0)).sum()
    }

    /// The column whose width the line after column `i` sets: the one on its far side from the flexible part.
    fn owner(&self, i: usize) -> usize {
        if i < self.flex { i } else { i + 1 }
    }
}

fn horizontal_columns(shown: &[Region], width: f32, sizes: &Sizes, header: f32) -> Option<Columns> {
    let regions: Vec<Region> = HORIZONTAL_ORDER.into_iter().filter(|r| shown.contains(r)).collect();
    let last = regions.len().checked_sub(1)?;
    let space = (width - last as f32).max(0.0);
    let minima: Vec<f32> = regions.iter().map(|r| r.least(Axis::Row, header)).collect();
    let flex = regions.iter().position(|r| *r == Region::Viewer).unwrap_or(last);
    let least: f32 = minima.iter().sum();
    let narrow = space < least;
    let mut widths: Vec<f32> = if narrow {
        minima.iter().map(|m| (m * space / least).floor()).collect()
    } else {
        // Each column above its least gives up the same share of that excess, the remainder going to the flexible one.
        let wanted: Vec<f32> =
            regions.iter().zip(&minima).map(|(r, m)| horizontal_key(*r).map_or(*m, |key| sizes.get(key).round().max(*m))).collect();
        let room = space - least;
        let over: f32 = wanted.iter().zip(&minima).enumerate().filter(|&(i, _)| i != flex).map(|(_, (w, m))| w - m).sum();
        wanted.iter().zip(&minima).map(|(w, m)| if over <= room { *w } else { m + ((w - m) * room / over).floor() }).collect()
    };
    let used: f32 = widths.iter().enumerate().filter(|&(i, _)| i != flex).map(|(_, w)| w).sum();
    widths[flex] = space - used;
    Some(Columns { regions, widths, minima, flex, narrow })
}

fn place_horizontal(bounds: Rect, shown: &[Region], sizes: &Sizes, header: f32, out: &mut Solution) {
    let Some(columns) = horizontal_columns(shown, bounds.w, sizes, header) else { return };
    let count = columns.regions.len();
    let mut at = bounds.x;
    for i in 0..count {
        out.rects.push((columns.regions[i], Rect::new(at, bounds.y, columns.widths[i], bounds.h)));
        at += columns.widths[i];
        if i + 1 == count {
            break;
        }
        let owner = columns.owner(i);
        let Some(key) = horizontal_key(columns.regions[owner]) else { unreachable!("only the flexible part has no length") };
        let length = columns.widths[owner];
        // A line may move until every column on the side it pushes from is down to its least.
        let (least, most) = if columns.narrow {
            (length, length)
        } else {
            (columns.minima[owner], length + if i < columns.flex { columns.spare(i + 1..count) } else { columns.spare(0..i + 1) })
        };
        let sign = if i < columns.flex { 1.0 } else { -1.0 };
        out.dividers.push(Divider { key, line: Rect::new(at, bounds.y, 1.0, bounds.h), axis: Axis::Row, sign, length, least, most });
        at += 1.0;
    }
}

/// `base` with the widths the horizontal plan is showing, under the keys that store them. The flexible column's is left
/// to `solve`, which works it out as the remainder.
pub fn horizontal_snapshot(solution: &Solution, base: &Sizes) -> Sizes {
    let mut snapshot = *base;
    let shown: Vec<Region> = HORIZONTAL_ORDER.into_iter().filter(|r| solution.rect(*r).is_some()).collect();
    let Some(last) = shown.last() else { return snapshot };
    let flex = if shown.contains(&Region::Viewer) { Region::Viewer } else { *last };
    for region in shown.into_iter().filter(|r| *r != flex) {
        if let (Some(key), Some(rect)) = (horizontal_key(region), solution.rect(region)) {
            *snapshot.get_mut(key) = rect.w;
        }
    }
    snapshot
}

/// The keys whose widths differ between the start of a drag and its result. Keeping only these leaves columns that held a
/// temporary squeeze (or are hidden, or are the flexible one) out of the settings.
pub fn horizontal_changes(start: &Sizes, result: &Sizes) -> Vec<SizeKey> {
    SizeKey::HORIZONTAL.into_iter().filter(|key| start.get(*key) != result.get(*key)).collect()
}

/// Drags the line that carries `key` in the horizontal plan by `moved` from the widths in `start`, which were taken when
/// the drag began. It is measured from that start every time, so pulling back returns every column exactly. The column
/// next to the line grows, and the columns on the other side give up room from the nearest outward, each down to its
/// least; if they all reach it the line stops. None only when the window is too narrow for a line to move, or the line is
/// not there.
pub fn horizontal_drag(key: SizeKey, moved: f32, shown: &[Region], bounds: Rect, start: &Sizes) -> Option<Sizes> {
    let mut columns = horizontal_columns(shown, bounds.w, start, VIEWER_HEADER).filter(|c| !c.narrow)?;
    let count = columns.regions.len();
    let line = (0..count - 1).find(|i| horizontal_key(columns.regions[columns.owner(*i)]) == Some(key))?;
    let moved = moved.round();
    // The column that grows, and those that give it the room, the nearest first.
    let (grows, gives): (usize, Vec<usize>) =
        if moved > 0.0 { (line, (line + 1..count).collect()) } else { (line + 1, (0..=line).rev().collect()) };
    let spare = if moved > 0.0 { columns.spare(line + 1..count) } else { columns.spare(0..line + 1) };
    let step = moved.abs().min(spare);
    if step <= 0.0 {
        return Some(*start);
    }
    let mut left = step;
    for i in gives {
        let given = left.min((columns.widths[i] - columns.minima[i]).max(0.0));
        columns.widths[i] -= given;
        left -= given;
    }
    columns.widths[grows] += step;
    let mut result = *start;
    for (i, region) in columns.regions.iter().enumerate().filter(|&(i, _)| i != columns.flex) {
        if let Some(key) = horizontal_key(*region) {
            *result.get_mut(key) = columns.widths[i];
        }
    }
    Some(result)
}

fn visible(node: &Node, shown: &[Region]) -> bool {
    match node {
        Node::Leaf(region) => shown.contains(region),
        Node::Split(_, children) => children.iter().any(|(child, _)| visible(child, shown)),
    }
}

/// The children of a split along `axis` that show. One that takes what is left, and with what it hides is a split along
/// `axis` too, stands aside for its own: without the graph, the list and the viewer share a row with the sidebar, and all
/// give up room alike.
fn showing<'a>(children: &'a [(Node, Size)], axis: Axis, shown: &[Region]) -> Vec<&'a (Node, Size)> {
    let mut out = Vec::new();
    for child in children.iter().filter(|(c, _)| visible(c, shown)) {
        let mut inner = None;
        if matches!(child.1, Size::Flex) {
            let mut node = &child.0;
            while let Node::Split(along, kids) = node {
                if *along == axis {
                    inner = Some(showing(kids, axis, shown));
                    break;
                }
                let mut left = kids.iter().filter(|(c, _)| visible(c, shown));
                match (left.next(), left.next()) {
                    (Some((only, _)), None) => node = only,
                    _ => break,
                }
            }
        }
        match inner {
            Some(kids) => out.extend(kids),
            None => out.push(child),
        }
    }
    out
}

/// The least a node takes along `axis`.
fn least(node: &Node, axis: Axis, shown: &[Region], header: f32) -> f32 {
    match node {
        Node::Leaf(region) => {
            if shown.contains(region) { region.least(axis, header) } else { 0.0 }
        }
        Node::Split(along, children) => {
            let kids: Vec<f32> =
                children.iter().filter(|(c, _)| visible(c, shown)).map(|(c, _)| least(c, axis, shown, header)).collect();
            if kids.is_empty() {
                0.0
            } else if *along == axis {
                kids.iter().sum::<f32>() + (kids.len() - 1) as f32
            } else {
                kids.iter().cloned().fold(0.0, f32::max)
            }
        }
    }
}

fn place(node: &Node, rect: Rect, shown: &[Region], sizes: &Sizes, header: f32, out: &mut Solution) {
    let (axis, children) = match node {
        Node::Leaf(region) => {
            if shown.contains(region) {
                out.rects.push((*region, rect));
            }
            return;
        }
        Node::Split(axis, children) => (*axis, children),
    };
    let kids = showing(children, axis, shown);
    match kids.len() {
        0 => return,
        1 => return place(&kids[0].0, rect, shown, sizes, header, out),
        _ => {}
    }
    let flex = kids.iter().position(|(_, s)| matches!(s, Size::Flex)).unwrap_or(kids.len() - 1);
    let total = if axis == Axis::Row { rect.w } else { rect.h };
    let mins: Vec<f32> = kids.iter().map(|(c, _)| least(c, axis, shown, header)).collect();
    let space = total - (kids.len() - 1) as f32;
    // Each length as set, within its range and no less than what it holds needs. When they leave the flexible part
    // less than it needs, each gives up the same share of what it has over its least, so a window made narrower
    // takes from them all alike rather than from whichever comes last.
    let budget = space - mins[flex];
    let mut lower = vec![0.0; kids.len()];
    let mut higher = vec![0.0; kids.len()];
    let mut wanted = vec![0.0; kids.len()];
    for (i, (_, size)) in kids.iter().enumerate() {
        let Size::Length(key) = size else { continue };
        if i == flex {
            continue;
        }
        lower[i] = key.range().0.max(mins[i]);
        higher[i] = key.most(space).max(lower[i]);
        wanted[i] = sizes.get(*key).round().clamp(lower[i], higher[i]);
    }
    let floor: f32 = lower.iter().sum();
    let over: f32 = wanted.iter().zip(&lower).map(|(w, l)| w - l).sum();
    let room = (budget - floor).max(0.0);
    let mut lengths: Vec<f32> = (0..kids.len())
        .map(|i| if i == flex || over <= room { wanted[i] } else { (lower[i] + (wanted[i] - lower[i]) * room / over).floor() })
        .collect();
    let used: f32 = lengths.iter().enumerate().filter(|&(i, _)| i != flex).map(|(_, l)| l).sum();
    lengths[flex] = (space - used).max(0.0);
    // Dragged, a length may grow until the flexible part is down to its least.
    let ranges: Vec<(f32, f32)> =
        (0..kids.len()).map(|i| (lower[i], (budget - (used - lengths[i])).min(higher[i]).max(lower[i]))).collect();
    let mut at = if axis == Axis::Row { rect.x } else { rect.y };
    for (i, (child, _)) in kids.iter().enumerate() {
        let length = lengths[i];
        let part = match axis {
            Axis::Row => Rect::new(at, rect.y, length, rect.h),
            Axis::Column => Rect::new(rect.x, at, rect.w, length),
        };
        place(child, part, shown, sizes, header, out);
        at += length;
        if i + 1 < kids.len() {
            // The line belongs to the length on the far side of it from the flexible part.
            let owner = if i < flex { i } else { i + 1 };
            let Size::Length(key) = kids[owner].1 else { unreachable!("only the flexible part has no length") };
            let line = match axis {
                Axis::Row => Rect::new(at, rect.y, 1.0, rect.h),
                Axis::Column => Rect::new(rect.x, at, rect.w, 1.0),
            };
            let (least, most) = ranges[owner];
            out.dividers.push(Divider { key, line, axis, sign: if i < flex { 1.0 } else { -1.0 }, length: lengths[owner], least, most });
            at += 1.0;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn number(v: f32) -> String {
        if v == v.round() { format!("{}", v as i64) } else { format!("{:.2}", v) }
    }

    fn rect(r: Rect) -> String {
        format!("{},{} {}x{}", number(r.x), number(r.y), number(r.w), number(r.h))
    }

    /// A solution in the words of `Tests/Layout/cases.txt`.
    fn describe(s: &Solution) -> String {
        let mut out = String::new();
        for (region, r) in &s.rects {
            out += &format!("{} {}\n", region.key(), rect(*r));
        }
        for d in &s.dividers {
            let sign = if d.sign > 0.0 { "+" } else { "-" };
            out += &format!("| {} {} {} {} {}...{}\n", d.key.name(), rect(d.line), sign, number(d.length), number(d.least), number(d.most));
        }
        out += &format!("host {}\n", s.switches_host().map_or("none", |r| r.key()));
        out
    }

    /// `standard 1300x860 sidebar list viewer terminal`, then sizes that differ from the defaults (`terminalHeight=500`).
    fn run(input: &str) -> String {
        let mut words = input.split_whitespace();
        let preset = Preset::from_key(words.next().expect("a plan")).expect("a known plan");
        let (w, h) = words.next().expect("a window size").split_once('x').expect("WxH");
        let bounds = Rect::new(0.0, 0.0, w.parse().unwrap(), h.parse().unwrap());
        let mut shown = Vec::new();
        let mut sizes = Sizes::default();
        for word in words {
            if let Some((key, value)) = word.split_once('=') {
                *sizes.get_mut(SizeKey::from_name(key).expect("a known size")) = value.parse().unwrap();
            } else {
                shown.push(*Region::ALL.iter().find(|r| r.key() == word).expect("a known part"));
            }
        }
        describe(&solve(preset, &shown, bounds, &sizes, VIEWER_HEADER))
    }

    const CASES: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../Tests/Layout/cases.txt");

    /// Each case: `=== name`, the input line, `--->`, then what `describe` says. With DIF_LAYOUT_BLESS set, the file is
    /// written back with what this port says instead, to be read over before it is kept.
    #[test]
    fn cases() {
        let whole = std::fs::read_to_string(CASES).expect("Tests/Layout/cases.txt is read");
        let mut blessed = String::new();
        let mut failures = Vec::new();
        for case in whole.split("=== ").skip(1) {
            let (name, rest) = case.split_once('\n').unwrap();
            let (input, expected) = rest.split_once("--->\n").unwrap_or((rest, ""));
            let actual = run(input.trim());
            if actual.trim() != expected.trim() {
                failures.push(format!("=== {name}\nexpected:\n{expected}\nactual:\n{actual}"));
            }
            blessed += &format!("=== {name}\n{}\n--->\n{actual}\n", input.trim());
        }
        if std::env::var_os("DIF_LAYOUT_BLESS").is_some() {
            std::fs::write(CASES, blessed.trim_end().to_string() + "\n").unwrap();
            return;
        }
        assert!(failures.is_empty(), "{}", failures.join("\n"));
    }

    #[test]
    fn every_plan_has_every_part_once() {
        let bounds = Rect::new(0.0, 0.0, 1600.0, 1000.0);
        for preset in Preset::ALL {
            let s = solve(preset, &Region::ALL, bounds, &Sizes::default(), VIEWER_HEADER);
            for region in Region::ALL {
                assert_eq!(s.rects.iter().filter(|(r, _)| *r == region).count(), 1, "{preset:?} {region:?}");
            }
            // The parts and the lines between them cover the window, with nothing over anything else.
            let area: f32 = s.rects.iter().map(|(_, r)| r.w * r.h).sum::<f32>() + s.dividers.iter().map(|d| d.line.w * d.line.h).sum::<f32>();
            assert!((area - bounds.w * bounds.h).abs() < 0.5, "{preset:?}");
        }
    }

    #[test]
    fn a_hidden_part_gives_its_room_to_the_others() {
        let bounds = Rect::new(0.0, 0.0, 1300.0, 860.0);
        for preset in Preset::ALL {
            for hidden in Region::ALL {
                let shown: Vec<Region> = Region::ALL.into_iter().filter(|r| *r != hidden).collect();
                let s = solve(preset, &shown, bounds, &Sizes::default(), VIEWER_HEADER);
                assert!(s.rect(hidden).is_none());
                let area: f32 = s.rects.iter().map(|(_, r)| r.w * r.h).sum::<f32>() + s.dividers.iter().map(|d| d.line.w * d.line.h).sum::<f32>();
                assert!((area - bounds.w * bounds.h).abs() < 0.5, "{preset:?} without {hidden:?}");
            }
        }
    }

    #[test]
    fn dragging_keeps_to_the_room_there_is() {
        let s = solve(Preset::Standard, &Region::USUAL, Rect::new(0.0, 0.0, 1300.0, 860.0), &Sizes::default(), VIEWER_HEADER);
        let terminal = s.dividers.iter().find(|d| d.key == SizeKey::TerminalHeight).unwrap();
        // Up makes the terminals taller, as far as the viewer's least.
        assert_eq!(terminal.dragged(280.0, -100.0), 380.0);
        assert_eq!(terminal.dragged(280.0, -10_000.0), terminal.most);
        assert_eq!(terminal.dragged(280.0, 10_000.0), 120.0);
    }

    /// Dragged up, the terminals cover the viewer but for its header, however tall the interface makes it (#99); the
    /// sidebar and the list beside them stay as they are.
    #[test]
    fn the_terminals_may_cover_the_viewer_but_for_its_header() {
        let bounds = Rect::new(0.0, 0.0, 1300.0, 860.0);
        let s = solve(Preset::Standard, &Region::USUAL, bounds, &Sizes::default(), 53.0);
        let terminal = s.dividers.iter().find(|d| d.key == SizeKey::TerminalHeight).unwrap();
        let most = terminal.dragged(280.0, -10_000.0);
        assert_eq!(most, 860.0 - 53.0 - 1.0);
        let mut sizes = Sizes::default();
        *sizes.get_mut(SizeKey::TerminalHeight) = most;
        let covered = solve(Preset::Standard, &Region::USUAL, bounds, &sizes, 53.0);
        assert_eq!(covered.rect(Region::Viewer).map(|r| r.h), Some(53.0));
        assert_eq!(covered.rect(Region::Sidebar).map(|r| r.h), Some(860.0));
        assert_eq!(covered.rect(Region::List).map(|r| r.h), Some(860.0));
    }

    // The horizontal plan (#233): the same as the Mac's tests.

    const WIDE: Rect = Rect { x: 0.0, y: 0.0, w: 3440.0, h: 1440.0 };
    const ROW: [Region; 5] = HORIZONTAL_ORDER;

    fn row(shown: &[Region], bounds: Rect, sizes: &Sizes) -> Solution {
        solve(Preset::Horizontal, shown, bounds, sizes, VIEWER_HEADER)
    }

    fn widths(s: &Solution) -> Vec<f32> {
        s.rects.iter().map(|(_, r)| r.w).collect()
    }

    /// The widths on screen after dragging the line of `key` by `moved`.
    fn after(key: SizeKey, moved: f32, shown: &[Region], bounds: Rect, from: &Sizes) -> Vec<f32> {
        let start = horizontal_snapshot(&row(shown, bounds, from), from);
        widths(&row(shown, bounds, &horizontal_drag(key, moved, shown, bounds, &start).expect("a line that moves")))
    }

    #[test]
    fn a_line_of_the_single_row_pushes_its_neighbours_in_turn() {
        let sizes = Sizes::default();
        assert_eq!(widths(&row(&ROW, WIDE, &sizes)), [240.0, 656.0, 300.0, 1780.0, 460.0]);
        use SizeKey::{GraphWidth, HorizontalListWidth, HorizontalSidebarWidth, HorizontalTerminalWidth};
        // Rightwards the column before the line grows, and the nearest after it gives first.
        assert_eq!(after(HorizontalSidebarWidth, 100.0, &ROW, WIDE, &sizes), [340.0, 556.0, 300.0, 1780.0, 460.0]);
        assert_eq!(after(HorizontalSidebarWidth, 400.0, &ROW, WIDE, &sizes), [640.0, 280.0, 276.0, 1780.0, 460.0]);
        assert_eq!(after(HorizontalSidebarWidth, 500.0, &ROW, WIDE, &sizes), [740.0, 280.0, 236.0, 1720.0, 460.0]);
        assert_eq!(after(HorizontalSidebarWidth, 9999.0, &ROW, WIDE, &sizes), [2440.0, 280.0, 236.0, 280.0, 200.0]);
        // Leftwards the one after the line grows.
        assert_eq!(after(GraphWidth, -100.0, &ROW, WIDE, &sizes), [240.0, 556.0, 400.0, 1780.0, 460.0]);
        assert_eq!(after(GraphWidth, -400.0, &ROW, WIDE, &sizes), [216.0, 280.0, 700.0, 1780.0, 460.0]);
        assert_eq!(after(HorizontalListWidth, -9999.0, &ROW, WIDE, &sizes), [200.0, 280.0, 236.0, 2260.0, 460.0]);
        // The terminals lie after their line.
        assert_eq!(after(HorizontalTerminalWidth, -300.0, &ROW, WIDE, &sizes), [240.0, 656.0, 300.0, 1480.0, 760.0]);
        assert_eq!(after(HorizontalTerminalWidth, 9999.0, &ROW, WIDE, &sizes), [240.0, 656.0, 300.0, 2040.0, 200.0]);
    }

    #[test]
    fn the_columns_cover_the_window_however_a_line_is_dragged() {
        let bounds = Rect::new(0.0, 0.0, 1500.0, 900.0);
        for shown in [&ROW[..], &[Region::Sidebar, Region::List, Region::Viewer], &[Region::Graph, Region::List, Region::Terminal]] {
            let sizes = Sizes::default();
            let laid = row(shown, bounds, &sizes);
            let start = horizontal_snapshot(&laid, &sizes);
            assert_eq!(row(shown, bounds, &start), laid, "a snapshot changes nothing");
            for line in &laid.dividers {
                for moved in [-2000.0, -333.0, -1.0, 0.0, 1.0, 57.0, 2000.0] {
                    let dragged = horizontal_drag(line.key, moved, shown, bounds, &start).unwrap();
                    let s = row(shown, bounds, &dragged);
                    assert_eq!(widths(&s).iter().sum::<f32>() + s.dividers.len() as f32, bounds.w, "{shown:?} {} {moved}", line.key.name());
                    // The line is where the pointer took it, as far as it goes.
                    let now = s.dividers.iter().find(|d| d.key == line.key).unwrap();
                    let length = (line.length + line.sign * moved).clamp(line.least, line.most);
                    assert_eq!(now.length, length, "{shown:?} {} {moved}", line.key.name());
                    for (region, r) in &s.rects {
                        assert!(r.w >= region.least(Axis::Row, VIEWER_HEADER), "{region:?} {}", r.w);
                    }
                }
                assert_eq!(horizontal_drag(line.key, 0.0, shown, bounds, &start), Some(start), "pulled back, it is as it was");
            }
        }
    }

    #[test]
    fn no_line_moves_in_a_window_too_narrow_for_the_row() {
        let bounds = Rect::new(0.0, 0.0, 880.0, 520.0);
        let sizes = Sizes::default();
        assert_eq!(horizontal_drag(SizeKey::GraphWidth, 50.0, &ROW, bounds, &sizes), None);
        // Nor one that is not there.
        assert_eq!(horizontal_drag(SizeKey::GraphWidth, 50.0, &[Region::List, Region::Viewer], WIDE, &sizes), None);
        assert_eq!(horizontal_drag(SizeKey::GraphHeight, 50.0, &ROW, WIDE, &sizes), None);
    }

    /// In a window that squeezes the columns, only those the drag changed are to be kept.
    #[test]
    fn a_squeeze_is_not_taken_for_a_wish() {
        let bounds = Rect::new(0.0, 0.0, 1500.0, 900.0);
        let sizes = Sizes::default();
        let laid = row(&ROW, bounds, &sizes);
        assert!(widths(&laid)[0] < 240.0, "squeezed: {:?}", widths(&laid));
        let start = horizontal_snapshot(&laid, &sizes);
        let result = horizontal_drag(SizeKey::GraphWidth, 20.0, &ROW, bounds, &start).unwrap();
        assert_eq!(horizontal_changes(&start, &result), [SizeKey::GraphWidth, SizeKey::HorizontalListWidth]);
        assert_eq!(horizontal_changes(&start, &start), []);
    }
}
