import XCTest
@testable import DifKit

/// The projects as tabs (#64): what each tab holds, where a click on it goes, and what its × takes away and gives back.
final class ProjectTabsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tabs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A window of one folder's repositories: it keeps the user's list and settings as they are.
    @MainActor private func store(_ names: [String]) throws -> AppStore {
        let store = AppStore(single: SingleRepository(folder: folder, roots: [], inRepository: false))
        store.projects = try names.map { name in
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return Project(url: url)
        }
        return store
    }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).projectKey }

    @MainActor func testATabHoldsATopLevelProjectOrAGroupWithWhatIsUnderIt() throws {
        let store = try store(["shop", "shop/plugins/payments", "billing", "tools/cli", "tools/linter", "mobile"])
        store.projectGroups = [path("tools")]
        store.setAside(path("mobile"), true)
        let tabs = store.projectTabs
        XCTAssertEqual(tabs.map(\.key), [path("shop"), path("billing"), path("tools"), path("mobile")])
        XCTAssertEqual(tabs[0].projects.map(\.key), [path("shop"), path("shop/plugins/payments")], "the repository inside goes with its tab")
        guard case .group(_, let members) = tabs[2].kind else { return XCTFail("tools is a group") }
        XCTAssertEqual(members.count, 2)
        XCTAssertEqual(tabs.map(\.aside), [false, false, false, true])
        XCTAssertEqual(store.tabKey(of: store.projects[1]), path("shop"))
        XCTAssertEqual(store.tabKey(of: store.projects[4]), path("tools"))
        XCTAssertEqual(store.tabLines(path("shop")).count, 2)
        XCTAssertEqual(store.tabLines(path("tools")).count, 3, "the group and its two repositories")
    }

    @MainActor func testATabGoesBackToTheProjectLastOnScreenInIt() throws {
        let store = try store(["shop", "shop/plugins/payments", "billing"])
        store.select(store.projects[1])
        XCTAssertEqual(store.activeTab, path("shop"))
        store.pickTab(path("billing"))
        XCTAssertEqual(store.currentProject?.key, path("billing"))
        store.pickTab(path("shop"))
        XCTAssertEqual(store.currentProject?.key, path("shop/plugins/payments"), "the repository inside shop, not shop itself")
    }

    @MainActor func testTheKeysStepThroughTheTabsInTheRowAndGoRound() throws {
        let store = try store(["shop", "billing", "docs", "mobile"])
        store.setAside(path("mobile"), true)
        store.select(store.projects[0])
        store.selectTab(offset: 1)
        XCTAssertEqual(store.activeTab, path("billing"))
        store.selectTab(offset: 1)
        store.selectTab(offset: 1)
        XCTAssertEqual(store.activeTab, path("shop"), "from the last round to the first, past the less used")
        store.selectTab(offset: -1)
        XCTAssertEqual(store.activeTab, path("docs"))
        // One set aside is in the row, at its end, while it is on screen.
        store.select(store.projects[3])
        store.selectTab(offset: 1)
        XCTAssertEqual(store.activeTab, path("shop"))
        // A window of one folder keeps its list: the keys go on to the view with the keyboard.
        XCTAssertEqual(store.commands.first { $0.id == "nav.nextTab" }?.isEnabled?(), false)
    }

    @MainActor func testClosingATabShowsTheNextOneAndUndoPutsItAllBack() throws {
        let store = try store(["shop", "billing", "shop/plugins/payments", "docs"])
        store.select(store.projects[0])
        store.closeTab(path("shop"))
        XCTAssertEqual(store.projects.map(\.key), [path("billing"), path("docs")], "no tab of its own for payments")
        XCTAssertEqual(store.currentProject?.key, path("billing"), "the tab after it")
        XCTAssertEqual(store.toast, L("Removed shop and the 1 repository in it from \(appName)", "已从 \(appName) 中移除 shop 和里面的 1 个仓库"))
        store.toastAction?.handler()
        XCTAssertEqual(store.projects.map(\.key), [path("shop"), path("billing"), path("shop/plugins/payments"), path("docs")])
        XCTAssertEqual(store.currentProject?.key, path("shop"))
    }
}
