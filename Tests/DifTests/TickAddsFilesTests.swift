import XCTest
@testable import DifKit

/// Outside the staging-area mode, a tick on a new file is git's too: ticking an unversioned file adds it to git and it
/// moves up among the changes; unticking a new file takes it out again. Against a real repository.
final class TickAddsFilesTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("dif-tick-tests-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Test Author")
        try git("config", "user.email", "test@example.com")
        try git("config", "commit.gpgsign", "false")
        try write("app.txt")
        try git("add", "-A")
        try git("commit", "-q", "-m", "first")
        try write("app.txt", "changed\n")
        try write("docs/plan.md")
        try write("docs/spec.md")
    }

    override func tearDownWithError() throws {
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

    /// Waits for the lists to be read again and to say `expected` (kind and path of each change, sorted).
    @MainActor private func settle(_ project: Project, _ expected: [String], file: StaticString = #filePath,
                                   line: UInt = #line) async throws {
        for _ in 0..<200 {
            if !project.isRefreshing, listed(project) == expected { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(listed(project), expected, file: file, line: line)
    }

    @MainActor private func listed(_ project: Project) -> [String] {
        project.changes.map { "\($0.kind) \($0.path)" }.sorted()
    }

    @MainActor private func change(_ path: String, in project: Project) throws -> FileChange {
        try XCTUnwrap(project.changes.first { $0.path == path })
    }

    @MainActor func testATickAddsTheFileAndTakingItAwayTakesItOutAgain() async throws {
        let store = AppStore(single: SingleRepository(folder: root, roots: [], inRepository: true))
        let project = Project(url: root)
        store.addInstalled(project)
        defer { project.stopWatching() }
        try await settle(project, ["modified app.txt", "untracked docs/plan.md", "untracked docs/spec.md"])

        let plan = try change("docs/plan.md", in: project)
        project.setIncluded(true, [plan])
        XCTAssertTrue(project.isIncluded(plan), "the tick shows at once")
        await store.trackingWork?.value
        try await settle(project, ["added docs/plan.md", "modified app.txt", "untracked docs/spec.md"])
        XCTAssertTrue(project.isIncluded(try change("docs/plan.md", in: project)))
        XCTAssertEqual(project.commitOverrides, [:], "the file's state holds the tick now")
        XCTAssertEqual(ChangeTree.group(of: try change("docs/plan.md", in: project)), "changes", "it moved up among the changes")

        // Unticking a modified file stays a tick of the commit only.
        project.setIncluded(false, [try change("app.txt", in: project)])
        // Unticking the new file takes it out of git again.
        project.setIncluded(false, [try change("docs/plan.md", in: project)])
        await store.trackingWork?.value
        try await settle(project, ["modified app.txt", "untracked docs/plan.md", "untracked docs/spec.md"])
        XCTAssertFalse(project.isIncluded(try change("docs/plan.md", in: project)))
        XCTAssertFalse(project.isIncluded(try change("app.txt", in: project)), "its tick is untouched")
        XCTAssertEqual(project.commitOverrides, ["app.txt": false])
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("docs/plan.md").path), "the file stays on disk")

        // ⌘Z takes the last step back: the file is added again, and ticked.
        store.undoEdit()
        try await settle(project, ["added docs/plan.md", "modified app.txt", "untracked docs/spec.md"])
        XCTAssertTrue(project.isIncluded(try change("docs/plan.md", in: project)))
    }

    @MainActor func testTicksClickedQuicklyAreAllCarriedOutAndATakenBackOneIsNot() async throws {
        let store = AppStore(single: SingleRepository(folder: root, roots: [], inRepository: true))
        let project = Project(url: root)
        store.addInstalled(project)
        defer { project.stopWatching() }
        try await settle(project, ["modified app.txt", "untracked docs/plan.md", "untracked docs/spec.md"])
        let plan = try change("docs/plan.md", in: project), spec = try change("docs/spec.md", in: project)
        project.setIncluded(true, [plan])
        project.setIncluded(true, [spec])
        project.setIncluded(false, [spec])
        await store.trackingWork?.value
        try await settle(project, ["added docs/plan.md", "modified app.txt", "untracked docs/spec.md"])
        XCTAssertFalse(project.isIncluded(try change("docs/spec.md", in: project)))
    }

    @MainActor func testTheCommitTakesAFileTickedJustBefore() async throws {
        let store = AppStore(single: SingleRepository(folder: root, roots: [], inRepository: true))
        let project = Project(url: root)
        store.addInstalled(project)
        defer { project.stopWatching() }
        try await settle(project, ["modified app.txt", "untracked docs/plan.md", "untracked docs/spec.md"])
        project.setIncluded(true, [try change("docs/plan.md", in: project)])
        // Right away, while git may still be adding it.
        let (result, _) = try await store.commitTicked(in: project, message: "Add the plan", amend: false)
        XCTAssertEqual(result.fileCount, 2)
        try await settle(project, ["untracked docs/spec.md"])
    }
}
