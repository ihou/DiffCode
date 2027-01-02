import AppKit
import XCTest
@testable import DifKit

/// The window's side of custom layouts: creating and editing cards, visibility, quick and full drags, divider drags,
/// deleting with its notice, and what is saved before and after Done.
@MainActor
final class CustomLayoutStoreTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
    private let twoPanels: Set<WindowLayout.Region> = [.list, .terminal, .graph]

    private func standardPlan() -> WindowLayout.Plan {
        WindowLayout.plan(for: .standard, sizes: WindowLayout.Sizes())
    }

    private func layout(_ name: String, plan: WindowLayout.Plan? = nil,
                        hidden: Set<WindowLayout.Region>? = nil,
                        folded: Bool = false) -> WindowLayout.CustomLayout {
        WindowLayout.CustomLayout(id: "", name: name, plan: plan ?? standardPlan(),
                                 hidden: hidden ?? twoPanels, graphFolded: folded)
    }

    private func makeLibrary(_ items: [WindowLayout.CustomLayout], active: String? = nil,
                             lastPreset: WindowLayout.Preset? = nil) -> (WindowLayout.LayoutLibrary, [WindowLayout.CustomLayout]) {
        var library = WindowLayout.LayoutLibrary()
        var added: [WindowLayout.CustomLayout] = []
        for item in items {
            let made = library.add(name: item.name, plan: item.plan, hidden: item.hidden,
                                   graphFolded: item.graphFolded)!
            added.append(made)
        }
        library.activeID = active
        library.lastPreset = lastPreset
        return (library, added)
    }

    /// A store with its own preferences, an active custom layout showing the sidebar and the diff, and a fixed
    /// workspace size.
    private func makeStore(_ defaults: UserDefaults, bounds customBounds: CGRect? = nil,
                           library: WindowLayout.LayoutLibrary = WindowLayout.LayoutLibrary(),
                           select id: String? = nil) -> AppStore {
        let settings = Settings(defaults: defaults)
        settings.layoutLibrary = library
        let store = AppStore(settings: settings)
        store.titlebarHeight = 38
        store.setLayoutBounds(customBounds ?? bounds)
        if let id { store.selectCustomLayout(id) }
        return store
    }

    private func reloaded(_ defaults: UserDefaults) -> Settings { Settings(defaults: defaults) }

    private func currentPlan(_ store: AppStore, _ id: String) -> WindowLayout.Plan? {
        store.settings.layoutLibrary.layout(id)?.plan
    }

    private func sized() -> WindowLayout.Sizes {
        var sizes = WindowLayout.Sizes()
        sizes[.sidebarWidth] = 260
        sizes[.graphHeight] = 300
        return sizes
    }

    /// Each card remembers its own visibility and folded graph; switching restores them, and the built-in plans keep
    /// their own hidden set separately.
    func testSwitchingCardsRestoresEachCardsVisibilityAndPreservesPresetStyle() throws {
        let defaults = ownDefaults()
        let a = layout("A", hidden: [.sidebar, .list, .terminal, .graph])
        let b = layout("B", hidden: [.list, .terminal, .graph])
        let planB = WindowLayout.plan(for: .standard, sizes: WindowLayout.Sizes()).settingGraphLength(180)
        var bFolded = b
        bFolded.plan = planB
        bFolded.graphFolded = true
        let (library, added) = makeLibrary([a, bFolded])
        let store = makeStore(defaults, library: library, select: added[1].id)
        defer { store.closeDown() }

        XCTAssertTrue(store.sidebarVisible)
        XCTAssertTrue(store.viewerVisible)
        XCTAssertFalse(store.listVisible)
        XCTAssertEqual(store.settings.graphFolded, true)
        XCTAssertEqual(store.activeCustomLayout?.id, added[1].id)
        XCTAssertEqual(store.settings.layoutLibrary.lastPreset, .standard)

        store.selectCustomLayout(added[0].id)
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertTrue(store.viewerVisible)
        XCTAssertEqual(store.settings.graphFolded, false)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.activeLayout?.id, added[0].id)

        store.selectCustomLayout(added[1].id)
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertEqual(store.settings.graphFolded, true)
        XCTAssertEqual(store.settings.layoutLibrary.activeLayout?.plan, planB)
        XCTAssertEqual(store.settings.layoutLibrary.activeLayout?.graphFolded, true)

        store.selectPresetLayout(.standard)
        XCTAssertNil(store.settings.layoutLibrary.activeID)
        XCTAssertEqual(store.settings.layout, .standard)
        XCTAssertEqual(store.settings.layoutLibrary.lastPreset, .standard)
        XCTAssertTrue(store.sidebarVisible, "the built-in hidden set is its own, not B's")
        XCTAssertFalse(store.settings.presetHiddenRegions.contains(.sidebar))
        XCTAssertEqual(store.settings.presetHiddenRegions, [.graph, .terminal])

        // Picking the card again restores its hidden sidebar and folded graph.
        store.selectCustomLayout(added[0].id)
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertEqual(store.settings.graphFolded, false)
        XCTAssertEqual(store.settings.layout, .standard, "the preset waited for a later fallback")
        XCTAssertEqual(reloaded(defaults).layoutLibrary.activeID, added[0].id)
    }

    /// The custom card's folded graph and the built-in plans' folded state are kept apart: folding while a custom
    /// layout is active does not leak into a preset, and switching cards restores each one's own fold.
    func testCustomAndPresetGraphFoldStateStaySeparate() throws {
        let defaults = ownDefaults()
        let plan = WindowLayout.plan(for: .standard, sizes: WindowLayout.Sizes())
        var source = layout("Graph", plan: plan, hidden: [.list, .terminal], folded: false)
        source.plan = plan.settingGraphLength(333)
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        XCTAssertTrue(store.canFoldGraph)
        XCTAssertFalse(store.settings.graphFolded)
        XCTAssertFalse(store.settings.presetGraphFolded)

        store.setGraphFolded(true)
        XCTAssertTrue(store.settings.graphFolded)
        XCTAssertTrue(store.settings.layoutLibrary.layout(id)?.graphFolded == true)
        XCTAssertFalse(store.settings.presetGraphFolded, "the built-in plans' fold choice is untouched")
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id)?.graphFolded, true)
        XCTAssertEqual(reloaded(defaults).presetGraphFolded, false)

        store.selectPresetLayout(.standard)
        XCTAssertFalse(store.settings.graphFolded, "a built-in layout starts with its own unfolded state")
        store.selectCustomLayout(id)
        XCTAssertTrue(store.settings.graphFolded, "the card comes back folded")
        XCTAssertEqual(store.settings.layoutLibrary.layout(id)?.plan.graphFixedLength, 333,
                       "its unfolded graph height survived")

        store.setGraphFolded(false)
        XCTAssertFalse(store.settings.layoutLibrary.layout(id)?.graphFolded ?? true)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id)?.graphFolded, false)
    }

    /// Shrinking the window squeezes the panels for the moment without touching the card's saved lengths; growing it
    /// back restores them.
    func testWindowResizeSqueezesWithoutChangingSavedSizes() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        let saved = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        let before = try XCTUnwrap(store.currentLayoutSolution())
        XCTAssertEqual(try XCTUnwrap(before.rect(.sidebar)).width, 240, accuracy: 1)

        let small = CGRect(x: 0, y: 0, width: 330, height: 260)
        store.setLayoutBounds(small)
        let squeezed = try XCTUnwrap(store.currentLayoutSolution())
        let sidebar = try XCTUnwrap(squeezed.rect(.sidebar))
        let viewer = try XCTUnwrap(squeezed.rect(.viewer))
        XCTAssertLessThan(sidebar.width, 240, "the narrow window shares the room for now")
        XCTAssertGreaterThan(sidebar.width, 0)
        XCTAssertGreaterThan(viewer.width, 0)
        XCTAssertEqual(sidebar.maxX + 1, viewer.minX, accuracy: 1)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), saved, "the card's saved sizes are untouched")
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), saved)

        store.setLayoutBounds(bounds)
        let restored = try XCTUnwrap(store.currentLayoutSolution())
        XCTAssertEqual(try XCTUnwrap(restored.rect(.sidebar)).width, 240, accuracy: 1,
                       "growing back restores the preferred width")
        XCTAssertEqual(restored, before)
    }

    /// The layout that was active at launch comes back with its visibility and folded graph, and no transient edit or
    /// drag state is ever restored.
    func testLaunchRestoresActiveCustomStyleButNoTransientState() throws {
        let defaults = ownDefaults()
        var source = layout("Launch", hidden: [.sidebar, .list, .terminal, .graph], folded: true)
        source.plan.setFixedLength(at: [], child: 0, to: 288)
        var library = WindowLayout.LayoutLibrary()
        let saved = try XCTUnwrap(library.add(name: source.name, plan: source.plan, hidden: source.hidden,
                                              graphFolded: source.graphFolded))
        library.activeID = saved.id
        defaults.set(try JSONEncoder().encode(library), forKey: "layoutLibrary")
        defaults.set("listRight", forKey: "layout")
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.layoutLibrary.activeLayout?.id, saved.id)
        XCTAssertFalse(settings.sidebarVisible)
        XCTAssertTrue(settings.viewerVisible)
        XCTAssertTrue(settings.graphFolded)

        let store = AppStore(settings: settings)
        store.setLayoutBounds(bounds)
        defer { store.closeDown() }
        XCTAssertEqual(store.activeCustomLayout?.id, saved.id)
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertTrue(store.viewerVisible)
        XCTAssertFalse(store.isEditingLayout)
        XCTAssertNil(store.layoutFlow.editor)
        XCTAssertNil(store.layoutFlow.drag)
        XCTAssertNil(store.layoutFlow.dividerDrag)
        XCTAssertFalse(store.layoutFlow.hasDeletedNotice)
        XCTAssertEqual(store.settings.layout, .listRight)
        XCTAssertEqual(store.currentLayoutSolution()?.rect(.sidebar), nil, "the hidden sidebar stays hidden")
        XCTAssertNotNil(store.currentLayoutSolution()?.rect(.viewer))
    }
}
