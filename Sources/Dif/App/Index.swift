import Foundation

/// Prefix every row, so the index and working copy of the same path are independently selectable.
enum StagingTree {
    static func rows(status: RepoStatus, flat: Bool, collapsed: Set<String>, filter: String) -> [ChangeRow] {
        var result: [ChangeRow] = []
        for (prefix, title, changes) in [("s:", L("Staged Changes", "已暂存"), status.stagedChanges),
                                          ("w:", L("Changes", "更改"), status.unstagedChanges)] {
            let visible = changes.filter { filter.isEmpty || $0.path.localizedCaseInsensitiveContains(filter) }
            let id = prefix + "g:all"
            let expanded = !collapsed.contains(id)
            result.append(ChangeRow(id: id, depth: 0, kind: .group(title: title, count: visible.count), isExpanded: expanded))
            if expanded {
                let nested = Set(collapsed.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(2)) })
                result += ChangeTree.rows(changes: visible, flat: flat, collapsed: nested, filter: "", splitUnversioned: false).map {
                    var row = $0; row.id = prefix + row.id; row.depth += 1; return row
                }
            }
        }
        return result
    }
    static func files(for id: String, status: RepoStatus, filter: String = "") -> [FileChange] {
        let list = (id.hasPrefix("s:") ? status.stagedChanges : status.unstagedChanges).filter { filter.isEmpty || $0.path.localizedCaseInsensitiveContains(filter) }
        let bare = String(id.dropFirst(2))
        return bare == "g:all" ? list : ChangeTree.files(for: [bare], in: list)
    }
}

/// Preserve click order while combining adjacent operations of the same kind.
struct StagingQueue {
    struct Request {
        var rowID: String
        var unstage: Bool
        var files: [FileChange]
        var paths: Set<String> { Set(files.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) }) }
    }
    private(set) var queued: [Request] = []
    private(set) var pending: [Request] = []
    var isRunning: Bool { !pending.isEmpty }
    var rowIDs: Set<String> { Set(pending.map(\.rowID)) }

    func accepts(_ files: [FileChange]) -> Bool {
        let paths = Request(rowID: "", unstage: false, files: files).paths
        return !paths.isEmpty && pending.allSatisfy { $0.paths.isDisjoint(with: paths) }
    }
    mutating func enqueue(_ request: Request) {
        queued.append(request)
        pending.append(request)
    }
    mutating func takeBatch() -> [Request] {
        guard let first = queued.first else { return [] }
        let batch = Array(queued.prefix { $0.unstage == first.unstage })
        queued.removeFirst(batch.count)
        return batch
    }
    mutating func acknowledge(_ ids: Set<String>) {
        pending.removeAll { ids.contains($0.rowID) }
    }
}

extension Project {
    func canStage(_ row: ChangeRow) -> Bool {
        guard !isCommitting, activity == nil || stagingQueue.isRunning else { return false }
        return stagingQueue.accepts(StagingTree.files(for: row.id, status: status, filter: filter))
    }
}

extension AppStore {
    func stagingAction(_ row: ChangeRow, in project: Project) {
        guard project.canStage(row) else { return }
        let alreadyRunning = project.stagingQueue.isRunning
        project.stagingQueue.enqueue(.init(rowID: row.id, unstage: row.id.hasPrefix("s:"),
            files: StagingTree.files(for: row.id, status: project.status, filter: project.filter)))
        guard !alreadyRunning else { return }
        runActivity(L("Updating staging area…", "正在更新暂存区…"), in: project) { [weak self] in
            guard let self else { return }
            do {
                while project.stagingQueue.isRunning {
                    var completed: Set<String> = []
                    while !project.stagingQueue.queued.isEmpty {
                        guard await self.viewer.flushEdits() else {
                            await project.refreshAndWait()
                            return
                        }
                        let batch = project.stagingQueue.takeBatch()
                        let files = batch.flatMap(\.files)
                        if batch.first?.unstage == true { try await Git.unstage(files, in: project.url) }
                        else { try await Git.stage(files, in: project.url) }
                        completed.formUnion(batch.map(\.rowID))
                    }
                    await project.refreshAndWait()
                    project.stagingQueue.acknowledge(completed)
                    // Clicks received during the refresh form the next batch.
                }
                if self.currentProject?.id == project.id { self.viewer.reload() }
            } catch {
                await project.refreshAndWait()
                self.showFailure(L("Could not update staging area", "无法更新暂存区"), error)
            }
        }
    }

    func commitModeChanged(_ project: Project) {
        project.selectedChangeID = nil
        project.selectedChangeIDs = []
        project.browsedPath = nil
        syncViewer()
        updateCommitTicks()
    }

    func syncStagingViewer(_ project: Project) {
        let rows = StagingTree.rows(status: project.status, flat: settings.flatList, collapsed: [], filter: project.filter)
        var row = rows.first { $0.id == project.selectedChangeID }
        if row?.file == nil {
            if row != nil { return }
            row = rows.first { $0.file != nil }
            project.selectedChangeID = row?.id
        }
        guard let row, let file = row.file else { viewer.clear(); return }
        let source: DiffRequest.Source = row.id.hasPrefix("s:")
            ? .index(base: project.status.isInitial ? Git.emptyTree : "HEAD") : .worktree(base: file.kind == .conflicted ? project.conflictBase.rev : "")
        let request = DiffRequest(root: project.url, path: file.path, oldPath: file.oldPath, kind: file.kind,
                                  source: source, ignoreWhitespace: settings.ignoreWhitespace)
        if viewer.request == request, !viewer.isDirty { viewer.reload() }
        else { viewer.open(request, preserveScroll: viewer.request?.path == request.path) }
    }
}
