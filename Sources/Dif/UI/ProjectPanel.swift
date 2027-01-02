import SwiftUI

/// Middle column: a project's local changes, its commit log, or with the setting on, its files (#167).
struct ProjectPanel: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(spacing: 0) {
            tabs
            Rectangle().fill(Color.difHairline).frame(height: 1)
            if let folder = project.onlyFolder { OnlyFolderStrip(project: project, folder: folder) }
            switch project.tab {
            case _ where store.showsFilesTab(project):
                FileTreePanel(project: project).id(project.id)
            case .changes:
                if project.comparison != nil { ComparisonList(project: project) } else { ChangesList(project: project) }
            case .log: LogPanel(project: project)
            }
        }
        .background(Color.difPanel)
    }

    /// The top row, level with the window's title bar: the two tabs, then the list's own buttons.
    /// The project's name and branch are in the sidebar; they are not repeated here.
    ///
    /// The column can be narrow, and with the sidebar hidden the traffic lights take part of it: rather than
    /// run under them, the row sheds the buttons that have a shortcut elsewhere, least needed first.
    private var tabs: some View {
        ViewThatFits(in: .horizontal) {
            tabRow(buttons: .all)
            tabRow(buttons: .most)
            tabRow(buttons: .refresh)
            tabRow(buttons: .none)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The leftmost header in the title bar is under the window's traffic lights.
        .padding(.leading, store.isUnderTrafficLights(.list) ? store.trafficLightsRoom : 8)
        .padding(.trailing, 8)
        .frame(height: store.titlebarHeight)
        .clipped()
        .background { if store.isAtTop(.list) { WindowDragArea() } }
    }

    /// `most`: all but the stashes', so that one more button, for the tests and the images, costs no other its place.
    private enum RowButtons { case all, most, refresh, none }

    private func tabRow(buttons: RowButtons) -> some View {
        // Three tabs stand closer, so that the buttons still fit beside them in a list of the usual width.
        let three = store.settings.treeInList
        let files = store.showsFilesTab(project)
        let most = buttons == .all || buttons == .most
        return HStack(spacing: three ? 2 : 4) {
            TabButton(title: L("Changes", "变更"), count: project.comparison != nil ? project.compareChanges.count : project.listedFiles.count,
                      shortcut: store.shortcutLabel("view.changes"), isSelected: project.tab == .changes && !files, tight: three) {
                store.setTab(.changes)
            }
            TabButton(title: L("Log", "历史"), count: nil, shortcut: store.shortcutLabel("view.log"), isSelected: project.tab == .log && !files, tight: three) {
                store.setTab(.log)
            }
            if three {
                TabButton(title: L("Files", "文件"), count: nil, shortcut: store.shortcutLabel("view.files"), isSelected: files, tight: true) {
                    store.focusTree()
                }
            }
            Spacer(minLength: 0)
            if most, project.tab == .changes, !files, project.comparison == nil {
                let canRollback = store.canRollbackSelection(in: project)
                IconButton(symbol: "arrow.uturn.backward", help: store.tip(L("Rollback…", "回滚…"), "git.rollback"), size: 11.5) {
                    store.rollback(store.selectedChanges(in: project).filter(AppStore.canRollback), in: project)
                }
                .disabled(!canRollback)
                .opacity(canRollback ? 1 : 0.35)
            }
            if buttons != .none {
                // The spinner takes the button's place, so nothing shifts while a refresh runs.
                ZStack {
                    IconButton(symbol: "arrow.clockwise", help: store.tip(L("Refresh", "刷新"), "git.refresh"), size: 11.5) { store.refreshCurrent() }
                        .opacity(project.isRefreshing ? 0 : 1)
                    if project.isRefreshing {
                        ProgressView().controlSize(.small).scaleEffect(0.6).allowsHitTesting(false)
                    }
                }
            }
            // Below a docked graph the Log leaves the list of commits to it (#179), and has it here for the older ones.
            if buttons != .none, project.tab == .log, !files, store.graphHasLog(project) {
                let listed = store.settings.logListWithGraph
                IconButton(symbol: "list.bullet.rectangle",
                           help: listed ? L("Hide the list of commits: pick them in the Git graph", "收起提交列表：在 Git 树里选提交")
                                        : L("List the commits here too, older ones included", "在这里也列出提交，包括更早的"),
                           isActive: listed, size: 12) { store.toggleLogListWithGraph() }
            }
            if buttons == .all, project.tab == .changes, !files {
                IconButton(symbol: "tray.full", help: L("Stashes…", "Stash 列表…"), size: 11.5) { store.showStashes() }
            }
            if most, !files, project.showsMixedFiles, project.tab == .changes || store.settings.logDetails != .message {
                FilesApartButton()
            }
            if most, !files { FlatListButton() }
            // With the viewer hidden, the layout button comes here when this header is the top right one (#43).
            if store.hostsSwitches(.list) {
                LayoutSwitches()
            }
        }
    }
}

/// Sets the tests and the images of the lists apart, or puts them back among the other files: beside a list that has both.
struct FilesApartButton: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let isOn = store.settings.filesApart
        IconButton(symbol: "testtube.2", help: isOn ? L("Put tests and images back among the other files", "测试和图片放回其他文件之间")
                                                    : L("Group tests and images separately, folded", "测试和图片单独分组并折叠"),
                   isActive: isOn, size: 11.5) { store.toggleFilesApart() }
            .pointedOut(as: .filesApart)
    }
}

/// The filter field over a list of changed files, with the button that folds the list's folders beside it, as over the
/// file tree, and other buttons.
struct FilterRow<Buttons: View>: View {
    @Binding var files: String
    var foldAll: FoldAll?
    var fold: () -> Void
    @ViewBuilder var buttons: Buttons

    var body: some View {
        HStack(spacing: 4) {
            FilterField(files: $files, trailingPadding: 0)
            // Level with the field, which sits lower in its own padding.
            HStack(spacing: 4) {
                if let foldAll { FoldAllButton(all: foldAll, action: fold) }
                buttons
            }
            .padding(.top, 6)
        }
        .padding(.trailing, foldAll == nil && Buttons.self == EmptyView.self ? 4 : 6)
    }
}

extension FilterRow where Buttons == EmptyView {
    init(files: Binding<String>, foldAll: FoldAll?, fold: @escaping () -> Void) {
        self.init(files: files, foldAll: foldAll, fold: fold) { EmptyView() }
    }
}

/// Folds every folder of the list under it, or opens them all again.
struct FoldAllButton: View {
    var all: FoldAll
    var action: () -> Void

    var body: some View {
        if all == .fold {
            IconButton(symbol: "arrow.down.and.line.horizontal.and.arrow.up", help: L("Collapse All", "全部折叠"), size: 11, action: action)
        } else {
            IconButton(symbol: "arrow.up.and.line.horizontal.and.arrow.down", help: L("Expand All", "全部展开"), size: 11, action: action)
        }
    }
}

/// Leaves the marked files alone in the list under it (#221), or brings the others back: beside a list that has some.
struct OnlyMarkedButton: View {
    var isOn: Bool
    var action: () -> Void

    var body: some View {
        IconButton(symbol: isOn ? "flag.fill" : "flag", help: isOn ? L("Show All Files", "显示所有文件") : L("Show Only Flagged Files", "只看标记的文件"),
                   isActive: isOn, size: 11, action: action)
    }
}

/// Beside the name of a file the user marked (#221).
struct MarkFlag: View {
    var body: some View {
        Image(systemName: "flag.fill").font(.ui(size: 9)).foregroundStyle(Color.difWarning)
            .help(L("Flagged", "已标记"))
    }
}

/// Tree or flat, for every list of changed files.
struct FlatListButton: View {
    var isEnabled = true
    @Environment(AppStore.self) private var store

    var body: some View {
        IconButton(symbol: store.settings.flatList ? "list.bullet" : "list.bullet.indent",
                   help: L("Toggle Tree / Flat List", "切换 目录树 / 平铺列表"), size: 12, isEnabled: isEnabled) { store.toggleFlatList() }
    }
}

struct TabButton: View {
    var title: String
    var count: Int?
    var shortcut: String
    var isSelected: Bool
    /// Less room beside its title.
    var tight = false
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.ui(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(isSelected ? Color.difAccent : Color.difText3)
                }
            }
            .foregroundStyle(isSelected ? Color.difText : Color.difText2)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, tight ? 7 : 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Color.difChip : (hovering ? Color.difHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(shortcut.isEmpty ? title : "\(title) (\(shortcut))")
    }
}

// MARK: - Local changes

struct ChangesList: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        let from = project.listedFrom
        let listing = store.changesListing(project)
        let rows = listing.rows
        // Read here, so that a tick changing draws the rows again: each works its own out when it comes on screen.
        let _ = (project.commitOverrides, project.excludedLines)
        let marks = project.marks, onlyMarked = project.showsOnlyMarked
        let across = store.layoutListAcross
        GeometryReader { proxy in
        VStack(spacing: 0) {
            // Conflicts without an operation: a stash brought back, or a squashed merge.
            if project.status.operation != nil || project.status.conflictCount > 0 {
                OperationBanner(project: project, operation: project.status.operation)
            }
            if project.status.operation == nil, project.status.upstream != nil, project.status.ahead > 0 || project.status.behind > 0 {
                SyncBar(project: project)
            }
            // Across the window (#43), the commit box stands beside the files rather than under them.
            let stack = across ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            stack {
            VStack(spacing: 0) {
            // With a file marked, for the button beside it, however few they are.
            if project.listed.count > 8 || !project.filter.isEmpty || project.listsMarkedFiles {
                FilterRow(files: $project.filter, foldAll: listing.foldAll, fold: { store.foldOrOpenAll(in: project) }) {
                    if project.listsMarkedFiles { OnlyMarkedButton(isOn: onlyMarked) { store.showOnlyMarked(!onlyMarked, in: project) } }
                }
            }
            if let message = project.errorMessage, project.listed.isEmpty {
                EmptyListState(symbol: "exclamationmark.triangle", title: L("Could not read repository", "无法读取仓库"), detail: message)
            } else if project.listed.isEmpty {
                if project.hasLoaded {
                    EmptyListState(symbol: "checkmark.seal", title: project.narrowsChanges ? L("No changes in this folder", "这个文件夹里没有改动")
                                                                                           : L("Working tree clean", "工作区很干净"),
                                   detail: { let keys = store.shortcutLabel("view.log"); return keys.isEmpty ? L("Nothing to compare.", "没有改动。") : L("Nothing to compare. Press \(keys) to browse history.", "没有改动。按 \(keys) 查看提交历史。") }())
                } else {
                    Spacer()
                }
            } else if rows.isEmpty {
                EmptyListState(noFileMatches: project.fileFilter)
            } else {
                KeyboardList(rows: rows,
                             selection: Binding(get: { project.selectedChangeID }, set: { id in
                                 project.selectedChangeID = id
                                 store.pickedInChanges(project)
                             }),
                             multiSelection: $project.selectedChangeIDs,
                             focusToken: store.listFocusToken,
                             holdsPlace: project.id,
                             onKey: { event, row in handleKey(event, row, rows) },
                             onDoubleClick: { row in
                                 // A file's row: its tab is kept open (#120), and the diff takes the keyboard.
                                 if row.file != nil { store.pinPreview(); store.focusViewer() } else { toggle(row) }
                             },
                             menu: { row in rowMenu(row) },
                             dragURLs: { row in project.existingURLs(store.editTargets(for: row, in: project)) }) { row, _, _ in
                    ChangeRowView(row: row, directoriesFrom: store.settings.flatList ? from : nil, inclusion: inclusion(row, listing),
                                  staging: project.isStaging, onToggleInclusion: { toggleInclusion(row) }, isMarked: row.isMarked(marks)) { toggle(row) }
                }
            }
            if project.leftOut > 0 {
                let count = project.leftOut
                LeftOutRow(text: count == 1 ? L("1 more change outside this folder", "这个文件夹之外还有 1 个改动")
                                            : L("\(count) more changes outside this folder", "这个文件夹之外还有 \(count) 个改动"),
                           help: L("Show Whole Repository", "显示整个仓库")) { store.showWholeRepository(project) }
            }
            }
            if !project.listed.isEmpty || project.amend {
                CommitPanel(project: project, columnHeight: proxy.size.height, across: across, rowWidth: proxy.size.width)
            }
            }
        }
        }
        .onChange(of: project.selectedChangeID) { _, _ in store.changeSelectionChanged(project) }
    }

    private func toggle(_ row: ChangeRow) {
        guard row.file == nil else { return }
        project.fold(row.id, row.isExpanded, in: \.collapsed, filter: project.fileFilter)
    }

    /// A row's tick: a file's own, or for a folder or group whether all, some or none of the files under it go in.
    private func inclusion(_ row: ChangeRow, _ listing: ChangeListing) -> Inclusion {
        if let file = row.file { return project.inclusion(file) }
        return listing.files[0].inclusion(of: row.id, file: project.inclusion)
    }

    private func toggleInclusion(_ row: ChangeRow) {
        let files = ChangeTree.files(for: [row.id], in: store.visibleChanges(in: project), headers: project.changesApart.headers)
        guard !files.isEmpty else { return }
        // A partly ticked file or folder becomes wholly ticked, as a mixed checkbox does.
        project.setIncluded(!files.allSatisfy { project.inclusion($0) == .on }, files)
    }

    private func handleKey(_ event: NSEvent, _ row: ChangeRow?, _ rows: [ChangeRow]) -> Bool {
        switch event.keyCode {
        case 123: // ← collapse, or move to the parent row
            guard let row else { return true }
            if row.file == nil, row.isExpanded {
                toggle(row)
            } else if let index = rows.firstIndex(where: { $0.id == row.id }),
                      let parent = rows[..<index].last(where: { $0.depth < row.depth }) {
                project.selectedChangeID = parent.id
            }
            return true
        case 124: // → expand
            if let row, !row.isExpanded { toggle(row) }
            return true
        case 36, 76: // ↩
            if let row, row.file == nil { toggle(row) } else { store.focusViewer() }
            return true
        case 53:
            if !project.filter.isEmpty { project.filter = ""; return true }
            if project.showsOnlyMarked { store.showOnlyMarked(false, in: project); return true }
            if project.showsOnlyConflicts { store.showOnlyConflicts(false, in: project); return true }
            return false
        case 51, 117: // ⌫ and ⌦: new files go to the Trash
            store.deleteInContext()
            return true
        case 49: // Space ticks or unticks the selection for the commit, as in the IDE
            store.toggleIncludedSelection(in: project)
            return true
        default:
            return false
        }
    }

    /// "Add to .gitignore" and "Add to .git/info/exclude" for the untracked files and folders the menu applies to.
    private func addIgnoreItems(_ row: ChangeRow, to menu: NSMenu) {
        let targets = store.ignoreTargets(for: row, in: project)
        guard !targets.isEmpty else { return }
        store.addIgnoreItems(targets, in: project, to: menu)
        menu.addItem(.separator())
    }

    /// "Rollback…" and "Delete…" for whatever the menu applies to: the selection if the row is in it, else the row.
    private func addEditItems(_ row: ChangeRow, to menu: NSMenu) {
        let targets = store.editTargets(for: row, in: project)
        let rollback = targets.filter(AppStore.canRollback)
        let delete = targets.filter(AppStore.canDelete)
        if !rollback.isEmpty {
            menu.addItem(ClosureMenuItem(rollback.count == 1 ? L("Rollback…", "回滚…")
                                                             : L("Rollback \(rollback.count) Files…", "回滚 \(rollback.count) 个文件…")) {
                store.rollback(rollback, in: project)
            })
        }
        if !delete.isEmpty {
            menu.addItem(ClosureMenuItem(delete.count == 1 ? L("Delete…", "删除…")
                                                           : L("Delete \(delete.count) Files…", "删除 \(delete.count) 个文件…")) {
                store.delete(delete, in: project)
            })
        }
        if !rollback.isEmpty || !delete.isEmpty { menu.addItem(.separator()) }
    }

    /// "Flag" (#221) for the files the menu applies to, each once where the staging-area mode lists both its halves.
    private func addMarkItems(_ row: ChangeRow, to menu: NSMenu) {
        store.addMarkItems(to: menu, Array(Set(store.editTargets(for: row, in: project).map(\.path))), in: project)
    }

    /// "Create Patch…" and "Copy as Patch" (#141) for whatever the menu applies to.
    private func addPatchItems(_ row: ChangeRow, to menu: NSMenu) {
        let source = AppStore.PatchSource.changes(store.editTargets(for: row, in: project))
        guard source.count > 0 else { return }
        store.addPatchItems(to: menu, source, in: project)
        menu.addItem(.separator())
    }

    /// Taking one side of a conflict whole. Where a side has no such file, its item says what comes of it.
    private func addSideItems(_ file: FileChange, to menu: NSMenu) {
        for (side, title) in [(ConflictSide.ours, L("Keep HEAD’s Version", "保留 HEAD 的版本")),
                              (ConflictSide.theirs, L("Take Incoming Version", "采用传入的版本"))] {
            let deletes = file.conflict.map { !$0.has(side) } ?? false
            menu.addItem(ClosureMenuItem(deletes ? title + L(" (Deletes the File)", "（会删除文件）") : title) {
                store.takeSide(side, path: file.path, in: project)
            })
        }
        menu.addItem(.separator())
    }

    /// Built on the right-click (see `KeyboardList.menu`), rather than a SwiftUI menu kept on every row.
    private func rowMenu(_ row: ChangeRow) -> NSMenu {
        let menu = NSMenu()
        if let file = row.file, file.kind == .conflicted {
            menu.addItem(ClosureMenuItem(L("Resolve…", "解决冲突…")) {
                project.selectedChangeID = row.id
                store.focusViewer()
            })
            menu.addItem(ClosureMenuItem(L("Mark as Resolved", "标记为已解决")) { store.markResolved(file.path, in: project) })
            menu.addItem(.separator())
            addSideItems(file, to: menu)
            addMarkItems(row, to: menu)
            store.addOpenInEditorItem(to: menu, root: project.url, path: file.path)
            if !project.isRemote {
                menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([project.url.appendingPathComponent(file.path)])
                })
            }
            store.addCopyPathItems(to: menu, paths: [file.path], in: project.url)
            return menu
        }
        if let file = row.file {
            menu.addItem(ClosureMenuItem(L("Show Diff", "查看差异")) {
                project.selectedChangeID = row.id
                store.focusViewer()
            })
            if file.kind != .untracked, file.kind != .added {
                menu.addItem(ClosureMenuItem(L("Show History", "查看历史")) { store.showHistory(path: file.path, in: project) })
            }
            store.addCodexItem(to: menu, path: file.path, in: project)
            addMarkItems(row, to: menu)
            menu.addItem(.separator())
            // Added since it was in conflict, which git takes for resolved: until the merge is done, that can be changed.
            if file.conflict != nil { addSideItems(file, to: menu) }
            addEditItems(row, to: menu)
            addIgnoreItems(row, to: menu)
            addPatchItems(row, to: menu)
            store.addOpenInEditorItem(to: menu, root: project.url, path: file.path)
            if !project.isRemote {
                menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([project.url.appendingPathComponent(file.path)])
                })
            }
            store.addCopyPathItems(to: menu, paths: [file.path], in: project.url)
        } else {
            addEditItems(row, to: menu)
            addIgnoreItems(row, to: menu)
            addPatchItems(row, to: menu)
            menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开")) { toggle(row) })
            menu.addItem(ClosureMenuItem(L("Collapse All", "全部折叠")) { store.foldOrOpenAll(in: project, .fold) })
            menu.addItem(ClosureMenuItem(L("Expand All", "全部展开")) { project.unfoldAll(in: \.collapsed) })
            if let item = store.newFilesItem(for: row.id) {
                menu.addItem(.separator())
                menu.addItem(item)
            }
            if let folder = row.folder, let only = store.onlyFolderItem(folder, in: project) {
                menu.addItem(.separator())
                menu.addItem(only)
            }
        }
        return menu
    }
}

/// How far the branch is from its upstream, at the top of the Changes list (#35) and of the Log (#61): commits to push,
/// commits to pull (as of the last fetch), and the buttons for each. Shown only while there is something to do. Pull is
/// there whenever the bar is: whether there is something to pull, only a fetch can tell (#171).
private struct SyncBar: View {
    let project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        let ahead = project.status.ahead, behind = project.status.behind
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(Color.difText3)
            // "↑2 to push  ↓1 to pull", then the upstream as far as there is room.
            HStack(spacing: 8) {
                if ahead > 0 {
                    Text(L("↑\(ahead) to push", "↑\(ahead) 待推送")).font(.ui(size: 11.5, weight: .semibold)).foregroundStyle(Color.difText)
                        .fixedSize()
                }
                if behind > 0 {
                    Text(L("↓\(behind) to pull", "↓\(behind) 待拉取")).font(.ui(size: 11.5, weight: .semibold)).foregroundStyle(Color.difText)
                        .fixedSize()
                }
                Text(project.status.upstream ?? "")
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            // Ahead of the spacer, so the upstream shows as far as there is room.
            .layoutPriority(1)
            .help(L("Compared with \(project.status.upstream ?? "") as of the last fetch", "与 \(project.status.upstream ?? "") 比较，以上次获取为准"))
            Spacer(minLength: 4)
            BannerButton(title: L("Pull", "拉取"), prominent: ahead == 0) { store.pull(in: project) }
                .fixedSize()
                .disabled(project.activity != nil)
                .help(behind == 0 ? L("Fetches, and pulls what is new", "先获取，有新提交就拉取") : "")
            if ahead > 0 {
                BannerButton(title: L("Push", "推送"), prominent: true) { store.pushFromPanel(in: project) }
                    .fixedSize()
                    .disabled(project.activity != nil)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difChip))
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

}

/// Over the Changes list while git is in the middle of a merge or rebase, or files are in conflict without one: how many
/// still are, those alone in the list (#195), and the way out either side (Continue, or Abort back to the start).
private struct OperationBanner: View {
    let project: Project
    let operation: RepoOperation?
    @Environment(AppStore.self) private var store

    var body: some View {
        let conflicts = project.status.conflictCount
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 8) {
                icon(conflicts)
                VStack(alignment: .leading, spacing: 2) {
                    Text(operation?.title ?? L("Unresolved conflicts", "有冲突没有解决"))
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difText)
                    Text(detail(conflicts))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if let operation, operation != .merge {
                    BannerButton(title: L("Continue", "继续"), prominent: true) { store.continueOperation(in: project) }
                        .disabled(conflicts > 0 || project.activity != nil)
                        .opacity(conflicts > 0 ? 0.45 : 1)
                    BannerButton(title: L("Skip", "跳过"), prominent: false) { store.skipOperation(in: project) }
                        .disabled(project.activity != nil)
                        .help(L("Leave out the commit it stopped at, and go on", "略过停下的这个提交，继续后面的"))
                }
                if operation != nil {
                    BannerButton(title: L("Abort", "中止"), prominent: false) { store.abortOperation(in: project) }
                        .disabled(project.activity != nil)
                }
            }
            // On a line of its own, which the buttons leave no room for beside them.
            if conflicts > 0, conflicts < project.listed.count {
                let only = project.showsOnlyConflicts, count = project.listedFiles.count
                HStack(spacing: 8) {
                    icon(conflicts).hidden()
                    BannerLink(title: only ? L("Show all \(count) files", "显示全部 \(count) 个文件") : L("Show only conflicts", "只看冲突")) {
                        store.showOnlyConflicts(!only, in: project)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill((conflicts > 0 ? Color.orange : Color.difAdded).opacity(0.13)))
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

    private func icon(_ conflicts: Int) -> some View {
        Image(systemName: conflicts > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
            .font(.ui(size: 12, weight: .semibold))
            .foregroundStyle(conflicts > 0 ? Color.orange : Color.difAdded)
    }

    private func detail(_ conflicts: Int) -> String {
        if conflicts > 0 {
            return conflicts == 1 ? L("1 file in conflict · open it to pick a side", "1 个文件有冲突 · 打开它选择保留哪一边")
                                  : L("\(conflicts) files in conflict · open each to pick a side", "\(conflicts) 个文件有冲突 · 逐个打开选择保留哪一边")
        }
        return operation == .merge ? L("All resolved · commit to finish the merge", "冲突已全部解决 · 提交即可完成合并")
                                   : L("All resolved · continue", "冲突已全部解决 · 可以继续")
    }
}

/// Words in a banner that do something, below what it says.
private struct BannerLink: View {
    var title: String
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.ui(size: 10.5, weight: .medium))
                .foregroundStyle(Color.difAccent)
                .underline(hovering)
                .lineLimit(1)
                .padding(.vertical, 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct BannerButton: View {
    var title: String
    var prominent: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(prominent ? Color.difOnAccent : Color.difText)
                .padding(.horizontal, 9)
                .frame(height: UI.s(22))
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(prominent ? Color.difAccent.opacity(hovering ? 0.85 : 1) : Color.difText.opacity(hovering ? 0.16 : 0.09)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A filter the list is under, with ✕ to drop it: the branch the Log lists, or the file whose history it lists.
struct FilterChip: View {
    var symbol: String
    var text: String
    var help: String
    var clearHelp: String
    var onClear: () -> Void

    var body: some View {
        Chip(symbol: symbol, text: text, help: help, clearHelp: clearHelp, onClear: onClear)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, 4)
    }
}

/// The chip itself.
private struct Chip: View {
    var symbol: String
    var text: String
    var help: String
    var clearHelp: String
    /// In the list's own greys, as what it says does not go for the list on top.
    var idle = false
    var onPick: (() -> Void)?
    var onClear: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.ui(size: 9.5, weight: .semibold))
            Text(text).font(.ui(size: 11.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            Button(action: onClear) {
                Image(systemName: "xmark").font(.ui(size: 8, weight: .bold)).padding(3).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(clearHelp)
        }
        .foregroundStyle(idle ? Color.difText2 : Color.difAccent)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(idle ? Color.difChip : Color.difSelection))
        .contentShape(Capsule())
        .onTapGesture { onPick?() }
        .help(help)
    }
}

/// Under the tabs, the folder the project is narrowed to: a click has the folders around it, ✕ shows the whole repository.
/// Beside it, that the list on top is not narrowed.
private struct OnlyFolderStrip: View {
    let project: Project
    let folder: String
    @Environment(AppStore.self) private var store

    var body: some View {
        let narrowed = store.listIsNarrowed(project)
        let why = L("A merge or rebase in progress, a stash, and the commits of a comparison or a push are the whole repository's",
                    "正在进行的合并或变基、Stash，以及比较和推送的提交，都是整个仓库的")
        HStack(spacing: 8) {
            Chip(symbol: "folder", text: L("Only \(folder)", "只看 \(folder)"), help: narrowed ? folder : folder + "\n" + why,
                 clearHelp: L("Show Whole Repository", "显示整个仓库"), idle: !narrowed,
                 onPick: { popUpAtPointer(store.widerFoldersMenu(project)) }) { store.showWholeRepository(project) }
            if !narrowed {
                Text(L("The whole repository's here", "这里显示的是整个仓库"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .help(why)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .frame(height: UI.s(30))
    }
}

/// Below a list that leaves out what is not in the folder its project is narrowed to: how much there is, which a click
/// shows with the rest.
private struct LeftOutRow: View {
    var text: String
    var help: String
    var action: () -> Void
    @State private var hovering = false

    static var height: CGFloat { UI.s(28) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(text).font(.ui(size: 11.5)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.ui(size: 8.5, weight: .bold))
            }
            .foregroundStyle(hovering ? Color.difText : Color.difText2)
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(hovering ? Color.difHover : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(height: Self.height)
        .overlay(alignment: .top) { Rectangle().fill(Color.difHairline).frame(height: 1) }
        .onHover { hovering = $0 }
        .help(help)
    }
}

// MARK: - Comparison

/// The Changes tab while it compares the working tree with another commit or branch: every file that differs from
/// it, committed since or not. Nothing here rolls back or commits; ✕ goes back to the local changes.
struct ComparisonList: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        let from = project.comparedFrom, leftOut = project.compareLeftOut.count
        let listing = store.comparedListing(project), rows = listing.rows
        VStack(spacing: 0) {
            if let comparison = project.comparison {
                if let stash = comparison.stash {
                    StashBanner(entry: stash, project: project)
                } else {
                    ComparisonBanner(comparison: comparison, project: project) { store.endComparison() }
                }
            }
            // With the button for the authors there, the field costs no room.
            let hasAuthors = project.offersComparedAuthors && !project.compareChanges.isEmpty
            let marks = project.marks, onlyMarked = project.showsOnlyMarked
            if project.compareChanges.count > 8 || !project.filter.isEmpty || hasAuthors || project.listsMarkedFiles {
                FilterRow(files: $project.filter, foldAll: listing.foldAll, fold: { store.foldOrOpenAll(in: project) }) {
                    if hasAuthors {
                        IconButton(symbol: project.compareAuthor == nil ? "person" : "person.fill",
                                   help: L("Show only the files one person changed", "只看某个人改过的文件"), isActive: project.compareAuthor != nil, size: 11.5) {
                            store.askWhoChanged(in: project)
                            popUpAtPointer(LogAuthorMenu.menu(comparedIn: project) { store.showCompared(by: $0, in: project) })
                        }
                    }
                    if project.listsMarkedFiles { OnlyMarkedButton(isOn: onlyMarked) { store.showOnlyMarked(!onlyMarked, in: project) } }
                }
            }
            if let author = project.compareAuthor {
                // ✕ lists everyone's files again.
                let isMe = project.meInComparison.map { project.compareWho?.isSame(author, $0) == true } ?? false
                FilterChip(symbol: "person", text: isMe ? L("Changed by me", "我改过的文件") : L("Changed by \(author.label)", "\(author.label) 改过的文件"),
                           help: (author.email.isEmpty ? author.name : "\(author.name) <\(author.email)>") + "\n"
                               + L("The files of their commits, and of commits that name them as a co-author. Others may have changed the same files.",
                                   "此人的提交改过的文件，提交说明里写为共同作者的也算。文件里可能也有别人的改动。"),
                           clearHelp: L("Everyone's files", "所有人的文件")) { store.showCompared(by: nil, in: project) }
            }
            if project.compareChanges.isEmpty {
                if project.isLoadingCompare {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                } else if let error = project.compareError {
                    EmptyListState(symbol: "exclamationmark.triangle", title: error, detail: "")
                } else {
                    EmptyListState(symbol: "equal.circle", title: L("No differences", "没有差异"),
                                   detail: leftOut > 0 ? L("No file differs in this folder.", "这个文件夹里的文件都相同。") : project.comparison?.sameText ?? "")
                }
            } else if rows.isEmpty {
                EmptyListState(noFileMatches: project.fileFilter)
            } else {
                KeyboardList(rows: rows,
                             selection: Binding(get: { project.compareSelectedID }, set: { id in
                                 project.compareSelectedID = id
                                 store.pickedInChanges(project)
                             }),
                             focusToken: store.listFocusToken,
                             onKey: { event, row in handleKey(event, row, rows) },
                             onDoubleClick: { row in
                                 // A file's row: its tab is kept open (#120), and the diff takes the keyboard.
                                 if row.file != nil { store.pinPreview(); store.focusViewer() } else { toggle(row) }
                             },
                             menu: { row in menu(row) },
                             dragURLs: { row in
                                 // Only a comparison with the working tree has its files on disk.
                                 guard project.comparison?.head == nil else { return [] }
                                 return project.existingURLs(row.file.map { [$0] } ?? [])
                             }) { row, _, _ in
                    ChangeRowView(row: row, directoriesFrom: store.settings.flatList ? from : nil, isMarked: row.isMarked(marks)) { toggle(row) }
                }
            }
            if leftOut > 0 {
                LeftOutRow(text: leftOut == 1 ? L("1 more file differs outside this folder", "这个文件夹之外还有 1 个文件不同")
                                              : L("\(leftOut) more files differ outside this folder", "这个文件夹之外还有 \(leftOut) 个文件不同"),
                           help: L("Show Whole Repository", "显示整个仓库")) { store.showWholeRepository(project) }
            }
        }
        .onChange(of: project.compareSelectedID) { _, _ in store.compareSelectionChanged(project) }
    }

    private func toggle(_ row: ChangeRow) {
        guard row.file == nil else { return }
        project.fold(row.id, row.isExpanded, in: \.compareCollapsed, filter: project.fileFilter)
    }

    private func handleKey(_ event: NSEvent, _ row: ChangeRow?, _ rows: [ChangeRow]) -> Bool {
        switch event.keyCode {
        case 123: // ← collapse, or move to the parent row
            guard let row else { return true }
            if row.file == nil, row.isExpanded {
                toggle(row)
            } else if let index = rows.firstIndex(where: { $0.id == row.id }),
                      let parent = rows[..<index].last(where: { $0.depth < row.depth }) {
                project.compareSelectedID = parent.id
            }
            return true
        case 124: // → expand
            if let row, !row.isExpanded { toggle(row) }
            return true
        case 36, 76: // ↩
            if let row, row.file == nil { toggle(row) } else { store.focusViewer() }
            return true
        case 53:
            if !project.filter.isEmpty { project.filter = ""; return true }
            if project.showsOnlyMarked { store.showOnlyMarked(false, in: project); return true }
            if project.compareAuthor != nil { store.showCompared(by: nil, in: project); return true }
            return false
        default:
            return false
        }
    }

    private func menu(_ row: ChangeRow) -> NSMenu? {
        let menu = NSMenu()
        guard let file = row.file else {
            menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开")) { toggle(row) })
            menu.addItem(ClosureMenuItem(L("Collapse All", "全部折叠")) { store.foldOrOpenAll(in: project, .fold) })
            menu.addItem(ClosureMenuItem(L("Expand All", "全部展开")) { project.unfoldAll(in: \.compareCollapsed) })
            return menu
        }
        menu.addItem(ClosureMenuItem(L("Show Diff", "查看差异")) {
            project.compareSelectedID = row.id
            store.focusViewer()
        })
        if file.kind != .untracked {
            menu.addItem(ClosureMenuItem(L("Show History", "查看历史")) { store.showHistory(path: file.path, in: project) })
        }
        store.addCodexItem(to: menu, path: file.path, in: project)
        store.addMarkItems(to: menu, [file.path], in: project)
        menu.addItem(.separator())
        store.addOpenInEditorItem(to: menu, root: project.url, path: file.path)
        if !project.isRemote {
            menu.addItem(ClosureMenuItem(L("Reveal in Finder", "在 Finder 中显示")) {
                NSWorkspace.shared.activateFileViewerSelecting([project.url.appendingPathComponent(file.path)])
            })
        }
        store.addCopyPathItems(to: menu, paths: [file.path], in: project.url)
        return menu
    }
}

private extension Comparison {
    /// Said where nothing differs.
    var sameText: String {
        guard let other else {
            return forkPoint ? L("Nothing has changed since forking from \(title).", "自与 \(title) 分叉以来没有改动。")
                             : L("The working tree is the same as \(title).", "工作区与 \(title) 完全相同。")
        }
        return forkPoint ? L("Nothing has changed on \(other.title) since it forked from \(title).", "\(other.title) 自与 \(title) 分叉以来没有改动。")
                         : L("\(title) and \(other.title) have the same files.", "\(title) 与 \(other.title) 的文件完全相同。")
    }
}

/// What the Changes tab compares with, over its list.
private struct ComparisonBanner: View {
    var comparison: Comparison
    var project: Project
    var onClose: () -> Void
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            // Between two commits or branches, the arrows change which is on the left.
            if comparison.other != nil {
                SwapSidesButton { store.swapComparison(in: project) }
            } else {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.ui(size: 10.5, weight: .semibold))
                    .padding(.top, 2)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                // The commits each side has and the other does not (#37), shown in the Log on a click.
                if let sides = project.comparisonSides, let counts = project.compareCounts {
                    ComparisonCountPills(sides: sides, counts: counts, picked: nil) { store.showComparisonCommits(newerSide: $0, in: project) }
                        .padding(.top, 3)
                }
            }
            Spacer(minLength: 4)
            Button(action: onClose) {
                Image(systemName: "xmark").font(.ui(size: 9, weight: .bold)).foregroundStyle(Color.difText2)
                    .padding(4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Stop comparing · back to the local changes", "退出比较 · 回到本地变更"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difSelection))
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .help(comparison.other.map { "\(comparison.base)\n\($0.hash)" } ?? comparison.base)
    }

    private var detail: String {
        let base = String(comparison.base.prefix(7))
        guard let other = comparison.other else { return L("\(base) → working tree, commits included", "\(base) → 工作区，含其间的提交") }
        let head = String(other.hash.prefix(7))
        // With commits of its own on the left, the difference is not only what those on the right changed.
        return comparison.forkPoint || project.compareCounts?.older == 0
            ? L("\(base) → \(head), what the later commits changed", "\(base) → \(head)，其间提交的全部改动")
            : L("\(base) → \(head), all that differs", "\(base) → \(head)，两边的全部差异")
    }

    private var headline: String {
        if let other = comparison.other {
            return comparison.forkPoint
                ? L("\(other.title) since forking from \(comparison.title)", "\(other.title) 自与 \(comparison.title) 分叉以来")
                : L("Comparing \(comparison.title) with \(other.title)", "比较 \(comparison.title) 与 \(other.title)")
        }
        return comparison.forkPoint ? L("Since forking from \(comparison.title)", "自从与 \(comparison.title) 分叉以来")
                                    : L("Compared with \(comparison.title)", "与 \(comparison.title) 比较")
    }
}

/// The arrows of a comparison's bar, which swap its two sides.
private struct SwapSidesButton: View {
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.difAccent)
                .padding(3)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(hovering ? Color.difHover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(-3)
        .padding(.top, 2)
        .onHover { hovering = $0 }
        .help(L("Swap the two sides", "交换两边"))
    }
}

/// "↑5 only on feature  ↓3 only on main": how many commits each side of a comparison has that the other does not
/// (#37). A click lists that side's in the Log; `picked` is the side the Log lists, if it does.
struct ComparisonCountPills: View {
    var sides: (newer: String, older: String)
    var counts: CompareCounts
    var picked: Bool?
    var onPick: (Bool) -> Void

    var body: some View {
        // Beside each other, or one below the other where they do not fit whole.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                pill(newer: true).fixedSize()
                pill(newer: false).fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                pill(newer: true)
                pill(newer: false)
            }
        }
    }

    private func pill(newer: Bool) -> some View {
        let isPicked = picked == newer
        let count = newer ? counts.newer : counts.older
        let (title, other) = newer ? (sides.newer, sides.older) : (sides.older, sides.newer)
        let text = newer ? L("↑\(count) only on \(title)", "↑\(count) 只在 \(title) 上") : L("↓\(count) only on \(title)", "↓\(count) 只在 \(title) 上")
        return Button { onPick(newer) } label: {
            Text(text)
                .font(.ui(size: 11, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(isPicked ? Color.difOnAccent : (count == 0 ? Color.difText3 : Color.difAccent))
                .padding(.horizontal, 7)
                .frame(height: UI.s(20))
                .background(Capsule().fill(isPicked ? Color.difAccent : Color.difWindow.opacity(0.7)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(L("\(count) commits on \(title) that \(other) does not have · show them in the Log",
                "\(title) 上有、\(other) 上没有的 \(count) 个提交 · 在提交历史里查看"))
    }
}

/// Over the Log while it lists one side of a comparison (#37): which comparison, the two sides to switch between,
/// and ✕ back to HEAD's history.
private struct ComparisonCommitsBar: View {
    var range: LogRange
    var project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right").font(.ui(size: 9.5, weight: .semibold))
                Text(range.heading ?? L("Commits only on \(range.includeTitle), not on \(range.excludeTitle)",
                                        "只在 \(range.includeTitle) 上、不在 \(range.excludeTitle) 上的提交"))
                    .font(.ui(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let push = range.push {
                    BannerButton(title: L("Push", "推送"), prominent: true) { store.push(push.local, to: push.target, in: project) }
                        .fixedSize()
                        .disabled(project.activity != nil)
                }
                Button { store.endComparisonCommits(in: project) } label: {
                    Image(systemName: "xmark").font(.ui(size: 8, weight: .bold)).padding(3).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Back to the whole Log", "回到完整历史"))
            }
            .foregroundStyle(Color.difAccent)
            if let sides = project.comparisonSides, let counts = project.compareCounts {
                ComparisonCountPills(sides: sides, counts: counts, picked: range.newerSide) { newer in
                    if newer != range.newerSide { store.showComparisonCommits(newerSide: newer, in: project) }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difSelection))
        .padding(.horizontal, 8)
        .padding(.top, 6)
    }
}

/// Over the list while it shows what a stash holds: the stash, and what to do with it.
private struct StashBanner: View {
    var entry: StashEntry
    var project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "tray.full")
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text([entry.name, entry.branch.map { L("on \($0)", "在 \($0) 上") }, entry.date.formatted(.relative(presentation: .named))]
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button { store.endComparison(in: project) } label: {
                    Image(systemName: "xmark").font(.ui(size: 9, weight: .bold)).foregroundStyle(Color.difText2)
                        .padding(4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Close · back to the local changes", "关闭 · 回到本地变更"))
            }
            HStack(spacing: 6) {
                BannerButton(title: L("Apply", "应用"), prominent: true) { store.applyStash(entry, drop: false, in: project) }
                    .help(L("Bring its changes back; it stays in the list", "恢复它的改动；它仍留在列表里"))
                BannerButton(title: L("Pop", "弹出"), prominent: false) { store.applyStash(entry, drop: true, in: project) }
                    .help(L("Bring its changes back, then drop it", "恢复它的改动，然后从列表删除"))
                Spacer(minLength: 4)
                BannerButton(title: L("Drop…", "删除…"), prominent: false) { store.dropStash(entry, in: project) }
                    .help(L("Delete it from the list without applying it", "不应用，直接从列表删除"))
            }
            .disabled(project.activity != nil)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difSelection))
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .help("\(entry.name) \(entry.hash)")
    }
}

struct FilterField: View {
    @Binding var text: String
    var placeholder: String
    /// Smaller when buttons follow the field on the same line.
    var trailingPadding: CGFloat = 8
    /// Over a list of files, a regular expression can be typed too (#213).
    var isForFiles = false
    @Environment(AppStore.self) private var store

    var body: some View {
        let isPattern = isForFiles && store.settings.filtersByPattern
        let isBroken = isPattern && FileFilter(text, isPattern: true).isBroken
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.ui(size: 11, weight: .medium))
                .foregroundStyle(Color.difText3)
            // The prompt says its own grey: with a colour set for the text it would take that.
            TextField(placeholder, text: $text, prompt: Text(placeholder).foregroundStyle(Color.difText3))
                .textFieldStyle(.plain)
                .font(.ui(size: 12))
                .foregroundStyle(isBroken ? Color.difRemoved : Color.difText)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.ui(size: 11)).foregroundStyle(Color.difText3)
                }
                .buttonStyle(.plain)
            }
            if isForFiles {
                Button { store.togglePatternFilter() } label: {
                    Text(".*")
                        .font(.ui(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isPattern ? Color.difAccent : Color.difText3)
                        .frame(width: UI.s(20), height: UI.s(18))
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(isPattern ? Color.difSelection : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isBroken ? L("Not a valid regular expression", "正则表达式有误") : L("Regular expression", "正则表达式"))
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, isForFiles ? 4 : 9)
        .frame(height: UI.s(26))
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difChip))
        .padding(.leading, 8)
        .padding(.trailing, trailingPadding)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }
}

extension FilterField {
    /// Over a list of files.
    init(files text: Binding<String>, trailingPadding: CGFloat = 8) {
        self.init(text: text, placeholder: L("Filter files", "筛选文件"), trailingPadding: trailingPadding, isForFiles: true)
    }
}

struct ChangeRowView: View {
    var row: ChangeRow
    /// In a flat list a file says the folder it is in, from this one on ("" for the repository's top).
    var directoriesFrom: String?
    /// The commit tick; nil where there is nothing to commit (a commit's own file list).
    var inclusion: Inclusion? = nil
    /// The staging-area mode (#35): the tick stages and unstages.
    var staging = false
    var onToggleInclusion: () -> Void = {}
    /// Two folders compared (#146): a file only one of them has was not deleted or added, and its group says where it is.
    var isBetweenFolders = false
    /// The user marked the file (#221).
    var isMarked = false
    var onToggle: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Spacer().frame(width: CGFloat(row.depth) * 12 + 6)
            switch row.kind {
            case .repository(let title, let branch, let count):
                chevron
                tick
                Image(systemName: "shippingbox").font(.ui(size: 11)).foregroundStyle(Color.difText2)
                // Cut in its middle, so that the repository and the end of the folder it is narrowed to both stay.
                let name = Text(title).font(.ui(size: 12, weight: .semibold)).foregroundStyle(Color.difText).lineLimit(1).truncationMode(.middle)
                // The branch only where there is room for some of it beside the whole name.
                ViewThatFits(in: .horizontal) {
                    if let branch {
                        HStack(spacing: 5) {
                            name.fixedSize()
                            Text(branch).font(.ui(size: 11)).foregroundStyle(Color.difText3).lineLimit(1).truncationMode(.middle)
                                .frame(minWidth: UI.s(16), idealWidth: UI.s(16), maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    name.frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.trailing, 4)
                Text(count == 1 ? L("1 file", "1 个文件") : L("\(count) files", "\(count) 个文件"))
                    .font(.ui(size: 11)).foregroundStyle(Color.difText3).fixedSize()
            case .group(let title, let count):
                chevron
                tick
                Text(title).font(.ui(size: 12, weight: .semibold)).foregroundStyle(Color.difText)
                Text(count == 1 ? L("1 file", "1 个文件") : L("\(count) files", "\(count) 个文件"))
                    .font(.ui(size: 11)).foregroundStyle(Color.difText3)
                Spacer(minLength: 0)
            case .directory(let name, let count):
                chevron
                tick
                Image(systemName: "folder.fill").font(.ui(size: 11)).foregroundStyle(Color(NSColor(hex: 0x7C9CCB)))
                Text(name).font(.ui(size: 12.5)).foregroundStyle(Color.difText2).lineLimit(1).truncationMode(.head)
                Text("\(count)").font(.ui(size: 10.5)).foregroundStyle(Color.difText3)
                Spacer(minLength: 0)
            case .file(let change):
                Spacer().frame(width: UI.s(12))
                tick
                FileIcon(path: change.path)
                Text(change.name)
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.status(change.kind))
                    .strikethrough(change.kind == .deleted && !isBetweenFolders, color: Color.status(.deleted).opacity(0.7))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if isMarked { MarkFlag() }
                // Ticking files to commit: what `git add` put in the index already shows beside the name (#57).
                if inclusion != nil, !staging, let share = change.indexShare {
                    IndexShareDot(share: share)
                }
                if let directory = directoriesFrom.map({ ChangeTree.directory(change, from: $0) }), !directory.isEmpty {
                    Text(directory).font(.ui(size: 11)).foregroundStyle(Color.difText3).lineLimit(1).truncationMode(.head)
                }
                Spacer(minLength: 4)
                StatBadge(additions: change.additions, deletions: change.deletions, size: 10.5)
                if !isBetweenFolders {
                    Text(change.kind.letter)
                        .font(.ui(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.status(change.kind))
                        .frame(width: UI.s(14))
                }
            }
        }
        .padding(.trailing, 14)
        .help(helpText)
    }

    private var helpText: String {
        guard let change = row.file else { return "" }
        let path = change.oldPath.map { "\($0) → \(change.path)" } ?? change.path
        guard inclusion != nil, !staging, let share = change.indexShare else { return path }
        return path + "\n" + IndexShareDot.help(share)
    }

    @ViewBuilder
    private var tick: some View {
        if let inclusion {
            CommitCheckbox(state: inclusion, staging: staging, action: onToggleInclusion)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.ui(size: 8.5, weight: .bold))
            .foregroundStyle(Color.difText3)
            .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
            .frame(width: UI.s(12), height: UI.s(16))
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggle)
    }
}

/// The Log's author menu (#58): everyone, me, then those who wrote the most of what it lists.
/// The Log's branch menu (#73): the current branch, every branch, or the branches ticked, one more at each pick.
enum LogBranchMenu {
    /// How many branches of each kind it names, the most recently changed first.
    static let shown = 30

    @MainActor static func menu(for project: Project, refs: [GitRef]) -> NSMenu {
        let menu = NSMenu()
        let current = ClosureMenuItem(L("Current Branch", "当前分支")) { project.showLogBranches(all: false) }
        current.state = !project.logAllBranches && project.logRefs.isEmpty && project.logRange == nil ? .on : .off
        menu.addItem(current)
        let all = ClosureMenuItem(L("All Branches", "所有分支")) { project.showLogBranches(all: true) }
        all.state = project.logAllBranches ? .on : .off
        menu.addItem(all)
        for (kind, title) in [(GitRef.Kind.local, L("Local Branches", "本地分支")), (.remote, L("Remote Branches", "远程分支"))] {
            let list = refs.filter { $0.kind == kind }
            guard !list.isEmpty else { continue }
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: title))
            for ref in list.prefix(shown) {
                let item = ClosureMenuItem(ref.shortName) { project.toggleLogRef(ref.name) }
                item.state = project.logRefs.contains(ref.name) ? .on : .off
                menu.addItem(item)
            }
            if list.count > shown {
                let rest = list.count - shown
                let more = NSMenuItem(title: L("\(rest) more: ⌘-click branches in the Git graph", "还有 \(rest) 个：在 Git 树的分支列表里按 ⌘ 点选"), action: nil, keyEquivalent: "")
                more.isEnabled = false
                menu.addItem(more)
            }
        }
        return menu
    }
}

enum LogAuthorMenu {
    /// How many authors the menu names; the search field finds the rest.
    static let shown = 30

    @MainActor static func menu(for project: Project) -> NSMenu {
        menu(authors: project.logAuthors, me: project.me, picked: project.logAuthor) { project.filterLog(by: $0) }
    }

    /// Who changed the files of a comparison, with how many of them (#213).
    @MainActor static func menu(comparedIn project: Project, pick: @escaping (LogAuthor?) -> Void) -> NSMenu {
        let picked = project.compareAuthor.flatMap { author in project.comparedAuthors.first { project.compareWho?.isSame($0, author) == true } ?? author }
        return menu(authors: project.comparedAuthors, me: project.meInComparison, picked: picked, shown: .max, pick: pick)
    }

    /// The menu for `authors` (Me first when known), with `picked` ticked; `pick` gets the one chosen, nil for All
    /// Authors. The Git graph's too (#78).
    @MainActor static func menu(authors: [LogAuthor], me: LogAuthor?, picked current: LogAuthor?, shown: Int = LogAuthorMenu.shown,
                                pick: @escaping (LogAuthor?) -> Void) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ author: LogAuthor?) {
            let item = ClosureMenuItem(title) { pick(author) }
            let picked = switch (author, current) {
            case (nil, nil): true
            case let (a?, b?): a.isSame(as: b)
            default: false
            }
            item.state = picked ? .on : .off
            menu.addItem(item)
        }
        add(L("All Authors", "所有作者"), nil)
        if let me {
            menu.addItem(.separator())
            add(L("Me (\(me.label))", "我（\(me.label)）"), me)
        }
        if !authors.isEmpty {
            menu.addItem(.separator())
            for author in authors.prefix(shown) {
                add("\(author.label)  ·  \(author.commits)", author)
            }
            if authors.count > shown {
                let rest = authors.count - shown
                let more = NSMenuItem(title: L("\(rest) more: type a name in the search field", "还有 \(rest) 位：在搜索框里输入名字"), action: nil, keyEquivalent: "")
                more.isEnabled = false
                menu.addItem(more)
            }
        } else {
            let wait = NSMenuItem(title: L("Reading the authors…", "正在读取作者…"), action: nil, keyEquivalent: "")
            wait.isEnabled = false
            menu.addItem(.separator())
            menu.addItem(wait)
        }
        return menu
    }
}

/// Opens `menu` at the pointer, for a button that offers a choice.
@MainActor func popUpAtPointer(_ menu: NSMenu) {
    guard let window = NSApp.keyWindow ?? NSApp.mainWindow, let view = window.contentView else { return }
    let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
    menu.popUp(positioning: nil, at: point, in: view)
}

/// Beside a file's name in the commit list: filled when the index holds all of its change, a ring when only some (#57).
struct IndexShareDot: View {
    var share: FileChange.IndexShare

    static func help(_ share: FileChange.IndexShare) -> String {
        switch share {
        case .all: L("Staged", "已暂存（Staged）")
        case .part: L("Partly staged: the working tree has changed since", "部分已暂存（工作区仍有未暂存的新修改）")
        }
    }

    var body: some View {
        let size = UI.s(7)
        Group {
            switch share {
            case .all: Circle().fill(Color.difAdded)
            case .part: Circle().strokeBorder(Color.difAdded, lineWidth: 1.5 * UI.scale)
            }
        }
        .frame(width: size, height: size)
        .padding(.leading, 1)
        .help(Self.help(share))
        .accessibilityLabel(Self.help(share))
    }
}

struct EmptyListState: View {
    var symbol: String
    var title: String
    var detail: String

    init(symbol: String, title: String, detail: String) {
        (self.symbol, self.title, self.detail) = (symbol, title, detail)
    }

    /// Nothing in a list of files passes what is typed over it.
    init(noFileMatches filter: FileFilter) {
        self.init(symbol: "line.3.horizontal.decrease.circle", title: filter.isBroken ? L("Not a valid regular expression", "正则表达式有误")
                                                                                       : L("No files match", "没有匹配的文件"), detail: "")
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.ui(size: 28, weight: .light)).foregroundStyle(Color.difText3)
            Text(title).font(.ui(size: 13, weight: .medium)).foregroundStyle(Color.difText2)
            if !detail.isEmpty {
                Text(detail).font(.ui(size: 11.5)).foregroundStyle(Color.difText3).multilineTextAlignment(.center).lineLimit(4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Log

struct LogPanel: View {
    @Bindable var project: Project
    @Environment(AppStore.self) private var store
    @State private var filesFocusToken = 0
    @State private var searchWork: DispatchWorkItem?
    @State private var detailsWidthStart: Double?

    var body: some View {
        Group {
            if store.graphListsLog(project) { pickedInGraph } else { log }
        }
        .onChange(of: project.selectedCommitFileID) { _, _ in store.commitFileSelectionChanged(project) }
    }

    /// The docked graph lists the commits (#179): here is what is picked in it.
    @ViewBuilder
    private var pickedInGraph: some View {
        if project.selectedCommit != nil {
            GeometryReader { proxy in
                CommitDetail(project: project, focusToken: 0, height: proxy.size.height)
            }
        } else if store.gitGraph.isLoading || project.isLoadingLog {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EmptyListState(symbol: "clock", title: L("No commit selected", "未选中提交"), detail: L("Pick one in the Git graph.", "在 Git 树里选一个提交。"))
        }
    }

    private var log: some View {
        VStack(spacing: 0) {
            // Commits to pull can be pulled from here, without going to the Changes list and back (#61).
            if project.status.operation == nil, project.status.upstream != nil, project.status.ahead > 0 || project.status.behind > 0 {
                SyncBar(project: project)
            }
            HStack(spacing: 4) {
                FilterField(text: Binding(get: { project.logQuery }, set: { value in
                    project.logQuery = value
                    scheduleSearch()
                }), placeholder: L("Search message, author or hash", "搜索提交信息、作者或哈希"))
                IconButton(symbol: project.logAuthor == nil ? "person" : "person.fill", help: L("Filter by author", "按作者筛选"),
                           isActive: project.logAuthor != nil, size: 11.5) {
                    popUpAtPointer(LogAuthorMenu.menu(for: project))
                }
                .padding(.top, 6)
                .onAppear { project.loadLogAuthors() }
                .onChange(of: project.logScope) { project.loadLogAuthors() }
                .onChange(of: project.status.headOID) { project.loadLogAuthors() }
                // Which branches the Log lists: the current one, all, or those ticked (#73).
                IconButton(symbol: "arrow.triangle.branch", help: L("Branches to show", "要显示的分支"),
                           isActive: project.logAllBranches || !project.logRefs.isEmpty, size: 11.5) {
                    Task { @MainActor in
                        let refs = (try? await Git.refs(in: project.url)) ?? []
                        popUpAtPointer(LogBranchMenu.menu(for: project, refs: refs))
                    }
                }
                .padding(.top, 6)
                .padding(.trailing, 6)
            }
            if let history = project.history {
                // The Log lists one file's commits (or its lines'); ✕ goes back to the branch.
                let path = history.isFolder ? history.path + "/" : history.path
                FilterChip(symbol: history.isFolder ? "folder" : history.lines == nil ? "clock.arrow.circlepath" : "text.line.first.and.arrowtriangle.forward",
                           text: L("History of \(history.label)", "\(history.label) 的历史"),
                           help: history.rev == "HEAD" ? path : "\(path) @ \(history.rev.prefix(7))",
                           clearHelp: L("Back to the whole Log", "回到完整历史")) { store.endHistory() }
            }
            if let range = project.logRange {
                ComparisonCommitsBar(range: range, project: project)
            }
            if let author = project.logAuthor {
                // The Log lists one author's commits (#58); ✕ lists everyone's again.
                let isMe = project.me.map(author.isSame) ?? false
                FilterChip(symbol: "person", text: isMe ? L("Author: me", "作者：我") : L("Author: \(author.label)", "作者：\(author.label)"),
                           help: author.email.isEmpty ? author.name : "\(author.name) <\(author.email)>",
                           clearHelp: L("All authors", "所有作者")) { project.filterLog(by: nil) }
            }
            if let label = project.logRefsLabel {
                // The Log lists the branches ticked (#73) or picked in the Git graph; ✕ goes back to the current branch.
                FilterChip(symbol: "arrow.triangle.branch", text: label, help: project.logRefs.map(Project.shortRefName).joined(separator: "\n"),
                           clearHelp: L("Back to the current branch", "回到当前分支")) {
                    project.showLogBranches(all: false)
                }
            }
            if project.commits.isEmpty {
                if project.isLoadingLog {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                } else if let history = project.history ?? project.logFolder {
                    EmptyListState(symbol: "clock", title: history.isFolder ? L("No commits changed this folder", "没有提交改动过这个文件夹")
                                                         : history.lines == nil ? L("No commits changed this file", "没有提交改动过这个文件")
                                                                                 : L("No commits changed these lines", "没有提交改动过这些行"),
                                   detail: project.logQuery.isEmpty ? "" : L("Nothing matches the search.", "没有符合搜索条件的提交。"))
                } else if let range = project.logRange {
                    EmptyListState(symbol: "checkmark.circle", title: L("No commits only on \(range.includeTitle)", "没有只在 \(range.includeTitle) 上的提交"),
                                   detail: project.logQuery.isEmpty ? L("Every commit on \(range.includeTitle) is on \(range.excludeTitle) too.",
                                                                        "\(range.includeTitle) 上的提交，\(range.excludeTitle) 上都有。")
                                                                    : L("Nothing matches the search.", "没有符合搜索条件的提交。"))
                } else {
                    EmptyListState(symbol: "clock", title: L("No commits", "没有提交"), detail: "")
                }
            } else {
                GeometryReader { proxy in
                    let room = proxy.size.height
                    let height = Self.detailHeight(chosen: store.settings.logDetailsHeight, room: room)
                    if store.layoutListAcross {
                        // Across the window (#43): the commit's details beside the commits, as tall as they are.
                        let most = max(Self.leastDetailWidth, Double(proxy.size.width) - 320)
                        let width = min(most, max(Self.leastDetailWidth, store.settings.logDetailsWidth))
                        HStack(spacing: 0) {
                            commits
                            DividerGrip(axis: .columns) { translation in
                                guard let translation else {
                                    if detailsWidthStart != nil { store.settings.save() }
                                    detailsWidthStart = nil
                                    return
                                }
                                let base = detailsWidthStart ?? width
                                if detailsWidthStart == nil { detailsWidthStart = base }
                                store.settings.logDetailsWidth = min(most, max(Self.leastDetailWidth, base - Double(translation))).rounded()
                            }
                            CommitDetail(project: project, focusToken: filesFocusToken, height: room)
                                .frame(width: width, height: room)
                        }
                    } else {
                    VStack(spacing: 0) {
                        commits
                        // Dragged up, the details take all but two and a half commits, and show that many more of
                        // the commit's files. The height is kept; a double-click puts back the usual one.
                        HorizontalResizeHandle(height: Binding(get: { height }, set: { store.settings.logDetailsHeight = $0 }),
                                               range: Self.leastDetailHeight...Self.mostDetailHeight(room: room),
                                               onEnd: { store.settings.save() },
                                               onDoubleClick: {
                                                   store.settings.logDetailsHeight = nil
                                                   store.settings.save()
                                               })
                        CommitDetail(project: project, focusToken: filesFocusToken, height: height)
                            .frame(height: height)
                    }
                    }
                }
            }
        }
        .onChange(of: project.selectedCommitID) { _, _ in store.commitSelectionChanged(project) }
        // Several commits picked, or one more or fewer of them: what they changed together comes next (#72).
        .onChange(of: project.selectedCommitIDs) { old, new in
            if old.count > 1 || new.count > 1 { store.commitSelectionChanged(project) }
        }
        .onAppear {
            // A load already running (one asked for by the Git graph) is not replaced by a plain one.
            if project.commits.isEmpty {
                if !project.isLoadingLog { project.loadLog(reset: true) }
            } else if project.commitFiles.isEmpty {
                store.commitSelectionChanged(project)
            }
        }
    }

    static let leastDetailHeight: Double = 120
    static let leastDetailWidth: Double = 300
    static let usualDetailHeight: Double = 260

    /// The most the details may take of the `room` they share with the commits: what leaves two and a half commits.
    static func mostDetailHeight(room: CGFloat) -> Double {
        max(leastDetailHeight, Double(room - 1 - UI.s(44) * 2.5).rounded(.down))
    }

    /// How tall the details are: as dragged, or the usual height, within what `room` allows. In a window too short
    /// for even the least, a row of commits stays.
    static func detailHeight(chosen: Double?, room: CGFloat) -> Double {
        let height = min(max(chosen ?? usualDetailHeight, leastDetailHeight), mostDetailHeight(room: room))
        return max(0, min(height, Double(room - 1 - UI.s(44))))
    }

    /// The least a message may be dragged to: two lines.
    static var leastMessageRoom: CGFloat { UI.s(36) }

    /// The most a long message may take of the details `panel`: as dragged (`chosen`), or else what the commit's
    /// files leave, but half at least.
    static func messageRoom(panel: CGFloat, fileRows: Int, chosen: Double? = nil) -> CGFloat {
        if let chosen { return min(max(CGFloat(chosen), leastMessageRoom), mostMessageRoom(panel: panel, fileRows: fileRows)) }
        // The padding above and below, the author's line and the hairline under them; then all the files' rows.
        let files = UI.s(24) * CGFloat(max(fileRows, 1)) + 8
        return max(UI.s(68), panel * 0.5, panel - UI.s(37) - files)
    }

    /// The most the line under a message may be dragged down to in the details `panel`: what leaves two of the
    /// commit's files (one when it has one), but two lines of the message at least.
    static func mostMessageRoom(panel: CGFloat, fileRows: Int) -> CGFloat {
        max(leastMessageRoom, panel - UI.s(37) - UI.s(24) * CGFloat(min(max(fileRows, 1), 2)) - 8)
    }

    /// Long commit messages are handed to a non-contiguous NSTextView so SwiftUI never lays out thousands of lines upfront.
    static func usesLazyMessageView(_ text: String, maxLines: Int = 80, maxCharacters: Int = 4_000) -> Bool {
        if text.utf8.count > maxCharacters { return true }
        var lines = 1
        for byte in text.utf8 where byte == 0x0A {
            lines += 1
            if lines > maxLines { return true }
        }
        return false
    }

    /// The commits, newest first; more load on the way down.
    private var commits: some View {
        // The lines between the commits (#94), when the Log lists commits that join up.
        let graph = project.logGraph
        let lanes = graph.map { LogGraph.shown(needed: $0.lanes, width: UI.s(store.settings.listWidth), lane: GraphLanes.laneWidth) } ?? 0
        return KeyboardList(rows: project.commits,
                     selection: Binding(get: { project.selectedCommitID }, set: { id in
                         project.selectedCommitID = id
                         store.pickedInLog(project, commitChanged: true)
                     }),
                     multiSelection: $project.selectedCommitIDs,
                     focusToken: store.listFocusToken, rowHeight: 44,
                     onKey: { event, _ in
                         if event.keyCode == 124 || event.keyCode == 36 { filesFocusToken += 1; return true }
                         return false
                     },
                     onDoubleClick: { _ in filesFocusToken += 1 },
                     onLastRowAppear: { if project.hasMoreCommits { project.loadLog(reset: false) } },
                     menu: { commit in store.logCommitMenu(commit, in: project) }) { commit, selected, focused in
            CommitRowView(commit: commit, unpushed: project.unpushed.contains(commit.hash),
                          avatars: store.settings.authorAvatars, onGitHub: project.onGitHub,
                          graph: graph?.row(commit.hash), lanes: lanes,
                          under: selected ? (focused ? Palette.selection : Palette.hover) : nil)
                .onHover {
                    CommitHoverCard.shared.hover(commit, in: project.url, inside: $0,
                                                 avatars: store.settings.authorAvatars, onGitHub: project.onGitHub)
                }
        }
    }

    private func scheduleSearch() {
        searchWork?.cancel()
        let work = DispatchWorkItem { project.loadLog(reset: true) }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }
}

private struct CommitRowView: View {
    var commit: Commit
    /// On no remote yet (#82).
    var unpushed = false
    var avatars = Settings.AuthorAvatars.off
    var onGitHub = false
    /// The row's slice of the lines between the commits (#94), and how many lanes show.
    var graph: GraphRow?
    var lanes = 0
    /// The selection the row is drawn on, if any, which hollow dots are filled with.
    var under: NSColor?

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var body: some View {
        HStack(spacing: 0) {
            if let graph {
                GraphLanes(row: graph, lanes: lanes, fill: under.map { $0.over(Palette.panel) } ?? Palette.panel)
                    .frame(width: GraphLanes.width(lanes: lanes))
                    .frame(maxHeight: .infinity)
                    .padding(.leading, 6)
            }
            details.padding(.leading, graph == nil ? 14 : 4)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            LabelsAndSubject(spacing: 5) {
                if !commit.refs.isEmpty { RefLabels(refs: commit.refs, spacing: 5, lane: graph?.color) }
                Text(CommitEmoji.display(commit.subject))
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
            }
            HStack(spacing: 6) {
                if avatars != .off {
                    AuthorAvatar(name: commit.author, email: commit.email, github: avatars == .github && onGitHub, size: 14)
                        .padding(.trailing, -1)
                }
                Text(commit.author).lineLimit(1)
                Text("·")
                Text(Self.relative.localizedString(for: commit.date, relativeTo: Date()))
                Spacer(minLength: 4)
                if commit.isMerge {
                    Image(systemName: "arrow.triangle.merge").font(.ui(size: 9))
                }
                if unpushed { UnpushedMark() }
                Text(commit.shortHash).font(.code(10.5))
            }
            .font(.ui(size: 11))
            .foregroundStyle(Color.difText3)
        }
        .padding(.trailing, 14)
    }
}

/// A branch or tag on a commit, as `git log --decorate=full --format=%D` names them:
/// "HEAD -> refs/heads/main", "refs/remotes/origin/main", "tag: refs/tags/v1", "HEAD".
struct RefChip: View {
    var label: RefLabel
    /// The line the commit is on, where lines show.
    var lane: Int?

    var body: some View {
        let look = Look(label.kind, lane: lane)
        HStack(spacing: 4) {
            // Names of one kind start alike, "feature/checkout/…": the end is what tells them apart.
            Text(label.name)
                .foregroundStyle(Color(look.text))
                .truncationMode(.middle)
                .layoutPriority(1)
            // A local branch with its copies on remotes at the same commit: "main │ origin".
            ForEach(label.remotes, id: \.self) { remote in
                Rectangle().fill(Color(look.text).opacity(0.35)).frame(width: 1, height: UI.s(10))
                Text(remote).foregroundStyle(Color(look.remotes))
            }
        }
        .font(.ui(size: 10, weight: .semibold))
        .lineLimit(1)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background {
            let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
            if let edge = look.edge { shape.strokeBorder(Color(edge), lineWidth: 1) } else { shape.fill(Color(look.fill)) }
        }
        .anchorPreference(key: RefChipFrames.self, value: .bounds) { [.init(labels: [label], bounds: $0)] }
    }

    /// The colours of a label. Beside its line, a branch's label has the line's colour, so that the two go together (#219):
    /// the checked-out branch filled, other local ones tinted, those only on a remote outlined. With no lines, a colour for
    /// each kind: remote branches quieter than local ones, the checked-out one green. Tags are gold in both.
    struct Look {
        var fill: NSColor
        var edge: NSColor?
        var text: NSColor
        /// The remotes that have the branch too.
        var remotes: NSColor

        @MainActor init(_ kind: RefLabel.Kind, lane index: Int?) {
            let remote = NSColor(hex: 0x9A7FE0)
            guard let index, kind != .tag else {
                switch kind {
                case .tag: text = NSColor(hex: 0xD9A520)
                case .head: text = Palette.current.added
                case .remote: text = remote
                case .local, .other: text = Palette.current.accent
                }
                fill = text.withAlphaComponent(0.16)
                remotes = remote
                return
            }
            let lane = GraphLanes.color(index)
            // A line may be too light to be read as text.
            let ink = NSColor.made(of: Palette.current.textPrimary, lane) { $0[0].withAlphaComponent(0.4).over($0[1]) }
            fill = lane
            text = ink
            remotes = ink
            switch kind {
            case .head:
                text = .made(of: lane) { $0[0].textOn }
                remotes = .made(of: lane) { $0[0].textOn.withAlphaComponent(0.8) }
            case .remote:
                edge = lane.withAlphaComponent(0.7)
            case .local, .other, .tag:
                fill = lane.withAlphaComponent(0.18)
                remotes = ink.withAlphaComponent(0.8)
            }
        }
    }
}

/// Where a row's labels are, for the Git Graph to give each its own right-click menu and double-click (#36). The "+N"
/// after them stands for the labels it counts.
struct RefChipFrames: PreferenceKey {
    struct Item {
        var labels: [RefLabel]
        var bounds: Anchor<CGRect>
    }

    static let defaultValue: [Item] = []
    static func reduce(value: inout [Item], nextValue: () -> [Item]) { value += nextValue() }
}

/// Up to three of a commit's branch and tag labels, as many as fit whole, and "+N" for the others. When not even the
/// first fits whole, it is shortened.
struct RefLabels: View {
    var labels: [RefLabel]
    var spacing: CGFloat
    /// The line the commit is on, where lines show.
    var lane: Int?

    init(refs: [String], spacing: CGFloat, lane: Int?) {
        self.labels = RefLabel.labels(refs)
        self.spacing = spacing
        self.lane = lane
    }

    var body: some View {
        // The first that fits whole; when none does, the last, made to fit.
        ViewThatFits(in: .horizontal) {
            if labels.count >= 3 { chips(3) }
            if labels.count >= 2 { chips(2) }
            chips(1)
        }
    }

    /// The first `count` of them, and how many more there are.
    func chips(_ count: Int) -> some View {
        HStack(spacing: spacing) {
            ForEach(labels.prefix(count), id: \.self) { label in RefChip(label: label, lane: lane) }
            if labels.count > count {
                Text("+\(labels.count - count)")
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Color.difText3)
                    .fixedSize()
                    .anchorPreference(key: RefChipFrames.self, value: .bounds) { [.init(labels: Array(labels.dropFirst(count)), bounds: $0)] }
            }
        }
    }
}

/// A commit's labels and subject in the Git graph (#181), where a branch's name comes first: the subject keeps a few
/// words beside one label, more beside several, and the labels take what they need of the rest.
struct LabeledSubject: View {
    var refs: [String]
    var subject: String
    var spacing: CGFloat
    /// The line the commit is on.
    var lane: Int?

    var body: some View {
        if refs.isEmpty {
            text.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let labels = RefLabels(refs: refs, spacing: spacing, lane: lane)
            // The first with room enough; when none has, the last, its label shortened.
            ViewThatFits(in: .horizontal) {
                if labels.labels.count >= 3 { line(labels, 3, keeping: 200) }
                if labels.labels.count >= 2 { line(labels, 2, keeping: 200) }
                line(labels, 1, keeping: 72)
            }
        }
    }

    private var text: some View {
        Text(CommitEmoji.display(subject))
            .font(.ui(size: 12.5))
            .foregroundStyle(Color.difText)
            .lineLimit(1)
    }

    private func line(_ labels: RefLabels, _ count: Int, keeping: CGFloat) -> some View {
        LabelsAndSubject(spacing: spacing, kept: UI.s(keeping)) {
            labels.chips(count)
            text
        }
    }
}

/// A commit's labels, then its subject. The labels never crowd the subject out: it keeps half the width, or `kept`, or
/// all it needs when that is less, and the labels make do with the rest.
struct LabelsAndSubject: Layout {
    var spacing: CGFloat
    var kept: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        var sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        // Asked how wide it would like to be, no wider than it has to.
        if let kept, let subject = sizes.last { sizes[sizes.count - 1].width = min(subject.width, kept) }
        let ideal = sizes.map(\.width).reduce(0, +) + spacing * CGFloat(max(sizes.count - 1, 0))
        return CGSize(width: proposal.width ?? ideal, height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subject = subviews.last else { return }
        var x = bounds.minX
        if subviews.count > 1 {
            let kept = min(subject.sizeThatFits(.unspecified).width, kept ?? bounds.width / 2)
            let room = ProposedViewSize(width: max(bounds.width - kept - spacing, 0), height: bounds.height)
            subviews[0].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: room)
            x += subviews[0].sizeThatFits(room).width + spacing
        }
        subject.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                      proposal: ProposedViewSize(width: max(bounds.maxX - x, 0), height: bounds.height))
    }
}

/// The tabs over a commit's details (D#102): all of them, the message alone or the files alone.
private struct DetailTabs: View {
    var selection: Settings.LogDetails
    var pick: (Settings.LogDetails) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Settings.LogDetails.allCases, id: \.self) { item in
                DetailTab(title: item.title, isSelected: item == selection) { pick(item) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
    }
}

private struct DetailTab: View {
    var title: String
    var isSelected: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.ui(size: 11, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.difText : Color.difText3)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? Color.difChip : (hovering ? Color.difHover : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// The selected commit's message and changed files.
private struct CommitDetail: View {
    @Bindable var project: Project
    var focusToken: Int
    /// The whole panel's height, which a long message and the files share.
    var height: CGFloat
    @Environment(AppStore.self) private var store
    /// How tall the message shows and how tall all of it is: where a drag of the line under it starts, and how far
    /// down the line can go.
    @State private var shownMessage: CGFloat = 0
    @State private var wholeMessage: CGFloat = 0
    @State private var dragStart: CGFloat?

    /// The height of the row of tabs over the details: all of them, the message or the files (D#102).
    static var tabsHeight: CGFloat { UI.s(28) }

    /// Whether the row under the files says that the commit changed more, outside the folder the project is narrowed to.
    private var saysLeftOut: Bool { project.commitLeftOut > 0 && store.settings.logDetails != .message }

    /// What the message and the files share: the panel under the tabs.
    private var panel: CGFloat { max(0, height - Self.tabsHeight - (saysLeftOut ? LeftOutRow.height : 0)) }

    var body: some View {
        let listing = store.commitListing(project), rows = listing.rows
        let shows = store.settings.logDetails
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                DetailTabs(selection: shows) { picked in
                    store.settings.logDetails = picked
                    store.settings.save()
                }
                // Over the files, at the end of the tabs' row.
                if shows != .message, let all = listing.foldAll {
                    FoldAllButton(all: all) { store.foldOrOpenAll(in: project) }.padding(.trailing, 8)
                }
            }
            .frame(height: Self.tabsHeight)
            if let commit = project.selectedCommit, shows != .files {
                let fullText = project.commitBody.isEmpty ? commit.subject : project.commitBody
                // Alone, the message takes the whole panel but for the lines under it.
                let room = shows == .message ? max(LogPanel.leastMessageRoom, panel - UI.s(58))
                                             : LogPanel.messageRoom(panel: panel, fileRows: rows.count, chosen: store.settings.logMessageHeight)
                VStack(alignment: .leading, spacing: 4) {
                    CommitMessageView(fullText: fullText, room: room,
                                      wholeMessage: $wholeMessage, shownMessage: $shownMessage)
                        .id(commit.hash) // another commit's message starts at its top
                    HStack(spacing: 6) {
                        if project.selectedCommitIDs.count > 1 {
                            // Several commits picked together (#72): how many, and their subjects above.
                            let picked = project.selectedCommitIDs.count
                            Text(L("\(picked) commits picked: what they changed together", "选中了 \(picked) 个提交：合在一起的改动"))
                            Spacer()
                        } else {
                            if store.settings.authorAvatars != .off {
                                AuthorAvatar(name: commit.author, email: commit.email,
                                             github: store.settings.authorAvatars == .github && project.onGitHub, size: 14)
                            }
                            Text(commit.author).lineLimit(1)
                            Text(commit.date.formatted(date: .abbreviated, time: .shortened)).lineLimit(1).layoutPriority(1)
                            Spacer(minLength: 4)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(commit.hash, forType: .string)
                                store.showToast(L("Copied \(commit.shortHash)", "已复制 \(commit.shortHash)"))
                            } label: {
                                HStack(spacing: 3) {
                                    Text(commit.shortHash).font(.code(10.5))
                                    Image(systemName: "doc.on.doc").font(.ui(size: 9))
                                }
                                .fixedSize()
                            }
                            .buttonStyle(.plain)
                            .help(L("Copy full hash", "复制完整哈希"))
                        }
                    }
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    if project.selectedCommitIDs.count <= 1 {
                        CommitBranchesLine(branches: project.commitBranches, unpushed: project.unpushed.contains(commit.hash))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                // Laid out before the files, which take what it leaves: else the two would share the panel evenly.
                .layoutPriority(1)
                if shows == .all { messageLine(fileRows: rows.count) }
            }
            if shows == .message {
                Spacer(minLength: 0)
            } else {
                files(rows, from: project.commitPart.from)
            }
            if saysLeftOut {
                let count = project.commitLeftOut
                LeftOutRow(text: count == 1 ? L("1 more file outside this folder", "这个文件夹之外还有 1 个文件")
                                            : L("\(count) more files outside this folder", "这个文件夹之外还有 \(count) 个文件"),
                           help: L("Show everything the commit changed", "显示这个提交改动的所有文件")) { store.showWholeCommit(in: project) }
            }
        }
    }

    private func files(_ rows: [ChangeRow], from: String) -> some View {
            let marks = project.marks
            return KeyboardList(rows: rows,
                         selection: Binding(get: { project.selectedCommitFileID }, set: { id in
                             project.selectedCommitFileID = id
                             store.pickedInLog(project, commitChanged: false)
                         }),
                         focusToken: focusToken + store.logFilesFocusToken,
                         onKey: { event, row in
                             switch event.keyCode {
                             case 123:
                                 if let row, row.file == nil, row.isExpanded { project.commitCollapsed.insert(row.id) } else { store.focusCommits() }
                                 return true
                             case 124:
                                 if let row, row.file == nil { project.commitCollapsed.remove(row.id) }
                                 return true
                             case 36, 76:
                                 if let row, row.file == nil { toggle(row) } else { store.focusViewer() }
                                 return true
                             case 53:
                                 store.focusCommits()
                                 return true
                             default:
                                 return false
                             }
                         },
                         onDoubleClick: { row in
                             if row.file != nil { store.pinPreview(); store.focusViewer() } else { toggle(row) }
                         },
                         menu: { row in
                             guard let file = row.file, let commit = project.selectedCommit else { return nil }
                             return store.commitFileMenu(file, in: commit, project: project)
                         },
                         dragURLs: { row in project.commitURLs(of: row.id) }) { row, _, _ in
                ChangeRowView(row: row, directoriesFrom: store.settings.flatList ? from : nil, isMarked: row.isMarked(marks)) { toggle(row) }
            }
    }

    /// The line between the message and the files. Dragged, it sets the most a message takes, for every commit: a
    /// shorter one still takes only what it needs. A double-click shares the details out by themselves again.
    private func messageLine(fileRows: Int) -> some View {
        DividerGrip(axis: .rows, color: .difHairline, onDrag: { translation in
            guard let translation else {
                if dragStart != nil { store.settings.save() }
                dragStart = nil
                return
            }
            let start = dragStart ?? shownMessage
            if dragStart == nil { dragStart = start }
            // A message too short to scroll in two lines cannot be made shorter.
            let least = min(LogPanel.leastMessageRoom, start)
            let most = max(least, min(wholeMessage, LogPanel.mostMessageRoom(panel: panel, fileRows: fileRows)))
            let value = min(most, max(least, start + translation)).rounded()
            // Only a drag that moves the line: one past the end of a short message leaves the setting as it was.
            if abs(value - shownMessage) >= 1 { store.settings.logMessageHeight = Double(value) }
        }, onDoubleClick: {
            store.settings.logMessageHeight = nil
            store.settings.save()
        })
    }

    private func toggle(_ row: ChangeRow) {
        guard row.file == nil else { return }
        project.fold(row.id, row.isExpanded, in: \.commitCollapsed)
    }
}

/// The selected commit's message, isolated from file selection updates. Short messages stay in SwiftUI so they hug
/// their natural height; huge messages use a non-contiguous NSTextView so the full text is shown without stalling.
struct CommitMessageView: View {
    var fullText: String
    var room: CGFloat
    @Binding var wholeMessage: CGFloat
    @Binding var shownMessage: CGFloat

    var body: some View {
        let fade = UI.s(14)
        if LogPanel.usesLazyMessageView(fullText) {
            // The size `.ui(size: 12)` gives a short message, unrounded, so the two kinds read alike at any interface size.
            LongCommitMessageView(text: fullText, fontSize: 12 * UI.scale, bottomInset: fade)
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: fade)
                    }
                }
                .frame(height: room)
                .onAppear {
                    wholeMessage = .greatestFiniteMagnitude
                    shownMessage = room
                }
                .onChange(of: room) { _, newRoom in
                    wholeMessage = .greatestFiniteMagnitude
                    shownMessage = newRoom
                }
        } else {
            // As it reads, some Markdown drawn (#129); selected, it is copied as written.
            let label = CommitMessageLabel(message: fullText, size: 12 * UI.scale, selectable: true)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                // All of it, scrolling or not: how far down the line under it can be dragged.
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wholeMessage = $0 }
            ViewThatFits(in: .vertical) {
                label
                ScrollView {
                    // Scrolled to the end, the last line comes clear of the fade.
                    label.padding(.bottom, fade)
                }
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: fade)
                    }
                }
            }
            // As tall as the message, up to the room: the scrolling one is picked only when the message is taller.
            .frame(maxHeight: room)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shownMessage = $0 }
        }
    }
}

/// Read-only NSTextView with non-contiguous layout so multi-thousand-line commit messages open without laying out
/// off-screen lines upfront.
private struct LongCommitMessageView: NSViewRepresentable {
    var text: String
    var fontSize: CGFloat
    var bottomInset: CGFloat

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let view = CommitMessageTextView.make(selectable: true)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = view
        apply(to: view, scroll: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? CommitMessageTextView else { return }
        apply(to: view, scroll: scroll)
    }

    private func apply(to view: CommitMessageTextView, scroll: NSScrollView) {
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        // As it reads, some Markdown drawn (#129).
        if view.show(text, size: fontSize) {
            view.scroll(.zero)
        }
    }
}
