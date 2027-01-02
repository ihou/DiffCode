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
    var editor: WindowLayout.LayoutEditSession? { didSet { locksWindowChanged?() } }
    var drag: LayoutDragState?
    var dividerDrag: LayoutDividerDragState?
    // A grip keeps sending translations from the original mouse-down even after Escape.
    @ObservationIgnored var cancelledDividerPress = false
    /// The quick-adjust modifier is down in a custom layout.
    var modifierHeld = false { didSet { locksWindowChanged?() } }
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

    /// Whether a drag may start on the top row, where the system would move the window as well: the quick-adjust
    /// modifier is down, or the editor's mask takes the whole workspace.
    var locksWindow: Bool { modifierHeld || editor != nil }
    /// Tells the window that `locksWindow` may have changed.
    @ObservationIgnored var locksWindowChanged: (() -> Void)?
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

    /// The Window Server moves a window from its title bar without asking the app. `LayoutWindow.sendEvent` keeps a
    /// top-row panel drag ours but cannot keep the window from following the pointer at the same time. So the window is
    /// not movable while a drag could start there: while the quick modifier is down, for the whole editor round, and the
    /// whole time the app is in the background, where it cannot hear the keys and the press that wakes it is too late.
    /// Any other time it moves as before.
    func syncWindowMovability() {
        guard let workspace = window as? LayoutWindow, workspace.isMovable == windowLocked else { return }
        workspace.isMovable = !windowLocked
    }

    /// Whether the workspace window is kept from moving by its title bar.
    var windowLocked: Bool { layoutFlow.locksWindow || !appIsActive }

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

    /// Starts a new layout copied from what is on screen now (its plan, sizes, visibility and folded graph), in edit
    /// mode. Nothing is added to the cards until Done.
    @discardableResult
    func startNewCustomLayout() -> Bool {
        guard !isEditingLayout, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return false }
        guard !terminals.isMaximized else {
            showToast(L("Leave the maximized terminal before editing the layout.", "请先退出终端最大化，再编辑布局。"))
            return false
        }
        clearQuickUndo()
        layoutFlow.quickHover = nil
        layoutFlow.modifierHeld = false
        let hidden = currentHiddenSet
        let plan: WindowLayout.Plan
        if let custom = activeCustomLayout {
            plan = custom.plan
        } else {
            plan = WindowLayout.plan(for: settings.layout, sizes: settings.layoutPlanSizes)
        }
        let folded = settings.graphFolded
        let suggestions = settings.layoutLibrary.suggestedName()
        let source = WindowLayout.CustomLayout(id: "", name: suggestions, plan: plan, hidden: hidden, graphFolded: folded)
        var draft = source
        draft.id = "new"
        let session = WindowLayout.LayoutEditSession(draft: draft, isNew: true, original: source)
        layoutFlow.editReadingAnchor = captureReadingAnchor()
        armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
        layoutFlow.previousResponder = window?.firstResponder
        layoutFlow.selectionVersion += 1
        layoutFlow.toolbarOrigin = nil
        layoutFlow.toolbarFrame = .zero
        layoutFlow.editNotice = nil
        layoutFlow.editHover = nil
        layoutFlow.editor = session
        return true
    }

    /// Enters full editing on the active custom layout, keeping its current arrangement on screen.
    @discardableResult
    func startEditingCustomLayout() -> Bool {
        guard !isEditingLayout, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return false }
        guard !terminals.isMaximized else {
            showToast(L("Leave the maximized terminal before editing the layout.", "请先退出终端最大化，再编辑布局。"))
            return false
        }
        guard let active = activeCustomLayout else { return false }
        clearQuickUndo()
        layoutFlow.quickHover = nil
        layoutFlow.modifierHeld = false
        let session = WindowLayout.LayoutEditSession(draft: active, isNew: false, original: active)
        layoutFlow.editReadingAnchor = captureReadingAnchor()
        armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
        layoutFlow.previousResponder = window?.firstResponder
        layoutFlow.selectionVersion += 1
        layoutFlow.toolbarOrigin = nil
        layoutFlow.toolbarFrame = .zero
        layoutFlow.editNotice = nil
        layoutFlow.editHover = nil
        // The window's switches should match the saved layout when editing begins; it never re-lays out on entry.
        applyLayoutHidden(active.hidden)
        layoutFlow.editor = session
        return true
    }

    /// Saves the edit round: new cards are created here, existing ones updated; the current arrangement is saved.
    @discardableResult
    func finishLayoutEdit() -> Bool {
        guard let session = layoutFlow.editor, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return false }
        let trimmed = session.draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            layoutFlow.editNotice = L("Please name the layout.", "请为布局取一个名字。")
            return false
        }
        guard settings.layoutLibrary.nameIsAvailable(trimmed, excluding: session.isNew ? nil : session.draft.id) else {
            layoutFlow.editNotice = L("Another layout has that name. Choose another.", "已有同名布局，请换个名字。")
            return false
        }
        armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
        var draft = session.draft
        draft.name = trimmed
        var library = settings.layoutLibrary
        if session.isNew {
            guard let added = library.add(name: trimmed, plan: draft.plan, hidden: draft.hidden, graphFolded: draft.graphFolded) else {
                layoutFlow.editNotice = L("Another layout has that name. Choose another.", "已有同名布局，请换个名字。")
                return false
            }
            if library.activeID == nil { library.lastPreset = settings.layout }
            library.activeID = added.id
            draft.id = added.id
            settings.layoutLibrary = library
        } else {
            library.update(draft)
            settings.layoutLibrary = library
        }
        if currentHiddenSet != draft.hidden {
            animateLayoutSettle { applyLayoutHidden(draft.hidden) }
        }
        settings.graphFolded = draft.graphFolded
        syncVisibilityFields(hidden: draft.hidden)
        settings.save()
        layoutFlow.editor = nil
        layoutFlow.drag = nil
        layoutFlow.editHover = nil
        layoutFlow.editNotice = nil
        layoutFlow.toolbarOrigin = nil
        layoutFlow.toolbarFrame = .zero
        layoutFlow.selectionVersion += 1
        restoreLayoutFocus()
        releaseReadingAnchor(after: 0.6)
        return true
    }

    /// Gives the keyboard back to whichever part had it before the editor took it, or to the usual panel when that
    /// part has gone away.
    private func restoreLayoutFocus() {
        let previous = layoutFlow.previousResponder
        layoutFlow.previousResponder = nil
        if let window, let view = previous as? NSView, view.window === window, !(view is LayoutHitView) {
            window.makeFirstResponder(view)
        } else {
            focusAfterHiding()
        }
    }

    /// Discards this edit round: the saved layout and the window's previous visibility come back; a new draft makes
    /// no card.
    func cancelLayoutEdit() {
        guard layoutFlow.editor != nil, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return }
        armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
        let style = savedActiveLayoutStyle()
        let restore = { [self] in
            layoutFlow.editor = nil
            layoutFlow.drag = nil
            layoutFlow.editHover = nil
            layoutFlow.editNotice = nil
            layoutFlow.toolbarOrigin = nil
            layoutFlow.toolbarFrame = .zero
            settings.graphFolded = style.folded
            applyLayoutHidden(style.hidden)
        }
        animateLayoutSettle(restore)
        syncVisibilityFields(hidden: style.hidden)
        settings.save()
        restoreLayoutFocus()
        releaseReadingAnchor(after: 0.6)
    }

    // MARK: - Full editor: visibility, undo and redo

    /// Whether the panel list may toggle `region` now, and why not when it may not.
    func editRegionAvailability(_ region: WindowLayout.Region) -> (available: Bool, reason: String?) {
        if availableRegions.contains(region) { return (true, nil) }
        if currentProject == nil { return (false, L("No project is open", "还没有打开项目")) }
        if gitMissing { return (false, L("Git was not found", "未找到 git")) }
        if currentProject?.needsAccess == true { return (false, L("The project's folder is not accessible", "项目文件夹没有访问权限")) }
        if region == .terminal, !AppEnvironment.hasTerminal { return (false, L("Terminals are not available", "终端不可用")) }
        return (false, L("Not available with this project", "当前项目不可用"))
    }

    /// Whether `region` may be hidden right now without leaving the window empty.
    func canHideRegionInEdit(_ region: WindowLayout.Region) -> Bool {
        guard let editor = layoutFlow.editor else { return false }
        if editor.draft.hidden.contains(region) { return true }
        let remaining = availableRegions.filter { !editor.draft.hidden.contains($0) && $0 != region }.count
        return remaining >= 1
    }

    /// Shows or hides a panel in the draft; one visibility change is one undo step.
    func editToggleRegion(_ region: WindowLayout.Region) {
        guard let session = layoutFlow.editor, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return }
        guard availableRegions.contains(region) else { return }
        let hiddenNow = session.draft.hidden
        let showing = hiddenNow.contains(region)
        if !showing, !canHideRegionInEdit(region) { return }
        var newHidden = hiddenNow
        if showing { newHidden.remove(region) } else { newHidden.insert(region) }
        armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
        withAnimation(layoutLayoutAnimation()) {
            var updated = session
            updated.setHidden(newHidden)
            layoutFlow.editor = updated
            applyLayoutHidden(newHidden)
        }
        layoutFlow.editNotice = nil
    }

    @discardableResult
    func undoLayoutEdit() -> Bool {
        guard var session = layoutFlow.editor, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return false }
        guard session.canUndo else { return false }
        armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
        withAnimation(layoutLayoutAnimation()) {
            _ = session.undo()
            layoutFlow.editor = session
            applyLayoutHidden(session.draft.hidden)
        }
        layoutFlow.editNotice = nil
        return true
    }

    @discardableResult
    func redoLayoutEdit() -> Bool {
        guard var session = layoutFlow.editor, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return false }
        guard session.canRedo else { return false }
        armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
        withAnimation(layoutLayoutAnimation()) {
            _ = session.redo()
            layoutFlow.editor = session
            applyLayoutHidden(session.draft.hidden)
        }
        layoutFlow.editNotice = nil
        return true
    }

    /// Two- or three-letter name editing in the toolbar; the name is not part of the undo history.
    func setLayoutEditName(_ name: String) {
        guard var session = layoutFlow.editor else { return }
        let limited = String(name.prefix(WindowLayout.LayoutLibrary.nameLimit))
        guard session.draft.name != limited else { return }
        session.draft.name = limited
        layoutFlow.editor = session
        layoutFlow.editNotice = nil
    }

    // MARK: - Pointer coordinates and hit tests

    /// Window point to the workspace's top-left coordinates (below project tabs, beside the rail).
    func layoutPoint(fromWindow location: NSPoint) -> CGPoint? {
        guard let window, let content = window.contentView else { return nil }
        let inContent = content.convert(location, from: nil)
        let top = content.isFlipped ? inContent.y : content.bounds.height - inContent.y
        return CGPoint(x: inContent.x - railWidth, y: top - tabsHeight)
    }

    func currentLayoutPointer() -> CGPoint? {
        guard let window else { return nil }
        return layoutPoint(fromWindow: window.mouseLocationOutsideOfEventStream)
    }

    func layoutHeaderRect(for region: WindowLayout.Region, in solution: WindowLayout.Solution) -> CGRect? {
        guard let rect = solution.rect(region), rect.width > 0, rect.height > 0 else { return nil }
        let height: CGFloat
        switch region {
        case .terminal:
            height = solution.atTop(region) ? titlebarHeight : UI.s(26)
        default:
            height = titlebarHeight
        }
        return CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: min(rect.height, height))
    }

    /// Whether a point lies on a divider's grab strip (the line and six points either side).
    func isOnLayoutDivider(_ point: CGPoint, in solution: WindowLayout.Solution) -> Bool {
        let slack: CGFloat = 6
        for divider in solution.dividers {
            let line = divider.line
            if divider.axis == .row {
                if point.y >= line.minY - slack, point.y <= line.maxY + slack,
                   abs(point.x - line.midX) <= slack { return true }
            } else {
                if point.x >= line.minX - slack, point.x <= line.maxX + slack,
                   abs(point.y - line.midY) <= slack { return true }
            }
        }
        return false
    }

    /// `rect` with the divider grab strips cut out; cursor rects and hover labels use these pieces so a divider keeps
    /// its resize pointer and its own drag.
    func layoutRectWithoutDividers(_ rect: CGRect, in solution: WindowLayout.Solution) -> [CGRect] {
        let slack: CGFloat = 6
        var pieces = [rect]
        for divider in solution.dividers {
            let line = divider.line
            let band: CGRect
            if divider.axis == .row {
                band = CGRect(x: line.midX - slack, y: -10_000, width: slack * 2, height: 30_000)
            } else {
                band = CGRect(x: -10_000, y: line.midY - slack, width: 30_000, height: slack * 2)
            }
            var next: [CGRect] = []
            for piece in pieces {
                guard piece.intersects(band) else {
                    next.append(piece)
                    continue
                }
                if divider.axis == .row {
                    let left = CGRect(x: piece.minX, y: piece.minY, width: max(0, band.minX - piece.minX), height: piece.height)
                    let right = CGRect(x: band.maxX, y: piece.minY, width: max(0, piece.maxX - band.maxX), height: piece.height)
                    if left.width > 0.5 { next.append(left) }
                    if right.width > 0.5 { next.append(right) }
                } else {
                    let top = CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: max(0, band.minY - piece.minY))
                    let bottom = CGRect(x: piece.minX, y: band.maxY, width: piece.width, height: max(0, piece.maxY - band.maxY))
                    if top.height > 0.5 { next.append(top) }
                    if bottom.height > 0.5 { next.append(bottom) }
                }
            }
            pieces = next
        }
        return pieces
    }

    /// The leaves a custom plan's thumbnail draws, whether shown or hidden.
    func layoutPlanRegions(_ plan: WindowLayout.Plan) -> Set<WindowLayout.Region> {
        Set(WindowLayout.regions(in: plan.root))
    }

    /// The editor toolbar's place: where it was dragged, kept inside the workspace, or the bottom centre by default.
    func layoutToolbarDefaultOrigin(size: CGSize, in bounds: CGRect) -> CGPoint {
        let margin: CGFloat = 14
        return CGPoint(x: max(margin, ((bounds.width - size.width) / 2).rounded()),
                       y: max(margin, bounds.height - size.height - 20))
    }

    func clampedLayoutToolbarOrigin(_ origin: CGPoint, size: CGSize, in bounds: CGRect) -> CGPoint {
        let margin: CGFloat = 14
        let maxX = max(margin, bounds.width - size.width - margin)
        let maxY = max(margin, bounds.height - size.height - margin)
        return CGPoint(x: min(max(margin, origin.x), maxX), y: min(max(margin, origin.y), maxY))
    }

    func layoutToolbarOrigin(size: CGSize, in bounds: CGRect) -> CGPoint {
        guard let stored = layoutFlow.toolbarOrigin else {
            return layoutToolbarDefaultOrigin(size: size, in: bounds)
        }
        return clampedLayoutToolbarOrigin(stored, size: size, in: bounds)
    }

    /// The toolbar keeps its measured frame for overlay hit testing; it does not need to drive a view update.
    func setLayoutToolbarFrame(_ frame: CGRect) {
        layoutFlow.toolbarFrame = frame
    }

    func layoutPanelRegion(at point: CGPoint, in solution: WindowLayout.Solution, skippingDividers: Bool) -> WindowLayout.Region? {
        if skippingDividers, isOnLayoutDivider(point, in: solution) { return nil }
        for (region, rect) in solution.rects where rect.contains(point) { return region }
        return nil
    }

    /// Hovering anywhere in a panel shows where to grab it. Its content keeps receiving clicks.
    func quickHoverRegion(at point: CGPoint) -> WindowLayout.Region? {
        guard activeCustomLayout != nil, !isEditingLayout, layoutFlow.modifierHeld,
              !terminals.isMaximized, singleFile == nil, popup == nil,
              layoutBounds.contains(point), let solution = currentLayoutSolution() else { return nil }
        return layoutPanelRegion(at: point, in: solution, skippingDividers: true)
    }

    private func quickHandleRegion(at point: CGPoint) -> WindowLayout.Region? {
        guard let region = quickHoverRegion(at: point), let solution = currentLayoutSolution(),
              let header = layoutHeaderRect(for: region, in: solution), header.contains(point) else { return nil }
        return region
    }

    /// Called by the AppKit overlay's hit test: whether the overlay should take a click at this layout point.
    func layoutInteractionHitTest(_ point: CGPoint) -> Bool {
        guard layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return false }
        if layoutFlow.toolbarFrame.insetBy(dx: -2, dy: -2).contains(point) { return false }
        if isEditingLayout {
            guard let solution = currentLayoutSolution() else { return false }
            return layoutPanelRegion(at: point, in: solution, skippingDividers: true) != nil
        }
        guard layoutFlow.modifierHeld, activeCustomLayout != nil else { return false }
        return quickHandleRegion(at: point) != nil
    }

    // MARK: - Pointer events

    func layoutMouseMoved(to point: CGPoint) {
        guard layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return }
        if !isEditingLayout, activeCustomLayout != nil, !layoutFlow.modifierHeld {
            // The key can still be down after a layout switch, an editor round, a closed popup or a restored panel, and
            // none of them sends flagsChanged. Arm again before the next press, while the window can still be locked.
            layoutModifierFlagsChanged(NSEvent.modifierFlags)
        }
        if isEditingLayout {
            if layoutFlow.toolbarFrame.insetBy(dx: -2, dy: -2).contains(point) {
                layoutFlow.editHover = nil
            } else if let solution = currentLayoutSolution() {
                layoutFlow.editHover = layoutPanelRegion(at: point, in: solution, skippingDividers: true)
            }
        } else {
            layoutFlow.editHover = nil
            if layoutFlow.modifierHeld {
                layoutFlow.quickHover = quickHoverRegion(at: point)
            } else {
                layoutFlow.quickHover = nil
            }
        }
    }

    func layoutMouseExited() {
        guard layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return }
        layoutFlow.quickHover = nil
        layoutFlow.editHover = nil
    }

    /// The modifier keys changed in the window: arms the quick header hint, and cancels a quick drag when the key
    /// comes up first.
    func layoutModifierFlagsChanged(_ flags: NSEvent.ModifierFlags) {
        let held = activeCustomLayout != nil && !isEditingLayout && !terminals.isMaximized && singleFile == nil
            && popup == nil && settings.layoutLibrary.modifier.isHeld(flags)
        if layoutFlow.drag?.mode == .quick, !held {
            cancelLayoutDrag()
        }
        layoutFlow.modifierHeld = held
        if held, layoutFlow.drag == nil, let point = currentLayoutPointer() {
            layoutFlow.quickHover = quickHoverRegion(at: point)
        } else if !held {
            layoutFlow.quickHover = nil
        }
    }

    func layoutMouseDown(at point: CGPoint) {
        guard layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return }
        guard let solution = currentLayoutSolution() else { return }
        if let session = layoutFlow.editor {
            guard let region = layoutPanelRegion(at: point, in: solution, skippingDividers: true) else { return }
            armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
            let base = effectivePlan(session.draft.plan, folded: session.draft.graphFolded)
            layoutFlow.editHover = region
            layoutFlow.drag = LayoutDragState(mode: .edit, region: region, start: point, pointer: point,
                                              originalPlan: base, savedPlanBefore: session.draft.plan)
            return
        }
        guard let region = quickHandleRegion(at: point), let custom = activeCustomLayout else { return }
        layoutFlow.quickReadingAnchor = captureReadingAnchor()
        let base = effectivePlan(custom.plan, folded: custom.graphFolded)
        layoutFlow.drag = LayoutDragState(mode: .quick, region: region, start: point, pointer: point,
                                          originalPlan: base, savedPlanBefore: custom.plan)
    }

    func layoutMouseDragged(to point: CGPoint) {
        guard var drag = layoutFlow.drag else { return }
        drag.pointer = point
        if !drag.lifted {
            let distance = hypot(point.x - drag.start.x, point.y - drag.start.y)
            if distance < 4.5 {
                layoutFlow.drag = drag
                return
            }
            armCurrentReadingAnchor()
            let shown = shownRegions
            let bounds = layoutBounds
            let header = Double(titlebarHeight) + 1
            let removal = drag.originalPlan.removing(drag.region, shown: shown, in: bounds, header: header)
            guard let removed = removal.plan, let lifted = removal.lifted else {
                layoutFlow.drag = nil
                return
            }
            drag.lifted = true
            drag.livePlan = removed
            drag.lift = lifted
            animateLayoutLift { layoutFlow.drag = drag }
            updateDragTarget(at: point)
            return
        }
        layoutFlow.drag = drag
        updateDragTarget(at: point)
    }

    private func updateDragTarget(at point: CGPoint) {
        guard var drag = layoutFlow.drag, drag.lifted, let live = drag.livePlan, let lift = drag.lift else { return }
        drag.pointer = point
        let bounds = layoutBounds
        let header = Double(titlebarHeight) + 1
        let shown = shownRegions
        guard bounds.width > 0, bounds.height > 0 else {
            drag.target = nil; drag.side = nil; drag.valid = false; drag.candidate = nil
            layoutFlow.drag = drag
            return
        }
        let solution = WindowLayout.solve(live, shown: shown, in: bounds, header: header)
        guard let hit = solution.rects.first(where: { $0.1.contains(point) }) else {
            drag.target = nil; drag.side = nil; drag.valid = false; drag.candidate = nil
            layoutFlow.drag = drag
            return
        }
        let (target, rect) = hit
        let side = WindowLayout.dockSide(at: point, in: rect)
        if drag.target == target, drag.side == side {
            layoutFlow.drag = drag
            return
        }
        drag.target = target
        drag.side = side
        if let candidate = live.inserting(lift, onto: target, side: side, shown: shown, in: bounds, header: header) {
            drag.candidate = candidate
            drag.valid = true
        } else {
            drag.candidate = nil
            drag.valid = false
        }
        layoutFlow.drag = drag
    }

    func layoutMouseUp(at point: CGPoint) {
        guard var drag = layoutFlow.drag else { return }
        drag.pointer = point
        guard drag.lifted else {
            layoutFlow.drag = nil
            if drag.mode == .quick { layoutFlow.quickReadingAnchor = nil }
            return
        }
        layoutFlow.drag = drag
        updateDragTarget(at: point)
        guard let finished = layoutFlow.drag else { return }
        commitLayoutDrag(finished)
    }

    private func savedPlan(_ candidate: WindowLayout.Plan, for drag: LayoutDragState, folded: Bool) -> WindowLayout.Plan {
        guard folded, let height = drag.savedPlanBefore.graphFixedLength else { return candidate }
        return candidate.settingGraphLength(height)
    }

    private func commitLayoutDrag(_ drag: LayoutDragState) {
        let candidate = drag.valid ? drag.candidate : nil
        switch drag.mode {
        case .edit:
            armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
            animateLayoutSettle {
                if let candidate, var session = layoutFlow.editor {
                    let folded = session.draft.graphFolded
                    session.setPlan(savedPlan(candidate, for: drag, folded: folded))
                    layoutFlow.editor = session
                }
                layoutFlow.drag = nil
            }
            layoutFlow.quickReadingAnchor = nil
        case .quick:
            guard let custom = activeCustomLayout else {
                animateLayoutSettle { layoutFlow.drag = nil }
                layoutFlow.quickReadingAnchor = nil
                return
            }
            let previous = custom
            let anchor = layoutFlow.quickReadingAnchor
            armReadingAnchor(anchor, hold: 0)
            if let candidate {
                let saved = savedPlan(candidate, for: drag, folded: custom.graphFolded)
                if saved != custom.plan {
                    var library = settings.layoutLibrary
                    var updated = custom
                    updated.plan = saved
                    library.update(updated)
                    settings.layoutLibrary = library
                    settings.save()
                    animateLayoutSettle { layoutFlow.drag = nil }
                    layoutFlow.quickUndo = LayoutQuickUndo(layoutID: updated.id, previous: previous, anchor: anchor)
                    showQuickMoveToast(region: drag.region)
                } else {
                    animateLayoutSettle { layoutFlow.drag = nil }
                }
            } else {
                animateLayoutSettle { layoutFlow.drag = nil }
            }
            layoutFlow.quickReadingAnchor = nil
            releaseReadingAnchor(after: 0.6)
        }
    }

    /// Cancels the drag in the air: Esc, the quick modifier going up, or the window losing focus.
    func cancelLayoutDrag() {
        guard let drag = layoutFlow.drag else { return }
        if drag.lifted, drag.mode == .edit {
            armReadingAnchor(layoutFlow.editReadingAnchor, hold: 0)
        } else if drag.mode == .quick {
            armReadingAnchor(layoutFlow.quickReadingAnchor, hold: 0)
        }
        if drag.lifted {
            animateLayoutSettle { layoutFlow.drag = nil }
        } else {
            layoutFlow.drag = nil
        }
        layoutFlow.quickReadingAnchor = nil
        if drag.mode == .quick {
            releaseReadingAnchor(after: 0.6)
        }
    }

    /// Cancels whatever drag is running when the window loses focus or Escape is pressed.
    func cancelLayoutGesture() {
        if layoutFlow.dividerDrag != nil { cancelLayoutDividerDrag() }
        if layoutFlow.drag != nil { cancelLayoutDrag() }
        layoutFlow.modifierHeld = false
        layoutFlow.quickHover = nil
        layoutFlow.editHover = nil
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

    // MARK: - Quick move undo

    private func showQuickMoveToast(region: WindowLayout.Region) {
        let title = layoutRegionTitle(region)
        let text = L("Moved \(title)", "已移动\(title)")
        layoutFlow.quickToastActive = true
        showToast(text, action: ToastAction(title: L("Undo", "撤销")) { [weak self] in
            self?.undoQuickLayoutMove()
        })
    }

    func undoQuickLayoutMove() {
        guard let undo = layoutFlow.quickUndo else { return }
        let hadToast = layoutFlow.quickToastActive
        layoutFlow.quickUndo = nil
        layoutFlow.quickToastActive = false
        if hadToast { dismissToast() }
        guard let current = settings.layoutLibrary.layout(undo.layoutID) else { return }
        armReadingAnchor(undo.anchor ?? captureReadingAnchor())
        var library = settings.layoutLibrary
        var restored = current
        restored.plan = undo.previous.plan
        restored.hidden = undo.previous.hidden
        restored.graphFolded = undo.previous.graphFolded
        library.update(restored)
        withAnimation(layoutSettleAnimation()) {
            settings.layoutLibrary = library
            settings.graphFolded = restored.graphFolded
            applyLayoutHidden(restored.hidden)
        }
        syncVisibilityFields(hidden: restored.hidden)
        settings.save()
    }

    func clearQuickUndo(dismissToast dismiss: Bool = true) {
        guard layoutFlow.quickUndo != nil || layoutFlow.quickToastActive else { return }
        layoutFlow.quickUndo = nil
        if dismiss, layoutFlow.quickToastActive { dismissToast() }
        layoutFlow.quickToastActive = false
    }

    // MARK: - Modifier, rename, copy, delete

    func setLayoutModifier(_ modifier: WindowLayout.QuickModifier) {
        guard settings.layoutLibrary.modifier != modifier else { return }
        var library = settings.layoutLibrary
        library.modifier = modifier
        settings.layoutLibrary = library
        settings.save()
        if let point = currentLayoutPointer(), layoutFlow.modifierHeld {
            layoutFlow.modifierHeld = false
            layoutFlow.quickHover = nil
            _ = point
        }
    }

    func askRenameCustomLayout(_ id: String) {
        guard let layout = settings.layoutLibrary.layout(id) else { return }
        var request = DialogRequest(
            style: .info, symbol: "square.grid.2x2",
            title: L("Rename Layout", "重命名布局"),
            message: L("Give this layout a name you can recognise.", "为这份布局取一个便于辨认的名称。"),
            confirmTitle: L("Save", "保存"))
        request.input = .init(placeholder: L("Layout name", "布局名称"), text: layout.name,
                              selection: NSRange(location: 0, length: (layout.name as NSString).length),
                              problem: { [weak self] text in
            guard let self else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return L("Please enter a name.", "请输入名称。") }
            if trimmed.count > WindowLayout.LayoutLibrary.nameLimit {
                return L("At most 24 characters.", "最多 24 个字符。")
            }
            if !self.settings.layoutLibrary.nameIsAvailable(trimmed, excluding: id) {
                return L("Another layout has that name.", "已有同名布局。")
            }
            return nil
        })
        request.onSubmit = { [weak self] text in _ = self?.renameCustomLayout(id, to: text) }
        ask(request)
    }

    @discardableResult
    func renameCustomLayout(_ id: String, to name: String) -> Bool {
        guard !isEditingLayout else { return false }
        var library = settings.layoutLibrary
        guard library.rename(id, to: name) else { return false }
        settings.layoutLibrary = library
        settings.save()
        return true
    }

    func askCopyCustomLayout(_ id: String) {
        guard let layout = settings.layoutLibrary.layout(id) else { return }
        let suffix = L(" copy", " 副本")
        let base = layout.name + suffix
        let suggestion = settings.layoutLibrary.uniqueName(base)
        var request = DialogRequest(
            style: .info, symbol: "plus.square.on.square",
            title: L("Duplicate Layout", "复制布局"),
            message: L("Give the copy a name. It keeps this layout's arrangement, sizes and visibility.",
                       "为这份布局取一个便于辨认的名称。副本会保留它的排列、尺寸和显隐。"),
            confirmTitle: L("Create Copy", "创建副本"))
        request.input = .init(placeholder: L("Layout name", "布局名称"), text: suggestion,
                              selection: NSRange(location: 0, length: (suggestion as NSString).length),
                              problem: { [weak self] text in
            guard let self else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return L("Please enter a name.", "请输入名称。") }
            if trimmed.count > WindowLayout.LayoutLibrary.nameLimit {
                return L("At most 24 characters.", "最多 24 个字符。")
            }
            if !self.settings.layoutLibrary.nameIsAvailable(trimmed) {
                return L("Another layout has that name.", "已有同名布局。")
            }
            return nil
        })
        request.onSubmit = { [weak self] text in _ = self?.copyCustomLayout(id, named: text) }
        ask(request)
    }

    @discardableResult
    func copyCustomLayout(_ id: String, named name: String) -> Bool {
        guard !isEditingLayout, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return false }
        var library = settings.layoutLibrary
        guard let made = library.copy(id, named: name) else { return false }
        clearQuickUndo()
        layoutFlow.quickHover = nil
        layoutFlow.modifierHeld = false
        layoutFlow.selectionVersion += 1
        let anchor = captureReadingAnchor()
        armReadingAnchor(anchor)
        if library.activeID == nil { library.lastPreset = settings.layout }
        library.activeID = made.id
        animateLayoutSettle {
            settings.layoutLibrary = library
            settings.graphFolded = made.graphFolded
            applyLayoutHidden(made.hidden)
        }
        syncVisibilityFields(hidden: made.hidden)
        settings.save()
        return true
    }

    /// Deletes a card at once, with no confirmation; deleting the layout in use switches back to the last built-in
    /// plan (Terminal Right when none was picked yet). The bottom notice can put it back.
    func deleteCustomLayout(_ id: String) {
        guard !isEditingLayout, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return }
        clearQuickUndo()
        layoutFlow.quickHover = nil
        layoutFlow.modifierHeld = false
        var library = settings.layoutLibrary
        guard let removed = library.remove(id) else { return }
        let recordVersion: Int
        if removed.wasActive {
            let fallback = library.lastPreset ?? .terminalRight
            layoutFlow.selectionVersion += 1
            recordVersion = layoutFlow.selectionVersion
            let anchor = captureReadingAnchor()
            armReadingAnchor(anchor)
            let hidden = settings.presetHiddenRegions
            animateLayoutSettle {
                library.selectPreset(fallback)
                settings.layout = fallback
                settings.layoutLibrary = library
                settings.graphFolded = settings.presetGraphFolded
                applyLayoutHidden(hidden)
            }
            syncVisibilityFields(hidden: hidden)
        } else {
            recordVersion = layoutFlow.selectionVersion
            settings.layoutLibrary = library
        }
        settings.save()
        layoutFlow.deleted.append(LayoutDeletedRecord(removed: removed, selectionVersion: recordVersion))
        restartDeletionNotice(seconds: 8)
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

    // MARK: Deletion notice

    private func restartDeletionNotice(seconds: TimeInterval) {
        layoutFlow.deletionTimer?.cancel()
        layoutFlow.deletionPaused = false
        layoutFlow.deletionRemaining = seconds
        layoutFlow.deletionStarted = Date()
        let work = DispatchWorkItem { [weak self] in self?.expireDeletedLayouts() }
        layoutFlow.deletionTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func pauseDeletionNotice() {
        guard !layoutFlow.deleted.isEmpty, !layoutFlow.deletionPaused else { return }
        layoutFlow.deletionTimer?.cancel()
        layoutFlow.deletionTimer = nil
        let elapsed = Date().timeIntervalSince(layoutFlow.deletionStarted)
        layoutFlow.deletionRemaining = max(0, layoutFlow.deletionRemaining - elapsed)
        layoutFlow.deletionPaused = true
    }

    func resumeDeletionNotice() {
        guard !layoutFlow.deleted.isEmpty, layoutFlow.deletionPaused else { return }
        layoutFlow.deletionPaused = false
        layoutFlow.deletionStarted = Date()
        let seconds = max(0.05, layoutFlow.deletionRemaining)
        let work = DispatchWorkItem { [weak self] in self?.expireDeletedLayouts() }
        layoutFlow.deletionTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func expireDeletedLayouts() {
        guard !layoutFlow.deletionPaused, !layoutFlow.deleted.isEmpty else { return }
        layoutFlow.deleted.removeAll()
        layoutFlow.deletionTimer = nil
    }

    func dismissDeletionNotice() {
        layoutFlow.deletionTimer?.cancel()
        layoutFlow.deletionTimer = nil
        layoutFlow.deletionPaused = false
        layoutFlow.deleted.removeAll()
    }

    /// Puts the most recently deleted card back in its old place. If it was the layout in use and nothing else was
    /// selected or edited since, the window returns to it too; otherwise the current layout stays.
    func undoDeleteCustomLayout() {
        guard !isEditingLayout, layoutFlow.drag == nil, layoutFlow.dividerDrag == nil else { return }
        guard let record = layoutFlow.deleted.popLast() else { return }
        layoutFlow.deletionTimer?.cancel()
        layoutFlow.deletionTimer = nil
        layoutFlow.deletionPaused = false
        var library = settings.layoutLibrary
        let restored = library.restore(record.removed)
        let shouldActivate = record.removed.wasActive && record.selectionVersion == layoutFlow.selectionVersion
        if shouldActivate {
            layoutFlow.selectionVersion += 1
            layoutFlow.quickHover = nil
            layoutFlow.modifierHeld = false
            let anchor = captureReadingAnchor()
            armReadingAnchor(anchor)
            animateLayoutSettle {
                library.activeID = restored.id
                settings.layoutLibrary = library
                settings.graphFolded = restored.graphFolded
                applyLayoutHidden(restored.hidden)
            }
            syncVisibilityFields(hidden: restored.hidden)
        } else {
            settings.layoutLibrary = library
        }
        settings.save()
        if !layoutFlow.deleted.isEmpty {
            restartDeletionNotice(seconds: 8)
        }
    }
}
