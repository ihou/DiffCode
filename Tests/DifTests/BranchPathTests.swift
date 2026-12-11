import XCTest
@testable import DifKit

final class BranchPathTests: XCTestCase {
    private func ref(_ path: String, kind: GitRef.Kind = .local, head: Bool = false) -> GitRef {
        let namespace = kind == .local ? "heads" : kind == .remote ? "remotes" : "tags"
        return GitRef(name: "refs/\(namespace)/\(path)", shortName: path, kind: kind,
                      target: "abc", isHead: head, date: Date())
    }

    @MainActor
    func testIdeaOrderingAndNaturalNamesIgnoreGitDateOrder() {
        let model = GitGraphModel()
        model.refs = [ref("task10"), ref("release/v1"), ref("zeta"), ref("main"), ref("task2"), ref("feature/task10"), ref("develop", head: true), ref("feature/task2")]
        model.toggleFavorite(model.refs[2])
        let expected = ["scope:all", "section:local", "ref:refs/heads/develop", "ref:refs/heads/main", "ref:refs/heads/zeta", "group:local:feature", "group:local:release", "ref:refs/heads/task2", "ref:refs/heads/task10"]
        XCTAssertEqual(model.branchRows.map(\.id), expected)
        model.refs.reverse()
        XCTAssertEqual(model.branchRows.map(\.id), expected)
        model.expandedPaths.insert("local:feature")
        XCTAssertEqual(model.branchRows.filter { $0.id.hasPrefix("ref:refs/heads/feature/") }.map(\.id), ["ref:refs/heads/feature/task2", "ref:refs/heads/feature/task10"])
        let main = model.refs.first { $0.name == "refs/heads/main" }!
        let scope = model.scope
        model.toggleFavorite(main)
        XCTAssertFalse(model.isFavorite(main))
        XCTAssertEqual(model.scope, scope)
        XCTAssertGreaterThan(model.branchRows.firstIndex { $0.id == "ref:refs/heads/main" }!, model.branchRows.firstIndex { $0.id == "group:local:release" }!)
    }

    @MainActor
    func testRemoteIndentationAndDefaultExpansion() {
        let model = GitGraphModel()
        model.refs = [ref("origin/main", kind: .remote), ref("origin/feature/task", kind: .remote), ref("upstream/main", kind: .remote)]
        for (id, depth) in [("section:remote", 0), ("group:remote:origin", 1), ("group:remote:upstream", 1), ("group:remote:origin/feature", 2), ("ref:refs/remotes/origin/main", 2)] {
            XCTAssertEqual(model.branchRows.first { $0.id == id }?.depth, depth)
        }
        XCTAssertFalse(model.branchRows.contains { $0.id == "ref:refs/remotes/origin/feature/task" })
        let origin = model.branchRows.first { $0.id == "group:remote:origin" }!
        XCTAssertFalse(origin.isSelectable)
        model.pick(origin)
        let original = model.refs
        model.refs = original
        XCTAssertFalse(model.branchRows.contains { $0.id == "ref:refs/remotes/origin/main" })
        model.branchFilter = "ORIGIN/MAIN"
        XCTAssertTrue(model.branchRows.contains { $0.id == "ref:refs/remotes/origin/main" })
        model.branchFilter = ""
        XCTAssertFalse(model.branchRows.contains { $0.id == "ref:refs/remotes/origin/main" })
    }

    @MainActor
    func testHeadPathsCountsAndSearchPreserveManualCollapse() {
        let model = GitGraphModel()
        model.refs = [ref("feature/team/task", head: true), ref("release/2026/v1"), ref("release/2025/v2")]
        XCTAssertEqual(model.branchRows.first { $0.id == "ref:refs/heads/feature/team/task" }?.depth, 2)
        let release = model.branchRows.first { $0.id == "group:local:release" }!
        XCTAssertEqual(release.kind, .group(key: "local:release", title: "release", count: 2, expanded: false))
        model.pick(model.branchRows.first { $0.id == "group:local:feature" }!)
        let original = model.refs
        model.refs = original
        XCTAssertFalse(model.expandedPaths.contains("local:feature"))
        model.branchFilter = "task"
        XCTAssertEqual(model.branchRows.last?.id, "ref:refs/heads/feature/team/task")
        model.branchFilter = ""
        XCTAssertFalse(model.branchRows.contains { $0.id == "ref:refs/heads/feature/team/task" })
        model.refs = [ref("new/task", head: true)]
        XCTAssertTrue(model.expandedPaths.contains("local:new"))
    }

    @MainActor
    func testDisambiguatedShortNamesAndFavoriteIdentity() {
        let model = GitGraphModel()
        var local = ref("release/2026/v1", head: true)
        local.shortName = "heads/release/2026/v1"
        var tag = ref("release/2026/v1", kind: .tag)
        tag.shortName = "tags/release/2026/v1"
        model.refs = [local, tag]
        model.toggleFavorite(local)
        XCTAssertFalse(model.isFavorite(tag))
        model.branchFilter = "v1"
        XCTAssertTrue(model.branchRows.contains { $0.id == "group:local:release/2026" })
        XCTAssertTrue(model.branchRows.contains { $0.id == "group:tags:release/2026" })
        XCTAssertEqual(model.branchRows.filter { if case .ref = $0.kind { return true }; return false }.count, 2)
        for name in ["main", "master"] {
            XCTAssertTrue(model.isFavorite(ref(name)))
            XCTAssertTrue(model.isFavorite(ref("origin/" + name, kind: .remote)))
            XCTAssertFalse(model.isFavorite(ref("feature/" + name)))
            XCTAssertFalse(model.isFavorite(ref(name, kind: .tag)))
        }
    }

    @MainActor
    func testFavoriteSettingsRoundTripPerRepository() {
        let suite = "DifTests.branchFavorites." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        settings.branchFavorites = ["/tmp/项目 = one": ["refs/heads/main": false, "refs/heads/task": true], "ssh://user@host/repo": ["refs/heads/main": true]]
        settings.save()
        XCTAssertEqual(Settings(defaults: defaults).branchFavorites, settings.branchFavorites)
    }

    @MainActor
    func testReopeningKeepsPathsAndSwitchingRepositoryResetsThem() {
        let model = GitGraphModel()
        let first = Project(url: URL(fileURLWithPath: "/tmp/diffcode-path-test-first"))
        model.prepare(for: first)
        model.expandedPaths = ["local:feature"]
        model.prepare(for: first)
        XCTAssertEqual(model.expandedPaths, ["local:feature"])
        model.prepare(for: Project(url: URL(fileURLWithPath: "/tmp/diffcode-path-test-second")))
        XCTAssertEqual(model.expandedPaths, ["remote:origin"])
        XCTAssertEqual(model.collapsedSections, ["tags"])
    }
}
