import AppKit
import Observation
import SwiftUI

enum Popup: Equatable {
    case quickOpen
    case findInPath
    case goToLine
    /// The headings of the Markdown file on screen (#42).
    case outline
    case keymap
    case settings
    /// Branches and the commit graph, dropped down from the branch button.
    case gitGraph
    /// A question or notice (`AppStore.dialog`).
    case dialog
}

struct RecentFile: Hashable {
    var projectID: UUID
    var path: String
}

/// One window's state: its project list, the viewer, and the transient popups. The main window has the project list
/// the user keeps; a window of one folder's repositories (`single`) lists those alone (#27).
@MainActor
@Observable
final class AppStore {
    /// The folder this window lists the repositories of; nil for the main window.
    let single: SingleRepository?
    let settings = Settings.shared
    let viewer = ViewerModel()
    let quickOpen = QuickOpenModel()
    let finder = FindInPathModel()
    let terminals = TerminalManager()
    let gitGraph = GitGraphModel()
    /// Waits for the keys of a command's new shortcut in the keymap (#74).
    let shortcutRecorder = ShortcutRecorder()
    /// Where each project's branch sits in the sidebar, in window coordinates: ⌥⌘B opens the graph under it.
    @ObservationIgnored var branchLabelFrames: [UUID: CGRect] = [:]
    /// With the projects as tabs (#64): what each tab goes back to when clicked, by its key.
    @ObservationIgnored var tabPicks: [String: TopTab.Pick] = [:]

    var projects: [Project] = []
    /// The projects whose repositories inside are folded away in the sidebar, by path; and the groups folded away.
    var collapsedProjects: Set<String> = []
    /// Plain folders the user added (not repositories themselves), by path: the repositories in each are listed
    /// under it as a group (#32).
    var projectGroups: [String] = []
    /// The top-level projects and groups set aside below the divider as less used (#64), by path, in the order they
    /// were put there; and whether they are folded away under it.
    var setAsideProjects: [String] = []
    var setAsideFolded = false
    /// The work tree that was selected when DiffCode last quit, until git lists it again.
    @ObservationIgnored private var awaitedSelection: String?
    var selectedProjectID: UUID? {
        didSet {
            guard selectedProjectID != oldValue else { return }
            terminals.updatePolling()
            // A project outside the group on screen was picked (a search, Quick Open): the group's list gives way.
            if let folder = selectedGroup, let project = currentProject, !isInGroup(project, folder) { selectedGroup = nil }
        }
    }
    /// The group whose repositories' changes the list column shows together (#32); the current project is then the
    /// one of them the viewer shows a file of.
    var selectedGroup: String?
    /// The group's list: the row picked, every row selected, the repositories folded, the filter.
    var groupSelection: String?
    var groupSelectedIDs: Set<String> = []
    var groupFolded: Set<String> = []
    var groupFilter = ""
    /// The message under each group's list, by its folder.
    var groupMessages: [String: String] = [:]
    var isGroupCommitting = false
    var popup: Popup? {
        didSet { viewer.container?.canvas.isCovered = popup != nil }
    }
    /// What this window shows (#43), kept for the next window and the next launch.
    var sidebarVisible = Settings.shared.sidebarVisible { didSet { rememberParts() } }
    var listVisible = Settings.shared.listVisible { didSet { rememberParts() } }
    /// The viewer may be hidden too, leaving its room to the others.
    var viewerVisible = Settings.shared.viewerVisible { didSet { rememberParts() } }
    var toast: String?
    /// A button shown with the toast ("Undo"); the toast stays up longer while it has one.
    var toastAction: ToastAction?
    var memoryMB: Double = 0
    var titlebarHeight: CGFloat = 38
    var listFocusToken = 0
    var logFilesFocusToken = 0
    /// Counts in a range of its own: the tree and the list are on screen together and must not answer each other's requests.
    var treeFocusToken = 1_000_000
    var isFullScreen = false
    /// The App Store edition found no git it may run (the developer tools are not installed).
    var gitMissing = false
    /// The question on screen, while `popup == .dialog`.
    var dialog: DialogRequest?
    var dialogFocusToken = 4_000_000
    /// Where the Git graph drops down from (window coordinates, top left); nil puts it under the title bar.
    var gitGraphAnchor: CGPoint?
    /// Bumped to put the keyboard in the commit message.
    var commitFocusToken = 0
    /// The AI command writing a commit message (#35), while it runs.
    var messageGeneration: MessageGeneration?
    @ObservationIgnored var commitFocusRequestedAt: CFTimeInterval = 0

    @ObservationIgnored var recent: [RecentFile] = []
    /// Rollbacks and deletes that can still be undone, oldest first.
    @ObservationIgnored var undoStack: [UndoItem] = []
    /// One edit at a time: a second click while git is still working is ignored.
    @ObservationIgnored var isApplyingEdit = false
    /// The last tick on a new file being carried out (`setTracked`): the next one waits for it.
    @ObservationIgnored var trackingWork: Task<Void, Never>?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var toastWork: DispatchWorkItem?
    @ObservationIgnored private var memoryTimer: Timer?
    /// Fetches every project's remotes now and then while the window shows (#51).
    @ObservationIgnored private(set) lazy var autoFetcher = AutoFetcher(store: self)
    @ObservationIgnored private weak var responderBeforePopup: NSResponder?
    /// What showed before one part was shown alone (⇧⌘F12, ⌥-click on a switch), to put back.
    @ObservationIgnored var panelsBeforeMaximize: Set<WindowLayout.Region>?

    init(single: SingleRepository? = nil) {
        self.single = single
        Git.proxy = settings.networkProxy
        viewer.settings = settings
        viewer.onExit = { [weak self] in
            guard let self else { return }
            // Escape returns to wherever the file was picked: the tree, the commit's file list in Log, else the changes list.
            if self.currentProject?.browsedPath != nil, self.sidebarVisible {
                self.focusTree()
            } else if self.currentProject?.tab == .log, self.listVisible {
                self.logFilesFocusToken += 1
            } else {
                self.focusList()
            }
        }
        viewer.onStepFile = { [weak self] delta in self?.stepFile(delta) ?? false }
        viewer.onPeekFile = { [weak self] delta in self?.peekFile(delta) }
        viewer.onWantsKeyboard = { [weak self] in self?.revealViewer() }
        viewer.onToast = { [weak self] text in self?.showToast(text) }
        viewer.contextMenuProvider = { [weak self] in self?.viewerContextMenu() }
        viewer.onRevertHunk = { [weak self] index in self?.rollbackHunk(index) }
        viewer.onToggleCommitHunk = { [weak self] index in self?.toggleCommitHunk(index) }
        viewer.onDocumentChanged = { [weak self] in self?.viewerDocumentChanged() }
        // A save shows in the Changes list straight away, without waiting for the file watcher.
        viewer.onFileWritten = { [weak self] root in self?.projects.first { $0.url == root }?.refresh() }
        viewer.onOpenAnnotation = { [weak self] entry in self?.openAnnotation(entry) }
        viewer.onOpenRepositoryFile = { [weak self] path in
            guard let self, let root = self.viewer.request?.root, let project = self.projects.first(where: { $0.url == root }) else { return }
            self.openFile(in: project, path: path, line: nil)
        }
        viewer.onShowOutline = { [weak self] in self?.present(.outline) }
        viewer.onExportMarkdown = { [weak self] format in self?.presentMarkdownExport(format) }
        quickOpen.store = self
        finder.store = self
        terminals.store = self
        gitGraph.store = self
    }

    var currentProject: Project? {
        guard let id = selectedProjectID else { return nil }
        return projects.first { $0.id == id }
    }

    func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }

    // MARK: Lifecycle

    func bootstrap() {
        gitMissing = !Git.isAvailable
        if let single {
            bootstrapSingle(single)
        } else {
            bootstrapMain()
        }
        memoryMB = Self.footprintMB()
        visibilityChanged()
        if !gitMissing { terminals.restoreAtLaunch() }
    }

    /// The window of one folder: its repositories, the first selected, and the repositories inside them a moment
    /// later (git takes a while to find those).
    private func bootstrapSingle(_ single: SingleRepository) {
        let access = FolderAccess.shared
        for root in single.roots {
            let project = Project(url: root)
            // Asks for its folder when selected, as a project of the main window's would.
            project.needsAccess = !access.covers(root.path)
            install(project)
        }
        selectedProjectID = projects.first?.id
        projects.forEach { $0.refresh() }
        syncViewer()
        for project in projects {
            Task { @MainActor in
                let found = await Git.repositories(for: project.url)
                self.listInside(project, found)
            }
        }
    }

    private func bootstrapMain() {
        let defaults = UserDefaults.standard
        let access = FolderAccess.shared
        access.restore()
        for path in defaults.stringArray(forKey: "projects") ?? [] {
            // A repository on another computer (#13): listed as saved, and asked for when it refreshes.
            if path.hasPrefix("ssh://") {
                let url = URL(projectKey: path)
                if url.isSSH { install(Project(url: url)) }
                continue
            }
            if !access.covers(path) {
                // Kept, so the project is not lost; it asks for its folder when selected.
                let project = Project(url: URL(fileURLWithPath: path))
                project.needsAccess = true
                install(project)
                continue
            }
            guard FileManager.default.fileExists(atPath: path) else { continue }
            install(Project(url: URL(fileURLWithPath: path)))
        }
        collapsedProjects = Set(defaults.stringArray(forKey: "collapsedProjects") ?? [])
        projectGroups = defaults.stringArray(forKey: "projectGroups") ?? []
        setAsideProjects = defaults.stringArray(forKey: "setAsideProjects") ?? []
        setAsideFolded = defaults.bool(forKey: "setAsideFolded")
        let last = defaults.string(forKey: "selectedProject")
        // A work tree was selected: it is listed once its repository has been asked for its work trees.
        if let last, !projects.contains(where: { $0.key == last }) { awaitedSelection = last }
        selectedProjectID = (projects.first { $0.key == last } ?? projects.first)?.id
        projects.forEach { $0.refresh() }
        syncViewer()
    }

    /// The window of one folder is closing: what it typed goes to the files, its terminals end, and nothing of it
    /// keeps watching or ticking.
    func closeDown() {
        _ = viewer.saveEdits()
        terminals.terminateAll()
        projects.forEach { $0.stopWatching() }
        memoryTimer?.invalidate()
        memoryTimer = nil
        autoFetcher.stop()
        toastWork?.cancel()
    }

    /// The app came to the front or went to the back, or the window was covered or uncovered. Periodic work runs
    /// only while it can be seen, so an idle DiffCode in the background never wakes up.
    func visibilityChanged() {
        let visible = isWindowVisible
        // The memory readout: live while DiffCode is in front, one last reading when it goes to the back.
        if visible, NSApp.isActive {
            if memoryTimer == nil {
                updateMemoryReadout()
                let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateMemoryReadout() }
                }
                timer.tolerance = 1
                RunLoop.main.add(timer, forMode: .common)
                memoryTimer = timer
            }
        } else if let timer = memoryTimer {
            timer.invalidate()
            memoryTimer = nil
            updateMemoryReadout()
        }
        terminals.updatePolling()
        autoFetcher.update()
        if visible { windowBecameVisible() }
    }

    /// Settings' automatic fetch: how often, in minutes; 0 off.
    func setAutoFetch(_ minutes: Int) {
        settings.autoFetchMinutes = minutes
        settings.save()
        // What a shorter interval makes due goes now.
        autoFetcher.runDue()
    }

    /// Settings' network proxy (#66): asks for the address; empty, none.
    func editNetworkProxy() {
        var request = DialogRequest(
            style: .info, symbol: "globe",
            title: L("Network proxy", "网络代理"),
            message: L("Fetch, pull and push go through it, for HTTPS and SSH remotes alike, such as http://127.0.0.1:7890 or socks5://127.0.0.1:1080. "
                       + "Leave it empty to use git's own settings. Where git is already told how to run ssh (core.sshCommand, GIT_SSH_COMMAND), that is kept.",
                       "HTTPS 和 SSH 远程的获取、拉取、推送都走这个代理，例如 http://127.0.0.1:7890 或 socks5://127.0.0.1:1080。"
                       + "留空则用 git 自己的设置。已经给 git 指定了 ssh 命令（core.sshCommand、GIT_SSH_COMMAND）的，保持不变。"),
            confirmTitle: L("Save", "保存"))
        request.input = .init(placeholder: "http://127.0.0.1:7890", text: settings.networkProxy ?? "")
        request.onSubmit = { [weak self] proxy in self?.setNetworkProxy(proxy) }
        ask(request)
    }

    func setNetworkProxy(_ proxy: String?) {
        let value = proxy?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        settings.networkProxy = value.isEmpty ? nil : value
        Git.proxy = settings.networkProxy
        settings.save()
    }

    private func updateMemoryReadout() {
        let value = Self.footprintMB()
        if abs(value - memoryMB) >= 0.5 { memoryMB = value }
    }

    private func install(_ project: Project) {
        project.onRefreshed = { [weak self] p in self?.projectDidRefresh(p) }
        project.onInclusionChanged = { [weak self, weak project] in
            if let self, let project, project === self.currentProject { self.updateCommitTicks() }
        }
        project.onStage = { [weak self, weak project] staged, changes in
            if let self, let project { self.setStaged(staged, changes, in: project) }
        }
        project.onTrack = { [weak self, weak project] tracked, changes in
            if let self, let project { self.setTracked(tracked, changes, in: project) }
        }
        project.isVisibleProvider = { [weak self] in self?.isWindowVisible ?? true }
        project.showsIgnored = settings.showIgnoredFiles
        project.usesStagingArea = settings.useStagingArea
        project.startWatching()
        projects.append(project)
    }

    /// Lists a project made elsewhere (one over SSH) and reads its status.
    func addInstalled(_ project: Project) {
        install(project)
        project.refresh()
    }

    func persistProjects() {
        // A window of one folder's repositories leaves the user's list alone: what is added there is for that window.
        guard single == nil else { return }
        let defaults = UserDefaults.standard
        // Work trees listed by git are not the user's list: they come back from git.
        defaults.set(projects.filter { !$0.isDerived }.map(\.key), forKey: "projects")
        defaults.set(currentProject?.key, forKey: "selectedProject")
        // A group whose repositories have all been removed goes with the last of them.
        let paths = projects.map(\.key)
        projectGroups.removeAll { folder in !paths.contains { $0.hasPrefix(folder + "/") } }
        defaults.set(projectGroups, forKey: "projectGroups")
        // Only what is still listed, so the setting does not grow with every folder ever collapsed.
        defaults.set((paths + projectGroups).filter(collapsedProjects.contains), forKey: "collapsedProjects")
        setAsideProjects.removeAll { !paths.contains($0) && !projectGroups.contains($0) }
        defaults.set(setAsideProjects, forKey: "setAsideProjects")
        defaults.set(setAsideFolded, forKey: "setAsideFolded")
    }

    var isWindowVisible: Bool {
        guard let window else { return true }
        return window.occlusionState.contains(.visible) && !NSApp.isHidden
    }

    /// Refreshes deferred while the window was hidden run now.
    func windowBecameVisible() {
        for project in projects where project.needsRefreshWhenVisible {
            project.refresh()
        }
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    // MARK: Projects

    func presentAddProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = L("Add", "添加")
        panel.message = L("Choose Git repositories, or a folder containing several.", "选择 Git 仓库，或包含多个仓库的文件夹。")
        guard let window else {
            if panel.runModal() == .OK { addProjects(panel.urls) }
            return
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK { self?.addProjects(panel.urls) }
        }
    }

    func addProjects(_ urls: [URL]) {
        // In the sandbox the folders just chosen are open only now: keep them open for the next launches too.
        let access = FolderAccess.shared
        urls.forEach { access.remember($0) }
        Task { @MainActor in
            var landed: Project?
            var rejected = 0
            var refusal: Git.Refusal?
            for url in urls {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
                let directory = isDirectory.boolValue ? url : url.deletingLastPathComponent()
                // The repository chosen, or those in a plain folder, and the repositories inside them.
                let roots = await Git.repositories(for: directory)
                // A plain folder stays in the list as the group of its repositories (#32), in the main window: a
                // window of one folder is that group already.
                if !roots.isEmpty, isDirectory.boolValue, self.single == nil, await Git.repositoryRoot(for: directory) == nil {
                    let folder = directory.standardizedFileURL.path
                    if !self.projectGroups.contains(folder) { self.projectGroups.append(folder) }
                }
                if roots.isEmpty {
                    rejected += 1
                    if refusal == nil { refusal = await Git.refusal(at: directory) }
                    // A folder with no repository in it needs no access kept. (A file keeps its own: ~/.gitconfig.)
                    if isDirectory.boolValue { access.release(url.path, keepingFor: self.projects.map(\.url.path)) }
                }
                for root in roots {
                    let path = root.standardizedFileURL.path
                    if !access.covers(path) {
                        // A folder inside the repository was chosen, but the sandbox needs the repository's own.
                        guard await self.requestAccess(to: root) else { continue }
                    }
                    if let existing = self.projects.first(where: { $0.key == path }) {
                        // A work tree git listed, now added by hand: it stays whatever happens to the list.
                        existing.isDerived = false
                        self.unlockGrantedProjects()
                        landed = landed ?? existing
                        continue
                    }
                    let project = Project(url: root)
                    self.install(project)
                    project.refresh()
                    landed = landed ?? project
                }
            }
            // A work tree just added goes under its repository now, not at that one's next look.
            for project in self.projects where project.worktreeOf == nil { self.syncWorktrees(of: project, force: true) }
            if let landed {
                self.select(landed)
            } else if rejected > 0 {
                if let refusal {
                    self.showRefusal(refusal)
                } else if access.isNeeded {
                    // The sandbox hides the folders above the one chosen, so a folder inside a repository looks like none.
                    self.showToast(L("No Git repository found there · choose the repository's own folder",
                                     "这里没有找到 Git 仓库 · 请选择仓库本身所在的文件夹"))
                } else {
                    self.showToast(L("No Git repository found there", "这里没有找到 Git 仓库"))
                }
            }
            self.persistProjects()
        }
    }

    /// Git's reason for not opening a folder, in place of "No Git repository found there".
    private func showRefusal(_ refusal: Git.Refusal) {
        let copy = { [weak self] (text: String) in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self?.showToast(L("Copied", "已复制"))
        }
        if let command = refusal.trustCommand {
            showToast(L("Git won't open this repository: it belongs to another user", "Git 拒绝打开这个仓库：它属于另一个用户"),
                      action: ToastAction(title: L("Copy the command that trusts it", "复制信任它的命令")) { copy(command) })
        } else {
            showToast(L("Git can't open this folder: \(refusal.message)", "Git 无法打开这个文件夹：\(refusal.message)"),
                      action: ToastAction(title: L("Copy", "复制")) { copy(refusal.message) })
        }
    }

    /// The sidebar's Refresh: the project's changes, and the repositories that appeared inside it since it was
    /// added, put right below it. Only this one looks for repositories; the other refreshes stay as light as they were.
    func refreshAndDiscover(_ project: Project) {
        // Asked for: a computer that refused or could not be reached is tried again now (#13).
        if let target = project.url.sshTarget { SSH.retry(target) }
        project.refresh()
        project.lookForIcon(again: true)
        if project.gitDirectory != nil { syncWorktrees(of: project, force: true) }
        Task { @MainActor in
            let found = await Git.repositories(for: project.url)
            let added = self.listInside(project, found)
            guard added > 0 else { return }
            self.persistProjects()
            self.showToast(added == 1 ? L("Added 1 repository found inside", "已添加新发现的 1 个子仓库")
                                      : L("Added \(added) repositories found inside", "已添加新发现的 \(added) 个子仓库"))
        }
    }

    /// Lists the repositories `found` in `project` that are not listed yet, right below it and the repositories of
    /// its already listed; how many.
    @discardableResult
    private func listInside(_ project: Project, _ found: [URL]) -> Int {
        guard projects.contains(where: { $0.id == project.id }) else { return 0 }
        var added = 0
        for root in found {
            let path = root.projectKey
            guard !projects.contains(where: { $0.key == path }) else { continue }
            let inner = Project(url: root)
            install(inner)
            // Below the project and the repositories of its already listed.
            let below = project.key + "/"
            if let last = projects.dropLast().lastIndex(where: { $0.id == project.id || $0.key.hasPrefix(below) }) {
                projects.move(fromOffsets: IndexSet(integer: projects.count - 1), toOffset: last + 1)
            }
            inner.refresh()
            added += 1
        }
        return added
    }

    /// Says that a folder holds no repository: git's reason, when it has one.
    func reportNoRepository(at folder: URL) {
        Task { @MainActor in
            if let refusal = await Git.refusal(at: folder) {
                self.showRefusal(refusal)
            } else {
                self.showToast(L("No Git repository found there", "这里没有找到 Git 仓库"))
            }
        }
    }

    /// File ▸ Open Folder in New Window: the folder's repositories in a window of their own (#27).
    func presentOpenFolderWindow() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L("Open", "打开")
        panel.message = L("Choose a folder to open in a new window.", "选择要在新窗口中打开的文件夹。")
        let open = { [weak self] in
            guard let url = panel.url else { return }
            (NSApp.delegate as? AppDelegate)?.openFolderWindow(url, reporting: self)
        }
        guard let window else {
            if panel.runModal() == .OK { open() }
            return
        }
        panel.beginSheetModal(for: window) { response in
            if response == .OK { open() }
        }
    }

    func remove(_ project: Project) {
        // The work trees listed under it go with it; those the user added stay, on their own.
        for worktree in projects where worktree.worktreeOf == project.id {
            worktree.worktreeOf = nil
            if worktree.isDerived { remove(worktree) }
        }
        terminals.removeAll(for: project)
        project.stopWatching()
        projects.removeAll { $0.id == project.id }
        // The main window's list decides what folders stay open to the sandbox; another window's leaves them.
        if single == nil, !project.isRemote { FolderAccess.shared.release(project.url.path, keepingFor: projects.map(\.url.path)) }
        if selectedProjectID == project.id {
            // A work tree that went: back to its repository.
            let owner = project.worktreeOf.flatMap { id in projects.first { $0.id == id } }
            selectedProjectID = (owner ?? projects.first)?.id
            syncViewer()
        }
        persistProjects()
    }

    // MARK: The projects as a tree

    /// For each project, the one it sits under: the repository of a work tree, or the listed folder it is inside.
    var projectParents: [Int?] {
        let owners = projects.map { project in project.worktreeOf.flatMap { id in projects.firstIndex { $0.id == id } } }
        return ProjectTree.parents(projects.map(\.key), owners: owners)
    }

    /// The sidebar's rows: a repository inside another one listed sits under it, a work tree under its repository.
    var projectRows: [ProjectTree.Row] {
        let owners = projects.map { project in project.worktreeOf.flatMap { id in projects.firstIndex { $0.id == id } } }
        return ProjectTree.rows(paths: projects.map(\.key), owners: owners, collapsed: collapsedProjects)
    }

    /// The sidebar's lines: the rows, with the groups of plain folders among them.
    var projectLines: [ProjectTree.Line] {
        ProjectTree.lines(rows: projectRows, paths: projects.map(\.key), groups: projectGroups, collapsed: collapsedProjects)
    }

    /// The projects a search for `query` finds (indices): those whose name has it. A repository inside another one
    /// also goes by its path from there ("services/core"), as its row shows it, and one in a group by its path
    /// from the group's folder.
    func projectMatches(_ query: String) -> Set<Int> {
        let paths = projects.map(\.key)
        let parents = projectParents
        return Set(projects.indices.filter { index in
            var names = [projects[index].name]
            if projects[index].worktreeOf == nil, let parent = parents[index], paths[index].hasPrefix(paths[parent] + "/") {
                names.append(String(paths[index].dropFirst(paths[parent].count + 1)))
            } else if parents[index] == nil, let group = ProjectTree.group(of: paths[index], in: projectGroups) {
                let folder = projectGroups[group]
                names.append(String(paths[index].dropFirst(folder.count + 1)))
                names.append((folder as NSString).lastPathComponent)
            }
            return ProjectTree.matches(names, query: query)
        })
    }

    /// The sidebar's rows while searching: the projects `found`, and those above them.
    func projectRows(matching found: Set<Int>) -> [ProjectTree.Row] {
        let owners = projects.map { project in project.worktreeOf.flatMap { id in projects.firstIndex { $0.id == id } } }
        return ProjectTree.rows(paths: projects.map(\.key), owners: owners) { found.contains($0) }
    }

    /// The sidebar's lines while searching: the projects `found`, those above them, and their groups.
    func projectLines(matching found: Set<Int>) -> [ProjectTree.Line] {
        ProjectTree.lines(rows: projectRows(matching: found), paths: projects.map(\.key), groups: projectGroups)
    }

    // MARK: Groups

    /// The projects of a group (its top-level ones, given as `members`) and everything under them.
    func projects(inGroup members: [Int]) -> [Project] {
        let parents = projectParents
        let all = members + members.flatMap { ProjectTree.descendants(of: $0, parents: parents) }
        return all.filter(projects.indices.contains).map { projects[$0] }
    }

    func toggleCollapsed(group folder: String) {
        if collapsedProjects.remove(folder) == nil { collapsedProjects.insert(folder) }
        updateDormancy()
        persistProjects()
    }

    /// The group's Refresh: its repositories' changes, and the repositories that appeared in its folder since,
    /// added to it.
    func refreshAndDiscover(group folder: String) {
        let paths = projects.map(\.key)
        for project in projects where project.key.hasPrefix(folder + "/") { project.refresh() }
        Task { @MainActor in
            // A folder on another computer (#13) is kept by its address.
            let found = await Git.repositories(for: URL(projectKey: folder))
            var added = 0
            for root in found {
                let path = root.projectKey
                guard !paths.contains(path), !self.projects.contains(where: { $0.key == path }),
                      root.isSSH || FolderAccess.shared.covers(path) else { continue }
                let project = Project(url: root)
                self.install(project)
                project.refresh()
                added += 1
            }
            guard added > 0 else { return }
            self.persistProjects()
            self.showToast(added == 1 ? L("Added 1 repository found in the folder", "已添加文件夹里新发现的 1 个仓库")
                                      : L("Added \(added) repositories found in the folder", "已添加文件夹里新发现的 \(added) 个仓库"))
        }
    }

    /// The repositories stay, each on its own in the list; only the group goes.
    func ungroup(_ folder: String) {
        if selectedGroup == folder { selectedGroup = nil }
        projectGroups.removeAll { $0 == folder }
        collapsedProjects.remove(folder)
        updateDormancy()
        persistProjects()
    }

    /// Takes the group and its repositories out of the list, once confirmed. Nothing on disk changes.
    func removeGroup(_ folder: String, members: [Int]) {
        let inside = projects(inGroup: members)
        let name = (folder as NSString).lastPathComponent
        var request = DialogRequest(style: .destructive, symbol: "folder",
                                    title: L("Remove “\(name)” and its \(inside.count) projects from \(appName)?",
                                             "从 \(appName) 中移除“\(name)”及其中的 \(inside.count) 个项目？"),
                                    confirmTitle: L("Remove", "移除"))
        request.message = L("Only the list changes: the folders and their files stay as they are.", "只是从列表中移除：文件夹和其中的文件都不会改动。")
        request.items = inside.prefix(8).map { DialogRequest.Item(title: $0.name, detail: $0.url.displayPath, symbol: "folder") }
        request.hiddenCount = max(0, inside.count - 8)
        request.onConfirm = { [weak self] in
            guard let self else { return }
            for project in inside where self.projects.contains(where: { $0.id == project.id }) && !project.isDerived {
                self.remove(project)
            }
            self.ungroup(folder)
        }
        ask(request)
    }

    var projectSiblingGroups: [[Int]] {
        let paths = projects.map(\.key)
        let parents = projectParents
        // At the top level, those on the same side of the divider (#64).
        return ProjectTree.siblingGroups(paths: paths, parents: parents, groups: projectGroups).flatMap { level -> [[Int]] in
            guard let first = level.first, parents[first] == nil, ProjectTree.group(of: paths[first], in: projectGroups) == nil
            else { return [level] }
            let aside = Set(setAsideProjects)
            return [level.filter { !aside.contains(paths[$0]) }, level.filter { aside.contains(paths[$0]) }].filter { !$0.isEmpty }
        }
    }

    /// Up or down among the projects at its level; those inside it follow, being shown under it wherever it is.
    func move(_ project: Project, by delta: Int) {
        guard let from = projects.firstIndex(where: { $0.id == project.id }),
              let siblings = projectSiblingGroups.first(where: { $0.contains(from) }),
              let position = siblings.firstIndex(of: from), siblings.indices.contains(position + delta) else { return }
        let to = siblings[position + delta]
        projects.remove(at: from)
        projects.insert(project, at: to)
        persistProjects()
    }

    /// The changes in the repositories and work trees folded away under a collapsed project, to count with its own
    /// (a work tree's as they were when it was folded: it is not watched meanwhile).
    func hiddenChanges(under project: Project) -> Int {
        guard collapsedProjects.contains(project.key), let index = projects.firstIndex(where: { $0.id == project.id }) else { return 0 }
        return ProjectTree.descendants(of: index, parents: projectParents).reduce(0) { $0 + projects[$1].changedFiles.count }
    }

    func toggleCollapsed(_ project: Project) {
        let path = project.key
        if collapsedProjects.remove(path) == nil {
            collapsedProjects.insert(path)
            // The selection would vanish with the rows: it moves to the project folded.
            if let index = projects.firstIndex(where: { $0.id == project.id }), let current = currentProject,
               ProjectTree.descendants(of: index, parents: projectParents).contains(where: { projects[$0].id == current.id }) {
                select(project)
            }
        }
        updateDormancy()
        persistProjects()
    }

    // MARK: Linked work trees

    /// A work tree git lists is watched and asked for its status only while its row is in sight or it is selected:
    /// an agent can leave dozens behind, and each would cost a watcher and a `git status` at every change.
    func updateDormancy() {
        let visible = Set(visibleProjectLines.compactMap { line -> UUID? in
            if case .project(let row) = line { return projects[row.index].id }
            return nil
        })
        for project in projects where project.isDerived {
            let dormant = !visible.contains(project.id) && project.id != selectedProjectID
            guard dormant != project.isDormant else { continue }
            project.isDormant = dormant
            if dormant {
                project.stopWatching()
            } else {
                project.startWatching()
                project.refresh()
            }
        }
    }

    /// Looks at the repository's work trees again when the folder git keeps them in has changed (or `force`), and
    /// lists them under it: new ones appear, removed ones go. Nothing is created, removed or switched in git.
    func syncWorktrees(of main: Project, force: Bool = false) {
        // Linked work trees of a repository on another computer (#13) are not looked for: that would cost a round trip
        // on every refresh.
        guard !main.needsAccess, !main.isRemote, main.worktreeOf == nil, let gitDirectory = main.gitDirectory else { return }
        // Work trees whose folder was deleted without telling git: the folder is the truth.
        for worktree in projects where worktree.isDerived && worktree.worktreeOf == main.id
            && !FileManager.default.fileExists(atPath: worktree.url.path) {
            remove(worktree)
        }
        let folder = gitDirectory.appendingPathComponent("worktrees")
        let stamp = (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.modificationDate] as? Date
        if !force, let seen = main.worktreesStamp, seen == stamp { return }
        // Never had any, and has none: nothing to ask git.
        if stamp == nil, !projects.contains(where: { $0.worktreeOf == main.id }) {
            main.worktreesStamp = .some(nil)
            return
        }
        main.worktreesStamp = .some(stamp)
        Task { @MainActor in
            let list = await Git.worktrees(in: main.url)
            func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
            // Only the main work tree lists the others: opened alone, a linked one stays alone.
            guard self.projects.contains(where: { $0.id == main.id }), let first = list.first,
                  real(first.path) == real(main.url.path) else { return }
            let wanted = list.dropFirst().filter { !$0.isBare && !$0.isPrunable && FileManager.default.fileExists(atPath: $0.path) }
            let wantedPaths = Set(wanted.map { real($0.path) })
            for worktree in self.projects where worktree.worktreeOf == main.id && !wantedPaths.contains(real(worktree.url.path)) {
                worktree.worktreeOf = nil
                if worktree.isDerived { self.remove(worktree) }
            }
            for entry in wanted {
                if let existing = self.projects.first(where: { real($0.url.path) == real(entry.path) }) {
                    // One the user added: shown under its repository, and still theirs.
                    if existing.id != main.id { existing.worktreeOf = main.id }
                    continue
                }
                guard FolderAccess.shared.covers(entry.path) else { continue }
                let worktree = Project(url: URL(fileURLWithPath: entry.path))
                worktree.worktreeOf = main.id
                worktree.isDerived = true
                self.install(worktree)
                // Its status once, so that a folded repository counts its changes; then asleep unless in sight.
                worktree.refresh()
                if let awaited = self.awaitedSelection, real(awaited) == real(entry.path) {
                    self.awaitedSelection = nil
                    self.select(worktree)
                }
            }
            self.updateDormancy()
        }
    }

    func select(_ project: Project) {
        // Chosen from elsewhere (Quick Open, a new repository found): it must be in sight.
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            let ancestors = ProjectTree.ancestors(of: index, parents: projectParents)
            var folded = ancestors.map { projects[$0].key }
            let top = ancestors.last ?? index
            let group = ProjectTree.group(of: projects[top].key, in: projectGroups)
            if let group { folded.append(projectGroups[group]) }
            if !collapsedProjects.isDisjoint(with: folded) { collapsedProjects.subtract(folded) }
            // Below a folded divider (#64): it unfolds.
            if setAsideFolded, setAsideProjects.contains(group.map { projectGroups[$0] } ?? projects[top].key) {
                setAsideFolded = false
                persistProjects()
            }
        }
        selectedGroup = nil
        if selectedProjectID != project.id {
            selectedProjectID = project.id
            persistProjects()
        }
        updateDormancy()
        project.refresh()
        syncViewer()
    }

    func selectProject(offset: Int) {
        guard !projects.isEmpty else { return }
        let index = projects.firstIndex { $0.id == selectedProjectID } ?? 0
        select(projects[(index + offset + projects.count) % projects.count])
    }

    func refreshCurrent() {
        if let folder = groupInView {
            refreshGroup(folder)
            return
        }
        guard let project = currentProject else { return }
        // Asked for now: a computer that could not be reached is tried again (#13).
        if let target = project.url.sshTarget { SSH.retry(target) }
        project.invalidateFiles()
        project.refresh()
        if project.tab == .log { project.loadLog(reset: true) }
        viewer.reload()
    }

    private func projectDidRefresh(_ project: Project) {
        syncWorktrees(of: project)
        guard project.id == selectedProjectID else { return }
        if sidebarVisible { project.loadTree() }
        syncViewer()
        moveOnInGroup(from: project)
        // A merge starting or ending, or a file's tick changing with its status, changes what can be picked.
        updateCommitTicks()
    }

    // MARK: Viewer synchronisation

    /// Points the viewer at whatever the current project's selection implies: the file being browsed
    /// by path if there is one, otherwise the selection of the list column.
    func syncViewer() {
        guard let project = currentProject else {
            viewer.clear()
            return
        }
        viewer.setBaseStamp(project.status.headOID)
        if let path = project.browsedPath {
            let request = worktreeRequest(for: path, in: project)
            if request.source == .file, !project.isRemote,
               !FileManager.default.fileExists(atPath: project.url.appendingPathComponent(path).path) {
                // Deleted and committed, or gone with a checkout: nothing left to follow.
                project.browsedPath = nil
            } else {
                // The same file, as a diff while it has local changes (an agent or an editor touched it)
                // and as a plain file once it has none.
                markInChanges(path, in: project)
                if request == viewer.request {
                    viewer.reloadIfStale(base: project.status.headOID)
                } else {
                    viewer.open(request, preserveScroll: viewer.request?.path == path && viewer.request?.root == project.url)
                }
                return
            }
        }
        switch project.tab {
        case .changes:
            if let comparison = project.comparison {
                syncComparison(project, comparison)
                return
            }
            if let id = project.selectedChangeID {
                if !id.hasPrefix("f:") { return } // a folder or group row; leave the viewer alone
                if let change = project.changes.first(where: { ChangeRow.fileID($0) == id }) {
                    show(change, in: project)
                    return
                }
                // Staged whole, or unstaged (#35): the file's other half takes the highlight.
                let path = ChangeRow.path(ofFileID: id)
                if project.isStaging, let other = project.changes.first(where: { $0.path == path }) {
                    project.selectedChangeID = ChangeRow.fileID(other)
                    project.selectedChangeIDs = [ChangeRow.fileID(other)]
                    show(other, in: project)
                    return
                }
                // The file being edited left the list (typed back to what HEAD has): it stays on screen, and
                // comes back into the list with the next keystroke that changes it.
                if viewer.isEditing(root: project.url, path: ChangeRow.path(ofFileID: id)) {
                    viewer.reloadIfStale(base: project.status.headOID)
                    return
                }
            }
            let ordered = ChangeTree.orderedFiles(changes: project.changes, flat: settings.flatList,
                                                  filter: project.filter, splitUnversioned: true)
            if let first = ordered.first {
                project.selectedChangeID = ChangeRow.fileID(first)
                show(first, in: project)
            } else {
                project.selectedChangeID = nil
                if project.hasLoaded || viewer.request?.root != project.url { viewer.clear() }
            }
        case .log:
            if project.commits.isEmpty, !project.isLoadingLog { project.loadLog(reset: true) }
            guard let commit = project.selectedCommit, let id = project.selectedCommitFileID,
                  let change = project.commitFiles.first(where: { ChangeRow.fileID($0) == id }) else {
                // Keep showing the previous commit's diff while the next one loads.
                var showingCommit = false
                if let current = viewer.request, current.root == project.url, case .commit = current.source { showingCommit = true }
                if !showingCommit || project.selectedCommit == nil { viewer.clear() }
                return
            }
            viewer.open(project.request(for: change, in: commit, ignoreWhitespace: settings.ignoreWhitespace))
        }
    }

    private func show(_ change: FileChange, in project: Project) {
        let request = project.request(for: change, ignoreWhitespace: settings.ignoreWhitespace)
        if request == viewer.request {
            viewer.reloadIfStale(base: project.status.headOID)
        } else {
            // Same file, different status (e.g. untracked → added): keep the reader's place.
            let sameFile = viewer.request?.path == request.path && viewer.request?.root == request.root
            viewer.open(request, preserveScroll: sameFile)
        }
    }

    func changeSelectionChanged(_ project: Project) {
        guard project.id == selectedProjectID, project.tab == .changes,
              let id = project.selectedChangeID,
              let change = project.changes.first(where: { ChangeRow.fileID($0) == id }) else { return }
        // Picking another change ends browsing; the highlight following the browsed file does not.
        if project.browsedPath != change.path { project.browsedPath = nil }
        show(change, in: project)
        noteRecent(project, change.path)
        follow(change.path, in: project)
    }

    func commitSelectionChanged(_ project: Project) {
        project.loadSelectedCommit { [weak self, weak project] in
            guard let self, let project, project.id == self.selectedProjectID, project.tab == .log else { return }
            self.syncViewer()
        }
    }

    func commitFileSelectionChanged(_ project: Project) {
        guard project.id == selectedProjectID, project.tab == .log else { return }
        syncViewer()
        if project.browsedPath == nil, let path = viewer.request?.path { follow(path, in: project) }
    }

    /// The user picked a commit or one of its files: the viewer goes back to following the Log.
    func pickedInLog(_ project: Project, commitChanged: Bool) {
        guard project.browsedPath != nil else { return }
        project.browsedPath = nil
        // A click on the row that is already selected changes nothing, so nothing else would bring its diff back.
        if commitChanged { commitSelectionChanged(project) } else { commitFileSelectionChanged(project) }
    }

    /// Keeps the Changes list's highlight on the file the viewer shows, or on nothing when that file has no changes.
    private func markInChanges(_ path: String, in project: Project) {
        guard project.tab == .changes else { return }
        if project.comparison != nil {
            if project.compareChanges.contains(where: { $0.path == path }) {
                for id in ChangeTree.ancestors(of: path, in: project.compareCollapsed) { project.compareCollapsed.remove(id) }
                let id = ChangeRow.fileID(path)
                if project.compareSelectedID != id { project.compareSelectedID = id }
            } else if project.compareSelectedID != nil {
                project.compareSelectedID = nil
            }
            return
        }
        // In the staging-area mode (#35), the row of the half the viewer shows.
        let staged = viewer.request?.isStaged ?? false
        if let change = project.changes.first(where: { $0.path == path && ($0.stage == .staged) == staged })
            ?? project.changes.first(where: { $0.path == path }) {
            for id in ChangeTree.ancestors(of: path, in: project.collapsed) { project.collapsed.remove(id) }
            let id = ChangeRow.fileID(change)
            if project.selectedChangeID != id { project.selectedChangeID = id }
        } else if project.selectedChangeID != nil {
            project.selectedChangeID = nil
        }
    }

    /// "Always Select Opened File": the tree follows whatever the viewer shows.
    private func follow(_ path: String, in project: Project) {
        guard settings.followFile, sidebarVisible, project.treeSelectedID != TreeRow.fileID(path) else { return }
        project.revealInTree(path, flash: false)
    }

    // MARK: File tree

    /// How `path` is shown from the working tree: a diff while it has local changes, otherwise the file itself.
    /// While the Changes tab compares with another commit, the diff is against that commit.
    private func worktreeRequest(for path: String, in project: Project) -> DiffRequest {
        if project.tab == .changes, let comparison = project.comparison {
            if let change = project.comparedChange(path) {
                return project.request(compared: change, with: comparison, ignoreWhitespace: settings.ignoreWhitespace)
            }
            return DiffRequest(root: project.url, path: path, oldPath: nil, kind: nil, source: .file)
        }
        if let change = project.changes.first(where: { $0.path == path }) {
            return project.request(for: change, ignoreWhitespace: settings.ignoreWhitespace)
        }
        return DiffRequest(root: project.url, path: path, oldPath: nil, kind: nil, source: .file)
    }

    /// The user picked a row in the tree. Selecting a row from code (locating a file) does not come through here.
    func treeSelectionChanged(_ project: Project) {
        guard project.id == selectedProjectID, let id = project.treeSelectedID, id.hasPrefix("f:") else { return }
        browse(String(id.dropFirst(2)), in: project, line: nil)
    }

    /// Turns the staging-area mode on or off (#35): every list reads its changes again, split or not.
    func setStagingArea(_ on: Bool) {
        guard settings.useStagingArea != on else { return }
        settings.useStagingArea = on
        settings.save()
        for project in projects {
            project.usesStagingArea = on
            project.selectedChangeIDs = []
            project.refresh()
        }
        updateCommitTicks()
        showToast(on ? L("Using the staging area: a tick stages, Commit takes what is staged", "使用暂存区：勾选即暂存，提交的是暂存区里的内容")
                     : L("Not using the staging area: ticks pick what to commit", "不使用暂存区：勾选决定提交哪些内容"))
    }

    /// Shows the files `.gitignore` leaves out in the file tree, or hides them again (#24, #34).
    func toggleIgnoredFiles() {
        settings.showIgnoredFiles.toggle()
        settings.save()
        for project in projects {
            project.showsIgnored = settings.showIgnoredFiles
            project.invalidateTree()
        }
        // Only the tree on screen lists again now; the others do when they are shown.
        currentProject?.loadTree()
    }

    /// ⌥F1: select the file on screen in the tree, with its folders opened and scrolled into view.
    func locateInTree() {
        guard let project = currentProject else { return }
        guard let path = viewer.request.flatMap({ $0.root == project.url ? $0.path : nil }) else {
            focusTree()
            return
        }
        if project.revealInTree(path, flash: true) {
            focusTree()
        } else {
            showToast(L("This file is not in the working tree", "这个文件不在当前工作区里"))
        }
    }

    func setTab(_ tab: ProjectTab) {
        guard let project = currentProject else { return }
        if !listVisible { listVisible = true }
        // A group's list has no Log: the repository on screen's own is shown.
        if groupInView != nil, tab == .log { selectedGroup = nil }
        if project.tab != tab {
            project.tab = tab
            project.browsedPath = nil
            syncViewer()
        }
        focusList()
    }

    /// Where Next or Previous File would go in the active list, worked out without moving there.
    private enum FileStep {
        case group(Project, FileChange)
        case tree(TreeRow)
        case compare(FileChange)
        case changes(FileChange)
        case log(FileChange)

        var path: String {
            switch self {
            case .group(_, let change), .compare(let change), .changes(let change), .log(let change): return change.path
            case .tree(let row): return row.path
            }
        }
    }

    /// The file `stepFile(delta)` would move to; nil at either end.
    private func fileStepTarget(_ delta: Int) -> FileStep? {
        guard let project = currentProject else { return nil }
        if let folder = groupInView, project.browsedPath == nil {
            return groupStepTarget(folder, delta).map { .group($0.project, $0.change) }
        }
        let listed = project.comparison != nil ? project.compareChanges : project.changes
        if let path = project.browsedPath, !(project.tab == .changes && listed.contains { $0.path == path }) {
            // Browsing a file the list column does not hold: walk the files the tree shows.
            let files = project.treeRows().filter { !$0.isDirectory }
            guard !files.isEmpty else { return nil }
            let current = files.firstIndex { $0.path == path } ?? files.firstIndex { $0.id == project.treeSelectedID }
            let index = current.map { $0 + delta } ?? (delta > 0 ? 0 : files.count - 1)
            guard index >= 0, index < files.count else { return nil }
            return .tree(files[index])
        }
        switch project.tab {
        case .changes where project.comparison != nil:
            let files = ChangeTree.orderedFiles(changes: project.compareChanges, flat: settings.flatList,
                                                filter: project.filter, splitUnversioned: true)
            return neighbour(in: files, of: project.compareSelectedID, delta: delta).map { .compare($0) }
        case .changes:
            let files = ChangeTree.orderedFiles(changes: project.changes, flat: settings.flatList,
                                                filter: project.filter, splitUnversioned: true)
            return neighbour(in: files, of: project.selectedChangeID, delta: delta).map { .changes($0) }
        case .log:
            let files = ChangeTree.orderedFiles(changes: project.commitFiles, flat: settings.flatList,
                                                filter: "", splitUnversioned: false)
            return neighbour(in: files, of: project.selectedCommitFileID, delta: delta).map { .log($0) }
        }
    }

    /// The path of the file Next (1) or Previous (-1) File would show, for a hint before moving; nil at either end.
    func peekFile(_ delta: Int) -> String? { fileStepTarget(delta)?.path }

    /// Moves to the next/previous file in the active list. Returns false at either end.
    @discardableResult
    func stepFile(_ delta: Int) -> Bool {
        guard let project = currentProject, let target = fileStepTarget(delta) else { return false }
        switch target {
        case .group(let owner, let change):
            showInGroup(change, of: owner)
        case .tree(let row):
            project.treeSelectedID = row.id
            treeSelectionChanged(project)
        case .compare(let change):
            for id in ChangeTree.ancestors(of: change.path, in: project.compareCollapsed) { project.compareCollapsed.remove(id) }
            project.compareSelectedID = ChangeRow.fileID(change)
            compareSelectionChanged(project)
        case .changes(let change):
            for id in ChangeTree.ancestors(of: change.path, in: project.collapsed) { project.collapsed.remove(id) }
            project.selectedChangeID = ChangeRow.fileID(change)
            changeSelectionChanged(project)
        case .log(let change):
            for id in ChangeTree.ancestors(of: change.path, in: project.commitCollapsed) { project.commitCollapsed.remove(id) }
            project.selectedCommitFileID = ChangeRow.fileID(change)
            commitFileSelectionChanged(project)
        }
        return true
    }

    private func neighbour(in files: [FileChange], of selected: String?, delta: Int) -> FileChange? {
        guard !files.isEmpty else { return nil }
        let index: Int
        if let current = files.firstIndex(where: { ChangeRow.fileID($0) == selected }) {
            index = current + delta
        } else {
            index = delta > 0 ? 0 : files.count - 1
        }
        return index >= 0 && index < files.count ? files[index] : nil
    }

    /// Opens a file by path (from a search): as a diff when it has local changes, otherwise as a plain file.
    func openFile(in project: Project, path: String, line: Int?) {
        if selectedProjectID != project.id {
            selectedProjectID = project.id
            persistProjects()
        }
        browse(path, in: project, line: line)
        follow(path, in: project)
    }

    func browse(_ path: String, in project: Project, line: Int?) {
        noteRecent(project, path)
        project.browsedPath = path
        viewer.setBaseStamp(project.status.headOID)
        markInChanges(path, in: project)
        let sameFile = viewer.request?.path == path && viewer.request?.root == project.url
        viewer.open(worktreeRequest(for: path, in: project), line: line, preserveScroll: sameFile && line == nil)
    }

    func noteRecent(_ project: Project, _ path: String) {
        let entry = RecentFile(projectID: project.id, path: path)
        recent.removeAll { $0 == entry }
        recent.insert(entry, at: 0)
        if recent.count > 40 { recent.removeLast(recent.count - 40) }
    }

    // MARK: Panels and focus

    func changeInterfaceFontSize(by delta: Double) {
        let range = Settings.uiFontRange
        let size = min(range.upperBound, max(range.lowerBound, settings.uiFontSize + delta))
        guard size != settings.uiFontSize else { return }
        settings.uiFontSize = size
        settings.save()
    }

    func changeTerminalFontSize(by delta: Double) {
        let range = Settings.terminalFontRange
        let size = min(range.upperBound, max(range.lowerBound, settings.terminalFontSize + delta))
        guard size != settings.terminalFontSize else { return }
        settings.terminalFontSize = size
        settings.save()
        terminals.applyFont(size: size, family: settings.terminalFontFamily)
    }

    /// A font family picked in Settings for code; nil puts back the default face.
    func chooseCodeFont(_ family: String?) {
        guard family != settings.codeFontFamily else { return }
        settings.codeFontFamily = family
        settings.save()
        viewer.applyCodeFont()
    }

    /// A font family picked in Settings for terminals; nil puts back the default face.
    func chooseTerminalFont(_ family: String?) {
        guard family != settings.terminalFontFamily else { return }
        settings.terminalFontFamily = family
        settings.save()
        terminals.applyFont(size: settings.terminalFontSize, family: family)
    }

    private func rememberParts() {
        guard settings.sidebarVisible != sidebarVisible || settings.listVisible != listVisible
            || settings.viewerVisible != viewerVisible else { return }
        settings.sidebarVisible = sidebarVisible
        settings.listVisible = listVisible
        settings.viewerVisible = viewerVisible
        settings.save()
    }

    func toggleSidebar() {
        if sidebarVisible, !canHide(.sidebar) { return NSSound.beep() }
        // Hidden with the keyboard in its file tree, the sidebar hands it on.
        let treeFocused = sidebarVisible && focusedListName == KeyboardListName.tree
        panelsBeforeMaximize = nil
        withAnimation(.snappy(duration: 0.2)) { sidebarVisible.toggle() }
        if treeFocused { focusAfterHiding() }
    }

    /// The list's switch: shows or hides the list, on whichever tab it is.
    func toggleList() {
        guard currentProject != nil else { return }
        if listVisible, !canHide(.list) { return NSSound.beep() }
        let listFocused = listVisible && focusedListName.map { $0 != KeyboardListName.tree } == true
        panelsBeforeMaximize = nil
        withAnimation(.snappy(duration: 0.2)) { listVisible.toggle() }
        if listFocused { focusAfterHiding() }
    }

    /// The custom list that has the keyboard, by the name it was given ("tree", "list", …).
    var focusedListName: String? {
        (window?.firstResponder as? KeyCatcher.CatcherView)?.identifier?.rawValue
    }

    /// ⌘0 / ⌘9: show that tool window, or hide the list if it is already showing it.
    func toggleTab(_ tab: ProjectTab) {
        guard let project = currentProject else { return }
        if listVisible, project.tab == tab {
            // As in the IDE: the first press brings the keyboard to the tool window, the next one hides it.
            if let name = focusedListName, name != KeyboardListName.tree, canHide(.list) {
                withAnimation(.snappy(duration: 0.2)) { listVisible = false }
                focusAfterHiding()
            } else {
                focusList()
            }
        } else {
            withAnimation(.snappy(duration: 0.2)) { listVisible = true }
            setTab(tab)
        }
    }

    /// ⌘1, the IDE's Project tool window: the file tree in the sidebar. Pressed again with the tree focused, it hides the sidebar.
    func toggleFileTree() {
        guard currentProject != nil else {
            toggleSidebar()
            return
        }
        if sidebarVisible, focusedListName == KeyboardListName.tree, canHide(.sidebar) {
            withAnimation(.snappy(duration: 0.2)) { sidebarVisible = false }
            focusAfterHiding()
        } else {
            focusTree()
        }
    }

    func focusTree() {
        if !sidebarVisible { withAnimation(.snappy(duration: 0.2)) { sidebarVisible = true } }
        currentProject?.loadTree()
        treeFocusToken += 1
        KeyCatcher.pending = (treeFocusToken, CACurrentMediaTime())
    }

    func focusList() {
        if !listVisible { withAnimation(.snappy(duration: 0.2)) { listVisible = true } }
        listFocusToken += 1
        KeyCatcher.pending = (listFocusToken, CACurrentMediaTime())
    }

    /// Puts the keyboard in the viewer, showing it first if it was hidden (#43).
    func focusViewer() {
        revealViewer()
        viewer.focusCanvas()
    }

    // MARK: Popups

    func present(_ kind: Popup) {
        if popup == nil { responderBeforePopup = window?.firstResponder }
        // Another popup over an unanswered question cancels the question, so whoever asked hears back.
        if popup == .dialog, kind != .dialog, let request = dialog {
            dialog = nil
            request.onCancel()
        }
        if popup == .gitGraph, kind != .gitGraph { gitGraph.release() }
        popup = kind
    }

    func dismissPopup(restoreFocus: Bool = true) {
        guard popup != nil else { return }
        let unanswered = popup == .dialog ? dialog : nil
        if popup == .gitGraph { gitGraph.release() }
        dialog = nil
        popup = nil
        if restoreFocus {
            if let responder = responderBeforePopup as? NSView, responder.window != nil {
                window?.makeFirstResponder(responder)
            } else {
                focusAfterHiding()
            }
        }
        unanswered?.onCancel()
    }

    func showQuickOpen(_ scope: QuickOpenModel.Scope) {
        guard currentProject != nil || scope == .actions else {
            presentAddProject()
            return
        }
        if popup == .quickOpen, quickOpen.scope == scope {
            dismissPopup()
            return
        }
        quickOpen.prepare(scope: scope)
        present(.quickOpen)
    }

    func showFindInPath() {
        guard currentProject != nil else { return }
        let selected = viewer.container?.canvas.selectedText()
        finder.prepare(seed: selected.flatMap { $0.contains("\n") || $0.isEmpty ? nil : $0 })
        present(.findInPath)
    }

    func showToast(_ text: String, action: ToastAction? = nil) {
        toastWork?.cancel()
        toastAction = action
        withAnimation(.snappy(duration: 0.2)) { toast = text }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.25)) { self?.toast = nil }
            self?.toastAction = nil
        }
        toastWork = work
        // Long enough to reach for the button when there is one.
        DispatchQueue.main.asyncAfter(deadline: .now() + (action == nil ? 2.6 : 6), execute: work)
    }

    func dismissToast() {
        toastWork?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { toast = nil }
        toastAction = nil
    }

    // MARK: File actions

    var currentFileURL: URL? {
        viewer.request.map { $0.root.appendingPathComponent($0.path) }
    }

    func copyPath(withLine: Bool = false) {
        guard let request = viewer.request else { return }
        var text = request.path
        if withLine, let line = viewer.container?.canvas.currentLineNumber() { text += ":\(line)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showToast(L("Copied \(text)", "已复制 \(text)"))
    }

    func revealInFinder() {
        guard let url = currentFileURL, !url.isSSH else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
        }
    }

    /// ⌥⌘T: types the file on screen — with the selected lines, if any — into the terminal, ready to hand to an agent.
    func insertReferenceInTerminal() {
        guard let project = currentProject, let request = viewer.request, request.root == project.url else { return }
        var text = Shell.quote(request.path)
        if let lines = viewer.container?.canvas.selectedLineRange() {
            text += lines.count > 1 ? ":\(lines.lowerBound)-\(lines.upperBound)" : ":\(lines.lowerBound)"
        }
        terminals.type(text + " ", in: project)
    }

    func viewerContextMenu() -> NSMenu? {
        guard viewer.request != nil else { return nil }
        let menu = NSMenu()
        if let canvas = viewer.container?.canvas, canvas.editSelection != nil {
            menu.addItem(ClosureMenuItem(L("Cut", "剪切")) { [weak canvas] in canvas?.cut(nil) })
            menu.addItem(ClosureMenuItem(L("Copy", "复制")) { [weak canvas] in canvas?.copy(nil) })
            if NSPasteboard.general.availableType(from: [.string]) != nil {
                menu.addItem(ClosureMenuItem(L("Paste", "粘贴")) { [weak canvas] in canvas?.paste(nil) })
            }
            menu.addItem(.separator())
        } else if viewer.container?.canvas.selectedText() != nil {
            menu.addItem(ClosureMenuItem(L("Copy", "复制")) { [weak self] in self?.viewer.container?.canvas.copy(nil) })
            menu.addItem(.separator())
        }
        if let project = currentProject, let change = viewerChange(in: project) {
            var added = false
            if viewer.canRevertHunks, let hunk = viewer.container?.canvas.contextHunk {
                menu.addItem(ClosureMenuItem(L("Rollback This Change", "回滚这一处变更")) { [weak self] in self?.rollbackHunk(hunk) })
                added = true
            }
            if Self.canRollback(change) {
                menu.addItem(ClosureMenuItem(L("Rollback File…", "回滚整个文件…")) { [weak self] in self?.rollback([change], in: project) })
                added = true
            }
            if Self.canDelete(change) {
                menu.addItem(ClosureMenuItem(L("Delete File…", "删除文件…")) { [weak self] in self?.delete([change], in: project) })
                added = true
            }
            if added { menu.addItem(.separator()) }
            if addCommitPickItems(to: menu, project: project) { menu.addItem(.separator()) }
        }
        if let project = currentProject { addHistoryItems(to: menu, project: project) }
        if AppEnvironment.canOpenEditors, let request = viewer.request {
            let place = viewer.container?.canvas.contextEditorLocation ?? viewer.container?.canvas.editorLocation() ?? (line: 1, column: 1)
            menu.addItem(ClosureMenuItem(openInEditorTitle) { [weak self] in
                self?.openInEditor(root: request.root, path: request.path, line: place.line, column: place.column)
            })
        }
        menu.addItem(ClosureMenuItem(L("Select in File Tree", "在文件树中定位")) { [weak self] in self?.locateInTree() })
        if AppEnvironment.hasTerminal {
            menu.addItem(ClosureMenuItem(L("Insert Path into Terminal", "把路径插入终端")) { [weak self] in self?.insertReferenceInTerminal() })
        }
        menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) { [weak self] in self?.revealInFinder() })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("Copy Path", "复制路径")) { [weak self] in self?.copyPath() })
        menu.addItem(ClosureMenuItem(L("Copy Path with Line Number", "复制路径和行号")) { [weak self] in self?.copyPath(withLine: true) })
        return menu
    }
}
