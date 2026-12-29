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

    /// The files a filter typed over a list keeps. It is looked for in the path as the list has it, from the folder `from` on.
    static func passing(_ changes: [FileChange], _ filter: FileFilter, from: String = "") -> [FileChange] {
        guard !filter.isEmpty else { return changes }
        let finder = filter.finder
        return changes.filter { finder.keeps(path($0.path, from: from)) }
    }

    /// - Parameters:
    ///   - from: the folder the tree starts at: the way there, the same for every file, is not drawn. What is elsewhere
    ///     follows by its whole path. "" for the repository's top.
    ///   - splitUnversioned: show untracked files under their own "Unversioned Files" header, as IntelliJ does.
    ///   - filesApart: the tests and the images come last, each under a header of their own (`FilesApart`). In the
    ///     staging-area mode each of its lists has them at its own end, as what a commit takes is what is under "Staged".
    /// How a list of changed files is laid out: a tree of folders, one row each, or under the repository's modules.
    enum Grouping: String, CaseIterable {
        case directory, flat, module

        var isFlat: Bool { self == .flat }
    }

    static func rows(from: String = "", changes: [FileChange], flat: Bool, collapsed: Set<String>, filter: FileFilter,
                     splitUnversioned: Bool, filesApart: Bool = false) -> [ChangeRow] {
        rows(from: from, changes: changes, grouping: flat ? .flat : .directory, collapsed: collapsed, filter: filter,
             splitUnversioned: splitUnversioned, filesApart: filesApart)
    }

    static func rows(from: String = "", changes: [FileChange], grouping: Grouping, collapsed: Set<String>, filter: FileFilter,
                     splitUnversioned: Bool, filesApart: Bool = false) -> [ChangeRow] {
        let flat = grouping.isFlat
        let visible = passing(changes, filter, from: from)

        // The staging-area mode (#35) lists what is staged first, then what is not.
        let staging = splitUnversioned && changes.contains { $0.stage != nil }
        var groups: [(String, String)] = staging
            ? [("staged", L("Staged", "已暂存")), ("changes", L("Unstaged", "未暂存")), ("unversioned", L("Unversioned Files", "未跟踪文件"))]
            : [("changes", L("Changes", "变更")), ("unversioned", L("Unversioned Files", "未跟踪文件"))]
        func files(_ files: [FileChange], _ key: String, depth: Int) -> [ChangeRow] {
            build(files, group: key, depth: depth, grouping: grouping, collapsed: collapsed, from: from)
        }
        /// The files of a list that stay in it, then those set apart.
        func divided(_ list: [FileChange], _ key: String, prefix: String, depth: Int) -> [ChangeRow] {
            let kinds = list.map(ApartKind.of)
            func those(_ kind: ApartKind?) -> [FileChange] { zip(list, kinds).filter { $0.1 == kind }.map(\.0) }
            return ApartKind.allCases.reduce(files(those(nil), key, depth: depth)) { rows, kind in
                let list = those(kind), key = prefix + kind.rawValue
                return rows + section(key, title(of: kind), list, depth: depth, collapsed: collapsed) { files(list, key, depth: depth + 1) }
            }
        }
        guard filesApart else {
            return splitUnversioned ? grouped(visible, groups, grouping: grouping, collapsed: collapsed, from: from, by: group(of:)) : files(visible, "c", depth: 0)
        }
        guard splitUnversioned else { return divided(visible, "c", prefix: "", depth: 0) }
        guard staging else {
            groups += ApartKind.allCases.map { ($0.rawValue, title(of: $0)) }
            return grouped(visible, groups, grouping: grouping, collapsed: collapsed, from: from) { group(of: $0, filesApart: true) }
        }
        return groups.flatMap { key, title in
            let list = visible.filter { group(of: $0) == key }
            return section(key, title, list, collapsed: collapsed) { divided(list, key, prefix: key + ".", depth: 1) }
        }
    }

    private static func title(of kind: ApartKind) -> String {
        switch kind {
        case .tests: L("Tests", "测试代码")
        case .images: L("Images", "图片资源")
        }
    }

    /// The headers of the files set apart, folded until they are opened: in the usual lists, and at the end of each of the
    /// staging-area mode's.
    static let apartHeaders = Set(ApartKind.allCases.flatMap { kind in ["", "staged.", "changes.", "unversioned."].map { "g:\($0)\(kind.rawValue)" } })

    /// What the header "g:<group>" is over, if it is one of `apartHeaders`.
    static func apartKind(ofGroup group: String) -> ApartKind? { ApartKind(rawValue: group.split(separator: ".").last.map(String.init) ?? "") }

    /// The rows of two folders compared (#146): what differs, then what only one of them has.
    static func sideRows(changes: [FileChange], flat: Bool, collapsed: Set<String>, filter: FileFilter) -> [ChangeRow] {
        let visible = passing(changes, filter)
        let groups = [("differ", L("Different", "内容不同")), ("left", L("Only on the Left", "只在左侧")), ("right", L("Only on the Right", "只在右侧"))]
        return grouped(visible, groups, grouping: flat ? .flat : .directory, collapsed: collapsed, from: "", by: side(of:))
    }

    private static func side(of change: FileChange) -> String {
        change.kind == .deleted ? "left" : change.kind == .added ? "right" : "differ"
    }

    /// `files(for:in:)`, of the rows of `sideRows`: what the filter leaves out is not under them.
    static func sideFiles(for ids: Set<String>, in changes: [FileChange], filter: FileFilter) -> [FileChange] {
        let rows = RowSet(ids)
        return passing(changes, filter).filter { rows.holds($0, in: side(of: $0)) }
    }

    /// The files under the repository's modules: the first folder of a path is the module, a file at the root sits under
    /// the repository itself. Inside a module they are one row each — what was done to a module, not where.
    private static func buildModules(_ changes: [FileChange], depth: Int, collapsed: Set<String>) -> [ChangeRow] {
        var order: [String] = []
        var files: [String: [FileChange]] = [:]
        for change in changes {
            let module = change.path.contains("/") ? String(change.path.prefix(while: { $0 != "/" })) : ""
            if files[module] == nil { order.append(module) }
            files[module, default: []].append(change)
        }
        var out: [ChangeRow] = []
        for module in order.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            let list = (files[module] ?? []).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            let id = "m:" + module, expanded = !collapsed.contains(id)
            let title = module.isEmpty ? L("Repository root", "仓库根目录") : module
            out.append(ChangeRow(id: id, depth: depth, kind: .group(title: title, count: list.count), isExpanded: expanded))
            if expanded {
                out += list.map { ChangeRow(id: ChangeRow.fileID($0), depth: depth + 1, kind: .file($0), isExpanded: true) }
            }
        }
        return out
    }

    /// The keys of every group a list would have, so a caller can close them all without laying it out.
    static func groupKeys(changes: [FileChange], grouping: Grouping) -> [String] {
        switch grouping {
        case .flat: return []
        case .module:
            return Array(Set(changes.map { "m:" + ($0.path.contains("/") ? String($0.path.prefix(while: { c in c != "/" })) : "") }))
        case .directory:
            var keys: Set<String> = []
            for change in changes {
                var path = ""
                let parts = change.path.split(separator: "/")
                for part in parts.dropLast() {
                    path = path.isEmpty ? String(part) : path + "/" + part
                    keys.insert(path)
                }
            }
            return Array(keys)
        }
    }

    private static func grouped(_ visible: [FileChange], _ groups: [(String, String)], grouping: Grouping, collapsed: Set<String>,
                                from: String, by group: (FileChange) -> String) -> [ChangeRow] {
        groups.flatMap { key, title in
            let list = visible.filter { group($0) == key }
            return section(key, title, list, collapsed: collapsed) {
                build(list, group: key, depth: 1, grouping: grouping, collapsed: collapsed, from: from)
            }
        }
    }

    /// The header of some files, with `rows` under it unless it is folded; nothing for no files.
    private static func section(_ key: String, _ title: String, _ files: [FileChange], depth: Int = 0, collapsed: Set<String>,
                                rows: () -> [ChangeRow]) -> [ChangeRow] {
        guard !files.isEmpty else { return [] }
        let id = "g:" + key, expanded = !collapsed.contains(id)
        let header = ChangeRow(id: id, depth: depth, kind: .group(title: title, count: files.count), isExpanded: expanded)
        return expanded ? [header] + rows() : [header]
    }

    private static func build(_ changes: [FileChange], group: String, depth: Int, grouping: Grouping, collapsed: Set<String>,
                              from: String) -> [ChangeRow] {
        if grouping == .module {
            return buildModules(changes, depth: depth, collapsed: collapsed)
        }
        let flat = grouping.isFlat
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
    static func orderedFiles(from: String = "", changes: [FileChange], flat: Bool, filter: FileFilter, splitUnversioned: Bool,
                             filesApart: Bool = false) -> [FileChange] {
        rows(from: from, changes: changes, flat: flat, collapsed: [], filter: filter, splitUnversioned: splitUnversioned, filesApart: filesApart)
            .compactMap(\.file)
    }

    /// Which group of the list a change is under: "staged" (#35), "unversioned" or "changes".
    static func group(of change: FileChange) -> String {
        if change.stage == .staged { return "staged" }
        return change.kind == .untracked ? "unversioned" : "changes"
    }

    /// `group(of:)`, in a list that may set files apart: "tests", or in the staging-area mode "staged.tests" and the like.
    static func group(of change: FileChange, filesApart: Bool) -> String {
        let group = group(of: change)
        guard filesApart, let kind = ApartKind.of(change) else { return group }
        return change.stage == nil ? kind.rawValue : "\(group).\(kind.rawValue)"
    }

    /// The files a set of rows stands for: file rows themselves, and everything under folder and group rows.
    /// Returned in the order of `changes`, each file once.
    static func files(for ids: Set<String>, in changes: [FileChange], filesApart: Bool = false) -> [FileChange] {
        let rows = RowSet(ids, filesApart: filesApart)
        return changes.filter(rows.holds)
    }

    /// A set of rows, to ask of each file whether it is one of them or under one.
    struct RowSet {
        private var staged = Set<String>(), others = Set<String>()
        private var groups = Set<String>()
        private var folders: [(group: String, prefix: String)] = []
        private let filesApart: Bool

        init(_ ids: Set<String>, filesApart: Bool = false) {
            self.filesApart = filesApart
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

        func holds(_ change: FileChange) -> Bool {
            // Files alone are asked for most, of every change each time a button is drawn: no need to know their groups then.
            if groups.isEmpty, folders.isEmpty { return isPicked(change) }
            return holds(change, in: ChangeTree.group(of: change, filesApart: filesApart))
        }

        private func isPicked(_ change: FileChange) -> Bool { (change.stage == .staged ? staged : others).contains(change.path) }

        /// `holds`, in a list that has the change under `group`.
        func holds(_ change: FileChange, in group: String) -> Bool {
            if isPicked(change) || groups.contains(group) { return true }
            let isApart = filesApart && ChangeTree.apartKind(ofGroup: group) != nil
            // The staging-area mode's lists hold what is set apart at their ends too.
            if isApart, let dot = group.lastIndex(of: "."), groups.contains(String(group[..<dot])) { return true }
            // "c" is the single, unsplit group of a commit's file list.
            return folders.contains { ($0.group == group || $0.group == "c" && !isApart) && change.path.hasPrefix($0.prefix) }
        }
    }

    /// "d:<group>:<dir>" → (group, dir).
    static func directory(ofID id: String) -> (group: String, folder: String)? {
        let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "d" else { return nil }
        return (String(parts[1]), String(parts[2]))
    }

    /// Collapsed-row ids that hide `path`, so it can be revealed. The header of a kind set apart hides that kind alone.
    static func ancestors(of path: String, in collapsed: Set<String>, kind: ApartKind? = nil) -> [String] {
        collapsed.filter { id in
            if id.hasPrefix("g:") { return apartKind(ofGroup: String(id.dropFirst(2))).map { $0 == kind } ?? true }
            return directory(ofID: id).map { path.hasPrefix($0.folder + "/") } ?? false
        }
    }
}
