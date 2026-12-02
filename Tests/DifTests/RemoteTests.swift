import XCTest
@testable import DifKit

/// Opt-in integration: creates and removes only its own /tmp/diffcode.* directory.
final class RemoteTests: XCTestCase {
    private func fixture() async throws -> URL {
        guard let value = ProcessInfo.processInfo.environment["DIFFCODE_SSH_WRITE_TEST_URL"],
              let host = URL(string: value), host.isSSH else { throw XCTSkip("Set DIFFCODE_SSH_WRITE_TEST_URL for isolated remote write tests") }
        let root = try await Files.directory(in: host)
        _ = try await Git.run(["init", "-q", "-b", "main"], in: root)
        for (key, value) in [("user.name", "DiffCode Test"), ("user.email", "test@example.invalid"), ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null")] {
            _ = try await Git.run(["config", key, value], in: root)
        }
        try await Files.write(Data("one\ntwo\nthree\n".utf8), to: root.appendingPathComponent("file ' 中文.txt"))
        _ = try await Git.run(["add", "."], in: root)
        _ = try await Git.run(["commit", "-qm", "initial"], in: root)
        return root
    }

    func testRemoteStagingCommitsIndexWithoutLaterEdits() async throws {
        let root = try await fixture()
        defer { Files.discard(root) }
        let path = "file ' 中文.txt", url = root.appendingPathComponent(path)
        try await Files.write(Data("staged\n".utf8), to: url)
        try await Git.stage([FileChange(path: path, kind: .modified)], in: root)
        try await Files.write(Data("later\n".utf8), to: url)
        let status = try await Git.status(in: root)
        XCTAssertEqual(status.stagedChanges.count, 1)
        XCTAssertEqual(status.unstagedChanges.count, 1)
        let staged = await DiffLoader.load(DiffRequest(root: root, path: path, kind: .modified, source: .index(base: "HEAD")))
        let unstaged = await DiffLoader.load(DiffRequest(root: root, path: path, kind: .modified, source: .worktree(base: "")))
        XCTAssertEqual(staged.right.lines, ["staged"])
        XCTAssertEqual(unstaged.left.lines, ["staged"])
        XCTAssertEqual(unstaged.right.lines, ["later"])
        _ = try await WorkingTree.commitIndex(message: "staged only", amend: false, in: root)
        let committed = await Git.blob(rev: "HEAD", path: path, in: root)
        XCTAssertEqual(committed, Data("staged\n".utf8))
        try await Git.stage([FileChange(path: path, kind: .modified)], in: root)
        try await Git.unstage([FileChange(path: path, kind: .modified)], in: root)
        let final = try await Git.status(in: root)
        XCTAssertTrue(final.stagedChanges.isEmpty)
        let bytes = try await Files.read(url)
        XCTAssertEqual(bytes, Data("later\n".utf8))
        try await Files.remove(root)
    }

    func testRemoteEditingCommitRollbackAndPartialCommit() async throws {
        let root = try await fixture()
        defer { Files.discard(root) }
        let path = "file ' 中文.txt", url = root.appendingPathComponent(path)
        let old = try await Files.read(url), new = Data("ONE\ntwo\nTHREE\n".utf8)
        try await Files.replace(url, expected: old, data: new)
        do { try await Files.replace(url, expected: old, data: Data("stale".utf8)); XCTFail("Stale writes must fail") } catch {}
        let read = try await Files.read(url)
        XCTAssertEqual(read, new)
        let status = try await Git.status(in: root)
        let change = try XCTUnwrap(status.changes.first)
        let part = WorkingTree.PartialFile(change: change, excluded: [ChangeLine(removed: true, line: 2, text: "three"), ChangeLine(removed: false, line: 2, text: "THREE")])
        let committed = try await WorkingTree.commit(message: "partial", whole: [], partial: [part], in: root)
        let blob = await Git.blob(rev: "HEAD", path: path, in: root)
        XCTAssertEqual(blob, Data("ONE\ntwo\nthree\n".utf8))
        let afterPartial = try await Files.read(url)
        XCTAssertEqual(afterPartial, new)
        try await WorkingTree.undoCommit(committed, in: root)
        let rolled = try await WorkingTree.rollback([change], in: root)
        XCTAssertNil(rolled.failure)
        let restored = try await Files.read(url)
        XCTAssertEqual(restored, old)
        let undone = await WorkingTree.undo(rolled.record)
        XCTAssertEqual(undone.skipped, 0)
        rolled.record.discard()
        let afterUndo = try await Files.read(url)
        XCTAssertEqual(afterUndo, new)
        let hunk = Hunk(leftStart: 0, leftCount: 1, rightStart: 0, rightCount: 1)
        let result = try await WorkingTree.revertHunk(request: DiffRequest(root: root, path: path, kind: .modified, source: .worktree(base: "HEAD")), hunk: hunk,
            expectedLeft: ["one", "two", "three"], expectedRight: ["ONE", "two", "THREE"])
        guard case .reverted(let record) = result else { return XCTFail("Expected a reverted hunk") }
        record.discard()
        let hunkBytes = try await Files.read(url)
        XCTAssertEqual(hunkBytes, Data("one\ntwo\nTHREE\n".utf8))
        let newPath = "$(touch INJECTED).txt"
        try await Files.write(Data("new\n".utf8), to: root.appendingPathComponent(newPath))
        let fresh = try await Git.status(in: root)
        let untracked = try XCTUnwrap(fresh.changes.first { $0.kind == .untracked })
        let deletion = try await WorkingTree.trash([untracked], in: root)
        XCTAssertTrue(deletion.failed.isEmpty)
        let undoDeletion = await WorkingTree.undo(deletion.record)
        XCTAssertEqual(undoDeletion.skipped, 0)
        deletion.record.discard()
        let exists = try await Files.exists(root.appendingPathComponent(newPath))
        XCTAssertTrue(exists)
        let injected = try await Files.exists(root.appendingPathComponent("INJECTED"))
        XCTAssertFalse(injected)
        let finalChanges = try await Git.status(in: root).changes
        _ = try await WorkingTree.commit(message: "whole", changes: finalChanges, in: root)
        let clean = try await Git.status(in: root)
        XCTAssertTrue(clean.changes.isEmpty)
        try await Files.remove(root)
    }

    func testRemoteBranchesStashConflictAndWorktree() async throws {
        let root = try await fixture()
        defer { Files.discard(root) }
        let path = "file ' 中文.txt", url = root.appendingPathComponent(path)
        try await Git.createBranch("topic", at: nil, in: root)
        try await Files.write(Data("topic\n".utf8), to: url)
        _ = try await WorkingTree.commit(message: "topic", changes: Git.status(in: root).changes, in: root)
        try await Git.switchBranch("main", in: root)
        try await Files.write(Data("main\n".utf8), to: url)
        _ = try await WorkingTree.commit(message: "main", changes: Git.status(in: root).changes, in: root)
        do { _ = try await Git.run(["merge", "--no-edit", "topic"], in: root); XCTFail("Expected conflict") }
        catch let error as Git.Failure { XCTAssertTrue(error.message.contains("CONFLICT")) }
        let gitDirectory = await Git.gitDirectory(in: root)
        let directory = try XCTUnwrap(gitDirectory)
        let conflict = try await Git.status(in: root, gitDirectory: directory)
        XCTAssertEqual(conflict.operation, .merge)
        let doc = await DiffLoader.load(DiffRequest(root: root, path: path, kind: .conflicted, source: .worktree(base: "HEAD")))
        XCTAssertNotNil(doc.editing?.format)
        XCTAssertFalse(ConflictBlock.find(in: doc.right.lines).isEmpty)
        try await Git.takeSide(.theirs, path: path, in: root)
        _ = try await WorkingTree.commitMerge(message: "resolved", adding: [], in: root)
        let operation = try await Git.operationAt(directory)
        XCTAssertNil(operation)
        try await Files.write(Data("stash\n".utf8), to: url)
        try await Git.stash(message: "saved", in: root)
        try await Git.unstash(in: root)
        let stashed = try await Files.read(url)
        XCTAssertEqual(stashed, Data("stash\n".utf8))
        let tree = root.appendingPathComponent("linked")
        _ = try await Git.run(["worktree", "add", "-b", "linked", tree.path], in: root)
        let worktrees = Git.parseWorktreesNUL(try await Git.runString(["worktree", "list", "--porcelain", "-z"], in: root))
        XCTAssertEqual(worktrees.count, 2)
        let bare = root.appendingPathComponent("origin.git")
        _ = try await Git.run(["init", "--bare", bare.path], in: root)
        _ = try await Git.run(["remote", "add", "origin", bare.path], in: root)
        try await Git.push(branch: "main", setUpstreamTo: "origin", in: root)
        try await Git.fetch(in: root)
        try await Git.pull(mode: .merge, autostash: true, in: root)
        try await Files.remove(root)
    }
}
