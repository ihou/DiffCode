import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// The main window, with the user's project list.
    private var window: NSWindow!
    private let mainStore = AppStore()
    /// The windows of one folder's repositories (#27), of one file, and those comparing two texts (#135), oldest first.
    private var folderWindows: [(window: NSWindow, store: AppStore)] = []
    /// Folders being looked at for a window of their own, so that asking twice opens one.
    private var opening: Set<String> = []
    /// Windows of one folder whose closing was agreed to, although it ends what runs in their terminals.
    private var closeAgreed: Set<ObjectIdentifier> = []
    private var monitor: Any?
    private var shiftDownAt: TimeInterval?
    private var lastShiftTap: TimeInterval?
    /// What was given to DiffCode before launch finished, what was given at once together; folders asked for windows of their own,
    /// and the main window asked for, by then.
    private var pendingItems: [GivenItems] = []
    private var pendingFolders: [URL] = []
    private var pendingComparisons: [[URL]] = []
    private var pendingTerminals: [TerminalRequest] = []
    private var pendingMain = false
    private var launched = false
    /// Set once quitting was agreed to (or, in an unattended test run, is not to be asked about).
    var quitConfirmed = false
    /// Restart (Settings, after a language change): once the quit goes through, DiffCode opens again.
    var relaunchAfterQuit = false
    /// Quitting waited once for the writes to other computers still on their way (#13).
    private var waitedForRemoteWrites = false
    /// That wait, while it lasts: the quit carries on when it ends.
    private var remoteWritesWait: Task<Void, Never>?

    /// The store of the window in front: the key window's (or that of the window its sheet or panel belongs to), else
    /// the main window's. Menus and shortcuts act on it.
    private var store: AppStore { store(for: NSApp.keyWindow) ?? store(for: NSApp.mainWindow) ?? mainStore }

    private func store(for window: NSWindow?) -> AppStore? {
        var current = window
        while let candidate = current {
            if candidate === self.window { return mainStore }
            if let entry = folderWindows.first(where: { $0.window === candidate }) { return entry.store }
            current = candidate.sheetParent ?? candidate.parent
        }
        return nil
    }

    /// Every window's store, the one in front first.
    private var stores: [AppStore] {
        let front = store
        return [front] + ([mainStore] + folderWindows.map(\.store)).filter { $0 !== front }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // After a sleep the connections to other computers (#13) may be dead without ssh knowing yet: start afresh.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            SSH.dropAllConnections()
        }
        mainStore.settings.applyAppearance()
        buildMenu()
        NotificationCenter.default.addObserver(self, selector: #selector(schemeChanged), name: .difSchemeChanged, object: nil)
        // The user's own shortcuts (#74) go on the menu bar's items as they change.
        NotificationCenter.default.addObserver(forName: .difShortcutsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.buildMenu() }
        }
        window = makeWindow(for: mainStore)
        window.center()
        window.setFrameAutosaveName("DifMainWindow")
        mainStore.bootstrap()
        mainStore.terminals.attach(to: window)
        installEventMonitor()
        CommandNotifier.shared.onClick = { [weak self] session, project in self?.showTerminal(session, project: project) }
        if mainStore.settings.notifyCommandEnd { CommandNotifier.shared.start() }
        AppEnvironment.updater?.start()
        // Finder's Services menu: Open in DiffCode (#27). A version launched for the first time has the system read the
        // services again, so the menu has it without logging out.
        NSApp.servicesProvider = self
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if let build, Bundle.main.bundleURL.pathExtension == "app", UserDefaults.standard.string(forKey: "servicesBuild") != build {
            NSUpdateDynamicServices()
            UserDefaults.standard.set(build, forKey: "servicesBuild")
        }
        launched = true

        // `dif <path>` from a terminal: every non-flag argument is a repository to open, or a file.
        var named: [URL] = []
        var skipNext = false
        for argument in CommandLine.arguments.dropFirst() {
            if skipNext { skipNext = false; continue }
            if argument.hasPrefix("-") { skipNext = argument.hasPrefix("-NS") || argument.hasPrefix("-Apple"); continue }
            named.append(URL(fileURLWithPath: argument))
        }
        let given = (pendingItems + [GivenItems(named)]).filter { !$0.isEmpty }
        // Started only to open files, or folders in windows of their own, or to compare (`diffcode` in a terminal), or for a
        // terminal in the background (#226): the main window stays out of sight until asked for. A launch AppKit calls no plain
        // one (Finder's Services menu starting DiffCode) gives what it was started for a moment to arrive.
        let plain = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        let nothingAsked = pendingFolders.isEmpty && pendingComparisons.isEmpty && pendingTerminals.isEmpty && given.isEmpty
        if pendingMain || (nothingAsked && plain) {
            showMainWindow()
        } else if nothingAsked {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if self.folderWindows.isEmpty, self.opening.isEmpty { self.showMainWindow() }
            }
        }
        given.forEach { open($0) }
        pendingFolders.forEach { openFolderWindow($0) }
        pendingComparisons.forEach { compare($0) }
        pendingTerminals.forEach { openTerminal($0) }
        #if DEBUG || DIF_HOOKS
        DebugHooks.run(store: mainStore, window: window)
        #endif
    }

    /// Files and folders dropped on the Dock icon or opened with DiffCode in Finder. A `diffcode://` link (the `diffcode`
    /// command) opens a folder in a window of its own, or the main window, or compares.
    func application(_ application: NSApplication, open urls: [URL]) {
        var files: [URL] = []
        for url in urls {
            switch OpenRequest(url) {
            case .main?:
                if launched { showMainWindow() } else { pendingMain = true }
            case .folder(let folder)?:
                if launched { openFolderWindow(folder) } else { pendingFolders.append(folder) }
            case .compare(let pair)?:
                if launched { compare(pair) } else { pendingComparisons.append(pair) }
            case .terminal(let request)?:
                if launched { openTerminal(request) } else { pendingTerminals.append(request) }
            case nil:
                if url.isFileURL { files.append(url) }
            }
        }
        guard !files.isEmpty else { return }
        if launched { open(GivenItems(files)) } else { pendingItems.append(GivenItems(files)) }
    }

    /// Opens what DiffCode was given. Folders join the list of the window they were dropped on, else the main window's.
    func open(_ items: GivenItems, givenTo store: AppStore? = nil) {
        if !items.folders.isEmpty {
            let list = store.map { $0.hasNoProjects ? mainStore : $0 } ?? mainStore
            if list !== store { showMainWindow() }
            list.addProjects(items.folders)
        }
        if !items.compared.isEmpty { compare(items.compared) }
        let opened = items.files.prefix(SingleFile.mostAtOnce).map(openFileWindow)
        if items.files.count > opened.count {
            opened.last?.showToast(L("Only the first \(opened.count) files were opened", "一次最多打开 \(opened.count) 个文件"))
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    /// Brings the main window forward: Window ▸ Main Window, `diffcode` in the home folder, the Dock icon while no
    /// window is up.
    func showMainWindow() {
        #if DEBUG || DIF_HOOKS
        if DebugHooks.staysBehind { return window.orderBack(nil) }
        #endif
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// `diffcode terminal` (#226): a new tab in the main window's terminals, in the folder asked for, running what it was
    /// given. It goes to the project the folder is in, which comes on screen with it, or is a tab of no project. In the
    /// background the window stays where it is, and all in it but the list of tabs.
    func openTerminal(_ request: TerminalRequest) {
        let store = mainStore
        if !request.inBackground { showMainWindow() }
        guard AppEnvironment.hasTerminal else { return }
        guard store.settings.terminalFromCommandLine else {
            // The command says so itself; a program that made the request without it is told nothing.
            return store.showToast(L("A program asked for a terminal, which Settings › Tools does not allow", "有程序要新开终端标签，但「设置 → 工具」里没有允许"))
        }
        let projects = store.projects.filter { !$0.needsAccess && !$0.isRemote }
        let groups = store.projectGroups.map { folder in
            (folder: URL(fileURLWithPath: folder), members: store.groupProjects(folder).filter { !$0.needsAccess && !$0.isRemote }.map(\.id))
        }
        let project = TerminalRequest.owner(of: request.directory, among: projects.map { ($0.id, $0.url) },
                                            groups: groups.filter { !$0.members.isEmpty }, current: store.currentProject?.id)
            .flatMap(store.project)
        guard project != nil || store.currentProject != nil else {
            // With no project there is only the start page, and no place for terminals.
            return store.showToast(L("Add a project first: terminals open beside it", "请先添加一个项目，终端才有地方打开"))
        }
        if !request.inBackground, let project, project.id != store.selectedProjectID { store.select(project) }
        let line = ScriptCommand.localLine(words: request.words, shell: Shell.launch(store.settings.terminalShell), closes: request.closesTab)
        // What is being answered, in a dialog or a popup, keeps the keyboard.
        store.terminals.open(TerminalStart(line: line, banner: request.banner, name: request.title, script: nil), in: project,
                             directory: request.directory, background: request.inBackground, takeFocus: store.popup == nil)
    }

    /// The notification of a finished command was clicked (#134): its window comes forward, with its terminal.
    private func showTerminal(_ session: UUID, project: UUID?) {
        NSApp.activate(ignoringOtherApps: true)
        let owner = stores.first { $0.terminals.session(session) != nil } ?? stores.first { store in project.map { store.project($0) != nil } == true }
        guard let owner else { return showMainWindow() }
        bringForward(owner)
        _ = owner.terminals.reveal(session: session, project: project)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// Quitting takes every terminal down with it, so ask before killing an agent or a build mid-run.
    ///
    /// The quit is called off and asked about in the window; agreeing quits again. Not `.terminateLater`: that
    /// waits for the answer in a nested event loop, and when the quit came from code already running on the
    /// main queue, nothing queued behind it (the question's own focus and updates among them) could run.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A restart that has to ask first goes ahead only on a yes: a no calls it off along with the quit.
        let restarting = relaunchAfterQuit
        guard !quitConfirmed else { return .terminateNow }
        // Asked again while the writes to other computers are being waited for: the wait asks when it ends.
        guard remoteWritesWait == nil else { return .terminateCancel }
        // Files are not left half copied.
        if let store = stores.first(where: \.isOverwriting) {
            store.waitForOverwriting(L("\(appName) quits once the files are copied", "文件复制完就退出 \(appName)")) { [weak self] goesOn in
                if goesOn { NSApp.terminate(nil) } else { self?.relaunchAfterQuit = false }
            }
            return .terminateCancel
        }
        // Typing not yet written goes to the file; if it cannot (or could not, in a file left since), ask rather than
        // lose it. Every window's; the question goes to the first window that has some.
        var unsaved: [DialogRequest.Item] = []
        var asking: AppStore?
        for store in stores {
            let items = unsavedTexts(in: store)
            if !items.isEmpty { asking = asking ?? store }
            unsaved += items
        }
        // Writes to other computers (#13) still on their way are answered first; one answered no is asked about.
        if !waitedForRemoteWrites, stores.contains(where: { !$0.viewer.remoteWritesOnTheirWay.isEmpty }) {
            waitedForRemoteWrites = true
            stores.forEach { $0.viewer.remoteWritesRefused = [] }
            remoteWritesWait = Task { @MainActor [weak self] in
                guard let self else { return }
                for store in self.stores { _ = await store.viewer.waitForRemoteWrites(timeout: 15) }
                self.remoteWritesWait = nil
                NSApp.terminate(nil)
            }
            return .terminateCancel
        }
        if waitedForRemoteWrites {
            waitedForRemoteWrites = false
            for store in stores {
                let names = store.viewer.remoteWritesRefused + store.viewer.remoteWritesOnTheirWay
                for name in names where !unsaved.contains(where: { $0.title == name }) {
                    unsaved.append(DialogRequest.Item(title: name, symbol: "doc.text"))
                    asking = asking ?? store
                }
            }
        }
        if let store = asking {
            relaunchAfterQuit = false
            NSApp.unhide(nil)
            bringForward(store)
            store.ask(DialogRequest(style: .caution, symbol: "exclamationmark.triangle",
                                    title: restarting ? L("Restart \(appName)? Your latest changes could not be saved.", "重启 \(appName)？最近的修改没能保存。")
                                                      : L("Quit \(appName)? Your latest changes could not be saved.", "退出 \(appName)？最近的修改没能保存。"),
                                    message: restarting ? L("Restarting discards them.", "重启会丢弃这些修改。")
                                                        : L("Quitting discards them.", "退出会丢弃这些修改。"),
                                    items: unsaved,
                                    confirmTitle: restarting ? L("Restart Anyway", "仍然重启") : L("Quit Anyway", "仍然退出"),
                                    onConfirm: { [weak self] in self?.quitAgreed(restarting: restarting) }))
            return .terminateCancel
        }
        // Every window's terminals; the question goes to the first window running one.
        let busy = stores.flatMap { store in store.terminals.busySessions.map { (store, $0) } }
        guard let store = busy.first?.0 else { return cloningAgreed(restarting: restarting) }
        relaunchAfterQuit = false
        busy.forEach { $0.1.pollForeground() }
        // The question is asked in the window, so the window has to be where the user can see it.
        NSApp.unhide(nil)
        bringForward(store)
        let items = busy.map { owner, session in
            DialogRequest.Item(title: session.processName, detail: session.projectID.flatMap(owner.project)?.name ?? session.directory.lastPathComponent,
                               symbol: "terminal")
        } + stores.flatMap(\.cloneItems)
        let title: String
        switch (restarting, busy.count == 1) {
        case (false, true): title = L("Quit \(appName)? A terminal is still running a program.", "退出 \(appName)？还有一个终端正在运行程序。")
        case (false, false): title = L("Quit \(appName)? \(busy.count) terminals are still running programs.", "退出 \(appName)？还有 \(busy.count) 个终端正在运行程序。")
        case (true, true): title = L("Restart \(appName)? A terminal is still running a program.", "重启 \(appName)？还有一个终端正在运行程序。")
        case (true, false): title = L("Restart \(appName)? \(busy.count) terminals are still running programs.", "重启 \(appName)？还有 \(busy.count) 个终端正在运行程序。")
        }
        store.ask(DialogRequest(style: .caution, symbol: "power", title: title,
                                message: restarting ? L("Restarting terminates them.", "重启会终止它们。") : L("Quitting terminates them.", "退出会终止它们。"),
                                items: items,
                                confirmTitle: restarting ? L("Restart", "重启") : L("Quit", "退出"),
                                onConfirm: { [weak self] in self?.quitAgreed(restarting: restarting) }))
        return .terminateCancel
    }

    /// With no terminal busy: whether a repository still being cloned (#196) may be given up, asked in its window.
    private func cloningAgreed(restarting: Bool) -> NSApplication.TerminateReply {
        guard let store = stores.first(where: { !$0.clones.isEmpty }) else { return .terminateNow }
        relaunchAfterQuit = false
        NSApp.unhide(nil)
        bringForward(store)
        store.ask(DialogRequest(style: .caution, symbol: "power",
                                title: restarting ? L("Restart \(appName)? A repository is still being cloned.", "重启 \(appName)？还有仓库正在克隆。")
                                                  : L("Quit \(appName)? A repository is still being cloned.", "退出 \(appName)？还有仓库正在克隆。"),
                                message: AppStore.stoppingClones,
                                items: stores.flatMap(\.cloneItems),
                                confirmTitle: restarting ? L("Restart", "重启") : L("Quit", "退出"),
                                onConfirm: { [weak self] in self?.quitAgreed(restarting: restarting) }))
        return .terminateCancel
    }

    /// The typing in a window's viewer that could not be written to its files (now, or in a file left since).
    private func unsavedTexts(in store: AppStore) -> [DialogRequest.Item] {
        let viewer = store.viewer
        var unsaved = viewer.unsavedTexts.map { DialogRequest.Item(title: $0.name, symbol: "doc.text") }
        if !viewer.saveEdits(), let path = viewer.request?.path {
            unsaved.insert(DialogRequest.Item(title: (path as NSString).lastPathComponent, symbol: "doc.text"), at: 0)
        }
        return unsaved
    }

    /// A window, where the user can see the question about to be asked in it.
    private func bringForward(_ store: AppStore) {
        guard let window = store.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    /// The question was answered yes: quit (and open again, for a restart) without asking twice.
    private func quitAgreed(restarting: Bool) {
        quitConfirmed = true
        relaunchAfterQuit = restarting
        NSApp.terminate(nil)
    }

    /// Opens DiffCode again once this process is gone: a shell waits for the pid to exit (20 s at most), then
    /// opens the app bundle, or starts the binary again for a bare build. `DIF_` test settings stay behind.
    private func relaunchWhenGone() {
        let bundle = Bundle.main.bundleURL
        let isApp = bundle.pathExtension == "app"
        let target = isApp ? bundle.path : (Bundle.main.executablePath ?? CommandLine.arguments[0])
        let start = isApp ? "exec /usr/bin/open \"$2\"" : "exec \"$2\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "i=0; while kill -0 \"$1\" 2>/dev/null && [ $i -lt 200 ]; do sleep 0.1; i=$((i+1)); done; \(start)",
                             "sh", String(ProcessInfo.processInfo.processIdentifier), target]
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DIF_") }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    /// Edit ▸ Undo (⌘Z). In a text field it undoes the typing, as anywhere on the Mac; elsewhere it takes back
    /// the last rollback or delete.
    ///
    /// Not `undo:` itself: the window answers that one before the app delegate is ever asked, and with nothing
    /// typed to undo it disables the item, so ⌘Z never reached the rollbacks.
    @objc func undoTypingOrEdit(_ sender: Any?) {
        if let manager = textUndoManager {
            if manager.canUndo { manager.undo() }
            return
        }
        if let layout = layoutEditingStore {
            _ = layout.undoLayoutEdit()
            return
        }
        if let canvas = editingCanvas, canvas.canUndoTyping, !store.undoesOverwriting {
            // Typing in the diff, and changes rolled back there.
            store.viewer.markdownView?.textView.commitComposition()
            canvas.undoTyping()
        } else if !store.comparesTexts || store.undoesOverwriting {
            store.undoEdit()
        }
    }

    /// Edit ▸ Redo (⇧⌘Z): in a text field, its own; in the diff, the typing undone there.
    @objc func redoTyping(_ sender: Any?) {
        if let manager = textUndoManager {
            if manager.canRedo { manager.redo() }
            return
        }
        if let layout = layoutEditingStore {
            _ = layout.redoLayoutEdit()
            return
        }
        if let canvas = editingCanvas, canvas.canRedoTyping {
            store.viewer.markdownView?.textView.commitComposition()
            canvas.redoTyping()
        }
    }

    /// The window whose layout is being edited, when one is.
    private var layoutEditingStore: AppStore? {
        if let active = stores.first(where: { $0.window?.isKeyWindow == true && $0.isEditingLayout }) { return active }
        return store.isEditingLayout ? store : nil
    }

    /// The undo stack of the text field being typed in, if one is.
    private var textUndoManager: UndoManager? {
        // Not the rendered Markdown: what is typed there is the file's text, with the history the diff keeps of it.
        guard let text = store.window?.firstResponder as? NSTextView, text.window != nil, !(text is MarkdownTextView), !(text is MarkdownCellEditor)
        else { return nil }
        return text.undoManager
    }

    /// The diff, when it has the keyboard and its text can be edited. The rendered view of a Markdown file (#42) is
    /// another view of the same text: with the keyboard there, undo is still the diff's.
    private var editingCanvas: CodeCanvasView? {
        guard let canvas = store.viewer.container?.canvas, canvas.editor != nil, let responder = store.window?.firstResponder else { return nil }
        // From the incoming version of a file in three panes (#178), undo is the result's.
        guard responder === canvas || responder === store.viewer.container?.incoming || responder === store.viewer.markdownView?.textView
            || responder is MarkdownCellEditor else { return nil }
        return canvas
    }

    func applicationWillTerminate(_ notification: Notification) {
        for store in stores { store.discardLayoutTransients() }
        mainStore.settings.save()
        for store in stores {
            store.stopClones()
            store.terminals.terminateAll()
        }
        CommandNotifier.shared.clear()
        DiffLoader.cleanup()
        // Here, not when Restart is clicked: by now nothing can call the quit off.
        if relaunchAfterQuit { relaunchWhenGone() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // First, so a press that woke the app finds the window unlocked by the time AppKit's own title bar drag starts.
        stores.forEach { $0.appIsActive = true }
        stores.forEach { $0.visibilityChanged() }
        stores.forEach { $0.currentProject?.lookAgain() }
        Project.checkForCodex(stores.compactMap(\.currentProject))
        stores.forEach { $0.reorderProjects(after: 0.3, within: 2) }
        stores.forEach { $0.readWrittenTexts() }
        stores.forEach { $0.readSingleFileAgain() }
        CommandNotifier.shared.clear()
        CommandNotifier.shared.refresh()
        // A theme file edited meanwhile shows its new colours; one added to the folder is listed.
        ThemeLibrary.shared.reloadIfChanged()
    }

    /// From another window of DiffCode, which may have written a file compared in this one (#174), or this one's file.
    func windowDidBecomeKey(_ notification: Notification) {
        let store = store(for: notification.object as? NSWindow)
        store?.readWrittenTexts()
        store?.readSingleFileAgain()
        store?.lookAgainForCodexTurns()
    }

    /// A window lost the keyboard, perhaps another app took it: a panel or divider being dragged goes back.
    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let store = store(for: window), store.window === window else { return }
        store.cancelLayoutGesture()
    }

    /// The next file's window opens as large as this one was made.
    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, store(for: window)?.singleFile != nil else { return }
        FileWindowPlace.keep(window.frame.size)
    }

    func applicationDidResignActive(_ notification: Notification) {
        stores.forEach { $0.cancelLayoutGesture() }
        stores.forEach { $0.terminals.leftFront() }
        stores.forEach { $0.visibilityChanged() }
        stores.forEach { $0.appIsActive = false }
    }

    func applicationDidHide(_ notification: Notification) {
        stores.forEach { $0.visibilityChanged() }
    }

    func applicationDidUnhide(_ notification: Notification) {
        stores.forEach { $0.visibilityChanged() }
    }

    // MARK: Window

    @objc private func schemeChanged() {
        for store in stores { store.window?.backgroundColor = Palette.window }
    }

    /// A window showing `store`: the main window, or one folder's or file's (titled after it, for the Window menu and
    /// Mission Control).
    private func makeWindow(for store: AppStore) -> NSWindow {
        let window = LayoutWindow(contentRect: NSRect(x: 0, y: 0, width: 1360, height: 840),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = store.comparesTexts ? L("Compare Text", "比较文本")
            : store.folders != nil ? L("Compare Folders", "比较文件夹") : store.codexTurns?.title ?? store.singleFile?.title ?? store.single?.title ?? appName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.minSize = store.comparesTexts || store.singleFile != nil ? NSSize(width: 560, height: 320)
            : store.hasOwnHeader ? NSSize(width: 720, height: 400) : NSSize(width: 880, height: 520)
        window.backgroundColor = Palette.window
        // A diff viewer has no use for wide colour; 8-bit sRGB halves the size of every backing store.
        window.depthLimit = .twentyfourBitRGB
        window.colorSpace = .sRGB

        // An empty compact toolbar gives the title bar enough height to centre the traffic lights on our headers.
        if !Self.toolbarTakesClicks {
            let toolbar = NSToolbar(identifier: "main")
            toolbar.showsBaselineSeparator = false
            window.toolbar = toolbar
            window.toolbarStyle = .unifiedCompact
        }

        if store.comparesTexts {
            let host = NSHostingView(rootView: TextComparisonView().environment(store))
            host.sizingOptions = []
            window.contentView = host
        } else if let folders = store.folders {
            let host = NSHostingView(rootView: FolderComparisonView(folders: folders).environment(store))
            host.sizingOptions = []
            window.contentView = host
        } else if let turns = store.codexTurns {
            let host = NSHostingView(rootView: CodexTurnsView(model: turns).environment(store))
            host.sizingOptions = []
            window.contentView = host
        } else if store.singleFile != nil {
            let host = NSHostingView(rootView: SingleFileView().environment(store))
            host.sizingOptions = []
            window.contentView = host
        } else {
            window.layoutStore = store
            let host = NSHostingView(rootView: RootView().environment(store))
            host.sizingOptions = []
            window.contentView = host
        }
        window.delegate = self

        store.window = window
        let titlebar = window.frame.height - window.contentLayoutRect.height
        if titlebar > 20 { store.titlebarHeight = titlebar }
        return window
    }

    /// Whether a toolbar would take the clicks meant for our headers under it. macOS 26 puts a glass layer in the
    /// toolbar that does (Apple's FB18201935; #79 on 26.0, #107 on 26.1): there the window has no toolbar, and the
    /// headers follow the plain title bar's height. macOS 27 keeps the toolbar.
    private static var toolbarTakesClicks: Bool {
        #if DEBUG || DIF_HOOKS
        if ProcessInfo.processInfo.environment["DIF_NO_TOOLBAR"] != nil { return true }
        #endif
        return toolbarTakesClicks(on: ProcessInfo.processInfo.operatingSystemVersion)
    }

    nonisolated static func toolbarTakesClicks(on version: OperatingSystemVersion) -> Bool {
        version.majorVersion == 26
    }

    /// Opens a folder's repositories in a window of their own, or brings forward the window that has them (#27). A
    /// folder holding none is said so of by `reporting` (the window that asked), else by the main window, brought
    /// forward for it.
    func openFolderWindow(_ folder: URL, reporting: AppStore? = nil) {
        guard launched else { pendingFolders.append(folder); return }
        let key = folder.standardizedFileURL.path
        guard opening.insert(key).inserted else { return }
        Task { @MainActor in
            let found = await SingleRepository.find(folder, depth: Settings.shared.scanDepth)
            self.opening.remove(key)
            guard let single = found else {
                let store = reporting ?? self.mainStore
                if store === self.mainStore { self.showMainWindow() }
                store.reportNoRepository(at: folder)
                return
            }
            if let open = self.folderWindows.first(where: { $0.store.single?.identity == single.identity }) {
                self.bringForward(open.store)
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            let store = AppStore(single: single)
            let window = self.makeWindow(for: store)
            self.place(window)
            self.folderWindows.append((window, store))
            store.bootstrap()
            store.terminals.attach(to: window)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Opens a file in a window of its own, or brings forward the window that has it.
    @discardableResult
    func openFileWindow(_ url: URL) -> AppStore {
        let file = SingleFile(url)
        let open = folderWindows.first { $0.store.singleFile?.identity == file.identity }
        let store = open?.store ?? AppStore(file: file)
        if open == nil {
            let window = makeWindow(for: store)
            place(window, size: FileWindowPlace.size)
            folderWindows.append((window, store))
            store.bootstrap()
            // Once there is a view to type in.
            DispatchQueue.main.async { store.viewer.focusCanvas() }
        }
        #if DEBUG || DIF_HOOKS
        if DebugHooks.staysBehind {
            store.window?.orderBack(nil)
            return store
        }
        #endif
        bringForward(store)
        NSApp.activate(ignoringOtherApps: true)
        return store
    }

    /// From a file's own window: the file in its repository, in the main window, which lists that if it did not yet.
    func showInProject(_ file: URL) {
        showMainWindow()
        mainStore.addProjects([file])
    }

    /// `diffcode a b` in a terminal (#198): two folders of this Mac, or two files; and two files opened in Finder.
    private func compare(_ pair: [URL]) {
        let areFolders = pair.allSatisfy { url in
            var isDirectory: ObjCBool = false
            return url.isFileURL && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        if areFolders { openFolderComparison(of: pair) } else { openTextComparison(of: pair) }
        #if DEBUG || DIF_HOOKS
        if DebugHooks.staysBehind { return }
        #endif
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Opens a window that compares two texts (#135), or the two files named (#174). Each time a new one: closing it drops
    /// its texts.
    @discardableResult
    func openTextComparison(of files: [URL] = []) -> AppStore {
        let store = AppStore(comparesTexts: true)
        let window = makeWindow(for: store)
        place(window, size: NSSize(width: 1100, height: 700))
        folderWindows.append((window, store))
        store.bootstrap()
        window.makeKeyAndOrderFront(nil)
        store.readTexts(zip(files, [Side.left, .right]).map { ($0, $1) })
        // Ready to paste into the left side.
        DispatchQueue.main.async { store.viewer.focusCanvas() }
        return store
    }

    /// Opens a window that compares two folders (#146): those named (#174), or empty, for them to be picked or dropped
    /// there.
    @discardableResult
    func openFolderComparison(of folders: [URL] = []) -> AppStore {
        let store = AppStore(comparesFolders: true)
        let window = makeWindow(for: store)
        place(window, size: NSSize(width: 1240, height: 780))
        folderWindows.append((window, store))
        store.bootstrap()
        window.makeKeyAndOrderFront(nil)
        if folders.count == 2 { store.dropFolders(folders, on: .left) }
        return store
    }

    /// Opens a window with the turns of Codex's that changed a file (#206), or brings forward the one that has them and looks
    /// once more.
    @discardableResult
    func openCodexTurns(root: URL, path: String) -> AppStore {
        let open = folderWindows.first { $0.store.codexTurns?.root == root && $0.store.codexTurns?.path == path }?.store
        let store = open ?? AppStore(codexTurns: CodexTurnsModel(root: root, path: path))
        if open == nil {
            let window = makeWindow(for: store)
            place(window, size: NSSize(width: 1240, height: 780))
            folderWindows.append((window, store))
            store.bootstrap()
            store.focusList()
        } else {
            store.lookForCodexTurns()
        }
        #if DEBUG || DIF_HOOKS
        if DebugHooks.staysBehind {
            store.window?.orderBack(nil)
            return store
        }
        #endif
        bringForward(store)
        return store
    }

    /// A new window of one folder: as big as the window with projects in front, a step down and to the right of it. One of
    /// another kind has a `size` of its own, and goes by whichever window is in front.
    private func place(_ new: NSWindow, size: NSSize? = nil) {
        // Front to back, also while another app is in front: what opens windows is often Finder, or a terminal.
        let front = NSApp.orderedWindows.first { candidate in
            guard candidate.isVisible, let store = stores.first(where: { $0.window === candidate }) else { return false }
            return size != nil || !store.hasNoProjects
        }
        if let size { new.setContentSize(size) }
        if let front, !front.styleMask.contains(.fullScreen) {
            var frame = front.frame
            if size != nil {
                frame.origin.y = frame.maxY - new.frame.height
                frame.size = new.frame.size
            }
            frame.origin.x += 28
            frame.origin.y -= 28
            new.setFrame(new.constrainFrameRect(frame, to: front.screen), display: false)
        } else {
            new.center()
        }
        // There may be less room below the window in front, or on the whole screen.
        if size != nil, let screen = front?.screen ?? new.screen ?? NSScreen.main {
            new.setFrame(FileWindowPlace.fitted(new.frame, in: screen.visibleFrame), display: false)
        }
    }

    /// Finder ▸ Services ▸ Open in DiffCode: each folder chosen (a file stands for its folder) in a window of its own.
    @objc func openInDiffCode(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            openFolderWindow(isDirectory.boolValue ? url : url.deletingLastPathComponent())
        }
    }

    /// Closing a window of one folder ends its terminals, so it asks first, as quitting does; typing that could not be
    /// saved asks too. The main window only goes out of sight (the Dock icon or Window ▸ Main Window brings it back).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let store = store(for: sender), store !== mainStore, !closeAgreed.contains(ObjectIdentifier(sender)) else { return true }
        let agree = { [weak self, weak sender] in
            guard let self, let sender else { return }
            self.closeAgreed.insert(ObjectIdentifier(sender))
            sender.close()
        }
        if store.isOverwriting {
            store.waitForOverwriting(L("The window closes once the files are copied", "文件复制完就关闭窗口")) { [weak sender] in if $0 { sender?.performClose(nil) } }
            return false
        }
        let unsaved = unsavedTexts(in: store)
        if !unsaved.isEmpty {
            store.ask(DialogRequest(style: .caution, symbol: "exclamationmark.triangle",
                                    title: L("Close this window? Your latest changes could not be saved.", "关闭这个窗口？最近的修改没能保存。"),
                                    message: L("Closing discards them.", "关闭会丢弃这些修改。"),
                                    items: unsaved,
                                    confirmTitle: L("Close Anyway", "仍然关闭"),
                                    onConfirm: agree))
            return false
        }
        let busy = store.terminals.busySessions
        if busy.isEmpty, !store.clones.isEmpty {
            store.ask(DialogRequest(style: .caution, symbol: "xmark.square",
                                    title: L("Close this window? A repository is still being cloned.", "关闭这个窗口？还有仓库正在克隆。"),
                                    message: AppStore.stoppingClones,
                                    items: store.cloneItems,
                                    confirmTitle: L("Close", "关闭"),
                                    onConfirm: agree))
            return false
        }
        guard !busy.isEmpty else { return true }
        busy.forEach { $0.pollForeground() }
        let items = busy.map { session in
            DialogRequest.Item(title: session.processName, detail: session.projectID.flatMap(store.project)?.name ?? session.directory.lastPathComponent,
                               symbol: "terminal")
        } + store.cloneItems
        store.ask(DialogRequest(style: .caution, symbol: "xmark.square",
                                title: busy.count == 1 ? L("Close this window? A terminal is still running a program.", "关闭这个窗口？还有一个终端正在运行程序。")
                                                       : L("Close this window? \(busy.count) terminals are still running programs.", "关闭这个窗口？还有 \(busy.count) 个终端正在运行程序。"),
                                message: L("Closing terminates them.", "关闭会终止它们。"),
                                items: items,
                                confirmTitle: L("Close", "关闭"),
                                onConfirm: agree))
        return false
    }

    /// A window other than the main one closed: it is done with, store and all.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let index = folderWindows.firstIndex(where: { $0.window === window }) else { return }
        let store = folderWindows[index].store
        folderWindows.remove(at: index)
        closeAgreed.remove(ObjectIdentifier(window))
        store.discardLayoutTransients()
        store.closeDown()
        window.delegate = nil
        // After the close has run its course: the interface goes, and with it what it holds of the store.
        DispatchQueue.main.async { window.contentView = nil }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        store(for: notification.object as? NSWindow)?.visibilityChanged()
    }

    // In full screen the empty toolbar (there only to centre the traffic lights on our headers) would stay at the top
    // as an opaque strip over the header row. It slides away with the menu bar instead, and comes back with it when
    // the pointer reaches the top of the screen. The toolbar itself is left alone, so the title bar is the same height
    // again after leaving full screen.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = [])
        -> NSApplication.PresentationOptions {
        proposedOptions.union([.autoHideToolbar, .autoHideMenuBar])
    }

    func windowDidEnterFullScreen(_ notification: Notification) { store(for: notification.object as? NSWindow)?.isFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { store(for: notification.object as? NSWindow)?.isFullScreen = false }

    // MARK: Events

    /// Watches for a double tap of Shift (Search Everywhere), the quick-adjust modifier, Escape and ⌘Z / ⌘⇧Z while
    /// editing a layout, and Escape while a popup is open.
    private func installEventMonitor() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            let matched = self.store(for: event.window)
            let store = matched ?? self.store
            let keyStore: AppStore? = matched ?? (event.window == nil ? self.store : nil)
            switch event.type {
            case .flagsChanged:
                // The key is down for every window at once: a press on a window that is not the key one must find its
                // top row armed too, before that press makes it the key one.
                self.stores.forEach { store in
                    guard store.window is LayoutWindow else { return }
                    store.layoutModifierFlagsChanged(event.modifierFlags)
                }
                // Shift still modifies typing and Redo, but a double tap must not open a project search over the editor.
                if store.isEditingLayout {
                    self.shiftDownAt = nil
                    self.lastShiftTap = nil
                    return event
                }
                let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
                let isShift = event.keyCode == 56 || event.keyCode == 60
                if isShift, flags == .shift {
                    self.shiftDownAt = event.timestamp
                } else if isShift, flags.isEmpty, let down = self.shiftDownAt, event.timestamp - down < 0.3 {
                    // A quick press-and-release with no other key in between counts as one tap.
                    self.shiftDownAt = nil
                    if let last = self.lastShiftTap, event.timestamp - last < 0.45 {
                        self.lastShiftTap = nil
                        store.showQuickOpen(.all)
                    } else {
                        self.lastShiftTap = event.timestamp
                    }
                } else {
                    self.shiftDownAt = nil
                    self.lastShiftTap = nil
                }
            case .keyDown:
                self.shiftDownAt = nil
                self.lastShiftTap = nil
                // Escape while an input method composes is the input method's: it drops the composition.
                let activeWindow = keyStore?.window ?? store.window
                let composing = (activeWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
                if event.keyCode == 53, !composing {
                    if let keyStore, keyStore.layoutFlow.drag != nil || keyStore.layoutFlow.dividerDrag != nil {
                        keyStore.cancelLayoutGesture()
                        return nil
                    }
                    if let keyStore, keyStore.popup == nil, keyStore.isEditingLayout,
                       !(keyStore.window?.firstResponder is NSTextView) {
                        keyStore.cancelLayoutEdit()
                        return nil
                    }
                    if store.popup != nil {
                        store.dismissPopup()
                        return nil
                    }
                }
                if let keyStore, keyStore.isEditingLayout, !(keyStore.window?.firstResponder is NSTextView) {
                    let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
                    if mods.contains(.command), !mods.contains(.option), !mods.contains(.control),
                       event.charactersIgnoringModifiers?.lowercased() == "z" {
                        if mods.contains(.shift) { _ = keyStore.redoLayoutEdit() } else { _ = keyStore.undoLayoutEdit() }
                        return nil
                    }
                }
            default:
                self.shiftDownAt = nil
                self.lastShiftTap = nil
            }
            return event
        }
    }

    // MARK: Menu

    /// Keep workspace commands out of a layout edit, including key equivalents that AppKit handles before keyDown.
    /// Text editing, layout undo/redo and standard window commands keep their normal targets.
    private func workspaceItem(_ title: String, key: String, modifiers: NSEvent.ModifierFlags,
                               enabled: ((AppStore) -> Bool)? = nil, action: @escaping (AppStore) -> Void) -> ClosureMenuItem {
        let item = ClosureMenuItem(title, key: key, modifiers: modifiers) { [weak self] in
            guard let store = self?.store, !store.isEditingLayout else { return }
            action(store)
        }
        item.enabledWhen = { [weak self] in
            guard let store = self?.store, !store.isEditingLayout else { return false }
            return enabled?(store) ?? true
        }
        return item
    }

    private func buildMenu() {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(ClosureMenuItem(L("About \(appName)", "关于 \(appName)"), key: "", modifiers: []) {
            // The standard panel takes its name from the bundle; a bare build (swift run) has none.
            // The credits carry the licenses of the open-source software inside (see Acknowledgements).
            NSApp.orderFrontStandardAboutPanel(options: [.applicationName: appName, .credits: Acknowledgements.credits()])
            NSApp.activate()
        })
        if MainActor.assumeIsolated({ AppEnvironment.updater != nil }) {
            appMenu.addItem(withTitle: L("Check for Updates…", "检查更新…"), action: #selector(checkForUpdates(_:)), keyEquivalent: "").target = self
        }
        appMenu.addItem(.separator())
        appMenu.addItem(ClosureMenuItem(L("Settings…", "设置…"), key: ",", modifiers: .command) { [weak self] in self?.store.present(.settings) })
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Hide \(appName)", "隐藏 \(appName)"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: L("Hide Others", "隐藏其他"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: L("Show All", "全部显示"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Quit \(appName)", "退出 \(appName)"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        add(appMenu, title: appName, to: main)

        let commands = mainStore.commands
        add(menu(for: .file, commands), title: AppCommand.Group.file.title, to: main)

        let edit = NSMenu()
        edit.addItem(withTitle: L("Undo", "撤销"), action: #selector(undoTypingOrEdit(_:)), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: L("Redo", "重做"), action: #selector(redoTyping(_:)), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: L("Cut", "剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L("Copy", "复制"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L("Paste", "粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L("Select All", "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(workspaceItem(L("Find…", "查找…"), key: "f", modifiers: .command) { $0.viewer.showFind() })
        edit.addItem(workspaceItem(L("Find Next", "查找下一个"), key: "g", modifiers: .command) { $0.viewer.stepFind(1) })
        edit.addItem(workspaceItem(L("Find Previous", "查找上一个"), key: "g", modifiers: [.command, .shift]) { $0.viewer.stepFind(-1) })
        add(edit, title: L("Edit", "编辑"), to: main)

        add(menu(for: .view, commands), title: AppCommand.Group.view.title, to: main)
        let navigate = menu(for: .navigate, commands)
        // F7 needs Fn on most Mac keyboards, so the IDE's "Next/Previous Change" chord works too.
        for (title, key, delta) in [("Next Change", "\u{F701}", 1), ("Previous Change", "\u{F700}", -1)] {
            let item = workspaceItem(title, key: key, modifiers: [.control, .option, .shift]) { $0.viewer.stepDifference(delta) }
            item.isHidden = true
            item.allowsKeyEquivalentWhenHidden = true
            navigate.addItem(item)
        }
        add(navigate, title: AppCommand.Group.navigate.title, to: main)
        add(menu(for: .git, commands), title: AppCommand.Group.git.title, to: main)
        if AppEnvironment.hasTerminal {
            add(menu(for: .terminal, commands), title: AppCommand.Group.terminal.title, to: main)
        }

        let windowMenu = NSMenu()
        windowMenu.addItem(withTitle: L("Minimize", "最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: L("Zoom", "缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        let fullScreen = windowMenu.addItem(withTitle: L("Enter Full Screen", "进入全屏"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        windowMenu.addItem(.separator())
        // The main window, out of sight once closed while windows of single folders are up (#27).
        windowMenu.addItem(ClosureMenuItem(L("Main Window", "主窗口")) { [weak self] in self?.showMainWindow() })
        windowMenu.addItem(.separator())
        // ⌘W closes what is in front in the window: a terminal, the file on screen, and the window when nothing is left.
        windowMenu.addItem(workspaceItem(L("Close", "关闭"), key: "w", modifiers: .command) { [weak self] _ in
            self?.closeFront(in: NSApp.keyWindow)
        })
        // Its keys stay with a command the user gave them to (#74).
        let free = !commands.contains { $0.matches(key: "w", modifiers: [.command, .shift]) }
        windowMenu.addItem(ClosureMenuItem(L("Close Window", "关闭窗口"), key: free ? "w" : "", modifiers: [.command, .shift]) {
            NSApp.keyWindow?.performClose(nil)
        })
        add(windowMenu, title: L("Window", "窗口"), to: main)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }

    /// ⌘W in `window`: one of ours closes what is in front in it first (`AppStore.closeFront`).
    func closeFront(in window: NSWindow?) {
        if let window, let store = store(for: window), store.window === window, store.closeFront() { return }
        window?.performClose(nil)
    }

    private func add(_ menu: NSMenu, title: String, to main: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        menu.title = title
        item.submenu = menu
        main.addItem(item)
    }

    /// Shifted punctuation must be given as the shifted character for AppKit to match it reliably.
    private static let shifted: [String: String] = ["]": "}", "[": "{", ".": ">", ",": "<", "/": "?", "-": "_", "=": "+"]

    private func menu(for group: AppCommand.Group, _ commands: [AppCommand]) -> NSMenu {
        let menu = NSMenu()
        // Submenus (Git ▸ Git Flow, #116), made where their first command comes.
        var submenus: [String: NSMenu] = [:]
        for command in commands where command.group == group {
            var target = menu
            if let name = command.submenu {
                if let existing = submenus[name] {
                    target = existing
                    if command.separatorBefore { target.addItem(.separator()) }
                } else {
                    if command.separatorBefore { menu.addItem(.separator()) }
                    let submenu = NSMenu(title: name)
                    let holder = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                    holder.submenu = submenu
                    menu.addItem(holder)
                    submenus[name] = submenu
                    target = submenu
                }
            } else if command.separatorBefore {
                menu.addItem(.separator())
            }
            var key = command.key
            var modifiers = command.modifiers
            if modifiers.contains(.shift), let replacement = Self.shifted[key] {
                key = replacement
                modifiers.remove(.shift)
            }
            let shown = command.menuTitle ?? command.title
            let title = command.shortcutLabel.map { "\(shown)    \($0)" } ?? shown
            // The command of the window in front, whichever window that is when it runs.
            let id = command.id
            let conditional = command.isEnabled != nil
            let item = workspaceItem(title, key: key, modifiers: modifiers, enabled: { store in
                store.offers(id) && (!conditional || store.commands.first { $0.id == id }?.isEnabled?() == true)
            }) { store in
                store.commands.first { $0.id == id }?.action()
            }
            target.addItem(item)
        }
        return menu
    }
}

#if DEBUG || DIF_HOOKS
extension AppDelegate {
    var folderWindowsForTesting: [(window: NSWindow, store: AppStore)] { folderWindows }
    var mainStoreForTesting: AppStore { mainStore }
}
#endif

extension AppDelegate: NSMenuItemValidation {
    @objc func checkForUpdates(_ sender: Any?) {
        MainActor.assumeIsolated { AppEnvironment.updater?.checkForUpdates() }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(checkForUpdates(_:)) {
            return MainActor.assumeIsolated { AppEnvironment.updater?.canCheckForUpdates ?? false }
        }
        if item.action == #selector(redoTyping(_:)) {
            if let manager = textUndoManager { return manager.canRedo }
            if let layout = layoutEditingStore { return layout.layoutFlow.editor?.canRedo ?? false }
            if store.terminals.focusedID != nil { return false }
            return editingCanvas?.canRedoTyping ?? false
        }
        guard item.action == #selector(undoTypingOrEdit(_:)) else { return true }
        item.title = L("Undo", "撤销")
        if let manager = textUndoManager { return manager.canUndo }
        if let layout = layoutEditingStore { return layout.layoutFlow.editor?.canUndo ?? false }
        // ⌘Z typed into a terminal is the terminal's, and not a request to change files.
        if store.terminals.focusedID != nil { return false }
        if let canvas = editingCanvas, canvas.canUndoTyping, !store.undoesOverwriting { return true }
        guard store.canUndoEdit, !store.comparesTexts || store.undoesOverwriting else { return false }
        item.title = store.isComparisonWindow ? L("Undo Replacing Files", "撤销覆盖") : L("Undo Rollback / Delete", "撤销回滚 / 删除")
        return true
    }
}

extension AppStore {
    /// Quits and opens DiffCode again, for a language change. Quitting may ask first (programs still running in
    /// terminals, typing that could not be saved); a no keeps DiffCode open.
    func restart() {
        guard let delegate = NSApp.delegate as? AppDelegate else { return }
        delegate.relaunchAfterQuit = true
        NSApp.terminate(nil)
    }
}

/// The system toolbar can sit above the first row even with a transparent title bar. Only an
/// explicit panel drag goes around it. Other clicks, double-clicks and window moves stay native.
@MainActor
final class LayoutWindow: NSWindow {
    weak var layoutStore: AppStore?
    private var trackingHeader = false

    func canStartHeaderDrag(at location: NSPoint, flags: NSEvent.ModifierFlags) -> Bool {
        guard let store = layoutStore, attachedSheet == nil, store.popup == nil,
              store.isEditingLayout || (store.activeCustomLayout != nil && store.settings.layoutLibrary.modifier.isHeld(flags)),
              let point = store.layoutPoint(fromWindow: location), point.y >= 0, point.y < store.titlebarHeight,
              let contentView, location.y < contentView.bounds.height - 3 else { return false }
        for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let view = standardWindowButton(button), !view.isHiddenOrHasHiddenAncestor,
               view.convert(view.bounds, to: nil).insetBy(dx: -2, dy: -2).contains(location) { return false }
        }
        return store.layoutInteractionHitTest(point)
    }

    override func sendEvent(_ event: NSEvent) {
        guard let store = layoutStore else { return super.sendEvent(event) }
        switch event.type {
        case .leftMouseDown:
            // A press cancelled on focus loss may never have delivered its mouse-up.
            store.layoutFlow.cancelledDividerPress = false
            if trackingHeader { store.cancelLayoutGesture(); trackingHeader = false }
            if !store.isEditingLayout, store.activeCustomLayout != nil {
                store.layoutModifierFlagsChanged(event.modifierFlags)
            }
            if canStartHeaderDrag(at: event.locationInWindow, flags: event.modifierFlags),
               let point = store.layoutPoint(fromWindow: event.locationInWindow) {
                store.layoutMouseDown(at: point)
                trackingHeader = store.layoutFlow.drag != nil
                if trackingHeader { return }
            }
            // The press that wakes the app can reach the window before NSApp reports the app active. A plain press must
            // still let AppKit's own title bar drag start, so the background lock opens for it; becoming active settles it.
            if !NSApp.isActive, !store.layoutFlow.locksWindow { isMovable = true }
        case .leftMouseDragged, .leftMouseUp:
            // A mouse event can be the first indication that the modifier was released. Check it before
            // either the title bar or the content overlay can commit this drag.
            if store.layoutFlow.drag?.mode == .quick, !store.settings.layoutLibrary.modifier.isHeld(event.modifierFlags) {
                store.layoutModifierFlagsChanged(event.modifierFlags)
            }
            if trackingHeader {
                // Keep the rest of this press, including a mouse-up after Escape or modifier release.
                if event.type == .leftMouseUp { trackingHeader = false }
                if let point = store.layoutPoint(fromWindow: event.locationInWindow), store.layoutFlow.drag != nil {
                    if event.type == .leftMouseUp { store.layoutMouseUp(at: point) }
                    else { store.layoutMouseDragged(to: point) }
                }
                return
            }
        default: break
        }
        super.sendEvent(event)
    }
}
