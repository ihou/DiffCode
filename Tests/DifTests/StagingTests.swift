import XCTest
@testable import DifKit

final class StagingTests: XCTestCase {
    func testQueueBatchesAdjacentActionsWithoutReordering() {
        var queue = StagingQueue()
        for (id, unstage) in [("a", false), ("b", false), ("c", true), ("d", false)] {
            queue.enqueue(.init(rowID: id, unstage: unstage, files: [FileChange(path: id, kind: .modified)]))
        }
        XCTAssertEqual(queue.takeBatch().map(\.rowID), ["a", "b"])
        XCTAssertEqual(queue.takeBatch().map(\.rowID), ["c"])
        XCTAssertEqual(queue.takeBatch().map(\.rowID), ["d"])
        XCTAssertTrue(queue.isRunning, "Loading lasts until status refresh acknowledges the actions")
        queue.acknowledge(["a", "b", "c", "d"])
        XCTAssertFalse(queue.isRunning)
    }

    func testQueueKeepsClicksReceivedDuringRefreshAndRejectsOverlap() {
        var queue = StagingQueue()
        let file = FileChange(path: "src/a", kind: .modified)
        queue.enqueue(.init(rowID: "w:a", unstage: false, files: [file]))
        _ = queue.takeBatch()
        XCTAssertFalse(queue.accepts([file]))
        XCTAssertFalse(queue.accepts([file, FileChange(path: "src/b", kind: .modified)]))
        let other = FileChange(path: "src/c", kind: .modified)
        XCTAssertTrue(queue.accepts([other]))
        queue.enqueue(.init(rowID: "s:c", unstage: true, files: [other]))
        queue.acknowledge(["w:a"])
        XCTAssertEqual(queue.rowIDs, ["s:c"])
        XCTAssertEqual(queue.takeBatch().map(\.rowID), ["s:c"])
        XCTAssertTrue(queue.accepts([file]))
    }

    private func fixture() async throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("staging-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try await Git.run(["init", "-q", "-b", "main"], in: root)
        for (key, value) in [("user.name", "Test"), ("user.email", "test@example.invalid"), ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await Git.run(["config", key, value], in: root)
        }
        return root
    }

    func testIndexAndWorktreeVersionsStaySeparate() async throws {
        let root = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "a ' file.txt", url = root.appendingPathComponent(path)
        try Data("original\n".utf8).write(to: url)
        try await Git.stage([FileChange(path: path, kind: .untracked)], in: root)
        _ = try await WorkingTree.commitIndex(message: "initial", amend: false, in: root)
        try Data("staged\n".utf8).write(to: url)
        try await Git.stage([FileChange(path: path, kind: .modified)], in: root)
        try Data("later edit\n".utf8).write(to: url)
        let status = try await Git.status(in: root)
        XCTAssertEqual(status.stagedChanges.map(\.path), [path])
        XCTAssertEqual(status.unstagedChanges.map(\.path), [path])
        let index = await DiffLoader.load(DiffRequest(root: root, path: path, kind: .modified, source: .index(base: "HEAD")))
        XCTAssertEqual(index.left.lines, ["original"])
        XCTAssertEqual(index.right.lines, ["staged"])
        XCTAssertNil(index.editing)
        let worktree = await DiffLoader.load(DiffRequest(root: root, path: path, kind: .modified, source: .worktree(base: "")))
        XCTAssertEqual(worktree.left.lines, ["staged"])
        XCTAssertEqual(worktree.right.lines, ["later edit"])
        _ = try await WorkingTree.commitIndex(message: "only staged", amend: false, in: root)
        let head = await Git.blob(rev: "HEAD", path: path, in: root)
        XCTAssertEqual(head, Data("staged\n".utf8))
        XCTAssertEqual(try Data(contentsOf: url), Data("later edit\n".utf8))
        let after = try await Git.status(in: root)
        XCTAssertTrue(after.stagedChanges.isEmpty)
        XCTAssertEqual(after.unstagedChanges.count, 1)
    }

    func testUnstageUnbornAndRenamePreservesFiles() async throws {
        let root = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("contents\n".utf8).write(to: root.appendingPathComponent("old.txt"))
        try await Git.stage([FileChange(path: "old.txt", kind: .untracked)], in: root)
        try await Git.unstage([FileChange(path: "old.txt", kind: .added)], in: root)
        let unborn = try await Git.status(in: root)
        XCTAssertTrue(unborn.stagedChanges.isEmpty)
        XCTAssertEqual(unborn.unstagedChanges.first?.kind, .untracked)
        try await Git.stage(unborn.unstagedChanges, in: root)
        _ = try await WorkingTree.commitIndex(message: "first", amend: false, in: root)
        _ = try await Git.run(["mv", "old.txt", "new.txt"], in: root)
        let renamed = try await Git.status(in: root)
        XCTAssertEqual(renamed.stagedChanges.first?.oldPath, "old.txt")
        try await Git.unstage(renamed.stagedChanges, in: root)
        let unstaged = try await Git.status(in: root)
        XCTAssertTrue(unstaged.stagedChanges.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("old.txt").path))
    }

    func testFolderSelectionIncludesTrackedDeletedAndUntrackedFiles() async throws {
        let root = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        try Data("old\n".utf8).write(to: root.appendingPathComponent("src/old"))
        try await Git.stage([FileChange(path: "src/old", kind: .untracked)], in: root)
        _ = try await WorkingTree.commitIndex(message: "initial", amend: false, in: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("src/old"))
        try Data("new\n".utf8).write(to: root.appendingPathComponent("src/deep/new"))
        try Data("outside\n".utf8).write(to: root.appendingPathComponent("outside"))
        let status = try await Git.status(in: root)
        let rows = StagingTree.rows(status: status, flat: false, collapsed: [], filter: "")
        let folder = try XCTUnwrap(rows.first { $0.id == "w:d:c:src" })
        let files = StagingTree.files(for: folder.id, status: status)
        XCTAssertEqual(Set(files.map(\.path)), ["src/old", "src/deep/new"])
        try await Git.stage(files, in: root)
        let staged = try await Git.status(in: root)
        XCTAssertEqual(Set(staged.stagedChanges.map(\.path)), ["src/old", "src/deep/new"])
        XCTAssertEqual(staged.unstagedChanges.map(\.path), ["outside"])
        let allRows = StagingTree.rows(status: staged, flat: true, collapsed: [], filter: "")
        XCTAssertEqual(Set(allRows.map(\.id)).count, allRows.count)
    }

    @MainActor
    func testModesKeepIndexAndSelectionAndPersistOverride() async throws {
        let root = try await fixture()
        defer {
            UserDefaults.standard.removeObject(forKey: "commitMode." + root.repositoryKey)
            try? FileManager.default.removeItem(at: root)
        }
        try Data("staged\n".utf8).write(to: root.appendingPathComponent("a"))
        try await Git.stage([FileChange(path: "a", kind: .untracked)], in: root)
        let before = try Data(contentsOf: root.appendingPathComponent(".git/index"))
        let project = Project(url: root)
        project.commitModeOverride = .staging
        XCTAssertEqual(Project(url: root).commitMode, .staging)
        project.commitModeOverride = .selection
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(".git/index")), before)
        project.defaultCommitMode = { .staging }
        project.commitModeOverride = nil
        XCTAssertEqual(project.commitMode, .staging)
    }
}
