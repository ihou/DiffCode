import Foundation

/// One row of the commit graph: the commit, the lane its dot sits in, and the lines that pass through the row.
///
/// Each row draws only its own slice of the lines, from its top edge to its bottom edge, so rows can be
/// rendered lazily and independently and still join up into continuous branches.
struct GraphRow: Identifiable, Equatable {
    /// A line inside one row. Lanes are columns; `from` is at the top or the middle, `to` at the middle or the bottom.
    struct Segment: Equatable {
        enum Span: Equatable {
            /// From the top edge of lane `from` into the commit's dot.
            case intoNode
            /// Straight through the row in lane `from` (`to` is the same lane).
            case through
            /// From the commit's dot down to the bottom edge of lane `to`.
            case outOfNode
        }

        var span: Span
        var from: Int
        var to: Int
        var color: Int
    }

    let commit: Commit
    let column: Int
    let color: Int
    let segments: [Segment]
    /// Lanes this row touches, so the graph column can be sized to the widest row.
    let width: Int

    var id: String { commit.hash }
}

enum CommitGraph {
    /// Assigns lanes to commits listed children-before-parents (`git log --date-order` or `--topo-order`).
    ///
    /// A lane holds the hash of the commit it is waiting for. A commit takes the lane that waits for it
    /// (or a free one when nothing does: a branch tip), hands that lane on to its first parent, and opens
    /// lanes for any further parents. Lanes that waited for the same commit merge into its dot.
    /// Lanes are never compacted, so a line that passes a row stays in its column.
    /// The commits `keep` picks out of `commits` (listed children before parents), each with its parents replaced by
    /// its nearest picked ancestors, so the graph of what a search finds still joins up (#78). Git does not do this
    /// for `--grep` or `--author`. An ancestor older than `commits` reach is left out.
    ///
    /// At most `limit` commits are returned; `truncated` says more were picked. Their parents may be picked commits
    /// past the limit, whose lines then run off the bottom as they do past the last page.
    static func filtered(_ commits: [Commit], limit: Int, keep: (Commit) -> Bool) -> (commits: [Commit], truncated: Bool) {
        var picked = Set<String>()
        for commit in commits where keep(commit) { picked.insert(commit.hash) }
        // For each commit not picked, the picked ones nearest above it. Parents come after their children, so going
        // from the oldest up, a commit's parents are done before it.
        var nearest: [String: [String]] = [:]
        func ancestors(_ parents: [String]) -> [String] {
            var found: [String] = []
            for parent in parents {
                for hash in picked.contains(parent) ? [parent] : nearest[parent] ?? [] where !found.contains(hash) {
                    found.append(hash)
                    // A merge of many lines would otherwise fan out without end.
                    if found.count == 8 { return found }
                }
            }
            return found
        }
        for commit in commits.reversed() where !picked.contains(commit.hash) {
            let found = ancestors(commit.parents)
            if !found.isEmpty { nearest[commit.hash] = found }
        }
        var shown: [Commit] = []
        for commit in commits where picked.contains(commit.hash) {
            if shown.count == limit { return (shown, true) }
            var rewritten = commit
            rewritten.parents = ancestors(commit.parents)
            shown.append(rewritten)
        }
        return (shown, false)
    }

    static func layout(_ commits: [Commit]) -> [GraphRow] {
        var lanes: [String?] = []
        var colors: [Int] = []
        var nextColor = 0
        var rows: [GraphRow] = []
        rows.reserveCapacity(commits.count)

        func freeLane() -> Int {
            if let index = lanes.firstIndex(where: { $0 == nil }) { return index }
            lanes.append(nil)
            colors.append(0)
            return lanes.count - 1
        }

        for commit in commits {
            let before = lanes
            let beforeColors = colors
            var column: Int
            if let waiting = lanes.firstIndex(where: { $0 == commit.hash }) {
                column = waiting
            } else {
                column = freeLane()
                colors[column] = nextColor
                nextColor += 1
            }
            let color = colors[column]

            var segments: [GraphRow.Segment] = []
            for (lane, hash) in before.enumerated() {
                guard let hash else { continue }
                if hash == commit.hash {
                    segments.append(.init(span: .intoNode, from: lane, to: column, color: beforeColors[lane]))
                } else {
                    segments.append(.init(span: .through, from: lane, to: lane, color: beforeColors[lane]))
                }
            }

            // Every lane that was waiting for this commit ends here; its own lane carries on to the first parent.
            for lane in lanes.indices where lanes[lane] == commit.hash { lanes[lane] = nil }

            if let first = commit.parents.first {
                if let existing = lanes.firstIndex(where: { $0 == first }) {
                    // Another child already leads to this parent: join that line rather than drawing a second one.
                    // The bend keeps this branch's colour until it meets the other line, so it reads as this branch.
                    segments.append(.init(span: .outOfNode, from: column, to: existing, color: color))
                } else {
                    lanes[column] = first
                    colors[column] = color
                    segments.append(.init(span: .outOfNode, from: column, to: column, color: color))
                }
                for parent in commit.parents.dropFirst() {
                    if let existing = lanes.firstIndex(where: { $0 == parent }) {
                        segments.append(.init(span: .outOfNode, from: column, to: existing, color: colors[existing]))
                    } else {
                        let lane = freeLane()
                        lanes[lane] = parent
                        colors[lane] = nextColor
                        nextColor += 1
                        segments.append(.init(span: .outOfNode, from: column, to: lane, color: colors[lane]))
                    }
                }
            }

            while let last = lanes.last, last == nil {
                lanes.removeLast()
                colors.removeLast()
            }
            let width = max(before.count, lanes.count, column + 1)
            rows.append(GraphRow(commit: commit, column: column, color: color, segments: segments, width: width))
        }
        return rows
    }
}

// MARK: - Labels on commits

/// A label on a commit: a branch or tag that points at it, from `git log --decorate=full --format=%D`.
struct RefLabel: Hashable {
    enum Kind: Hashable { case head, local, remote, tag, other }

    /// The full ref it stands for (refs/heads/x, refs/remotes/origin/x, refs/tags/v1), or "HEAD" when detached.
    var ref: String
    /// What it shows: x, origin/x, v1.
    var name: String
    var kind: Kind
    /// Remotes whose branch of the same name is at the same commit: shown with the local one, "main │ origin" (#36).
    var remotes: [String] = []

    /// The labels for a commit's decorations: local branches first, then tags, then remote branches, so that when not all
    /// fit a branch shows rather than its copy on the remote. A remote branch at the same commit as the local one of the
    /// same name joins its label, and a remote's HEAD (which only says which branch is the remote's default) is left out.
    static func labels(_ decorations: [String]) -> [RefLabel] {
        let parsed: [RefLabel] = decorations.compactMap { decoration in
            if decoration == "HEAD" { return RefLabel(ref: "HEAD", name: "HEAD", kind: .head) }
            if decoration.hasPrefix("HEAD -> ") {
                let ref = String(decoration.dropFirst("HEAD -> ".count))
                return RefLabel(ref: ref, name: shortName(ref), kind: .head)
            }
            if decoration.hasPrefix("tag: ") {
                let ref = String(decoration.dropFirst("tag: ".count))
                return RefLabel(ref: ref, name: shortName(ref), kind: .tag)
            }
            if decoration.hasPrefix("refs/remotes/") {
                if decoration.hasSuffix("/HEAD") { return nil }
                return RefLabel(ref: decoration, name: shortName(decoration), kind: .remote)
            }
            return RefLabel(ref: decoration, name: shortName(decoration), kind: decoration.hasPrefix("refs/heads/") ? .local : .other)
        }
        var labels = parsed.filter { $0.kind != .remote }
        for label in parsed where label.kind == .remote {
            if let slash = label.name.firstIndex(of: "/"),
               let local = labels.firstIndex(where: { ($0.kind == .local || $0.kind == .head) && $0.name == label.name[label.name.index(after: slash)...] }) {
                labels[local].remotes.append(String(label.name[..<slash]))
            } else {
                labels.append(label)
            }
        }
        func rank(_ label: RefLabel) -> Int {
            switch label.kind {
            case .head, .local, .other: return 0
            case .tag: return 1
            case .remote: return 2
            }
        }
        return labels.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    private static func shortName(_ ref: String) -> String {
        for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] where ref.hasPrefix(prefix) {
            return String(ref.dropFirst(prefix.count))
        }
        return ref
    }
}

// MARK: - Branches and tags

/// A branch or tag, as `git for-each-ref` reports it.
struct GitRef: Identifiable, Hashable {
    enum Kind: Hashable { case local, remote, tag }

    var name: String        // full: refs/heads/main
    var shortName: String   // main, origin/main, v1.0
    var kind: Kind
    /// The commit it points at (peeled, for annotated tags).
    var target: String
    var upstream: String?
    var ahead = 0
    var behind = 0
    /// The upstream branch no longer exists.
    var upstreamGone = false
    var isHead = false
    var date: Date

    var id: String { name }
}

extension Git {
    private static let refFormat = "%(refname)%1f%(refname:short)%1f%(objectname)%1f%(*objectname)%1f%(upstream:short)%1f%(upstream:track,nobracket)%1f%(HEAD)%1f%(committerdate:unix)%1f%(symref)%1e"

    static func refs(in dir: URL) async throws -> [GitRef] {
        let data = try await run(["for-each-ref", "--sort=-committerdate", "--format=\(refFormat)",
                                  "refs/heads", "refs/remotes", "refs/tags"], in: dir)
        return parseRefs(data)
    }

    /// Local branch names checked out most recently, newest first, from HEAD's reflog.
    static func recentBranches(in dir: URL, reflogLimit: Int = 200) async -> [String] {
        guard let data = try? await run(["reflog", "show", "HEAD", "-n", "\(reflogLimit)", "--format=%gs"], in: dir) else {
            return []
        }
        return parseRecentCheckouts(data)
    }

    /// Parses `checkout: moving from <from> to <to>` lines into deduplicated branch names, newest first.
    static func parseRecentCheckouts(_ data: Data) -> [String] {
        let prefix = "checkout: moving from "
        var seen = Set<String>()
        var names: [String] = []
        for raw in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(prefix), let range = line.range(of: " to ", options: .backwards) else { continue }
            var target = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if target.hasPrefix("refs/heads/") {
                target = String(target.dropFirst("refs/heads/".count))
            }
            guard !target.isEmpty, seen.insert(target).inserted else { continue }
            names.append(target)
        }
        return names
    }

    static func parseRefs(_ data: Data) -> [GitRef] {
        var refs: [GitRef] = []
        for record in data.split(separator: 0x1e, omittingEmptySubsequences: true) {
            let fields = record.split(separator: 0x1f, omittingEmptySubsequences: false).map {
                String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard fields.count >= 9, !fields[0].isEmpty else { continue }
            // origin/HEAD and the like only point at another ref.
            if !fields[8].isEmpty { continue }
            let kind: GitRef.Kind
            if fields[0].hasPrefix("refs/heads/") {
                kind = .local
            } else if fields[0].hasPrefix("refs/remotes/") {
                kind = .remote
            } else if fields[0].hasPrefix("refs/tags/") {
                kind = .tag
            } else {
                continue
            }
            var ref = GitRef(name: fields[0], shortName: fields[1], kind: kind,
                             target: fields[3].isEmpty ? fields[2] : fields[3],
                             upstream: fields[4].isEmpty ? nil : fields[4],
                             isHead: fields[6] == "*",
                             date: Date(timeIntervalSince1970: TimeInterval(fields[7]) ?? 0))
            // "ahead 2, behind 1", "ahead 3", "gone"
            for piece in fields[5].split(separator: ",") {
                let words = piece.split(separator: " ")
                if words.first == "gone" { ref.upstreamGone = true }
                if words.count == 2, let count = Int(words[1]) {
                    if words[0] == "ahead" { ref.ahead = count }
                    if words[0] == "behind" { ref.behind = count }
                }
            }
            refs.append(ref)
        }
        return refs
    }
}
