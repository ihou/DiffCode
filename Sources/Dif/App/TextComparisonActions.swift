import AppKit

/// The window that compares two texts (#135) or two files (#174), as far as it is not the viewer's: what is dropped on
/// it, its header's buttons, its menu.
extension AppStore {
    /// The commands that do something in the window; the rest are for projects and stay out of its way.
    static let textComparisonCommands: Set<String> = [
        "file.compareText", "file.compareFiles", "file.compareFolders", "view.whitespace", "view.wrap", "view.minimap", "view.fold", "view.foldBlock", "view.unfoldBlock",
        "view.foldAll", "view.unfoldAll", "view.fontUp", "view.fontDown", "view.uiFontUp", "view.uiFontDown", "view.theme",
        "nav.action", "nav.line", "nav.nextDiff", "nav.prevDiff",
    ]

    /// Whether a command does something in this window.
    func offers(_ command: String) -> Bool {
        if folders != nil { return Self.folderComparisonCommands.contains(command) }
        return !comparesTexts || Self.textComparisonCommands.contains(command)
    }

    /// The commands of this window, for Find Action.
    var offeredCommands: [AppCommand] { isComparisonWindow ? commands.filter { offers($0.id) } : commands + scriptCommands }

    /// File ▸ Compare Text…: two texts of the user's own compared, in a new window.
    func presentTextComparison() {
        (NSApp.delegate as? AppDelegate)?.openTextComparison()
    }

    static let comparedFilesKey = "comparedFiles"

    /// The project's folder, for a panel to open in: none for one on another computer.
    var folderOnThisMac: URL? { currentProject.flatMap { $0.url.isSSH ? nil : $0.url } }

    /// File ▸ Compare Files… (#174): two files beside each other, picked, or typed as a path or a server's file (#197).
    /// They need not be in a repository. The App Store's edition reads what was picked in a panel, and nothing else.
    /// - Parameter sides: typed already. Otherwise the files this window compares, or the last two when one was a server's.
    func presentFileComparison(_ sides: [String]? = nil) {
        guard !AppEnvironment.isAppStore else {
            return pickFiles(L("Choose the two files to compare, or the one on the left first.", "选择要比较的两个文件，或先选左侧的一个。"), several: true,
                             in: folderOnThisMac) { [weak self] in self?.comparedFilesPicked($0) }
        }
        let shown = viewer.comparedURLs.map(ComparedFiles.label)
        let texts = sides ?? (shown.count == 2 ? shown : UserDefaults.standard.stringArray(forKey: Self.comparedFilesKey) ?? [])
        var request = DialogRequest(style: .info, symbol: "doc.on.doc", title: L("Compare Files", "比较文件"),
                                    message: L("Files on this Mac, or on a server you reach over SSH, written as for scp: me@server:/etc/nginx/nginx.conf. Comparing changes neither.",
                                               "这台 Mac 上的文件，或通过 SSH 连接的服务器上的文件，写法和 scp 一样：me@server:/etc/nginx/nginx.conf。比较不会改动文件。"),
                                    confirmTitle: L("Compare", "比较"))
        let picks = L("Choose a file, or both at once.", "选择一个文件，或一次选中两个。")
        request.input = .init(placeholder: L("Path, or me@server:/path", "文件路径，或 me@server:/路径"), text: texts.first ?? "",
                              label: L("Left", "左侧"), problem: ComparedFiles.problem, pickFile: picks)
        request.secondInput = .init(placeholder: L("The same path on another server: me@server:", "和左侧路径相同时，只填 me@server: 就行"),
                                    text: texts.count > 1 ? texts[1] : "",
                                    label: L("Right", "右侧"), problem: ComparedFiles.problem, pickFile: picks)
        request.width = 540
        request.onAnswer = { [weak self] answer in
            let typed = [answer.text, answer.secondText]
            guard let files = ComparedFiles.pair(typed[0], typed[1]) else {
                self?.presentFileComparison(typed)
                self?.showToast(L("Add the file's path after the server's name", "请在服务器名字后面写上文件的路径"))
                return
            }
            if files.contains(where: \.isSSH) {
                UserDefaults.standard.set(files.map(ComparedFiles.label), forKey: Self.comparedFilesKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.comparedFilesKey)
            }
            self?.compareFiles(files[0], files[1])
        }
        ask(request)
    }

    func comparedFilesPicked(_ files: [URL]) {
        switch files.count {
        case 0: break
        case 1:
            let left = files[0], name = left.lastPathComponent
            pickFiles(L("Choose the file to compare “\(name)” with.", "选择要和“\(name)”比较的文件。"), several: false,
                      in: left.deletingLastPathComponent()) { [weak self] in
                if let right = $0.first { self?.compareFiles(left, right) }
            }
        case 2: compareFiles(files[0], files[1])
        default: showToast(L("Choose two files, no more", "一次只能比较两个文件"))
        }
    }

    private func pickFiles(_ message: String, several: Bool, in folder: URL?, then take: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = several
        panel.prompt = L("Choose", "选择")
        panel.message = message
        if let folder { panel.directoryURL = folder }
        guard let window else {
            if panel.runModal() == .OK { take(panel.urls) }
            return
        }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { return }
            let urls = panel.urls
            // The next panel comes once this one is gone.
            DispatchQueue.main.async { take(urls) }
        }
    }

    /// Two files beside each other in a window that compares texts: this one, when it is one and still empty.
    func compareFiles(_ left: URL, _ right: URL) {
        if viewer.hasBlankTexts {
            readTexts([(left, .left), (right, .right)])
        } else {
            (NSApp.delegate as? AppDelegate)?.openTextComparison(of: [left, right])
        }
    }

    /// Two rows picked in the file tree beside each other, the upper one on the left: two files or two folders. Not one
    /// of each, nor what was deleted, nor folders on another computer: those are read from this one's disk.
    func compareItem(for rows: [TreeRow], in project: Project) -> NSMenuItem? {
        guard rows.count == 2, rows[0].isDirectory == rows[1].isDirectory, !(rows[0].isDirectory && project.url.isSSH),
              rows.allSatisfy({ $0.change?.kind != .deleted }) else { return nil }
        let urls = rows.map { project.url.appendingPathComponent($0.path, isDirectory: $0.isDirectory) }
        if rows[0].isDirectory {
            return ClosureMenuItem(L("Compare These Two Folders", "比较这两个文件夹")) {
                (NSApp.delegate as? AppDelegate)?.openFolderComparison(of: urls)
            }
        }
        return ClosureMenuItem(L("Compare These Two Files", "比较这两个文件")) { [weak self] in self?.compareFiles(urls[0], urls[1]) }
    }

    /// The viewer of such a window asks nothing of the lists and panels the others have beside it.
    func setUpTextComparison() {
        viewer.onExit = nil
        viewer.onStepFile = nil
        viewer.onPeekFile = nil
        viewer.onWantsKeyboard = nil
        viewer.onDocumentChanged = nil
        viewer.onEdit = nil
        viewer.onLeave = nil
    }

    /// Files dropped on the window: read into the side they were dropped on; two at once fill both sides.
    func dropTexts(_ urls: [URL], on side: Side?) {
        let files = urls.filter(\.isFileURL)
        if files.count > 1 {
            readTexts([(files[0], .left), (files[1], .right)])
        } else if let file = files.first {
            readTexts([(file, side ?? viewer.container?.canvas.editSide ?? .left)])
        }
    }

    /// Reads files into the sides named; two of them are then shown from their first difference on.
    /// - Parameter again: after a server's file could not be read the first time.
    func readTexts(_ files: [(url: URL, side: Side)], again: Bool = false) {
        guard !files.isEmpty else { return }
        let targets = files.compactMap(\.url.sshTarget)
        // Asked for now: whatever failed before is tried again.
        Set(targets).forEach(SSH.retry)
        if !targets.isEmpty { viewer.textsComeFrom(targets) }
        Task { @MainActor [weak self] in
            let urls = files.map(\.url)
            // Two computers are asked at the same time.
            let reads = urls.map { url in Task.detached(priority: .userInitiated) { await TextComparison.fetch(url) } }
            var read: [Result<TextComparison.FileText, TextComparison.Refusal>] = []
            for each in reads { read.append(await each.value) }
            guard let self else { return }
            if !targets.isEmpty { self.viewer.textsComeFrom([]) }
            var count = 0
            var failed: [(file: (url: URL, side: Side), refusal: TextComparison.Refusal)] = []
            // The left one last: the caret is there then.
            for (result, file) in zip(read, files).reversed() {
                switch result {
                case .success(let text):
                    self.viewer.putText(text, on: file.side)
                    count += 1
                case .failure(let refusal) where file.url.isSSH: failed.insert((file, refusal), at: 0)
                case .failure(let refusal): self.showToast(refusal.reason)
                }
            }
            if count > 0 { self.viewer.focusCanvas() }
            if count == 2 || (again && self.viewer.comparesFiles) { self.viewer.showFirstDifferenceOfTexts() }
            if !failed.isEmpty { self.couldNotRead(failed) }
        }
    }

    /// A server's file that could not be read, in a dialog: the reason can be long, and the server may only be away for a
    /// moment.
    private func couldNotRead(_ failed: [(file: (url: URL, side: Side), refusal: TextComparison.Refusal)]) {
        let labels = failed.map { ComparedFiles.label($0.file.url) }
        var request = DialogRequest(style: .caution, symbol: "network.slash",
                                    title: failed.count == 1 ? L("Could not read \(labels[0])", "无法读取 \(labels[0])") : L("Could not read either file", "两个文件都无法读取"),
                                    message: failed.count == 1 ? failed[0].refusal.reason : zip(labels, failed).map { "\($0)\n\($1.refusal.reason)" }.joined(separator: "\n\n"),
                                    confirmTitle: L("Try Again", "重试"))
        if let target = failed.lazy.compactMap(\.refusal.unreachable).first { offerConnecting(to: target, in: &request) }
        request.onConfirm = { [weak self] in self?.readTexts(failed.map { ($0.file.url, $0.file.side) }, again: true) }
        ask(request)
    }

    /// Back in this window: a file that was written meanwhile is read again, unless its text was changed here.
    func readWrittenTexts() {
        guard comparesTexts else { return }
        let files = viewer.textFilesToLookAt
        guard !files.isEmpty else { return }
        Task { @MainActor [weak self] in
            let reads = files.map { file in
                Task.detached(priority: .userInitiated) { await TextComparison.fetchIfWritten(file.url, since: file.state) }
            }
            for (file, read) in zip(files, reads) {
                if let text = await read.value { self?.viewer.putTextAgain(text, on: file.side) }
            }
        }
    }

    /// The menu's Open File: into the side typed into.
    func chooseComparedFile() {
        let side = viewer.container?.canvas.editSide ?? .left
        let folder = viewer.comparedURLs.first(where: \.isFileURL)?.deletingLastPathComponent()
        pickFiles(side == .left ? L("Choose the file on the left.", "选择左侧的文件。") : L("Choose the file on the right.", "选择右侧的文件。"),
                  several: false, in: folder) { [weak self] files in self?.readTexts(files.prefix(1).map { ($0, side) }) }
    }

    func swapTexts() {
        viewer.swapTexts()
        viewer.focusCanvas()
    }

    func clearTexts() {
        viewer.focusCanvas()
        guard let cleared = viewer.clearTexts() else { return }
        showToast(L("Cleared", "已清空"), action: ToastAction(title: L("Undo", "撤销")) { [weak self] in
            self?.viewer.restoreTexts(cleared)
            self?.viewer.focusCanvas()
        })
    }

    func textContextMenu() -> NSMenu {
        let menu = NSMenu()
        let canvas = viewer.container?.canvas
        func add(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) {
            let item = ClosureMenuItem(title, handler: action)
            item.enabledWhen = { enabled }
            menu.addItem(item)
        }
        // With nothing selected, the line of the caret, as in the viewer.
        add(L("Cut", "剪切")) { [weak canvas] in canvas?.cut(nil) }
        add(L("Copy", "复制")) { [weak canvas] in canvas?.copy(nil) }
        add(L("Paste", "粘贴"), enabled: NSPasteboard.general.availableType(from: [.string]) != nil) { [weak canvas] in canvas?.paste(nil) }
        add(L("Select All", "全选")) { [weak canvas] in canvas?.selectAll(nil) }
        menu.addItem(.separator())
        add(L("Open File on This Side…", "在这一侧打开文件…")) { [weak self] in self?.chooseComparedFile() }
        add(L("Swap Sides", "交换两侧"), enabled: viewer.hasTexts) { [weak self] in self?.swapTexts() }
        add(L("Clear Both Sides", "清空两侧"), enabled: viewer.hasTexts) { [weak self] in self?.clearTexts() }
        addOverwriteFileItems(to: menu)
        return menu
    }
}
