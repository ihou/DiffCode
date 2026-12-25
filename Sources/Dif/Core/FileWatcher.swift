import Foundation
import CoreServices

/// Recursive FSEvents watcher for one repository.
///
/// FSEvents is kernel-coalesced, so an idle repo costs nothing. Events from inside `.git`
/// are filtered down to the few files that actually signal a state change (HEAD, index, refs),
/// which keeps git's own object churn from triggering refresh storms.
final class FileWatcher {
    /// What happened since the callback was last called.
    struct Changes: Equatable {
        /// Files of the working tree changed.
        var files = false
        /// Git's state changed: HEAD, the index or a ref.
        var gitState = false
    }

    private var stream: FSEventStreamRef?
    /// Called on the watcher's own queue, never the main thread, and never with nothing changed.
    private let callback: @Sendable (Changes) -> Void
    private let queue = DispatchQueue(label: "dif.filewatcher", qos: .utility)
    private let root: String

    init(root: URL, callback: @escaping @Sendable (Changes) -> Void) {
        self.root = root.path
        self.callback = callback
        start()
    }

    deinit { stop() }

    private func start() {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let changes = FileWatcher.changes(Array(list.prefix(count)), flags: Array(UnsafeBufferPointer(start: flags, count: count)))
            if changes != Changes() { watcher.callback(changes) }
        }, &context, [root] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25, flags) else { return }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    /// Reads what macOS tells of, each path with its flags.
    static func changes(_ paths: [String], flags: [FSEventStreamEventFlags]) -> Changes {
        var changes = Changes()
        for (path, flags) in zip(paths, flags) {
            let inner = path.range(of: "/.git/").map { path[$0.upperBound...] }
            // Too much at once: macOS names the folder only, and anything below it may have changed (#202), git's state
            // too unless the folder is one of git's own with none of it.
            if flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                if let inner, !inner.hasPrefix("refs") { continue }
                changes = Changes(files: true, gitState: true)
            } else if let inner {
                if inner.hasSuffix(".lock") { continue }
                let name = (path as NSString).lastPathComponent
                // Not FETCH_HEAD: every fetch rewrites it, one that brought nothing too (#51); a fetch that brought
                // something moved a ref under refs/ or in packed-refs.
                if ["HEAD", "index", "ORIG_HEAD", "MERGE_HEAD", "packed-refs"].contains(name) || inner.hasPrefix("refs/") {
                    changes.gitState = true
                }
            } else if !path.hasSuffix("/.git") {
                changes.files = true
            }
        }
        return changes
    }
}
