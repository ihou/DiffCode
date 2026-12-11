import XCTest
@testable import DifKit

/// "Stop Tracking and Add to .gitignore", against real repositories: git stops tracking the files, they stay on disk,
/// committing takes them out of the repository by either way of committing, and undoing gives everything back.
final class UntrackTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("dif-untrack-tests-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Test Author")
        try git("config", "user.email", "test@example.com")
        try git("config", "commit.gpgsign", "false")
        try write(".wish/config.json", "{}\n")
        try write(".wish/rules/a.md")
        try write("app.txt")
        try git("add", "-A")
        try git("commit", "-q", "-m", "first")
        // As in the report: a file of the folder changed, and a new one beside it.
        try write(".wish/config.json", "{\"changed\": 1}\n")
        try write(".wish/new.txt")
    }

    override func tearDown() async throws {
        try? fm.removeItem(at: root)
    }

    private func write(_ path: String, _ text: String = "x\n") throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = arguments
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }

    private func changes() async throws -> [FileChange] {
        try await Git.status(in: root).changes
    }

    private func listed(_ changes: [FileChange]) -> [String] {
        changes.map { "\($0.kind) \($0.path)" }.sorted()
    }

    private func inHead() async throws -> [String] {
        try await Git.runString(["ls-tree", "-r", "--name-only", "HEAD"], in: root).split(separator: "\n").map(String.init)
    }

    private func untrackWish() async throws -> WorkingTree.Record {
        let result = try await WorkingTree.untrack(".wish", isDirectory: true, in: root)
        let done = try XCTUnwrap(result)
        let record = done.record
        XCTAssertEqual(done.files, 2)
        XCTAssertTrue(done.gitignoreIsNew)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8), "/.wish/\n")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(".wish/config.json"), encoding: .utf8), "{\"changed\": 1}\n",
                       "the files stay on disk as they are")
        let now = try await changes()
        XCTAssertEqual(listed(now), ["deleted .wish/config.json", "deleted .wish/rules/a.md", "untracked .gitignore"])
        return record
    }

    func testTheCommitButtonTakesTheFolderOutOfTheRepositoryAndLeavesItOnDisk() async throws {
        let record = try await untrackWish()
        defer { record.discard() }
        // `commit --only` would take the files back from the disk.
        _ = try await WorkingTree.commit(message: "Stop tracking .wish", changes: try await changes(), in: root)
        let head = try await inHead()
        XCTAssertEqual(head, [".gitignore", "app.txt"])
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(".wish/rules/a.md").path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(".wish/new.txt").path))
        let left = try await changes()
        XCTAssertEqual(left, [], "nothing left: the folder is ignored now")
    }

    func testAnIndexOfItsOwnAndTheAIDiffTakeTheRemovalsToo() async throws {
        let record = try await untrackWish()
        defer { record.discard() }
        let whole = try await changes()
        let diff = try await WorkingTree.pendingDiff(whole: whole, partial: [], amend: false, in: root)
        XCTAssertTrue(diff.contains("deleted file mode"), diff)
        XCTAssertTrue(diff.contains("+/.wish/"), diff)
        _ = try await WorkingTree.commit(message: "Stop tracking .wish", whole: whole, partial: [], in: root)
        let head = try await inHead()
        XCTAssertEqual(head, [".gitignore", "app.txt"])
        let left = try await changes()
        XCTAssertEqual(left, [])
    }

    func testOnlyTheTickedRemovalsAreCommitted() async throws {
        let record = try await untrackWish()
        defer { record.discard() }
        let ticked = try await changes().filter { $0.path != ".wish/rules/a.md" }
        _ = try await WorkingTree.commit(message: "Part of it", changes: ticked, in: root)
        let head = try await inHead()
        XCTAssertEqual(head, [".gitignore", ".wish/rules/a.md", "app.txt"])
        let left = try await changes()
        XCTAssertEqual(listed(left), ["deleted .wish/rules/a.md"], "the unticked removal stays staged")
    }

    func testUndoGivesTheIndexAndGitignoreBack() async throws {
        let record = try await untrackWish()
        defer { record.discard() }
        let result = await WorkingTree.undo(record)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(".gitignore").path), "the .gitignore made for it is gone again")
        let back = try await changes()
        XCTAssertEqual(listed(back), ["modified .wish/config.json", "untracked .wish/new.txt"])
    }

    /// Outside the staging-area mode a new `.gitignore` is added to git with the removals, and Undo takes it out again.
    func testANewGitignoreIsAddedWithTheRemovalsWhenAsked() async throws {
        let result = try await WorkingTree.untrack(".wish", isDirectory: true, addingGitignore: true, in: root)
        let done = try XCTUnwrap(result)
        defer { done.record.discard() }
        let now = try await changes()
        XCTAssertEqual(listed(now), ["added .gitignore", "deleted .wish/config.json", "deleted .wish/rules/a.md"])
        _ = await WorkingTree.undo(done.record)
        let back = try await changes()
        XCTAssertEqual(listed(back), ["modified .wish/config.json", "untracked .wish/new.txt"])
    }

    func testOneFileAndWhatGitDoesNotTrack() async throws {
        try write(".gitignore", "*.log\n")
        try git("add", ".gitignore")
        try git("commit", "-q", "-m", "ignore logs")
        let result = try await WorkingTree.untrack("app.txt", isDirectory: false, in: root)
        let done = try XCTUnwrap(result)
        defer { done.record.discard() }
        XCTAssertEqual(done.files, 1)
        XCTAssertFalse(done.gitignoreIsNew)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8), "*.log\n/app.txt\n")
        let none = try await WorkingTree.untrack(".wish/new.txt", isDirectory: false, in: root)
        XCTAssertNil(none)
    }

    func testATrackedFileInAnIgnoredFolderIsCommittedByEitherWay() async throws {
        // Ignored but still tracked: git lists its change, and `add` complains about the folder while it adds the file.
        try write(".gitignore", "/.wish/\n")
        let config = try await changes().filter { $0.path == ".wish/config.json" }
        XCTAssertEqual(listed(config), ["modified .wish/config.json"])
        let diff = try await WorkingTree.pendingDiff(whole: config, partial: [], amend: false, in: root)
        XCTAssertTrue(diff.contains("+{\"changed\": 1}"), diff)
        _ = try await WorkingTree.commit(message: "Whole", whole: config, partial: [], in: root)
        try write(".wish/config.json", "{\"changed\": 2}\n")
        let again = try await changes().filter { $0.path == ".wish/config.json" }
        _ = try await WorkingTree.commit(message: "Only", changes: again, in: root)
        let committed = try await Git.runString(["show", "HEAD:.wish/config.json"], in: root)
        XCTAssertEqual(committed, "{\"changed\": 2}\n")
    }

    func testOtherCommitsAreNotTouched() async throws {
        // A rename git has staged is a removal too, of its old name: committed as before.
        try git("mv", "app.txt", "main.txt")
        let all = try await changes()
        let renamed = all.filter { $0.path == "main.txt" }
        XCTAssertEqual(renamed.first?.kind, .renamed)
        _ = try await WorkingTree.commit(message: "Rename", changes: renamed, in: root)
        let head = try await inHead()
        XCTAssertEqual(head, [".wish/config.json", ".wish/rules/a.md", "main.txt"])
        let left = try await changes()
        XCTAssertEqual(listed(left), ["modified .wish/config.json", "untracked .wish/new.txt"])
    }
}
