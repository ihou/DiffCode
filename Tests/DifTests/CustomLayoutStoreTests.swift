import AppKit
import XCTest
@testable import DifKit

/// The window's side of custom layouts: creating and editing cards, visibility, panel drags, divider drags, deleting
/// with its notice, and what is saved before and after Done.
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

    // MARK: Creating and visibility

    /// A new layout starts as a copy of what is on screen, makes no card until Done, and Cancel puts the previous
    /// visibility back without leaving a draft behind.
    func testNewLayoutIsOnlyCreatedOnDoneAndCancelLeavesNoCard() throws {
        let defaults = ownDefaults()
        let store = makeStore(defaults)
        defer { store.closeDown() }
        let expectedPlan = WindowLayout.plan(for: store.settings.layout, sizes: store.settings.layoutPlanSizes)

        XCTAssertTrue(store.startNewCustomLayout())
        XCTAssertTrue(store.isEditingLayout)
        XCTAssertEqual(store.layoutFlow.editor?.isNew, true)
        XCTAssertEqual(store.layoutFlow.editor?.draft.plan, expectedPlan, "the new draft inherits the current plan")
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden, store.settings.presetHiddenRegions,
                       "and the visibility it had")
        XCTAssertTrue(store.settings.layoutLibrary.layouts.isEmpty, "nothing is saved while it is a draft")

        // Name typing is part of the draft, not the layout undo history.
        store.setLayoutEditName("  Review of a very long layout name ")
        let shortened = try XCTUnwrap(store.layoutFlow.editor?.draft.name)
        XCTAssertEqual(shortened.count, WindowLayout.LayoutLibrary.nameLimit)
        store.setLayoutEditName("Review")

        // Hiding a panel is one undo step; the last available panel cannot be hidden.
        store.editToggleRegion(.sidebar)
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden.contains(.sidebar), true)
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 1)
        XCTAssertFalse(store.canHideRegionInEdit(.viewer))
        store.editToggleRegion(.viewer)
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden.contains(.viewer), false,
                       "viewer stays because the sidebar is already hidden")
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 1, "a refused toggle records no step")
        XCTAssertEqual(store.layoutFlow.editNotice, nil)
        // List and terminal are unavailable without a project; they explain why and do not enter the draft's hidden set.
        XCTAssertFalse(store.editRegionAvailability(.list).available)
        XCTAssertNotNil(store.editRegionAvailability(.list).reason)
        store.editToggleRegion(.list)
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden.contains(.list), false)
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 1)

        XCTAssertTrue(store.undoLayoutEdit())
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden.contains(.sidebar), false)
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertTrue(store.layoutFlow.editor?.canRedo == true)
        XCTAssertTrue(store.redoLayoutEdit())
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden.contains(.sidebar), true)
        XCTAssertFalse(store.sidebarVisible)

        store.cancelLayoutEdit()
        XCTAssertFalse(store.isEditingLayout)
        XCTAssertTrue(store.settings.layoutLibrary.layouts.isEmpty, "Cancel leaves no empty card")
        XCTAssertTrue(store.sidebarVisible && store.viewerVisible, "the old visibility comes back")
        XCTAssertFalse(store.graphVisible)
        XCTAssertEqual(store.layoutDisplayPlan, nil, "the built-in plan is in use again")
        XCTAssertTrue(reloaded(defaults).layoutLibrary.layouts.isEmpty)

        // Start again and finish: now the card exists, is active, and carries the name, visibility and plan.
        XCTAssertTrue(store.startNewCustomLayout())
        store.editToggleRegion(.sidebar)
        store.setLayoutEditName("Review")
        XCTAssertTrue(store.finishLayoutEdit())
        XCTAssertFalse(store.isEditingLayout)
        let card = try XCTUnwrap(store.settings.layoutLibrary.activeLayout)
        XCTAssertEqual(card.name, "Review")
        XCTAssertEqual(card.plan, expectedPlan)
        XCTAssertEqual(card.hidden, store.settings.presetHiddenRegions.union([.sidebar]))
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertTrue(store.viewerVisible)
        XCTAssertEqual(store.settings.layoutLibrary.lastPreset, .standard)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.activeLayout, card)

        // A second new layout inherits the active custom card, and its name must be free.
        XCTAssertTrue(store.startNewCustomLayout())
        XCTAssertEqual(store.layoutFlow.editor?.draft.plan, card.plan)
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden, card.hidden)
        store.setLayoutEditName("Review")
        XCTAssertFalse(store.finishLayoutEdit(), "a duplicate name is refused and the editor stays open")
        XCTAssertTrue(store.isEditingLayout)
        XCTAssertNotNil(store.layoutFlow.editNotice)
        XCTAssertEqual(store.settings.layoutLibrary.layouts.count, 1)
        store.setLayoutEditName("Review 2")
        XCTAssertTrue(store.finishLayoutEdit())
        XCTAssertEqual(store.settings.layoutLibrary.layouts.map(\.name), ["Review", "Review 2"])
        XCTAssertEqual(store.settings.layoutLibrary.activeLayout?.name, "Review 2")
        let saved = reloaded(defaults)
        XCTAssertEqual(saved.layoutLibrary.layouts.map(\.name), ["Review", "Review 2"])
        XCTAssertEqual(saved.layoutLibrary.activeLayout?.hidden, card.hidden)
    }

    /// A new card takes the active custom layout's saved sizes, hidden panels and folded graph, including a graph
    /// height that was kept while folded.
    func testNewLayoutCopiesSizesHiddenAndFoldedGraphFromActiveCustom() throws {
        let defaults = ownDefaults()
        var source = layout("Desk", plan: WindowLayout.plan(for: .standard, sizes: sized()),
                            hidden: [.list, .terminal], folded: true)
        source.plan.setFixedLength(at: [], child: 0, to: 333)
        let (library, added) = makeLibrary([source])
        let store = makeStore(defaults, library: library, select: added[0].id)
        defer { store.closeDown() }
        XCTAssertEqual(store.activeCustomLayout?.graphFolded, true)
        XCTAssertEqual(store.settings.graphFolded, true)

        XCTAssertTrue(store.startNewCustomLayout())
        let draft = try XCTUnwrap(store.layoutFlow.editor?.draft)
        XCTAssertEqual(draft.plan, added[0].plan, "sizes and folded graph height come across")
        XCTAssertEqual(draft.plan.graphFixedLength, 300)
        XCTAssertEqual(draft.graphFolded, true, "the folded flag comes across")
        XCTAssertEqual(draft.hidden, source.hidden, "hidden panels come across without opening them")
        XCTAssertEqual(store.layoutDisplayPlan, store.effectivePlan(draft.plan, folded: true),
                       "entering edit does not lay out again")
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

    /// Editing affects a copy until Done: Cancel restores the saved card and visibility, Done updates the card in
    /// place, and undo and redo walk the edit history.
    func testEditingVisibilityUndoRedoAndSaveOrCancel() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        let original = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        XCTAssertTrue(store.sidebarVisible && store.viewerVisible)

        XCTAssertTrue(store.startEditingCustomLayout())
        XCTAssertFalse(store.layoutFlow.editor?.isNew ?? true)
        XCTAssertEqual(store.layoutFlow.editor?.draft, original)
        XCTAssertEqual(store.layoutDisplayPlan, store.effectivePlan(original.plan, folded: original.graphFolded))

        store.editToggleRegion(.sidebar)
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden, original.hidden.union([.sidebar]))
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), original, "nothing saved while editing")

        XCTAssertTrue(store.undoLayoutEdit())
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden, original.hidden)
        XCTAssertTrue(store.redoLayoutEdit())
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertTrue(store.undoLayoutEdit())
        XCTAssertTrue(store.sidebarVisible)

        store.editToggleRegion(.sidebar)
        store.cancelLayoutEdit()
        XCTAssertFalse(store.isEditingLayout)
        XCTAssertTrue(store.sidebarVisible, "Cancel puts the card's visibility back")
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), original)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), original)

        // Done saves the draft in place, without adding a card.
        XCTAssertTrue(store.startEditingCustomLayout())
        store.editToggleRegion(.sidebar)
        XCTAssertTrue(store.finishLayoutEdit())
        let saved = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        XCTAssertEqual(saved.hidden, original.hidden.union([.sidebar]))
        XCTAssertEqual(store.settings.layoutLibrary.layouts.count, 1)
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertTrue(store.viewerVisible)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), saved)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.activeID, id)
    }

    /// The window's ordinary visibility switches update the card in use, not just the preset style, and save at once.
    func testNormalVisibilitySwitchesUpdateTheActiveCustomCard() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id)?.hidden, twoPanels)

        store.toggleSidebar()
        XCTAssertFalse(store.sidebarVisible)
        let hiddenSidebar = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        XCTAssertEqual(hiddenSidebar.hidden, twoPanels.union([.sidebar]))
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), hiddenSidebar)
        XCTAssertEqual(store.settings.presetHiddenRegions, [.graph, .terminal],
                       "the built-in plans' hidden set stays as it was")

        store.toggleSidebar()
        XCTAssertTrue(store.sidebarVisible)
        let shownSidebar = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        XCTAssertEqual(shownSidebar.hidden, twoPanels)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), shownSidebar)

        // A shortcut while editing changes the draft as one undo step and is not written to the card until Done.
        XCTAssertTrue(store.startEditingCustomLayout())
        store.toggleSidebar()
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden, twoPanels.union([.sidebar]))
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 1)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), shownSidebar, "the saved card waits for Done")
        XCTAssertTrue(store.undoLayoutEdit())
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertEqual(store.layoutFlow.editor?.draft.hidden, twoPanels)
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 0)
        store.cancelLayoutEdit()
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), shownSidebar)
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

    /// Renaming and copying through the store change the saved library, and copying selects the new card with the
    /// same plan, visibility and folded graph. Neither is allowed while an edit round is open.
    func testRenamingAndCopyingCardsThroughTheStore() throws {
        let defaults = ownDefaults()
        var first = layout("First")
        first.plan.setFixedLength(at: [], child: 0, to: 321)
        first.graphFolded = true
        let second = layout("Second")
        let (library, added) = makeLibrary([first, second])
        let idA = added[0].id, idB = added[1].id
        let store = makeStore(defaults, library: library, select: idA)
        defer { store.closeDown() }

        XCTAssertTrue(store.renameCustomLayout(idA, to: "  Renamed  "))
        XCTAssertEqual(store.settings.layoutLibrary.layout(idA)?.name, "Renamed")
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(idA)?.name, "Renamed")
        XCTAssertFalse(store.renameCustomLayout(idA, to: "Second"), "a duplicate name is refused")
        XCTAssertFalse(store.renameCustomLayout("missing", to: "Third"))

        let savedA = try XCTUnwrap(store.settings.layoutLibrary.layout(idA))
        XCTAssertTrue(store.copyCustomLayout(idA, named: "Copy"))
        let copy = try XCTUnwrap(store.settings.layoutLibrary.activeLayout)
        XCTAssertNotEqual(copy.id, idA)
        XCTAssertEqual(copy.name, "Copy")
        XCTAssertEqual(copy.plan, savedA.plan)
        XCTAssertEqual(copy.hidden, savedA.hidden)
        XCTAssertEqual(copy.graphFolded, savedA.graphFolded)
        XCTAssertEqual(store.settings.layoutLibrary.layouts.map(\.name), ["Renamed", "Second", "Copy"])
        XCTAssertEqual(reloaded(defaults).layoutLibrary.activeLayout, copy, "the copy is selected and saved")
        XCTAssertFalse(store.copyCustomLayout(idA, named: "Copy"), "a copy cannot take an existing name")

        XCTAssertTrue(store.startEditingCustomLayout())
        XCTAssertFalse(store.renameCustomLayout(idA, to: "Other"))
        XCTAssertFalse(store.copyCustomLayout(idA, named: "Another"))
        XCTAssertEqual(store.settings.layoutLibrary.layouts.count, 3)
        store.cancelLayoutEdit()
        XCTAssertTrue(store.renameCustomLayout(idB, to: "Renamed too"))
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(idB)?.name, "Renamed too")
    }

    /// A new layout started from a built-in plan with its graph folded keeps the unfolded height in its draft and
    /// inherits the folded state; cancel restores the built-in plan's own style.
    func testNewLayoutFromAFoldedPresetKeepsItsGraphHeight() throws {
        let defaults = ownDefaults()
        let settings = Settings(defaults: defaults)
        settings.layout = .standard
        settings.graphHeight = 333
        settings.graphFolded = true
        settings.presetGraphFolded = true
        let store = AppStore(settings: settings)
        store.setLayoutBounds(bounds)
        defer { store.closeDown() }
        XCTAssertTrue(store.startNewCustomLayout())
        let draft = try XCTUnwrap(store.layoutFlow.editor?.draft)
        XCTAssertTrue(draft.graphFolded)
        XCTAssertEqual(draft.plan.graphFixedLength, 333, "the folded graph's saved height is kept in the plan")
        XCTAssertEqual(store.effectivePlan(draft.plan, folded: true).graphFixedLength, 0,
                       "but it lays out as folded while editing")
        store.setLayoutEditName("Folded")
        XCTAssertTrue(store.finishLayoutEdit())
        let saved = try XCTUnwrap(store.activeCustomLayout)
        XCTAssertEqual(saved.name, "Folded")
        XCTAssertEqual(saved.graphFolded, true)
        XCTAssertEqual(saved.plan.graphFixedLength, 333)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.activeLayout, saved)

        store.selectPresetLayout(.standard)
        XCTAssertTrue(store.settings.graphFolded)
        XCTAssertEqual(store.settings.presetGraphFolded, true)
        XCTAssertTrue(store.startNewCustomLayout())
        store.cancelLayoutEdit()
        XCTAssertNil(store.settings.layoutLibrary.activeID, "cancelling the new card leaves the preset selected")
        XCTAssertTrue(store.settings.graphFolded)
        XCTAssertEqual(store.settings.presetGraphFolded, true)
        XCTAssertEqual(store.settings.layoutLibrary.layouts.map(\.id), [saved.id], "and the saved card stays in the library")
        XCTAssertEqual(store.activeCustomLayout?.id, nil)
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

    func testOnlyTheEditorLocksAMovableWindow() throws {
        _ = NSApplication.shared
        let (library, added) = makeLibrary([layout("Review")])
        let store = makeStore(ownDefaults(), library: library, select: added[0].id)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        defer { store.window = nil; window.close(); store.closeDown() }
        XCTAssertTrue(window.isMovable)
        XCTAssertTrue(store.startEditingCustomLayout())
        XCTAssertFalse(window.isMovable)
        store.cancelLayoutEdit()
        XCTAssertTrue(window.isMovable)

        let toolbar = NSToolbar(identifier: "LayoutEditorRestoreTest")
        window.toolbar = toolbar
        XCTAssertTrue(toolbar.isVisible)
        XCTAssertTrue(store.startNewCustomLayout())
        XCTAssertFalse(window.isMovable)
        XCTAssertFalse(toolbar.isVisible)
        XCTAssertTrue(store.finishLayoutEdit())
        XCTAssertTrue(window.isMovable)
        XCTAssertTrue(toolbar.isVisible)
        XCTAssertTrue(store.startEditingCustomLayout())
        store.discardLayoutTransients()
        XCTAssertTrue(window.isMovable)
        XCTAssertTrue(toolbar.isVisible)

        toolbar.isVisible = false
        window.isMovable = false
        XCTAssertTrue(store.startEditingCustomLayout())
        store.cancelLayoutEdit()
        XCTAssertFalse(window.isMovable)
        XCTAssertFalse(toolbar.isVisible)
    }

    func testEditorWindowRoutesDragsFromTheTitleBarAndPanelBody() throws {
        _ = NSApplication.shared
        let (library, added) = makeLibrary([layout("Review")])
        let store = makeStore(ownDefaults(), library: library, select: added[0].id)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        if !AppDelegate.toolbarTakesClicks(on: ProcessInfo.processInfo.operatingSystemVersion) {
            window.toolbar = NSToolbar(identifier: "LayoutEditorTest")
            window.toolbarStyle = .unifiedCompact
        }
        store.window = window
        defer { store.window = nil; window.close(); store.closeDown() }
        let content = try XCTUnwrap(window.contentView)
        let overlay = LayoutHitView(frame: content.bounds)
        overlay.store = store
        content.addSubview(overlay)
        window.alphaValue = 0
        window.orderBack(nil)
        let frameView = try XCTUnwrap(content.superview)
        let frame = window.frame
        let toolbar = window.toolbar
        XCTAssertTrue(store.startEditingCustomLayout())
        window.displayIfNeeded()

        func send(_ type: NSEvent.EventType, _ point: NSPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            window.sendEvent(event)
        }

        // Start at the window frame, not the content view: the empty system toolbar sits above the latter.
        let sidebar = try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar))
        for y in [CGFloat(16), sidebar.midY] {
            let start = overlay.convert(CGPoint(x: sidebar.midX, y: y), to: nil)
            let target = frameView.hitTest(frameView.convert(start, from: nil))
            guard target === overlay else {
                XCTFail("Expected the editor at y=\(y), got \(String(describing: target))")
                continue
            }
            let end = NSPoint(x: start.x, y: start.y - 70)
            try send(.leftMouseDown, start)
            try send(.leftMouseDragged, end)
            XCTAssertEqual(store.layoutFlow.drag?.region, .sidebar)
            XCTAssertEqual(store.layoutFlow.drag?.lifted, true)
            if y == 16 { store.cancelLayoutGesture() }
            try send(.leftMouseUp, end)
            XCTAssertNil(store.layoutFlow.drag)
            XCTAssertEqual(window.frame, frame)
        }
        store.cancelLayoutEdit()
        XCTAssertTrue(window.isMovable)
        XCTAssertTrue(window.toolbar === toolbar)
        if let toolbar { XCTAssertTrue(toolbar.isVisible) }
        XCTAssertEqual(window.frame, frame)
    }

    // MARK: Pointer hit tests

    /// Without the editor the overlay takes no click and lifts no panel. In the editor every visible panel takes the
    /// pointer, but the dividers keep their own hit strip and the toolbar is left alone.
    func testHitTestsInAndOutOfTheEditor() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        let solution = try XCTUnwrap(store.currentLayoutSolution())
        let sidebar = try XCTUnwrap(solution.rect(.sidebar))
        let divider = try XCTUnwrap(solution.dividers.first)

        XCTAssertFalse(store.layoutInteractionHitTest(CGPoint(x: sidebar.midX, y: sidebar.midY)))
        store.layoutMouseMoved(to: CGPoint(x: sidebar.midX, y: sidebar.minY + 10))
        XCTAssertNil(store.layoutFlow.editHover)
        store.layoutMouseDown(at: CGPoint(x: sidebar.midX, y: sidebar.minY + 10))
        XCTAssertNil(store.layoutFlow.drag)

        // While editing, any point over a panel takes the pointer except the divider strip and the toolbar.
        XCTAssertTrue(store.startEditingCustomLayout())
        XCTAssertTrue(store.layoutInteractionHitTest(CGPoint(x: sidebar.midX, y: sidebar.midY)))
        XCTAssertFalse(store.layoutInteractionHitTest(CGPoint(x: divider.line.midX, y: divider.line.midY)))
        XCTAssertFalse(store.layoutInteractionHitTest(CGPoint(x: -5, y: -5)))
        let toolbar = CGRect(x: 300, y: 500, width: 300, height: 40)
        store.setLayoutToolbarFrame(toolbar)
        XCTAssertFalse(store.layoutInteractionHitTest(CGPoint(x: toolbar.midX, y: toolbar.midY)))
        store.setLayoutToolbarFrame(.zero)
        XCTAssertTrue(store.layoutInteractionHitTest(CGPoint(x: sidebar.midX, y: sidebar.midY)))

        let clamped = store.clampedLayoutToolbarOrigin(CGPoint(x: -50, y: 5000), size: CGSize(width: 300, height: 40),
                                                       in: bounds)
        XCTAssertEqual(clamped.x, 14)
        XCTAssertEqual(clamped.y, bounds.height - 40 - 14)
        let defaultOrigin = store.layoutToolbarDefaultOrigin(size: CGSize(width: 300, height: 40), in: bounds)
        XCTAssertEqual(defaultOrigin.x, (bounds.width - 300) / 2)
        XCTAssertEqual(defaultOrigin.y, bounds.height - 40 - 20)
        store.layoutFlow.toolbarOrigin = CGPoint(x: 900, y: 10)
        XCTAssertEqual(store.layoutToolbarOrigin(size: CGSize(width: 300, height: 40), in: bounds).x,
                       bounds.width - 300 - 14, "a moved toolbar stays clamped when the window changes")
    }

    func testEscapeIgnoresTheRestOfTheDividerPress() throws {
        let (library, added) = makeLibrary([layout("Review")])
        let store = makeStore(ownDefaults(), library: library, select: added[0].id)
        defer { store.closeDown() }
        XCTAssertTrue(store.startEditingCustomLayout())
        let divider = try XCTUnwrap(store.currentLayoutSolution()?.dividers.first { $0.key == .sidebarWidth })
        let before = store.layoutFlow.editor?.draft
        store.layoutDividerDragged(divider, translation: 30)
        store.cancelLayoutGesture()
        store.layoutDividerDragged(divider, translation: 90)
        store.layoutDividerDragged(divider, translation: nil)
        XCTAssertEqual(store.layoutFlow.editor?.draft, before)
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 0)
        store.layoutDividerDragged(divider, translation: 20)
        store.layoutDividerDragged(divider, translation: nil)
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 1)
    }

    // MARK: Full editor drags and dividers

    /// In the full editor a panel is dragged by its mask, the lift fills its old room, and the drop changes only the
    /// draft, one undo step. Cancel discards it; Done saves it.
    func testEditDragMovesAPanelInTheDraftOnlyAndUndoCancelDoneWork() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        let original = try XCTUnwrap(store.settings.layoutLibrary.layout(id))

        func dragSidebarToTheRight() throws {
            let solution = try XCTUnwrap(store.currentLayoutSolution())
            let sidebar = try XCTUnwrap(solution.rect(.sidebar))
            let start = CGPoint(x: sidebar.midX, y: sidebar.midY)
            store.layoutMouseDown(at: start)
            XCTAssertEqual(store.layoutFlow.drag?.region, .sidebar)
            XCTAssertEqual(store.layoutFlow.drag?.lifted, false)
            store.layoutMouseDragged(to: CGPoint(x: start.x + 20, y: start.y))
            let drag = try XCTUnwrap(store.layoutFlow.drag)
            XCTAssertTrue(drag.lifted)
            let live = try XCTUnwrap(store.currentLayoutSolution())
            let viewer = try XCTUnwrap(live.rect(.viewer))
            let drop = WindowLayout.sidePoint(in: viewer, side: .right)
            store.layoutMouseDragged(to: drop)
            XCTAssertEqual(store.layoutFlow.drag?.target, .viewer)
            XCTAssertEqual(store.layoutFlow.drag?.side, .right)
            XCTAssertEqual(store.layoutFlow.drag?.valid, true)
            store.layoutMouseUp(at: drop)
            XCTAssertNil(store.layoutFlow.drag)
        }

        // Cancel throws the moved draft away and leaves the saved card as it was.
        XCTAssertTrue(store.startEditingCustomLayout())
        try dragSidebarToTheRight()
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 1, "a dropped panel is one undo step")
        XCTAssertNotEqual(store.layoutFlow.editor?.draft.plan, original.plan)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), original, "the card is untouched until Done")
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), original)
        store.cancelLayoutEdit()
        XCTAssertFalse(store.isEditingLayout)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), original)
        let reverted = try XCTUnwrap(store.currentLayoutSolution())
        XCTAssertLessThan(try XCTUnwrap(reverted.rect(.sidebar)).minX, try XCTUnwrap(reverted.rect(.viewer)).minX)

        // Undo and redo work on the draft; finishing saves the moved plan.
        XCTAssertTrue(store.startEditingCustomLayout())
        try dragSidebarToTheRight()
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 1)
        XCTAssertTrue(store.undoLayoutEdit())
        XCTAssertEqual(store.layoutFlow.editor?.draft.plan, original.plan)
        XCTAssertTrue(store.redoLayoutEdit())
        let movedPlan = try XCTUnwrap(store.layoutFlow.editor?.draft.plan)
        XCTAssertNotEqual(movedPlan, original.plan)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), original)
        XCTAssertTrue(store.finishLayoutEdit())
        XCTAssertEqual(store.settings.layoutLibrary.layout(id)?.plan, movedPlan)
        XCTAssertEqual(store.settings.layoutLibrary.layouts.count, 1)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id)?.plan, movedPlan)
        let final = try XCTUnwrap(store.currentLayoutSolution())
        let sidebar = try XCTUnwrap(final.rect(.sidebar))
        let viewer = try XCTUnwrap(final.rect(.viewer))
        XCTAssertGreaterThan(sidebar.minX, viewer.minX)
        XCTAssertEqual(sidebar.width, 240, accuracy: 1)
        XCTAssertEqual(sidebar.height, bounds.height, accuracy: 1)
    }

    /// A divider drag updates the tree directly while the pointer moves, counts one undo step only at the end, is
    /// restored by Escape before that, and does not save until Done.
    func testDividerDragIsOneUndoStepAndEscapeRestoresPreDragSize() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        let original = try XCTUnwrap(store.settings.layoutLibrary.layout(id))
        XCTAssertTrue(store.startEditingCustomLayout())
        func sidebarDivider() throws -> WindowLayout.Divider {
            let solution = try XCTUnwrap(store.currentLayoutSolution())
            return try XCTUnwrap(solution.dividers.first { $0.key == .sidebarWidth })
        }
        let divider = try sidebarDivider()
        XCTAssertNotNil(divider.plan)
        XCTAssertEqual(divider.length, 240, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap((store.currentLayoutSolution())?.rect(.sidebar)).width, 240, accuracy: 1)

        store.layoutDividerDragged(divider, translation: 30)
        XCTAssertNotNil(store.layoutFlow.dividerDrag)
        XCTAssertEqual(store.layoutFlow.editor?.draft.plan.graphFixedLength, original.plan.graphFixedLength)
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 270, accuracy: 1,
                       "the panel follows the pointer directly")
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 0, "no step until the drag ends")
        store.layoutDividerDragged(divider, translation: 60)
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 300, accuracy: 1)
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 0)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), original, "not saved during the drag")
        store.layoutDividerDragged(divider, translation: nil)
        XCTAssertNil(store.layoutFlow.dividerDrag)
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 1, "the whole drag is one undo step")
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), original)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), original)

        XCTAssertTrue(store.undoLayoutEdit())
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 240, accuracy: 1)
        XCTAssertTrue(store.redoLayoutEdit())
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 300, accuracy: 1)

        // Escape during another drag puts the pre-drag size back and adds no step.
        let other = try sidebarDivider()
        XCTAssertEqual(other.length, 300, accuracy: 1)
        store.layoutDividerDragged(other, translation: 45)
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 345, accuracy: 1)
        XCTAssertNotNil(store.layoutFlow.dividerDrag)
        store.cancelLayoutGesture()
        XCTAssertNil(store.layoutFlow.dividerDrag)
        XCTAssertTrue(store.isEditingLayout, "Escape during a divider drag only cancels that drag")
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 300, accuracy: 1)
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 1, "a cancelled drag is not in the history")

        store.layoutDividerDragged(other, translation: nil) // release the cancelled press
        // A second completed drag is a second step; Done saves the final width.
        let third = try sidebarDivider()
        XCTAssertEqual(third.length, 300, accuracy: 1)
        store.layoutDividerDragged(third, translation: 20)
        store.layoutDividerDragged(third, translation: nil)
        XCTAssertEqual(store.layoutFlow.editor?.undoStack.count, 2)
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 320, accuracy: 1)
        XCTAssertTrue(store.finishLayoutEdit())
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id)?.plan, store.settings.layoutLibrary.layout(id)?.plan)
        XCTAssertEqual(try XCTUnwrap(store.currentLayoutSolution()?.rect(.sidebar)).width, 320, accuracy: 1)
    }

    /// Outside the editor a custom divider drag follows the pointer, saves when released, and Escape during the
    /// drag puts the saved boundary back without writing anything.
    func testDividerDragOutsideTheEditorSavesOnReleaseAndEscapeRestores() throws {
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

    // MARK: Deleting and its notice

    /// Deleting the card in use switches to the last built-in chosen and restores its visibility; deleting an inactive
    /// card leaves the workspace alone. The notice's undo puts cards back at their old places, reactivating only if
    /// nothing else was selected meanwhile.
    func testDeletingCardsFallsBackAndUndoRestoresWithSelectionRules() throws {
        let defaults = ownDefaults()
        var a = layout("A", plan: WindowLayout.plan(for: .standard, sizes: WindowLayout.Sizes()).settingGraphLength(210),
                       hidden: [.sidebar, .list, .terminal, .graph])
        a.plan.setFixedLength(at: [], child: 0, to: 333)
        var aFolded = a
        aFolded.graphFolded = true
        let b = layout("B", hidden: twoPanels)
        let (library, added) = makeLibrary([aFolded, b], lastPreset: .listRight)
        let idA = added[0].id, idB = added[1].id
        let store = makeStore(defaults, library: library, select: idA)
        defer { store.closeDown() }
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertEqual(store.settings.graphFolded, true)
        let savedA = try XCTUnwrap(store.settings.layoutLibrary.layout(idA))

        // Selecting a preset first records it as the fallback.
        store.selectPresetLayout(.listTop)
        XCTAssertEqual(store.settings.layoutLibrary.lastPreset, .listTop)
        store.selectCustomLayout(idA)
        XCTAssertEqual(store.settings.layoutLibrary.lastPreset, .listTop)

        // An inactive card's deletion changes nothing on screen and keeps the active card.
        store.deleteCustomLayout(idB)
        XCTAssertEqual(store.settings.layoutLibrary.activeID, idA)
        XCTAssertNil(store.settings.layoutLibrary.layout(idB))
        XCTAssertTrue(store.layoutFlow.hasDeletedNotice)
        XCTAssertEqual(store.layoutFlow.deleted.map(\.removed.layout.name), ["B"])
        XCTAssertNotNil(store.layoutFlow.deletionTimer)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(idB), nil)

        // Deleting the active card switches to the last preset chosen and its visibility.
        store.deleteCustomLayout(idA)
        XCTAssertNil(store.settings.layoutLibrary.activeID)
        XCTAssertEqual(store.settings.layout, .listTop, "the last chosen preset takes over")
        XCTAssertTrue(store.sidebarVisible, "the built-in hidden set is used, not A's")
        XCTAssertFalse(store.settings.graphFolded)
        XCTAssertEqual(store.layoutFlow.deleted.map(\.removed.layout.name), ["B", "A"])
        XCTAssertEqual(reloaded(defaults).layout, .listTop)

        // Undo restores A (the most recent) at its old place and reactivates it because nothing else was selected.
        store.undoDeleteCustomLayout()
        XCTAssertEqual(store.settings.layoutLibrary.layouts.map(\.name), ["A"])
        XCTAssertEqual(store.settings.layoutLibrary.activeID, idA)
        XCTAssertEqual(store.settings.layoutLibrary.layout(idA), savedA, "name, plan, sizes, hidden and fold come back")
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertEqual(store.settings.graphFolded, true)
        XCTAssertEqual(store.layoutFlow.deleted.map(\.removed.layout.name), ["B"])
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(idA), savedA)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.activeID, idA)
        XCTAssertNotNil(store.layoutFlow.deletionTimer, "the rest of the stack gets a fresh notice")

        // Undoing B while A stays active restores B without making it active; the stack is empty.
        store.undoDeleteCustomLayout()
        XCTAssertEqual(store.settings.layoutLibrary.layouts.map(\.name), ["A", "B"])
        XCTAssertEqual(store.settings.layoutLibrary.activeID, idA)
        XCTAssertFalse(store.layoutFlow.hasDeletedNotice)
        XCTAssertNil(store.layoutFlow.deletionTimer)

        // If something else is selected before the undo, the card comes back at its place but stays inactive.
        store.deleteCustomLayout(idA)
        XCTAssertEqual(store.settings.layout, .listTop)
        store.selectPresetLayout(.standard)
        XCTAssertEqual(store.settings.layout, .standard)
        store.undoDeleteCustomLayout()
        XCTAssertEqual(store.settings.layoutLibrary.layouts.map(\.name), ["A", "B"])
        XCTAssertNil(store.settings.layoutLibrary.activeID)
        XCTAssertEqual(store.settings.layout, .standard, "the current workspace stays")
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertEqual(store.settings.layoutLibrary.layout(idA), savedA)
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(idA), savedA)

        // Deleting an inactive card and undoing it restores its old index in the middle.
        store.deleteCustomLayout(idB)
        store.undoDeleteCustomLayout()
        XCTAssertEqual(store.settings.layoutLibrary.layouts.map(\.name), ["A", "B"])
        XCTAssertNil(store.layoutFlow.deletionTimer)
    }

    /// With no built-in plan chosen yet, deleting the active card falls back to Terminal Right. The notice pauses
    /// while the pointer or keyboard is over it and can be dismissed.
    func testDeletingActiveWithoutPresetFallsBackToTerminalRightAndNoticePauses() throws {
        let defaults = ownDefaults()
        let source = layout("Solo")
        let (library, added) = makeLibrary([source], active: nil, lastPreset: nil)
        let id = added[0].id
        // A card that is already active when the app launches has no last preset recorded.
        var savedLibrary = library
        savedLibrary.activeID = id
        defaults.set(try JSONEncoder().encode(savedLibrary), forKey: "layoutLibrary")
        let settings = Settings(defaults: defaults)
        let store = AppStore(settings: settings)
        store.setLayoutBounds(bounds)
        defer { store.closeDown() }
        XCTAssertEqual(store.activeCustomLayout?.id, id)
        XCTAssertNil(store.settings.layoutLibrary.lastPreset)

        store.deleteCustomLayout(id)
        XCTAssertEqual(store.settings.layout, .terminalRight)
        XCTAssertNil(store.settings.layoutLibrary.activeID)
        XCTAssertTrue(store.layoutFlow.hasDeletedNotice)
        XCTAssertNotNil(store.layoutFlow.deletionTimer)
        XCTAssertFalse(store.layoutFlow.deletionPaused)

        store.pauseDeletionNotice()
        XCTAssertTrue(store.layoutFlow.deletionPaused)
        XCTAssertNil(store.layoutFlow.deletionTimer, "the timer is held while the notice is hovered or focused")
        store.resumeDeletionNotice()
        XCTAssertFalse(store.layoutFlow.deletionPaused)
        XCTAssertNotNil(store.layoutFlow.deletionTimer)
        store.dismissDeletionNotice()
        XCTAssertFalse(store.layoutFlow.hasDeletedNotice)
        XCTAssertNil(store.layoutFlow.deletionTimer)
        XCTAssertTrue(store.settings.layoutLibrary.layouts.isEmpty)
        XCTAssertEqual(reloaded(defaults).layout, .terminalRight)
    }

    /// Leaving while an edit draft or a divider drag is unfinished must save only the last confirmed layout: the
    /// draft's visibility, folded graph and live size are dropped, and a new draft leaves no card.
    func testQuittingDuringEditOrDividerDragKeepsTheLastSavedLayout() throws {
        let defaults = ownDefaults()
        let source = layout("Review")
        let (library, added) = makeLibrary([source])
        let id = added[0].id
        let store = makeStore(defaults, library: library, select: id)
        defer { store.closeDown() }
        let saved = try XCTUnwrap(store.settings.layoutLibrary.layout(id))

        // An edit draft's visibility and folded flag are thrown away, with the saved style put back.
        XCTAssertTrue(store.startEditingCustomLayout())
        store.editToggleRegion(.sidebar)
        store.setGraphFolded(true)
        store.setLayoutEditName("Unsaved name")
        XCTAssertFalse(store.sidebarVisible)
        XCTAssertTrue(store.settings.graphFolded)
        XCTAssertEqual(store.layoutFlow.editor?.draft.name, "Unsaved name")
        store.discardLayoutTransients()
        XCTAssertFalse(store.isEditingLayout)
        XCTAssertNil(store.layoutFlow.editor)
        XCTAssertTrue(store.sidebarVisible)
        XCTAssertFalse(store.settings.graphFolded)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), saved)
        store.settings.save()
        let afterEdit = reloaded(defaults)
        XCTAssertEqual(afterEdit.layoutLibrary.layout(id), saved)
        XCTAssertTrue(afterEdit.sidebarVisible)
        XCTAssertFalse(afterEdit.graphFolded)
        XCTAssertNotEqual(afterEdit.layoutLibrary.activeLayout?.name, "Unsaved name")

        // A divider drag outside the editor updates the card in memory while dragging, but a quit saves the pre-drag tree.
        let solution = try XCTUnwrap(store.currentLayoutSolution())
        let divider = try XCTUnwrap(solution.dividers.first { $0.key == .sidebarWidth })
        store.layoutDividerDragged(divider, translation: 45)
        XCTAssertNotEqual(store.settings.layoutLibrary.layout(id)?.plan, saved.plan, "the live drag changed the plan")
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id)?.plan, saved.plan, "but defaults were not written")
        store.discardLayoutTransients()
        XCTAssertNil(store.layoutFlow.dividerDrag)
        XCTAssertEqual(store.settings.layoutLibrary.layout(id), saved)
        store.settings.save()
        XCTAssertEqual(reloaded(defaults).layoutLibrary.layout(id), saved)

        // A new draft started from a built-in plan also leaves nothing behind and restores the built-in visibility.
        let freshDefaults = ownDefaults()
        let fresh = makeStore(freshDefaults)
        defer { fresh.closeDown() }
        let presetHidden = fresh.settings.presetHiddenRegions
        XCTAssertTrue(fresh.startNewCustomLayout())
        fresh.editToggleRegion(.sidebar)
        fresh.setGraphFolded(true)
        XCTAssertFalse(fresh.sidebarVisible)
        fresh.discardLayoutTransients()
        XCTAssertFalse(fresh.isEditingLayout)
        XCTAssertTrue(fresh.settings.layoutLibrary.layouts.isEmpty)
        XCTAssertTrue(fresh.sidebarVisible)
        XCTAssertFalse(fresh.settings.graphFolded)
        XCTAssertEqual(fresh.settings.presetHiddenRegions, presetHidden)
        fresh.settings.save()
        let reloadedFresh = reloaded(freshDefaults)
        XCTAssertFalse(reloadedFresh.layoutLibrary.activeID != nil)
        XCTAssertTrue(reloadedFresh.layoutLibrary.layouts.isEmpty)
        XCTAssertTrue(reloadedFresh.sidebarVisible)
        XCTAssertFalse(reloadedFresh.graphFolded)
        XCTAssertEqual(reloadedFresh.presetHiddenRegions, presetHidden)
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
