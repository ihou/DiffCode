import AppKit

/// A project narrowed to one folder of its repository, for a large one whose work is in a folder deep inside it. The
/// file tree, the changes, the Log and what is committed are that folder's alone; what changed elsewhere is counted
/// below the changes, a click away. Git knows nothing of it: branches, pull and push, the stash and searches are the
/// whole repository's, and so is everything while a merge or a rebase is in progress.
enum OneFolder {
    /// Whether `path` is somewhere under `folder`.
    static func holds(_ folder: String, _ path: String) -> Bool {
        let folder = folder.utf8, path = path.utf8
        guard path.count > folder.count, path.starts(with: folder) else { return false }
        return path[path.index(path.startIndex, offsetBy: folder.count)] == UInt8(ascii: "/")
    }

    /// Whether a change is in `folder`: a file moved out of it or into it is.
    static func touches(_ folder: String, _ change: FileChange) -> Bool {
        holds(folder, change.path) || change.oldPath.map { holds(folder, $0) } == true
    }

    /// Whether a change is listed with `folder`'s: so is a file in conflict anywhere, as nothing can be committed before
    /// it is resolved.
    static func belongs(_ folder: String, _ change: FileChange) -> Bool {
        touches(folder, change) || change.kind == .conflicted
    }

    /// The files under `folder` that `query` finds, by their paths from there: the way to the folder, which they all
    /// share, tells none of them apart.
    static func rank(query: String, under folder: String, in paths: [String], limit: Int, isCancelled: () -> Bool = { false }) -> [Fuzzy.Ranked] {
        let skipped = folder.utf8.count + 1
        let inside = paths.compactMap { holds(folder, $0) ? String($0.utf8.dropFirst(skipped)) : nil }
        return Fuzzy.rank(query: query, in: inside, limit: limit, isCancelled: isCancelled).map { found in
            Fuzzy.Ranked(path: folder + "/" + found.path, score: found.score, positions: found.positions.map { $0 + skipped })
        }
    }
}

/// The folder a project is narrowed to, and what of the repository's changes is in it.
struct Narrowed: Equatable {
    /// From the repository's top, with slashes: "src/pay". nil: the whole repository.
    var folder: String?
    /// `RepoStatus.changes` and `RepoStatus.split`, those in the folder.
    var changes: [FileChange] = []
    var split: [FileChange] = []
}

extension Project {
    /// The folder the project is narrowed to; nil for the whole repository.
    var onlyFolder: String? { narrowed.folder }

    /// Whether the changes listed are the folder's alone. Not while a merge, a rebase or the like is in progress: that is
    /// the whole repository's, and so is the commit that ends it.
    var narrowsChanges: Bool { narrowed.folder != nil && status.operation == nil }

    /// The changes the list shows: `changes`, those in the folder the project is narrowed to.
    var listed: [FileChange] {
        guard narrowsChanges else { return changes }
        return isStaging ? narrowed.split : narrowed.changes
    }

    /// `changedFiles`, those in the folder the project is narrowed to: each file once, for counting them.
    var listedFiles: [FileChange] { narrowsChanges ? narrowed.changes : changedFiles }

    /// How many changed files the list leaves out, being elsewhere in the repository.
    var leftOut: Int { changedFiles.count - listedFiles.count }

    /// The folder the rows of the changes start at, "" for the repository's top: the way to it, the same for all of them,
    /// is not drawn.
    var listedFrom: String { narrowsChanges ? narrowed.folder ?? "" : "" }

    /// In the staging-area mode, what a commit takes when that is not all that is staged.
    var stagedAlone: [FileChange]? { isStaging && narrowsChanges ? includedChanges : nil }

    /// The folder's history, which the Log then lists: not while it lists a file's, a comparison's or a push's commits.
    var logFolder: HistoryFilter? {
        guard let folder = onlyFolder, history == nil, logRange == nil else { return nil }
        return HistoryFilter(path: folder, isFolder: true)
    }

    /// A commit was asked for with one of its files, in the graph or by an annotated line: from outside the folder the
    /// project is narrowed to, that commit shows whole.
    func askForCommitFile(_ hash: String, _ path: String) {
        wholeCommit = onlyFolder.flatMap { OneFolder.holds($0, path) ? nil : hash }
    }

    /// Of a commit's files, those the Log lists: a folder's history has what changed there. Narrowed to a folder, a commit
    /// that changed nothing in it, as the graph lists too, shows whole.
    func listedInLog<File>(_ files: [File], change: (File) -> FileChange) -> [File] {
        commitLeftOut = 0
        if let history, history.isFolder { return files.filter { history.holds(change($0)) } }
        guard let folder = logFolder, wholeCommit == nil || wholeCommit != selectedCommitID else { return files }
        let inside = files.filter { folder.holds(change($0)) }
        guard !inside.isEmpty else { return files }
        commitLeftOut = files.count - inside.count
        return inside
    }

    /// The folder the rows of a commit's files start at: the one the Log lists the history of, unless the commit shows
    /// whole.
    var commitFilesFrom: String {
        guard let folder = logFolder?.path, commitFiles.allSatisfy({ OneFolder.touches(folder, $0) }) else { return "" }
        return folder
    }

    /// Narrows the project to a folder, or takes it whole again. `AppStore.showOnly` is what the user does.
    func setOnlyFolder(_ folder: String?) {
        narrowed = Narrowed(folder: folder)
        narrow()
    }

    /// Sorts out what is in the folder: the status was read, or the folder picked.
    func narrow() {
        guard let folder = narrowed.folder else { return }
        let fresh = Narrowed(folder: folder, changes: status.changes.filter { OneFolder.belongs(folder, $0) },
                             split: status.split.filter { OneFolder.belongs(folder, $0) })
        // Written only when it is something else, so that the rows made from it are kept.
        if fresh != narrowed { narrowed = fresh }
    }

    /// The folder the files of a comparison are listed from, "" for the repository's top: a stash is applied and dropped
    /// whole, so it is listed whole.
    var comparedFrom: String {
        guard let folder = onlyFolder, let comparison, comparison.stash == nil else { return "" }
        return folder
    }

    /// What a comparison found: its list shows what of it is in the folder, and the rest is kept apart.
    func setCompared(_ files: [FileChange]) {
        let folder = comparedFrom
        let inside = folder.isEmpty ? files : files.filter { OneFolder.belongs(folder, $0) }
        let outside = folder.isEmpty ? [] : files.filter { !OneFolder.belongs(folder, $0) }
        if outside != compareLeftOut { compareLeftOut = outside }
        if inside != compareChanges { compareChanges = inside }
    }

    /// The same again, once the folder is another.
    func narrowComparison() { setCompared(compareLeftOut + compareChanges) }

    func clearCompared() {
        compareChanges = []
        compareLeftOut = []
    }
}

extension AppStore {
    /// The folder kept for a project, as it is put in the list. A window of its own (#27) was asked for a repository, or
    /// what is in it: that is what it shows at first, and what is picked there is that window's alone.
    func applyOnlyFolder(to project: Project) {
        if isMainWindow { project.setOnlyFolder(settings.projectFolders[project.key]) }
    }

    /// Only This Folder: narrows a project to a folder of its repository ("src/pay"). Kept across launches.
    func showOnly(_ folder: String, in project: Project) {
        let folder = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !folder.isEmpty else { return showWholeRepository(project) }
        narrow(project, to: folder)
    }

    /// The whole repository again, with a way back to the folder.
    func showWholeRepository(_ project: Project) {
        guard let folder = project.onlyFolder else { return }
        narrow(project, to: nil)
        // Where one was stays in sight in the tree.
        project.treeExpanded.formUnion(FileTree.ancestors(of: folder + "/x"))
        project.treeSelectedID = TreeRow.directoryID(folder)
        project.treeRevealToken += 1
        showToast(L("Showing the whole repository", "正在显示整个仓库"),
                  action: ToastAction(title: L("Only \(folder)", "只看 \(folder)")) { [weak self, weak project] in
                      if let project { self?.showOnly(folder, in: project) }
                  })
    }

    /// Find Action's Show Whole Repository.
    func showWholeCurrentRepository() {
        if let project = currentProject, project.onlyFolder != nil {
            showWholeRepository(project)
        } else {
            showToast(L("This is the whole repository", "现在显示的就是整个仓库"))
        }
    }

    /// All that the commit in the Log changed, for once: the list of commits stays the folder's.
    func showWholeCommit(in project: Project) {
        project.wholeCommit = project.selectedCommitID
        commitSelectionChanged(project)
    }

    private func narrow(_ project: Project, to folder: String?) {
        guard project.onlyFolder != folder else { return }
        let onScreen = project.id == selectedProjectID
        project.setOnlyFolder(folder)
        project.narrowComparison()
        // What is picked goes when its row does.
        func listed(_ files: [FileChange], _ id: String?) -> String? {
            id.flatMap { id in files.contains { ChangeRow.fileID($0) == id } ? id : nil }
        }
        let kept = listed(project.listed, project.selectedChangeID)
        if project.selectedChangeID != kept { project.selectedChangeID = kept }
        project.selectedChangeIDs = kept.map { [$0] } ?? []
        let compared = listed(project.compareChanges, project.compareSelectedID)
        if project.compareSelectedID != compared { project.compareSelectedID = compared }
        if let folder {
            let shown = { (id: String) in OneFolder.holds(folder, String(id.dropFirst(2))) }
            project.treeSelectedIDs = project.treeSelectedIDs.filter(shown)
            if let id = project.treeSelectedID, !shown(id) { project.treeSelectedID = nil }
        }
        project.updateTreeFilter()
        project.wholeCommit = nil
        // The Log lists the folder's commits, or the branch's again. The history of a file, a comparison's commits and a
        // push's stay as they are.
        if project.history == nil, project.logRange == nil {
            // The commit on screen stays when the folder's history has it, and in the whole one however old it is.
            let picked = { (list: [Commit]) in list.filter { project.selectedCommitIDs.contains($0.hash) } }
            let listed = picked(project.commits)
            project.graphPicks = folder != nil ? [] : listed.isEmpty ? picked(project.graphPicks) : listed
            project.commits = []
            if onScreen, project.tab == .log {
                project.loadLog(reset: true) { [weak self, weak project] in
                    if let project { self?.commitSelectionChanged(project) }
                }
            } else {
                // Read once the Log shows.
                project.graphPicks = []
                project.pickCommit(nil)
                project.selectedCommitFileID = nil
                project.commitFiles = []
                project.commitLeftOut = 0
                project.commitBody = ""
            }
        }
        // Another window's repositories leave what is kept for the user's list alone.
        if isMainWindow {
            settings.projectFolders[project.key] = folder
            settings.save()
        }
        if onScreen { syncViewer() }
    }

    /// Of the repositories found inside a project, those to list: narrowed to a folder, those in it.
    func shown(_ found: [URL], in project: Project) -> [URL] {
        guard let folder = project.onlyFolder else { return found }
        let inside = project.url.appendingPathComponent(folder).projectKey + "/"
        return found.filter { $0.projectKey.hasPrefix(inside) }
    }

    /// Whether the list on top leaves out what is not in the folder its project is narrowed to: it does not while a merge
    /// or the like is in progress, for a stash, and for the commits of a comparison or a push.
    func listIsNarrowed(_ project: Project) -> Bool {
        if showsFilesTab(project) { return true }
        switch project.tab {
        case .changes: return project.comparison.map { $0.stash == nil } ?? project.narrowsChanges
        case .log: return project.logRange == nil
        }
    }

    /// The folders above the one a project is narrowed to, nearest first, and the whole repository.
    func widerFoldersMenu(_ project: Project) -> NSMenu {
        let menu = NSMenu()
        guard let folder = project.onlyFolder else { return menu }
        for parent in FileTree.ancestors(of: folder).reversed() {
            menu.addItem(ClosureMenuItem(L("Only \(parent)", "只看 \(parent)")) { [weak self, weak project] in
                if let project { self?.showOnly(parent, in: project) }
            })
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        menu.addItem(ClosureMenuItem(L("Show Whole Repository", "显示整个仓库")) { [weak self, weak project] in
            if let project { self?.showWholeRepository(project) }
        })
        return menu
    }

    /// Only This Folder, for a folder's row in the changes or in the tree: not for the one that is all there is already.
    func onlyFolderItem(_ folder: String, in project: Project) -> NSMenuItem? {
        guard project.onlyFolder != folder else { return nil }
        return ClosureMenuItem(L("Show Only This Folder", "只看这个文件夹")) { [weak self, weak project] in
            if let project { self?.showOnly(folder, in: project) }
        }
    }

    /// Folders were added (or dropped on the window): a folder inside a repository narrows its project to it, and the
    /// repository's own folder shows it whole. `chosen`: each with the repository it is in and its path there. Two folders
    /// of one repository cannot both be all that shows: then nothing is left out.
    func narrow(toChosen chosen: [(root: URL, path: String)]) {
        for (root, folder) in chosen {
            guard let project = projects.first(where: { $0.key == root.projectKey }) else { continue }
            guard !folder.isEmpty, chosen.filter({ $0.root.projectKey == root.projectKey }).count == 1 else {
                narrow(project, to: nil)
                continue
            }
            showOnly(folder, in: project)
            showToast(L("Showing only \(folder)", "只看 \(folder)"),
                      action: ToastAction(title: L("Show Whole Repository", "显示整个仓库")) { [weak self, weak project] in
                          if let project { self?.showWholeRepository(project) }
                      })
        }
    }

    /// Picks a file in the tree, its folders opened. One outside the folder the project is narrowed to is a click away;
    /// one git ignores is found once the tree is told to list ignored files, which is what revealIncludingIgnored does.
    func locate(_ path: String, in project: Project) {
        if project.revealInTree(path, flash: true) {
            focusTree()
        } else if revealIncludingIgnored(path, in: project, flash: true) {
            if project.treeSelectedID == TreeRow.fileID(path) { focusTree() }
        } else if let folder = project.onlyFolder, !OneFolder.holds(folder, path), project.treeIndex?.paths.contains(path) != false {
            showToast(L("This file is outside \(folder)", "这个文件在 \(folder) 之外"),
                      action: ToastAction(title: L("Show Whole Repository", "显示整个仓库")) { [weak self, weak project] in
                          guard let self, let project else { return }
                          self.showWholeRepository(project)
                          self.locate(path, in: project)
                      })
        } else {
            showToast(L("This file is not in the working tree", "这个文件不在当前工作区里"))
        }
    }
}
