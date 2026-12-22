import CoreGraphics
import Foundation

// The layered layout flowcharts, class, state and ER diagrams share (after Sugiyama): cycles broken, nodes ranked by
// network simplex, long edges split by dummy nodes, crossings reduced by barycentre sweeps and transposition,
// coordinates assigned by Brandes–Köpf, edges as runs of points through their dummies.
//
// Ranks are doubled: nodes stand on even ranks and every edge has a point on the odd rank between, where its label is
// placed, so edges leave and reach nodes smoothly. A cluster no edge crosses is laid out on its own, in its own
// direction, and stands as one node in its parent; any other cluster is laid out with its parent, its members kept
// together in every layer between border nodes whose chains are its sides.
//
// Everything is worked out top to bottom; the other directions swap and mirror at the end. The Rust port is
// `mermaid/layered.rs`.

extension Mermaid {
    enum Layered {
        enum Dir: Equatable {
            case down
            case up
            case right
            case left

            /// `TB`, `TD`, `BT`, `LR`, `RL` (and the arrows `v ^ > <`).
            static func parse(_ text: Substring) -> Dir? {
                switch text.trim().asciiLowercased() {
                case "tb", "td", "v": return .down
                case "bt", "^": return .up
                case "lr", ">": return .right
                case "rl", "<": return .left
                default: return nil
                }
            }

            static func parse(_ text: String) -> Dir? { parse(text[...]) }

            var across: Bool { self == .right || self == .left }
        }

        /// An end of an edge: a node, or a cluster as a whole.
        enum End: Hashable {
            case node(Int)
            case cluster(Int)
        }

        /// What is laid out: sizes are as drawn, whatever the direction.
        struct Graph {
            var dir: Dir
            /// Between nodes side by side, between ranks, and between edges side by side.
            var nodeSep: CGFloat
            var rankSep: CGFloat
            var edgeSep: CGFloat
            /// How far a loop from a node back to itself reaches out of its side; each further loop reaches as far
            /// again.
            var loopSize: CGFloat
            var nodes: [Node]
            var edges: [Edge]
            var clusters: [Cluster]
        }

        struct Node {
            var w: CGFloat
            var h: CGFloat
            /// The innermost cluster it is in.
            var cluster: Int?
        }

        struct Edge {
            var from: End
            var to: End
            /// How many ranks apart its ends are at least.
            var minlen: Int
            var weight: Int
            /// The size of its label.
            var label: CGSize?
        }

        struct Cluster {
            var parent: Int?
            /// Its own direction, kept when no edge crosses it.
            var dir: Dir?
            /// The size of its title, drawn at its top (0 by 0 for none).
            var title: CGSize
            /// The room inside it around what it holds.
            var pad: CGFloat
        }

        /// Where everything went, in points from the layout's top left corner.
        struct Layout {
            var width: CGFloat = 0
            var height: CGFloat = 0
            var nodes: [MermaidRect] = []
            var clusters: [MermaidRect] = []
            var edges: [Route] = []
        }

        /// An edge's way: from the centre of what it leaves (or of the node standing in for a cluster) through its
        /// bends to the centre of what it reaches, for the caller to cut where the ends' outlines are. Empty for an
        /// edge that is not drawn (one between a cluster and what it holds).
        struct Route: Equatable {
            var points: [CGPoint] = []
            var label: CGPoint?
        }

        /// Where a cluster's title stands: centred, this far below the cluster's top.
        static func titleTop(_ pad: CGFloat) -> CGFloat {
            pad * 0.5
        }

        /// The room a cluster keeps above what it holds: its title, and padding.
        static func topRoom(_ c: Cluster) -> CGFloat {
            c.title.height > 0 ? c.title.height + c.pad * 1.5 : c.pad
        }

        static func layout(_ g: Graph) -> Layout {
            let engine = Engine(g)
            let placed = engine.scope(nil, g.dir)
            engine.out.width = placed.w
            engine.out.height = placed.h
            return engine.out
        }

        /// What a scope placed, in its own coordinates.
        struct Placed {
            var w: CGFloat = 0
            var h: CGFloat = 0
            var nodes: [Int] = []
            var clusters: [Int] = []
            var edges: [Int] = []
        }

        enum Item: Hashable {
            case node(Int)
            case box(Int)
        }

        final class Engine {
            let g: Graph
            let isolated: [Bool]
            /// The isolated clusters each node and each cluster is inside, innermost first (a cluster's own first, if
            /// it is isolated).
            let nodeChain: [[Int]]
            let clusterChain: [[Int]]
            /// Edges between a cluster and what it holds: not drawn.
            let dropped: [Bool]
            var out: Layout

            init(_ g: Graph) {
                func ancestors(_ start: Int?) -> [Int] {
                    var out: [Int] = []
                    var c = start
                    while let k = c {
                        if out.contains(k) || out.count > g.clusters.count { break }
                        out.append(k)
                        c = g.clusters[k].parent
                    }
                    return out
                }
                // The clusters each end of an edge is strictly inside.
                func inside(_ end: End) -> [Int] {
                    switch end {
                    case .node(let n): return ancestors(g.nodes[n].cluster)
                    case .cluster(let c): return ancestors(g.clusters[c].parent)
                    }
                }
                func holds(_ end: End, _ other: [Int]) -> Bool {
                    if case .cluster(let c) = end { return other.contains(c) }
                    return false
                }
                var dropped = [Bool](repeating: false, count: g.edges.count)
                var crossed = [Bool](repeating: false, count: g.clusters.count)
                for (i, e) in g.edges.enumerated() {
                    let (a, b) = (inside(e.from), inside(e.to))
                    var selfCluster = false
                    if e.from == e.to, case .cluster = e.from { selfCluster = true }
                    if holds(e.from, b) || holds(e.to, a) || selfCluster {
                        dropped[i] = true
                        continue
                    }
                    for k in a where !b.contains(k) { crossed[k] = true }
                    for k in b where !a.contains(k) { crossed[k] = true }
                }
                let isolated = crossed.map { !$0 }
                self.g = g
                self.isolated = isolated
                nodeChain = g.nodes.map { n in ancestors(n.cluster).filter { isolated[$0] } }
                clusterChain = g.clusters.indices.map { c in ancestors(c).filter { isolated[$0] } }
                self.dropped = dropped
                out = Layout(width: 0, height: 0, nodes: Array(repeating: .zero, count: g.nodes.count),
                             clusters: Array(repeating: .zero, count: g.clusters.count),
                             edges: Array(repeating: Route(), count: g.edges.count))
            }

            /// The isolated cluster a cluster's parent is laid out in (nil: the top).
            func homeOfParent(_ c: Int) -> Int? {
                guard let parent = g.clusters[c].parent else { return nil }
                return clusterChain[parent].first
            }

            /// What stands for a node or a cluster in a scope: itself, or the isolated cluster of the scope it is
            /// inside. Nil when it is not in the scope at all.
            func itemIn(_ end: End, _ scope: Int?) -> Item? {
                let chain: [Int]
                switch end {
                case .node(let n): chain = nodeChain[n]
                case .cluster(let c): chain = clusterChain[c]
                }
                let at: Int
                if let s = scope {
                    guard let found = chain.firstIndex(of: s) else { return nil }
                    at = found
                } else {
                    at = chain.count
                }
                if at == 0 {
                    switch end {
                    case .cluster(let c) where isolated[c]: return nil
                    case .cluster(let c): return representative(c, scope)
                    case .node(let n): return .node(n)
                    }
                }
                return .box(chain[at - 1])
            }

            /// A node of a crossed cluster that edges to the cluster are drawn to (and cut at its sides).
            func representative(_ c: Int, _ scope: Int?) -> Item? {
                func within(_ start: Int?) -> Bool {
                    var k = start
                    while let x = k {
                        if x == c { return true }
                        k = g.clusters[x].parent
                    }
                    return false
                }
                if let n = g.nodes.indices.first(where: { within(g.nodes[$0].cluster) }) {
                    return itemIn(.node(n), scope)
                }
                guard let d = g.clusters.indices.first(where: { $0 != c && within($0) }) else { return nil }
                return itemIn(.cluster(d), scope)
            }

            /// Lays out what stands directly in `scope` (the top, or an isolated cluster), clusters inside it first.
            func scope(_ scope: Int?, _ dir: Dir) -> Placed {
                let boxes = g.clusters.indices.filter { isolated[$0] && homeOfParent($0) == scope }
                var inner: [Int: Placed] = [:]
                for d in boxes {
                    inner[d] = self.scope(d, g.clusters[d].dir ?? dir)
                }
                var items: [Item] = g.nodes.indices.filter { nodeChain[$0].first == scope }.map { .node($0) }
                items += boxes.map { .box($0) }
                var index: [Item: Int] = [:]
                for (i, item) in items.enumerated() { index[item] = i }

                // The clusters laid out with this scope, numbered here.
                let compound = g.clusters.indices.filter { !isolated[$0] && clusterChain[$0].first == scope }
                var local: [Int: Int] = [:]
                for (i, c) in compound.enumerated() { local[c] = i }
                let parent = compound.map { c in g.clusters[c].parent.flatMap { local[$0] } }
                func groupOf(_ cluster: Int?) -> Int? { cluster.flatMap { local[$0] } }

                var sizes: [CGSize] = []
                var groups: [Int?] = []
                for item in items {
                    switch item {
                    case .node(let n):
                        sizes.append(CGSize(width: g.nodes[n].w, height: g.nodes[n].h))
                        groups.append(groupOf(g.nodes[n].cluster))
                    case .box(let d):
                        let p = inner[d] ?? Placed()
                        let c = g.clusters[d]
                        let w = max(p.w, c.title.width) + 2 * c.pad
                        let h = p.h + Layered.topRoom(c) + c.pad
                        sizes.append(CGSize(width: w, height: h))
                        groups.append(groupOf(c.parent))
                    }
                }

                var edges: [Link] = []
                var loops: [Loop] = []
                var placedEdges: [Int] = []
                for (i, e) in g.edges.enumerated() where !dropped[i] {
                    guard let a = itemIn(e.from, scope), let b = itemIn(e.to, scope),
                          let ia = index[a], let ib = index[b] else { continue }
                    if ia == ib {
                        // Inside one isolated cluster it is that cluster's; a node to itself is a loop.
                        if case .node = a, e.from == e.to {
                            loops.append(Loop(item: ia, edge: i, label: e.label))
                            placedEdges.append(i)
                        }
                        continue
                    }
                    edges.append(Link(from: ia, to: ib, minlen: max(e.minlen, 1), weight: max(e.weight, 0), label: e.label, edge: i))
                    placedEdges.append(i)
                }

                let clusters = zip(compound, parent).map { c, p in
                    ClusterSpec(parent: p, title: g.clusters[c].title, pad: g.clusters[c].pad, top: Layered.topRoom(g.clusters[c]))
                }
                let spec = Spec(dir: dir, nodeSep: g.nodeSep, rankSep: g.rankSep, edgeSep: g.edgeSep, loopSize: g.loopSize,
                                sizes: sizes, groups: groups, clusters: clusters, edges: edges, loops: loops)
                let result = Layered.arrange(spec)

                // Results into the layout, in this scope's coordinates.
                var placed = Placed(w: result.width, h: result.height)
                for (i, item) in items.enumerated() {
                    switch item {
                    case .node(let n):
                        out.nodes[n] = result.items[i]
                        placed.nodes.append(n)
                    case .box(let d):
                        let r = result.items[i]
                        out.clusters[d] = r
                        placed.clusters.append(d)
                        let p = inner.removeValue(forKey: d) ?? Placed()
                        let c = g.clusters[d]
                        let dx = r.x + (r.w - p.w) / 2
                        let dy = r.y + Layered.topRoom(c)
                        translate(p, dx, dy)
                        placed.nodes += p.nodes
                        placed.clusters += p.clusters
                        placed.edges += p.edges
                    }
                }
                for (k, c) in compound.enumerated() {
                    out.clusters[c] = result.clusters[k]
                    placed.clusters.append(c)
                }
                let owners = spec.edges.map(\.edge) + spec.loops.map(\.edge)
                for (route, edge) in zip(result.routes, owners) {
                    out.edges[edge] = route
                }
                placed.edges += placedEdges
                return placed
            }

            func translate(_ p: Placed, _ dx: CGFloat, _ dy: CGFloat) {
                for n in p.nodes {
                    out.nodes[n].x += dx
                    out.nodes[n].y += dy
                }
                for c in p.clusters {
                    out.clusters[c].x += dx
                    out.clusters[c].y += dy
                }
                for e in p.edges {
                    for k in out.edges[e].points.indices {
                        out.edges[e].points[k].x += dx
                        out.edges[e].points[k].y += dy
                    }
                    if let label = out.edges[e].label {
                        out.edges[e].label = CGPoint(x: label.x + dx, y: label.y + dy)
                    }
                }
            }
        }

        /// An edge of a scope, between two of its items.
        struct Link {
            var from: Int
            var to: Int
            var minlen: Int
            var weight: Int
            var label: CGSize?
            var edge: Int
        }

        struct ClusterSpec {
            var parent: Int?
            var title: CGSize
            var pad: CGFloat
            /// The room above what it holds.
            var top: CGFloat
        }

        /// One scope, ready to be laid out: items with their sizes as drawn and the cluster each is in, edges, loops.
        struct Spec {
            var dir: Dir
            var nodeSep: CGFloat
            var rankSep: CGFloat
            var edgeSep: CGFloat
            var loopSize: CGFloat
            var sizes: [CGSize]
            var groups: [Int?]
            var clusters: [ClusterSpec]
            var edges: [Link]
            /// Edges from a node to itself.
            var loops: [Loop]
        }

        /// An edge from an item to itself, and its label's size.
        struct Loop {
            var item: Int
            var edge: Int
            var label: CGSize?
        }

        struct Arranged {
            var width: CGFloat
            var height: CGFloat
            var items: [MermaidRect]
            var clusters: [MermaidRect]
            /// The edges' routes, then the loops'.
            var routes: [Route]
        }

        enum Kind: Equatable {
            case item
            case dummy
            case label
            case border(cluster: Int, left: Bool)
        }

        /// Lists of neighbours packed in one array, quick to walk: node `v`'s are `list[start[v]..<start[v + 1]]`.
        struct Packed {
            var start: [Int]
            var list: [Int]

            init(_ lists: [[Int]]) {
                start = [0]
                start.reserveCapacity(lists.count + 1)
                list = []
                for l in lists {
                    list.append(contentsOf: l)
                    start.append(list.count)
                }
            }
        }

        /// The layered graph of a scope, top to bottom.
        struct LayeredGraph {
            var w: [CGFloat] = []
            var h: [CGFloat] = []
            var kind: [Kind] = []
            var group: [Int?] = []
            var rank: [Int] = []
            var up: [[Int]] = []
            var down: [[Int]] = []
            /// Room kept on a node's right for its loops.
            var loopRoom: [CGFloat] = []
            /// Extra room inside a cluster's border, where its title needs it.
            var extra: [CGFloat] = []

            mutating func add(_ w: CGFloat, _ h: CGFloat, _ kind: Kind, _ group: Int?, _ rank: Int) -> Int {
                self.w.append(w)
                self.h.append(h)
                self.kind.append(kind)
                self.group.append(group)
                self.rank.append(rank)
                up.append([])
                down.append([])
                loopRoom.append(0)
                extra.append(0)
                return self.w.count - 1
            }

            mutating func link(_ a: Int, _ b: Int) {
                down[a].append(b)
                up[b].append(a)
            }

            var count: Int { w.count }
        }

        /// The room on each side of a cluster inside it, top to bottom: before its first rank, after its last, on its
        /// left and on its right.
        struct Sides {
            var start: CGFloat
            var end: CGFloat
            var lo: CGFloat
            var hi: CGFloat
        }

        static func sides(_ c: ClusterSpec, _ dir: Dir) -> Sides {
            let (top, other) = (c.top, c.pad)
            switch dir {
            case .down: return Sides(start: top, end: other, lo: other, hi: other)
            case .up: return Sides(start: other, end: top, lo: other, hi: other)
            case .right, .left: return Sides(start: other, end: other, lo: top, hi: other)
            }
        }

        /// A stable sort of `0..<count` (equal keys keep their order), as Rust's `sort_by_key`.
        static func stableOrder<Key: Comparable>(_ items: [Int], by key: (Int) -> Key) -> [Int] {
            items.enumerated().sorted { a, b in
                let (ka, kb) = (key(a.element), key(b.element))
                return ka != kb ? ka < kb : a.offset < b.offset
            }.map(\.element)
        }

        static func arrange(_ spec: Spec) -> Arranged {
            let n = spec.sizes.count
            let m = spec.clusters.count
            if n == 0 {
                return Arranged(width: 0, height: 0, items: [], clusters: Array(repeating: .zero, count: m), routes: [])
            }
            let across = spec.dir.across
            func tb(_ s: CGSize) -> CGSize { across ? CGSize(width: s.height, height: s.width) : s }

            // Cycles broken by depth-first search in the order things were written.
            let reversed = breakCycles(n, spec.edges)
            func ends(_ i: Int) -> (Int, Int) {
                let l = spec.edges[i]
                return reversed[i] ? (l.to, l.from) : (l.from, l.to)
            }
            let simplexEdges = spec.edges.indices.map { i -> SimplexEdge in
                let (a, b) = ends(i)
                return SimplexEdge(from: a, to: b, minlen: 2 * spec.edges[i].minlen, weight: spec.edges[i].weight)
            }
            let ranks = rank(n, simplexEdges)

            var lg = LayeredGraph()
            for i in 0..<n {
                let s = tb(spec.sizes[i])
                _ = lg.add(s.width, s.height, .item, spec.groups[i], ranks[i])
            }
            let cparent = spec.clusters.map(\.parent)
            func chainOf(_ g: Int?) -> [Int] {
                var out: [Int] = []
                var k = g
                while let c = k {
                    out.append(c)
                    k = cparent[c]
                }
                return out
            }
            // The ranks each cluster spans.
            var span = [(lo: Int, hi: Int)](repeating: (Int.max, 0), count: m)
            for i in 0..<n {
                for c in chainOf(spec.groups[i]) {
                    span[c].lo = min(span[c].lo, lg.rank[i])
                    span[c].hi = max(span[c].hi, lg.rank[i])
                }
            }
            for c in span.indices where span[c].lo == Int.max {
                span[c] = (0, 0)
            }

            // Long edges become chains of dummies; a label stands on the middle rank.
            var chains: [[Int]] = []
            for (i, edge) in spec.edges.enumerated() {
                let (a, b) = ends(i)
                let (ra, rb) = (lg.rank[a], lg.rank[b])
                let (ca, cb) = (chainOf(lg.group[a]), chainOf(lg.group[b]))
                let mid = ra + (rb - ra) / 2
                var chain = [a]
                if ra + 1 < rb {
                    for r in (ra + 1)..<rb {
                        let inA = ca.first { !cb.contains($0) && span[$0].hi >= r }
                        let inB = cb.first { !ca.contains($0) && span[$0].lo <= r }
                        let shared = ca.first { cb.contains($0) }
                        let group: Int?
                        switch (inA, inB) {
                        case (let x?, let y?): group = r - ra <= rb - r ? x : y
                        case (let x?, nil): group = x
                        case (nil, let y?): group = y
                        case (nil, nil): group = shared
                        }
                        let v: Int
                        if let size = edge.label, r == mid {
                            let s = tb(size)
                            v = lg.add(s.width, s.height, .label, group, r)
                        } else {
                            v = lg.add(0, 0, .dummy, group, r)
                        }
                        chain.append(v)
                    }
                }
                chain.append(b)
                for k in 1..<chain.count {
                    lg.link(chain[k - 1], chain[k])
                }
                chains.append(chain)
            }

            // Loops keep room on their node's right, for themselves and their labels.
            let loopSize = spec.loopSize
            var loopCount = [Int](repeating: 0, count: n)
            var loopLabel = [CGFloat](repeating: 0, count: n)
            for l in spec.loops {
                loopCount[l.item] += 1
                if let size = l.label {
                    loopLabel[l.item] = max(loopLabel[l.item], tb(size).width + 8)
                }
            }
            for item in 0..<n where loopCount[item] > 0 {
                lg.loopRoom[item] = loopSize * CGFloat(loopCount[item]) + loopLabel[item] + spec.nodeSep * 0.25
            }

            let maxRank = lg.rank.max() ?? 0
            var layers = initialOrder(lg, maxRank)
            var gpos = clusterPositions(lg, layers, m, cparent)
            for r in layers.indices {
                var keys = [CGFloat](repeating: 0, count: lg.count)
                for (i, v) in layers[r].enumerated() { keys[v] = CGFloat(i) }
                layers[r] = sortLayer(layers[r], keys, r, lg.group, cparent, span, gpos, nil)
            }
            order(lg, &layers, cparent, span, &gpos)

            // Border nodes: the sides of each cluster laid out with the scope, one pair on each of its ranks.
            var borders = [[Int: (left: Int, right: Int)]](repeating: [:], count: maxRank + 1)
            for (c, s) in span.enumerated() {
                var previous: (left: Int, right: Int)?
                for r in s.lo...s.hi where r < borders.count {
                    let left = lg.add(0, 0, .border(cluster: c, left: true), c, r)
                    let right = lg.add(0, 0, .border(cluster: c, left: false), c, r)
                    if let (pl, pr) = previous {
                        lg.link(pl, left)
                        lg.link(pr, right)
                    }
                    previous = (left, right)
                    borders[r][c] = (left, right)
                }
            }
            for r in layers.indices {
                var keys = [CGFloat](repeating: 0, count: lg.count)
                for (i, v) in layers[r].enumerated() { keys[v] = CGFloat(i) }
                layers[r] = sortLayer(layers[r], keys, r, lg.group, cparent, span, gpos, borders[r])
            }

            let side = spec.clusters.map { sides($0, spec.dir) }
            let (nodeSep, edgeSep) = (spec.nodeSep, spec.edgeSep)
            func sep(_ u: Int, _ v: Int) -> CGFloat {
                func half(_ k: Kind) -> CGFloat {
                    switch k {
                    case .dummy, .label: return edgeSep / 2
                    default: return nodeSep / 2
                    }
                }
                var s = lg.w[u] / 2 + lg.w[v] / 2 + lg.loopRoom[u]
                if case .border(let cluster, true) = lg.kind[u] {
                    s += side[cluster].lo + lg.extra[u]
                } else if case .border(let cluster, false) = lg.kind[v] {
                    s += side[cluster].hi + lg.extra[v]
                } else {
                    s += half(lg.kind[u]) + half(lg.kind[v])
                }
                return s
            }

            let deepest = stableOrder(Array(0..<m)) { -chainOf($0).count }
            // Across the ranks a cluster is as wide as its title, at least.
            if !across {
                for c in deepest {
                    let r = span[c].lo
                    guard let (left, right) = borders[r][c] else { continue }
                    let layer = layers[r]
                    guard let a = layer.firstIndex(of: left), let b = layer.firstIndex(of: right) else { continue }
                    var natural: CGFloat = 0
                    if a < b {
                        for i in a..<b { natural += sep(layer[i], layer[i + 1]) }
                    }
                    let needed = spec.clusters[c].title.width + 2 * spec.clusters[c].pad
                    if natural < needed {
                        lg.extra[left] = (needed - natural) / 2
                        lg.extra[right] = (needed - natural) / 2
                    }
                }
            }

            // The separation between each node and the next in its layer, as the passes below ask for it.
            var gap = [CGFloat](repeating: 0, count: lg.count)
            for layer in layers where layer.count > 1 {
                for i in 1..<layer.count { gap[layer[i - 1]] = sep(layer[i - 1], layer[i]) }
            }
            var xs = positionX(lg, layers, gap)
            straighten(lg, layers, chains, &xs, gap)

            // Ranks top to bottom: the space between two is half the rank separation, more where clusters start and
            // end.
            let thickness = layers.map { layer in layer.reduce(CGFloat(0)) { max($0, lg.h[$1]) } }
            var startRoom = [CGFloat](repeating: 0, count: m)
            var endRoom = [CGFloat](repeating: 0, count: m)
            var bump = [CGFloat](repeating: 0, count: m)
            var ys: [CGFloat] = []
            for pass in 0..<2 {
                startRoom = Array(repeating: 0, count: m)
                endRoom = Array(repeating: 0, count: m)
                for c in deepest {
                    startRoom[c] += side[c].start + bump[c]
                    endRoom[c] += side[c].end + bump[c]
                    if let p = cparent[c] {
                        if span[p].lo == span[c].lo { startRoom[p] = max(startRoom[p], startRoom[c]) }
                        if span[p].hi == span[c].hi { endRoom[p] = max(endRoom[p], endRoom[c]) }
                    }
                }
                var starts = [CGFloat](repeating: 0, count: maxRank + 1)
                var ends = [CGFloat](repeating: 0, count: maxRank + 1)
                for c in 0..<m {
                    starts[span[c].lo] = max(starts[span[c].lo], startRoom[c])
                    ends[span[c].hi] = max(ends[span[c].hi], endRoom[c])
                }
                ys = Array(repeating: 0, count: maxRank + 1)
                var y = starts[0] + thickness[0] / 2
                for r in 0...maxRank {
                    if r > 0 {
                        y += thickness[r - 1] / 2 + spec.rankSep / 2 + ends[r - 1] + starts[r] + thickness[r] / 2
                    }
                    ys[r] = y
                }
                if pass == 1 || !across { break }
                // Along the ranks a cluster is as long as its title, at least.
                var any = false
                for c in 0..<m {
                    let (r0, r1) = span[c]
                    let extent = ys[r1] + thickness[r1] / 2 + endRoom[c] - (ys[r0] - thickness[r0] / 2 - startRoom[c])
                    let needed = spec.clusters[c].title.width + 2 * spec.clusters[c].pad
                    if extent < needed {
                        bump[c] = (needed - extent) / 2
                        any = true
                    }
                }
                if !any { break }
            }

            // Everything in top-to-bottom space, then turned to the direction.
            let total = lg.count
            let pos = (0..<total).map { CGPoint(x: xs[$0], y: ys[lg.rank[$0]]) }
            var itemRects = (0..<n).map { MermaidRect.centered(pos[$0], lg.w[$0], lg.h[$0]) }
            var clusterRects = [MermaidRect](repeating: .zero, count: m)
            for c in 0..<m {
                let (r0, r1) = span[c]
                guard let (left, right) = borders[r0][c] else { continue }
                let top = ys[r0] - thickness[r0] / 2 - startRoom[c]
                let bottom = ys[r1] + thickness[r1] / 2 + endRoom[c]
                clusterRects[c] = MermaidRect(xs[left], top, xs[right] - xs[left], bottom - top)
            }
            // A step of an edge that would cut through a node in the rank it leaves or enters crosses the edge of that
            // rank's band upright instead: where the bend stands, or within the width of the node it ends at.
            func blocked(_ a: CGPoint, _ b: CGPoint, _ r: Int, _ own: Int) -> Bool {
                layers[r].contains { v in
                    let near = MermaidRect.centered(pos[v], lg.w[v] + 6, lg.h[v] + 6)
                    return v != own && lg.kind[v] == .item && Shapes.segmentHits(a, b, near)
                }
            }
            func port(_ v: Int, _ from: CGPoint, _ y: CGFloat) -> CGFloat {
                let p = pos[v]
                if lg.kind[v] != .item { return p.x }
                let t = abs(from.y - p.y) > 1e-3 ? (y - p.y) / (from.y - p.y) : 0
                let reach = max(lg.w[v] / 2 - min(lg.w[v] * 0.2, 12), 0)
                return min(max(p.x + (from.x - p.x) * t, p.x - reach), p.x + reach)
            }
            var routes: [Route] = []
            for (i, chain) in chains.enumerated() {
                var points = [pos[chain[0]]]
                for k in 1..<chain.count {
                    let (u, w) = (chain[k - 1], chain[k])
                    let (a, b) = (pos[u], pos[w])
                    let (ru, rw) = (lg.rank[u], lg.rank[w])
                    // A node is left and reached upright through its own side: from a point just inside it.
                    func within(_ v: Int) -> CGFloat { min(lg.h[v] / 4, 4) }
                    if blocked(a, b, ru, u) {
                        let bottom = ys[ru] + thickness[ru] / 2
                        let x = port(u, b, bottom)
                        let y = lg.kind[u] == .item ? a.y + lg.h[u] / 2 - within(u) : bottom
                        points.append(CGPoint(x: x, y: y))
                        points.append(CGPoint(x: x, y: bottom + max(ys[rw] - bottom, 0) * 0.6))
                    }
                    if blocked(a, b, rw, w) {
                        let top = ys[rw] - thickness[rw] / 2
                        let x = port(w, a, top)
                        points.append(CGPoint(x: x, y: top - max(top - ys[ru], 0) * 0.6))
                        let y = lg.kind[w] == .item ? b.y - lg.h[w] / 2 + within(w) : top
                        points.append(CGPoint(x: x, y: y))
                    }
                    points.append(b)
                }
                let label = chain.first { lg.kind[$0] == .label }.map { pos[$0] }
                if reversed[i] { points.reverse() }
                routes.append(Route(points: points, label: label))
            }
            // The labels of a node's loops stand one above the other beside them.
            var labelStack = [CGFloat](repeating: 0, count: n)
            for l in spec.loops {
                labelStack[l.item] += l.label.map { tb($0).height + 4 } ?? 0
            }
            var labelTop = (0..<n).map { -labelStack[$0] / 2 }
            var seenLoops = [Int](repeating: 0, count: n)
            for l in spec.loops {
                let item = l.item
                let r = itemRects[item]
                let c = r.center
                let size = loopSize * CGFloat(seenLoops[item] + 1)
                seenLoops[item] += 1
                let (hw, hh) = (r.w / 2, r.h / 2)
                let points = [
                    CGPoint(x: c.x + hw * 0.5, y: c.y),
                    CGPoint(x: c.x + hw + size, y: c.y - hh * 0.6 - size * 0.25),
                    CGPoint(x: c.x + hw + size, y: c.y + hh * 0.6 + size * 0.25),
                    CGPoint(x: c.x + hw * 0.5, y: c.y),
                ]
                let label = l.label.map { drawn -> CGPoint in
                    let s = tb(drawn)
                    let y = c.y + labelTop[item] + (s.height + 4) / 2
                    labelTop[item] += s.height + 4
                    return CGPoint(x: c.x + hw + loopSize * CGFloat(loopCount[item]) + s.width / 2 + 4, y: y)
                }
                routes.append(Route(points: points, label: label))
            }

            // Bounds, so that everything starts at 0.
            var bounds: MermaidRect?
            func grow(_ r: MermaidRect) { bounds = bounds.map { $0.union(r) } ?? r }
            for v in 0..<total where lg.kind[v] != .dummy {
                grow(MermaidRect(xs[v] - lg.w[v] / 2, pos[v].y - lg.h[v] / 2, lg.w[v] + lg.loopRoom[v], lg.h[v]))
            }
            for r in clusterRects where r.w > 0 || r.h > 0 {
                grow(r)
            }
            for route in routes {
                for p in route.points { grow(MermaidRect(p.x, p.y, 0, 0)) }
            }
            let b = bounds ?? .zero
            let (width, height) = (b.w, b.h)
            func place(_ p: CGPoint) -> CGPoint {
                let (x, y) = (p.x - b.x, p.y - b.y)
                switch spec.dir {
                case .down: return CGPoint(x: x, y: y)
                case .up: return CGPoint(x: x, y: height - y)
                case .right: return CGPoint(x: y, y: x)
                case .left: return CGPoint(x: height - y, y: x)
                }
            }
            func placeRect(_ r: MermaidRect) -> MermaidRect {
                let (a, c) = (place(CGPoint(x: r.x, y: r.y)), place(CGPoint(x: r.right, y: r.bottom)))
                return MermaidRect(min(a.x, c.x), min(a.y, c.y), abs(a.x - c.x), abs(a.y - c.y))
            }
            itemRects = itemRects.map(placeRect)
            clusterRects = clusterRects.map(placeRect)
            for k in routes.indices {
                routes[k].points = routes[k].points.map(place)
                routes[k].label = routes[k].label.map(place)
            }
            return Arranged(width: across ? height : width, height: across ? width : height, items: itemRects,
                            clusters: clusterRects, routes: routes)
        }

        /// Takes out the detours the positions leave in long edges: the bends of a chain move towards the band
        /// between its two ends, as far as their neighbours in the layer let them, so that an edge only bulges where
        /// something is in its way.
        static func straighten(_ lg: LayeredGraph, _ layers: [[Int]], _ chains: [[Int]], _ xs: inout [CGFloat],
                               _ gap: [CGFloat]) {
            var slot = [Int](repeating: 0, count: lg.count)
            for layer in layers {
                for (i, v) in layer.enumerated() { slot[v] = i }
            }
            // Moves a bend towards `target` as far as its neighbours in the layer let it; whether it moved.
            func shift(_ xs: inout [CGFloat], _ v: Int, _ target: CGFloat) -> Bool {
                if abs(target - xs[v]) < 0.5 { return false }
                let layer = layers[lg.rank[v]]
                let i = slot[v]
                let lo = i > 0 ? xs[layer[i - 1]] + gap[layer[i - 1]] : -CGFloat.infinity
                let hi = i + 1 < layer.count ? xs[layer[i + 1]] - gap[v] : CGFloat.infinity
                let x = min(max(target, min(lo, xs[v])), max(hi, xs[v]))
                let moved = abs(x - xs[v]) >= 0.5
                if moved { xs[v] = x }
                return moved
            }
            let long = chains.filter { $0.count > 2 }
            for _ in 0..<8 {
                var moved = false
                for chain in long {
                    let (a, b) = (xs[chain[0]], xs[chain[chain.count - 1]])
                    for v in chain[1..<(chain.count - 1)] {
                        let target = min(max(xs[v], min(a, b)), max(a, b))
                        if shift(&xs, v, target) { moved = true }
                    }
                }
                if !moved { break }
            }
            // Then each bend halfway between the ones before and after it, so that bends a node pushes aside draw their
            // neighbours along and the edge curves round the node instead of zigzagging.
            for _ in 0..<16 {
                var moved = false
                for chain in long {
                    for k in 1..<(chain.count - 1) {
                        if shift(&xs, chain[k], (xs[chain[k - 1]] + xs[chain[k + 1]]) / 2) { moved = true }
                    }
                }
                if !moved { break }
            }
        }

        /// Which edges are turned round so that none makes a cycle: those depth-first search finds going back.
        static func breakCycles(_ n: Int, _ edges: [Link]) -> [Bool] {
            var outEdges = [[Int]](repeating: [], count: n)
            for (i, e) in edges.enumerated() { outEdges[e.from].append(i) }
            var reversed = [Bool](repeating: false, count: edges.count)
            // 0: not seen, 1: on the path, 2: done.
            var state = [UInt8](repeating: 0, count: n)
            for start in 0..<n where state[start] == 0 {
                var stack: [(v: Int, next: Int)] = [(start, 0)]
                state[start] = 1
                while let top = stack.last {
                    let v = top.v
                    if top.next < outEdges[v].count {
                        let e = outEdges[v][top.next]
                        stack[stack.count - 1].next += 1
                        let w = edges[e].to
                        switch state[w] {
                        case 0:
                            state[w] = 1
                            stack.append((w, 0))
                        case 1:
                            reversed[e] = true
                        default:
                            break
                        }
                    } else {
                        state[v] = 2
                        stack.removeLast()
                    }
                }
            }
            return reversed
        }

        /// An edge for ranking: from, to, its least length in ranks, its weight.
        struct SimplexEdge {
            var from: Int
            var to: Int
            var minlen: Int
            var weight: Int
        }

        /// Ranks for the nodes of a graph without cycles, every edge at least its minimum length long and the
        /// weighted lengths as short as they can be (network simplex). Each connected part starts at rank 0.
        static func rank(_ n: Int, _ edges: [SimplexEdge]) -> [Int] {
            // Parallel edges as one; a root joined to every node keeps the tree connected and costs nothing.
            struct Pair: Hashable {
                let a: Int
                let b: Int
            }
            var merged: [Pair: (minlen: Int, weight: Int)] = [:]
            var order: [Pair] = []
            for e in edges where e.from != e.to {
                let key = Pair(a: e.from, b: e.to)
                if let found = merged[key] {
                    merged[key] = (max(found.minlen, e.minlen), found.weight + e.weight)
                } else {
                    merged[key] = (e.minlen, e.weight)
                    order.append(key)
                }
            }
            let root = n
            var es = order.map { k -> SimplexEdge in
                let value = merged[k] ?? (0, 0)
                return SimplexEdge(from: k.a, to: k.b, minlen: value.minlen, weight: value.weight)
            }
            es += (0..<n).map { SimplexEdge(from: root, to: $0, minlen: 0, weight: 0) }
            let simplex = Simplex(n + 1, es)
            simplex.solve()
            // Each connected part from 0.
            var part = Array(0..<n)
            func find(_ v: Int) -> Int {
                var r = v
                while part[r] != r { r = part[r] }
                var x = v
                while part[x] != r {
                    let next = part[x]
                    part[x] = r
                    x = next
                }
                return r
            }
            for k in order {
                let (ra, rb) = (find(k.a), find(k.b))
                if ra != rb { part[ra] = rb }
            }
            var lowest: [Int: Int] = [:]
            for v in 0..<n {
                let p = find(v)
                lowest[p] = min(lowest[p] ?? simplex.rank[v], simplex.rank[v])
            }
            return (0..<n).map { v in simplex.rank[v] - (lowest[find(v)] ?? 0) }
        }

        final class Simplex {
            let n: Int
            let edges: [SimplexEdge]
            let adj: [[Int]]
            var rank: [Int]
            var tree: [Bool]
            var parent: [(node: Int, edge: Int)?]
            var low: [Int]
            var lim: [Int]
            var cut: [Int]

            init(_ n: Int, _ edges: [SimplexEdge]) {
                var adj = [[Int]](repeating: [], count: n)
                for (i, e) in edges.enumerated() {
                    adj[e.from].append(i)
                    adj[e.to].append(i)
                }
                self.n = n
                self.edges = edges
                self.adj = adj
                rank = Array(repeating: 0, count: n)
                tree = Array(repeating: false, count: edges.count)
                parent = Array(repeating: nil, count: n)
                low = Array(repeating: 0, count: n)
                lim = Array(repeating: 0, count: n)
                cut = Array(repeating: 0, count: n)
            }

            func slack(_ e: Int) -> Int {
                let edge = edges[e]
                return rank[edge.to] - rank[edge.from] - edge.minlen
            }

            func solve() {
                longestPath()
                feasibleTree()
                lowLim()
                cutValues()
                var guardCount = 0
                while let leaving = (0..<n).first(where: { parent[$0] != nil && cut[$0] < 0 }) {
                    guardCount += 1
                    if guardCount > 50 * n + 100 { break }
                    guard let (_, e) = parent[leaving], let entering = entering(e) else { break }
                    tree[e] = false
                    tree[entering] = true
                    lowLim()
                    cutValues()
                    updateRanks()
                }
            }

            /// Every node as high as its edges allow, the sources at 0.
            func longestPath() {
                var indegree = [Int](repeating: 0, count: n)
                for e in edges { indegree[e.to] += 1 }
                var queue = (0..<n).filter { indegree[$0] == 0 }
                var i = 0
                while i < queue.count {
                    let v = queue[i]
                    i += 1
                    for e in adj[v] {
                        let edge = edges[e]
                        if edge.from != v { continue }
                        rank[edge.to] = max(rank[edge.to], rank[edge.from] + edge.minlen)
                        indegree[edge.to] -= 1
                        if indegree[edge.to] == 0 { queue.append(edge.to) }
                    }
                }
            }

            /// A spanning tree of edges with no slack, ranks shifted until there is one.
            func feasibleTree() {
                var inTree = [Bool](repeating: false, count: n)
                inTree[0] = true
                var members = [0]
                while true {
                    var stack = members
                    while let v = stack.popLast() {
                        for e in adj[v] {
                            let edge = edges[e]
                            let w = edge.from == v ? edge.to : edge.from
                            if !inTree[w] && slack(e) == 0 {
                                inTree[w] = true
                                tree[e] = true
                                members.append(w)
                                stack.append(w)
                            }
                        }
                    }
                    if members.count >= n { break }
                    // The first of the least slack, as Rust's `min_by_key`.
                    var best: Int?
                    for e in edges.indices where inTree[edges[e].from] != inTree[edges[e].to] {
                        if best.map({ slack(e) < slack($0) }) ?? true { best = e }
                    }
                    guard let e = best else { break }
                    let delta = inTree[edges[e].from] ? slack(e) : -slack(e)
                    for v in members { rank[v] += delta }
                }
            }

            /// Post-order numbers of the tree from node 0: `lim` a node's own, `low` the lowest in its subtree.
            func lowLim() {
                var treeAdj = [[Int]](repeating: [], count: n)
                for (e, edge) in edges.enumerated() where tree[e] {
                    treeAdj[edge.from].append(e)
                    treeAdj[edge.to].append(e)
                }
                parent = Array(repeating: nil, count: n)
                var visited = [Bool](repeating: false, count: n)
                var next = 1
                var stack: [(v: Int, k: Int, low: Int)] = [(0, 0, next)]
                visited[0] = true
                while let top = stack.last {
                    let v = top.v
                    if top.k < treeAdj[v].count {
                        let e = treeAdj[v][top.k]
                        stack[stack.count - 1].k += 1
                        let edge = edges[e]
                        let w = edge.from == v ? edge.to : edge.from
                        if !visited[w] {
                            visited[w] = true
                            parent[w] = (v, e)
                            stack.append((w, 0, next))
                        }
                    } else {
                        low[v] = top.low
                        lim[v] = next
                        next += 1
                        stack.removeLast()
                    }
                }
            }

            func cutValues() {
                let post = Layered.stableOrder((0..<n).filter { parent[$0] != nil }) { lim[$0] }
                for v in post {
                    guard let (p, pe) = parent[v] else { continue }
                    let childIsTail = edges[pe].from == v
                    var value = edges[pe].weight
                    for e in adj[v] where e != pe {
                        let edge = edges[e]
                        let out = edge.from == v
                        let other = out ? edge.to : edge.from
                        if other == p { continue }
                        let pointsToHead = out == childIsTail
                        value += pointsToHead ? edge.weight : -edge.weight
                        if tree[e], let (q, qe) = parent[other], q == v, qe == e {
                            value += pointsToHead ? -cut[other] : cut[other]
                        }
                    }
                    cut[v] = value
                }
            }

            /// The non-tree edge with the least slack from the head side of the leaving edge to its tail side.
            func entering(_ e: Int) -> Int? {
                let (tail, head) = (edges[e].from, edges[e].to)
                let (sub, flip) = lim[tail] > lim[head] ? (head, true) : (tail, false)
                func below(_ v: Int) -> Bool { low[sub] <= lim[v] && lim[v] <= lim[sub] }
                var best: Int?
                for f in edges.indices where f != e && !tree[f] {
                    guard flip == below(edges[f].from) && flip != below(edges[f].to) else { continue }
                    if best.map({ slack(f) < slack($0) }) ?? true { best = f }
                }
                return best
            }

            func updateRanks() {
                // Parents before children: a parent's lim is greater than its subtree's.
                for v in Layered.stableOrder(Array(0..<n), by: { -lim[$0] }) {
                    guard let (p, e) = parent[v] else { continue }
                    let edge = edges[e]
                    rank[v] = edge.from == v ? rank[p] - edge.minlen : rank[p] + edge.minlen
                }
            }
        }

        /// Layers filled depth first from the top, so that what is connected starts out near each other.
        static func initialOrder(_ lg: LayeredGraph, _ maxRank: Int) -> [[Int]] {
            let total = lg.count
            var layers = [[Int]](repeating: [], count: maxRank + 1)
            var visited = [Bool](repeating: false, count: total)
            for s in stableOrder(Array(0..<total), by: { lg.rank[$0] }) where !visited[s] {
                var stack = [s]
                while let v = stack.popLast() {
                    if visited[v] { continue }
                    visited[v] = true
                    layers[lg.rank[v]].append(v)
                    for w in lg.down[v].reversed() where !visited[w] {
                        stack.append(w)
                    }
                }
            }
            return layers
        }

        /// Each cluster's mean position over all its layers, which keeps clusters side by side in the same order on
        /// every layer they share.
        static func clusterPositions(_ lg: LayeredGraph, _ layers: [[Int]], _ m: Int, _ cparent: [Int?]) -> [CGFloat] {
            if m == 0 { return [] }
            var sum = [CGFloat](repeating: 0, count: m)
            var count = [Int](repeating: 0, count: m)
            for layer in layers {
                for (i, v) in layer.enumerated() {
                    var k = lg.group[v]
                    while let c = k {
                        sum[c] += CGFloat(i)
                        count[c] += 1
                        k = cparent[c]
                    }
                }
            }
            return (0..<m).map { count[$0] > 0 ? sum[$0] / CGFloat(count[$0]) : 0 }
        }

        /// A layer sorted by `keys` (by node), with every cluster's members together and sibling clusters in the
        /// order of their overall positions; with `borders`, each cluster's block between its two border nodes.
        static func sortLayer(_ layer: [Int], _ keys: [CGFloat], _ r: Int, _ group: [Int?], _ cparent: [Int?],
                              _ span: [(lo: Int, hi: Int)], _ gpos: [CGFloat], _ borders: [Int: (left: Int, right: Int)]?) -> [Int] {
            let m = cparent.count
            if m == 0 {
                var out = layer
                var outKeys = layer.map { keys[$0] }
                sortByKeys(&out, &outKeys)
                return out
            }
            // What stands directly in each cluster (and, last, in none): a node `v` as itself, a cluster `c` as -1 - c.
            var kids = [[Int]](repeating: [], count: m + 1)
            for c in 0..<m where span[c].lo <= r && r <= span[c].hi {
                kids[cparent[c] ?? m].append(-1 - c)
            }
            var sum = [CGFloat](repeating: 0, count: m)
            var count = [Int](repeating: 0, count: m)
            for v in layer {
                kids[group[v] ?? m].append(v)
                var k = group[v]
                while let c = k {
                    sum[c] += keys[v]
                    count[c] += 1
                    k = cparent[c]
                }
            }
            for l in kids.indices where !kids[l].isEmpty {
                var list = kids[l]
                var listKeys = list.map { child -> CGFloat in
                    if child >= 0 { return keys[child] }
                    let c = -1 - child
                    return count[c] > 0 ? sum[c] / CGFloat(count[c]) : gpos[c]
                }
                sortByKeys(&list, &listKeys)
                // Sibling clusters in the order of their overall positions, in the places clusters took.
                let slots = list.indices.filter { list[$0] < 0 }
                if slots.count > 1 {
                    let clusters = slots.map { -1 - list[$0] }.sorted { gpos[$0] != gpos[$1] ? gpos[$0] < gpos[$1] : $0 < $1 }
                    for (slot, c) in zip(slots, clusters) { list[slot] = -1 - c }
                }
                kids[l] = list
            }
            var out: [Int] = []
            out.reserveCapacity(layer.count)
            var stack: [(list: Int, i: Int)] = [(m, 0)]
            while let (list, i) = stack.popLast() {
                if i >= kids[list].count {
                    if list < m, let pair = borders?[list] { out.append(pair.right) }
                    continue
                }
                stack.append((list, i + 1))
                let child = kids[list][i]
                if child >= 0 {
                    out.append(child)
                } else {
                    let c = -1 - child
                    if let pair = borders?[c] { out.append(pair.left) }
                    stack.append((c, 0))
                }
            }
            return out
        }

        /// Sorts `items` by their `keys` (one each), equal ones kept in their order, as Rust's stable sorts do: by
        /// insertion, which is quick for the short runs layers are.
        static func sortByKeys(_ items: inout [Int], _ keys: inout [CGFloat]) {
            var i = 1
            while i < items.count {
                let (item, key) = (items[i], keys[i])
                var j = i - 1
                while j >= 0 && keys[j] > key {
                    items[j + 1] = items[j]
                    keys[j + 1] = keys[j]
                    j -= 1
                }
                items[j + 1] = item
                keys[j + 1] = key
                i += 1
            }
        }

        /// Crossings reduced: barycentre sweeps down and up, each followed by swapping neighbours that cross less the
        /// other way round; the best order seen is kept.
        static func order(_ lg: LayeredGraph, _ layers: inout [[Int]], _ cparent: [Int?], _ span: [(lo: Int, hi: Int)],
                          _ gpos: inout [CGFloat]) {
            let total = lg.count
            let up = Packed(lg.up)
            let down = Packed(lg.down)
            var pos = [Int](repeating: 0, count: total)
            for layer in layers {
                for (i, v) in layer.enumerated() { pos[v] = i }
            }
            var best = layers
            var bestCount = crossings(down, layers, pos)
            var sinceBest = 0
            var keys = [CGFloat](repeating: 0, count: total)
            for sweep in 0..<24 {
                if bestCount == 0 || sinceBest >= 4 { break }
                let downward = sweep % 2 == 0
                let rows: [Int] = downward ? Array(1..<max(layers.count, 1)) : Array((0..<max(layers.count - 1, 0)).reversed())
                let neighbours = downward ? up : down
                for r in rows {
                    let layer = layers[r]
                    var i = 0
                    while i < layer.count {
                        let v = layer[i]
                        let (from, to) = (neighbours.start[v], neighbours.start[v + 1])
                        if from == to {
                            keys[v] = CGFloat(i)
                        } else {
                            var sum: CGFloat = 0
                            var k = from
                            while k < to {
                                sum += CGFloat(pos[neighbours.list[k]])
                                k += 1
                            }
                            keys[v] = sum / CGFloat(to - from)
                        }
                        i += 1
                    }
                    let sorted = sortLayer(layer, keys, r, lg.group, cparent, span, gpos, nil)
                    layers[r] = sorted
                    i = 0
                    while i < sorted.count {
                        pos[sorted[i]] = i
                        i += 1
                    }
                }
                transpose(lg.group, up, down, &layers, &pos)
                gpos = clusterPositions(lg, layers, cparent.count, cparent)
                let count = crossings(down, layers, pos)
                if count < bestCount {
                    bestCount = count
                    best = layers
                    sinceBest = 0
                } else {
                    sinceBest += 1
                }
            }
            layers = best
            gpos = clusterPositions(lg, layers, cparent.count, cparent)
        }

        /// Swaps neighbours of the same cluster where that crosses fewer edges, until no swap helps.
        static func transpose(_ group: [Int?], _ up: Packed, _ down: Packed, _ layers: inout [[Int]], _ pos: inout [Int]) {
            /// How many pairs of `u`'s and `v`'s edges cross with `u` before `v`, and with `v` before `u`.
            func pairCrossings(_ u: Int, _ v: Int) -> (kept: Int, swapped: Int) {
                var (kept, swapped) = (0, 0)
                // (Loops of `while`, which unoptimised builds run several times faster than `for` over ranges.)
                func count(_ start: [Int], _ list: [Int]) {
                    var i = start[u]
                    let (a1, b0, b1) = (start[u + 1], start[v], start[v + 1])
                    if b0 == b1 { return }
                    while i < a1 {
                        let px = pos[list[i]]
                        var j = b0
                        while j < b1 {
                            let py = pos[list[j]]
                            if px > py {
                                kept += 1
                            } else if px < py {
                                swapped += 1
                            }
                            j += 1
                        }
                        i += 1
                    }
                }
                count(up.start, up.list)
                count(down.start, down.list)
                return (kept, swapped)
            }
            for _ in 0..<8 {
                var improved = false
                for r in layers.indices where layers[r].count > 1 {
                    var layer = layers[r]
                    var changed = false
                    var i = 0
                    while i + 1 < layer.count {
                        let (u, v) = (layer[i], layer[i + 1])
                        if group[u] == group[v] {
                            let count = pairCrossings(u, v)
                            if count.swapped < count.kept {
                                layer.swapAt(i, i + 1)
                                pos[u] = i + 1
                                pos[v] = i
                                changed = true
                            }
                        }
                        i += 1
                    }
                    if changed {
                        layers[r] = layer
                        improved = true
                    }
                }
                if !improved { break }
            }
        }

        /// How many pairs of edges cross between each two neighbouring layers (counted with an accumulator tree).
        static func crossings(_ down: Packed, _ layers: [[Int]], _ pos: [Int]) -> Int {
            var total = 0
            if layers.count < 2 { return 0 }
            var tree: [Int] = []
            var souths: [Int] = []
            for r in 0..<(layers.count - 1) {
                let south = layers[r + 1].count
                if south == 0 { continue }
                // The edges' lower ends, ordered by their upper ends (which come in the layer's order), then by their
                // own.
                souths.removeAll(keepingCapacity: true)
                let north = layers[r]
                var n = 0
                while n < north.count {
                    let u = north[n]
                    let start = souths.count
                    var k = down.start[u]
                    let end = down.start[u + 1]
                    while k < end {
                        let p = pos[down.list[k]]
                        var j = souths.count
                        souths.append(p)
                        while j > start && souths[j - 1] > p {
                            souths[j] = souths[j - 1]
                            j -= 1
                        }
                        souths[j] = p
                        k += 1
                    }
                    n += 1
                }
                var first = 1
                while first < south { first <<= 1 }
                let size = 2 * first - 1
                if tree.count < size {
                    tree = [Int](repeating: 0, count: size)
                } else {
                    for k in 0..<size { tree[k] = 0 }
                }
                let offset = first - 1
                var e = 0
                while e < souths.count {
                    var index = souths[e] + offset
                    e += 1
                    tree[index] += 1
                    var weight = 0
                    while index > 0 {
                        if index % 2 == 1 { weight += tree[index + 1] }
                        index = (index - 1) / 2
                        tree[index] += 1
                    }
                    total += weight
                }
            }
            return total
        }

        /// Horizontal coordinates (Brandes–Köpf): four alignments of nodes with their median neighbours, each
        /// compacted, balanced by the median of the four where that keeps every separation, by their mean where it
        /// does not. `gap[v]` is the separation `v` keeps from the next node in its layer.
        static func positionX(_ lg: LayeredGraph, _ layers: [[Int]], _ gap: [CGFloat]) -> [CGFloat] {
            let total = lg.count
            let up = Packed(lg.up)
            let down = Packed(lg.down)
            var pos = [Int](repeating: 0, count: total)
            for layer in layers {
                for (i, v) in layer.enumerated() { pos[v] = i }
            }
            var inner = [Bool](repeating: false, count: total)
            var border = [Bool](repeating: false, count: total)
            for v in 0..<total {
                switch lg.kind[v] {
                case .item: break
                case .border: (inner[v], border[v]) = (true, true)
                case .dummy, .label: inner[v] = true
                }
            }
            // The edges that give way, by their places in `up` and in `down` (every copy of an edge alike).
            var conflictUp = [Bool](repeating: false, count: up.list.count)
            var conflictDown = [Bool](repeating: false, count: down.list.count)
            func giveWay(_ u: Int, _ s: Int) {
                var k = up.start[s]
                while k < up.start[s + 1] {
                    if up.list[k] == u { conflictUp[k] = true }
                    k += 1
                }
                k = down.start[u]
                while k < down.start[u + 1] {
                    if down.list[k] == s { conflictDown[k] = true }
                    k += 1
                }
            }
            if layers.count > 1 {
                for r in 0..<(layers.count - 1) {
                    let (prev, layer) = (layers[r], layers[r + 1])
                    // Segments that cross an inner segment (between two dummies) give way to it.
                    var k0 = 0
                    var scan = 0
                    var i = 0
                    while i < layer.count {
                        let v = layer[i]
                        var w = -1
                        if inner[v] {
                            var k = up.start[v]
                            while k < up.start[v + 1] {
                                if inner[up.list[k]] {
                                    w = up.list[k]
                                    break
                                }
                                k += 1
                            }
                        }
                        if w >= 0 || i + 1 == layer.count {
                            let k1 = w >= 0 ? pos[w] : prev.count
                            var t = scan
                            while t <= i {
                                let s = layer[t]
                                var k = up.start[s]
                                while k < up.start[s + 1] {
                                    let u = up.list[k]
                                    if (pos[u] < k0 || k1 < pos[u]) && !(inner[u] && inner[s]) { giveWay(u, s) }
                                    k += 1
                                }
                                t += 1
                            }
                            scan = i + 1
                            k0 = k1
                        }
                        i += 1
                    }
                    // Nothing crosses the side of a cluster without giving way to it.
                    for b in layer where border[b] && up.start[b] < up.start[b + 1] {
                        let a = up.list[up.start[b]]
                        for x in layer where x != b {
                            var k = up.start[x]
                            while k < up.start[x + 1] {
                                let u = up.list[k]
                                if (pos[u] < pos[a] && pos[x] > pos[b]) || (pos[u] > pos[a] && pos[x] < pos[b]) { giveWay(u, x) }
                                k += 1
                            }
                        }
                    }
                }
            }

            var results: [[CGFloat]] = []
            var places: [Int] = []
            var placeKeys: [CGFloat] = []
            for (downward, rightward) in [(false, false), (false, true), (true, false), (true, true)] {
                var order = downward ? layers.reversed() : layers
                if rightward {
                    for k in order.indices { order[k].reverse() }
                }
                var vpos = [Int](repeating: 0, count: total)
                for layer in order {
                    for (i, v) in layer.enumerated() { vpos[v] = i }
                }
                var root = Array(0..<total)
                var align = Array(0..<total)
                let lists = downward ? down : up
                let conflict = downward ? conflictDown : conflictUp
                for layer in order {
                    var previous = -1
                    for v in layer {
                        let (from, to) = (lists.start[v], lists.start[v + 1])
                        if from == to { continue }
                        // The places of its edges in `lists`, in the order of their other ends across the layer.
                        places.removeAll(keepingCapacity: true)
                        placeKeys.removeAll(keepingCapacity: true)
                        var k = from
                        while k < to {
                            places.append(k)
                            placeKeys.append(CGFloat(vpos[lists.list[k]]))
                            k += 1
                        }
                        if places.count > 1 { sortByKeys(&places, &placeKeys) }
                        let mid = CGFloat(places.count - 1) / 2
                        var median = Int(mid.rounded(.down))
                        while median <= Int(mid.rounded(.up)) {
                            let edge = places[median]
                            let w = lists.list[edge]
                            if align[v] == v && previous < vpos[w] && !conflict[edge] {
                                align[w] = v
                                root[v] = root[w]
                                align[v] = root[v]
                                previous = vpos[w]
                            }
                            median += 1
                        }
                    }
                }
                // Blocks placed as far left as separations allow, then pulled right into room left unused. Each block
                // keeps from the next the widest separation asked for between them. (The order of the lists does not
                // change the outcome: every order of the blocks that puts each after those to its left gives the same.)
                var succ = [[(node: Int, sep: CGFloat)]](repeating: [], count: total)
                for layer in order where layer.count > 1 {
                    var k = 1
                    while k < layer.count {
                        let (u, v) = (layer[k - 1], layer[k])
                        let s = rightward ? gap[v] : gap[u]
                        let (a, b) = (root[u], root[v])
                        if let j = succ[a].firstIndex(where: { $0.node == b }) {
                            succ[a][j].sep = max(succ[a][j].sep, s)
                        } else {
                            succ[a].append((b, s))
                        }
                        k += 1
                    }
                }
                var pred = [[(node: Int, sep: CGFloat)]](repeating: [], count: total)
                var indegree = [Int](repeating: 0, count: total)
                for a in 0..<total {
                    for (b, s) in succ[a] {
                        pred[b].append((a, s))
                        indegree[b] += 1
                    }
                }
                var queue = (0..<total).filter { root[$0] == $0 && indegree[$0] == 0 }
                var topo: [Int] = []
                var i = 0
                while i < queue.count {
                    let b = queue[i]
                    i += 1
                    topo.append(b)
                    for (c, _) in succ[b] {
                        indegree[c] -= 1
                        if indegree[c] == 0 { queue.append(c) }
                    }
                }
                var xs = [CGFloat](repeating: 0, count: total)
                for b in topo {
                    var x: CGFloat = 0
                    for (p, s) in pred[b] { x = max(x, xs[p] + s) }
                    xs[b] = x
                }
                for b in topo.reversed() where !succ[b].isEmpty {
                    if case .border(_, let left) = lg.kind[b], left == rightward { continue }
                    var least = CGFloat.infinity
                    for (c, s) in succ[b] { least = min(least, xs[c] - s) }
                    if least.isFinite { xs[b] = max(xs[b], least) }
                }
                var x = (0..<total).map { xs[root[$0]] }
                if rightward {
                    x = x.map { -$0 }
                }
                results.append(x)
            }

            // Aligned to the narrowest of the four, then balanced.
            func width(_ x: [CGFloat]) -> CGFloat {
                var (lo, hi) = (CGFloat.infinity, -CGFloat.infinity)
                for v in 0..<total {
                    lo = min(lo, x[v] - lg.w[v] / 2)
                    hi = max(hi, x[v] + lg.w[v] / 2)
                }
                return hi - lo
            }
            let widths = results.map(width)
            var narrowest = 0
            for k in 1..<4 where widths[k] < widths[narrowest] { narrowest = k }
            func lo(_ x: [CGFloat]) -> CGFloat { x.reduce(CGFloat.infinity, min) }
            func hi(_ x: [CGFloat]) -> CGFloat { x.reduce(-CGFloat.infinity, max) }
            let (targetLo, targetHi) = (lo(results[narrowest]), hi(results[narrowest]))
            for k in results.indices {
                let delta = k % 2 == 0 ? targetLo - lo(results[k]) : targetHi - hi(results[k])
                results[k] = results[k].map { $0 + delta }
            }
            // The median of four: the larger of the two smaller ones plus the smaller of the two larger ones, halved.
            let balanced = (0..<total).map { v -> CGFloat in
                let (a, b, c, d) = (results[0][v], results[1][v], results[2][v], results[3][v])
                return (max(min(a, b), min(c, d)) + min(max(a, b), max(c, d))) / 2
            }
            let feasible = layers.allSatisfy { layer in
                layer.count < 2 || (1..<layer.count).allSatisfy { balanced[layer[$0]] - balanced[layer[$0 - 1]] >= gap[layer[$0 - 1]] - 0.01 }
            }
            if feasible { return balanced }
            return (0..<total).map { v -> CGFloat in
                let sum = results[0][v] + results[1][v] + results[2][v]
                return (sum + results[3][v]) / 4
            }
        }
    }
}
