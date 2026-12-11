import Foundation

/// A tab along the top of the window (#64): a project or group at the top level of the list, with what is under it.
struct TopTab: Identifiable {
    enum Kind {
        case project(UUID)
        /// A plain folder the user added, and the projects at its top level (indices, as in `ProjectTree.Line`).
        case group(String, [Int])
    }

    /// What a tab goes back to when clicked: the project last on screen in it, or a group's changes.
    enum Pick: Equatable {
        case project(UUID)
        case group
    }

    /// Its block's key (`AppStore.lineKey`): the project's path, or the group's folder.
    let key: String
    let kind: Kind
    /// The top-level projects it moves with: the project, or the group's.
    let roots: [UUID]
    /// Every project in it, those under the others included.
    let projects: [Project]
    /// Set aside as less used.
    let aside: Bool

    var id: String { key }
}

/// The projects as tabs along the top of the window (#64), the other way to show them than the sidebar's list: one
/// tab for each project or group at the top level, in the list's order. What is under it (repositories inside it,
/// linked work trees, a group's repositories) shows at the top of the sidebar. Both ways keep the same list: its
/// order, its groups and what is set aside as less used.
extension AppStore {
    /// Whether the projects show as tabs: as set, in the main window (a window of one folder keeps its list).
    var usesTabs: Bool { settings.projectTabs && single == nil }

    /// The height of the row of tabs (nothing without it): the title bar's, the traffic lights' row.
    var tabsHeight: CGFloat { usesTabs ? titlebarHeight : 0 }

    func setProjectTabs(_ on: Bool) {
        guard settings.projectTabs != on else { return }
        settings.projectTabs = on
        settings.save()
    }

    /// The tabs: the blocks not set aside, then those that are, each in the list's order.
    var projectTabs: [TopTab] {
        let parts = projectSections(projectLines)
        let parents = projectParents
        func tab(_ line: ProjectTree.Line, aside: Bool) -> TopTab {
            switch line {
            case .group(let index, let members):
                return TopTab(key: lineKey(line), kind: .group(projectGroups[index], members), roots: blockRoots(line),
                              projects: projects(inGroup: members), aside: aside)
            case .project(let row):
                let all = [row.index] + ProjectTree.descendants(of: row.index, parents: parents)
                return TopTab(key: lineKey(line), kind: .project(projects[row.index].id), roots: blockRoots(line),
                              projects: all.map { projects[$0] }, aside: aside)
            }
        }
        return parts.kept.filter(ProjectTree.isTopLevel).map { tab($0, aside: false) }
            + parts.aside.filter(ProjectTree.isTopLevel).map { tab($0, aside: true) }
    }

    /// The key of the tab a project is in: its top-level project's, or that one's group's.
    func tabKey(of project: Project) -> String? {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return nil }
        let top = ProjectTree.ancestors(of: index, parents: projectParents).last ?? index
        let key = projects[top].key
        return ProjectTree.group(of: key, in: projectGroups).map { projectGroups[$0] } ?? key
    }

    /// The tab on screen: the group whose changes show, or the current project's.
    var activeTab: String? {
        if let folder = groupInView { return folder }
        return currentProject.flatMap(tabKey(of:))
    }

    /// The tabs in the row, in its order: those not set aside, and the one on screen if it is.
    var shownTabs: [TopTab] {
        let active = activeTab
        return projectTabs.filter { !$0.aside || $0.key == active }
    }

    /// The tab beside the one on screen, as a browser's ⌥⌘→ and ⌥⌘← go: from the last round to the first.
    func selectTab(offset: Int) {
        let tabs = shownTabs
        guard !tabs.isEmpty else { return }
        let next: Int
        if let at = activeTab.flatMap({ key in tabs.firstIndex { $0.key == key } }) {
            next = ((at + offset) % tabs.count + tabs.count) % tabs.count
        } else {
            next = offset > 0 ? 0 : tabs.count - 1
        }
        pickTab(tabs[next].key)
    }

    /// The sidebar's lines for a tab: its top-level line and what is under it, as the list would show them.
    func tabLines(_ key: String) -> [ProjectTree.Line] {
        var inside = false
        return projectLines.filter { line in
            if ProjectTree.isTopLevel(line) { inside = lineKey(line) == key }
            return inside
        }
    }

    /// A click on a tab: back to what was on screen in it, else its project, or a group's changes.
    func pickTab(_ key: String) {
        let current = activeTab
        guard current != key else { return }
        if let current {
            tabPicks[current] = groupInView != nil ? .group : (selectedProjectID.map(TopTab.Pick.project) ?? .group)
        }
        guard let tab = projectTabs.first(where: { $0.key == key }) else { return }
        if case .project(let id) = tabPicks[key], let project = tab.projects.first(where: { $0.id == id }) {
            select(project)
            return
        }
        switch tab.kind {
        case .group(let folder, _): selectGroup(folder)
        case .project(let id): if let project = projects.first(where: { $0.id == id }) { select(project) }
        }
    }

    /// The tab's × (#64): out of the app, as the list's Remove does; nothing on disk changes. What the tab holds goes
    /// with it, the repositories inside the project too (else each would come up as a tab of its own); the work trees
    /// git lists go with their repository, as they always do. They come back from the toast's Undo where they were; a
    /// group asks first, as in the list.
    func closeTab(_ key: String) {
        guard let tab = projectTabs.first(where: { $0.key == key }) else { return }
        switch tab.kind {
        case .group(let folder, let members):
            removeGroup(folder, members: members)
        case .project(let id):
            guard let root = projects.first(where: { $0.id == id }) else { return }
            let inTab = Set(tab.projects.map(\.id))
            let gone = projects.enumerated().filter { inTab.contains($0.element.id) && !$0.element.isDerived }
            // The tab beside it comes on screen, as a browser does: the next one, or at the end the one before.
            var neighbour: String?
            if activeTab == key {
                let tabs = projectTabs.filter { !$0.aside || $0.key == key }
                if let at = tabs.firstIndex(where: { $0.key == key }) {
                    neighbour = tabs.indices.contains(at + 1) ? tabs[at + 1].key : (at > 0 ? tabs[at - 1].key : nil)
                }
            }
            for (_, project) in gone { remove(project) }
            tabPicks[key] = nil
            if let neighbour { pickTab(neighbour) }
            let places = gone.map { (url: $0.element.url, index: $0.offset) }
            let rootURL = root.url
            let inside = gone.count - 1
            let message = inside == 0
                ? L("Removed \(root.name) from \(appName)", "已从 \(appName) 中移除 \(root.name)")
                : L("Removed \(root.name) and the \(inside) \(inside == 1 ? "repository" : "repositories") in it from \(appName)",
                    "已从 \(appName) 中移除 \(root.name) 和里面的 \(inside) 个仓库")
            showToast(message, action: ToastAction(title: L("Undo", "撤销")) { [weak self] in self?.restoreProjects(places, root: rootURL) })
        }
    }

    /// Projects removed by a tab's ×, back in the list where each was, `root` on screen.
    func restoreProjects(_ places: [(url: URL, index: Int)], root: URL) {
        var back: [Project] = []
        var unreachable: [URL] = []
        for place in places.sorted(by: { $0.index < $1.index }) {
            let key = place.url.projectKey
            guard !projects.contains(where: { $0.key == key }) else { continue }
            // In the sandbox its folder was given up with it: asked for again, as when it was first added.
            guard place.url.isSSH || FolderAccess.shared.covers(place.url.path) else {
                unreachable.append(place.url)
                continue
            }
            let project = Project(url: place.url)
            addInstalled(project)
            if let at = projects.firstIndex(where: { $0.id == project.id }) {
                projects.remove(at: at)
                projects.insert(project, at: min(place.index, projects.count))
            }
            back.append(project)
        }
        // Their work trees once they are all in place: those found come in after them.
        for project in back { syncWorktrees(of: project, force: true) }
        if let project = projects.first(where: { $0.key == root.projectKey }) { select(project) }
        persistProjects()
        if !unreachable.isEmpty { addProjects(unreachable) }
    }
}
