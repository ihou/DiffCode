import AppKit

/// Files of one side of a comparison copied over those of the other (#201): in the window that compares two folders, the
/// ones picked in its list; in the one that compares two files, either of them. Whole files, and never without asking.
struct OverwritingPlan {
    /// The side that is changed.
    var to: Side
    var folder: URL
    var items: [Overwriting.Item]
    /// It was agreed to that the old files go where there is no Trash.
    var withoutTrash = false

    var replaced: Int { items.filter(\.replaces).count }
    var added: Int { items.count - replaced }

    /// The question, of the file at the only item's `from` and `path`, or of all of them.
    var question: String {
        let replaced = replaced, added = added
        if items.count == 1 {
            let new = items[0].from.lastPathComponent, old = (items[0].path as NSString).lastPathComponent
            switch (to, items[0].replaces, new == old) {
            case (.right, true, true): return L("Replace “\(old)” on the right with the one on the left?", "用左侧的“\(old)”覆盖右侧的？")
            case (.left, true, true): return L("Replace “\(old)” on the left with the one on the right?", "用右侧的“\(old)”覆盖左侧的？")
            case (.right, true, false): return L("Replace “\(old)” on the right with “\(new)”?", "用左侧的“\(new)”覆盖右侧的“\(old)”？")
            case (.left, true, false): return L("Replace “\(old)” on the left with “\(new)”?", "用右侧的“\(new)”覆盖左侧的“\(old)”？")
            case (.right, false, _): return L("Copy “\(new)” to the right?", "把“\(new)”复制到右侧？")
            case (.left, false, _): return L("Copy “\(new)” to the left?", "把“\(new)”复制到左侧？")
            }
        }
        switch (to, replaced) {
        case (.right, 0): return L("Copy \(added) files to the right?", "把 \(added) 个文件复制到右侧？")
        case (.left, 0): return L("Copy \(added) files to the left?", "把 \(added) 个文件复制到左侧？")
        case (.right, 1): return L("Replace a file on the right with the one on the left?", "用左侧的文件覆盖右侧的 1 个文件？")
        case (.left, 1): return L("Replace a file on the left with the one on the right?", "用右侧的文件覆盖左侧的 1 个文件？")
        case (.right, let n): return L("Replace \(n) files on the right with those on the left?", "用左侧的文件覆盖右侧的 \(n) 个文件？")
        case (.left, let n): return L("Replace \(n) files on the left with those on the right?", "用右侧的文件覆盖左侧的 \(n) 个文件？")
        }
    }
}

/// How far copying is, for the list's foot.
struct OverwritingProgress {
    var done = 0
    var total: Int
    /// It ends after the file it is at.
    var stops = false
    fileprivate var task: Task<Void, Never>?
}

extension AppStore {
    /// What a menu calls it.
    static func overwriteTitle(_ to: Side, replaced: Int, added: Int) -> String {
        let n = replaced + added
        switch (to, replaced > 0, n) {
        case (.right, true, 1): return L("Replace Right with Left…", "用左侧覆盖右侧…")
        case (.left, true, 1): return L("Replace Left with Right…", "用右侧覆盖左侧…")
        case (.right, true, _): return L("Replace Right with Left (\(n) Files)…", "用左侧覆盖右侧（\(n) 个文件）…")
        case (.left, true, _): return L("Replace Left with Right (\(n) Files)…", "用右侧覆盖左侧（\(n) 个文件）…")
        case (.right, false, 1): return L("Copy to the Right…", "复制到右侧…")
        case (.left, false, 1): return L("Copy to the Left…", "复制到左侧…")
        case (.right, false, _): return L("Copy \(n) Files to the Right…", "把 \(n) 个文件复制到右侧…")
        case (.left, false, _): return L("Copy \(n) Files to the Left…", "把 \(n) 个文件复制到左侧…")
        }
    }

    /// What was done, for the toast and for undoing it; `name` when it was one file.
    static func overwriteSummary(_ to: Side, replaced: Int, added: Int, name: String) -> String {
        switch (to, replaced, added) {
        case (.right, 1, 0): return L("Replaced \(name) on the right", "已覆盖右侧的 \(name)")
        case (.left, 1, 0): return L("Replaced \(name) on the left", "已覆盖左侧的 \(name)")
        case (.right, let n, 0): return L("Replaced \(n) files on the right", "已覆盖右侧的 \(n) 个文件")
        case (.left, let n, 0): return L("Replaced \(n) files on the left", "已覆盖左侧的 \(n) 个文件")
        case (.right, 0, 1): return L("Copied \(name) to the right", "已把 \(name) 复制到右侧")
        case (.left, 0, 1): return L("Copied \(name) to the left", "已把 \(name) 复制到左侧")
        case (.right, 0, let n): return L("Copied \(n) files to the right", "已把 \(n) 个文件复制到右侧")
        case (.left, 0, let n): return L("Copied \(n) files to the left", "已把 \(n) 个文件复制到左侧")
        case (.right, let r, let a): return L("On the right, \(r) replaced and \(a) new", "右侧覆盖了 \(r) 个文件，新增了 \(a) 个")
        case (.left, let r, let a): return L("On the left, \(r) replaced and \(a) new", "左侧覆盖了 \(r) 个文件，新增了 \(a) 个")
        }
    }

    /// Files of a comparison are being copied, or put back: the window waits for them.
    var isOverwriting: Bool { overwriting != nil || (isComparisonWindow && isUndoing) }

    // MARK: Two folders

    /// The menu's ways to copy these files of the folders compared, from either side to the other.
    func addOverwriteItems(to menu: NSMenu, _ files: [FileChange]) {
        for to in [Side.right, .left] {
            guard let plan = overwritingPlan(files, to: to) else { continue }
            let item = ClosureMenuItem(Self.overwriteTitle(to, replaced: plan.replaced, added: plan.added)) { [weak self] in self?.askToOverwrite(plan) }
            item.enabledWhen = { [weak self] in self?.isApplyingEdit == false }
            menu.addItem(item)
        }
    }

    /// Those of `files` that the other side has, to be copied to `to`; nil when it has none of them.
    private func overwritingPlan(_ files: [FileChange], to: Side) -> OverwritingPlan? {
        guard let folder = folders?.folder(to), let from = folders?.folder(to == .right ? .left : .right) else { return nil }
        let onlyThere: FileChange.Kind = to == .right ? .added : .deleted
        let items = files.filter { $0.kind != onlyThere }.map {
            Overwriting.Item(from: from.appendingPathComponent($0.path), path: $0.path, replaces: $0.kind == .modified)
        }
        return items.isEmpty ? nil : OverwritingPlan(to: to, folder: folder, items: items)
    }

    // MARK: Two files

    /// The App Store's edition may change the files picked, but not put another beside them.
    var canOverwriteFiles: Bool { !AppEnvironment.isAppStore }

    /// Whether the file on that side can be replaced with the other: two files, the one replaced on this Mac.
    func canOverwriteFile(_ to: Side) -> Bool {
        canOverwriteFiles && !isOverwriting && viewer.bothFiles?[to.rawValue].url.isSSH == false
    }

    /// The same in the menu of the window that compares two files.
    func addOverwriteFileItems(to menu: NSMenu) {
        let sides = [Side.right, .left].filter(canOverwriteFile)
        if !sides.isEmpty { menu.addItem(.separator()) }
        for to in sides {
            menu.addItem(ClosureMenuItem(Self.overwriteTitle(to, replaced: 1, added: 0)) { [weak self] in self?.askToOverwriteFile(to) })
        }
    }

    func askToOverwriteFile(_ to: Side) {
        guard canOverwriteFile(to), let files = viewer.bothFiles else { return }
        let from = files[to == .right ? 0 : 1]
        // What a link leads to is on screen, and is what is copied and replaced.
        let file = Overwriting.whereItLeads(files[to.rawValue].url)
        let item = Overwriting.Item(from: Overwriting.whereItLeads(from.url), path: file.lastPathComponent, replaces: true)
        var note: String?
        if from.isChanged {
            note = to == .right ? L("What was typed on the left is not saved: the file on disk is copied.", "在左侧改动的内容没有保存，复制的是磁盘上的文件。")
                                : L("What was typed on the right is not saved: the file on disk is copied.", "在右侧改动的内容没有保存，复制的是磁盘上的文件。")
        }
        askToOverwrite(OverwritingPlan(to: to, folder: file.deletingLastPathComponent(), items: [item]), note: note)
    }

    // MARK: Asking and doing

    /// Always asked, with the folder that is changed and the files.
    private func askToOverwrite(_ plan: OverwritingPlan, note: String? = nil) {
        let replaced = plan.replaced, added = plan.added
        let folder = (plan.folder.path as NSString).abbreviatingWithTildeInPath
        var message = [L("This changes \(folder)", "会改动 \(folder)")]
        if replaced > 0, added == 1 {
            message.append(L("One of the files is not there yet, and is added.", "其中 1 个文件那边没有，会新建。"))
        } else if replaced > 0, added > 0 {
            message.append(L("\(added) of the files are not there yet, and are added.", "其中 \(added) 个文件那边没有，会新建。"))
        }
        if let note { message.append(note) }
        if replaced > 0 {
            message.append(replaced == 1 ? L("The old file goes to the Trash. ⌘Z brings it back.", "旧文件会移到废纸篓，也可以用 ⌘Z 撤销。")
                                         : L("The old files go to the Trash. ⌘Z brings them back.", "旧文件会移到废纸篓，也可以用 ⌘Z 撤销。"))
        }
        var request = DialogRequest(style: replaced > 0 ? .destructive : .info, symbol: plan.to == .right ? "arrow.right" : "arrow.left",
                                    title: plan.question, message: message.joined(separator: "\n"),
                                    confirmTitle: replaced > 0 ? L("Replace", "覆盖") : L("Copy", "复制"),
                                    onConfirm: { [weak self] in self?.overwrite(plan) })
        if folders != nil {
            let changes = plan.items.map { FileChange(path: $0.path, oldPath: nil, kind: $0.replaces ? .modified : .added) }
            (request.items, request.hiddenCount) = DialogRequest.files(changes, limit: 8)
        }
        ask(request)
    }

    private func overwrite(_ plan: OverwritingPlan) {
        guard !isApplyingEdit else { return }
        isApplyingEdit = true
        let total = plan.items.count, step = max(1, total / 200)
        overwriting = OverwritingProgress(total: total)
        overwriting?.task = Task { @MainActor [weak self] in
            let done: Result<Overwriting.Outcome, Error>
            do {
                done = .success(try await Overwriting.overwrite(plan.items, in: plan.folder, withoutTrash: plan.withoutTrash) { done in
                    guard done % step == 0 else { return }
                    Task { @MainActor in
                        guard let self, let before = self.overwriting?.done, before < done else { return }
                        self.overwriting?.done = done
                    }
                })
            } catch { done = .failure(error) }
            self?.overwritten(plan, done)
        }
    }

    /// Ends it after the file it is at.
    func stopOverwriting() {
        overwriting?.stops = true
        overwriting?.task?.cancel()
    }

    func overwritten(_ plan: OverwritingPlan, _ done: Result<Overwriting.Outcome, Error>) {
        isApplyingEdit = false
        overwriting = nil
        defer { overwritingEnded() }
        let outcome: Overwriting.Outcome
        switch done {
        case .success(let it): outcome = it
        case .failure(let error): return showFailure(L("Nothing was copied", "没有复制"), error)
        }
        let paths = Set(outcome.record.entries.map(\.path))
        if let first = outcome.record.entries.first {
            let name = (first.path as NSString).lastPathComponent
            pushUndo(UndoItem(record: outcome.record, projectID: UUID(),
                              summary: Self.overwriteSummary(plan.to, replaced: outcome.replaced, added: outcome.added, name: name)))
            showUndoToast()
            if folders != nil { takeOutOfFolders(paths, plan) } else { readOverwritten(plan) }
        } else {
            outcome.record.discard()
        }
        let withoutTrash = outcome.refused.filter(\.hasNoTrash), refused = outcome.refused.filter { !$0.hasNoTrash }
        var again: (() -> Void)?
        if let reason = withoutTrash.first?.reason {
            let left = Set(withoutTrash.map(\.path))
            let rest = OverwritingPlan(to: plan.to, folder: plan.folder, items: plan.items.filter { left.contains($0.path) }, withoutTrash: true)
            again = { [weak self] in self?.askToGoWithoutTrash(rest, reason) }
        }
        guard !refused.isEmpty else {
            again?()
            return
        }
        let name = (refused[0].path as NSString).lastPathComponent
        var request = DialogRequest(style: .caution, symbol: "exclamationmark.triangle",
                                    title: refused.count == 1 ? L("“\(name)” was not copied", "“\(name)”没有复制")
                                                              : L("\(refused.count) files were not copied", "\(refused.count) 个文件没有复制"),
                                    confirmTitle: L("OK", "好"), cancelTitle: nil)
        if refused.allSatisfy({ $0.reason == refused[0].reason }) {
            request.message = refused[0].reason
            request.items = refused.prefix(8).map {
                .init(title: ($0.path as NSString).lastPathComponent, detail: ($0.path as NSString).deletingLastPathComponent, path: $0.path)
            }
        } else {
            request.items = refused.prefix(8).map { .init(title: $0.path, detail: $0.reason, symbol: "doc.text") }
            request.width = 620
        }
        request.hiddenCount = max(0, refused.count - 8)
        if let again {
            request.onConfirm = again
            request.onCancel = again
        }
        ask(request)
    }

    /// Files the Trash did not take were left as they are, until this is agreed to.
    private func askToGoWithoutTrash(_ plan: OverwritingPlan, _ reason: String) {
        let name = (plan.items[0].path as NSString).lastPathComponent
        var request = DialogRequest(style: .destructive, symbol: "exclamationmark.triangle",
                                    title: plan.items.count == 1 ? L("“\(name)” could not be moved to the Trash", "“\(name)”无法移到废纸篓")
                                                                 : L("\(plan.items.count) files could not be moved to the Trash", "\(plan.items.count) 个文件无法移到废纸篓"),
                                    message: plan.items.count == 1
                                        ? L("It was left as it is. Replaced anyway, the old file can only be brought back with ⌘Z, until this window is closed.",
                                            "所以没有覆盖。仍然覆盖的话，旧文件只能在关闭这个窗口之前用 ⌘Z 找回。")
                                        : L("They were left as they are. Replaced anyway, the old files can only be brought back with ⌘Z, until this window is closed.",
                                            "所以没有覆盖。仍然覆盖的话，旧文件只能在关闭这个窗口之前用 ⌘Z 找回。"),
                                    output: reason,
                                    confirmTitle: L("Replace Anyway", "仍然覆盖"),
                                    onConfirm: { [weak self] in self?.overwrite(plan) })
        (request.items, request.hiddenCount) = DialogRequest.files(plan.items.map { FileChange(path: $0.path, oldPath: nil, kind: .modified) }, limit: 8)
        ask(request)
    }

    // MARK: Afterwards

    /// The file that was replaced, as it is now. Typed over, ⌘Z there brings the typing back. It need not be on that side
    /// any more, or in the window.
    private func readOverwritten(_ plan: OverwritingPlan) {
        let replaced = plan.folder.appendingPathComponent(plan.items[0].path).path
        let files = viewer.bothFiles ?? []
        if let side = [Side.left, .right].first(where: { files.indices.contains($0.rawValue) && files[$0.rawValue].isChanged
                && Overwriting.whereItLeads(files[$0.rawValue].url).path == replaced }) {
            readTexts([(files[side.rawValue].url, side)])
        } else {
            readWrittenTexts()
        }
    }

    /// Copied files are the same on both sides now, and leave the list. Of other folders by now, or the two swapped, it is
    /// not known what is.
    private func takeOutOfFolders(_ paths: Set<String>, _ plan: OverwritingPlan) {
        guard let folders else { return }
        let from = folders.folder(plan.to == .right ? .left : .right)
        guard !folders.isComparing, folders.folder(plan.to) == plan.folder,
              from?.appendingPathComponent(plan.items[0].path) == plan.items[0].from else { return compareFolders() }
        folders.takeOut(paths, flat: settings.flatList)
        if let change = folders.selectedChange {
            for id in ChangeTree.ancestors(of: change.path, in: folders.collapsed) { folders.collapsed.remove(id) }
        } else {
            viewer.clear()
        }
        folderSelectionChanged()
    }

    /// Something was undone in a window that compares: what it shows is no longer so.
    func compareAgain() {
        if folders != nil { compareFolders() } else { readWrittenTexts() }
    }

    /// Whether ⌘Z brings back the file that was replaced rather than what was typed before: nothing was typed since.
    var undoesOverwriting: Bool { comparesTexts && canUndoEdit && viewer.bothFiles?.allSatisfy { !$0.isChanged } == true }

    /// Closing or quitting was asked for while files are copied: `then` is told when that is over, and whether to go on.
    /// Not over what could not be done.
    func waitForOverwriting(_ message: String, then: @escaping (Bool) -> Void) {
        showToast(message)
        afterOverwriting = then
    }

    func overwritingEnded() {
        guard let then = afterOverwriting else { return }
        afterOverwriting = nil
        // Once a dialog about it is up.
        DispatchQueue.main.async { [weak self] in then(self?.dialog == nil) }
    }
}
