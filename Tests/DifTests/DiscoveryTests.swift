import XCTest
@testable import DifKit

/// Which repositories a chosen folder adds (issue #5): a workspace that is a repository itself, with others in it.
final class DiscoveryTests: XCTestCase {
    private var base: URL!

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("dif-discovery-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        let workspace = base.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try git(workspace, "init", "-q", "-b", "main")
        try Data("api/\nweb/\nnode_modules/\nvendor/\n".utf8).write(to: workspace.appendingPathComponent(".gitignore"))
        try Data("# Docs\n".utf8).write(to: workspace.appendingPathComponent("docs/readme.md"))
        try git(workspace, "add", "-A")
        try git(workspace, "commit", "-q", "-m", "Workspace")
        // Ignored repositories, one not ignored below a tracked folder, one below an untracked folder.
        for path in ["api", "web", "docs/handbook", "tools/deep/thing"] { try repository(path) }
        // A repository inside a repository found, and one in a folder that one ignores.
        try Data("build/\n".utf8).write(to: workspace.appendingPathComponent("api/.gitignore"))
        for path in ["api/services/core", "api/build"] { try repository(path) }
        // Not looked for: below an ignored folder that is no repository, in a hidden folder, a linked work tree.
        for path in ["vendor/dependency", "node_modules/package", ".cache/clone"] { try repository(path) }
        try git(workspace, "worktree", "add", "-q", "linked", "-b", "linked")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func repository(_ path: String) throws {
        let url = base.appendingPathComponent("workspace/" + path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try git(url, "init", "-q", "-b", "main")
    }

    private func git(_ directory: URL, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-c", "user.name=Dif Tests", "-c", "user.email=tests@example.invalid", "-c", "commit.gpgsign=false"] + arguments
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }

    private func names(_ found: [URL]) -> [String] {
        let prefix = base.path + "/"
        return found.map { $0.resolvingSymlinksInPath().path }.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
    }

    private let expected = ["workspace", "workspace/api", "workspace/api/build", "workspace/api/services/core",
                            "workspace/docs/handbook", "workspace/tools/deep/thing", "workspace/web"]

    func testARepositoryBringsTheRepositoriesInsideIt() async {
        let found = await Git.repositories(for: base.appendingPathComponent("workspace"))
        XCTAssertEqual(names(found), expected)
    }

    /// #121: the chosen folder groups work trees from different repositories, even inside an ignored folder.
    func testChoosingAWorktreeGroupKeepsBothWindowsInsideIt() async throws {
        let workspace = base.appendingPathComponent("workspace")
        let group = workspace.appendingPathComponent("vendor/feature")
        for (source, name) in [("api", "service-10"), ("web", "service-2")] {
            let main = workspace.appendingPathComponent(source)
            try git(main, "commit", "-q", "--allow-empty", "-m", "Initial")
            try git(main, "worktree", "add", "-q", group.appendingPathComponent(name).path, "-b", "feature")
            try git(main, "worktree", "add", "-q", workspace.appendingPathComponent("vendor/other/" + name).path, "-b", "other")
        }
        let direct = ["workspace/vendor/feature/service-2", "workspace/vendor/feature/service-10"]
        let chosen = await Git.chosenRepository(for: group)
        XCTAssertNil(chosen)
        let found = await Git.discover(for: group)
        XCTAssertEqual(names(found.repositories), direct)
        XCTAssertTrue(found.isGroup)
        XCTAssertFalse(found.cut)

        let window = await SingleRepository.find(group, depth: 2)
        XCTAssertEqual(window?.identity, group.standardizedFileURL.path)
        XCTAssertEqual(window?.inRepository, false)
        XCTAssertEqual(window?.lookInside, false)
        XCTAssertEqual(names(try XCTUnwrap(window).roots), direct)
        let limited = await Git.discover(for: group, most: 1)
        XCTAssertEqual(names(limited.repositories), [direct[0]])
        XCTAssertTrue(limited.cut)

        let single = await Git.repositories(for: group.appendingPathComponent("service-2"))
        XCTAssertEqual(names(single), [direct[0]])
        let outer = await Git.repositories(for: workspace)
        XCTAssertEqual(names(outer), expected)
    }

    func testWorktreeGroupStopsAtItsDirectWorktrees() async throws {
        let workspace = base.appendingPathComponent("workspace")
        try git(workspace, "worktree", "add", "-q", "group/direct", "-b", "direct")
        try git(workspace, "worktree", "add", "-q", "group/deeper/other", "-b", "other")
        try repository("group/direct/nested")
        try repository("group/unrelated")
        let group = workspace.appendingPathComponent("group")
        let found = await Git.repositories(for: group, depth: 3)
        XCTAssertEqual(names(found), ["workspace/group/direct"])
        let single = await Git.discover(for: group.appendingPathComponent("direct"))
        XCTAssertEqual(names(single.repositories), ["workspace/group/direct"])
        XCTAssertFalse(single.isGroup)
    }

    func testRefreshingAnEmptyGroupDoesNotFallBackToItsEnclosingRepository() async throws {
        let workspace = base.appendingPathComponent("workspace")
        let group = workspace.appendingPathComponent("group")
        try git(workspace, "worktree", "add", "-q", "group/direct", "-b", "direct")
        try git(workspace, "worktree", "remove", "group/direct")
        let refreshed = await Git.repositories(within: group, depth: 2)
        XCTAssertTrue(refreshed.isEmpty)
        let chosen = await Git.chosenRepository(for: group)
        XCTAssertEqual(chosen.map { names([$0]) }, ["workspace"])
    }

    /// A folder inside the repository that holds none of its own adds the repository, as choosing it would.
    func testAFolderInsideTheRepositoryAddsTheSame() async throws {
        let notes = base.appendingPathComponent("workspace/notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let found = await Git.repositories(for: notes)
        XCTAssertEqual(names(found), expected)
        let chosen = await Git.chosenRepository(for: notes)
        XCTAssertEqual(chosen.map { names([$0]) }, ["workspace"])
    }

    /// #111: a folder inside the repository that holds repositories of its own stands for those, as a plain folder
    /// does; the repository around it is not added.
    func testAFolderInsideTheRepositoryWithRepositoriesStandsForThose() async {
        let tools = base.appendingPathComponent("workspace/tools")
        let found = await Git.repositories(for: tools, depth: 3)
        XCTAssertEqual(names(found), ["workspace/tools/deep/thing"])
        let chosen = await Git.chosenRepository(for: tools, depth: 3)
        XCTAssertNil(chosen)
        let docs = await Git.repositories(for: base.appendingPathComponent("workspace/docs"))
        XCTAssertEqual(names(docs), ["workspace/docs/handbook"])
        // Too deep to find at the depth set: the repository it is in, as before.
        let shallow = await Git.chosenRepository(for: tools, depth: 1)
        XCTAssertEqual(shallow.map { names([$0]) }, ["workspace"])
        // The repository's own folder is still the repository.
        let own = await Git.chosenRepository(for: base.appendingPathComponent("workspace"))
        XCTAssertEqual(own.map { names([$0]) }, ["workspace"])
    }

    /// #110: a repository's submodules, once checked out, are listed under it like the repositories inside it; one
    /// not checked out is not.
    func testSubmodulesAreFound() async throws {
        let library = base.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try git(library, "init", "-q", "-b", "main")
        try Data("library\n".utf8).write(to: library.appendingPathComponent("README.md"))
        try git(library, "add", "-A")
        try git(library, "commit", "-q", "-m", "Library")
        let app = base.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try git(app, "init", "-q", "-b", "main")
        try git(app, "-c", "protocol.file.allow=always", "submodule", "add", "-q", library.path, "libs/core")
        try git(app, "-c", "protocol.file.allow=always", "submodule", "add", "-q", library.path, "libs/extra")
        try git(app, "commit", "-q", "-m", "Libraries")
        // Not checked out: as a fresh clone has it until `git submodule update --init`.
        try git(app, "submodule", "deinit", "-q", "-f", "libs/extra")
        let found = await Git.repositories(for: app)
        XCTAssertEqual(names(found), ["app", "app/libs/core"])
    }

    func testAPlainFolderLooksInsideTheRepositoriesItFinds() async {
        let found = await Git.repositories(for: base)
        XCTAssertEqual(names(found), expected)
    }

    /// #113: a window of a folder holding more repositories than a folder adds lists that many, and says some were
    /// left out.
    func testAFoldersWindowListsNoMoreThanAFolderAdds() {
        let most = Git.discoveryLimit
        let work = URL(fileURLWithPath: "/work")
        let many = SingleRepository(folder: work, roots: (0...most).map { work.appendingPathComponent("svc-\($0)") }, inRepository: false)
        XCTAssertEqual(many.listed.roots.count, most)
        XCTAssertEqual(many.listed.roots.first?.lastPathComponent, "svc-0")
        XCTAssertTrue(many.listed.cut)
        let few = SingleRepository(folder: work, roots: [work.appendingPathComponent("app")], inRepository: false)
        XCTAssertEqual(few.listed.roots.map(\.lastPathComponent), ["app"])
        XCTAssertFalse(few.listed.cut)
    }

    /// #113: a folder with more repositories than one adds gives the first ones, in name order, and says some were
    /// left out; none is said to be when they all fit.
    func testAFolderWithMoreRepositoriesThanOneAddsSaysSo() async throws {
        let services = base.appendingPathComponent("services")
        for name in ["svc-1", "svc-2", "svc-3", "svc-4", "svc-10"] {
            let url = services.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try git(url, "init", "-q", "-b", "main")
        }
        let some = await Git.discover(for: services, most: 3)
        XCTAssertEqual(some.repositories.map(\.lastPathComponent), ["svc-1", "svc-2", "svc-3"])
        XCTAssertTrue(some.cut)
        let all = await Git.discover(for: services, most: 5)
        XCTAssertEqual(all.repositories.count, 5)
        XCTAssertFalse(all.cut)
        let usual = await Git.discover(for: services)
        XCTAssertEqual(usual.repositories, all.repositories)
        XCTAssertFalse(usual.cut)
    }

    /// #113: many repositories refreshed together read their status a few at a time, and all get there.
    func testStatusesAreReadAFewAtATime() async {
        let turns = StatusTurns(most: 3)
        actor Count {
            var now = 0, most = 0, done = 0
            func enter() { now += 1; most = max(most, now) }
            func leave() { now -= 1; done += 1 }
        }
        let count = Count()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    await turns.take()
                    await count.enter()
                    try? await Task.sleep(nanoseconds: 2_000_000)
                    await count.leave()
                    await turns.giveBack()
                }
            }
        }
        let (most, done) = (await count.most, await count.done)
        XCTAssertEqual(done, 20)
        XCTAssertLessThanOrEqual(most, 3)
    }

    /// D#101: how far down a plain folder is searched is a setting, two levels unless changed.
    func testAPlainFolderIsSearchedAsDeepAsSet() async throws {
        for path in ["projects/a/one", "projects/b/c/two", "projects/d/e/f/g/three"] {
            let url = base.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try git(url, "init", "-q", "-b", "main")
        }
        let projects = base.appendingPathComponent("projects")
        let atDefault = await Git.repositories(for: projects)
        XCTAssertEqual(names(atDefault), ["projects/a/one"])
        let deeper = await Git.repositories(for: projects, depth: 3)
        XCTAssertEqual(names(deeper), ["projects/a/one", "projects/b/c/two"])
        let shallow = await Git.repositories(for: projects, depth: 1)
        XCTAssertEqual(names(shallow), [])
        let deep = await Git.repositories(for: projects, depth: 5)
        XCTAssertEqual(names(deep), ["projects/a/one", "projects/b/c/two", "projects/d/e/f/g/three"])
    }

    /// A setting out of range, from an older or a hand-edited preference, is the default.
    @MainActor func testTheSearchDepthSettingStaysInRange() {
        let defaults = ownDefaults()
        XCTAssertEqual(Settings(defaults: defaults).scanDepth, 2)
        defaults.set(6, forKey: "scanDepth")
        XCTAssertEqual(Settings(defaults: defaults).scanDepth, 6)
        defaults.set(40, forKey: "scanDepth")
        XCTAssertEqual(Settings(defaults: defaults).scanDepth, 2)
    }

    func testARepositoryWithNothingInsideIsAddedAlone() async {
        let found = await Git.repositories(for: base.appendingPathComponent("workspace/web"))
        XCTAssertEqual(names(found), ["workspace/web"])
    }

    /// Issue #7: a repository git refuses (here one it takes for another user's) says why, instead of "none there".
    func testARefusedRepositorySaysWhy() async throws {
        let workspace = base.appendingPathComponent("workspace")
        // Without the machine's own settings, where `safe.directory = *` would trust every folder.
        let empty = base.appendingPathComponent("empty.gitconfig")
        try Data().write(to: empty)
        let isolated = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": empty.path, "GIT_TEST_ASSUME_DIFFERENT_OWNER": "1"]
        let refused = await Git.refusal(at: workspace, environment: isolated)
        XCTAssertTrue(refused?.message.hasPrefix("detected dubious ownership") ?? false, "\(String(describing: refused))")
        XCTAssertEqual(refused?.trustCommand?.hasPrefix("git config --global --add safe.directory"), true)
        // A repository git takes, and a folder that is none, have nothing to explain.
        let fine = await Git.refusal(at: workspace)
        XCTAssertNil(fine)
        let plain = base.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let none = await Git.refusal(at: plain)
        XCTAssertNil(none)
        XCTAssertEqual(Git.parseRefusal("fatal: something else went wrong\n")?.message, "something else went wrong")
    }
}
