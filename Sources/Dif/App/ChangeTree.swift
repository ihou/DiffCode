import Foundation

/// One visible row of a change list: a repository or group header, a directory, or a file.
struct ChangeRow: Identifiable, Equatable {
    enum Kind: Equatable {
        /// A repository of a group, with its changes under it (#32).
        case repository(title: String, branch: String?, count: Int)
        case group(title: String, count: Int)
        case directory(name: String, count: Int)
        case file(FileChange)
    }

    var id: String
    var depth: Int
    var kind: Kind
    var isExpanded = true

    var file: FileChange? {
        if case .file(let change) = kind { return change }
        return nil
    }

    /// A folder's row: its path, from the repository's top wherever the rows start.
    var folder: String? {
        guard case .directory = kind else { return nil }
        return ChangeTree.directory(ofID: id)?.folder
    }

    static func fileID(_ path: String) -> String { "f:" + path }

    /// A file's row: in the staging-area mode a file can be both staged and not (#35), a row in each list, so the
    /// staged one is told apart by a mark no path starts with.
    static func fileID(_ change: FileChange) -> String {
        change.stage == .staged ? "f:" + stagedMark + change.path : "f:" + change.path
    }

    private static let stagedMark = "\u{1}"

    static func isStaged(fileID id: String) -> Bool { id.hasPrefix("f:" + stagedMark) }

    /// The path of a file row's id.
    static func path(ofFileID id: String) -> String {
        let rest = id.dropFirst(2)
        return String(rest.hasPrefix(stagedMark) ? rest.dropFirst(stagedMark.count) : rest)
    }
}

/// Builds the flattened, collapsible tree shown in the Changes and commit-files lists.
enum ChangeTree {
    private final class Node {
        var children: [String: Node] = [:]
        var files: [FileChange] = []
        var total = 0
    }

    /// `path` from the folder `from` on ("" for the repository's top), or the whole of it when it is elsewhere.
    static func path(_ path: String, from: String) -> String {
        !from.isEmpty && OneFolder.holds(from, path) ? String(path.utf8.dropFirst(from.utf8.count + 1)) ?? path : path
    }

    /// The folder a file is in, from the folder `from` on: "" right in it.
    static func directory(_ change: FileChange, from: String) -> String {
        (path(change.path, from: from) as NSString).deletingLastPathComponent
    }

    /// What a filter typed over a list looks for.
    static func needle(_ filter: String) -> String { filter.trimmingCharacters(in: .whitespaces).lowercased() }

    /// Whether a filter typed over a list keeps a file. `needle` is looked for in the path as the list has it, from the
    /// folder `from` on.
    static func passes(_ change: FileChange, _ needle: String, from: String) -> Bool {
        needle.isEmpty || path(change.path, from: from).lowercased().contains(needle)
    }

    /// - Parameters:
    ///   - from: the folder the tree starts at: the way there, the same for every file, is not drawn. What is elsewhere
    ///     follows by its whole path. "" for the repository's top.
    ///   - splitUnversioned: show untracked files under their own "Unversioned Files" header, as IntelliJ does.
    static func rows(from: String = "", changes: [FileChange], flat: Bool, collapsed: Set<String>, filter: String,
                     splitUnversioned: Bool) -> [ChangeRow] {
        let needle = needle(filter)
        let visible = needle.isEmpty ? changes : changes.filter { passes($0, needle, from: from) }

        guard splitUnversioned else {
            return build(visible, group: "c", depth: 0, flat: flat, collapsed: collapsed, from: from)
        }
        // The staging-area mode (#35) lists what is staged first, then what is not.
        let staging = changes.contains { $0.stage != nil }
        let groups: [(String, String)] = staging
            ? [("staged", L("Staged", "已暂存")), ("changes", L("Unstaged", "未暂存")), ("unversioned", L("Unversioned Files", "未跟踪文件"))]
            : [("changes", L("Changes", "变更")), ("unversioned", L("Unversioned Files", "未跟踪文件"))]
        return grouped(visible, groups, flat: flat, collapsed: collapsed, from: from, by: group(of:))
    }

    /// The rows of two folders compared (#146): what differs, then what only one of them has.
    static func sideRows(changes: [FileChange], flat: Bool, collapsed: Set<String>, filter: String) -> [ChangeRow] {
        let visible = passing(changes, filter)
        let groups = [("differ", L("Different", "内容不同")), ("left", L("Only on the Left", "只在左侧")), ("right", L("Only on the Right", "只在右侧"))]
        return grouped(visible, groups, flat: flat, collapsed: collapsed, from: "", by: side(of:))
    }

    private static func passing(_ changes: [FileChange], _ filter: String) -> [FileChange] {
        let needle = needle(filter)
        return needle.isEmpty ? changes : changes.filter { passes($0, needle, from: "") }
    }

    private static func side(of change: FileChange) -> String {
        change.kind == .deleted ? "left" : change.kind == .added ? "right" : "differ"
    }

    /// `files(for:in:)`, of the rows of `sideRows`: what the filter leaves out is not under them.
    static func sideFiles(for ids: Set<String>, in changes: [FileChange], filter: String) -> [FileChange] {
        let rows = RowSet(ids)
        return passing(changes, filter).filter { rows.holds($0, in: side(of: $0)) }
    }

    private static func grouped(_ visible: [FileChange], _ groups: [(String, String)], flat: Bool, collapsed: Set<String>,
                                from: String, by group: (FileChange) -> String) -> [ChangeRow] {
        var rows: [ChangeRow] = []
        for (key, title) in groups {
            let list = visible.filter { group($0) == key }
            guard !list.isEmpty else { continue }
            let id = "g:" + key
            let expanded = !collapsed.contains(id)
            rows.append(ChangeRow(id: id, depth: 0, kind: .group(title: title, count: list.count), isExpanded: expanded))
            if expanded {
                rows += build(list, group: key, depth: 1, flat: flat, collapsed: collapsed, from: from)
            }
        }
        return rows
    }

    private static func build(_ changes: [FileChange], group: String, depth: Int, flat: Bool, collapsed: Set<String>,
                              from: String) -> [ChangeRow] {
        if flat {
            return changes
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { ChangeRow(id: ChangeRow.fileID($0), depth: depth, kind: .file($0)) }
        }
        var rows: [ChangeRow] = []
        let inside = from.isEmpty ? changes : changes.filter { OneFolder.holds(from, $0.path) }
        let elsewhere = from.isEmpty ? [] : changes.filter { !OneFolder.holds(from, $0.path) }
        for (top, files) in [(from, inside), ("", elsewhere)] {
            let root = Node()
            for change in files {
                var node = root
                node.total += 1
                let parts = path(change.path, from: top).split(separator: "/")
                for part in parts.dropLast() {
                    let key = String(part)
                    let child = node.children[key] ?? Node()
                    node.children[key] = child
                    child.total += 1
                    node = child
                }
                node.files.append(change)
            }
            emit(root, path: top, group: group, depth: depth, collapsed: collapsed, into: &rows)
        }
        return rows
    }

    private static func emit(_ node: Node, path: String, group: String, depth: Int, collapsed: Set<String>, into rows: inout [ChangeRow]) {
        let names = node.children.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for name in names {
            guard var child = node.children[name] else { continue }
            // Compact chains of single-child directories into one row ("app/src/main").
            var label = name
            var childPath = path.isEmpty ? name : path + "/" + name
            while child.files.isEmpty, child.children.count == 1, let (onlyName, only) = child.children.first {
                label += "/" + onlyName
                childPath += "/" + onlyName
                child = only
            }
            let id = "d:\(group):\(childPath)"
            let expanded = !collapsed.contains(id)
            rows.append(ChangeRow(id: id, depth: depth, kind: .directory(name: label, count: child.total), isExpanded: expanded))
            if expanded {
                emit(child, path: childPath, group: group, depth: depth + 1, collapsed: collapsed, into: &rows)
            }
        }
        for file in node.files.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            rows.append(ChangeRow(id: ChangeRow.fileID(file), depth: depth, kind: .file(file)))
        }
    }

    /// Files in display order, ignoring collapsed state. `from` as `rows` takes it.
    static func orderedFiles(from: String = "", changes: [FileChange], flat: Bool, filter: String, splitUnversioned: Bool) -> [FileChange] {
        rows(from: from, changes: changes, flat: flat, collapsed: [], filter: filter, splitUnversioned: splitUnversioned).compactMap(\.file)
    }

    /// Which group of the list a change is under: "staged" (#35), "unversioned" or "changes".
    static func group(of change: FileChange) -> String {
        if change.stage == .staged { return "staged" }
        return change.kind == .untracked ? "unversioned" : "changes"
    }

    /// The files a set of rows stands for: file rows themselves, and everything under folder and group rows.
    /// Returned in the order of `changes`, each file once.
    static func files(for ids: Set<String>, in changes: [FileChange]) -> [FileChange] {
        let rows = RowSet(ids)
        return changes.filter(rows.holds)
    }

    /// A set of rows, to ask of each file whether it is one of them or under one.
    struct RowSet {
        private var staged = Set<String>(), others = Set<String>()
        private var groups = Set<String>()
        private var folders: [(group: String, prefix: String)] = []

        init(_ ids: Set<String>) {
            for id in ids {
                if id.hasPrefix("f:") {
                    let path = ChangeRow.path(ofFileID: id)
                    if ChangeRow.isStaged(fileID: id) { staged.insert(path) } else { others.insert(path) }
                } else if id.hasPrefix("g:") {
                    groups.insert(String(id.dropFirst(2)))
                } else if let (group, folder) = ChangeTree.directory(ofID: id) {
                    folders.append((group, folder + "/"))
                }
            }
        }

        func holds(_ change: FileChange) -> Bool { holds(change, in: ChangeTree.group(of: change)) }

        /// `holds`, in a list that has the change under `group`.
        func holds(_ change: FileChange, in group: String) -> Bool {
            if (change.stage == .staged ? staged : others).contains(change.path) { return true }
            // "c" is the single, unsplit group of a commit's file list.
            if groups.contains(group) { return true }
            return folders.contains { ($0.group == group || $0.group == "c") && change.path.hasPrefix($0.prefix) }
        }
    }

    /// "d:<group>:<dir>" → (group, dir).
    static func directory(ofID id: String) -> (group: String, folder: String)? {
        let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "d" else { return nil }
        return (String(parts[1]), String(parts[2]))
    }

    /// Collapsed-row ids that hide `path`, so it can be revealed.
    static func ancestors(of path: String, in collapsed: Set<String>) -> [String] {
        collapsed.filter { id in
            if id.hasPrefix("g:") { return true }
            return directory(ofID: id).map { path.hasPrefix($0.folder + "/") } ?? false
        }
    }
}
