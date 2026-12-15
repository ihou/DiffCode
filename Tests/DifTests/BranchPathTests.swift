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

    func testParseRecentCheckoutsDeduplicatesAndIgnoresNonCheckouts() {
        let log = """
        commit: add recent branches
        checkout: moving from develop to main
        checkout: moving from feature/team/alpha to develop
        checkout: moving from master to refs/heads/feature/team/alpha
        checkout: moving from dev to main
        merge feature/x: Fast-forward
        checkout: moving from main to 1a2b3c4d
        """
        let parsed = Git.parseRecentCheckouts(Data(log.utf8))
        XCTAssertEqual(parsed, ["main", "develop", "feature/team/alpha", "1a2b3c4d"])
    }

    @MainActor
    func testRecentBranchesSectionFiltersExistingCapsAtFiveAndSupportsPullTarget() {
        let model = GitGraphModel()
        var tracked = ref("develop")
        tracked.upstream = "origin/develop"
        model.refs = [
            ref("main", head: true),
            tracked,
            ref("feature/team/alpha"),
            ref("feature/team/beta"),
            ref("release/v1"),
            ref("release/v2"),
            ref("origin/main", kind: .remote),
        ]
        model.recentCheckouts = [
            "main",
            "deleted-branch",
            "1a2b3c4d",
            "develop",
            "feature/team/alpha",
            "feature/team/beta",
            "release/v1",
            "release/v2",
        ]
        let rows = model.branchRows
        XCTAssertEqual(rows[0].id, "scope:all")
        XCTAssertEqual(rows[1].id, "section:recent")
        let recentRows = rows.filter { $0.id.hasPrefix("recent:ref:") }
        XCTAssertEqual(recentRows.map(\.id), [
            "recent:ref:refs/heads/main",
            "recent:ref:refs/heads/develop",
            "recent:ref:refs/heads/feature/team/alpha",
            "recent:ref:refs/heads/feature/team/beta",
            "recent:ref:refs/heads/release/v1",
        ])
        XCTAssertTrue(recentRows.allSatisfy(\.fullName))

        // Selecting a branch in Recent still resolves pullTarget.
        model.pick(recentRows[1])
        XCTAssertEqual(model.pullTarget?.name, "refs/heads/develop")

        // Collapsing Recent hides its rows, and filtering re-expands matching ones.
        model.pick(rows[1])
        XCTAssertFalse(model.branchRows.contains { $0.id.hasPrefix("recent:ref:") })
        model.branchFilter = "beta"
        XCTAssertEqual(model.branchRows.filter { $0.id.hasPrefix("recent:ref:") }.map(\.id), ["recent:ref:refs/heads/feature/team/beta"])
        model.branchFilter = ""
        XCTAssertFalse(model.branchRows.contains { $0.id.hasPrefix("recent:ref:") })
    }

    @MainActor
    func testBranchDateFormatSupportsEnglishAndChinese() {
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 10, minute: 30))!
        let target = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 17, minute: 30))!
        let threeDaysAgo = now.addingTimeInterval(-3 * 86400)
        let justNow = now.addingTimeInterval(-20)

        XCTAssertEqual(BranchDateFormat.exact(target, chinese: false, timeZone: tz), "Dec 1, 2026 17:30")
        XCTAssertEqual(BranchDateFormat.exact(target, chinese: true, timeZone: tz), "2026年12月1日 17:30")
        XCTAssertEqual(BranchDateFormat.relative(justNow, now: now, chinese: false), "just now")
        XCTAssertEqual(BranchDateFormat.relative(justNow, now: now, chinese: true), "刚刚")
        XCTAssertEqual(BranchDateFormat.relative(target, now: now, chinese: false), "last week")
        XCTAssertEqual(BranchDateFormat.relative(target, now: now, chinese: true), "上周")
        XCTAssertEqual(BranchDateFormat.relative(threeDaysAgo, now: now, chinese: false), "3 days ago")
        XCTAssertEqual(BranchDateFormat.relative(threeDaysAgo, now: now, chinese: true), "3天前")
        XCTAssertEqual(BranchDateFormat.relative(Date(timeIntervalSince1970: 0), now: now, chinese: false), "")
        XCTAssertEqual(BranchDateFormat.exact(Date(timeIntervalSince1970: 0), chinese: true, timeZone: tz), "")
    }
}
