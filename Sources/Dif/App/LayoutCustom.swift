import AppKit
import Observation
import SwiftUI

/// One panel being carried to another panel's edge, in quick adjustment or in the full editor.
struct LayoutDragState: Equatable {
    enum Mode: Equatable {
        case quick, edit
    }

    var mode: Mode
    var region: WindowLayout.Region
    var start: CGPoint
    var pointer: CGPoint
    var lifted = false
    /// The plan the removal and insertion work on; with a folded Git graph, its graph length is already zero.
    var originalPlan: WindowLayout.Plan
    /// The saved plan before the drag, whose unfolded graph height is put back after a folded drag.
    var savedPlanBefore: WindowLayout.Plan
    var livePlan: WindowLayout.Plan?
    var lift: WindowLayout.Lift?
    var candidate: WindowLayout.Plan?
    var target: WindowLayout.Region?
    var side: WindowLayout.DockSide?
    var valid = false
}

/// A divider drag in a custom layout: the divider as it was when pressed, the state before the drag, and whether it
/// is changing the editor's draft or the active card.
struct LayoutDividerDragState: Equatable {
    var divider: WindowLayout.Divider
    var before: WindowLayout.LayoutEditSnapshot
    var isEdit: Bool
    var changed = false
    var anchor: ViewerReadingAnchor?
}

/// A quick panel move that can be taken back from its toast.
struct LayoutQuickUndo: Equatable {
    var layoutID: String
    var previous: WindowLayout.CustomLayout
    var anchor: ViewerReadingAnchor?
}

/// A deleted custom layout waiting in the bottom notice to be restored.
struct LayoutDeletedRecord: Equatable {
    var removed: WindowLayout.RemovedLayout
    /// The selection version right after the deletion, so an undo reactivates only if nothing else was selected since.
    var selectionVersion: Int
}

/// The transient state of custom layouts in one window: the editor round, the drag in the air, the divider being
/// dragged, the quick-adjust hover, the toolbar's place and the deletion notice's stack.
@MainActor
@Observable
final class LayoutFlowModel {
    var editor: WindowLayout.LayoutEditSession?
    var drag: LayoutDragState?
    var dividerDrag: LayoutDividerDragState?
    // A grip keeps sending translations from the original mouse-down even after Escape.
    @ObservationIgnored var cancelledDividerPress = false
    /// The quick-adjust modifier is down in a custom layout.
    var modifierHeld = false
    /// The panel whose header is lit for a quick drag.
    var quickHover: WindowLayout.Region?
    /// The panel under the pointer in the full editor.
    var editHover: WindowLayout.Region?
    /// Where the user dragged the editor toolbar; nil keeps it near the bottom centre.
    var toolbarOrigin: CGPoint?
    /// The toolbar's frame in layout points, kept up to date by the toolbar view for hit testing.
    @ObservationIgnored var toolbarFrame: CGRect = .zero
    var editNotice: String?
    var quickUndo: LayoutQuickUndo?
    var selectionVersion = 0
    var deleted: [LayoutDeletedRecord] = []
    var deletionPaused = false

    @ObservationIgnored var editReadingAnchor: ViewerReadingAnchor?
    @ObservationIgnored var quickReadingAnchor: ViewerReadingAnchor?
    @ObservationIgnored var readingAnchorGeneration = 0
    @ObservationIgnored var previousResponder: NSResponder?
    @ObservationIgnored var quickToastActive = false
    @ObservationIgnored var deletionTimer: DispatchWorkItem?
    @ObservationIgnored var deletionStarted = Date()
    @ObservationIgnored var deletionRemaining: TimeInterval = 8

    var isEditing: Bool { editor != nil }
    var hasDeletedNotice: Bool { !deleted.isEmpty }
}

extension WindowLayout.QuickModifier {
    /// Whether this modifier is down in `flags`.
    func isHeld(_ flags: NSEvent.ModifierFlags) -> Bool {
        switch self {
        case .option: flags.contains(.option)
        case .shift: flags.contains(.shift)
        }
    }
}

extension AppStore {
    // MARK: - What the window lays out with

    var activeCustomLayout: WindowLayout.CustomLayout? { settings.layoutLibrary.activeLayout }
    var isEditingLayout: Bool { layoutFlow.editor != nil }

    /// A custom layout's tree as the window draws it: a folded graph takes only its header, while the saved tree keeps
    /// its unfolded height for when it opens again.
    func effectivePlan(_ plan: WindowLayout.Plan, folded: Bool) -> WindowLayout.Plan {
        folded ? plan.settingGraphLength(0) : plan
    }

    /// The tree the window is showing: the editor's draft, the lifted remainder of a drag, the active custom layout,
    /// or nil for a built-in plan.
    var layoutDisplayPlan: WindowLayout.Plan? {
        if let editor = layoutFlow.editor {
            if let drag = layoutFlow.drag, drag.mode == .edit, drag.lifted, let live = drag.livePlan { return live }
            return effectivePlan(editor.draft.plan, folded: editor.draft.graphFolded)
        }
        if let drag = layoutFlow.drag, drag.mode == .quick, drag.lifted, let live = drag.livePlan { return live }
        if let custom = activeCustomLayout {
            return effectivePlan(custom.plan, folded: custom.graphFolded)
        }
        return nil
    }

    /// The solution the window draws at `bounds`, custom tree or built-in plan.
    func layoutSolution(in bounds: CGRect, header: Double, shown: Set<WindowLayout.Region>? = nil) -> WindowLayout.Solution {
        let shown = shown ?? shownRegions
        if let plan = layoutDisplayPlan {
            return WindowLayout.solve(plan, shown: shown, in: bounds, header: header)
        }
        return WindowLayout.solve(settings.layout, shown: shown, in: bounds, sizes: settings.layoutSizes, header: header)
    }

    /// The solution at the size the window's workspace is right now.
    func currentLayoutSolution() -> WindowLayout.Solution? {
        guard layoutBounds.width > 0, layoutBounds.height > 0 else { return nil }
        return layoutSolution(in: layoutBounds, header: Double(titlebarHeight) + 1)
    }

    /// The terminal lies in a tall column rather than across the bottom: its header and tab list fold accordingly.
    var layoutTerminalColumn: Bool {
        if let plan = layoutDisplayPlan {
            let shape = WindowLayout.solve(plan, shown: shownRegions, in: CGRect(x: 0, y: 0, width: 4000, height: 3000))
            if let rect = shape.rect(.terminal) { return rect.height > rect.width * 1.2 }
            return false
        }
        return settings.layout.terminalColumn
    }

    /// The list lies across the top: its commit box and a commit's details sit to its right.
    var layoutListAcross: Bool {
        if let plan = layoutDisplayPlan {
            let shape = WindowLayout.solve(plan, shown: shownRegions, in: CGRect(x: 0, y: 0, width: 4000, height: 3000))
            if let rect = shape.rect(.list) { return rect.width > rect.height * 1.6 }
            return false
        }
        return settings.layout.listAcross
    }

    /// The name a region goes by in layout controls and drag feedback.
    func layoutRegionTitle(_ region: WindowLayout.Region) -> String {
        switch region {
        case .sidebar: L("Sidebar", "侧边栏")
        case .list: L("Changes", "变更")
        case .viewer: L("Diff", "diff")
        case .terminal: L("Terminal", "终端")
        case .graph: L("Git Graph", "Git 树")
        }
    }

    /// The symbol matching a panel, for the card that follows the pointer.
    func layoutRegionSymbol(_ region: WindowLayout.Region) -> String {
        switch region {
        case .sidebar: "sidebar.left"
        case .list: "list.bullet"
        case .viewer: "doc.text"
        case .terminal: "terminal"
        case .graph: "arrow.triangle.branch"
        }
    }

    // MARK: - Visibility, kept per layout and per built-in state

    var currentHiddenSet: Set<WindowLayout.Region> {
        var hidden = Set<WindowLayout.Region>()
        if !sidebarVisible { hidden.insert(.sidebar) }
        if !listVisible { hidden.insert(.list) }
        if !viewerVisible { hidden.insert(.viewer) }
        if !graphVisible { hidden.insert(.graph) }
        // Before the terminals are restored at launch, settings still says they were shown.
        if !terminals.isVisible && !settings.terminalVisible { hidden.insert(.terminal) }
        return hidden
    }

    func syncVisibilityFields(hidden: Set<WindowLayout.Region>) {
        settings.sidebarVisible = !hidden.contains(.sidebar)
        settings.listVisible = !hidden.contains(.list)
        settings.viewerVisible = !hidden.contains(.viewer)
        settings.graphVisible = !hidden.contains(.graph)
        settings.terminalVisible = !hidden.contains(.terminal)
    }

    /// Called when one of the window's own visibility switches changed. Saves it to the active custom layout, or to
    /// the built-in plans' visibility when a preset is in use.
    func layoutVisibilityChanged() {
        guard !applyingLayout else { return }
        let hidden = currentHiddenSet
        if isEditingLayout {
            // While editing, visibility is the draft's; a shortcut or menu toggle is one undo step, just like the
            // toolbar's panel list. The toolbar's own changes arrive with `applyingLayout` set and take their step
            // there, so only outside toggles reach this branch.
            if var session = layoutFlow.editor, session.draft.hidden != hidden {
                session.setHidden(hidden)
                layoutFlow.editor = session
            }
            return
        }
        var library = settings.layoutLibrary
        if let id = library.activeID, let index = library.layouts.firstIndex(where: { $0.id == id }) {
            var changed = false
            if library.layouts[index].hidden != hidden {
                library.layouts[index].hidden = hidden
                settings.layoutLibrary = library
                changed = true
            }
            let fieldsChanged = settings.sidebarVisible != sidebarVisible || settings.listVisible != listVisible
                || settings.viewerVisible != viewerVisible || settings.graphVisible != graphVisible
            if changed || fieldsChanged {
                syncVisibilityFields(hidden: hidden)
                settings.save()
            }
        } else {
            let changed = settings.presetHiddenRegions != hidden
            if changed { settings.presetHiddenRegions = hidden }
            let fieldsChanged = settings.sidebarVisible != sidebarVisible || settings.listVisible != listVisible
                || settings.viewerVisible != viewerVisible || settings.graphVisible != graphVisible
            if changed || fieldsChanged {
                syncVisibilityFields(hidden: hidden)
                settings.save()
            }
        }
    }

    /// Puts a hidden set on the window's parts without treating it as a user toggle. Wrap in `withAnimation` (or the
    /// animation helpers below) to let panels glide into their new places.
    func applyLayoutHidden(_ hidden: Set<WindowLayout.Region>) {
        if hidden.contains(.terminal), terminals.isMaximized { terminals.leaveMaximized() }
        let hadFocus = keyboardRegion
        applyingLayout = true
        sidebarVisible = !hidden.contains(.sidebar)
        listVisible = !hidden.contains(.list)
        viewerVisible = !hidden.contains(.viewer)
        graphVisible = !hidden.contains(.graph)
        if terminals.isVisible != !hidden.contains(.terminal) {
            terminals.isVisible = !hidden.contains(.terminal)
        }
        applyingLayout = false
        if !hidden.contains(.graph) { syncDockedGraph() }
        if !hidden.contains(.terminal), let project = currentProject, !terminals.hasSessions(project) {
            terminals.open(in: project, takeFocus: false)
        }
        if let hadFocus, hidden.contains(hadFocus) { focusAfterHiding() }
    }

    /// The saved style of whatever layout is in use (not the draft): what Cancel returns the window to.
    func savedActiveLayoutStyle() -> (hidden: Set<WindowLayout.Region>, folded: Bool) {
        if let custom = activeCustomLayout { return (custom.hidden, custom.graphFolded) }
        return (settings.presetHiddenRegions, settings.presetGraphFolded)
    }

    // MARK: - Animation and reading anchor

    var layoutReduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func layoutLiftAnimation() -> Animation? {
        layoutReduceMotion ? nil : .easeOut(duration: 0.155)
    }

    func layoutSettleAnimation() -> Animation? {
        layoutReduceMotion ? nil : .easeInOut(duration: 0.21)
    }

    func layoutLayoutAnimation() -> Animation? {
        layoutReduceMotion ? nil : .easeInOut(duration: 0.21)
    }

    func animateLayoutSettle(_ body: () -> Void) {
        withAnimation(layoutSettleAnimation(), body)
    }

    func animateLayoutLift(_ body: () -> Void) {
        withAnimation(layoutLiftAnimation(), body)
    }

    /// Reads the diff's reading position before a layout change.
    func captureReadingAnchor() -> ViewerReadingAnchor? {
        viewer.container?.captureReadingAnchor()
    }

    /// Asks the viewer to put its reading position back once its new bounds have been laid out. It stays armed while
    /// a layout round is in progress; `hold` above zero clears it after that many seconds once the round is over.
    func armReadingAnchor(_ anchor: ViewerReadingAnchor?, hold: TimeInterval = 0.5) {
        guard let anchor else { return }
        viewer.container?.pendingReadingAnchor = anchor
        layoutFlow.readingAnchorGeneration += 1
        let generation = layoutFlow.readingAnchorGeneration
        guard hold > 0 else { return }
        scheduleReadingAnchorClear(generation: generation, after: hold)
    }

    private func scheduleReadingAnchorClear(generation: Int, after delay: TimeInterval) {
        let nanoseconds = UInt64(max(0.05, delay) * 1_000_000_000)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self, self.layoutFlow.readingAnchorGeneration == generation else { return }
            self.viewer.container?.pendingReadingAnchor = nil
        }
    }

    /// Lets the reading anchor go after the layout transition that followed the last change has finished.
    func releaseReadingAnchor(after delay: TimeInterval = 0.55) {
        layoutFlow.readingAnchorGeneration += 1
        let generation = layoutFlow.readingAnchorGeneration
        scheduleReadingAnchorClear(generation: generation, after: delay)
    }

    /// Arms the right reading reference for the round in progress. While an edit round or a drag is under way the
    /// anchor stays put until the round ends, so temporary lifts and steps cannot let the reading drift.
    func armCurrentReadingAnchor() {
        if isEditingLayout {
            armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
        } else if layoutFlow.drag != nil {
            armReadingAnchor(layoutFlow.quickReadingAnchor, hold: 0)
        }
    }

    /// The window's workspace bounds changed: layout coordinates for hit testing and the toolbar.
    func setLayoutBounds(_ bounds: CGRect) {
        layoutBounds = bounds
    }

    // MARK: - Choosing, creating, editing, deleting

    /// Lays the window out by another built-in plan and makes it the one in use.
    func selectPresetLayout(_ preset: WindowLayout.Preset) {
        guard !isEditingLayout, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return }
        guard settings.layout != preset || settings.layoutLibrary.activeID != nil else { return }
        clearQuickUndo()
        layoutFlow.quickHover = nil
        layoutFlow.modifierHeld = false
        layoutFlow.selectionVersion += 1
        let anchor = captureReadingAnchor()
        armReadingAnchor(anchor)
        let hidden = settings.presetHiddenRegions
        animateLayoutSettle {
            var library = settings.layoutLibrary
            library.selectPreset(preset)
            settings.layout = preset
            settings.layoutLibrary = library
            settings.graphFolded = settings.presetGraphFolded
            applyLayoutHidden(hidden)
        }
        syncVisibilityFields(hidden: hidden)
        settings.save()
    }

    /// Switches to a saved custom layout, restoring its arrangement, visibility and folded graph.
    func selectCustomLayout(_ id: String) {
        guard !isEditingLayout, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return }
        guard let custom = settings.layoutLibrary.layout(id) else { return }
        clearQuickUndo()
        layoutFlow.quickHover = nil
        layoutFlow.modifierHeld = false
        layoutFlow.selectionVersion += 1
        let anchor = captureReadingAnchor()
        armReadingAnchor(anchor)
        animateLayoutSettle {
            var library = settings.layoutLibrary
            if library.activeID == nil { library.lastPreset = settings.layout }
            library.activeID = id
            settings.layoutLibrary = library
            settings.graphFolded = custom.graphFolded
            applyLayoutHidden(custom.hidden)
        }
        syncVisibilityFields(hidden: custom.hidden)
        settings.save()
    }

    // MARK: - Divider drags in custom layouts

    func layoutDividerDragged(_ divider: WindowLayout.Divider, translation: CGFloat?) {
        if layoutFlow.cancelledDividerPress {
            if translation == nil { layoutFlow.cancelledDividerPress = false }
            return
        }
        if let translation {
            if layoutFlow.dividerDrag == nil {
                guard divider.plan != nil else { return }
                let isEdit = isEditingLayout
                let beforeLayout: WindowLayout.CustomLayout
                if isEdit {
                    guard let session = layoutFlow.editor else { return }
                    beforeLayout = session.draft
                } else {
                    guard let custom = activeCustomLayout else { return }
                    beforeLayout = custom
                }
                let anchor = isEdit ? layoutFlow.editReadingAnchor : captureReadingAnchor()
                let before = WindowLayout.LayoutEditSnapshot(plan: beforeLayout.plan, hidden: beforeLayout.hidden,
                                                             graphFolded: beforeLayout.graphFolded)
                layoutFlow.dividerDrag = LayoutDividerDragState(divider: divider, before: before, isEdit: isEdit,
                                                                changed: false, anchor: anchor)
            }
            guard var state = layoutFlow.dividerDrag, let planDivider = state.divider.plan else { return }
            let target = state.divider.dragged(from: state.divider.length, by: Double(translation)).rounded()
            var plan = state.before.plan
            plan.setFixedLength(at: planDivider.path, child: planDivider.child, to: target)
            let changed = plan != state.before.plan
            state.changed = changed
            state.anchor = state.anchor ?? captureReadingAnchor()
            layoutFlow.dividerDrag = state
            armReadingAnchor(state.anchor, hold: 0)
            // Directly following the pointer: no eased transition while the line moves.
            if state.isEdit {
                guard var session = layoutFlow.editor else { return }
                session.updateInteractive(plan)
                layoutFlow.editor = session
            } else if let custom = activeCustomLayout {
                var library = settings.layoutLibrary
                var updated = custom
                updated.plan = plan
                library.update(updated)
                settings.layoutLibrary = library
            }
            return
        }
        guard let state = layoutFlow.dividerDrag else { return }
        layoutFlow.dividerDrag = nil
        if state.isEdit {
            guard var session = layoutFlow.editor else { return }
            session.commitInteractive(before: state.before)
            layoutFlow.editor = session
        } else {
            if state.changed { settings.save() }
            releaseReadingAnchor(after: 0.6)
        }
    }

    /// Escape during a divider drag puts the boundary back where it was before the drag.
    func cancelLayoutDividerDrag() {
        guard let state = layoutFlow.dividerDrag else { return }
        layoutFlow.cancelledDividerPress = true
        layoutFlow.dividerDrag = nil
        armReadingAnchor(state.anchor, hold: 0)
        animateLayoutSettle {
            if state.isEdit, var session = layoutFlow.editor {
                session.draft.plan = state.before.plan
                session.draft.hidden = state.before.hidden
                session.draft.graphFolded = state.before.graphFolded
                layoutFlow.editor = session
            } else if let custom = activeCustomLayout {
                var library = settings.layoutLibrary
                var updated = custom
                updated.plan = state.before.plan
                updated.hidden = state.before.hidden
                updated.graphFolded = state.before.graphFolded
                library.update(updated)
                settings.layoutLibrary = library
            }
        }
        if !state.isEdit { releaseReadingAnchor(after: 0.6) }
    }

    func clearQuickUndo(dismissToast dismiss: Bool = true) {
        guard layoutFlow.quickUndo != nil || layoutFlow.quickToastActive else { return }
        layoutFlow.quickUndo = nil
        if dismiss, layoutFlow.quickToastActive { dismissToast() }
        layoutFlow.quickToastActive = false
    }

    /// The app or its window is going away: unfinished drags and edit drafts are dropped, a live divider resize is
    /// put back, and the preferences keep only the saved layout. Called before the settings are written on quit.
    func discardLayoutTransients() {
        let wasEditing = layoutFlow.editor != nil
        if let state = layoutFlow.dividerDrag, !state.isEdit, let custom = activeCustomLayout {
            var library = settings.layoutLibrary
            var updated = custom
            updated.plan = state.before.plan
            updated.hidden = state.before.hidden
            updated.graphFolded = state.before.graphFolded
            library.update(updated)
            settings.layoutLibrary = library
        }
        layoutFlow.editor = nil
        layoutFlow.drag = nil
        layoutFlow.dividerDrag = nil
        layoutFlow.modifierHeld = false
        layoutFlow.quickHover = nil
        layoutFlow.editHover = nil
        layoutFlow.editNotice = nil
        layoutFlow.toolbarOrigin = nil
        layoutFlow.toolbarFrame = .zero
        layoutFlow.quickUndo = nil
        layoutFlow.quickToastActive = false
        layoutFlow.quickReadingAnchor = nil
        layoutFlow.editReadingAnchor = nil
        layoutFlow.deletionTimer?.cancel()
        layoutFlow.deletionTimer = nil
        layoutFlow.deletionPaused = false
        layoutFlow.deleted.removeAll()
        if wasEditing {
            let style = savedActiveLayoutStyle()
            settings.graphFolded = style.folded
            syncVisibilityFields(hidden: style.hidden)
            applyingLayout = true
            sidebarVisible = !style.hidden.contains(.sidebar)
            listVisible = !style.hidden.contains(.list)
            viewerVisible = !style.hidden.contains(.viewer)
            graphVisible = !style.hidden.contains(.graph)
            if terminals.isVisible != !style.hidden.contains(.terminal) {
                terminals.isVisible = !style.hidden.contains(.terminal)
            }
            applyingLayout = false
        }
    }
}
