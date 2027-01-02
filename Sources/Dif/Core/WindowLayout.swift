import CoreGraphics
import Foundation

/// Where each part of the window goes (#43): the sidebar, the list (Changes or Log), the viewer, the terminals, and the
/// Git graph once it is docked (#165).
///
/// A window is laid out by one of seven plans, each a small tree of splits side by side or one above another, with a
/// part of the window at every leaf. Any part may be hidden: it leaves the tree, and a split left with one child gives
/// it all its room. One function places the parts that show, and the lines between them that resize them. The
/// horizontal plan (#233) is a single row whose columns remember their own widths and share a squeeze between them.
///
/// The Windows and Linux app does the same in `layout.rs`, checked against the same `Tests/Layout/cases.txt`.
enum WindowLayout {
    /// A part of the window, shown or hidden on its own.
    enum Region: String, CaseIterable, Sendable, Codable {
        /// The projects over the file tree.
        case sidebar
        /// Changes or Log, with the commit box or the selected commit's details.
        case list
        /// The diff or the file.
        case viewer
        case terminal
        /// The Git graph, docked over the list and the viewer (#165). Until it is, it drops down from a branch.
        case graph

        /// The parts every window has. The graph is one only while it is docked, and drawings of a plan leave it out.
        static let usual: Set<Region> = [.sidebar, .list, .viewer, .terminal]

        /// The least it is given across the split it is in: wide in a row, tall in a column. Above or below
        /// another part the viewer may be as short as its `header` (#99): a terminal dragged up over it leaves
        /// the file's name and the buttons. The graph folds to its own, as tall.
        func least(_ axis: Axis, header: Double) -> Double {
            switch (self, axis) {
            case (.sidebar, .row): 200
            case (.sidebar, .column): 140
            case (.list, .row): 236
            case (.list, .column): 120
            case (.viewer, .row), (.graph, .row): 280
            case (.viewer, .column), (.graph, .column): header
            case (.terminal, .row): 200
            case (.terminal, .column): 120
            }
        }
    }

    /// How a split lays its children: side by side, left to right, or one above another.
    enum Axis: String, Sendable, Codable {
        case row, column
    }

    /// A length the user sets by dragging a line, kept in the settings under its raw value.
    enum SizeKey: String, CaseIterable, Sendable {
        case sidebarWidth
        case listWidth
        /// The list above the viewer (plan `listTop`).
        case listHeight
        case terminalHeight
        /// The terminals as a column on the right (plan `terminalRight`).
        case terminalWidth
        /// The sidebar above the list (plan `compact`).
        case sidebarHeight
        /// The column of the sidebar and the list (plan `compact`).
        case columnWidth
        /// The docked Git graph (#165). Less than its header folds it to that.
        case graphHeight
        /// The columns of the horizontal plan (#233). Kept apart from the other plans' lengths, so dragging a line
        /// there never changes another plan, and no column has a fixed upper limit there.
        case horizontalSidebarWidth
        /// The Git graph as a column, left of Changes, in the horizontal plan (#233).
        case graphWidth
        case horizontalListWidth
        case horizontalTerminalWidth

        /// The least and the most it may be, whatever room the window has.
        var range: (lower: Double, upper: Double) {
            switch self {
            case .sidebarWidth: (200, 480)
            case .listWidth, .columnWidth: (236, 620)
            case .listHeight, .terminalHeight: (120, .infinity)
            case .terminalWidth: (200, .infinity)
            case .sidebarHeight: (140, .infinity)
            case .graphHeight: (0, .infinity)
            case .horizontalSidebarWidth: (200, .infinity)
            case .graphWidth: (280, .infinity)
            case .horizontalListWidth: (236, .infinity)
            case .horizontalTerminalWidth: (200, .infinity)
            }
        }

        /// The most it may be where the parts of its split share `space`. The graph leaves what is under it room for a
        /// few changes over the commit box, or in a low window half the height.
        func most(in space: Double) -> Double {
            self == .graphHeight ? max(space - 240, (space / 2).rounded(.down)) : range.upper
        }

        var defaultValue: Double {
            switch self {
            case .sidebarWidth: 240
            case .listWidth, .columnWidth: 300
            case .listHeight: 260
            case .terminalHeight: 280
            case .terminalWidth: 460
            case .sidebarHeight: 320
            case .graphHeight: 300
            case .horizontalSidebarWidth: 240
            case .graphWidth: 656
            case .horizontalListWidth: 300
            case .horizontalTerminalWidth: 460
            }
        }
    }

    /// Every length the user may set, as last set (unclamped: `solve` keeps each to what the window has room for).
    struct Sizes: Equatable, Sendable {
        var values: [SizeKey: Double] = [:]

        subscript(key: SizeKey) -> Double {
            get { values[key] ?? key.defaultValue }
            set { values[key] = newValue }
        }

        /// Alike when every length is, a default set or not.
        static func == (a: Sizes, b: Sizes) -> Bool { SizeKey.allCases.allSatisfy { a[$0] == b[$0] } }
    }

    /// One of the seven ways the window is laid out, picked from little floor plans.
    enum Preset: String, CaseIterable, Sendable, Codable {
        /// The sidebar, the list, and the viewer with the terminals under it: the layout before there was a choice.
        case standard
        /// The terminals across the whole bottom of the window, under the sidebar too.
        case terminalBottom
        /// The terminals as a column on the right, the whole height of the window (#43).
        case terminalRight
        /// The list on the right of the viewer.
        case listRight
        /// The list across the top of the viewer.
        case listTop
        /// The sidebar over the list in one column, for small screens.
        case compact
        /// The sidebar, the Git graph, the list, the viewer and the terminals in one row, each the full height (#233).
        case horizontal

        /// The list lies across the window, wide and low: its commit box and a commit's details go to its right.
        var listAcross: Bool { self == .listTop }

        /// The terminals stand in a column, narrow and tall: side by side they would be too narrow, so they stack.
        var terminalColumn: Bool { self == .terminalRight || self == .horizontal }

        var plan: Node {
            let sidebar = Child(.leaf(.sidebar), .length(.sidebarWidth))
            let list = Child(.leaf(.list), .length(.listWidth))
            let viewer = Child(.leaf(.viewer), .flex)
            let terminal = Child(.leaf(.terminal), .length(.terminalHeight))
            let viewerOverTerminal = Child(.split(.column, [viewer, terminal]), .flex)
            // Docked, the graph lies over the list and the viewer (#165).
            func underGraph(_ children: [Child]) -> Child {
                Child(.split(.column, [Child(.leaf(.graph), .length(.graphHeight)), Child(.split(.row, children), .flex)]), .flex)
            }
            switch self {
            case .standard:
                return .split(.row, [sidebar, underGraph([list, viewerOverTerminal])])
            case .terminalBottom:
                return .split(.column, [Child(.split(.row, [sidebar, underGraph([list, viewer])]), .flex), terminal])
            case .terminalRight:
                return .split(.row, [sidebar, underGraph([list, viewer]), Child(.leaf(.terminal), .length(.terminalWidth))])
            case .listRight:
                return .split(.row, [sidebar, underGraph([viewerOverTerminal, list])])
            case .listTop:
                return .split(.row, [sidebar, Child(.split(.column, [Child(.leaf(.graph), .length(.graphHeight)),
                                                                     Child(.leaf(.list), .length(.listHeight)), viewer, terminal]), .flex)])
            case .compact:
                return .split(.row, [Child(.split(.column, [Child(.leaf(.sidebar), .length(.sidebarHeight)),
                                                            Child(.leaf(.list), .flex)]), .length(.columnWidth)),
                                     underGraph([viewerOverTerminal])])
            case .horizontal:
                // Laid out by `placeHorizontal` (#233), which also lets a line push its neighbours in turn.
                return .split(.row, [Child(.leaf(.sidebar), .length(.horizontalSidebarWidth)),
                                     Child(.leaf(.graph), .length(.graphWidth)),
                                     Child(.leaf(.list), .length(.horizontalListWidth)),
                                     viewer,
                                     Child(.leaf(.terminal), .length(.horizontalTerminalWidth))])
            }
        }
    }

    indirect enum Node {
        case leaf(Region)
        case split(Axis, [Child])
    }

    /// How much of a split a child takes: a length the user sets, or what the others leave. Each split has one child
    /// that takes what is left; when it is hidden, the last child that shows takes it instead.
    enum Size {
        case length(SizeKey)
        case flex
    }

    struct Child {
        var node: Node
        var size: Size
        init(_ node: Node, _ size: Size) {
            self.node = node
            self.size = size
        }
    }

    /// A line between two parts of the window, which resizes the one it belongs to.
    struct Divider: Equatable, Sendable {
        /// The length it sets.
        var key: SizeKey
        /// The line itself, a point wide.
        var line: CGRect
        /// The split it divides: in a row the line stands upright and moves sideways, in a column it lies flat.
        var axis: Axis
        /// +1 when the part it sizes lies before the line (dragging right or down makes it bigger), -1 after.
        var sign: Double
        /// The length as laid out, and the least and the most it may be in this window.
        var length: Double
        var least: Double
        var most: Double
        /// Where it belongs in a custom layout's tree; nil for one of the built-in plans.
        var plan: PlanDivider? = nil

        /// Unique among the dividers of one solution: a built-in's by its key, a custom tree's by where it stands.
        var identity: String {
            if let plan { return "plan:\(plan.path.map(String.init).joined(separator: ".")):\(plan.child)" }
            return key.rawValue
        }

        /// The length after dragging the line `moved` (rightwards or downwards) from where it was when it was `start`.
        func dragged(from start: Double, by moved: Double) -> Double {
            min(most, max(least, start + sign * moved))
        }
    }

    /// Where everything that shows goes.
    struct Solution: Equatable, Sendable {
        var bounds: CGRect
        var rects: [(Region, CGRect)] = []
        var dividers: [Divider] = []

        static func == (a: Solution, b: Solution) -> Bool {
            a.bounds == b.bounds && a.dividers == b.dividers
                && a.rects.map(\.0) == b.rects.map(\.0) && a.rects.map(\.1) == b.rects.map(\.1)
        }

        func rect(_ region: Region) -> CGRect? { rects.first { $0.0 == region }?.1 }

        /// Its top edge is the window's: its header is in the title bar's row.
        func atTop(_ region: Region) -> Bool {
            rect(region).map { abs($0.minY - bounds.minY) < 0.5 } ?? false
        }

        /// The part in the window's top left corner, under the traffic lights.
        var topLeft: Region? {
            rects.first { abs($0.1.minX - bounds.minX) < 0.5 && abs($0.1.minY - bounds.minY) < 0.5 }?.0
        }

        /// The part in the window's top right corner.
        var topRight: Region? {
            rects.first { abs($0.1.maxX - bounds.maxX) < 0.5 && abs($0.1.minY - bounds.minY) < 0.5 }?.0
        }

        /// Whose header carries the switches that show and hide the parts: the viewer's, or with the viewer hidden,
        /// the header in the window's top right corner.
        var switchesHost: Region? { rect(.viewer) != nil ? .viewer : topRight }
    }

    /// The viewer's header and the line under it, in a window without a title bar of its own.
    static let viewerHeader: Double = 39

    /// Lays out `preset` in `bounds` with the parts in `shown`, at the lengths in `sizes` as far as there is room.
    /// - Parameter header: how tall the viewer's header is, with the line under it: the least the viewer is given.
    static func solve(_ preset: Preset, shown: Set<Region>, in bounds: CGRect, sizes: Sizes, header: Double = viewerHeader) -> Solution {
        var solution = Solution(bounds: bounds)
        if preset == .horizontal {
            placeHorizontal(shown: shown, in: bounds, sizes: sizes, header: header, into: &solution)
        } else {
            place(preset.plan, in: bounds, shown: shown, sizes: sizes, header: header, into: &solution)
        }
        return solution
    }

    // MARK: - Horizontal plan (#233)

    /// The columns of the horizontal plan, left to right, before the hidden ones leave.
    static let horizontalOrder: [Region] = [.sidebar, .graph, .list, .viewer, .terminal]

    /// The length column `region` keeps in the horizontal plan. The viewer has none: it takes what is left.
    static func horizontalKey(for region: Region) -> SizeKey? {
        switch region {
        case .sidebar: .horizontalSidebarWidth
        case .graph: .graphWidth
        case .list: .horizontalListWidth
        case .viewer: nil
        case .terminal: .horizontalTerminalWidth
        }
    }

    /// The columns that show, their widths, their normal leasts and which one is flexible: the viewer, or the rightmost
    /// one that shows when the viewer is hidden. Below the sum of the leasts, the columns share the room in proportion
    /// to their leasts and the plan is `narrow`: dragging a line is disabled and no width is written to the preferences.
    private static func horizontalLayout(shown: Set<Region>, width: Double, sizes: Sizes, header: Double)
        -> (visible: [Region], widths: [Double], minima: [Double], flex: Int, narrow: Bool) {
        let visible = horizontalOrder.filter { shown.contains($0) }
        guard !visible.isEmpty else { return ([], [], [], 0, false) }
        let count = visible.count
        let space = max(0, width - Double(count - 1))
        let minima = visible.map { $0.least(.row, header: header) }
        let flex = visible.firstIndex(of: .viewer) ?? (count - 1)
        let leastSum = minima.reduce(0, +)
        if space < leastSum {
            var widths = minima.map { max(0, ($0 * space / leastSum).rounded(.down)) }
            let used = widths.reduce(0, +)
            widths[flex] += space - used
            return (visible, widths, minima, flex, true)
        }
        var wanted = [Double](repeating: 0, count: count)
        var wantedSum = 0.0
        var over = 0.0
        for i in 0..<count where i != flex {
            guard let key = horizontalKey(for: visible[i]) else { continue }
            let length = max(minima[i], sizes[key].rounded())
            wanted[i] = length
            wantedSum += length
            over += length - minima[i]
        }
        let room = space - leastSum
        var widths = [Double](repeating: 0, count: count)
        if over <= room {
            for i in 0..<count where i != flex { widths[i] = wanted[i] }
            widths[flex] = space - wantedSum
        } else {
            // Each column above its least gives up the same share of that excess, the remainder going to the flex.
            var used = 0.0
            for i in 0..<count where i != flex {
                let length = minima[i] + ((wanted[i] - minima[i]) * room / over).rounded(.down)
                widths[i] = length
                used += length
            }
            widths[flex] = space - used
        }
        return (visible, widths, minima, flex, false)
    }

    private static func placeHorizontal(shown: Set<Region>, in bounds: CGRect, sizes: Sizes, header: Double,
                                        into out: inout Solution) {
        let bars = horizontalLayout(shown: shown, width: Double(bounds.width), sizes: sizes, header: header)
        let count = bars.visible.count
        guard count > 0 else { return }
        var at = Double(bounds.minX)
        for i in 0..<count {
            let length = bars.widths[i]
            let rect = CGRect(x: at, y: Double(bounds.minY), width: length, height: Double(bounds.height))
            out.rects.append((bars.visible[i], rect))
            at += length
            guard i + 1 < count else { continue }
            let owner = i < bars.flex ? i : i + 1
            let key = horizontalKey(for: bars.visible[owner])!
            var least = bars.minima[owner]
            var most = bars.widths[owner]
            if bars.narrow {
                least = most
            } else {
                // A line may move until every column on the side it pushes from is down to its least.
                var capacity = 0.0
                if i < bars.flex {
                    for j in (i + 1)..<count { capacity += max(0, bars.widths[j] - bars.minima[j]) }
                } else {
                    for j in 0...i { capacity += max(0, bars.widths[j] - bars.minima[j]) }
                }
                most += capacity
            }
            let line = CGRect(x: at, y: Double(bounds.minY), width: 1, height: Double(bounds.height))
            out.dividers.append(Divider(key: key, line: line, axis: .row, sign: i < bars.flex ? 1 : -1,
                                        length: bars.widths[owner], least: least, most: most))
            at += 1
        }
    }

    /// The widths the horizontal plan is showing, under the keys that store them. The flexible column's displayed
    /// width is left to the solver, which recomputes it as the remainder.
    static func horizontalSnapshot(_ solution: Solution, base: Sizes) -> Sizes {
        var snapshot = base
        let visible = horizontalOrder.filter { solution.rect($0) != nil }
        guard !visible.isEmpty else { return snapshot }
        let flex = visible.firstIndex(of: .viewer) ?? (visible.count - 1)
        for (i, region) in visible.enumerated() where i != flex {
            guard let key = horizontalKey(for: region), let rect = solution.rect(region) else { continue }
            snapshot[key] = Double(rect.width)
        }
        return snapshot
    }

    /// The keys a horizontal drag may change, from the sidebar across to the terminals.
    static let horizontalKeys: [SizeKey] = [
        .horizontalSidebarWidth, .graphWidth, .horizontalListWidth, .horizontalTerminalWidth
    ]

    /// The horizontal keys whose widths differ between the start of a drag and its result. Keeping only these leaves
    /// columns that held a temporary squeeze (or are hidden, or are the flexible column) out of the preferences.
    static func horizontalChanges(from start: Sizes, to result: Sizes) -> [SizeKey] {
        horizontalKeys.filter { start[$0] != result[$0] }
    }

    /// Drags the line that carries `key` in the horizontal plan by `moved` pt from the widths in `start`, which were
    /// taken when the drag began. The delta is measured from that start every time, so pulling back returns every
    /// column exactly. The column next to the dragged line grows, and the columns on the other side give up room from
    /// the nearest outward, each down to its least; if they all reach it the line stops at the start. Returns nil only
    /// when the plan is narrow or the line is not in it, so crossing back into a side with no room left restores the
    /// start instead of leaving the previous frame standing.
    static func horizontalDrag(_ key: SizeKey, by moved: Double, shown: Set<Region>, in bounds: CGRect,
                               from start: Sizes) -> Sizes? {
        let bars = horizontalLayout(shown: shown, width: Double(bounds.width), sizes: start, header: viewerHeader)
        let count = bars.visible.count
        guard count > 1, !bars.narrow else { return nil }
        let flex = bars.flex
        guard let boundary = (0..<(count - 1)).first(where: { i in
            let owner = i < flex ? i : i + 1
            return horizontalKey(for: bars.visible[owner]) == key
        }) else { return nil }
        let delta = moved.rounded()
        if delta == 0 { return start }
        var widths = bars.widths
        let minima = bars.minima
        if delta > 0 {
            var capacity = 0.0
            for j in (boundary + 1)..<count { capacity += max(0, widths[j] - minima[j]) }
            let step = min(delta, capacity)
            guard step > 0 else { return start }
            widths[boundary] += step
            var left = step
            for j in (boundary + 1)..<count {
                let given = min(left, max(0, widths[j] - minima[j]))
                widths[j] -= given
                left -= given
                if left <= 0 { break }
            }
        } else {
            var capacity = 0.0
            for j in 0...boundary { capacity += max(0, widths[j] - minima[j]) }
            let step = min(-delta, capacity)
            guard step > 0 else { return start }
            widths[boundary + 1] += step
            var left = step
            for j in stride(from: boundary, through: 0, by: -1) {
                let given = min(left, max(0, widths[j] - minima[j]))
                widths[j] -= given
                left -= given
                if left <= 0 { break }
            }
        }
        var result = start
        for (i, region) in bars.visible.enumerated() where i != flex {
            guard let key = horizontalKey(for: region) else { continue }
            result[key] = widths[i]
        }
        return result
    }

    private static func visible(_ node: Node, _ shown: Set<Region>) -> Bool {
        switch node {
        case .leaf(let region): shown.contains(region)
        case .split(_, let children): children.contains { visible($0.node, shown) }
        }
    }

    /// The children of a split along `axis` that show. One that takes what is left, and with what it hides is a split
    /// along `axis` too, stands aside for its own: without the graph, the list and the viewer share a row with the
    /// sidebar, and all give up room alike.
    private static func showing(_ children: [Child], along axis: Axis, _ shown: Set<Region>) -> [Child] {
        children.filter { visible($0.node, shown) }.flatMap { child -> [Child] in
            guard case .flex = child.size else { return [child] }
            var node = child.node
            while case .split(let inner, let kids) = node {
                if inner == axis { return showing(kids, along: axis, shown) }
                let left = kids.filter { visible($0.node, shown) }
                guard left.count == 1 else { break }
                node = left[0].node
            }
            return [child]
        }
    }

    /// The least a node takes along `axis`.
    private static func least(_ node: Node, _ axis: Axis, _ shown: Set<Region>, _ header: Double) -> Double {
        switch node {
        case .leaf(let region):
            return shown.contains(region) ? region.least(axis, header: header) : 0
        case .split(let along, let children):
            let kids = children.filter { visible($0.node, shown) }.map { least($0.node, axis, shown, header) }
            if kids.isEmpty { return 0 }
            return along == axis ? kids.reduce(0, +) + Double(kids.count - 1) : kids.max() ?? 0
        }
    }

    private static func place(_ node: Node, in rect: CGRect, shown: Set<Region>, sizes: Sizes, header: Double, into out: inout Solution) {
        guard case .split(let axis, let children) = node else {
            if case .leaf(let region) = node, shown.contains(region) { out.rects.append((region, rect)) }
            return
        }
        let kids = showing(children, along: axis, shown)
        if kids.isEmpty { return }
        if kids.count == 1 { return place(kids[0].node, in: rect, shown: shown, sizes: sizes, header: header, into: &out) }
        let flex = kids.firstIndex { if case .flex = $0.size { true } else { false } } ?? kids.count - 1
        let total = axis == .row ? Double(rect.width) : Double(rect.height)
        let mins = kids.map { least($0.node, axis, shown, header) }
        let space = total - Double(kids.count - 1)
        // Each length as set, within its range and no less than what it holds needs. When they leave the flexible
        // part less than it needs, each gives up the same share of what it has over its least, so a window made
        // narrower takes from them all alike rather than from whichever comes last.
        let budget = space - mins[flex]
        var lower = [Double](repeating: 0, count: kids.count)
        var higher = [Double](repeating: 0, count: kids.count)
        var wanted = [Double](repeating: 0, count: kids.count)
        for (i, kid) in kids.enumerated() where i != flex {
            guard case .length(let key) = kid.size else { continue }
            lower[i] = max(key.range.lower, mins[i])
            higher[i] = max(key.most(in: space), lower[i])
            wanted[i] = min(higher[i], max(lower[i], sizes[key].rounded()))
        }
        let floor = lower.reduce(0, +)
        let over = zip(wanted, lower).map { $0 - $1 }.reduce(0, +)
        let room = max(0, budget - floor)
        var lengths = kids.indices.map { i in
            i == flex || over <= room ? wanted[i] : (lower[i] + (wanted[i] - lower[i]) * room / over).rounded(.down)
        }
        let used = kids.indices.filter { $0 != flex }.map { lengths[$0] }.reduce(0, +)
        lengths[flex] = max(0, space - used)
        // Dragged, a length may grow until the flexible part is down to its least.
        let ranges = kids.indices.map { i in (lower[i], max(lower[i], min(higher[i], budget - (used - lengths[i])))) }

        var at = axis == .row ? Double(rect.minX) : Double(rect.minY)
        for (i, kid) in kids.enumerated() {
            let length = lengths[i]
            let part = axis == .row ? CGRect(x: at, y: rect.minY, width: length, height: rect.height)
                                    : CGRect(x: rect.minX, y: at, width: rect.width, height: length)
            place(kid.node, in: part, shown: shown, sizes: sizes, header: header, into: &out)
            at += length
            guard i + 1 < kids.count else { continue }
            // The line belongs to the length on the far side of it from the flexible part.
            let owner = i < flex ? i : i + 1
            guard case .length(let key) = kids[owner].size else { continue }
            let line = axis == .row ? CGRect(x: at, y: rect.minY, width: 1, height: rect.height)
                                    : CGRect(x: rect.minX, y: at, width: rect.width, height: 1)
            out.dividers.append(Divider(key: key, line: line, axis: axis, sign: i < flex ? 1 : -1,
                                        length: lengths[owner], least: ranges[owner].0, most: ranges[owner].1))
            at += 1
        }
    }
}
