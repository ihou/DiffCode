import SwiftUI
import UniformTypeIdentifiers

/// The window that compares two folders (#146): the two along the top, what differs in a list, and the file picked in
/// it as the viewer draws a comparison.
struct FolderComparisonView: View {
    let folders: FolderComparisonModel
    @Environment(AppStore.self) private var store
    @State private var width: CGFloat = 1
    /// The side a folder being dragged over the window would be.
    @State private var dropSide: Side?

    var body: some View {
        @Bindable var folders = folders
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                FolderComparisonHeader(folders: folders)
                Rectangle().fill(Color.difHairline).frame(height: 1)
                if store.gitMissing {
                    // What differs in a file is worked out by git.
                    GitMissingView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if folders.left == nil || folders.right == nil {
                    HStack(spacing: 16) {
                        FolderWell(folders: folders, side: .left)
                        FolderWell(folders: folders, side: .right)
                    }
                    .padding(24)
                } else {
                    HStack(spacing: 0) {
                        FolderComparisonList(folders: folders)
                            .frame(width: min(folders.listWidth, max(200, width - 360)))
                        ResizeHandle(width: $folders.listWidth, range: 200...640)
                        ViewerPanel(project: nil)
                    }
                }
            }
            if let side = dropSide {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.difAccent, lineWidth: 2)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.difAccent.opacity(0.08)))
                    .overlay {
                        Text(side == .left ? L("Folder on the left", "作为左侧的文件夹") : L("Folder on the right", "作为右侧的文件夹"))
                            .font(.ui(size: 13, weight: .semibold)).foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Capsule().fill(Color.difElevated))
                    }
                    .frame(width: max(0, width / 2 - 12))
                    .frame(maxWidth: .infinity, alignment: side == .left ? .leading : .trailing)
                    .padding(.horizontal, 8)
                    .padding(.top, store.titlebarHeight + 8)
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
            }
            WindowOverlays()
        }
        .background(Color.difWindow)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onDrop(of: [UTType.fileURL], delegate: FileDropDelegate(side: $dropSide, sideAt: { $0.x < width / 2 ? .left : .right }) { urls, side in
            store.dropFolders(urls, on: side ?? .left)
        })
        // White space counts in which files differ, too.
        .onChange(of: store.settings.ignoreWhitespace) { _, _ in store.compareFolders() }
        .ignoresSafeArea()
    }
}

private struct FolderComparisonHeader: View {
    let folders: FolderComparisonModel
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 8) {
            Text(L("Compare Folders", "比较文件夹"))
                .font(.ui(size: 13, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
                .fixedSize()
            if folders.left != nil || folders.right != nil {
                chip(.left)
                IconButton(symbol: "arrow.left.arrow.right", help: L("Swap Sides", "交换两侧"), size: 12) { store.swapComparedFolders() }
                chip(.right)
            }
            Spacer(minLength: 0)
            let both = folders.left != nil && folders.right != nil
            IconButton(symbol: folders.includesIgnored ? "eye" : "eye.slash",
                       help: folders.includesIgnored ? L("Files git ignores are compared too", "被 Git 忽略的文件也在比较")
                                                     : L("Compare files git ignores too", "把被 Git 忽略的文件也比较进来"),
                       isActive: folders.includesIgnored, size: 12, isEnabled: both) { store.toggleIgnoredInFolders() }
            IconButton(symbol: store.settings.flatList ? "list.bullet" : "list.bullet.indent",
                       help: L("Toggle Tree / Flat List", "切换 目录树 / 平铺列表"), size: 12, isEnabled: both) {
                store.settings.flatList.toggle()
                store.settings.save()
            }
            IconButton(symbol: "arrow.clockwise", help: store.tip(L("Compare Again", "重新比较"), "git.refresh"), size: 11.5, isEnabled: both) {
                store.compareFolders()
            }
        }
        .padding(.leading, store.isFullScreen ? 14 : 84)
        .padding(.trailing, 10)
        .frame(height: store.titlebarHeight)
        .frame(maxWidth: .infinity)
        .background(WindowDragArea())
        .background(Color.difWindow)
    }

    /// A side's folder; a click picks another.
    private func chip(_ side: Side) -> some View {
        let folder = folders.folder(side)
        return Button { store.chooseComparedFolder(side) } label: {
            HStack(spacing: 5) {
                Image(systemName: "folder.fill").font(.ui(size: 10.5)).foregroundStyle(Color(NSColor(hex: 0x7C9CCB)))
                Text(folder.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? L("Choose…", "选择…"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(folder == nil ? Color.difText3 : Color.difText2)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .padding(.horizontal, 8)
            .frame(height: UI.s(22))
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help((folder?.path).map { $0 + "\n" + L("Click to choose another folder", "点击换一个文件夹") } ?? "")
    }
}

/// A side with no folder yet, or the one it has while the other is still missing.
private struct FolderWell: View {
    let folders: FolderComparisonModel
    let side: Side
    @Environment(AppStore.self) private var store

    var body: some View {
        let folder = folders.folder(side)
        VStack(spacing: 10) {
            Image(systemName: folder == nil ? "folder.badge.plus" : "folder.fill")
                .font(.ui(size: 30, weight: .light))
                .foregroundStyle(folder == nil ? Color.difText3 : Color(NSColor(hex: 0x7C9CCB)))
            Text(folder?.lastPathComponent ?? (side == .left ? L("Folder on the Left", "左侧的文件夹") : L("Folder on the Right", "右侧的文件夹")))
                .font(.ui(size: 14, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
            Text(folder.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? L("Drop a folder here", "把文件夹拖到这里"))
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText3)
                .lineLimit(1)
                .truncationMode(.head)
            Button(folder == nil ? L("Choose Folder…", "选择文件夹…") : L("Choose Another…", "换一个…")) { store.chooseComparedFolder(side) }
                .controlSize(.regular)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.difText3.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: folder == nil ? [5, 4] : []))
        }
    }
}

private struct FolderComparisonList: View {
    @Bindable var folders: FolderComparisonModel
    @Environment(AppStore.self) private var store
    @State private var kept = Kept<ListingKey, [ChangeRow]>()

    var body: some View {
        let changes = folders.outcome?.changes ?? []
        let key = folders.listingKey(flat: store.settings.flatList)
        let rows = kept.value(for: key) {
            ChangeTree.sideRows(changes: changes, flat: key.flat, collapsed: folders.collapsed, filter: key.filter)
        }
        VStack(spacing: 0) {
            if changes.count > 8 || !folders.filter.isEmpty {
                FilterField(text: $folders.filter, placeholder: L("Filter files", "筛选文件"))
            }
            if let outcome = folders.outcome {
                if changes.isEmpty {
                    EmptyListState(symbol: "equal.circle", title: L("No differences", "没有差异"), detail: Self.summary(outcome))
                } else if rows.isEmpty {
                    EmptyListState(symbol: "line.3.horizontal.decrease.circle", title: L("No files match", "没有匹配的文件"), detail: "")
                } else {
                    list(rows)
                }
                if !changes.isEmpty || !outcome.unreadable.isEmpty || folders.isComparing || store.overwriting != nil || store.isUndoing { footer(outcome) }
            } else {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    if let progress = folders.progress {
                        Text(L("\(progress.done) of \(progress.total) files", "已比较 \(progress.done) / \(progress.total) 个文件"))
                            .font(.ui(size: 11.5)).foregroundStyle(Color.difText3).monospacedDigit()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.difPanel)
        .onChange(of: folders.selectedID) { _, _ in store.folderSelectionChanged() }
    }

    private func list(_ rows: [ChangeRow]) -> some View {
        KeyboardList(rows: rows, selection: $folders.selectedID, multiSelection: $folders.pickedIDs, focusToken: store.listFocusToken,
                     onKey: { event, row in handleKey(event, row, rows) },
                     onDoubleClick: { row in if row.file != nil { store.focusViewer() } else { toggle(row) } },
                     menu: { row in menu(row) }) { row, _, _ in
            ChangeRowView(row: row, directoriesFrom: store.settings.flatList ? "" : nil, isBetweenFolders: true) { toggle(row) }
        }
    }

    private func footer(_ outcome: FolderComparison.Outcome) -> some View {
        HStack(spacing: 6) {
            if folders.isComparing || store.overwriting != nil || store.isUndoing {
                ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: UI.s(12), height: UI.s(12))
            }
            Text(doing ?? Self.summary(outcome)).font(.ui(size: 11)).foregroundStyle(Color.difText3).lineLimit(2).monospacedDigit()
            Spacer(minLength: 0)
            if let overwriting = store.overwriting {
                IconButton(symbol: "xmark", help: L("Stop after this file", "复制完这个文件就停"), size: 10, isEnabled: !overwriting.stops) { store.stopOverwriting() }
                    .frame(height: UI.s(14))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .overlay(alignment: .top) { Rectangle().fill(Color.difHairline).frame(height: 1) }
        .help(outcome.unreadable.isEmpty ? "" : L("Could not be read:", "无法读取：") + "\n" + outcome.unreadable.prefix(10).joined(separator: "\n"))
    }

    /// What is being done with the files (#201).
    private var doing: String? {
        if let overwriting = store.overwriting {
            return L("Copying… \(overwriting.done) of \(overwriting.total)", "正在复制… \(overwriting.done) / \(overwriting.total)")
        }
        return store.isUndoing ? L("Undoing…", "正在撤销…") : nil
    }

    /// What is not in the list: how much is the same, and what was left out.
    static func summary(_ outcome: FolderComparison.Outcome) -> String {
        var parts = [outcome.same == 1 ? L("1 file is the same", "1 个文件相同") : L("\(outcome.same) files are the same", "\(outcome.same) 个文件相同")]
        if outcome.ignored > 0 {
            parts.append(L("\(outcome.ignored) ignored by git, not compared", "\(outcome.ignored) 项被 Git 忽略，没有比较"))
        }
        if !outcome.unreadable.isEmpty {
            parts.append(L("\(outcome.unreadable.count) could not be read", "\(outcome.unreadable.count) 项无法读取"))
        }
        if outcome.isCut {
            parts.append(L("only the first \(outcome.changes.count) differences are listed", "差异太多，只列出前 \(outcome.changes.count) 个"))
        }
        return parts.joined(separator: " · ")
    }

    private func toggle(_ row: ChangeRow) {
        guard row.file == nil else { return }
        if folders.collapsed.contains(row.id) { folders.collapsed.remove(row.id) } else { folders.collapsed.insert(row.id) }
    }

    private func handleKey(_ event: NSEvent, _ row: ChangeRow?, _ rows: [ChangeRow]) -> Bool {
        switch event.keyCode {
        case 123: // ← folds, or moves to the row above
            guard let row else { return true }
            if row.file == nil, row.isExpanded {
                folders.collapsed.insert(row.id)
            } else if let index = rows.firstIndex(where: { $0.id == row.id }), let parent = rows[..<index].last(where: { $0.depth < row.depth }) {
                folders.selectedID = parent.id
            }
            return true
        case 124: // → unfolds
            if let row, row.file == nil { folders.collapsed.remove(row.id) }
            return true
        case 36, 76: // ↩
            if let row, row.file == nil { toggle(row) } else { store.focusViewer() }
            return true
        case 53:
            if !folders.filter.isEmpty { folders.filter = ""; return true }
            return false
        default:
            return false
        }
    }

    private func menu(_ row: ChangeRow) -> NSMenu? {
        let menu = NSMenu()
        let files = folders.files(under: row.id)
        if row.file != nil, files.count == 1 {
            store.addFolderItems(to: menu, files[0])
            return menu
        }
        store.addOverwriteItems(to: menu, files)
        menu.addItem(.separator())
        guard row.file != nil else {
            menu.addItem(ClosureMenuItem(row.isExpanded ? L("Collapse", "折叠") : L("Expand", "展开")) { toggle(row) })
            menu.addItem(ClosureMenuItem(L("Expand All", "全部展开")) { folders.collapsed.removeAll() })
            return menu
        }
        menu.addItem(ClosureMenuItem(L("Copy Relative Paths", "复制相对路径")) { store.copyPaths(files.map(\.path)) })
        return menu
    }
}
