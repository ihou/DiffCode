import Foundation

/// One visible row of the project file tree.
struct TreeRow: Identifiable, Equatable {
    var id: String
    var path: String
    /// A file's name, or a directory's label. Chains of single-child directories share one row ("app/src/main").
    var name: String
    var depth: Int
    var isDirectory: Bool
    var isExpanded = false
    /// The file's local change, if it has one.
    var change: FileChange?
    /// Changed files somewhere below this directory.
    var changedBelow = 0
    /// Characters the filter matched, as byte offsets into `path`.
    var positions: [Int] = []
    /// Left out by `.gitignore` (shown only with Show Ignored Files on).
    var isIgnored = false
    /// Size, write time and last commit, shown beside the name while File Details is on.
    var detail: TreeFileDetail?

    static func fileID(_ path: String) -> String { "f:" + path }
    static func directoryID(_ path: String) -> String { "d:" + path }

    /// The path of the row this one hangs under ("" at the top level).
    var parentPath: String {
        path.count > name.count ? String(path.dropLast(name.count + 1)) : ""
    }
}

/// A repository's files arranged as a tree. Built once per file listing, off the main thread;
/// directories are sorted lazily, the first time they are shown.
///
/// With ignored files shown (#24, #34), the ignored ones follow the others in `paths`, and a folder ignored as a whole
/// is one directory whose contents are read from disk the first time it is opened: `node_modules` lists nothing
/// until then.
final class FileTreeIndex: @unchecked Sendable {
    final class Directory {
        let name: String
        let path: String
        fileprivate(set) var directories: [Directory] = []
        /// Indices into the index's `paths`.
        fileprivate(set) var files: [Int32] = []
        fileprivate var isSorted = false
        /// Ignored as a whole (and so is everything in it).
        fileprivate(set) var isIgnored = false
        /// An ignored folder whose contents have not been read yet.
        fileprivate var needsListing = false

        fileprivate init(name: String, path: String) {
            self.name = name
            self.path = path
        }
    }

    /// Tracked and untracked files, then the ignored ones (more of them as ignored folders are opened).
    private(set) var paths: [String]
    let root = Directory(name: "", path: "")
    private var byPath: [String: Directory] = [:]
    /// Where the ignored files start in `paths`.
    let ignoredFrom: Int
    /// The ignored entries the index was built from, to tell when they change.
    let ignoredListing: [String]
    private(set) var ignoredFiles: Set<String> = []
    /// The repository's folder, where ignored folders are read from.
    private let rootURL: URL?
    /// Ignored folders read from disk so far.
    private var listedFolders: [Directory] = []

    /// - Parameters:
    ///   - paths: tracked and untracked files, as `git ls-files` lists them.
    ///   - ignored: ignored files, and folders ignored as a whole with a trailing slash (`Git.listIgnored`).
    ///   - folder: the repository's folder, where ignored folders are read from when opened.
    init(paths: [String], ignored: [String] = [], folder: URL? = nil) {
        self.paths = paths
        ignoredFrom = paths.count
        ignoredListing = ignored
        rootURL = folder
        byPath[""] = root
        // `git ls-files` lists a directory's files together, so remembering the last directory skips most lookups.
        var lastPath = ""
        var last = root
        func add(_ path: String, at index: Int) {
            let directoryPath = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
            if directoryPath != lastPath {
                last = ensure(directoryPath)
                lastPath = directoryPath
            }
            last.files.append(Int32(index))
        }
        for (index, path) in paths.enumerated() { add(path, at: index) }
        for entry in ignored {
            if entry.hasSuffix("/") {
                let folder = ensure(String(entry.dropLast()))
                folder.isIgnored = true
                folder.needsListing = true
            } else {
                add(entry, at: self.paths.count)
                self.paths.append(entry)
                ignoredFiles.insert(entry)
            }
        }
    }

    /// Whether the index was built from these listings.
    func isBuilt(from paths: [String], ignored: [String]) -> Bool {
        ignored == ignoredListing && self.paths.prefix(ignoredFrom).elementsEqual(paths)
    }

    /// The tracked and untracked files, without the ignored ones.
    var listedPaths: ArraySlice<String> { paths.prefix(ignoredFrom) }

    func isIgnored(file index: Int32) -> Bool { Int(index) >= ignoredFrom }

    /// Whether git ignores this path — itself, or because a folder above it is ignored (git names the folder, not the
    /// files inside it: `target/` is ignored, not each `.class` below).
    func isIgnoredPath(_ path: String) -> Bool {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        if ignoredFiles.contains(trimmed) || ignoredFiles.contains(trimmed + "/") { return true }
        var candidate = trimmed
        while let slash = candidate.lastIndex(of: "/") {
            candidate = String(candidate[..<slash])
            if ignoredFiles.contains(candidate) || ignoredFiles.contains(candidate + "/") { return true }
        }
        return false
    }

    private func ensure(_ path: String) -> Directory {
        if let existing = byPath[path] { return existing }
        let parent: Directory
        let name: String
        if let slash = path.lastIndex(of: "/") {
            parent = ensure(String(path[..<slash]))
            name = String(path[path.index(after: slash)...])
        } else {
            parent = root
            name = path
        }
        let directory = Directory(name: name, path: path)
        parent.directories.append(directory)
        byPath[path] = directory
        return directory
    }

    func directory(at path: String) -> Directory? { byPath[path] }

    private func contents(of directory: Directory) -> [String] {
        guard let rootURL else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: rootURL.appendingPathComponent(directory.path).path)) ?? []
        return names.filter { $0 != ".git" }
    }

    /// Whether an ignored folder read from disk holds something else now: a file made or deleted in `build/` changes
    /// nothing git lists. Main thread only.
    func listedFoldersChanged() -> Bool {
        listedFolders.contains { directory in
            var known = Set(directory.directories.map(\.name))
            for file in directory.files { known.insert(String(Self.name(of: paths[Int(file)]))) }
            return Set(contents(of: directory)) != known
        }
    }

    /// Reads an ignored folder's contents from disk, the first time it is opened. Main thread only.
    fileprivate func listIfNeeded(_ directory: Directory) {
        guard directory.needsListing, let rootURL else { return }
        directory.needsListing = false
        listedFolders.append(directory)
        let folder = rootURL.appendingPathComponent(directory.path)
        for name in contents(of: directory) {
            let path = directory.path + "/" + name
            var isFolder: ObjCBool = false
            // A link to a folder opens like one; a broken link is a file that does not open.
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path, isDirectory: &isFolder), isFolder.boolValue {
                let sub = Directory(name: name, path: path)
                sub.isIgnored = true
                sub.needsListing = true
                directory.directories.append(sub)
                byPath[path] = sub
            } else {
                directory.files.append(Int32(paths.count))
                paths.append(path)
                ignoredFiles.insert(path)
            }
        }
        directory.isSorted = false
    }

    static func name(of path: String) -> Substring {
        path.lastIndex(of: "/").map { path[path.index(after: $0)...] } ?? path[...]
    }

    /// Directories first, then files, each in Finder-like order. Main thread only.
    fileprivate func sort(_ directory: Directory) {
        guard !directory.isSorted else { return }
        directory.isSorted = true
        directory.directories.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if directory.files.count > 1 {
            let keyed = directory.files.map { (index: $0, name: String(Self.name(of: paths[Int($0)]))) }
            directory.files = keyed.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.index)
        }
    }
}

/// Flattens the file tree into the rows that are currently visible.
enum FileTree {
    /// - Parameters:
    ///   - from: only what is in this folder, "" for the repository's top: nothing when there is no such folder.
    ///   - expanded: paths of the directories that are open.
    static func rows(from: String = "", index: FileTreeIndex, expanded: Set<String>, changes: [FileChange]) -> [TreeRow] {
        guard let top = index.directory(at: from) else { return [] }
        var byPath: [String: FileChange] = [:]
        var below: [String: Int] = [:]
        for change in changes {
            byPath[change.path] = change
            var path = change.path[...]
            while let slash = path.lastIndex(of: "/") {
                path = path[..<slash]
                below[String(path), default: 0] += 1
            }
        }
        var rows: [TreeRow] = []
        emit(top, depth: 0, index: index, expanded: expanded, changes: byPath, below: below, into: &rows)
        return rows
    }

    private static func emit(_ directory: FileTreeIndex.Directory, depth: Int, index: FileTreeIndex, expanded: Set<String>,
                             changes: [String: FileChange], below: [String: Int], into rows: inout [TreeRow]) {
        index.listIfNeeded(directory)
        index.sort(directory)
        for child in directory.directories {
            // Fold "a" → "b" → "c" into one row when the middle directories hold nothing else. Never through an ignored
            // folder: what it holds is only known once it is opened, and the row must not change under the click.
            var node = child
            var label = child.name
            while !node.isIgnored, node.files.isEmpty, node.directories.count == 1, let only = node.directories.first {
                label += "/" + only.name
                node = only
            }
            let open = expanded.contains(node.path)
            rows.append(TreeRow(id: TreeRow.directoryID(node.path), path: node.path, name: label, depth: depth, isDirectory: true,
                                isExpanded: open, changedBelow: below[node.path] ?? 0, isIgnored: node.isIgnored))
            if open {
                emit(node, depth: depth + 1, index: index, expanded: expanded, changes: changes, below: below, into: &rows)
            }
        }
        for file in directory.files {
            let path = index.paths[Int(file)]
            rows.append(TreeRow(id: TreeRow.fileID(path), path: path, name: String(FileTreeIndex.name(of: path)), depth: depth,
                                isDirectory: false, change: changes[path], isIgnored: index.isIgnored(file: file)))
        }
    }

    /// The flat list shown while a filter is typed: best fuzzy matches first.
    static func rows(matches: [Fuzzy.Ranked], changes: [FileChange], ignored: Set<String> = []) -> [TreeRow] {
        let byPath = Dictionary(changes.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        return matches.map { match in
            TreeRow(id: TreeRow.fileID(match.path), path: match.path, name: String(FileTreeIndex.name(of: match.path)), depth: 0,
                    isDirectory: false, change: byPath[match.path], positions: match.positions,
                    isIgnored: ignored.contains(match.path))
        }
    }

    /// Every directory that must be open for `path` to be visible: "a", "a/b" for "a/b/File.kt".
    static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        var rest = path[...]
        while let slash = rest.lastIndex(of: "/") {
            rest = rest[..<slash]
            result.append(String(rest))
        }
        return result.reversed()
    }

    /// The directory rows above `index` that enclose it, outermost first.
    static func enclosing(_ rows: [TreeRow], at index: Int) -> [TreeRow] {
        guard index >= 0, index < rows.count else { return [] }
        var chain: [TreeRow] = []
        var depth = rows[index].depth
        var cursor = index - 1
        while depth > 0, cursor >= 0 {
            if rows[cursor].depth < depth {
                chain.append(rows[cursor])
                depth = rows[cursor].depth
            }
            cursor -= 1
        }
        return chain.reversed()
    }
}
