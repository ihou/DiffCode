import AppKit
import SwiftUI

/// The changes of every repository in a group, in one list (#32): a header per repository with its changes under it,
/// as its own Changes list has them.
enum GroupChangeTree {
    struct Member {
        var id: UUID
        var title: String
        var branch: String?
        /// Those its own list shows: of the folder it is narrowed to, if it is.
        var changes: [FileChange]
        /// The folders and groups folded in the repository's own list; folded here too.
        var collapsed: Set<String>
        /// The folder its rows start at, "" for the repository's top.
        var from = ""
        /// Its tests are under a header of their own.
        var filesApart = false
    }

    static func headerID(_ project: UUID) -> String { "r:" + project.uuidString }

    /// A row of a repository's own list, as the group's list knows it.
    static func id(_ project: UUID, _ row: String) -> String { project.uuidString + "|" + row }

    /// The repository and the row of its own list an id of the group's list stands for; no row for its header.
    static func split(_ id: String) -> (project: UUID, row: String?)? {
        if id.hasPrefix("r:") { return UUID(uuidString: String(id.dropFirst(2))).map { ($0, nil) } }
        guard let bar = id.firstIndex(of: "|"), let project = UUID(uuidString: String(id[..<bar])) else { return nil }
        return (project, String(id[id.index(after: bar)...]))
    }

    /// The repositories with changes `filter` keeps, in turn. Under each header, its changes as its own list shows
    /// them, except that the tracked ones need no "Changes" header of their own: new files keep theirs.
    static func rows(members: [Member], flat: Bool, folded: Set<String>, filter: FileFilter) -> [ChangeRow] {
        var rows: [ChangeRow] = []
        for member in members {
            // In the staging-area mode (#35) Staged and Unstaged each keep their header.
            let staging = member.changes.contains { $0.stage != nil }
            let own = ChangeTree.rows(from: member.from, changes: member.changes, flat: flat,
                                      collapsed: staging ? member.collapsed : member.collapsed.subtracting(["g:changes"]),
                                      filter: filter, splitUnversioned: true, filesApart: member.filesApart)
            // Files, not rows: a file both staged and not (#35) counts once.
            let count = Set(visible(member, filter: filter).map(\.path)).count
            guard count > 0 else { continue }
            let header = headerID(member.id)
            let open = !folded.contains(header)
            rows.append(ChangeRow(id: header, depth: 0, kind: .repository(title: member.title, branch: member.branch, count: count),
                                  isExpanded: open))
            guard open else { continue }
            var apart = false
            for row in own where staging || row.id != "g:changes" {
                if row.id == "g:unversioned" || ChangeTree.apartHeaders.contains(row.id) { apart = true }
                rows.append(ChangeRow(id: id(member.id, row.id), depth: row.depth + (staging || apart ? 1 : 0), kind: row.kind,
                                      isExpanded: row.isExpanded))
            }
        }
        return rows
    }

    /// A repository's changes a filter typed over the list keeps.
    static func visible(_ member: Member, filter: FileFilter) -> [FileChange] {
        ChangeTree.passing(member.changes, filter, from: member.from)
    }

    /// The files `ids` stand for in each repository (a header for all of them), in the order of `members`.
    static func files(for ids: Set<String>, in members: [Member], filter: FileFilter) -> [(project: UUID, files: [FileChange])] {
        var own: [UUID: Set<String>] = [:]
        var whole = Set<UUID>()
        for id in ids {
            guard let (project, row) = split(id) else { continue }
            if let row { own[project, default: []].insert(row) } else { whole.insert(project) }
        }
        return members.compactMap { member in
            let visible = visible(member, filter: filter)
            let files = whole.contains(member.id) ? visible : ChangeTree.files(for: own[member.id] ?? [], in: visible, filesApart: member.filesApart)
            return files.isEmpty ? nil : (member.id, files)
        }
    }

    /// Every file in list order, folded or not, but for the tests folded away: what Next and Previous File walk through.
    static func orderedFiles(members: [Member], flat: Bool, filter: FileFilter, picked: String? = nil) -> [(project: UUID, change: FileChange)] {
        let picked = picked.flatMap(split)
        return members.flatMap { member in
            let files = ChangeTree.orderedFiles(from: member.from, changes: member.changes, flat: flat, filter: filter, splitUnversioned: true,
                                                filesApart: member.filesApart)
            return FilesApart(isOn: member.filesApart, collapsed: member.collapsed)
                .reached(files, picked: picked?.project == member.id ? picked?.row : nil).map { (member.id, $0) }
        }
    }
}

/// A group's changes on screen (#32): picking its files, ticking them, rolling them back and committing them, each in
/// its own repository. The repository whose file the viewer shows is the current project meanwhile, so the viewer,
/// the file tree and the terminal follow it.
extension AppStore {
    /// The group whose changes the list column shows, if it still has repositories.
    var groupInView: String? {
        guard let folder = selectedGroup, projectGroups.contains(folder), !groupProjects(folder).isEmpty else { return nil }
        return folder
    }

    /// The projects of a group, top to bottom as the sidebar lists them, work trees and nested repositories included.
    func groupProjects(_ folder: String) -> [Project] {
        let paths = projects.map(\.key)
        let parents = projectParents
        let owners = projects.map { project in project.worktreeOf.flatMap { id in projects.firstIndex { $0.id == id } } }
        let groups = self.groups
        return ProjectTree.rows(paths: paths, owners: owners, order: projectReadingOrder).compactMap { row in
            let top = ProjectTree.ancestors(of: row.index, parents: parents).last ?? row.index
            return groups.key(of: paths[top]) == folder ? projects[row.index] : nil
        }
    }

    func isInGroup(_ project: Project, _ folder: String) -> Bool { groupProjects(folder).contains { $0.id == project.id } }

    /// What a repository goes by in its group's list: its path from the group's folder, or a work tree's name.
    func groupTitle(_ project: Project, in folder: String) -> String {
        guard project.displayName == nil, project.worktreeOf == nil, project.key.hasPrefix(folder + "/") else { return project.name }
        return String(project.key.dropFirst(folder.count + 1))
    }

    /// The title over its changes there: with the folder it is narrowed to, as only what changed in that is below.
    private func groupHeading(_ project: Project, in folder: String) -> String {
        let title = groupTitle(project, in: folder)
        return project.listedFrom.isEmpty ? title : title + " › " + project.listedFrom
    }

    func groupMembers(_ folder: String, projects: [Project]? = nil) -> [GroupChangeTree.Member] {
        (projects ?? groupProjects(folder)).map {
            let apart = $0.changesApart(filter: groupFileFilter)
            return GroupChangeTree.Member(id: $0.id, title: groupHeading($0, in: folder), branch: $0.status.branch, changes: $0.listed,
                                          collapsed: apart.collapsed, from: $0.listedFrom, filesApart: apart.isOn)
        }
    }

    /// What the group's list is made from.
    func groupListingKey(_ folder: String, _ projects: [Project]) -> ListingKey {
        ListingKey(parts: projects.map { project in
            var part = project.changesPart(filter: groupFileFilter)
            part.title = groupHeading(project, in: folder)
            part.onlyConflicts = false
            return part
        }, flat: settings.grouping.isFlat, grouping: settings.grouping, filter: groupFileFilter, folded: groupFolded)
    }

    func groupListing(_ members: [GroupChangeTree.Member]) -> ChangeListing {
        ChangeListing(rows: GroupChangeTree.rows(members: members, flat: settings.flatList, folded: groupFolded, filter: groupFileFilter),
                      files: members.map { FilesByPlace(changes: $0.changes, filter: groupFileFilter, split: true, from: $0.from, filesApart: $0.filesApart) })
    }

    /// A row's tick: a file's own, or whether all, some or none of the files under a header or folder go in. `members`
    /// are the group's repositories, in the order of the listing's files.
    func groupInclusion(_ row: ChangeRow, members: [Project], _ listing: ChangeListing) -> Inclusion {
        guard let (id, own) = GroupChangeTree.split(row.id), let index = members.firstIndex(where: { $0.id == id }),
              listing.files.indices.contains(index) else { return .off }
        let project = members[index]
        if let file = row.file { return project.inclusion(file) }
        return listing.files[index].inclusion(of: own, file: project.inclusion)
    }

    /// A click on a group in the sidebar: the changes of all its repositories in the list column.
    func selectGroup(_ folder: String) {
        let members = groupProjects(folder)
        guard !members.isEmpty else { return }
        projectPicks.clear()
        unfoldRail(for: folder)
        if selectedGroup != folder {
            selectedGroup = folder
            groupSelection = nil
            groupSelectedIDs = []
            groupFilter = ""
        }
        if !listVisible { listVisible = true }
        let current = members.first { $0.id == selectedProjectID }
        let active = [current].compactMap { $0 }.first { !$0.listed.isEmpty } ?? members.first { !$0.listed.isEmpty } ?? current ?? members[0]
        for project in members { project.refresh() }
        Project.checkForCodex(members)
        activate(active, row: active.selectedChangeID.flatMap { id in
            active.listed.contains { ChangeRow.fileID($0) == id } ? id : nil
        })
    }

    /// Makes `project` the one on screen without leaving the group, showing the row of its list given (if a file).
    func activate(_ project: Project, row: String?) {
        if project.tab != .changes { project.tab = .changes }
        if project.comparison != nil {
            project.comparison = nil
            project.clearCompared()
            project.compareSelectedID = nil
            project.compareError = nil
        }
        project.browsedPath = nil
        if let row { project.selectedChangeID = row }
        if selectedProjectID != project.id {
            selectedProjectID = project.id
            persistProjects()
        }
        updateDormancy()
        if let row, row.hasPrefix("f:") {
            changeSelectionChanged(project)
        } else {
            syncViewer()
        }
        if let id = project.selectedChangeID, id.hasPrefix("f:") { groupSelection = GroupChangeTree.id(project.id, id) }
    }

    /// The group's list selected a row: a file is shown, in its repository.
    func pickInGroup(_ id: String?) {
        groupSelection = id
        guard let id, let (projectID, row) = GroupChangeTree.split(id), let row, row.hasPrefix("f:"),
              let project = project(projectID) else { return }
        activate(project, row: row)
    }

    /// Keeps the list's highlight on what the viewer shows when the repository on screen moved its own selection
    /// (its file was committed or rolled back, and the next one came up).
    func followActiveSelection() {
        guard let folder = groupInView, let project = currentProject, isInGroup(project, folder),
              let id = project.selectedChangeID, id.hasPrefix("f:") else { return }
        let composite = GroupChangeTree.id(project.id, id)
        guard groupSelection != composite else { return }
        if groupSelection == nil || GroupChangeTree.split(groupSelection!)?.row?.hasPrefix("f:") == true {
            groupSelection = composite
        }
    }

    /// The repository on screen has nothing left to show: the next one with changes takes its place.
    func moveOnInGroup(from project: Project) {
        guard let folder = groupInView, project.id == selectedProjectID, project.listed.isEmpty,
              let next = groupProjects(folder).first(where: { !$0.listed.isEmpty }) else { return }
        activate(next, row: nil)
    }

    /// The files the list's selection stands for, by repository.
    func groupSelectedFiles() -> [(project: Project, files: [FileChange])] {
        guard let folder = groupInView else { return [] }
        var ids = groupSelectedIDs
        if let id = groupSelection { ids.insert(id) }
        return groupFiles(for: ids, in: folder)
    }

    func groupFiles(for ids: Set<String>, in folder: String) -> [(project: Project, files: [FileChange])] {
        GroupChangeTree.files(for: ids, in: groupMembers(folder), filter: groupFileFilter).compactMap { part in
            project(part.project).map { ($0, part.files) }
        }
    }

    /// What a row's menu acts on: the whole selection when the row is part of it, otherwise that row.
    func groupEditTargets(for row: ChangeRow, in folder: String) -> [(project: Project, files: [FileChange])] {
        if groupSelectedIDs.count > 1, groupSelectedIDs.contains(row.id) { return groupSelectedFiles() }
        return groupFiles(for: [row.id], in: folder)
    }

    func toggleGroupInclusion(_ parts: [(project: Project, files: [FileChange])]) {
        guard !parts.isEmpty else { return }
        // Partly ticked becomes wholly ticked, as a mixed checkbox does.
        let on = !parts.allSatisfy { part in part.files.allSatisfy { part.project.inclusion($0) == .on } }
        // In the staging-area mode (#35), one step in every repository, so that one ⌘Z takes it back.
        let staging = parts.filter { $0.project.isStaging }
        if !staging.isEmpty { setStaged(on, staging) }
        for part in parts where !part.project.isStaging { part.project.setIncluded(on, part.files) }
    }

    /// Folds a repository's header, or a folder of its list.
    func toggleGroupRow(_ row: ChangeRow) {
        guard row.file == nil, let (projectID, own) = GroupChangeTree.split(row.id) else { return }
        guard let own else {
            if groupFolded.remove(row.id) == nil { groupFolded.insert(row.id) }
            return
        }
        guard let project = project(projectID) else { return }
        project.fold(own, row.isExpanded, in: \.collapsed, filter: groupFileFilter)
    }

    func setGroupRow(_ row: ChangeRow, expanded: Bool) {
        guard row.file == nil, row.isExpanded != expanded else { return }
        toggleGroupRow(row)
    }

    func expandAllInGroup(_ folder: String) {
        groupFolded = []
        for project in groupProjects(folder) { project.unfoldAll(in: \.collapsed) }
    }

    /// Where Next or Previous File goes through every repository's files; nil at either end.
    func groupStepTarget(_ folder: String, _ delta: Int) -> (project: Project, change: FileChange)? {
        let files = GroupChangeTree.orderedFiles(members: groupMembers(folder), flat: settings.flatList, filter: groupFileFilter, picked: groupSelection)
        guard !files.isEmpty else { return nil }
        let current = files.firstIndex { GroupChangeTree.id($0.project, ChangeRow.fileID($0.change)) == groupSelection }
        let index = current.map { $0 + delta } ?? (delta > 0 ? 0 : files.count - 1)
        guard files.indices.contains(index), let project = project(files[index].project) else { return nil }
        return (project, files[index].change)
    }

    /// Picks `change` of `project` in the group's list, unfolding what hides it.
    func showInGroup(_ change: FileChange, of project: Project) {
        groupFolded.remove(GroupChangeTree.headerID(project.id))
        project.unfold(change, in: \.collapsed, apart: project.changesApart(filter: groupFileFilter), but: "g:changes")
        pickInGroup(GroupChangeTree.id(project.id, ChangeRow.fileID(change)))
    }

    func refreshGroup(_ folder: String) {
        for project in groupProjects(folder) {
            project.invalidateFiles()
            project.refresh()
        }
        viewer.reload()
    }

    // MARK: Rollback and delete

    /// Rolls back files of several repositories, asking once.
    func rollbackInGroup(_ parts: [(project: Project, files: [FileChange])]) {
        let parts = parts.map { ($0.project, $0.files.filter(Self.canRollback)) }.filter { !$0.1.isEmpty }
        guard !parts.isEmpty else {
            showToast(L("Select changed files to roll back", "先选中要回滚的变更文件"))
            return
        }
        if parts.count == 1 {
            rollback(parts[0].1, in: parts[0].0)
            return
        }
        lookIntoSubmodules(parts) { [weak self] parts, notes in self?.askToRollBackInGroup(parts, notes: notes) }
    }

    private func askToRollBackInGroup(_ parts: [(project: Project, files: [FileChange])], notes: [String]) {
        let total = parts.reduce(0) { $0 + $1.1.count }
        var request = DialogRequest(style: .destructive, symbol: "arrow.uturn.backward",
                                    title: L("Roll back \(total) files in \(parts.count) repositories?", "回滚 \(parts.count) 个仓库里的 \(total) 个文件？"),
                                    confirmTitle: L("Roll Back", "回滚"))
        request.message = L("Their local changes will be discarded. ⌘Z brings all of them back.",
                            "这些文件的本地修改会被丢弃，可以用 ⌘Z 一次全部撤销。")
        if parts.contains(where: { $0.files.contains { $0.isSubmodule && $0.kind != .added } }) {
            request.message += " " + L("Submodules go back to the commits recorded in their repositories.", "子模块会回到所在仓库记录的提交。")
        }
        for note in notes { request.message += "\n\n" + note }
        request.items = repositoryItems(parts)
        request.onConfirm = { [weak self] in self?.rollbackNow(parts) }
        ask(request)
    }

    /// Moves new files of several repositories to the Trash, asking once.
    func deleteInGroup(_ parts: [(project: Project, files: [FileChange])]) {
        let parts = parts.map { ($0.project, $0.files.filter(Self.canDelete)) }.filter { !$0.1.isEmpty }
        guard !parts.isEmpty else {
            showToast(L("Select new files to delete", "先选中要删除的新文件"))
            return
        }
        if parts.count == 1 {
            delete(parts[0].1, in: parts[0].0)
            return
        }
        let total = parts.reduce(0) { $0 + $1.1.count }
        var request = DialogRequest(style: .destructive, symbol: "trash",
                                    title: L("Move \(total) new files in \(parts.count) repositories to the Trash?",
                                             "把 \(parts.count) 个仓库里的 \(total) 个新文件移到废纸篓？"),
                                    confirmTitle: L("Move to Trash", "移到废纸篓"))
        request.message = L("New files only. They can be taken out of the Trash, or all brought back with ⌘Z.",
                            "只会移动新增的文件。可以从废纸篓里找回，也可以用 ⌘Z 一次全部撤销。")
        request.items = repositoryItems(parts)
        request.onConfirm = { [weak self] in self?.deleteNow(parts) }
        ask(request)
    }

    private func repositoryItems(_ parts: [(Project, [FileChange])]) -> [DialogRequest.Item] {
        let folder = groupInView ?? ""
        return parts.map { project, files in
            DialogRequest.Item(title: groupTitle(project, in: folder),
                               detail: files.count == 1 ? files[0].path : L("\(files.count) files", "\(files.count) 个文件"),
                               symbol: "folder")
        }
    }

    // MARK: Commit

    /// The message typed under the group's list.
    func groupMessage(_ folder: String) -> String { groupMessages[folder] ?? "" }

    /// One message, a commit in each repository with ticked files, as the IDE commits several repositories at once.
    func commitGroup() {
        guard let folder = groupInView, !isGroupCommitting else { return }
        let message = groupMessage(folder)
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast(L("Write a commit message first", "先写提交说明"))
            focusCommitMessage()
            return
        }
        let picked = groupProjects(folder).filter { !$0.includedChanges.isEmpty }
        guard !picked.isEmpty else {
            showToast(nothingToCommitHint(staging: settings.useStagingArea))
            return
        }
        if let busy = picked.first(where: { $0.status.operation != nil }), let operation = busy.status.operation {
            showToast(L("A \(operation.command) is in progress in \(groupTitle(busy, in: folder)) · finish it in its own list first",
                        "\(groupTitle(busy, in: folder)) 正在进行 \(operation.command) · 请先在它自己的列表里完成"))
            return
        }
        guard viewer.saveEdits() else { return }
        isGroupCommitting = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            var done: [(project: Project, result: WorkingTree.CommitResult)] = []
            var failed: (project: Project, error: Error)?
            var files = 0
            for project in picked {
                project.isCommitting = true
                do {
                    let (result, _) = try await self.commitTicked(in: project, message: message, amend: false)
                    done.append((project, result))
                    files += result.fileCount
                } catch {
                    project.refresh()
                    if failed == nil { failed = (project, error) }
                }
                project.isCommitting = false
            }
            self.isGroupCommitting = false
            if failed == nil, self.groupMessage(folder) == message { self.groupMessages[folder] = "" }
            if !done.isEmpty {
                let count = files == 1 ? L("1 file", "1 个文件") : L("\(files) files", "\(files) 个文件")
                let text = done.count == 1
                    ? L("Committed \(count) to \(self.groupTitle(done[0].project, in: folder)) · \(done[0].result.shortHash)",
                        "已提交 \(count) 到 \(self.groupTitle(done[0].project, in: folder)) · \(done[0].result.shortHash)")
                    : L("Committed \(count) to \(done.count) repositories", "已提交 \(count) 到 \(done.count) 个仓库")
                self.showToast(text, action: ToastAction(title: done.count == 1 ? L("Undo Commit", "撤销提交") : L("Undo Commits", "撤销提交")) { [weak self] in
                    self?.undoGroupCommits(done, folder: folder)
                })
            }
            if let failed {
                let title = L("Commit failed in \(self.groupTitle(failed.project, in: folder))", "\(self.groupTitle(failed.project, in: folder)) 提交失败")
                self.showFailure(title, failed.error, note: self.sandboxNote(for: failed.error))
            }
        }
    }

    /// Takes back the commits one group commit made, where nothing was committed on top of them since.
    func undoGroupCommits(_ commits: [(project: Project, result: WorkingTree.CommitResult)], folder: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            var undone = 0
            var failure: Error?
            for (project, result) in commits where project.lastCommit?.hash == result.hash {
                do {
                    try await WorkingTree.undoCommit(result, in: project.url)
                    project.lastCommit = nil
                    undone += 1
                } catch {
                    project.lastCommit = nil
                    if failure == nil { failure = error }
                }
                project.invalidateFiles()
                project.logStale = true
                project.graphStale = true
                project.refresh()
            }
            if undone > 0, let message = commits.first?.result.message,
               self.groupMessage(folder).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.groupMessages[folder] = message
            }
            if let failure {
                self.showFailure(L("Could not undo the commit", "无法撤销提交"), failure)
            } else if undone > 0 {
                self.showToast(undone == 1 ? L("Commit undone · the changes are back in the list", "已撤销提交 · 改动已放回列表")
                                           : L("\(undone) commits undone · the changes are back in the list", "已撤销 \(undone) 个提交 · 改动已放回列表"))
            }
        }
    }
}
