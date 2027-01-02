import CoreGraphics
import Foundation

extension WindowLayout {
    /// The user's own tree of splits (#233): built-in plans seed it and dragging a panel onto another panel's edge
    /// edits it. A leaf is a part of the window; a split lays its children in a row or a column, with one of them
    /// taking what the others leave.
    struct Plan: Equatable, Sendable, Codable {
        indirect enum Node: Equatable, Sendable, Codable {
            case leaf(Region)
            case split(Axis, [Child])
        }

        struct Child: Equatable, Sendable, Codable {
            var node: Node
            var size: Size

            init(_ node: Node, _ size: Size) {
                self.node = node
                self.size = size
            }
        }

        enum Size: Equatable, Sendable, Codable {
            /// A length in points, kept when the window grows or shrinks.
            case fixed(Double)
            /// What is left of the split after the fixed children and the lines between them.
            case flex
        }

        var root: Node

        init(root: Node) {
            self.root = root
        }

        /// The built-in plan's tree, with its chosen lengths as fixed points.
        init(preset: Preset, sizes: Sizes) {
            self = WindowLayout.plan(for: preset, sizes: sizes)
        }
    }

    /// Which half of a target a dragged panel is offered: split by the target's two diagonals.
    enum DockSide: String, CaseIterable, Sendable, Codable {
        case top, bottom, left, right

        var axis: Axis { self == .left || self == .right ? .row : .column }

        /// The new panel goes before the target in their split.
        var isBefore: Bool { self == .top || self == .left }
    }

    /// What a lifted panel remembers until it is dropped or put back.
    struct Lift: Equatable, Sendable {
        var region: Region
        var width: Double
        var height: Double
        /// The axis of the split it came from, if it had one.
        var axis: Axis?
    }

    /// Which split of a custom tree a divider belongs to, and which child its length sizes.
    struct PlanDivider: Equatable, Sendable, Codable {
        /// The indices of the children from the root down to the split.
        var path: [Int]
        /// The index of the sized child in that split's children.
        var child: Int
    }

    /// The built-in plan's tree, with its chosen lengths as fixed points.
    static func plan(for preset: Preset, sizes: Sizes) -> Plan {
        func convert(_ node: Node) -> Plan.Node {
            switch node {
            case .leaf(let region): return .leaf(region)
            case .split(let axis, let children):
                return .split(axis, children.map { child in
                    let size: Plan.Size
                    switch child.size {
                    case .length(let key): size = .fixed(sizes[key])
                    case .flex: size = .flex
                    }
                    return Plan.Child(convert(child.node), size)
                })
            }
        }
        return Plan(root: convert(preset.plan))
    }

    /// A split that took part in laying a tree out: its laid-out lengths, the least each child needs and where its
    /// flexible child is.
    struct PlanMeasurement: Sendable {
        struct SplitInfo: Sendable {
            var axis: Axis
            var rect: CGRect
            /// The indices of the visible children in the split's own children.
            var visible: [Int]
            var lengths: [Double]
            var mins: [Double]
            /// Position in `visible` of the flexible child.
            var flexPos: Int
            var space: Double
            /// The window is too small for the children's leasts: they share the room by their leasts and no length
            /// may be dragged.
            var narrow: Bool
        }

        var solution: Solution
        var splits: [[Int]: SplitInfo]

        func split(at path: [Int]) -> SplitInfo? { splits[path] }
    }

    /// The length a part takes when it is dropped across the way it lay before.
    static func preferredLength(of region: Region, along axis: Axis) -> Double {
        switch (region, axis) {
        case (.sidebar, .row): SizeKey.sidebarWidth.defaultValue
        case (.sidebar, .column): SizeKey.sidebarHeight.defaultValue
        case (.list, .row): SizeKey.listWidth.defaultValue
        case (.list, .column): SizeKey.listHeight.defaultValue
        case (.terminal, .row): SizeKey.terminalWidth.defaultValue
        case (.terminal, .column): SizeKey.terminalHeight.defaultValue
        case (.graph, .row): SizeKey.graphWidth.defaultValue
        case (.graph, .column): SizeKey.graphHeight.defaultValue
        // The viewer has no fixed default in the built-in plans; these are its usual comfortable lengths.
        case (.viewer, .row): 490
        case (.viewer, .column): 306
        }
    }

    /// Which half of `rect` the pointer is over: the two diagonals divide it into four triangular regions, and the
    /// nearer side wins. There is no central exchange zone.
    static func dockSide(at point: CGPoint, in rect: CGRect) -> DockSide {
        guard rect.width > 0, rect.height > 0 else { return .top }
        let dx = Double(point.x - rect.midX) / Double(rect.width / 2)
        let dy = Double(point.y - rect.midY) / Double(rect.height / 2)
        if abs(dx) > abs(dy) { return dx < 0 ? .left : .right }
        return dy < 0 ? .top : .bottom
    }

    /// The half of `rect` a side highlights, in layout points.
    static func dockZone(_ rect: CGRect, side: DockSide) -> CGRect {
        switch side {
        case .top: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height / 2)
        case .bottom: CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2)
        case .left: CGRect(x: rect.minX, y: rect.minY, width: rect.width / 2, height: rect.height)
        case .right: CGRect(x: rect.midX, y: rect.minY, width: rect.width / 2, height: rect.height)
        }
    }

    /// A point inside the half of `rect` that `dockSide` reads as `side`.
    static func sidePoint(in rect: CGRect, side: DockSide) -> CGPoint {
        switch side {
        case .top: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.25)
        case .bottom: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.75)
        case .left: CGPoint(x: rect.minX + rect.width * 0.25, y: rect.midY)
        case .right: CGPoint(x: rect.minX + rect.width * 0.75, y: rect.midY)
        }
    }

    // MARK: Solving a plan

    /// Lays out the user's tree in `bounds`, hiding the parts not in `shown`.
    static func solve(_ plan: Plan, shown: Set<Region>, in bounds: CGRect, header: Double = viewerHeader) -> Solution {
        measure(plan, shown: shown, in: bounds, header: header).solution
    }

    static func measure(_ plan: Plan, shown: Set<Region>, in bounds: CGRect, header: Double = viewerHeader) -> PlanMeasurement {
        var out = PlanMeasurement(solution: Solution(bounds: bounds), splits: [:])
        placePlan(plan.root, path: [], in: bounds, shown: shown, header: header, into: &out)
        return out
    }

    /// Whether every visible part keeps its least size in the window as it is now.
    static func isValid(_ plan: Plan, shown: Set<Region>, in bounds: CGRect, header: Double = viewerHeader) -> Bool {
        let solution = solve(plan, shown: shown, in: bounds, header: header)
        var seen = Set<Region>()
        for (region, rect) in solution.rects {
            seen.insert(region)
            if Double(rect.width) < region.least(.row, header: header) - 0.5 { return false }
            if Double(rect.height) < region.least(.column, header: header) - 0.5 { return false }
        }
        return seen.isSuperset(of: shown)
    }

    // MARK: Tree helpers

    static func regions(in node: Plan.Node) -> [Region] {
        switch node {
        case .leaf(let region): return [region]
        case .split(_, let children): return children.flatMap { regions(in: $0.node) }
        }
    }

    static func planContains(_ region: Region, in node: Plan.Node) -> Bool {
        switch node {
        case .leaf(let own): return own == region
        case .split(_, let children): return children.contains { planContains(region, in: $0.node) }
        }
    }

    static func planVisible(_ node: Plan.Node, _ shown: Set<Region>) -> Bool {
        switch node {
        case .leaf(let region): return shown.contains(region)
        case .split(_, let children): return children.contains { planVisible($0.node, shown) }
        }
    }

    private static func planLeast(_ node: Plan.Node, along axis: Axis, shown: Set<Region>, header: Double) -> Double {
        switch node {
        case .leaf(let region):
            return shown.contains(region) ? region.least(axis, header: header) : 0
        case .split(let own, let children):
            let kids = children.filter { planVisible($0.node, shown) }.map {
                planLeast($0.node, along: axis, shown: shown, header: header)
            }
            if kids.isEmpty { return 0 }
            return own == axis ? kids.reduce(0, +) + Double(kids.count - 1) : (kids.max() ?? 0)
        }
    }

    static func path(to region: Region, in node: Plan.Node) -> [Int]? {
        switch node {
        case .leaf(let own): return own == region ? [] : nil
        case .split(_, let children):
            for (i, child) in children.enumerated() {
                if let rest = path(to: region, in: child.node) { return [i] + rest }
            }
            return nil
        }
    }

    static func node(at path: [Int], in node: Plan.Node) -> Plan.Node? {
        guard !path.isEmpty else { return node }
        guard case .split(_, let children) = node, children.indices.contains(path[0]) else { return nil }
        return self.node(at: Array(path.dropFirst()), in: children[path[0]].node)
    }

    static func replacingNode(at path: [Int], in node: Plan.Node, with replacement: Plan.Node) -> Plan.Node {
        guard !path.isEmpty else { return replacement }
        guard case .split(let axis, var children) = node, children.indices.contains(path[0]) else { return node }
        let head = path[0]
        children[head].node = replacingNode(at: Array(path.dropFirst()), in: children[head].node, with: replacement)
        return .split(axis, children)
    }

    /// The children a split takes from `inner`: the fixed lengths as stored and the flexible child the rest.
    private static func rawLengths(_ children: [Plan.Child], _ vis: [Int], inner: Double) -> (raw: [Double], flexPos: Int) {
        guard !vis.isEmpty else { return ([], -1) }
        let flexPos = flexPosition(children, vis)
        var raw = [Double](repeating: 0, count: vis.count)
        var fixed = 0.0
        for (k, ci) in vis.enumerated() where k != flexPos {
            if case .fixed(let value) = children[ci].size {
                raw[k] = value
                fixed += value
            }
        }
        raw[flexPos] = inner - fixed
        return (raw, flexPos)
    }

    private static func flexPosition(_ children: [Plan.Child], _ vis: [Int]) -> Int {
        if let found = vis.firstIndex(where: { if case .flex = children[$0].size { true } else { false } }) {
            return found
        }
        return max(0, vis.count - 1)
    }

    /// Gives a child below its least the room it needs, taking from the child holding the diff while it has enough
    /// to spare, else from every child in proportion to what each has above its least. The total stays the same.
    private static func fitLengths(_ nodes: [Plan.Node], raw: [Double], mins: [Double], flexPos: Int,
                                   shown: Set<Region>) -> [Double] {
        var lens = raw
        var shortfall = 0.0
        for i in lens.indices where lens[i] < mins[i] { shortfall += mins[i] - lens[i] }
        if shortfall > 0.5 {
            var donor: Int?
            if shown.contains(.viewer) {
                donor = lens.indices.first { containsViewer(nodes[$0]) && lens[$0] - mins[$0] >= shortfall - 0.5 }
            }
            if let donor {
                for i in lens.indices where lens[i] < mins[i] { lens[i] = mins[i] }
                lens[donor] -= shortfall
            } else {
                let room = lens.indices.reduce(0.0) { $0 + max(0, lens[$1] - mins[$1]) }
                if room >= shortfall - 0.5, room > 0 {
                    let old = lens
                    for i in lens.indices {
                        if old[i] < mins[i] {
                            lens[i] = mins[i]
                        } else {
                            lens[i] = old[i] - shortfall * (old[i] - mins[i]) / room
                        }
                    }
                } else {
                    lens = mins
                }
            }
        }
        if lens.indices.contains(flexPos) {
            let space = raw.reduce(0, +)
            let used = lens.indices.filter { $0 != flexPos }.reduce(0.0) { $0 + lens[$1] }
            lens[flexPos] = max(0, space - used)
        }
        return lens
    }

    fileprivate static func containsViewer(_ node: Plan.Node) -> Bool { planContains(.viewer, in: node) }

    private static func sizeKey(for node: Plan.Node, along axis: Axis) -> SizeKey {
        let region = regions(in: node).first ?? .viewer
        switch (region, axis) {
        case (.sidebar, .row): return .sidebarWidth
        case (.sidebar, .column): return .sidebarHeight
        case (.list, .row): return .listWidth
        case (.list, .column): return .listHeight
        case (.terminal, .row): return .terminalWidth
        case (.terminal, .column): return .terminalHeight
        case (.graph, .column): return .graphHeight
        case (.graph, .row): return .graphWidth
        case (.viewer, .row): return .listWidth
        case (.viewer, .column): return .listHeight
        }
    }

    private static func placePlan(_ node: Plan.Node, path: [Int], in rect: CGRect, shown: Set<Region>, header: Double,
                                  into out: inout PlanMeasurement) {
        guard case .split(let axis, let children) = node else {
            if case .leaf(let region) = node, shown.contains(region) {
                out.solution.rects.append((region, rect))
            }
            return
        }
        let vis = children.indices.filter { planVisible(children[$0].node, shown) }
        if vis.isEmpty { return }
        let total = axis == .row ? Double(rect.width) : Double(rect.height)
        if vis.count == 1 {
            let ci = vis[0]
            let least = planLeast(children[ci].node, along: axis, shown: shown, header: header)
            out.splits[path] = PlanMeasurement.SplitInfo(axis: axis, rect: rect, visible: vis,
                                                         lengths: [max(0, total)], mins: [least], flexPos: 0,
                                                         space: total, narrow: total < least - 0.5)
            placePlan(children[ci].node, path: path + [ci], in: rect, shown: shown, header: header, into: &out)
            return
        }
        let space = max(0, total - Double(vis.count - 1))
        let mins = vis.map { planLeast(children[$0].node, along: axis, shown: shown, header: header) }
        let minSum = mins.reduce(0, +)
        let flexPos = flexPosition(children, vis)
        if space < minSum - 0.5 {
            // Too small for every part's least: share the room by their leasts for now. The stored lengths are left
            // untouched, so the window recovers them when it grows again, and no divider may drag meanwhile.
            let denom = max(minSum, 1)
            var lens = mins.map { max(0, ($0 * space / denom).rounded(.down)) }
            let used = lens.indices.filter { $0 != flexPos }.reduce(0.0) { $0 + lens[$1] }
            lens[flexPos] = max(0, space - used)
            out.splits[path] = PlanMeasurement.SplitInfo(axis: axis, rect: rect, visible: vis, lengths: lens, mins: mins,
                                                         flexPos: flexPos, space: space, narrow: true)
            var at = axis == .row ? Double(rect.minX) : Double(rect.minY)
            for (k, ci) in vis.enumerated() {
                let length = lens[k]
                let part = axis == .row
                    ? CGRect(x: at, y: rect.minY, width: length, height: rect.height)
                    : CGRect(x: rect.minX, y: at, width: rect.width, height: length)
                placePlan(children[ci].node, path: path + [ci], in: part, shown: shown, header: header, into: &out)
                at += length
                guard k + 1 < vis.count else { continue }
                let ownerPos = k < flexPos ? k : k + 1
                let ownerCI = vis[ownerPos]
                let ownerNode = children[ownerCI].node
                let key = sizeKey(for: ownerNode, along: axis)
                let line = axis == .row
                    ? CGRect(x: at, y: rect.minY, width: 1, height: rect.height)
                    : CGRect(x: rect.minX, y: at, width: rect.width, height: 1)
                out.solution.dividers.append(Divider(key: key, line: line, axis: axis, sign: k < flexPos ? 1 : -1,
                                                     length: length, least: length, most: length,
                                                     plan: PlanDivider(path: path, child: ownerCI)))
                at += 1
            }
            return
        }
        let (raw, resolvedFlex) = rawLengths(children, vis, inner: space)
        let lens = fitLengths(vis.map { children[$0].node }, raw: raw, mins: mins, flexPos: resolvedFlex, shown: shown)
        out.splits[path] = PlanMeasurement.SplitInfo(axis: axis, rect: rect, visible: vis, lengths: lens, mins: mins,
                                                     flexPos: resolvedFlex, space: space, narrow: false)
        var at = axis == .row ? Double(rect.minX) : Double(rect.minY)
        for (k, ci) in vis.enumerated() {
            let length = lens[k]
            let part = axis == .row
                ? CGRect(x: at, y: rect.minY, width: length, height: rect.height)
                : CGRect(x: rect.minX, y: at, width: rect.width, height: length)
            placePlan(children[ci].node, path: path + [ci], in: part, shown: shown, header: header, into: &out)
            at += length
            guard k + 1 < vis.count else { continue }
            let ownerPos = k < resolvedFlex ? k : k + 1
            let ownerCI = vis[ownerPos]
            let ownerNode = children[ownerCI].node
            let ownerLength = lens[ownerPos]
            let ownerLeast = planLeast(ownerNode, along: axis, shown: shown, header: header)
            let slack = max(0, lens[resolvedFlex] - mins[resolvedFlex])
            let ownerMost = max(ownerLeast, ownerLength + slack)
            let key = sizeKey(for: ownerNode, along: axis)
            let line = axis == .row
                ? CGRect(x: at, y: rect.minY, width: 1, height: rect.height)
                : CGRect(x: rect.minX, y: at, width: rect.width, height: 1)
            out.solution.dividers.append(Divider(key: key, line: line, axis: axis, sign: k < resolvedFlex ? 1 : -1,
                                                 length: ownerLength, least: ownerLeast, most: ownerMost,
                                                 plan: PlanDivider(path: path, child: ownerCI)))
            at += 1
        }
    }

    /// How much a node can give along `axis` without any visible part in it going below its least.
    static func planRoom(of node: Plan.Node, length: Double, axis: Axis, shown: Set<Region>, header: Double) -> Double {
        switch node {
        case .leaf(let region):
            guard shown.contains(region) else { return 0 }
            return max(0, length - region.least(axis, header: header))
        case .split(let own, let children):
            let vis = children.indices.filter { planVisible(children[$0].node, shown) }
            if vis.isEmpty { return 0 }
            if vis.count == 1 {
                return planRoom(of: children[vis[0]].node, length: length, axis: axis, shown: shown, header: header)
            }
            if own == axis {
                let inner = max(0, length - Double(vis.count - 1))
                let mins = vis.map { planLeast(children[$0].node, along: axis, shown: shown, header: header) }
                let (raw, flexPos) = rawLengths(children, vis, inner: inner)
                let lens = fitLengths(vis.map { children[$0].node }, raw: raw, mins: mins, flexPos: flexPos, shown: shown)
                var total = 0.0
                for (k, ci) in vis.enumerated() {
                    total += planRoom(of: children[ci].node, length: lens[k], axis: axis, shown: shown, header: header)
                }
                return total
            }
            var best = Double.infinity
            for ci in vis {
                best = min(best, planRoom(of: children[ci].node, length: length, axis: axis, shown: shown, header: header))
            }
            return max(0, best.isFinite ? best : 0)
        }
    }

    /// Makes one child the flexible one, preferring `prefer` when given.
    static func ensureOneFlex(_ children: inout [Plan.Child], axis: Axis, prefer: Int?) {
        guard !children.isEmpty else { return }
        let existing = children.firstIndex { if case .flex = $0.size { true } else { false } }
        let keep = prefer.flatMap { children.indices.contains($0) ? $0 : nil } ?? existing ?? 0
        for i in children.indices {
            if i == keep {
                children[i].size = .flex
            } else if case .flex = children[i].size {
                let value = regions(in: children[i].node).first.map { preferredLength(of: $0, along: axis) } ?? 0
                children[i].size = .fixed(value)
            }
        }
    }

}

extension WindowLayout.Plan {
    // MARK: Lifting and dropping

    /// The tree without `region` in it, and what the dropped panel needs to know to return to its old size.
    func removing(_ region: WindowLayout.Region, shown: Set<WindowLayout.Region>, in bounds: CGRect,
                  header: Double = WindowLayout.viewerHeader) -> (plan: WindowLayout.Plan?, lifted: WindowLayout.Lift?) {
        let measured = WindowLayout.measure(self, shown: shown, in: bounds, header: header)
        guard let path = WindowLayout.path(to: region, in: root), let rect = measured.solution.rect(region) else {
            return (self, nil)
        }
        var parentAxis: WindowLayout.Axis?
        if !path.isEmpty {
            let parentPath = Array(path.dropLast())
            let parent = parentPath.isEmpty ? root : WindowLayout.node(at: parentPath, in: root)
            if let parent, case .split(let axis, _) = parent { parentAxis = axis }
        }
        let lifted = WindowLayout.Lift(region: region, width: Double(rect.width), height: Double(rect.height), axis: parentAxis)
        guard let newRoot = WindowLayout.removeNode(root, region: region, path: [], measured: measured, shown: shown, header: header) else {
            return (nil, lifted)
        }
        return (WindowLayout.Plan(root: newRoot), lifted)
    }

    /// The tree with the lifted panel put on `side` of `target`, or nil when a visible part would fall below its
    /// least. Same-axis moves keep the panel's old width or height; cross-axis moves use its usual length.
    func inserting(_ lifted: WindowLayout.Lift, onto target: WindowLayout.Region, side: WindowLayout.DockSide,
                   shown: Set<WindowLayout.Region>, in bounds: CGRect,
                   header: Double = WindowLayout.viewerHeader) -> WindowLayout.Plan? {
        let measured = WindowLayout.measure(self, shown: shown, in: bounds, header: header)
        guard let targetRect = measured.solution.rect(target), let targetPath = WindowLayout.path(to: target, in: root) else {
            return nil
        }
        let axis = side.axis
        let before = side.isBefore
        let region = lifted.region
        let want: Double
        if let oldAxis = lifted.axis, oldAxis == axis {
            want = axis == .row ? lifted.width : lifted.height
        } else {
            want = WindowLayout.preferredLength(of: region, along: axis)
        }
        let minNew = region.least(axis, header: header)
        let parentPath = Array(targetPath.dropLast())
        let parentNode: WindowLayout.Plan.Node? = targetPath.isEmpty ? nil
            : (parentPath.isEmpty ? root : WindowLayout.node(at: parentPath, in: root))

        if let targetChildIndex = targetPath.last, let parentNode,
           case .split(let parentAxis, let children) = parentNode, parentAxis == axis,
           let info = measured.split(at: parentPath) {
            let vis = info.visible
            let lens = info.lengths
            let sumLens = lens.reduce(0, +)
            let rooms = vis.enumerated().map { k, ci in
                WindowLayout.planRoom(of: children[ci].node, length: lens[k], axis: axis, shown: shown, header: header)
            }
            let sumRooms = rooms.reduce(0, +)
            // The new child brings a divider with it, taking one point from the split's room; the neighbours must
            // give that point too as well as the length the new child is to have.
            let removed = min(max(want, minNew) + 1, sumRooms)
            let got = removed - 1
            guard got >= minNew - 0.5 else { return nil }
            var viewerPos = -1
            if shown.contains(.viewer) {
                for (k, ci) in vis.enumerated() where WindowLayout.containsViewer(children[ci].node) { viewerPos = k }
            }
            // The diff gives room first, down to its least; what it cannot give is shared by the neighbours in
            // proportion to how much each can spare.
            var taken = lens
            var left = removed
            if viewerPos >= 0 {
                let fromViewer = min(rooms[viewerPos], left)
                taken[viewerPos] -= fromViewer
                left -= fromViewer
            }
            if left > 0.0001 {
                let otherRooms = rooms.indices.reduce(0.0) { $1 == viewerPos ? $0 : $0 + rooms[$1] }
                if otherRooms > 0 {
                    let pay = min(left, otherRooms)
                    for k in taken.indices where k != viewerPos {
                        taken[k] = lens[k] - pay * rooms[k] / otherRooms
                    }
                }
            }
            let gotByRemoval = sumLens - taken.reduce(0, +) - 1
            guard abs(gotByRemoval - got) < 0.01 else { return nil }

            let newHasViewer = region == .viewer && shown.contains(.viewer)
            var oldViewerHolder: Int?
            if shown.contains(.viewer) {
                for ci in vis where WindowLayout.containsViewer(children[ci].node) { oldViewerHolder = ci }
            }
            var newChildren = children
            for (k, ci) in vis.enumerated() {
                if ci == oldViewerHolder {
                    newChildren[ci].size = .flex
                } else if oldViewerHolder != nil || newHasViewer {
                    newChildren[ci].size = .fixed(taken[k])
                } else if case .flex = children[ci].size {
                    newChildren[ci].size = .flex
                } else {
                    newChildren[ci].size = .fixed(taken[k])
                }
            }
            let insertIndex = before ? targetChildIndex : targetChildIndex + 1
            let newChild = WindowLayout.Plan.Child(.leaf(region), newHasViewer ? .flex : .fixed(got))
            newChildren.insert(newChild, at: insertIndex)

            let prefer: Int?
            if newHasViewer {
                prefer = insertIndex
            } else if let holder = oldViewerHolder {
                prefer = holder >= insertIndex ? holder + 1 : holder
            } else if let oldFlex = children.firstIndex(where: { if case .flex = $0.size { true } else { false } }) {
                prefer = oldFlex >= insertIndex ? oldFlex + 1 : oldFlex
            } else {
                prefer = insertIndex
            }
            WindowLayout.ensureOneFlex(&newChildren, axis: axis, prefer: prefer)
            let newRoot = WindowLayout.replacingNode(at: parentPath, in: root, with: .split(axis, newChildren))
            let candidate = WindowLayout.Plan(root: newRoot)
            return WindowLayout.isValid(candidate, shown: shown, in: bounds, header: header) ? candidate : nil
        }

        // The target lies the other way: wrap it in a new split along the new panel's axis.
        let targetLength = axis == .row ? Double(targetRect.width) : Double(targetRect.height)
        let minTarget = target.least(axis, header: header)
        let length = min(max(want, minNew), targetLength - 1 - minTarget)
        guard length >= minNew - 0.5 else { return nil }
        let rest = targetLength - 1 - length
        let newHasViewer = region == .viewer && shown.contains(.viewer)
        let targetHasViewer = target == .viewer && shown.contains(.viewer)
        let newChild: WindowLayout.Plan.Child
        let targetChild: WindowLayout.Plan.Child
        if targetHasViewer {
            newChild = WindowLayout.Plan.Child(.leaf(region), .fixed(length))
            targetChild = WindowLayout.Plan.Child(.leaf(target), .flex)
        } else if newHasViewer {
            newChild = WindowLayout.Plan.Child(.leaf(region), .flex)
            targetChild = WindowLayout.Plan.Child(.leaf(target), .fixed(rest))
        } else {
            newChild = WindowLayout.Plan.Child(.leaf(region), .fixed(length))
            targetChild = WindowLayout.Plan.Child(.leaf(target), .flex)
        }
        let made = WindowLayout.Plan.Node.split(axis, before ? [newChild, targetChild] : [targetChild, newChild])
        let newRoot = targetPath.isEmpty ? made : WindowLayout.replacingNode(at: targetPath, in: root, with: made)
        let candidate = WindowLayout.Plan(root: newRoot)
        return WindowLayout.isValid(candidate, shown: shown, in: bounds, header: header) ? candidate : nil
    }

    // MARK: Writing the tree

    /// Sets the fixed length of `child` in the split at `path`, which is where a divider of this tree writes its drag.
    mutating func setFixedLength(at path: [Int], child: Int, to length: Double) {
        root = WindowLayout.settingFixedLength(root, path: path, child: child, length: max(0, length))
    }

    /// The fixed length of the graph where it sits in a column, if it does; used to keep its unfolded height while
    /// it is folded.
    var graphFixedLength: Double? {
        guard let path = WindowLayout.path(to: .graph, in: root), let child = path.last else { return nil }
        let parentPath = Array(path.dropLast())
        let parent = parentPath.isEmpty ? root : WindowLayout.node(at: parentPath, in: root)
        guard let parent, case .split(let axis, let children) = parent, axis == .column,
              children.indices.contains(child), case .fixed(let length) = children[child].size else { return nil }
        return length
    }

    /// A copy with the graph's fixed height in a column split replaced, for the folded graph to take only its toolbar.
    func settingGraphLength(_ length: Double) -> WindowLayout.Plan {
        guard let path = WindowLayout.path(to: .graph, in: root), let child = path.last else { return self }
        let parentPath = Array(path.dropLast())
        let parent = parentPath.isEmpty ? root : WindowLayout.node(at: parentPath, in: root)
        guard let parent, case .split(let axis, var children) = parent, axis == .column,
              children.indices.contains(child), case .fixed = children[child].size else { return self }
        children[child].size = .fixed(length)
        let newRoot = WindowLayout.replacingNode(at: parentPath, in: root, with: .split(axis, children))
        return WindowLayout.Plan(root: newRoot)
    }

    /// The tree on one line, for debug hooks and tests:
    /// `column[graph(300)|row[sidebar(240)|list(300)|viewer(*)|terminal(460)]]`.
    var treeLine: String {
        func line(_ node: WindowLayout.Plan.Node) -> String {
            switch node {
            case .leaf(let region):
                return region.rawValue
            case .split(let axis, let children):
                let parts = children.map { child -> String in
                    let label = line(child.node)
                    switch child.size {
                    case .flex: return label + "(*)"
                    case .fixed(let length): return label + "(\(Int(length.rounded())))"
                    }
                }
                return axis.rawValue + "[" + parts.joined(separator: "|") + "]"
            }
        }
        return line(root)
    }
}

fileprivate extension WindowLayout {
    /// Removes `region` from the tree, giving its room to the subtree holding the diff, or to the neighbours in
    /// proportion to their lengths when there is none.
    static func removeNode(_ node: Plan.Node, region: Region, path: [Int], measured: PlanMeasurement,
                           shown: Set<Region>, header: Double) -> Plan.Node? {
        switch node {
        case .leaf(let own):
            return own == region ? nil : node
        case .split(let axis, let children):
            guard let ci = children.firstIndex(where: { planContains(region, in: $0.node) }) else { return node }
            if case .leaf(let own) = children[ci].node, own == region {
                return removeDirect(children, at: ci, axis: axis, path: path, measured: measured, shown: shown, header: header)
            }
            guard let updated = self.removeNode(children[ci].node, region: region, path: path + [ci],
                                                measured: measured, shown: shown, header: header) else {
                return removeDirect(children, at: ci, axis: axis, path: path, measured: measured, shown: shown, header: header)
            }
            var newChildren = children
            newChildren[ci].node = updated
            return .split(axis, newChildren)
        }
    }

    static func removeDirect(_ children: [Plan.Child], at removed: Int, axis: Axis, path: [Int],
                             measured: PlanMeasurement, shown: Set<Region>, header: Double) -> Plan.Node? {
        let remaining = children.enumerated().filter { $0.offset != removed }.map(\.element)
        if remaining.isEmpty { return nil }
        if remaining.count == 1 { return remaining[0].node }
        func newIndex(_ old: Int) -> Int { old < removed ? old : old - 1 }
        var newChildren = remaining
        let info = measured.split(at: path)
        let oldVisible = info?.visible ?? children.indices.map { $0 }
        let oldLengths = info?.lengths ?? Array(repeating: 0, count: oldVisible.count)
        guard let jVis = oldVisible.firstIndex(of: removed) else {
            ensureOneFlex(&newChildren, axis: axis, prefer: nil)
            return .split(axis, newChildren)
        }
        var lens = oldLengths
        let freed = (jVis < lens.count ? lens[jVis] : 0) + 1
        if jVis < lens.count { lens.remove(at: jVis) }
        var remainingVisible = oldVisible
        remainingVisible.remove(at: jVis)
        guard !remainingVisible.isEmpty else {
            ensureOneFlex(&newChildren, axis: axis, prefer: nil)
            return .split(axis, newChildren)
        }
        var flexPos = -1
        if shown.contains(.viewer) {
            for (k, oldCI) in remainingVisible.enumerated() where containsViewer(children[oldCI].node) { flexPos = k }
        }
        if flexPos >= 0 {
            if flexPos < lens.count { lens[flexPos] += freed }
        } else if jVis > 0 && jVis < lens.count {
            let a = lens[jVis - 1], b = lens[jVis]
            if a + b > 0 {
                lens[jVis - 1] += freed * a / (a + b)
                lens[jVis] += freed * b / (a + b)
            } else {
                lens[jVis - 1] += freed
            }
        } else if jVis > 0 {
            if jVis - 1 < lens.count { lens[jVis - 1] += freed }
        } else if !lens.isEmpty {
            lens[0] += freed
        }
        let chosenVis = flexPos >= 0 ? flexPos : max(0, remainingVisible.count - 1)
        let chosenOld = remainingVisible[chosenVis]
        for (k, oldCI) in remainingVisible.enumerated() {
            let ni = newIndex(oldCI)
            guard ni < newChildren.count else { continue }
            newChildren[ni].size = k == chosenVis ? .flex : .fixed(k < lens.count ? lens[k] : 0)
        }
        ensureOneFlex(&newChildren, axis: axis, prefer: newIndex(chosenOld))
        return .split(axis, newChildren)
    }

    static func settingFixedLength(_ node: Plan.Node, path: [Int], child: Int, length: Double) -> Plan.Node {
        guard case .split(let axis, var children) = node else { return node }
        guard let head = path.first else {
            guard children.indices.contains(child) else { return node }
            children[child].size = .fixed(length)
            return .split(axis, children)
        }
        guard children.indices.contains(head) else { return node }
        children[head].node = settingFixedLength(children[head].node, path: Array(path.dropFirst()), child: child, length: length)
        return .split(axis, children)
    }
}
