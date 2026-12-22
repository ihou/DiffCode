import XCTest
@testable import DifKit

/// A folder's history, as TortoiseGit shows it: the commits that changed anything under the folder, and in each only
/// what changed there. Against a real repository: work in `Sources` and `Docs`, a file moved out of `Sources`, and a
/// branch of its own.
final class FolderHistoryTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("dif-folder-history-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Test Author"], ["config", "user.email", "test@example.com"],
                     ["config", "commit.gpgsign", "false"]] { try git(args) }
        try write("Sources/Orbit.swift", "let speed = 1\n")
        try write("Docs/Guide.md", "# Guide\n")
        try commit("Start the orbit", date: "2026-01-01T10:00:00")
        try write("Docs/Guide.md", "# Guide\n\nHow to launch.\n")
        try commit("Write the guide", date: "2026-02-01T10:00:00")
        try write("Sources/Orbit.swift", "let speed = 2\n")
        try write("Docs/Guide.md", "# Guide\n\nHow to launch, faster.\n")
        try commit("Speed up the orbit", date: "2026-03-01T10:00:00")
        try fm.createDirectory(at: root.appendingPathComponent("Tools"), withIntermediateDirectories: true)
        try git(["mv", "Sources/Orbit.swift", "Tools/Orbit.swift"])
        try commit("Move the orbit into Tools", date: "2026-04-01T10:00:00")
        try git(["checkout", "-q", "-b", "side"])
        try write("Sources/Moon.swift", "let phase = 0\n")
        try commit("Add the moon", date: "2026-05-01T10:00:00")
        try git(["checkout", "-q", "main"])
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func commit(_ message: String, date: String) throws {
        try git(["add", "-A"])
        try git(["commit", "-q", "-m", message, "--date=\(date)"])
    }

    private func git(_ arguments: [String]) throws {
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

    @MainActor private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out", file: file, line: line)
    }

    func testAFoldersHistoryListsTheCommitsThatChangedAnythingUnderIt() async throws {
        let commits = try await Git.folderHistory("Sources", in: root, skip: 0, limit: 50)
        XCTAssertEqual(commits.map(\.subject), ["Move the orbit into Tools", "Speed up the orbit", "Start the orbit"])
        // Searched, paged, and over every branch, as a file's history is.
        let searched = try await Git.folderHistory("Sources", in: root, skip: 0, limit: 50, query: "SPEED")
        XCTAssertEqual(searched.map(\.subject), ["Speed up the orbit"])
        let page = try await Git.folderHistory("Sources", in: root, skip: 1, limit: 1)
        XCTAssertEqual(page.map(\.subject), ["Speed up the orbit"])
        let all = try await Git.folderHistory("Sources", in: root, skip: 0, limit: 50, scope: ["--all"])
        XCTAssertEqual(Set(all.map(\.subject)), ["Add the moon", "Move the orbit into Tools", "Speed up the orbit", "Start the orbit"])
        // A folder named like the start of another is not that one.
        try write("SourcesExtra/Note.md", "note\n")
        try commit("Add a note", date: "2026-06-01T10:00:00")
        let again = try await Git.folderHistory("Sources", in: root, skip: 0, limit: 50)
        XCTAssertEqual(again.count, 3)
    }

    func testHistoryTreatsBracketedPathsLiterally() async throws {
        try write("app/[id]/page.tsx", "dynamic route\n")
        try commit("Add dynamic route", date: "2026-06-01T10:00:00")
        try write("app/i/page.tsx", "static route\n")
        try write("app/d", "sibling file\n")
        try commit("Add static route", date: "2026-07-01T10:00:00")

        let folder = try await Git.folderHistory("app/[id]", in: root, skip: 0, limit: 10)
        let file = try await Git.fileHistory("app/[id]/page.tsx", in: root, skip: 0, limit: 10)
        let search = try await Git.fileHistory("app/[id]/page.tsx", in: root, skip: 0, limit: 10, query: "route")
        XCTAssertEqual(folder.map(\.subject), ["Add dynamic route"])
        XCTAssertEqual(file.commits.map(\.subject), ["Add dynamic route"])
        XCTAssertEqual(search.commits.map(\.subject), ["Add dynamic route"])
    }

    func testAFolderFilterHoldsWhatIsUnderItAndWhatMovedInOrOut() {
        let filter = HistoryFilter(path: "Sources", isFolder: true)
        XCTAssertEqual(filter.label, "Sources/")
        XCTAssertEqual(HistoryFilter(path: "app/Sources", isFolder: true).label, "Sources/")
        XCTAssertTrue(filter.holds(FileChange(path: "Sources/Orbit.swift", kind: .modified)))
        XCTAssertTrue(filter.holds(FileChange(path: "Sources/Deep/Moon.swift", kind: .added)))
        XCTAssertTrue(filter.holds(FileChange(path: "Tools/Orbit.swift", oldPath: "Sources/Orbit.swift", kind: .renamed)))
        XCTAssertFalse(filter.holds(FileChange(path: "Docs/Guide.md", kind: .modified)))
        XCTAssertFalse(filter.holds(FileChange(path: "SourcesExtra/Note.md", kind: .added)))
    }

    @MainActor func testEachCommitInAFoldersHistoryListsOnlyWhatChangedInTheFolder() async throws {
        let store = AppStore(single: SingleRepository(folder: root, roots: [], inRepository: true))
        let project = Project(url: root)
        store.addInstalled(project)
        defer { project.stopWatching() }
        store.select(project)
        try await waitUntil { project.hasLoaded && !project.isRefreshing }

        store.showFolderHistory(path: "Sources", in: project)
        XCTAssertEqual(project.tab, .log)
        try await waitUntil { project.commits.count == 3 && !project.commitFiles.isEmpty }
        XCTAssertEqual(project.history?.isFolder, true)
        XCTAssertEqual(project.commits.map(\.subject), ["Move the orbit into Tools", "Speed up the orbit", "Start the orbit"])
        // The move out of the folder: the file under its new name, which is where it went.
        XCTAssertEqual(project.commitFiles.map(\.path), ["Tools/Orbit.swift"])
        XCTAssertEqual(project.selectedCommitFileID, ChangeRow.fileID("Tools/Orbit.swift"))

        // A commit that changed the guide too lists only the folder's file, and picks it.
        project.selectedCommitID = project.commits[1].id
        store.commitSelectionChanged(project)
        try await waitUntil { project.commitFiles.map(\.path) == ["Sources/Orbit.swift"] }
        XCTAssertEqual(project.selectedCommitFileID, ChangeRow.fileID("Sources/Orbit.swift"))

        // Back to the whole Log: every file of the commit again.
        store.endHistory()
        XCTAssertNil(project.history)
        try await waitUntil { project.commits.count == 4 }
        project.selectedCommitID = project.commits.first { $0.subject == "Speed up the orbit" }?.id
        store.commitSelectionChanged(project)
        try await waitUntil { project.commitFiles.count == 2 }
        XCTAssertEqual(Set(project.commitFiles.map(\.path)), ["Sources/Orbit.swift", "Docs/Guide.md"])
    }
}
