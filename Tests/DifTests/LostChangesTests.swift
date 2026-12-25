import CoreServices
import XCTest
@testable import DifKit

/// Changes the system did not tell of, or only that there were some (#202).
final class LostChangesTests: XCTestCase {
    private typealias Changes = FileWatcher.Changes

    private func told(_ paths: String..., dropped: Bool = false) -> Changes {
        let flag = dropped ? kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagKernelDropped : kFSEventStreamEventFlagItemModified
        return FileWatcher.changes(paths, flags: paths.map { _ in UInt32(flag) })
    }

    func testPathsAreSorted() {
        XCTAssertEqual(told("/repo/a.txt"), Changes(files: true))
        XCTAssertEqual(told("/repo/.git/HEAD"), Changes(gitState: true))
        XCTAssertEqual(told("/repo/.git/refs/heads/main"), Changes(gitState: true))
        XCTAssertEqual(told("/repo/.git/index.lock", "/repo/.git/objects/ab/cdef", "/repo/.git"), Changes())
        XCTAssertEqual(told("/repo/.git/index", "/repo/src/a.txt"), Changes(files: true, gitState: true))
    }

    func testWhatWasDroppedMayHaveBeenAnything() {
        let anything = Changes(files: true, gitState: true)
        XCTAssertEqual(told("/repo", dropped: true), anything)
        XCTAssertEqual(told("/repo/src", dropped: true), anything)
        XCTAssertEqual(told("/repo/.git", dropped: true), anything)
        XCTAssertEqual(told("/repo/.git/refs", dropped: true), anything)
        XCTAssertEqual(told("/repo/.git/objects", dropped: true), Changes(), "git's objects say nothing")
    }

    func testAPushMovesNoMoreThanHowFarTheBranchIsAhead() {
        var before = RepoStatus()
        (before.branch, before.headOID, before.upstream, before.ahead) = ("main", "a", "origin/main", 1)
        var after = before
        XCTAssertFalse(after.movedSince(before))
        after.ahead = 0
        XCTAssertTrue(after.movedSince(before))
        after = before
        after.changes = [FileChange(path: "a.txt", kind: .modified)]
        XCTAssertFalse(after.movedSince(before), "a file, not the branch")
    }
}
