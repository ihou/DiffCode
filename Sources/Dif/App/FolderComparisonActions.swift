import AppKit

/// What the window that compares two folders (#146) shows: the folders, what differs, and where the list stands.
@MainActor
@Observable
final class FolderComparisonModel {
    fileprivate(set) var left: URL?
    fileprivate(set) var right: URL?
    /// Nil until the two have been compared.
    fileprivate(set) var outcome: FolderComparison.Outcome? {
        didSet { version = ListVersion.next() }
    }
    @ObservationIgnored private(set) var version = 0
    fileprivate(set) var isComparing = false
    /// How many of the files that have to be read have been.
    fileprivate(set) var progress: (done: Int, total: Int)?
    /// What git leaves out is compared too.
    fileprivate(set) var includesIgnored = false
    var collapsed: Set<String> = []
    var filter = ""
    var fileFilter: FileFilter { FileFilter(filter, isPattern: Settings.shared.filtersByPattern) }
    var selectedID: String?
    /// Every row picked, for what is done with several files at once.
    var pickedIDs: Set<String> = []
    var listWidth = 320.0
    @ObservationIgnored fileprivate var task: Task<Void, Never>?

    func folder(_ side: Side) -> URL? { side == .left ? left : right }

    /// The one repository the lists' keys ask for: here there is none.
    private static let listID = UUID()

    func listingKey(flat: Bool) -> ListingKey {
        ListingKey(parts: [.init(project: Self.listID, version: version, collapsed: collapsed)], flat: flat, grouping: flat ? .flat : .directory, filter: fileFilter)
    }

    var selectedChange: FileChange? {
        guard let selectedID, selectedID.hasPrefix("f:") else { return nil }
        let path = ChangeRow.path(ofFileID: selectedID)
        return outcome?.changes.first { $0.path == path }
    }

    /// Picks one row, and no other.
    func select(_ id: String?) {
        pickedIDs = id.map { [$0] } ?? []
        selectedID = id
    }

    /// The files that what is done with a row is for: those under it, or under every row picked when it is one of them.
    func files(under row: String) -> [FileChange] {
        ChangeTree.sideFiles(for: pickedIDs.contains(row) ? pickedIDs : [row], in: outcome?.changes ?? [], filter: fileFilter)
    }

    /// The files of the list in its order, those folded away too.
    func files(flat: Bool) -> [FileChange] {
        ChangeTree.sideRows(changes: outcome?.changes ?? [], flat: flat, collapsed: [], filter: fileFilter).compactMap(\.file)
    }

    /// Takes files out that are the same on both sides now. The one picked makes way for the next.
    func takeOut(_ paths: Set<String>, flat: Bool) {
        guard var outcome else { return }
        if selectedChange.map({ paths.contains($0.path) }) ?? true {
            let files = files(flat: flat)
            let last = files.lastIndex { paths.contains($0.path) } ?? 0
            let next = files[last...].first { !paths.contains($0.path) } ?? files[..<last].last { !paths.contains($0.path) }
            select(next.map { ChangeRow.fileID($0) })
        }
        let before = outcome.changes.count
        outcome.changes.removeAll { paths.contains($0.path) }
        outcome.same += before - outcome.changes.count
        self.outcome = outcome
    }
}

extension AppStore {
    static let folderComparisonCommands: Set<String> = textComparisonCommands.union([
        "git.refresh", "view.unified", "nav.nextFile", "nav.prevFile", "nav.find",
    ])

    /// File ▸ Compare Folders…: two folders compared, in a new window.
    func presentFolderComparison() {
        (NSApp.delegate as? AppDelegate)?.openFolderComparison()
    }

    func chooseComparedFolder(_ side: Side) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L("Choose", "选择")
        panel.message = side == .left ? L("Choose the folder on the left.", "选择左侧的文件夹。") : L("Choose the folder on the right.", "选择右侧的文件夹。")
        panel.directoryURL = folders?.folder(side) ?? folders?.folder(side == .left ? .right : .left)?.deletingLastPathComponent()
        let take = { [weak self] in
            guard let url = panel.url else { return }
            self?.setComparedFolder(url, side)
        }
        guard let window else {
            if panel.runModal() == .OK { take() }
            return
        }
        panel.beginSheetModal(for: window) { if $0 == .OK { take() } }
    }

    func setComparedFolder(_ url: URL, _ side: Side) {
        guard let folders else { return }
        if side == .left { folders.left = url } else { folders.right = url }
        startOver(folders)
    }

    /// Folders dropped on the window: two at once are the two sides, one is the side it was dropped on.
    func dropFolders(_ urls: [URL], on side: Side) {
        guard let folders else { return }
        let dropped = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        guard let first = dropped.first else {
            showToast(L("Drop folders here, not files", "这里请拖入文件夹，不能是文件"))
            return
        }
        if dropped.count > 1 {
            (folders.left, folders.right) = (first, dropped[1])
            startOver(folders)
        } else {
            setComparedFolder(first, side)
        }
    }

    func swapComparedFolders() {
        guard let folders else { return }
        (folders.left, folders.right) = (folders.right, folders.left)
        startOver(folders)
    }

    func toggleIgnoredInFolders() {
        guard let folders else { return }
        folders.includesIgnored.toggle()
        compareFolders()
    }

    private func startOver(_ folders: FolderComparisonModel) {
        folders.outcome = nil
        folders.collapsed = []
        folders.filter = ""
        folders.select(nil)
        viewer.clear()
        compareFolders()
    }

    /// Compares the two folders as they are now; the file picked stays so while it is still in the list.
    func compareFolders() {
        guard let folders else { return }
        folders.task?.cancel()
        folders.progress = nil
        folders.isComparing = false
        guard let left = folders.left, let right = folders.right else { return }
        if left.standardizedFileURL == right.standardizedFileURL {
            showToast(L("Both sides are the same folder", "两侧是同一个文件夹"))
        }
        folders.isComparing = true
        let options = FolderComparison.Options(ignoreWhitespace: settings.ignoreWhitespace, includeIgnored: folders.includesIgnored)
        folders.task = Task { @MainActor [weak self, weak folders] in
            let work = Task.detached(priority: .userInitiated) {
                await FolderComparison.compare(left: left, right: right, options: options) { done, total in
                    Task { @MainActor in
                        if let folders, folders.isComparing, folders.left == left, folders.right == right { folders.progress = (done, total) }
                    }
                }
            }
            let outcome = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, let folders, !Task.isCancelled, let outcome else { return }
            folders.isComparing = false
            folders.progress = nil
            folders.outcome = outcome
            if folders.selectedChange == nil {
                folders.select(folders.files(flat: self.settings.flatList).first.map { ChangeRow.fileID($0) })
            }
            self.viewer.clear()
            self.folderSelectionChanged()
        }
    }

    func stopComparingFolders() { folders?.task?.cancel() }

    func folderSelectionChanged() {
        guard let folders, let left = folders.left, let right = folders.right else { return }
        guard let change = folders.selectedChange else {
            if folders.selectedID == nil { viewer.clear() }
            return
        }
        viewer.open(DiffRequest(root: right, path: change.path, kind: change.kind, source: .folders(left: left), ignoreWhitespace: settings.ignoreWhitespace))
    }

    /// The file `delta` further in the list; nil at either end.
    func folderStepTarget(_ delta: Int) -> FileChange? {
        guard let folders else { return nil }
        let files = folders.files(flat: settings.flatList)
        guard !files.isEmpty else { return nil }
        let at = files.firstIndex { ChangeRow.fileID($0) == folders.selectedID }
        let index = at.map { $0 + delta } ?? (delta > 0 ? 0 : files.count - 1)
        return files.indices.contains(index) ? files[index] : nil
    }

    func stepFolderFile(_ delta: Int) -> Bool {
        guard let folders, let target = folderStepTarget(delta) else { return false }
        // Its folder or its group may be folded away.
        for id in ChangeTree.ancestors(of: target.path, in: folders.collapsed) { folders.collapsed.remove(id) }
        folders.select(ChangeRow.fileID(target))
        folderSelectionChanged()
        return true
    }

    // MARK: Menus

    /// What can be done with a file of the list.
    func addFolderItems(to menu: NSMenu, _ change: FileChange) {
        guard let left = folders?.left, let right = folders?.right else { return }
        addOverwriteItems(to: menu, [change])
        menu.addItem(.separator())
        let sides: [(URL, Bool, String, String)] = [
            (left, change.kind != .added, L("Reveal in Finder (Left)", "在 Finder 中显示左侧的文件"), L("Copy Path (Left)", "复制左侧的路径")),
            (right, change.kind != .deleted, L("Reveal in Finder (Right)", "在 Finder 中显示右侧的文件"), L("Copy Path (Right)", "复制右侧的路径")),
        ]
        for (folder, isThere, reveal, _) in sides where isThere {
            menu.addItem(ClosureMenuItem(reveal) {
                NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent(change.path)])
            })
        }
        menu.addItem(.separator())
        for (folder, isThere, _, copy) in sides where isThere {
            menu.addItem(ClosureMenuItem(copy) { [weak self] in self?.copyPaths([change.path], in: folder) })
        }
        menu.addItem(ClosureMenuItem(L("Copy Relative Path", "复制相对路径")) { [weak self] in self?.copyPaths([change.path]) })
    }

    func folderViewerMenu() -> NSMenu? {
        guard let change = folders?.selectedChange, viewer.request != nil else { return nil }
        let menu = NSMenu()
        let canvas = viewer.container?.canvas
        if canvas?.selectedText() != nil {
            menu.addItem(ClosureMenuItem(L("Copy", "复制")) { [weak canvas] in canvas?.copy(nil) })
        }
        if let hunk = canvas?.contextHunk, viewer.changeText(hunk) != nil {
            menu.addItem(ClosureMenuItem(L("Copy This Change", "复制这一处变更")) { [weak self] in self?.copyChange(hunk) })
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        addFolderItems(to: menu, change)
        return menu
    }
}
