import Foundation

/// Replaces one hunk of a file with what the base revision had there.
///
/// Works on the bytes of the two files rather than on decoded text, so the lines that are not
/// touched keep their encoding, line endings and trailing-newline state exactly.
enum HunkPatch {
    /// The byte range of every line, terminator included. Lines end at `\n`, as in `TextCodec.splitLines`.
    static func lineRanges(_ data: Data) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            ranges.reserveCapacity(bytes.count / 32 + 1)
            var start = 0
            for index in 0..<bytes.count where bytes[index] == 0x0A {
                ranges.append(start..<(index + 1))
                start = index + 1
            }
            if start < bytes.count { ranges.append(start..<bytes.count) }
        }
        return ranges
    }

    static func isUTF16(_ data: Data) -> Bool {
        data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
    }

    /// `new` with the lines of `hunk` put back the way they are in `old`; they end like the lines around them.
    /// Returns nil when the hunk does not fit the two files.
    static func revert(_ hunk: Hunk, old: Data, new: Data) -> Data? {
        guard !isUTF16(old), !isUTF16(new) else { return nil }
        let old = LineEndings.matching(old, to: new)
        let oldLines = lineRanges(old), newLines = lineRanges(new)
        guard hunk.leftStart >= 0, hunk.leftCount >= 0, hunk.rightStart >= 0, hunk.rightCount >= 0,
              hunk.leftStart + hunk.leftCount <= oldLines.count,
              hunk.rightStart + hunk.rightCount <= newLines.count else { return nil }

        func bytes(_ data: Data, _ lines: [Range<Int>], _ range: Range<Int>) -> Data {
            guard !range.isEmpty else { return Data() }
            let from = lines[range.lowerBound].lowerBound, to = lines[range.upperBound - 1].upperBound
            return data.subdata(in: (data.startIndex + from)..<(data.startIndex + to))
        }
        var head = bytes(new, newLines, 0..<hunk.rightStart)
        var middle = bytes(old, oldLines, hunk.leftStart..<(hunk.leftStart + hunk.leftCount))
        let tail = bytes(new, newLines, (hunk.rightStart + hunk.rightCount)..<newLines.count)

        // Only the last line of a file may lack its newline. A piece that is no longer last gets one,
        // in the style of the file it is joined to.
        let crlf = Data([0x0D, 0x0A])
        let usesCRLF = new.range(of: crlf) != nil || (!new.contains(0x0A) && old.range(of: crlf) != nil)
        let newline: [UInt8] = usesCRLF ? [0x0D, 0x0A] : [0x0A]
        if !head.isEmpty, head.last != 0x0A, !(middle.isEmpty && tail.isEmpty) { head.append(contentsOf: newline) }
        if !middle.isEmpty, middle.last != 0x0A, !tail.isEmpty { middle.append(contentsOf: newline) }
        return head + middle + tail
    }
}

/// The few things Dif does to a working tree: roll changes back, move new files to the Trash,
/// and take either back. Everything else about the repository is read-only.
enum WorkingTree {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Enough of a file's state to tell whether anything touched it since.
    struct Stamp: Equatable {
        var size: Int64
        var modified: Date
        /// On another computer (#13), where times are whole seconds: the CRC `cksum` gives for it.
        var checksum: String?
    }

    struct Entry {
        var path: String
        /// Where the earlier contents are kept; nil when there was no file.
        var backup: URL?
        /// `backup` is the file itself, moved to the Trash (or aside, on another computer): undoing moves it back.
        var moved = false
        /// What the operation left at `path`; nil when it left nothing.
        var after: Stamp?
    }

    /// What one operation changed, kept so that it can be undone.
    struct Record {
        var root: URL
        var entries: [Entry] = []
        /// Paths to stage again when undoing: those that were staged as new or renamed files.
        var restagePresent: [String] = []
        /// The old names of renames, staged as deleted again when undoing.
        var restageAbsent: [String] = []
        /// Where this record's copies live.
        var directory: URL?
        /// More of them, when one operation was made of two.
        var moreDirectories: [URL] = []
        /// What the index had before (#35): undoing gives it back, if the index still has what the operation left.
        var index: IndexSnapshot?
        /// Submodules put at another commit (#170).
        var submodules: [Submodule.Move] = []
        /// Folders the operation made (a move into a new folder, #81), deepest first: undoing removes those left empty.
        var createdFolders: [String] = []

        func discard() {
            WorkingTree.discardBackups([directory].compactMap { $0 } + moreDirectories)
        }
    }

    enum HunkResult {
        case reverted(Record)
        /// The file is no longer what the diff on screen was made from; nothing was changed.
        case stale
    }

    private static let backupRoot = DiffLoader.scratchDirectory.appendingPathComponent("undo")

    static func makeBackupDirectory() throws -> URL {
        let directory = backupRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Does not follow symbolic links: a link is a file in its own right here.
    static func stamp(_ url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return Stamp(size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                     modified: attributes[.modificationDate] as? Date ?? .distantPast)
    }

    /// Runs `git <arguments> -- <paths>` in as many batches as the command line needs. Paths are taken literally:
    /// a file called `*.kt` names itself, not every Kotlin file.
    /// - Parameter environment: added to git's own (`GIT_INDEX_FILE`, for an index of DiffCode's own).
    static func git(_ arguments: [String], paths: [String], in root: URL, environment: [String: String] = [:]) async throws {
        var batch: [String] = []
        var bytes = 0
        func flush() async throws {
            guard !batch.isEmpty else { return }
            _ = try await Git.run(["--literal-pathspecs"] + arguments + ["--"] + batch, in: root, environment: environment)
            batch = []
            bytes = 0
        }
        for path in paths {
            batch.append(path)
            bytes += path.utf8.count + 1
            if bytes > 60_000 { try await flush() }
        }
        try await flush()
    }

    /// Which of `paths` git still has, in the index or in the working tree. A deletion or a rename git has staged
    /// itself (the other side's, in a merge) leaves its path in neither, and naming that path to `git add` fails with
    /// "pathspec did not match" (#48). Asked just before acting, as the list on screen may be a moment old.
    static func presentPaths(_ paths: [String], in root: URL) async throws -> Set<String> {
        // What git lists, and every folder above it (an untracked folder can stand for what is in it).
        var listed = Set<String>()
        var batch: [String] = []
        var bytes = 0
        func flush() async throws {
            guard !batch.isEmpty else { return }
            let data = try await Git.run(["--literal-pathspecs", "ls-files", "-z", "--cached", "--others", "--"] + batch, in: root)
            for raw in data.split(separator: 0, omittingEmptySubsequences: true) {
                var name = String(decoding: raw, as: UTF8.self)
                listed.insert(name)
                while let slash = name.lastIndex(of: "/") {
                    name = String(name[..<slash])
                    listed.insert(name)
                }
            }
            batch = []
            bytes = 0
        }
        for path in paths {
            batch.append(path)
            bytes += path.utf8.count + 1
            if bytes > 60_000 { try await flush() }
        }
        try await flush()
        return Set(paths.filter { path in
            var trimmed = Substring(path)
            while trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
            return listed.contains(String(trimmed))
        })
    }

    /// Which of `paths` HEAD has. Asked just before acting, because the list on screen may be a moment old
    /// and "added" or "untracked" is only safe to act on while it is still true.
    private static func pathsInHead(_ paths: [String], in root: URL) async -> Set<String> {
        var found = Set<String>()
        var batch: [String] = []
        var bytes = 0
        func flush() async {
            guard !batch.isEmpty else { return }
            // Fails in a repository with no commits yet, where HEAD has nothing.
            if let data = try? await Git.run(["--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", "HEAD", "--"] + batch, in: root) {
                for name in data.split(separator: 0, omittingEmptySubsequences: true) {
                    found.insert(String(decoding: name, as: UTF8.self))
                }
            }
            batch = []
            bytes = 0
        }
        for path in paths {
            batch.append(path)
            bytes += path.utf8.count + 1
            if bytes > 60_000 { await flush() }
        }
        await flush()
        return found
    }

    // MARK: Rollback

    /// Puts `changes` back to what HEAD has. Files HEAD does not have (added, never committed) are taken
    /// out of the index and left on disk, as Android Studio does; untracked files are not touched. A submodule goes back
    /// to the commit HEAD has for it (#170), unless something in it is changed and not committed.
    ///
    /// Throws when nothing could be done. If git fails part of the way, what was done is returned
    /// together with the error, so that it can still be undone.
    static func rollback(_ changes: [FileChange], in root: URL) async throws -> (record: Record, failure: Error?) {
        let targets = changes.filter(canRollBack)
        guard !targets.isEmpty else {
            throw Failure(message: L("Nothing here can be rolled back.", "这里没有可以回滚的内容。"))
        }
        let inHead = await pathsInHead(targets.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) }, in: root)

        var restore: [String] = []   // brought back from HEAD, in the index and on disk
        var unstage: [String] = []   // taken out of the index, left on disk
        var remove: [String] = []    // files that go away: the new name of a rename
        var submodules: [String] = [] // back at HEAD's commit, in the index and on disk
        var record = Record(root: root)
        var failure: Error?
        for change in targets {
            if change.isSubmodule, inHead.contains(change.path) {
                if let obstacle = await Submodule.outlook(for: change, in: root).obstacle {
                    failure = failure ?? Failure(message: obstacle.message(change.name))
                } else {
                    submodules.append(change.path)
                }
            } else if let old = change.oldPath, change.kind == .renamed, inHead.contains(old) {
                restore.append(old)
                record.restageAbsent.append(old)
                if inHead.contains(change.path) {
                    restore.append(change.path)
                } else {
                    unstage.append(change.path)
                    remove.append(change.path)
                    record.restagePresent.append(change.path)
                }
            } else if inHead.contains(change.path) {
                restore.append(change.path)
            } else {
                unstage.append(change.path)
                record.restagePresent.append(change.path)
            }
        }

        if let failure, restore.isEmpty, unstage.isEmpty, submodules.isEmpty { throw failure }

        // Keep a copy of everything about to be overwritten or removed.
        let saved = restore + remove
        if !saved.isEmpty {
            let directory = try await makeBackupDirectory(for: root)
            record.directory = directory
            do {
                for (path, backup) in zip(saved, try await backUp(saved, in: root, to: directory)) {
                    record.entries.append(Entry(path: path, backup: backup))
                }
            } catch {
                record.discard()
                throw error
            }
        }

        do {
            // Of a submodule, git sets only the index right here; not what is checked out in it, whatever the user set.
            try await git(["-c", "submodule.recurse=false", "checkout", "HEAD"], paths: restore + submodules, in: root)
            try await git(["rm", "--cached", "-f", "-q", "--ignore-unmatch"], paths: unstage, in: root)
            try await removeFiles(remove, in: root)
            failure = await follow(submodules, into: &record) ?? failure
        } catch {
            failure = error
        }
        for (index, after) in await stamps(record.entries.map(\.path), in: root).enumerated() {
            record.entries[index].after = after
        }
        return (record, failure)
    }

    /// Whether a change can go back at all: what git tracks. A submodule (#170) goes back to another commit where it is;
    /// one whose folder was deleted or moved does not.
    static func canRollBack(_ change: FileChange) -> Bool {
        change.isSubmodule ? change.kind == .modified || change.kind == .added || change.kind == .conflicted : change.kind != .untracked
    }

    /// Checks out in each of `submodules` the commit the index has for it. Returns the first failure.
    static func follow(_ submodules: [String], into record: inout Record) async -> Error? {
        var failure: Error?
        for path in submodules {
            let (move, failed) = await Submodule.follow(path, in: record.root)
            if let move { record.submodules.append(move) }
            failure = failure ?? failed
        }
        return failure
    }

    // MARK: One hunk

    /// Puts one hunk of a working-tree file back to the base revision's lines.
    ///
    /// `expectedLeft` and `expectedRight` are the two sides of the diff as shown. If either file reads
    /// differently now, nothing is written and `.stale` is returned, so a click never lands on lines
    /// other than the ones that were on screen.
    static func revertHunk(request: DiffRequest, hunk: Hunk, expectedLeft: [String], expectedRight: [String]) async throws -> HunkResult {
        guard case .worktree(let base) = request.source else {
            throw Failure(message: L("Only local changes can be rolled back.", "只有本地变更可以回滚。"))
        }
        let root = request.root
        let url = root.appendingPathComponent(request.path)
        guard let new = await HostFiles.readRegular(url),
              let old = await Git.blob(rev: base, path: request.oldPath ?? request.path, in: root) else { return .stale }
        if HunkPatch.isUTF16(old) || HunkPatch.isUTF16(new) {
            throw Failure(message: L("UTF-16 files can only be rolled back as a whole.", "UTF-16 文件只能整个回滚。"))
        }
        guard TextCodec.splitLines(TextCodec.decode(old)) == expectedLeft,
              TextCodec.splitLines(TextCodec.decode(new)) == expectedRight,
              HunkPatch.lineRanges(old).count == expectedLeft.count,
              HunkPatch.lineRanges(new).count == expectedRight.count,
              let result = HunkPatch.revert(hunk, old: old, new: new), result != new else { return .stale }

        let directory = try await makeBackupDirectory(for: root)
        var record = Record(root: root, directory: directory)
        do {
            let copy = try await backUp([request.path], in: root, to: directory)[0]
            record.entries = [Entry(path: request.path, backup: copy)]
        } catch {
            record.discard()
            throw error
        }

        // Written in place: the file keeps its permissions, and whatever is watching it sees an edit, not a replacement.
        // Only over the bytes the change was worked out from.
        switch await HostFiles.write(result, to: url, expecting: .checksum(TextCodec.posixChecksum(new))) {
        case .written:
            break
        case .changed, .gone:
            record.discard()
            return .stale
        case .failed(let message):
            record.discard()
            throw Failure(message: message)
        }

        // With the last hunk gone the file is HEAD's again; drop anything still staged for it, so it leaves the list.
        if result == old, request.oldPath == nil, base == "HEAD" {
            try? await git(["checkout", "HEAD"], paths: [request.path], in: root)
        }
        record.entries[0].after = await stamps([request.path], in: root)[0]
        return .reverted(record)
    }

    // MARK: Delete

    /// Moves new files (untracked, or added and never committed) to the Trash; on another computer (#13), which has
    /// none, into a folder of copies, where they stay until the operation can no longer be undone.
    /// Returns what was moved and the paths that could not be.
    static func trash(_ changes: [FileChange], in root: URL) async throws -> (record: Record, failed: [String]) {
        let candidates = changes.filter { $0.kind == .untracked || $0.kind == .added }
        // A file that has been committed in the meantime is no longer a new file; it stays.
        let inHead = await pathsInHead(candidates.map(\.path), in: root)
        let targets = candidates.filter { !inHead.contains($0.path) }
        var failed = candidates.filter { inHead.contains($0.path) }.map(\.path)
        var record = Record(root: root)
        let staged = targets.filter { $0.kind == .added }.map(\.path)
        try await git(["rm", "--cached", "-f", "-q", "--ignore-unmatch"], paths: staged, in: root)
        record.restagePresent = staged
        failed += try await moveToTrash(targets.map(\.path), record: &record)
        return (record, failed)
    }

    /// Moves files and folders of the file tree to the Trash (on another computer: aside, while it can be undone),
    /// whatever git makes of them (#81). What git tracks then shows as deleted. Files staged as new and never
    /// committed are taken out of the index first, so that it does not keep what is gone; undoing stages them again.
    static func trashPaths(_ paths: [String], in root: URL) async throws -> (record: Record, failed: [String]) {
        var record = Record(root: root)
        let data = try await Git.run(["--literal-pathspecs", "diff", "--cached", "--name-only", "-z", "--no-renames",
                                      "--diff-filter=A", "--"] + paths, in: root)
        let staged = data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        try await git(["rm", "--cached", "-f", "-q", "--ignore-unmatch"], paths: staged, in: root)
        record.restagePresent = staged
        let failed = try await moveToTrash(paths, record: &record)
        return (record, failed)
    }

    /// Moves `paths` to the Trash (aside, on another computer), adding an entry to `record` for each that went.
    /// Returns the paths that could not be moved.
    private static func moveToTrash(_ paths: [String], record: inout Record) async throws -> [String] {
        let root = record.root
        if root.isSSH {
            let directory = try await makeBackupDirectory(for: root)
            record.directory = directory
            let (moved, notMoved) = try await moveAway(paths, in: root, to: directory)
            for (path, place) in zip(paths, moved) {
                if let place { record.entries.append(Entry(path: path, backup: place, moved: true)) }
            }
            return notMoved
        }
        var failed: [String] = []
        for path in paths {
            let url = root.appendingPathComponent(path)
            guard stamp(url) != nil else { continue }
            do {
                var resulting: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
                record.entries.append(Entry(path: path, backup: resulting as URL?, moved: true))
            } catch {
                failed.append(path)
            }
        }
        return failed
    }

    // MARK: Ignoring

    /// Where `git` keeps this clone's own ignore list, `.git/info/exclude` (in the main repository's folder for a
    /// linked work tree).
    static func excludeFile(in root: URL) async throws -> URL {
        let output = try await Git.run(["rev-parse", "--git-path", "info/exclude"], in: root)
        let path = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Relative to the work tree, or absolute from a linked one.
        if let target = root.sshTarget {
            return SSH.isAbsolutePath(path) ? .ssh(target, path: path) : root.appendingPathComponent(path).standardized
        }
        return (path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)).standardizedFileURL
    }

    /// Adds `patterns` to the ignore file at `url` (of the repository at `root`), made if missing, keeping a copy of
    /// what it held so that undoing gives it back. nil when it already has all of them. Written in place, so a linked
    /// file stays linked.
    static func addIgnorePatterns(_ patterns: [String], to url: URL, in root: URL) async throws -> Record? {
        if url.isSSH { return try await addIgnorePatternsThere(patterns, to: url, in: root) }
        let fm = FileManager.default
        let old = fm.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        guard let new = GitIgnore.appending(patterns, to: old ?? Data()) else { return nil }
        let directory = try makeBackupDirectory()
        var backup: URL?
        if let old {
            let copy = directory.appendingPathComponent(url.lastPathComponent)
            try old.write(to: copy)
            backup = copy
        }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try new.write(to: url)
        let parent = url.deletingLastPathComponent()
        return Record(root: parent, entries: [Entry(path: url.lastPathComponent, backup: backup, after: stamp(url))], directory: directory)
    }

    /// `addIgnorePatterns` on another computer (#13): written only over what was read, the copy kept there.
    private static func addIgnorePatternsThere(_ patterns: [String], to url: URL, in root: URL) async throws -> Record? {
        let parent = url.deletingLastPathComponent(), name = url.lastPathComponent
        let old = await HostFiles.read(url)
        guard let new = GitIgnore.appending(patterns, to: old ?? Data()) else { return nil }
        let directory = try await makeBackupDirectory(for: root)
        var record = Record(root: parent, directory: directory)
        do {
            let backup = old == nil ? nil : try await backUp([name], in: parent, to: directory, followingLinks: true)[0]
            switch await HostFiles.write(new, to: url, expecting: old.map { .checksum(TextCodec.posixChecksum($0)) } ?? .absent) {
            case .written:
                break
            case .changed, .gone:
                throw Failure(message: L("\(name) changed meanwhile. Try again.", "\(name) 刚刚被改过，请再试一次。"))
            case .failed(let message):
                throw Failure(message: message)
            }
            record.entries = [Entry(path: name, backup: backup, after: await stamps([name], in: parent)[0])]
        } catch {
            record.discard()
            throw error
        }
        return record
    }

    // MARK: Undo

    /// Takes an operation back. A file that has changed since the operation is left as it is and counted as skipped.
    /// Returns the new stamp of every restored path (nil where the file is gone again).
    static func undo(_ record: Record) async -> (restored: [String: Stamp?], skipped: Int) {
        let fm = FileManager.default
        var restored: [String: Stamp?] = [:]
        var skipped = 0
        if record.root.isSSH { (restored, skipped) = await undoThere(record) }
        for entry in record.entries where !record.root.isSSH {
            let url = record.root.appendingPathComponent(entry.path)
            guard stamp(url) == entry.after else {
                skipped += 1
                continue
            }
            if entry.moved, entry.backup.flatMap(stamp) == nil {
                skipped += 1
                continue
            }
            // What the operation left steps aside, and returns when the earlier file cannot be brought back.
            let aside = url.deletingLastPathComponent().appendingPathComponent(".diffcode-" + UUID().uuidString)
            do {
                if entry.after != nil { try fm.moveItem(at: url, to: aside) }
                do {
                    try putBack(entry, at: url)
                } catch {
                    if entry.after != nil {
                        try? fm.removeItem(at: url)
                        try? fm.moveItem(at: aside, to: url)
                    }
                    throw error
                }
                if entry.after != nil { try? fm.removeItem(at: aside) }
                restored[entry.path] = .some(stamp(url))
            } catch {
                skipped += 1
            }
        }
        for move in record.submodules {
            if await Submodule.undo(move, in: record.root) { restored[move.path] = .some(nil) } else { skipped += 1 }
        }
        await removeEmptyFolders(record.createdFolders, in: record.root)
        if let index = record.index {
            // The index as it was, where nothing has changed it since.
            let now = (try? await indexEntries(Array(index.after.keys), in: record.root)) ?? [:]
            let untouched = index.before.filter { path, _ in now[path] == index.after[path] }
            skipped += index.before.count - untouched.count
            if (try? await setIndexEntries(untouched, in: record.root)) != nil {
                let paths = untouched.keys.filter { restored[$0] == nil }
                for (path, now) in zip(paths, await stamps(paths, in: record.root)) { restored[path] = .some(now) }
            }
            return (restored, skipped)
        }
        let present = zip(record.restagePresent, await stamps(record.restagePresent, in: record.root)).filter { $0.1 != nil }.map(\.0)
        let absent = zip(record.restageAbsent, await stamps(record.restageAbsent, in: record.root)).filter { $0.1 == nil }.map(\.0)
        try? await git(["add", "-A"], paths: present + absent, in: record.root)
        return (restored, skipped)
    }

    /// Puts back what `entry` kept at `url`, where nothing is.
    private static func putBack(_ entry: Entry, at url: URL) throws {
        guard let backup = entry.backup else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !entry.moved else { return try fm.moveItem(at: backup, to: url) }
        try fm.copyItem(at: backup, to: url)
        // A copy keeps the old modification time; build tools need to see that the file changed.
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }
}
