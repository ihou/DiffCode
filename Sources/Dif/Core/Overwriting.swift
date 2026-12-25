import Foundation

/// Files of one side of a comparison copied over those of the other (#201): whole files, onto this Mac's disks. What was
/// there goes to the Trash, and all of it can be undone.
enum Overwriting {
    /// A file to copy.
    struct Item: Equatable, Sendable {
        /// On this Mac, or on a server.
        var from: URL
        /// Where to, from the folder that is changed on.
        var path: String
        /// There was a file at `path` when the two sides were compared. Where there was none, one found by now is left alone.
        var replaces: Bool
    }

    struct Outcome {
        /// To undo it.
        var record: WorkingTree.Record
        var replaced = 0
        var added = 0
        /// The files that were not copied: what was there still is.
        var refused: [Refused] = []
    }

    struct Refused: Equatable {
        var path: String
        var reason: String
        /// The file there could not be moved to the Trash, as on a volume that has none. It is only replaced once that was
        /// agreed to.
        var hasNoTrash = false
    }

    private struct NoTrash: Error { let reason: String }

    /// The file that was replaced: where it is, and whether that is the Trash.
    private struct Old {
        var place: URL
        var isInTrash: Bool
    }

    /// Moves a file to the Trash and tells where it is there. Tests put a volume without one in its place.
    @TaskLocal static var trash: @Sendable (URL) throws -> URL = { url in
        var place: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &place)
        guard let place = place as URL? else { throw CocoaError(.fileNoSuchFile) }
        return place
    }

    /// Copies `items` into `folder`, one after another until the task is cancelled.
    /// - Parameters:
    ///   - withoutTrash: a file that cannot go to the Trash is replaced too, and kept only for undoing.
    ///   - moved: told how many have been seen to.
    static func overwrite(_ items: [Item], in folder: URL, withoutTrash: Bool = false, moved: @Sendable (Int) -> Void = { _ in }) async throws -> Outcome {
        let directory = try WorkingTree.makeBackupDirectory()
        var out = Outcome(record: WorkingTree.Record(root: folder))
        for (number, item) in items.enumerated() where !Task.isCancelled {
            do {
                let spare = directory.appendingPathComponent(String(number))
                let old = try await copy(item, into: folder, withoutTrash: withoutTrash, spare: spare, made: &out.record.createdFolders)
                if old == nil { out.added += 1 } else { out.replaced += 1 }
                out.record.entries.append(.init(path: item.path, backup: old?.place, moved: old?.isInTrash ?? false,
                                                after: WorkingTree.stamp(folder.appendingPathComponent(item.path))))
            } catch let error as NoTrash {
                out.refused.append(Refused(path: item.path, reason: error.reason, hasNoTrash: true))
            } catch {
                out.refused.append(Refused(path: item.path, reason: error.localizedDescription))
            }
            moved(number + 1)
        }
        await WorkingTree.removeEmptyFolders(out.record.createdFolders, in: folder)
        out.record.createdFolders.removeAll { WorkingTree.stamp(folder.appendingPathComponent($0)) == nil }
        out.record.directory = directory
        return out
    }

    /// Copies one file, and returns the one it replaced. After an error what was there still is.
    private static func copy(_ item: Item, into folder: URL, withoutTrash: Bool, spare: URL, made: inout [String]) async throws -> Old? {
        let fm = FileManager.default
        let to = folder.appendingPathComponent(item.path)
        _ = try isReplaced(item, at: to)
        try makeFolders(for: item.path, in: folder, made: &made)
        // Beside its place first, so that nothing is touched before all of it is there.
        let new = to.deletingLastPathComponent().appendingPathComponent(".diffcode-" + UUID().uuidString)
        do {
            try await copyWhole(item.from, to: new)
            // Copying can take minutes.
            guard try isReplaced(item, at: to) else {
                try fm.moveItem(at: new, to: to)
                return nil
            }
            let old: Old
            do { old = Old(place: try trash(to), isInTrash: true) } catch {
                guard withoutTrash else { throw NoTrash(reason: error.localizedDescription) }
                try fm.copyItem(at: to, to: spare)
                guard rename(new.path, to.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return Old(place: spare, isInTrash: false)
            }
            do { try fm.moveItem(at: new, to: to) } catch {
                try? fm.moveItem(at: old.place, to: to)
                throw error
            }
            return old
        } catch {
            try? fm.removeItem(at: new)
            throw error
        }
    }

    /// Whether a file is at `url` and may be replaced; an error for anything else that is in the way.
    private static func isReplaced(_ item: Item, at url: URL) throws -> Bool {
        guard let type = type(of: url) else { return false }
        guard type != .typeDirectory else {
            throw WorkingTree.Failure(message: L("There is a folder of that name.", "那里有一个同名的文件夹。"))
        }
        guard item.replaces else {
            throw WorkingTree.Failure(message: L("There is a file of that name by now, or one that differs from it in upper and lower case only.",
                                                 "那里现在已经有同名的文件，或者只有大小写不同的文件。"))
        }
        if item.from.isFileURL, let from = identity(item.from), from.isEqual(identity(url)) {
            throw WorkingTree.Failure(message: L("Both sides are the same file.", "两侧是同一个文件。"))
        }
        return true
    }

    /// What is at `url` itself, not where a link there leads.
    private static func type(of url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    /// The file `url` leads to, however it is written.
    private static func identity(_ url: URL) -> (NSCopying & NSSecureCoding & NSObjectProtocol)? {
        (try? whereItLeads(url).resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier
    }

    /// The file a link at `url` leads to; `url` itself when it is no link, or leads nowhere.
    static func whereItLeads(_ url: URL) -> URL {
        guard url.isFileURL, type(of: url) == .typeSymbolicLink else { return url }
        let file = url.resolvingSymlinksInPath()
        return type(of: file) == nil ? url : file
    }

    /// Makes the folders `path` goes into, noting them in `made`, deepest first. Not through a link, which may lead
    /// anywhere, though the other side has a folder there.
    private static func makeFolders(for path: String, in folder: URL, made: inout [String]) throws {
        let parts = path.split(separator: "/").dropLast()
        for count in parts.indices.map({ $0 + 1 }) {
            let above = parts.prefix(count).joined(separator: "/")
            let url = folder.appendingPathComponent(above)
            switch type(of: url) {
            case .typeDirectory?: continue
            case nil:
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                made.insert(above, at: 0)
            default:
                throw WorkingTree.Failure(message: L("“\(above)” is no folder there, but a file or a link.", "那里的“\(above)”不是文件夹，而是文件或链接。"))
            }
        }
    }

    /// The file at `from`, which can be a server's, or the link itself.
    private static func copyWhole(_ from: URL, to: URL) async throws {
        let gone = WorkingTree.Failure(message: L("The file to copy is no longer there.", "要复制的文件已经不在了。"))
        if from.isSSH {
            guard let data = try await HostFiles.readOrExplain(from) else { throw gone }
            return try data.write(to: to)
        }
        let fm = FileManager.default
        guard let type = type(of: from) else { throw gone }
        guard type == .typeRegular || type == .typeSymbolicLink else {
            // Reading a pipe would wait for ever.
            throw WorkingTree.Failure(message: L("What was to be copied is no file.", "要复制的不是文件。"))
        }
        try fm.copyItem(at: from, to: to)
        guard type == .typeRegular else { return }
        // A copy of a locked file is locked, and could not be put in its place.
        try? fm.setAttributes([.immutable: false], ofItemAtPath: to.path)
        // A copy keeps the old modification time; build tools need to see that the file changed.
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: to.path)
    }
}
