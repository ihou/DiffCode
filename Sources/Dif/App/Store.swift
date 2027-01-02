import AppKit
import Observation
import SwiftUI

enum Popup: Equatable {
    case quickOpen
    case findInPath
    case goToLine
    /// The headings of the Markdown file on screen (#42).
    case outline
    /// Every marked file and line of the project (#221).
    case marks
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
    /// The file this window shows, and nothing beside it: it has no projects. Nil for every other.
    let singleFile: SingleFile?
    /// This window compares two texts of the user's own (#135): it has no projects.
    let comparesTexts: Bool
    /// This window compares two folders (#146), and has no projects either; nil for every other.
    let folders: FolderComparisonModel?
    /// The file lists as they were drawn last.
    @ObservationIgnored let listings = KeptListings()
    /// This window lists the turns of Codex's that changed a file (#206), and has no projects either; nil for every other.
    let codexTurns: CodexTurnsModel?
    /// Two texts or two folders beside each other: no projects, no terminals.
    var isComparisonWindow: Bool { comparesTexts || folders != nil }
    /// A window without projects: one file's, or one comparing things.
    var hasNoProjects: Bool { singleFile != nil || isComparisonWindow || codexTurns != nil }
    /// A window that has a header along its top, and a list beside the viewer.
    var hasOwnHeader: Bool { folders != nil || codexTurns != nil }
    /// The window with the user's project list, which alone saves it: not one folder's, nor one without projects.
    var isMainWindow: Bool { single == nil && !hasNoProjects }
    let settings: Settings
    let tips = FeatureTips()
    let viewer = ViewerModel()
    let quickOpen = QuickOpenModel()
    let finder = FindInPathModel()
    /// Moves when there is something new for the tree's details column, and when that is switched: the tree draws again.
    var detailsArrived = 0
    let terminals = TerminalManager()
    let gitGraph = GitGraphModel()
    /// The custom-layout editor, quick header drags, divider drags and the deletion notice.
    let layoutFlow = LayoutFlowModel()
    /// Where the parts lie in the window, in points from the top-left of the workspace: what layout drags compare with.
    @ObservationIgnored var layoutBounds = CGRect.zero
    /// A layout is being applied or an edit's visibility is being put on the panels: visibility changes it causes are
    /// not the user toggling a part.
    @ObservationIgnored var applyingLayout = false
    /// Waits for the keys of a command's new shortcut in the keymap (#74).
    let shortcutRecorder = ShortcutRecorder()
    /// Where each project's branch sits in the sidebar, in window coordinates: ⌥⌘B opens the graph under it.
    @ObservationIgnored var branchLabelFrames: [UUID: CGRect] = [:]
    /// Opens a file in the app chosen for the file tree's double-clicks (#104) instead of the system; for tests.
    @ObservationIgnored var treeAppOpener: ((_ file: URL, _ app: URL) -> Void)?
    /// With the projects as tabs (#64): what each tab goes back to when clicked, by its key.
    @ObservationIgnored var tabPicks: [String: TopTab.Pick] = [:]

    var projects: [Project] = []
    /// The projects whose repositories inside are folded away in the sidebar, by path; and the groups folded away.
    var collapsedProjects: Set<String> = []
    /// Plain folders the user added (not repositories themselves), by path: the repositories in each are listed
    /// under it as a group (#32).
    var projectGroups: [String] = []
    /// What the user calls groups (#180), by their keys: every one of the user's own, which `projectGroups` has as "own:"
    /// and something unique, and folders with a name given in DiffCode.
    var groupNames: [String: String] = [:]
    /// Projects put in a group by the user, or out of the one their folder is in (`ProjectTree.Groups.chosen`).
    var projectChoices: [String: String] = [:]
    /// Repositories taken out of the list that are inside a project or a group still there, by path: a refresh, which
    /// lists what it finds in it, leaves these out (#121). Adding one again takes it off this list.
    @ObservationIgnored var removedProjects: Set<String> = []
    /// The top-level projects and groups set aside below the divider as less used (#64), by path, in the order they
    /// were put there; and whether they are folded away under it.
    var setAsideProjects: [String] = []
    /// When each project last changed, by its key, as the list goes by it when it is ordered so (#142): taken now and then
    /// from the projects themselves (`takeProjectChanges`).
    var projectChanges: [String: TimeInterval] = [:]
    @ObservationIgnored var reorderTask: Task<Void, Never>?
    @ObservationIgnored var reorderEnd = Date.distantPast
    var setAsideFolded = false
    /// Whether the column of pictures shows them too (#177): its own, folded away until asked for.
    var railLessUsed = false
    /// What the projects are searched for; nil while there is no search field. In the store, so that typing in the list
    /// opens it (#132).
    var projectSearch: String? {
        didSet {
            // Every new search starts with everything open: what was found must be in sight.
            if projectSearch?.trimmingCharacters(in: .whitespaces) != oldValue?.trimmingCharacters(in: .whitespaces) {
                searchCollapsed = []
            }
        }
    }
    /// What was folded during the search (#132), by path: it goes with the search, the list's own folding stays.
    var searchCollapsed: Set<String> = []
    /// Bumped to give the search field the keyboard; `projectSearchKey`, a key pressed in the list, for it to type.
    var projectSearchFocusToken = 0
    @ObservationIgnored var projectSearchKey: NSEvent?
    /// The search was opened by typing in the list, so Escape takes the keyboard back there.
    @ObservationIgnored var projectSearchFromList = false
    /// The list of every project is open, at the end of the tabs or under the pictures.
    var allProjectsShown = false
    /// The work tree that was selected when DiffCode last quit, until git lists it again.
    @ObservationIgnored private var awaitedSelection: String?
    var selectedProjectID: UUID? {
        didSet {
            guard selectedProjectID != oldValue else { return }
            terminals.updatePolling()
            terminals.projectChanged()
            // A project outside the group on screen was picked (a search, Quick Open): the group's list gives way.
            if let folder = selectedGroup, let project = currentProject, !isInGroup(project, folder) { selectedGroup = nil }
            // The one on screen is looked at more often. Not before what changed the selection has refreshed it itself.
            if currentProject?.isRemote == true { DispatchQueue.main.async { [weak self] in self?.pollRepositories() } }
            // The docked graph (#165) is the project's on screen.
            if graphVisible { syncDockedGraph() }
        }
    }
    /// The group whose repositories' changes the list column shows together (#32); the current project is then the
    /// one of them the viewer shows a file of.
    var selectedGroup: String?
    /// Several rows of the projects' list picked at once, to remove them together (#121).
    var projectPicks = ProjectPicks()
    /// The group's list: the row picked, every row selected, the filter, the repositories folded.
    var groupSelection: String?
    var groupSelectedIDs: Set<String> = []
    var groupFileFilter: FileFilter { FileFilter(groupFilter, isPattern: settings.filtersByPattern, onlyMarked: groupShowsOnlyMarked) }
    var groupFilter = "" { didSet { groupFilterChanged() } }
    /// "Show Only Flagged Files" was clicked over a group's list (#221): `groupShowsOnlyMarked` says whether there are any.
    var groupOnlyMarked = false { didSet { groupFilterChanged() } }
    /// Marked lines (#221) went along with typing: they are saved with the file.
    @ObservationIgnored var lineMarksUnsaved = false
    private func groupFilterChanged() {
        guard groupFileFilter.isEmpty else { return }
        groupFolds.inSearch = []
        for project in projects where !project.foldedInSearch.isEmpty { project.foldedInSearch = [] }
    }
    private var groupFolds = SearchedFolds()
    var groupFolded: Set<String> {
        get { groupFolds[searching: !groupFileFilter.isEmpty] }
        set { groupFolds[searching: !groupFileFilter.isEmpty] = newValue }
    }
    /// The message under each group's list, by its folder.
    var groupMessages: [String: String] = [:]
    var isGroupCommitting = false
    var popup: Popup? {
        didSet { viewer.container?.canvas.isCovered = popup != nil }
    }
    /// What this window shows (#43), kept for the next window and the next launch.
    var sidebarVisible: Bool { didSet { rememberParts() } }
    var listVisible: Bool { didSet { rememberParts() } }
    /// The viewer may be hidden too, leaving its room to the others.
    var viewerVisible: Bool { didSet { rememberParts() } }
    /// The Git graph docked over the list and the viewer (#165).
    var graphVisible: Bool { didSet { rememberParts() } }
    var toast: String?
    /// A button shown with the toast ("Undo"); the toast stays up longer while it has one.
    var toastAction: ToastAction?
    /// The repositories being cloned (#196), in the order they were asked for.
    var clones: [CloneJob] = []
    var memoryMB: Double = 0
    var titlebarHeight: CGFloat = 38
    var listFocusToken = 0
    /// Of a range of its own: a commit's files that are only now coming on screen take a request made for them.
    var logFilesFocusToken = 5_000_000
    /// Counts in a range of its own: the tree and the list are on screen together and must not answer each other's requests.
    var treeFocusToken = 1_000_000
    /// The projects' list (#132), in a range of its own too.
    var projectsFocusToken = 2_000_000
    var isFullScreen = false
    /// The App Store edition found no git it may run (the developer tools are not installed).
    var gitMissing = false
    /// What this window is for has been read: before that, no projects does not mean there are none.
    private(set) var hasStarted = false
    /// The question on screen, while `popup == .dialog`.
    var dialog: DialogRequest?
    /// A question was asked while the Git graph was open (#84): the graph stays under it, and comes back when it is
    /// answered.
    var graphUnderDialog = false
    var dialogFocusToken = 4_000_000
    /// Where the Git graph drops down from (window coordinates, top left); nil puts it under the title bar.
    var gitGraphAnchor: CGPoint?
    /// Bumped to put the keyboard in the commit message.
    var commitFocusToken = 0
    /// The AI writing commit messages (#35), by the box each is for, while it runs: one for every box that asked (#161).
    var messageGenerations: [MessageGeneration.Target: MessageGeneration] = [:]
    /// Where the AI service's key is kept (#123).
    @ObservationIgnored var aiKeys: any AIKeyStore = KeychainKeys.standard
    @ObservationIgnored var commitFocusRequestedAt: CFTimeInterval = 0

    @ObservationIgnored var recent: [RecentFile] = []
    /// Rollbacks and deletes that can still be undone, oldest first.
    @ObservationIgnored var undoStack: [UndoItem] = []
    /// One edit at a time: a second click while git is still working is ignored.
    @ObservationIgnored var isApplyingEdit = false
    /// What it does is taking one back.
    var isUndoing = false
    /// Files being copied over those of the other side of a comparison (#201).
    var overwriting: OverwritingProgress?
    /// Closing or quitting was asked for meanwhile: told once that is over whether nothing is left to be said in the window.
    @ObservationIgnored var afterOverwriting: ((Bool) -> Void)?
    /// The last tick on a new file being carried out (`setTracked`): the next one waits for it.
    @ObservationIgnored var trackingWork: Task<Void, Never>?
    @ObservationIgnored weak var window: NSWindow? { didSet { syncWindowMovability() } }
    /// Whether the app is frontmost. In the background no key reaches the window, so its custom layout locks it against
    /// moving until a press brings the app back.
    @ObservationIgnored var appIsActive = NSApp?.isActive ?? true { didSet { syncWindowMovability() } }
    @ObservationIgnored private var toastWork: DispatchWorkItem?
    @ObservationIgnored private var memoryTimer: Timer?
    /// When the next look at a repository on another computer is due (`pollRepositories`).
    @ObservationIgnored var pollTimer: Timer?
    /// Files or folders are held over the window that it takes.
    var isDropTargeted = false
    /// Tells when another program writes the file of this window.
    @ObservationIgnored var singleFileWatcher: FileWatcher?
    /// A test's window works as one in front of the user, though others cover it.
    @ObservationIgnored var countsAsInFront = false
    /// Fetches every project's remotes now and then while the window shows (#51).
    @ObservationIgnored private(set) lazy var autoFetcher = AutoFetcher(store: self)
    @ObservationIgnored private weak var responderBeforePopup: NSResponder?
    /// What showed before one part was shown alone (⇧⌘F12, ⌥-click on a switch), to put back.
    @ObservationIgnored var panelsBeforeMaximize: Set<WindowLayout.Region>?

    init(single: SingleRepository? = nil, file: SingleFile? = nil, comparesTexts: Bool = false, comparesFolders: Bool = false,
         codexTurns: CodexTurnsModel? = nil, settings: Settings = .shared) {
        self.settings = settings
        sidebarVisible = settings.sidebarVisible
        listVisible = settings.listVisible
        viewerVisible = settings.viewerVisible
        graphVisible = settings.graphVisible
        self.single = single
        singleFile = file
        self.comparesTexts = comparesTexts
        folders = comparesFolders ? FolderComparisonModel() : nil
        self.codexTurns = codexTurns
        Git.proxy = settings.networkProxy
        viewer.settings = settings
        viewer.onExit = { [weak self] in
            guard let self else { return }
            // Escape returns to wherever the file was picked: the tree, the commit's file list in Log, else the changes list.
            let inTree = self.currentProject.map { $0.browsedPath != nil || self.showsFilesTab($0) } == true
            if inTree, self.treeShows {
                self.focusTree()
            } else if self.currentProject?.tab == .log, self.listVisible, self.settings.logDetails != .message {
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
        viewer.onFiles = { [weak self] over, dropped in
            self?.isDropTargeted = over
            if let dropped { self?.takeDropped(dropped) }
        }
        viewer.onRevertHunk = { [weak self] index in self?.rollbackHunk(index) }
        viewer.onToggleCommitHunk = { [weak self] index in self?.toggleCommitHunk(index) }
        viewer.onDocumentChanged = { [weak self] in self?.viewerDocumentChanged() }
        // A save shows in the Changes list straight away, without waiting for the file watcher.
        viewer.onFileWritten = { [weak self] root in
            self?.saveLineMarks()
            self?.projects.first { $0.url == root }?.refresh()
        }
        viewer.lineMarks = { [weak self] in self?.lineMarks(of: $0) ?? [] }
        viewer.onLineMarksPlaced = { [weak self] in self?.lineMarksPlaced($0, $1, byTyping: $2) }
        viewer.onOpenAnnotation = { [weak self] entry in self?.openAnnotation(entry) }
        viewer.onOpenRepositoryFile = { [weak self] path in
            guard let self, let root = self.viewer.request?.root, let project = self.projects.first(where: { $0.url == root }) else { return }
            self.openFile(in: project, path: path, line: nil)
        }
        viewer.canRunFiles = { [weak self] root in
            guard let self, let project = self.projects.first(where: { $0.url == root }) else { return false }
            return self.canRunScripts(in: project)
        }
        viewer.onRunFile = { [weak self] root, path, firstLine in
            guard let self, let project = self.projects.first(where: { $0.url == root }) else { return }
            self.runFile(path, firstLine: firstLine, in: project)
        }
        viewer.onShowOutline = { [weak self] in self?.present(.outline) }
        viewer.onExportMarkdown = { [weak self] format in self?.presentMarkdownExport(format) }
        // Typing in the preview tab keeps it open (#120); each tab comes back scrolled where it was left.
        viewer.onEdit = { [weak self] in self?.pinPreview() }
        viewer.onLeave = { [weak self] request, place in self?.noteTabPlace(request, place) }
        FileDetails.onArrive = { [weak self] _ in self?.detailsArrived += 1 }
        quickOpen.store = self
        finder.store = self
        terminals.store = self
        gitGraph.store = self
        layoutFlow.locksWindowChanged = { [weak self] in self?.syncWindowMovability() }
        if comparesTexts { leaveViewerAlone() }
    }

    var currentProject: Project? {
        guard let id = selectedProjectID else { return nil }
        return projects.first { $0.id == id }
    }

    func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }

    /// The innermost project that holds `path`, a whole one on this computer or on `target`, and the path in it.
    func projectHolding(_ path: String, on target: SSHTarget?) -> (project: Project, path: String)? {
        func search(_ path: String, _ root: (Project) -> String) -> (project: Project, path: String)? {
            projects.filter { $0.url.sshTarget == target }
                .compactMap { project in TypedPath.below(root(project), path).map { (project, $0) } }
                .min { a, b in a.1.utf8.count != b.1.utf8.count ? a.1.utf8.count < b.1.utf8.count : a.0.id == selectedProjectID }
        }
        if let found = search(path, { $0.url.remotePath }) { return found }
        guard target == nil else { return nil }
        // By way of a link: /tmp/shop is /private/tmp/shop. One the path itself ends with is not followed.
        let url = URL(fileURLWithPath: path)
        let real = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
        return search(real.path) { $0.url.resolvingSymlinksInPath().path }
    }

    // MARK: Lifecycle

    func bootstrap() {
        defer { hasStarted = true }
        gitMissing = !Git.isAvailable
        // Two texts (#135): no projects, no terminals, nothing to fetch.
        guard !comparesTexts else { return viewer.compareTexts() }
        guard folders == nil else { return }
        guard codexTurns == nil else { return lookForCodexTurns() }
        if let singleFile { return openSingleFile(singleFile) }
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
        let (roots, cut) = single.listed
        if cut {
            let most = Git.discoveryLimit
            showToast(L("Only the first \(most) repositories are shown · one folder shows at most \(most)", "只显示前 \(most) 个仓库 · 一个文件夹最多显示 \(most) 个"))
        }
        for root in roots {
            let project = Project(url: root)
            // Asks for its folder when selected, as a project of the main window's would.
            project.needsAccess = !access.covers(root.path)
            install(project)
        }
        selectedProjectID = projects.first?.id
        projects.forEach { $0.refresh() }
        currentProject.map { Project.checkForCodex([$0]) }
        reorderProjects(within: 5)
        syncViewer()
        for project in projects {
            Task { @MainActor in
                let found = await Git.repositories(for: project.url, depth: self.settings.scanDepth)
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
        groupNames = defaults.dictionary(forKey: "groupNames") as? [String: String] ?? [:]
        projectChoices = defaults.dictionary(forKey: "projectGroupChoices") as? [String: String] ?? [:]
        removedProjects = Set(defaults.stringArray(forKey: "removedProjects") ?? [])
        setAsideProjects = defaults.stringArray(forKey: "setAsideProjects") ?? []
        setAsideFolded = defaults.bool(forKey: "setAsideFolded")
        railLessUsed = defaults.bool(forKey: "railLessUsed")
        projectChanges = defaults.dictionary(forKey: "projectChanges") as? [String: TimeInterval] ?? [:]
        let last = defaults.string(forKey: "selectedProject")
        // A work tree was selected: it is listed once its repository has been asked for its work trees.
        if let last, !projects.contains(where: { $0.key == last }) { awaitedSelection = last }
        selectedProjectID = (projects.first { $0.key == last } ?? projects.first)?.id
        // The project on screen first: the others wait their turns to read their status (#113).
        let selected = selectedProjectID
        projects.filter { $0.id == selected }.forEach { $0.refresh() }
        projects.filter { $0.id != selected }.forEach { $0.refresh() }
        currentProject.map { Project.checkForCodex([$0]) }
        reorderProjects(within: 5)
        syncViewer()
    }

    /// The window of one folder is closing: what it typed goes to the files, its terminals and what the AI was writing
    /// for it end, and nothing of it keeps watching or ticking.
    func closeDown() {
        stopComparingFolders()
        stopLookingForCodexTurns()
        stopClones()
        singleFileWatcher?.stop()
        singleFileWatcher = nil
        _ = viewer.saveEdits()
        terminals.terminateAll()
        messageGenerations.keys.forEach { stopGeneratingMessage(for: $0) }
        projects.forEach { $0.stopWatching() }
        pollTimer?.invalidate()
        pollTimer = nil
        memoryTimer?.invalidate()
        memoryTimer = nil
        reorderTask?.cancel()
        autoFetcher.stop()
        toastWork?.cancel()
        // What was replaced where there is no Trash is kept until now (#201).
        if isComparisonWindow { undoStack.forEach { $0.discard() } }
    }

    /// The app came to the front or went to the back, or the window was covered or uncovered. Periodic work runs
    /// only while it can be seen, so an idle DiffCode in the background never wakes up.
    func visibilityChanged() {
        guard !hasNoProjects else { return }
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
        pollRepositories()
    }

    /// Settings' automatic fetch: how often, in minutes; 0 off.
    func setAutoFetch(_ minutes: Int) {
        settings.autoFetchMinutes = minutes
        settings.save()
        // What a shorter interval makes due goes now.
        autoFetcher.runDue()
    }

    /// Settings' terminal shell (#92): asks for a command; empty, the login shell.
    func editTerminalShell() {
        var request = DialogRequest(
            style: .info, symbol: "apple.terminal",
            title: L("Terminal shell", "终端 shell"),
            message: L("The command new terminals run, such as /opt/homebrew/bin/fish: a program alone starts as a login shell, else with the arguments as written. "
                       + "Leave it empty for your login shell. Terminals of repositories on another computer use the shell there.",
                       "新开的终端运行的命令，例如 /opt/homebrew/bin/fish：只写程序时按登录 shell 启动，否则原样带上写的参数。"
                       + "留空则用你的登录 shell。其他电脑上的仓库，终端仍用那边的 shell。"),
            confirmTitle: L("Save", "保存"))
        request.input = .init(placeholder: "/opt/homebrew/bin/fish", text: settings.terminalShell ?? "")
        request.onSubmit = { [weak self] command in self?.setTerminalShell(command) }
        ask(request)
    }

    /// Terminals already open keep the shell they have.
    func setTerminalShell(_ command: String?) {
        let value = command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        settings.terminalShell = value.isEmpty ? nil : value
        settings.save()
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
        removedProjects.remove(project.key)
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
        project.setsFilesApart = settings.filesApart
        project.listsNewAmong = settings.newFilesAmong
        project.displayName = settings.projectNames[project.key]
        applyOnlyFolder(to: project)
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
        guard isMainWindow else { return }
        let defaults = UserDefaults.standard
        // Work trees listed by git are not the user's list: they come back from git.
        defaults.set(projects.filter { !$0.isDerived }.map(\.key), forKey: "projects")
        defaults.set(currentProject?.key, forKey: "selectedProject")
        let paths = projects.map(\.key)
        forgetGoneGroups(paths)
        defaults.set(projectGroups, forKey: "projectGroups")
        defaults.set(groupNames, forKey: "groupNames")
        defaults.set(projectChoices, forKey: "projectGroupChoices")
        // With the folder it was found in gone too, nothing would bring it back.
        removedProjects = removedProjects.filter { key in (paths + projectGroups).contains { key.hasPrefix($0 + "/") } }
        defaults.set(removedProjects.sorted(), forKey: "removedProjects")
        // Only what is still listed, so the setting does not grow with every folder ever collapsed.
        defaults.set((paths + projectGroups).filter(collapsedProjects.contains), forKey: "collapsedProjects")
        setAsideProjects.removeAll { !paths.contains($0) && !projectGroups.contains($0) }
        defaults.set(setAsideProjects, forKey: "setAsideProjects")
        defaults.set(setAsideFolded, forKey: "setAsideFolded")
        defaults.set(railLessUsed, forKey: "railLessUsed")
    }

    var isWindowVisible: Bool {
        guard let window, !countsAsInFront else { return true }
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
        panel.message = L("Choose Git repositories, or a folder containing several.", "选择 Git 仓库（可多选），或包含多个仓库的文件夹。")
        guard let window else {
            if panel.runModal() == .OK { addProjects(panel.urls) }
            return
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK { self?.addProjects(panel.urls) }
        }
    }

    /// - Parameter selecting: off, the project on screen stays there (#196).
    /// - Parameter report: for a list of folders, hears what became of each, in place of the toasts; files among them
    ///   are not opened (#227).
    func addProjects(_ urls: [URL], selecting: Bool = true, report: ((AddedPaths) -> Void)? = nil) {
        // In the sandbox the folders just chosen are open only now: keep them open for the next launches too.
        let access = FolderAccess.shared
        urls.forEach { access.remember($0) }
        Task { @MainActor in
            var landed: Project?
            var rejected = 0
            var refusal: Git.Refusal?
            // A file to be shown in its repository (`showInProject`): it opens once that is in the list.
            var file: (url: URL, root: URL)?
            // A folder held more repositories than one adds (#113).
            var cut = false
            // The folders that stand for the repository they are in, with that and their path there.
            var chosen: [(root: URL, path: String)] = []
            var outcome = AddedPaths()
            for url in urls {
                var isDirectory: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                guard exists, report == nil || isDirectory.boolValue else {
                    outcome.missing.append(url)
                    continue
                }
                let directory = isDirectory.boolValue ? url : url.deletingLastPathComponent()
                let roots: [URL]
                // Neither a repository nor in one, or one of a repository's folders that holds others.
                var isPlainFolder = false
                if isDirectory.boolValue {
                    isPlainFolder = await Git.chosenRepository(for: directory, depth: self.settings.scanDepth) == nil
                    let place = isPlainFolder ? nil : await Git.folderInRepository(directory)
                    if let place { chosen.append(place) }
                    if let place, !place.path.isEmpty {
                        // A folder inside a repository is all that its project then shows, so none elsewhere in it are
                        // looked for.
                        roots = [place.root]
                    } else {
                        // The repository chosen, or those in a plain folder, and the repositories inside them.
                        let found = await Git.discover(for: directory, depth: self.settings.scanDepth)
                        roots = found.repositories
                        cut = cut || found.cut
                    }
                } else {
                    // A file: the repository it is in, never the ones beside it. In one git will not open (another
                    // user's), git's reason, as for a folder.
                    guard let root = await Git.repositoryRoot(for: directory) else {
                        rejected += 1
                        if refusal == nil { refusal = await Git.refusal(at: directory) }
                        continue
                    }
                    if file == nil { file = (url, root) }
                    // Those in it that were taken out of the list stay out: it is the file that was asked for.
                    roots = await Git.repositories(for: root, depth: self.settings.scanDepth)
                        .filter { $0.projectKey == root.projectKey || !self.removedProjects.contains($0.projectKey) }
                }
                // A plain folder stays in the list as the group of its repositories (#32), in the main window: a
                // window of one folder is that group already.
                if !roots.isEmpty, isPlainFolder, self.isMainWindow {
                    let folder = directory.standardizedFileURL.path
                    if !self.projectGroups.contains(folder) { self.projectGroups.append(folder) }
                }
                if roots.isEmpty {
                    rejected += 1
                    let reason = refusal == nil || report != nil ? await Git.refusal(at: directory) : nil
                    if reason == nil { outcome.empty.append(url) } else { outcome.refused.append(url) }
                    refusal = refusal ?? reason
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
                    outcome.added += 1
                    project.refresh()
                    landed = landed ?? project
                }
            }
            // A work tree just added goes under its repository now, not at that one's next look. All are on this Mac: no
            // other computer is asked.
            for project in self.projects where project.worktreeOf == nil && !project.isRemote { self.syncWorktrees(of: project, force: true) }
            self.narrow(toChosen: chosen)
            if let file, self.open(file.url, in: file.root) {
                // The file is on screen, in its repository.
            } else if let landed {
                if selecting { self.select(landed) }
            } else if rejected > 0, report == nil {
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
            if let report {
                outcome.refusal = refusal
                report(outcome)
            }
            if cut {
                let most = Git.discoveryLimit
                self.showToast(L("Only the first \(most) repositories were added · one folder adds at most \(most)",
                                 "只添加了前 \(most) 个仓库 · 一个文件夹最多添加 \(most) 个"))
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
        lookInside([project])
    }

    /// Looks for repositories inside projects and lists those that are not yet, each right below the project it is in.
    func lookInside(_ looked: [Project]) {
        Task { @MainActor in
            var added = 0
            for project in looked {
                let found = await Git.repositories(for: project.url, depth: self.settings.scanDepth)
                added += self.listInside(project, self.shown(found, in: project))
            }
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
            guard !projects.contains(where: { $0.key == path }), !removedProjects.contains(path) else { continue }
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

    /// The folder was asked for: what is in it is listed again, taken out before or not.
    func listAgain(inside folder: String) {
        removedProjects = removedProjects.filter { !$0.hasPrefix(folder + "/") }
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
        stopGeneratingMessage(for: .project(project.id))
        project.stopWatching()
        if !project.isDerived { removedProjects.insert(project.key) }
        projects.removeAll { $0.id == project.id }
        FileDetails.shared.forget(root: project.url)
        // Its name in DiffCode goes with it (#127), an icon of its own (#183) and the folder that is all it shows; a
        // window of one folder's repositories leaves what the user gave them alone.
        if isMainWindow {
            forgetDisplayName(of: project)
            if settings.projectFolders.removeValue(forKey: project.key) != nil { settings.save() }
            projectChoices[project.key] = nil
            try? FileManager.default.removeItem(at: project.ownIconFile)
        }
        // The main window's list decides what folders stay open to the sandbox; another window's leaves them.
        if isMainWindow, !project.isRemote { FolderAccess.shared.release(project.url.path, keepingFor: projects.map(\.url.path)) }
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
        return ProjectTree.rows(paths: projects.map(\.key), owners: owners, collapsed: collapsedProjects, order: projectReadingOrder)
    }

    /// The sidebar's lines: the rows, with the groups of plain folders among them.
    var projectLines: [ProjectTree.Line] {
        ProjectTree.lines(rows: projectRows, paths: projects.map(\.key), groups: groups, collapsed: collapsedProjects)
    }

    /// The projects a search for `query` finds (indices): those whose name has it. A repository inside another one
    /// also goes by its path from there ("services/core"), as its row shows it, and one in a group by its path
    /// from the group's folder, and by the group's name.
    func projectMatches(_ query: String) -> Set<Int> {
        let paths = projects.map(\.key)
        let parents = projectParents
        let groups = self.groups
        return Set(projects.indices.filter { index in
            var names = [projects[index].name]
            // Named in DiffCode (#127): found by its folder's name too.
            if projects[index].displayName != nil { names.append(projects[index].folderName) }
            if projects[index].worktreeOf == nil, let parent = parents[index], paths[index].hasPrefix(paths[parent] + "/") {
                names.append(String(paths[index].dropFirst(paths[parent].count + 1)))
            } else if parents[index] == nil, let folder = groups.key(of: paths[index]) {
                if paths[index].hasPrefix(folder + "/") { names.append(String(paths[index].dropFirst(folder.count + 1))) }
                names.append(groupName(folder))
            }
            return ProjectTree.matches(names, query: query)
        })
    }

    /// The sidebar's rows while searching: the projects `found`, and those above them.
    func projectRows(matching found: Set<Int>, collapsed: Set<String> = []) -> [ProjectTree.Row] {
        let owners = projects.map { project in project.worktreeOf.flatMap { id in projects.firstIndex { $0.id == id } } }
        return ProjectTree.rows(paths: projects.map(\.key), owners: owners, matching: { found.contains($0) }, collapsed: collapsed,
                                order: projectReadingOrder)
    }

    /// The sidebar's lines while searching: the projects `found`, those above them, and their groups; folded as the
    /// search has folded them (#132), the list's own folding aside.
    func projectLines(matching found: Set<Int>, collapsed: Set<String>? = nil) -> [ProjectTree.Line] {
        let collapsed = collapsed ?? searchCollapsed
        return ProjectTree.lines(rows: projectRows(matching: found, collapsed: collapsed), paths: projects.map(\.key),
                                 groups: groups, collapsed: collapsed)
    }

    // MARK: Groups

    /// The projects of a group (its top-level ones, given as `members`) and everything under them.
    func projects(inGroup members: [Int]) -> [Project] {
        let parents = projectParents
        let all = members + members.flatMap { ProjectTree.descendants(of: $0, parents: parents) }
        return all.filter(projects.indices.contains).map { projects[$0] }
    }

    func toggleCollapsed(group folder: String) {
        // During a search, only for the search (#132).
        if isSearchingProjects {
            if searchCollapsed.remove(folder) == nil { searchCollapsed.insert(folder) }
            return
        }
        if collapsedProjects.remove(folder) == nil { collapsedProjects.insert(folder) }
        updateDormancy()
        persistProjects()
    }

    /// The group's Refresh: its repositories' changes, and the repositories that appeared in its folder since,
    /// added to it.
    func refreshAndDiscover(group folder: String) {
        let paths = projects.map(\.key)
        for project in groupProjects(folder) { project.refresh() }
        // One of the user's own (#180) has no folder to look in.
        if ProjectTree.isOwnGroup(folder) { return }
        Task { @MainActor in
            // A folder on another computer (#13) is kept by its address.
            let found = await Git.repositories(for: URL(projectKey: folder), depth: self.settings.scanDepth)
            var added = 0
            for root in found {
                let path = root.projectKey
                guard !paths.contains(path), !self.projects.contains(where: { $0.key == path }), !self.removedProjects.contains(path),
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
        stopGeneratingMessage(for: .group(folder))
        if selectedGroup == folder { selectedGroup = nil }
        projectGroups.removeAll { $0 == folder }
        collapsedProjects.remove(folder)
        projectChoices = projectChoices.filter { $0.value != folder }
        updateDormancy()
        persistProjects()
    }

    /// Takes the group and its repositories out of the list, once confirmed. Nothing on disk changes.
    func removeGroup(_ folder: String, members: [Int]) {
        let inside = projects(inGroup: members)
        let name = groupName(folder)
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
        let groups = self.groups
        // At the top level, those on the same side of the divider (#64).
        return ProjectTree.siblingGroups(paths: paths, parents: parents, groups: groups).flatMap { level -> [[Int]] in
            guard let first = level.first, parents[first] == nil, groups.of(paths[first]) == nil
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
        guard isProjectCollapsed(project.key), let index = projects.firstIndex(where: { $0.id == project.id }) else { return 0 }
        return ProjectTree.descendants(of: index, parents: projectParents).reduce(0) { $0 + projects[$1].listedFiles.count }
    }

    func toggleCollapsed(_ project: Project) {
        let path = project.key
        // During a search, only for the search (#132); the selection still never goes out of sight.
        if isSearchingProjects {
            if searchCollapsed.remove(path) == nil {
                searchCollapsed.insert(path)
                if let index = projects.firstIndex(where: { $0.id == project.id }), let current = currentProject,
                   ProjectTree.descendants(of: index, parents: projectParents).contains(where: { projects[$0].id == current.id }) {
                    select(project)
                }
            }
            return
        }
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

    /// Looks at the repository's work trees again when what git keeps of them has changed (or `force`), and lists them
    /// under it: new ones appear, removed ones go. Nothing is created, removed or switched in git.
    func syncWorktrees(of main: Project, force: Bool = false) {
        guard !main.needsAccess, main.worktreeOf == nil, let gitDirectory = main.gitDirectory else { return }
        let seen = main.worktreesStamp
        let stamp: WorktreesStamp
        if main.isRemote {
            // On another computer (#166) the look at its status found them, their folders too.
            guard let found = main.status.worktrees else { return }
            stamp = .listed(found)
        } else {
            // Work trees whose folder was deleted without telling git: the folder is the truth.
            for worktree in projects where worktree.isDerived && worktree.worktreeOf == main.id
                && !FileManager.default.fileExists(atPath: worktree.url.path) {
                remove(worktree)
            }
            let folder = gitDirectory.appendingPathComponent("worktrees")
            stamp = .folder((try? FileManager.default.attributesOfItem(atPath: folder.path))?[.modificationDate] as? Date)
        }
        if !force, seen == stamp { return }
        main.worktreesStamp = stamp
        // Never had any, and has none: nothing to ask git. A linked one added there on its own (git keeps it in its
        // repository's `worktrees`) is asked for once: that repository may be listed.
        let linked = main.isRemote && seen == nil && gitDirectory.deletingLastPathComponent().lastPathComponent == "worktrees"
        if stamp.isNone, !linked, !projects.contains(where: { $0.worktreeOf == main.id }) { return }
        Task { @MainActor in
            let list = await Git.worktrees(in: main.url)
            guard self.projects.contains(where: { $0.id == main.id }) else { return }
            guard let first = list.first else {
                // The connection dropped: asked again after the next look.
                if main.isRemote { main.worktreesStamp = nil }
                return
            }
            func url(_ entry: Git.Worktree) -> URL { main.url.sibling(atPath: entry.path) }
            // Only the main work tree lists the others: opened alone, a linked one stays alone, or goes under its
            // repository when that is listed.
            guard Git.sameFolder(url(first), main.url) else {
                if main.isRemote, let owner = self.projects.first(where: { $0.worktreeOf == nil && Git.sameFolder($0.url, url(first)) }) {
                    main.worktreeOf = owner.id
                }
                return
            }
            let wanted = list.dropFirst()
                .filter { !$0.isBare && !$0.isPrunable && (main.isRemote || FileManager.default.fileExists(atPath: $0.path)) }.map(url)
            let wantedKeys = Set(wanted.map(Git.folderKey))
            for worktree in self.projects where worktree.worktreeOf == main.id && !wantedKeys.contains(Git.folderKey(worktree.url)) {
                worktree.worktreeOf = nil
                if worktree.isDerived { self.remove(worktree) }
            }
            let listed = Dictionary(self.projects.map { (Git.folderKey($0.url), $0) }, uniquingKeysWith: { first, _ in first })
            for folder in wanted {
                if let existing = listed[Git.folderKey(folder)] {
                    // One the user added: shown under its repository, and still theirs.
                    if existing.id != main.id { existing.worktreeOf = main.id }
                    continue
                }
                guard main.isRemote || FolderAccess.shared.covers(folder.path) else { continue }
                let worktree = Project(url: folder)
                worktree.worktreeOf = main.id
                worktree.isDerived = true
                self.install(worktree)
                // Its status once, so that a folded repository counts its changes; then asleep unless in sight.
                worktree.refresh()
                if let awaited = self.awaitedSelection, Git.sameFolder(URL(projectKey: awaited), folder) {
                    self.awaitedSelection = nil
                    self.select(worktree)
                }
            }
            self.updateDormancy()
        }
    }

    /// Opens a file in its repository's project, picked in the tree as a click there would. False when its repository is not in
    /// the list after all (access refused).
    private func open(_ url: URL, in root: URL) -> Bool {
        let rootPath = root.resolvingSymlinksInPath().path
        let filePath = url.resolvingSymlinksInPath().path
        guard filePath.hasPrefix(rootPath + "/"),
              let project = projects.first(where: { $0.key == root.standardizedFileURL.path }) else { return false }
        let path = String(filePath.dropFirst(rootPath.count + 1))
        select(project)
        _ = project.revealInTree(path, flash: false)
        browse(path, in: project, line: nil)
        focusViewer()
        return true
    }

    /// Selects the worktree at `path` once git lists it (one just made, #104).
    func awaitWorktree(_ path: String) {
        awaitedSelection = path
    }

    func select(_ project: Project) {
        // Picked while the work tree selected last time was still to be listed (#166): this one stays.
        let awaited = awaitedSelection
        awaitedSelection = nil
        // Chosen from elsewhere (Quick Open, a new repository found): it must be in sight.
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            let ancestors = ProjectTree.ancestors(of: index, parents: projectParents)
            var folded = ancestors.map { projects[$0].key }
            let top = ancestors.last ?? index
            let group = groups.key(of: projects[top].key)
            if let group { folded.append(group) }
            if !collapsedProjects.isDisjoint(with: folded) { collapsedProjects.subtract(folded) }
            // Below a folded divider (#64): it unfolds.
            let key = group ?? projects[top].key
            if setAsideFolded, setAsideProjects.contains(key) {
                setAsideFolded = false
                persistProjects()
            }
            // In the column of pictures too, unless it is only the one selected last time coming back.
            if awaited != project.key { unfoldRail(for: key) }
        }
        selectedGroup = nil
        projectPicks.clear()
        if selectedProjectID != project.id {
            selectedProjectID = project.id
            persistProjects()
        }
        updateDormancy()
        project.refresh()
        Project.checkForCodex([project])
        syncViewer()
    }

    func selectProject(offset: Int) {
        guard !projects.isEmpty else { return }
        let listed = projectsAsListed
        let index = listed.firstIndex { $0.id == selectedProjectID } ?? 0
        select(listed[(index + offset + listed.count) % listed.count])
    }

    func refreshCurrent() {
        if folders != nil { return compareFolders() }
        if codexTurns != nil { return lookForCodexTurns() }
        if singleFile != nil { return readSingleFileAgain() }
        if let folder = groupInView {
            refreshGroup(folder)
            return
        }
        guard let project = currentProject else { return }
        // Asked for now: a computer that could not be reached is tried again (#13).
        if let target = project.url.sshTarget { SSH.retry(target) }
        project.invalidateFiles()
        project.graphStale = true
        project.refresh()
        if project.tab == .log { project.loadLog(reset: true) }
        viewer.reload()
    }

    private func projectDidRefresh(_ project: Project) {
        syncWorktrees(of: project)
        if project.isRemote { pollRepositories() }
        guard project.id == selectedProjectID else { return }
        if treeShows { project.loadTree() }
        if project.graphStale {
            project.graphStale = false
            if graphIsOpen, gitGraph.projectID == project.id { gitGraph.refreshIfMoved() }
        }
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
        viewer.setMerging(project.status.operation != nil)
        // Closed with the header's × (#87): nothing until a file is picked again, not even the list's first one.
        if project.viewerClosed {
            viewer.clear()
            return
        }
        // A tab chosen on its own (#120): a file kept open, or the preview tab clicked. The lists' picks wait.
        if !project.followsList {
            showActiveTab(project)
            return
        }
        // A file as a commit had it, from the Annotate column (#119): it stays until something else is picked.
        if let request = project.revisionView {
            if keptTabTakes(request, in: project) { return }
            if request != viewer.request { viewer.open(request) }
            notePreview(in: project)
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
                if keptTabTakes(request, in: project) { return }
                markInChanges(path, in: project)
                if request == viewer.request {
                    viewer.reloadIfStale(base: project.status.headOID)
                } else {
                    viewer.open(request, preserveScroll: viewer.request?.path == path && viewer.request?.root == project.url)
                }
                notePreview(in: project)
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
                if let change = project.listed.first(where: { ChangeRow.fileID($0) == id }) {
                    show(change, in: project)
                    return
                }
                // Staged whole, or unstaged (#35): the file's other half takes the highlight.
                let path = ChangeRow.path(ofFileID: id)
                if project.isStaging, let other = project.listed.first(where: { $0.path == path }) {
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
            if let first = project.changesInOrder(flat: settings.flatList).first {
                project.selectedChangeID = ChangeRow.fileID(first)
                show(first, in: project)
            } else {
                project.selectedChangeID = nil
                if project.hasLoaded || viewer.request?.root != project.url { clearFollowed(project) }
            }
        case .log:
            if project.commits.isEmpty, !project.isLoadingLog { project.loadLog(reset: true) }
            guard let commit = project.selectedCommit, let id = project.selectedCommitFileID,
                  let change = project.commitFiles.first(where: { ChangeRow.fileID($0) == id }) else {
                // Keep showing the previous commit's diff while the next one loads.
                var showingCommit = false
                if let current = viewer.request, current.root == project.url, case .commit = current.source { showingCommit = true }
                if !showingCommit || project.selectedCommit == nil { clearFollowed(project) }
                return
            }
            let request = project.request(for: change, in: commit, ignoreWhitespace: settings.ignoreWhitespace)
            if keptTabTakes(request, in: project) { return }
            viewer.open(request)
            notePreview(in: project)
        }
    }

    private func show(_ change: FileChange, in project: Project) {
        let request = project.request(for: change, ignoreWhitespace: settings.ignoreWhitespace)
        if keptTabTakes(request, in: project) { return }
        defer { notePreview(in: project) }
        if request == viewer.request {
            viewer.reloadIfStale(base: project.status.headOID)
        } else {
            // Same file, different status (e.g. untracked → added): keep the reader's place.
            let sameFile = viewer.request?.path == request.path && viewer.request?.root == request.root
            viewer.open(request, preserveScroll: sameFile)
        }
    }

    func changeSelectionChanged(_ project: Project) {
        guard project.id == selectedProjectID, project.tab == .changes, project.followsList,
              let id = project.selectedChangeID,
              let change = project.listed.first(where: { ChangeRow.fileID($0) == id }) else { return }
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
        guard project.id == selectedProjectID, project.tab == .log, project.followsList else { return }
        syncViewer()
        if project.browsedPath == nil, let path = viewer.request?.path { follow(path, in: project) }
    }

    /// The user picked a commit or one of its files: the viewer goes back to following the Log.
    func pickedInLog(_ project: Project, commitChanged: Bool) {
        // (Ends a file at a commit opened from the Annotate column too, and a tab chosen on its own, #120.)
        guard project.browsedPath != nil || project.revisionView != nil || !project.followsList else { return }
        project.browsedPath = nil
        // A click on the row that is already selected changes nothing, so nothing else would bring its diff back.
        if commitChanged { commitSelectionChanged(project) } else { commitFileSelectionChanged(project) }
    }

    /// A row of the Changes list was picked, the one already selected too: a file at a commit opened from the Annotate
    /// column (#119) makes way for what the list has picked.
    func pickedInChanges(_ project: Project) {
        guard project.revisionView != nil || !project.followsList else { return }
        project.revisionView = nil
        // A tab chosen on its own makes way for the pick (#120), even the row already highlighted for it.
        let id = project.comparison != nil ? project.compareSelectedID : project.selectedChangeID
        if let id, id.hasPrefix("f:"), project.browsedPath != ChangeRow.path(ofFileID: id) { project.browsedPath = nil }
        project.followsList = true
        syncViewer()
    }

    /// Keeps the Changes list's highlight on the file the viewer shows, or on nothing when that file has no changes.
    func markInChanges(_ path: String, in project: Project) {
        guard project.tab == .changes else { return }
        if project.comparison != nil {
            if let change = project.compareChanges.first(where: { $0.path == path }) {
                project.unfold(change, in: \.compareCollapsed, apart: project.comparedApart)
                let id = ChangeRow.fileID(path)
                if project.compareSelectedID != id { project.compareSelectedID = id }
            } else if project.compareSelectedID != nil {
                project.compareSelectedID = nil
            }
            return
        }
        // In the staging-area mode (#35), the row of the half the viewer shows.
        let staged = viewer.request?.isStaged ?? false
        if let change = project.listed.first(where: { $0.path == path && ($0.stage == .staged) == staged })
            ?? project.listed.first(where: { $0.path == path }) {
            project.unfold(change, in: \.collapsed, apart: project.changesApart)
            let id = ChangeRow.fileID(change)
            if project.selectedChangeID != id { project.selectedChangeID = id }
        } else if project.selectedChangeID != nil {
            project.selectedChangeID = nil
        }
    }

    /// "Always Select Opened File": the tree follows whatever the viewer shows.
    func follow(_ path: String, in project: Project) {
        guard settings.followFile, treeShows, project.treeSelectedID != TreeRow.fileID(path) else { return }
        project.revealInTree(path, flash: false)
    }

    // MARK: File tree

    /// How `path` is shown from the working tree: a diff while it has local changes, otherwise the file itself.
    /// While the Changes tab compares with another commit, the diff is against that commit.
    func worktreeRequest(for path: String, in project: Project) -> DiffRequest {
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

    /// Shows each file's size, last change and last commit in the file tree, or hides them again.
    func toggleFileDetails() {
        settings.treeFileDetails.toggle()
        settings.save()
        if !settings.treeFileDetails { FileDetails.shared.forget() }
        detailsArrived += 1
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
        locate(path, in: project)
    }

    func setTab(_ tab: ProjectTab) {
        guard let project = currentProject else { return }
        if !listVisible { listVisible = true }
        // A group's list has no Log: the repository on screen's own is shown.
        if groupInView != nil, tab == .log { selectedGroup = nil }
        // The viewer follows the list from one tab to another, from the file tree's too (#167).
        if project.tab != tab || showsFilesTab(project) {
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
        let listed = project.comparison != nil ? project.compareChanges : project.listed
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
            return neighbour(in: project.comparedInOrder(flat: settings.flatList), of: project.compareSelectedID, delta: delta).map { .compare($0) }
        case .changes:
            return neighbour(in: project.changesInOrder(flat: settings.flatList), of: project.selectedChangeID, delta: delta).map { .changes($0) }
        case .log:
            return neighbour(in: project.commitFilesInOrder(flat: settings.flatList), of: project.selectedCommitFileID, delta: delta).map { .log($0) }
        }
    }

    /// The path of the file Next (1) or Previous (-1) File would show, for a hint before moving; nil at either end.
    func peekFile(_ delta: Int) -> String? {
        if let codexTurns { return codexTurns.step(delta).map { $0.title.isEmpty ? codexTurns.path : $0.title } }
        return folders != nil ? folderStepTarget(delta)?.path : fileStepTarget(delta)?.path
    }

    /// Moves to the next/previous file in the active list. Returns false at either end.
    @discardableResult
    func stepFile(_ delta: Int) -> Bool {
        if folders != nil { return stepFolderFile(delta) }
        if codexTurns != nil { return stepCodexTurn(delta) }
        guard let project = currentProject, let target = fileStepTarget(delta) else { return false }
        project.followsList = true
        switch target {
        case .group(let owner, let change):
            showInGroup(change, of: owner)
        case .tree(let row):
            project.treeSelectedID = row.id
            treeSelectionChanged(project)
        case .compare(let change):
            project.unfold(change, in: \.compareCollapsed, apart: project.comparedApart)
            project.compareSelectedID = ChangeRow.fileID(change)
            compareSelectionChanged(project)
        case .changes(let change):
            project.unfold(change, in: \.collapsed, apart: project.changesApart)
            project.selectedChangeID = ChangeRow.fileID(change)
            changeSelectionChanged(project)
        case .log(let change):
            project.unfold(change, in: \.commitCollapsed, apart: project.commitApart)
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
        viewer.setMerging(project.status.operation != nil)
        viewer.setBaseStamp(project.status.headOID)
        let request = worktreeRequest(for: path, in: project)
        if keptTabTakes(request, in: project, line: line) { return }
        markInChanges(path, in: project)
        let sameFile = viewer.request?.path == path && viewer.request?.root == project.url
        viewer.open(request, line: line, preserveScroll: sameFile && line == nil)
        notePreview(in: project)
    }

    /// The × in the viewer's header (#87): closes the file on screen, whether it was opened from the tree, a search or a
    /// list. The viewer shows nothing until a file is picked again; the lists keep everything else as it was.
    func closeViewerFile() {
        // In a window of its own, it goes with that.
        if singleFile != nil {
            window?.performClose(nil)
            return
        }
        guard let project = currentProject, viewer.request != nil, viewer.saveEdits() else { return }
        // With nothing left to read, the keyboard goes back to the list, for the next file to be picked.
        let hadFocus = viewerHasFocus
        defer { if hadFocus, viewer.request == nil, shownRegions.contains(.list) { focusList() } }
        // Its tab (#120): with others open, the one next to it shows.
        if let id = project.activeTabID {
            closeTab(id, in: project)
            return
        }
        viewerClosed(project)
        viewer.clear()
    }

    /// ⌘W: closes what is in front, one thing at a time: a popup, the terminal that has the keyboard, the file on screen
    /// or its tab. False when there is none of them, or the window is there for its one file or comparison: then the
    /// window closes.
    func closeFront() -> Bool {
        if popup != nil {
            dismissPopup()
            return true
        }
        if terminals.closeFocused() { return true }
        guard !hasNoProjects, currentProject != nil, viewer.request != nil, shownRegions.contains(.viewer),
              !terminals.isMaximized else { return false }
        closeViewerFile()
        return true
    }

    /// What closing the viewer lets go of: what had the file on screen picked, so that picking it again opens it.
    func viewerClosed(_ project: Project) {
        if let path = project.browsedPath, project.treeSelectedID == TreeRow.fileID(path) { project.treeSelectedID = nil }
        project.browsedPath = nil
        switch project.tab {
        case .changes:
            if project.comparison != nil {
                project.compareSelectedID = nil
            } else {
                project.selectedChangeID = nil
                project.selectedChangeIDs = []
            }
        case .log:
            project.selectedCommitFileID = nil
        }
        project.viewerClosed = true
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

    /// The cursor's shape in terminals (#121), those open included.
    func setTerminalCursor(_ cursor: TerminalCursor) {
        guard cursor != settings.terminalCursor else { return }
        settings.terminalCursor = cursor
        settings.save()
        terminals.applyCursor(cursor)
    }

    private func rememberParts() {
        guard !applyingLayout else { return }
        layoutVisibilityChanged()
    }

    func toggleSidebar() {
        if sidebarVisible, !canHide(.sidebar) { return NSSound.beep() }
        // Hidden with the keyboard in its file tree, the sidebar hands it on.
        let hadFocus = sidebarVisible && keyboardRegion == .sidebar
        panelsBeforeMaximize = nil
        withAnimation(.snappy(duration: 0.2)) { sidebarVisible.toggle() }
        if hadFocus { focusAfterHiding() }
    }

    /// The list's switch: shows or hides the list, on whichever tab it is.
    func toggleList() {
        guard currentProject != nil else { return }
        if listVisible, !canHide(.list) { return NSSound.beep() }
        let hadFocus = listVisible && keyboardRegion == .list
        panelsBeforeMaximize = nil
        withAnimation(.snappy(duration: 0.2)) { listVisible.toggle() }
        if hadFocus { focusAfterHiding() }
    }

    /// The custom list that has the keyboard, by the name it was given ("tree", "list", …).
    var focusedListName: String? {
        (window?.firstResponder as? KeyCatcher.CatcherView)?.identifier?.rawValue
    }

    /// ⌘0 / ⌘9: show that tool window, or hide the list if it is already showing it.
    func toggleTab(_ tab: ProjectTab) {
        guard let project = currentProject else { return }
        if listVisible, project.tab == tab, !showsFilesTab(project) {
            // As in the IDE: the first press brings the keyboard to the tool window, the next one hides it. Over a commit's
            // message alone, the docked graph has the keyboard (#179).
            if keyboardRegion == .list || listIsMessage && keyboardRegion == .graph, canHide(.list) {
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

    /// ⌘1, the IDE's Project tool window: the file tree. Pressed again with the tree focused, it hides the sidebar, or with
    /// the tree as a tab (#167) the list.
    func toggleFileTree() {
        guard currentProject != nil else {
            toggleSidebar()
            return
        }
        if treeShows, focusedListName == KeyboardListName.tree, canHide(settings.treeInList ? .list : .sidebar) {
            withAnimation(.snappy(duration: 0.2)) {
                if settings.treeInList { listVisible = false } else { sidebarVisible = false }
            }
            focusAfterHiding()
        } else {
            focusTree()
        }
    }

    func focusTree() {
        showTree()
        currentProject?.loadTree()
        treeFocusToken += 1
        KeyCatcher.pending = (treeFocusToken, CACurrentMediaTime())
    }

    func focusList() {
        if !listVisible { withAnimation(.snappy(duration: 0.2)) { listVisible = true } }
        // The file tree is what the list shows (#167).
        if currentProject.map(showsFilesTab) == true { return focusTree() }
        if listIsMessage { return gitGraph.focusGraph() }
        // The docked graph lists the commits (#179): the Log has the files of the one picked.
        if let project = currentProject, project.tab == .log, graphListsLog(project) {
            logFilesFocusToken += 1
            KeyCatcher.pending = (logFilesFocusToken, CACurrentMediaTime())
            return
        }
        listFocusToken += 1
        KeyCatcher.pending = (listFocusToken, CACurrentMediaTime())
    }

    /// From a commit's files up to the commits: the Log's, or the docked graph's that stand in for them (#179).
    func focusCommits() {
        if let project = currentProject, graphListsLog(project) { focusDockedGraph() } else { focusList() }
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
        // A question over the Git graph leaves it open beneath (#84); anything else takes its place.
        if popup == .gitGraph || graphUnderDialog, kind != .gitGraph, kind != .dialog, !graphDocked { gitGraph.release() }
        if kind == .dialog {
            if popup == .gitGraph { graphUnderDialog = true }
        } else {
            graphUnderDialog = false
        }
        popup = kind
    }

    func dismissPopup(restoreFocus: Bool = true) {
        guard popup != nil else { return }
        let unanswered = popup == .dialog ? dialog : nil
        let backToGraph = popup == .dialog && graphUnderDialog
        graphUnderDialog = false
        if popup == .gitGraph, !graphDocked { gitGraph.release() }
        dialog = nil
        popup = backToGraph ? .gitGraph : nil
        if backToGraph {
            // The graph the question was asked over is back, with the keyboard.
            gitGraph.focusGraph()
        } else if restoreFocus {
            if let responder = responderBeforePopup as? NSView, responder.window != nil {
                window?.makeFirstResponder(responder)
            } else {
                focusAfterHiding()
            }
        }
        unanswered?.onCancel()
    }

    func showQuickOpen(_ scope: QuickOpenModel.Scope) {
        // A window without projects has commands to find, and no files.
        if hasNoProjects, scope != .actions { return }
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
        let selected = viewer.container?.activeCanvas.selectedText()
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

    /// The path of the file on screen from the root of the disk.
    func copyWholePath() {
        guard let request = viewer.request else { return }
        copyPaths([request.path], in: request.root)
    }

    /// The path of the file on screen in its repository, with the line at the caret if asked.
    func copyPath(withLine: Bool = false) {
        guard let request = viewer.request else { return }
        var text = request.path
        if withLine, let line = viewer.container?.activeCanvas.currentFileLine() { text += ":\(line)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showToast(L("Copied \(text)", "已复制 \(text)"))
    }

    /// "Copy This Change" (#115): change `index` of the diff on screen, as `git diff -U0` writes it (the file, the
    /// lines on each side, `-` and `+` before the old and the new), to paste into a chat with an AI or a review.
    @discardableResult
    func copyChange(_ index: Int, to pasteboard: NSPasteboard = .general) -> Bool {
        guard let text = viewer.changeText(index), let request = viewer.request else { return false }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let name = (request.path as NSString).lastPathComponent
        showToast(L("Copied a change in \(name)", "已复制 \(name) 里的一处变更"))
        return true
    }

    /// The command: the change the caret is in (a click there puts it there), else the highlighted one (where
    /// F7 went, as Rollback Current Change takes it; the first change when a file opens).
    func copyCurrentChange() {
        guard let index = viewer.container?.canvas.caretHunk() ?? viewer.focusedHunk, copyChange(index) else {
            showToast(L("No change is highlighted in the diff", "diff 里没有选中的变更"))
            return
        }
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
        if let lines = viewer.container?.activeCanvas.selectedLineRange() {
            text += lines.count > 1 ? ":\(lines.lowerBound)-\(lines.upperBound)" : ":\(lines.lowerBound)"
        }
        terminals.type(text + " ", in: project)
    }

    func viewerContextMenu() -> NSMenu? {
        if comparesTexts { return textContextMenu() }
        if folders != nil { return folderViewerMenu() }
        if codexTurns != nil { return codexViewerMenu() }
        guard viewer.request != nil else { return nil }
        // The Annotate column has a menu of its own (#119).
        if let canvas = viewer.container?.canvas, canvas.contextInAnnotations, canvas.annotations != nil {
            return annotationMenu(line: canvas.contextAnnotationLine, in: canvas.annotations)
        }
        let menu = NSMenu()
        // The incoming version of a file in three panes (#178) is a canvas of its own, and not one to type in.
        let asked = viewer.container?.menuCanvas ?? viewer.container?.canvas
        if let canvas = asked, canvas.editSelection != nil {
            menu.addItem(ClosureMenuItem(L("Cut", "剪切")) { [weak canvas] in canvas?.cut(nil) })
            menu.addItem(ClosureMenuItem(L("Copy", "复制")) { [weak canvas] in canvas?.copy(nil) })
            if NSPasteboard.general.availableType(from: [.string]) != nil {
                menu.addItem(ClosureMenuItem(L("Paste", "粘贴")) { [weak canvas] in canvas?.paste(nil) })
            }
            menu.addItem(.separator())
        } else if asked?.selectedText() != nil {
            menu.addItem(ClosureMenuItem(L("Copy", "复制")) { [weak asked] in asked?.copy(nil) })
            menu.addItem(.separator())
        }
        // The change under the pointer, as `git diff` writes it (#115): from any comparison, a commit's as well.
        let copiable = viewer.container?.canvas.contextHunk.flatMap { viewer.changeText($0) != nil ? $0 : nil }
        if let copiable {
            menu.addItem(ClosureMenuItem(L("Copy This Change", "复制这一处变更")) { [weak self] in self?.copyChange(copiable) })
        }
        if let project = currentProject, let change = viewerChange(in: project) {
            var added = copiable != nil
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
        } else if copiable != nil {
            menu.addItem(.separator())
        }
        if addLineMarkItems(to: menu, line: asked?.contextMarkLine) { menu.addItem(.separator()) }
        if let project = currentProject { addHistoryItems(to: menu, project: project, on: asked) }
        if AppEnvironment.canOpenEditors, let request = viewer.request {
            let place = asked?.contextEditorLocation ?? viewer.container?.canvas.editorLocation() ?? (line: 1, column: 1)
            addOpenInEditorItems(to: menu, root: request.root, path: request.path) { place }
        }
        if canShowInProject { menu.addItem(ClosureMenuItem(Self.showInProjectTitle) { [weak self] in self?.showInProject() }) }
        if !hasNoProjects {
            menu.addItem(ClosureMenuItem(L("Select in File Tree", "在文件树中定位")) { [weak self] in self?.locateInTree() })
            if AppEnvironment.hasTerminal {
                menu.addItem(ClosureMenuItem(L("Insert Path into Terminal", "把路径插入终端")) { [weak self] in self?.insertReferenceInTerminal() })
            }
        }
        menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) { [weak self] in self?.revealInFinder() })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("Copy Path", "复制路径")) { [weak self] in self?.copyWholePath() })
        if !hasNoProjects || canShowInProject {
            menu.addItem(ClosureMenuItem(L("Copy Relative Path", "复制相对路径")) { [weak self] in self?.copyPath() })
        }
        menu.addItem(ClosureMenuItem(L("Copy Path with Line Number", "复制路径和行号")) { [weak self] in self?.copyPath(withLine: true) })
        return menu
    }
}
