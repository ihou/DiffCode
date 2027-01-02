import AppKit
import SwiftUI

/// Which parts of the window show, and the floor plan that places them (#43).
extension AppStore {
    typealias Region = WindowLayout.Region

    /// The parts this window can show now: the list, the terminals and the graph need a project to show.
    var availableRegions: Set<Region> {
        var regions: Set<Region> = [.sidebar, .viewer]
        if let project = currentProject, !gitMissing, !project.needsAccess {
            regions.formUnion([.list, .graph])
            if AppEnvironment.hasTerminal { regions.insert(.terminal) }
        }
        return regions
    }

    /// The part's own switch.
    func isOn(_ region: Region) -> Bool {
        switch region {
        case .sidebar: sidebarVisible
        case .list: listVisible
        case .viewer: viewerVisible
        case .terminal: terminals.isVisible
        case .graph: graphVisible
        }
    }

    /// What shows: the parts switched on that can show. Without a project (or git, or access to it) the viewer's place
    /// holds the welcome or the notice, whatever its switch says; and a window never shows nothing.
    var shownRegions: Set<Region> {
        var shown = availableRegions.filter(isOn)
        if gitMissing || currentProject.map({ $0.needsAccess }) ?? true { shown.insert(.viewer) }
        if shown.isEmpty { shown.insert(.viewer) }
        return shown
    }

    /// What a drawing of the plan holds: the four usual parts, shown or not, and the graph while it is docked (#165).
    var drawnRegions: Set<Region> { graphVisible ? Region.usual.union([.graph]) : Region.usual }

    /// The plan with what shows, at a size where everything fits: what lies in which corner does not depend on how big
    /// the window is.
    var layoutShape: WindowLayout.Solution {
        layoutSolution(in: CGRect(x: 0, y: 0, width: 4000, height: 3000), header: WindowLayout.viewerHeader)
    }

    /// The part's header is the leftmost thing in the title bar, so it leaves room for the traffic lights. The sidebar
    /// does that of its own. With the projects as tabs (#64) the tabs' row is the title bar, and no header is in it.
    func isUnderTrafficLights(_ region: Region) -> Bool {
        if singleFile != nil { return !isFullScreen }
        return !isFullScreen && !usesTabs && !hasOwnHeader && region != .sidebar && layoutShape.topLeft == region
    }

    /// The part's header carries the layout button: the viewer's, or with the viewer hidden, the top right one.
    func hostsSwitches(_ region: Region) -> Bool { !hasNoProjects && layoutShape.switchesHost == region }

    /// The part's top edge is the window's, so its header lies in the title bar's row (below the tabs, #64, it does not).
    func isAtTop(_ region: Region) -> Bool { singleFile != nil || (!usesTabs && !hasOwnHeader && layoutShape.atTop(region)) }

    // MARK: Switching

    /// A part's switch was clicked: shows or hides it. With ⌥, shows that part alone, and a second ⌥-click puts back
    /// what showed before.
    func clickSwitch(_ region: Region, alone: Bool = (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.option)) {
        if alone { return showAlone(region) }
        switch region {
        case .sidebar: toggleSidebar()
        case .list: toggleList()
        case .viewer: toggleViewer()
        case .terminal:
            // A switch, unlike ⌥F12: a terminal on screen hides even when the keyboard is elsewhere.
            if terminals.isVisible { hideTerminals() } else { terminals.toggle() }
        case .graph: toggleGraph()
        }
    }

    /// The last part that shows stays: hiding it would leave the window empty.
    func canHide(_ region: Region) -> Bool {
        let shown = shownRegions
        return !shown.contains(region) || shown.count > 1
    }

    private func refuseHiding() {
        NSSound.beep()
        showToast(L("One part of the window always stays", "窗口里至少要留一块"))
    }

    func toggleViewer() {
        guard availableRegions.contains(.list) else { return }
        if viewerVisible {
            guard canHide(.viewer) else { return refuseHiding() }
            let hadFocus = viewerHasFocus
            panelsBeforeMaximize = nil
            withAnimation(.snappy(duration: 0.2)) { viewerVisible = false }
            if hadFocus { focusAfterHiding() }
        } else {
            withAnimation(.snappy(duration: 0.2)) { viewerVisible = true }
        }
    }

    /// The last part that showed went away by itself (its last terminal was closed): the viewer comes back.
    func ensureSomethingShows() {
        if availableRegions.filter(isOn).isEmpty { viewerVisible = true }
    }

    func hideTerminals() {
        guard canHide(.terminal) else { return refuseHiding() }
        terminals.hide()
    }

    /// Shows the viewer if it was hidden, as picking a file to look at does (⏎ or a double-click in a list).
    func revealViewer() {
        guard !viewerVisible, availableRegions.contains(.viewer) else { return }
        withAnimation(.snappy(duration: 0.2)) { viewerVisible = true }
    }

    /// Only this part shows (⌥-click on its switch); again, and what showed before comes back.
    func showAlone(_ region: Region) {
        guard availableRegions.contains(region) else { return }
        let shown = shownRegions
        if shown == [region] {
            apply(panelsBeforeMaximize ?? availableRegions.subtracting([.graph]))
            panelsBeforeMaximize = nil
        } else {
            panelsBeforeMaximize = shown
            apply([region])
        }
    }

    /// ⇧⌘F12: the viewer alone, and back.
    func toggleMaximizeViewer() { showAlone(.viewer) }

    private func apply(_ regions: Set<Region>) {
        let hadFocus = keyboardRegion
        applyingLayout = true
        withAnimation(layoutLayoutAnimation()) {
            sidebarVisible = regions.contains(.sidebar)
            listVisible = regions.contains(.list)
            viewerVisible = regions.contains(.viewer)
            graphVisible = regions.contains(.graph)
            terminals.isVisible = regions.contains(.terminal)
        }
        applyingLayout = false
        // Brought back without taking the keyboard, with a shell if the project has none yet.
        if regions.contains(.terminal), let project = currentProject, !terminals.hasSessions(project) {
            terminals.open(in: project, takeFocus: false)
        }
        if let hadFocus, !regions.contains(hadFocus) { focusAfterHiding() }
        layoutVisibilityChanged()
    }

    /// Lays the window out by another floor plan. Every window follows: the plan is one setting.
    func setLayout(_ preset: WindowLayout.Preset) {
        selectPresetLayout(preset)
    }

    // MARK: The Git graph as a part of the window (#165)

    /// The graph is on screen over the list and the viewer, maybe folded.
    var graphDocked: Bool { shownRegions.contains(.graph) }

    /// The docked graph shows its toolbar alone. It folds only over something the room goes to.
    var graphFolded: Bool { settings.graphFolded && canFoldGraph }
    var canFoldGraph: Bool {
        if let editor = layoutFlow.editor {
            return editor.draft.plan.graphFixedLength != nil && !editor.draft.hidden.contains(.graph)
        }
        if let custom = activeCustomLayout {
            return custom.plan.graphFixedLength != nil && !custom.hidden.contains(.graph)
        }
        return layoutShape.dividers.contains { $0.key == .graphHeight }
    }

    /// The graph is docked with its commits on screen.
    var graphIsOpen: Bool { graphDocked && !graphFolded }

    /// Docks the graph over the list and the viewer, or lets go of it: it drops down from a branch again.
    func toggleGraph() {
        guard availableRegions.contains(.graph) else { return }
        panelsBeforeMaximize = nil
        if graphVisible {
            guard canHide(.graph) else { return refuseHiding() }
            let hadFocus = keyboardRegion == .graph
            withAnimation(.snappy(duration: 0.2)) { graphVisible = false }
            syncDockedGraph()
            if hadFocus { focusAfterHiding() }
            return
        }
        settings.graphFolded = false
        if let custom = activeCustomLayout, !isEditingLayout {
            var library = settings.layoutLibrary
            var updated = custom
            updated.graphFolded = false
            library.update(updated)
            settings.layoutLibrary = library
            settings.save()
        } else if var session = layoutFlow.editor {
            session.setGraphFolded(false)
            layoutFlow.editor = session
        } else {
            settings.presetGraphFolded = false
        }
        // From the dropdown, with what it shows and the keyboard.
        let fromDropdown = popup == .gitGraph
        withAnimation(.snappy(duration: 0.2)) { graphVisible = true }
        if fromDropdown { dismissPopup(restoreFocus: false) }
        syncDockedGraph()
        guard fromDropdown else { return }
        // Only a commit picked in it takes the place of the one the Log shows (#179).
        if !gitGraph.pickedByHand, let project = currentProject { showLogPickInGraph(project) }
        gitGraph.focusGraph()
    }

    /// The docked graph shows the project on screen. Folded or not docked, it lets go of its commits.
    func syncDockedGraph() {
        guard popup != .gitGraph, !graphUnderDialog else { return }
        guard graphIsOpen, let project = currentProject else { return gitGraph.release() }
        if gitGraph.projectID != project.id || (gitGraph.rows.isEmpty && !gitGraph.isLoading) {
            gitGraph.prepare(for: project, takesKeyboard: false)
            // What the Log shows already is what is picked in it (#179).
            showLogPickInGraph(project)
        }
    }

    /// Folds the docked graph to its toolbar, or opens it as tall as it was.
    func setGraphFolded(_ folded: Bool) {
        guard settings.graphFolded != folded else { return }
        let hadFocus = keyboardRegion == .graph
        let anchor = captureReadingAnchor()
        armReadingAnchor(anchor)
        withAnimation(.snappy(duration: 0.2)) {
            settings.graphFolded = folded
            if let custom = activeCustomLayout, !isEditingLayout {
                var library = settings.layoutLibrary
                var updated = custom
                updated.graphFolded = folded
                library.update(updated)
                settings.layoutLibrary = library
            } else if var session = layoutFlow.editor {
                session.setGraphFolded(folded)
                layoutFlow.editor = session
            } else {
                settings.presetGraphFolded = folded
            }
        }
        if !isEditingLayout { settings.save() }
        syncDockedGraph()
        if folded, hadFocus { leaveGraph() }
    }

    /// The line under the docked graph was dragged, from where it made the graph `start` tall. To little more than the
    /// toolbar, the graph folds, and opens again as tall as before the drag.
    func dragGraph(to height: Double, from start: Double) {
        let least = Double(UI.s(120))
        let folds = height < least
        if !folds || start >= least { settings.graphHeight = (folds ? start : height).rounded() }
        if folds != settings.graphFolded {
            settings.graphFolded = folds
            settings.presetGraphFolded = folds
            syncDockedGraph()
        }
    }

    /// The keyboard to the docked graph, opened if it was folded.
    func focusDockedGraph() {
        setGraphFolded(false)
        syncDockedGraph()
        gitGraph.focusGraph()
    }

    /// Out of the docked graph, back to the list or what shows.
    func leaveGraph() {
        if listVisible, !listIsMessage { focusList() } else { focusAfterHiding() }
    }

    // MARK: The file tree as a tab (#167)

    /// The file tree is the tab on top in the list. A group's changes have no such tab.
    func showsFilesTab(_ project: Project) -> Bool {
        settings.treeInList && project.showsFiles && groupInView == nil
    }

    /// The file tree is on screen: in the sidebar, or as the tab on top in the list.
    var treeShows: Bool {
        settings.treeInList ? listVisible && currentProject.map(showsFilesTab) == true : sidebarVisible
    }

    /// How wide the file tree is, about: as wide as the sidebar, or as the list.
    var treeWidth: Double {
        guard settings.treeInList else { return settings.sidebarWidth }
        return layoutShape.rect(.list).map { Double($0.width) } ?? settings.listWidth
    }

    /// Brings the file tree up, wherever it is.
    func showTree() {
        if settings.treeInList {
            if !listVisible { withAnimation(.snappy(duration: 0.2)) { listVisible = true } }
            if groupInView != nil { selectedGroup = nil }
            currentProject?.showsFiles = true
        } else if !sidebarVisible {
            withAnimation(.snappy(duration: 0.2)) { sidebarVisible = true }
        }
    }

    /// Puts the file tree beside Changes and Log, where it shows at once, or back under the projects.
    func setTreeInList(_ inList: Bool) {
        guard settings.treeInList != inList else { return }
        settings.treeInList = inList
        settings.save()
        showTree()
    }

    // MARK: Focus

    /// The part the keyboard is in, as far as it can tell.
    var keyboardRegion: Region? {
        if viewerHasFocus { return .viewer }
        if terminals.focusedID != nil { return .terminal }
        guard let name = focusedListName else { return nil }
        if KeyboardListName.isGraph(name) { return popup == .gitGraph ? nil : .graph }
        if name == KeyboardListName.tree, settings.treeInList { return .list }
        return KeyboardListName.isSidebar(name) ? .sidebar : .list
    }

    var viewerHasFocus: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        if let container = viewer.container, responder.isDescendant(of: container) { return true }
        if let page = viewer.markdownView, responder.isDescendant(of: page) { return true }
        return false
    }

    /// A part with the keyboard was hidden: the keyboard goes to what shows, the viewer first.
    func focusAfterHiding() {
        let shown = shownRegions
        if shown.contains(.viewer), viewerVisible {
            viewer.focusCanvas()
        } else if shown.contains(.list) {
            focusList()
        } else if shown.contains(.sidebar), !settings.treeInList, currentProject != nil {
            focusTree()
        } else if shown.contains(.terminal), let project = currentProject, let session = terminals.active(for: project) {
            terminals.focus(session)
        } else if shown.contains(.graph) {
            focusDockedGraph()
        } else {
            window?.makeFirstResponder(nil)
        }
    }
}
