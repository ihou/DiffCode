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

    private func sidebarHeaderPoint(_ store: AppStore) throws -> CGPoint {
        let solution = try XCTUnwrap(store.currentLayoutSolution())
        let header = try XCTUnwrap(store.layoutHeaderRect(for: .sidebar, in: solution))
        return CGPoint(x: header.midX, y: header.minY + 10)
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

    /// A full-size content view can sit behind an AppKit toolbar. Exercise the window, not just the store.
    func testTitlebarGestureRoutingAndCancellation() throws {
        _ = NSApplication.shared
        let (library, added) = makeLibrary([layout("Review")])
        let store = makeStore(ownDefaults(), library: library, select: added[0].id)
        let window = LayoutWindow(contentRect: bounds, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "LayoutGestureTest")
        window.toolbarStyle = .unifiedCompact
        window.layoutStore = store
        store.window = window
        defer { store.window = nil; window.close(); store.closeDown() }
        let height = try XCTUnwrap(window.contentView).bounds.height
        let start = NSPoint(x: 185, y: height - 15)
        let end = NSPoint(x: 955, y: height / 2)
        let before = try XCTUnwrap(store.activeCustomLayout)
        func send(_ type: NSEvent.EventType, at point: NSPoint, flags: NSEvent.ModifierFlags = .option) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                       context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            window.sendEvent(event)
        }
        store.layoutModifierFlagsChanged(.option)
        XCTAssertTrue(window.canStartHeaderDrag(at: start, flags: .option))
        XCTAssertFalse(window.canStartHeaderDrag(at: start, flags: []))
        XCTAssertFalse(window.canStartHeaderDrag(at: start, flags: .shift))
        XCTAssertFalse(window.canStartHeaderDrag(at: end, flags: .option))
        XCTAssertFalse(window.canStartHeaderDrag(at: NSPoint(x: 185, y: height - 1), flags: .option))
        XCTAssertFalse(window.canStartHeaderDrag(at: NSPoint(x: 240, y: height - 15), flags: .option))
        for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            let view = try XCTUnwrap(window.standardWindowButton(button))
            let rect = view.convert(view.bounds, to: nil)
            XCTAssertFalse(window.canStartHeaderDrag(at: NSPoint(x: rect.midX, y: rect.midY), flags: .option))
        }

        try send(.leftMouseDown, at: start)
        try send(.leftMouseDragged, at: end)
        XCTAssertEqual(store.layoutFlow.drag?.region, .sidebar)
        XCTAssertEqual(store.layoutFlow.drag?.lifted, true)
        store.layoutModifierFlagsChanged([])
        store.layoutModifierFlagsChanged(.option)
        try send(.leftMouseDragged, at: end)
        try send(.leftMouseUp, at: end)
        XCTAssertNil(store.layoutFlow.drag)
        XCTAssertEqual(store.activeCustomLayout, before)

        // A release on the last mouse event also counts if no separate flagsChanged was delivered.
        try send(.leftMouseDown, at: start)
        try send(.leftMouseDragged, at: end)
        try send(.leftMouseUp, at: end, flags: [])
        XCTAssertNil(store.layoutFlow.drag)
        XCTAssertEqual(store.activeCustomLayout, before)
        guard store.activeCustomLayout == before else { return }

        try send(.leftMouseDown, at: start)
        try send(.leftMouseDragged, at: end)
        store.cancelLayoutGesture()
        // After focus loss there may be no matching mouse-up. The next press must work immediately.
        try send(.leftMouseDown, at: start)
        try send(.leftMouseDragged, at: end)
        try send(.leftMouseUp, at: end)
        XCTAssertNil(store.layoutFlow.drag)
        XCTAssertNotEqual(store.activeCustomLayout, before)
        let solution = try XCTUnwrap(store.currentLayoutSolution())
        XCTAssertGreaterThan(try XCTUnwrap(solution.rect(.sidebar)).minX, try XCTUnwrap(solution.rect(.viewer)).minX)
    }

    /// Dragging a header with the modifier held saves the moved layout at once, through the same plan operations as
    /// the editor, and the toast's undo puts the card back.
    func testQuickMoveSavesImmediatelyAndUndoRestoresTheCard() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        let before = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        let start = try sidebarHeaderPoint(store)
        let beforeSolution = try XCTUnwrap(store.currentLayoutSolution())
        let oldSidebar = try XCTUnwrap(beforeSolution.rect(.sidebar))
        XCTAssertEqual(oldSidebar.width, 240, accuracy: 1)

        store.layoutModifierFlagsChanged([.option])
        store.layoutMouseMoved(to: start)
        XCTAssertEqual(store.layoutFlow.quickHover, .sidebar)
        store.layoutMouseDown(at: start)
        XCTAssertEqual(store.layoutFlow.drag?.mode, .quick)
        XCTAssertEqual(store.layoutFlow.drag?.lifted, false)

        // A tiny move stays below the threshold and changes nothing yet.
        store.layoutMouseDragged(to: CGPoint(x: start.x + 2, y: start.y))
        XCTAssertEqual(store.layoutFlow.drag?.lifted, false)
        XCTAssertEqual(store.layoutDisplayPlan, store.effectivePlan(before.plan, folded: before.graphFolded))

        // Lifting fills the sidebar's room with the diff at once.
        let liftedPoint = CGPoint(x: start.x + 30, y: start.y)
        store.layoutMouseDragged(to: liftedPoint)
        let drag = try XCTUnwrap(store.layoutFlow.drag)
        XCTAssertTrue(drag.lifted)
        XCTAssertEqual(drag.region, .sidebar)
        XCTAssertEqual(drag.livePlan, drag.originalPlan.removing(.sidebar, shown: store.shownRegions,
                                                                   in: store.layoutBounds).plan)
        XCTAssertNotNil(drag.lift)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), before, "lifting alone saves nothing")

        // Dropping on the right half of the diff is valid: the sidebar keeps its width and moves to the right.
        let liveSolution = try XCTUnwrap(store.currentLayoutSolution())
        let liveViewer = try XCTUnwrap(liveSolution.rect(.viewer))
        let drop = WindowLayout.sidePoint(in: liveViewer, side: .right)
        store.layoutMouseDragged(to: drop)
        let aimed = try XCTUnwrap(store.layoutFlow.drag)
        XCTAssertEqual(aimed.target, .viewer)
        XCTAssertEqual(aimed.side, .right)
        XCTAssertTrue(aimed.valid)
        XCTAssertNotNil(aimed.candidate)
        XCTAssertEqual(aimed.pointer, drop)

        store.layoutMouseUp(at: drop)
        XCTAssertNil(store.layoutFlow.drag, "the drag ends on mouse up")
        let moved = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        XCTAssertNotEqual(moved.plan, before.plan)
        let movedSolution = try XCTUnwrap(store.currentLayoutSolution())
        let movedSidebar = try XCTUnwrap(movedSolution.rect(.sidebar))
        let movedViewer = try XCTUnwrap(movedSolution.rect(.viewer))
        XCTAssertGreaterThan(movedSidebar.minX, movedViewer.minX, "the sidebar is right of the diff now")
        XCTAssertEqual(movedSidebar.width, 240, accuracy: 1, "same-axis move keeps its width")
        XCTAssertEqual(movedSidebar.height, bounds.height, accuracy: 1)
        XCTAssertEqual(movedViewer.width + movedSidebar.width + 1, bounds.width, accuracy: 1)

        // Saved at once: a fresh Settings reading the same defaults sees the moved card.
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id)?.plan, moved.plan)
        let undo = try XCTUnwrap(store.layoutFlow.quickUndo)
        XCTAssertEqual(undo.layoutID, id)
        XCTAssertEqual(undo.previous, before)
        XCTAssertTrue(store.layoutFlow.quickToastActive)
        XCTAssertEqual(store.toastAction?.title, L("Undo", "撤销"))
        XCTAssertNotNil(store.toast)
        XCTAssertFalse(store.layoutFlow.drag?.lifted ?? false)
        XCTAssertTrue(store.layoutFlow.modifierHeld, "the key is still down, ready for another drag")

        store.undoQuickLayoutMove()
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), before)
        XCTAssertEqual(store.layoutDisplayPlan, store.effectivePlan(before.plan, folded: before.graphFolded))
        XCTAssertNil(store.layoutFlow.quickUndo)
        XCTAssertFalse(store.layoutFlow.quickToastActive)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), before, "the undo is saved too")
        store.layoutModifierFlagsChanged([])
    }

    /// Letting the quick modifier up cancels a drag in the air and puts the panel back; the later mouse up does not
    /// save anything. Escape and the window losing focus use the same cancellation.
    func testReleasingTheModifierOrEscapeCancelsAQuickDrag() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        let before = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        let start = try sidebarHeaderPoint(store)

        func beginDragAndAim() throws -> CGPoint {
            store.layoutModifierFlagsChanged([.option])
            store.layoutMouseMoved(to: start)
            store.layoutMouseDown(at: start)
            store.layoutMouseDragged(to: CGPoint(x: start.x + 30, y: start.y))
            let live = try XCTUnwrap(store.currentLayoutSolution())
            let viewer = try XCTUnwrap(live.rect(.viewer))
            let drop = WindowLayout.sidePoint(in: viewer, side: .right)
            store.layoutMouseDragged(to: drop)
            let drag = try XCTUnwrap(store.layoutFlow.drag)
            XCTAssertTrue(drag.lifted && drag.valid && drag.target == .viewer)
            return drop
        }

        let drop = try beginDragAndAim()
        store.layoutModifierFlagsChanged([])
        XCTAssertNil(store.layoutFlow.drag, "releasing the modifier cancels the drag")
        XCTAssertFalse(store.layoutFlow.modifierHeld)
        store.layoutMouseUp(at: drop)
        XCTAssertNil(store.layoutFlow.quickUndo)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), before)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), before)
        XCTAssertNil(store.toastAction)

        let dropAgain = try beginDragAndAim()
        store.cancelLayoutGesture()
        XCTAssertNil(store.layoutFlow.drag)
        XCTAssertFalse(store.layoutFlow.modifierHeld)
        store.layoutMouseUp(at: dropAgain)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), before)
        XCTAssertNil(store.layoutFlow.quickUndo)

        // Releasing the mouse over nothing/outside clears the target and restores the panel.
        store.layoutModifierFlagsChanged([.option])
        store.layoutMouseMoved(to: start)
        store.layoutMouseDown(at: start)
        store.layoutMouseDragged(to: CGPoint(x: start.x + 30, y: start.y))
        store.layoutMouseDragged(to: CGPoint(x: -20, y: -20))
        XCTAssertEqual(store.layoutFlow.drag?.target, nil)
        XCTAssertEqual(store.layoutFlow.drag?.valid, false)
        store.layoutMouseUp(at: CGPoint(x: -20, y: -20))
        XCTAssertNil(store.layoutFlow.drag)
        XCTAssertNil(store.layoutFlow.quickUndo)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), before)
        store.layoutModifierFlagsChanged([])
    }

    /// A placement that cannot fit is marked refused while the pointer is over that half, and releasing there leaves
    /// the saved layout alone.
    func testAnImpossibleQuickDropIsRefusedAndDoesNotSave() throws {
        let defaults = ownDefaults()
        let source = layout("Small")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let small = CGRect(x: 0, y: 0, width: 300, height: 300)
        let store = makeStore(defaults, bounds: small, library: library, select: id)
        defer { store.closeDown() }
        let before = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        let start = try sidebarHeaderPoint(store)
        store.layoutModifierFlagsChanged([.option])
        store.layoutMouseMoved(to: start)
        store.layoutMouseDown(at: start)
        store.layoutMouseDragged(to: CGPoint(x: start.x + 30, y: start.y))
        let live = try XCTUnwrap(store.currentLayoutSolution())
        let viewer = try XCTUnwrap(live.rect(.viewer))
        let drop = WindowLayout.sidePoint(in: viewer, side: .right)
        store.layoutMouseDragged(to: drop)
        let drag = try XCTUnwrap(store.layoutFlow.drag)
        XCTAssertEqual(drag.target, .viewer)
        XCTAssertEqual(drag.side, .right)
        XCTAssertFalse(drag.valid)
        XCTAssertNil(drag.candidate)
        store.layoutMouseUp(at: drop)
        XCTAssertNil(store.layoutFlow.drag)
        XCTAssertNil(store.layoutFlow.quickUndo)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), before, "a refused drop changes nothing")
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), before)
        store.layoutModifierFlagsChanged([])
    }

    /// Outside the editor a custom divider drag follows the pointer, saves when released, and Escape during the
    /// drag puts the saved boundary back without writing anything.
    func testQuickDividerDragSavesOnReleaseAndEscapeRestores() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        let saved = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        func sidebarDivider() throws -> WindowLayout.Divider {
            let solution = try XCTUnwrap(store.currentLayoutSolution())
            return try XCTUnwrap(solution.dividers.first { $0.key == .sidebarWidth })
        }
        let first = try sidebarDivider()
        XCTAssertEqual(first.length, 240, accuracy: 1)

        store.layoutDividerDragged(first, translation: 45)
        XCTAssertNotNil(store.layoutFlow.dividerDrag)
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 285, accuracy: 1)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), saved, "not written while the line is held")
        store.cancelLayoutGesture()
        // Still the same press: trailing movements and the release must not save a resize.
        store.layoutDividerDragged(first, translation: 65)
        store.layoutDividerDragged(first, translation: nil)
        XCTAssertNil(store.layoutFlow.dividerDrag)
        XCTAssertFalse(store.isEditingLayout)
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 240, accuracy: 1)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), saved)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), saved)

        let second = try sidebarDivider()
        store.layoutDividerDragged(second, translation: 30)
        store.layoutDividerDragged(second, translation: 30)
        store.layoutDividerDragged(second, translation: nil)
        XCTAssertNil(store.layoutFlow.dividerDrag)
        let moved = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 270, accuracy: 1)
        XCTAssertNotEqual(moved.plan, saved.plan)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), moved, "released drag is saved at once")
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
