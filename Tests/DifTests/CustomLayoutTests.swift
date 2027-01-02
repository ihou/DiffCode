import CoreGraphics
import XCTest
@testable import DifKit

/// The saved custom layouts, their editor's undo history, and how they come back from the preferences.
final class CustomLayoutTests: XCTestCase {
    private func plan(_ name: WindowLayout.Region = .viewer) -> WindowLayout.Plan {
        WindowLayout.plan(for: .standard, sizes: WindowLayout.Sizes())
    }

    private func library() -> WindowLayout.LayoutLibrary { WindowLayout.LayoutLibrary() }

    /// Names are trimmed, limited and never doubled; suggestions step over names already taken.
    func testNamesAreTrimmedLimitedAndUnique() throws {
        var library = library()
        XCTAssertFalse(library.nameIsAvailable(""))
        XCTAssertFalse(library.nameIsAvailable("   "))
        XCTAssertFalse(library.nameIsAvailable(String(repeating: "a", count: WindowLayout.LayoutLibrary.nameLimit + 1)))
        XCTAssertTrue(library.nameIsAvailable(String(repeating: "a", count: WindowLayout.LayoutLibrary.nameLimit)))

        let firstSuggestion = library.suggestedName()
        let first = try XCTUnwrap(library.add(name: "  Review  ", plan: plan(), hidden: [], graphFolded: false))
        XCTAssertEqual(first.name, "Review", "the name is trimmed")
        XCTAssertEqual(first.id, "c1")
        XCTAssertEqual(library.serial, 2)
        XCTAssertNil(library.add(name: "Review", plan: plan(), hidden: [], graphFolded: false))
        XCTAssertNil(library.add(name: " Review ", plan: plan(), hidden: [], graphFolded: false))
        XCTAssertNil(library.add(name: "   ", plan: plan(), hidden: [], graphFolded: false))
        XCTAssertNil(library.add(name: String(repeating: "b", count: 25), plan: plan(), hidden: [], graphFolded: false))

        let secondSuggestion = library.suggestedName()
        XCTAssertNotEqual(secondSuggestion, firstSuggestion, "a taken suggestion is stepped over")
        XCTAssertTrue(library.nameIsAvailable(secondSuggestion))
        XCTAssertNotNil(library.add(name: firstSuggestion, plan: plan(), hidden: [], graphFolded: false))
        XCTAssertNotEqual(library.suggestedName(), firstSuggestion)

        let made = try XCTUnwrap(library.add(name: "One", plan: plan(), hidden: [], graphFolded: false))
        let unique = library.uniqueName(made.name)
        XCTAssertNotEqual(unique, made.name)
        XCTAssertTrue(library.nameIsAvailable(unique))
        XCTAssertLessThanOrEqual(unique.count, WindowLayout.LayoutLibrary.nameLimit)
        let longBase = String(repeating: "c", count: 24)
        XCTAssertNotNil(library.add(name: longBase, plan: plan(), hidden: [], graphFolded: false))
        let longUnique = library.uniqueName(longBase)
        XCTAssertTrue(library.nameIsAvailable(longUnique))
        XCTAssertLessThanOrEqual(longUnique.count, WindowLayout.LayoutLibrary.nameLimit)
    }

    /// Renaming, copying and removing keep the cards' identities, contents and order; removing an active card clears
    /// the selection, and restoring puts the card back at its old place with a free name when needed.
    func testRenamingCopyingRemovingAndRestoringCards() throws {
        var library = library()
        let planA = plan()
        let planB = plan().settingGraphLength(180)
        let a = try XCTUnwrap(library.add(name: "A", plan: planA, hidden: [.list], graphFolded: false))
        let b = try XCTUnwrap(library.add(name: "B", plan: planB, hidden: [.terminal], graphFolded: true))
        XCTAssertEqual(library.layouts.map(\.id), [a.id, b.id])

        XCTAssertFalse(library.rename(a.id, to: "B"), "not to a name another card has")
        XCTAssertFalse(library.rename(a.id, to: "  "), "not to an empty name")
        XCTAssertFalse(library.rename("missing", to: "C"))
        XCTAssertTrue(library.rename(a.id, to: "  Alpha  "))
        XCTAssertEqual(library.layout(a.id)?.name, "Alpha")
        XCTAssertTrue(library.rename(a.id, to: "Alpha"), "renaming to its own name is allowed")

        let copy = try XCTUnwrap(library.copy(a.id, named: "  Alpha copy  "))
        XCTAssertNotEqual(copy.id, a.id)
        XCTAssertEqual(copy.name, "Alpha copy")
        XCTAssertEqual(copy.plan, planA)
        XCTAssertEqual(copy.hidden, [.list])
        XCTAssertEqual(copy.graphFolded, false)
        XCTAssertEqual(library.layouts.map(\.id), [a.id, b.id, copy.id], "copies go to the end")
        XCTAssertNil(library.copy(a.id, named: "B"))
        XCTAssertNil(library.copy("missing", named: "C"))

        // Removing an inactive card leaves the selection alone.
        library.activeID = a.id
        let removedB = try XCTUnwrap(library.remove(b.id))
        XCTAssertFalse(removedB.wasActive)
        XCTAssertEqual(removedB.index, 1)
        XCTAssertEqual(library.activeID, a.id)
        XCTAssertEqual(library.layouts.map(\.id), [a.id, copy.id])

        // A card added meanwhile takes B's old name; restoring gives the removed one a free name at its old index.
        let replacement = try XCTUnwrap(library.add(name: "B", plan: plan(), hidden: [], graphFolded: false))
        let restoredB = library.restore(removedB)
        XCTAssertEqual(restoredB.name, "B (1)")
        XCTAssertEqual(restoredB.plan, planB)
        XCTAssertEqual(library.layouts.map(\.id), [a.id, restoredB.id, copy.id, replacement.id])
        XCTAssertEqual(library.layouts[1].hidden, [.terminal])
        XCTAssertEqual(library.layouts[1].graphFolded, true)

        // Removing the card in use clears the active selection.
        let removedA = try XCTUnwrap(library.remove(a.id))
        XCTAssertTrue(removedA.wasActive)
        XCTAssertNil(library.activeID)
        XCTAssertNil(library.remove("missing"))
        // A restored card is not selected again by the library itself.
        let back = library.restore(removedA)
        XCTAssertNil(library.activeID)
        XCTAssertEqual(back.name, "Alpha")
        XCTAssertEqual(library.layouts.first?.id, a.id)
    }

    /// The editor records one step per completed change: plans, visibility, folding and a whole continuous divider
    /// drag. The name is typed outside the history.
    func testEditorUndoRedoRecordsOneStepPerChange() throws {
        let startPlan = plan()
        let movedPlan = startPlan.removing(.terminal, shown: WindowLayout.Region.usual,
                                           in: CGRect(x: 0, y: 0, width: 1600, height: 900)).plan ?? startPlan
        let layout = WindowLayout.CustomLayout(id: "c1", name: "Work", plan: startPlan, hidden: [.terminal], graphFolded: false)
        var session = WindowLayout.LayoutEditSession(draft: layout, isNew: false, original: layout)
        XCTAssertFalse(session.canUndo || session.canRedo)

        session.setPlan(movedPlan)
        XCTAssertTrue(session.canUndo)
        XCTAssertEqual(session.undoStack.count, 1)
        session.setPlan(movedPlan)
        XCTAssertEqual(session.undoStack.count, 1, "the same plan adds no step")

        session.setHidden([.sidebar, .terminal])
        session.setGraphFolded(true)
        XCTAssertEqual(session.undoStack.count, 3)

        // The name is not in the snapshots: undo and redo leave it as typed.
        session.draft.name = "Renamed while editing"
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.draft.name, "Renamed while editing")
        XCTAssertEqual(session.draft.graphFolded, false, "folding is taken back")
        XCTAssertEqual(session.draft.hidden, [.sidebar, .terminal])
        XCTAssertEqual(session.draft.plan, movedPlan)
        XCTAssertTrue(session.canRedo)
        XCTAssertTrue(session.redo())
        XCTAssertEqual(session.draft.graphFolded, true)
        XCTAssertEqual(session.undoStack.count, 3)

        // A new change after undoing clears the redo branch.
        _ = session.undo()
        _ = session.undo()
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.draft.plan, startPlan)
        XCTAssertEqual(session.draft.hidden, [.terminal])
        session.setHidden([.terminal, .graph])
        XCTAssertFalse(session.canRedo)

        // A divider drag updates the draft without making steps until it ends.
        let before = session.beginInteractiveChange()
        let length = startPlan.graphFixedLength ?? 0
        var dragged = session.draft.plan
        dragged.setFixedLength(at: [1], child: 0, to: length + 30)
        session.updateInteractive(dragged)
        var again = session.draft.plan
        again.setFixedLength(at: [1], child: 0, to: length + 60)
        session.updateInteractive(again)
        XCTAssertEqual(session.undoStack.count, 1, "still only the earlier visibility step")
        XCTAssertTrue(session.commitInteractive(before: before))
        XCTAssertEqual(session.undoStack.count, 2, "the whole drag is one step")
        XCTAssertTrue(session.commitInteractive(before: session.snapshot) == false, "no movement adds no step")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.draft.plan, startPlan)

        // Undo and redo stop at the ends of the history.
        while session.undo() {}
        XCTAssertFalse(session.canUndo)
        var redone = 0
        while session.redo() { redone += 1 }
        XCTAssertGreaterThan(redone, 0)
        XCTAssertFalse(session.canRedo)
        XCTAssertEqual(session.draft.plan, again)
        XCTAssertEqual(session.original, layout, "the saved copy for Cancel never changes")
    }

    /// Preferences keep the whole library, the folded flag and the built-in plans' hidden set; a custom layout that
    /// was in use at launch supplies the window's visibility and folded graph, while the built-in hidden set stays
    /// separate for when a preset is picked again.
    @MainActor
    func testSettingsPersistLibraryVisibilityAndFoldedGraph() throws {
        let defaults = ownDefaults()
        let settings = Settings(defaults: defaults)
        var library = library()
        let layout = try XCTUnwrap(library.add(name: "Review", plan: plan().settingGraphLength(240),
                                               hidden: [.list, .terminal, .graph], graphFolded: true))
        library.activeID = layout.id
        library.modifier = .shift
        library.lastPreset = .listTop
        settings.layoutLibrary = library
        settings.presetHiddenRegions = [.sidebar, .graph]
        settings.layout = .listRight
        // The window's fields match the active custom layout while it is in use.
        settings.sidebarVisible = true
        settings.listVisible = false
        settings.viewerVisible = true
        settings.graphVisible = false
        settings.terminalVisible = false
        settings.save()

        let again = Settings(defaults: defaults)
        XCTAssertEqual(again.layoutLibrary, library)
        XCTAssertEqual(again.presetHiddenRegions, [.sidebar, .graph], "the built-in plans keep their own hidden parts")
        XCTAssertEqual(again.layout, .listRight, "the preset picked last stays known for a fallback")
        XCTAssertTrue(again.sidebarVisible)
        XCTAssertFalse(again.listVisible)
        XCTAssertTrue(again.viewerVisible)
        XCTAssertFalse(again.graphVisible)
        XCTAssertFalse(again.terminalVisible)
        XCTAssertTrue(again.graphFolded)
        XCTAssertEqual(again.layoutLibrary.activeLayout?.plan.graphFixedLength, 240,
                       "the card keeps its unfolded graph height while folded")

        // A later save with the library active still round-trips the plan, hidden set and modifier.
        again.save()
        let third = Settings(defaults: defaults)
        XCTAssertEqual(third.layoutLibrary.activeLayout, layout)
        XCTAssertEqual(third.layoutLibrary.activeLayout?.hidden, [.list, .terminal, .graph])
        XCTAssertEqual(third.layoutLibrary.activeLayout?.graphFolded, true)
        XCTAssertEqual(third.layoutLibrary.modifier, .shift)
        XCTAssertEqual(third.layoutLibrary.lastPreset, .listTop)
        XCTAssertEqual(third.presetHiddenRegions, [.sidebar, .graph])
    }

    /// Without custom layouts, the visibility and folded graph of the built-in plans load from the old keys and the
    /// hidden set is kept even when a custom layout later takes over the window's fields.
    @MainActor
    func testBuiltInVisibilityPersistsAlongsideCustomLayouts() throws {
        let defaults = ownDefaults()
        let settings = Settings(defaults: defaults)
        settings.sidebarVisible = false
        settings.listVisible = true
        settings.viewerVisible = false
        settings.graphVisible = true
        settings.terminalVisible = false
        settings.graphFolded = true
        settings.presetHiddenRegions = [.sidebar, .viewer, .terminal]
        settings.save()

        let again = Settings(defaults: defaults)
        XCTAssertNil(again.layoutLibrary.activeID)
        XCTAssertEqual(again.presetHiddenRegions, [.sidebar, .viewer, .terminal])
        XCTAssertFalse(again.sidebarVisible)
        XCTAssertTrue(again.listVisible)
        XCTAssertFalse(again.viewerVisible)
        XCTAssertTrue(again.graphVisible)
        XCTAssertTrue(again.graphFolded)

        // Saving while a custom layout is active must not overwrite the built-in plans' hidden set.
        var library = again.layoutLibrary
        let custom = try XCTUnwrap(library.add(name: "Custom", plan: plan(), hidden: [], graphFolded: false))
        library.activeID = custom.id
        again.layoutLibrary = library
        again.graphFolded = false
        again.save()
        let third = Settings(defaults: defaults)
        XCTAssertEqual(third.layoutLibrary.activeID, custom.id)
        XCTAssertEqual(third.presetHiddenRegions, [.sidebar, .viewer, .terminal])
        XCTAssertFalse(third.graphFolded)
    }
}
