import AppKit
import SwiftUI

/// Committing from the bottom of the Changes list, and taking the last commit back.
extension AppStore {
    /// ⌘K, the IDE's Commit: puts the keyboard in the commit message. In a terminal it clears the screen instead,
    /// as ⌘K does in every Mac terminal.
    func commitShortcut() {
        if terminals.focusedID != nil {
            terminals.clearFocused()
        } else {
            focusCommitMessage()
        }
    }

    func focusCommitMessage() {
        guard let project = currentProject else { return }
        if !listVisible { withAnimation(.snappy(duration: 0.2)) { listVisible = true } }
        if let folder = groupInView {
            guard groupProjects(folder).contains(where: { !$0.changes.isEmpty }) else {
                showToast(L("Nothing to commit", "没有可提交的改动"))
                return
            }
            commitFocusRequestedAt = CACurrentMediaTime()
            commitFocusToken += 1
            return
        }
        if project.tab != .changes {
            // Not through setTab: that hands the keyboard to the list, and the message would lose the race.
            project.tab = .changes
            project.browsedPath = nil
            syncViewer()
        }
        guard !project.changes.isEmpty || project.amend else {
            showToast(L("Nothing to commit", "没有可提交的改动"))
            return
        }
        commitFocusRequestedAt = CACurrentMediaTime()
        commitFocusToken += 1
    }

    /// The Amend box under the commit message: the next commit replaces the last one, and its message fills the box
    /// (what was typed there comes back when Amend goes off again, if the message was left as it was).
    func setAmend(_ on: Bool, in project: Project? = nil) {
        guard let project = project ?? currentProject, on != project.amend else { return }
        // A group's list commits several repositories: no last commit to replace.
        if groupInView != nil, on { return }
        guard on else {
            project.amend = false
            project.amendPushedTo = []
            if let draft = project.amendDraft, project.commitMessage == draft.filled { project.commitMessage = draft.before }
            project.amendDraft = nil
            return
        }
        if let operation = project.status.operation {
            showToast(L("A \(operation.command) is in progress · finish it first", "正在进行 \(operation.command) · 请先完成它"))
            return
        }
        Task { @MainActor [weak self, weak project] in
            guard let self, let project else { return }
            guard let head = try? await Git.head(in: project.url) else {
                self.showToast(L("There is no commit to amend yet", "还没有可以修改的提交"))
                return
            }
            let message = await Git.commitBody(head, in: project.url)
            let pushed = await Git.remoteBranches(containing: head, in: project.url)
            guard !project.amend else { return }
            project.amend = true
            project.amendPushedTo = pushed
            project.amendDraft = (project.commitMessage, message)
            project.commitMessage = message
            if project.id == self.selectedProjectID { self.focusCommitMessage() }
        }
    }

    func toggleAmend() {
        guard let project = currentProject else { return }
        setAmend(!project.amend, in: project)
    }

    /// Commits the ticked files with the message typed below the list.
    /// - Parameter thenPush: Commit and Push: a commit that went through is pushed, after the push dialog unless that
    ///   is switched off in Settings (#62).
    func commitCurrent(thenPush: Bool = false) {
        if groupInView != nil {
            commitGroup()
            return
        }
        guard let project = currentProject, !project.isCommitting else { return }
        if let operation = project.status.operation {
            guard operation == .merge else {
                showToast(L("A \(operation.command) is in progress · Continue it above the list", "正在进行 \(operation.command) · 请用列表上方的“继续”"))
                return
            }
            guard project.status.conflictCount == 0 else {
                showToast(L("Resolve the conflicts first", "请先解决冲突"))
                return
            }
            commitMerge(in: project, thenPush: thenPush)
            return
        }
        let message = project.commitMessage
        let targets = project.includedChanges
        let amend = project.amend
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast(L("Write a commit message first", "先写提交说明"))
            focusCommitMessage()
            return
        }
        guard !targets.isEmpty || amend else {
            showToast(nothingToCommitHint(staging: project.isStaging))
            return
        }
        // What was just typed is part of what gets committed.
        guard viewer.saveEdits() else { return }
        project.isCommitting = true
        Task { @MainActor [weak self, weak project] in
            guard let self, let project else { return }
            defer { project.isCommitting = false }
            do {
                let draft = project.amendDraft
                let (result, partial) = try await self.commitTicked(in: project, message: message, amend: amend)
                if amend {
                    project.amend = false
                    project.amendPushedTo = []
                    project.amendDraft = nil
                }
                // Only if nobody started a new message while git was at work. After an amend, what was being
                // written before comes back.
                if project.commitMessage == message { project.commitMessage = amend ? (draft?.before ?? "") : "" }
                let files = result.fileCount == 1 ? L("1 file", "1 个文件") : L("\(result.fileCount) files", "\(result.fileCount) 个文件")
                let part = partial == 0 ? "" : L(", \(partial) in part", "（\(partial) 个部分提交）")
                if let amended = result.amended {
                    let added = result.fileCount == 0 ? "" : L(" with \(files)\(part)", "，加入 \(files)\(part)")
                    self.showToast(L("Amended \(amended.prefix(7))\(added) · now \(result.shortHash)", "已修改 \(amended.prefix(7))\(added) · 现为 \(result.shortHash)"),
                                   action: ToastAction(title: L("Undo Amend", "撤销修改")) { [weak self] in self?.undoLastCommit() })
                } else {
                    self.showToast(L("Committed \(files)\(part) · \(result.shortHash)", "已提交 \(files)\(part) · \(result.shortHash)"),
                                   action: ToastAction(title: L("Undo Commit", "撤销提交")) { [weak self] in self?.undoLastCommit() })
                }
                if thenPush { self.push(in: project, asking: self.settings.confirmCommitPush) }
            } catch {
                project.refresh()
                self.showFailure(L("Commit failed", "提交失败"), error, note: self.sandboxNote(for: error))
            }
        }
    }

    /// Commits the ticked files of `project` (lines left out of a file stay out), then brings its lists up to date.
    /// Returns the commit and how many files went in part.
    func commitTicked(in project: Project, message: String, amend: Bool) async throws -> (WorkingTree.CommitResult, Int) {
        // A file just ticked is being added to git: the commit waits for it, rather than racing it for the index.
        await trackingWork?.value
        if project.isStaging {
            // The staging-area mode (#35): what the index has, as `git commit` takes it.
            let result = try await WorkingTree.commitIndex(message: message, amend: amend, in: project.url)
            project.lastCommit = result
            dropStagingUndo(for: project)
            afterHistoryChanged(project)
            return (result, 0)
        }
        let targets = project.includedChanges
        let (whole, partial) = tickedParts(of: project)
        let result = partial.isEmpty
            ? try await WorkingTree.commit(message: message, changes: targets, amend: amend, in: project.url)
            : try await WorkingTree.commit(message: message, whole: whole, partial: partial, amend: amend, in: project.url)
        project.lastCommit = result
        // What stays out of a file was picked against the old HEAD; what is left of it is a change like any other.
        let committed = Set(targets.map(\.path))
        if project.excludedLines.keys.contains(where: committed.contains) {
            project.excludedLines = project.excludedLines.filter { !committed.contains($0.key) }
        }
        afterHistoryChanged(project)
        return (result, partial.count)
    }

    /// The ticked files of `project`: those with lines left out go in part, the rest as they are.
    func tickedParts(of project: Project) -> (whole: [FileChange], partial: [WorkingTree.PartialFile]) {
        let targets = project.includedChanges
        let partial = targets.compactMap { change in
            project.excludedLines[change.path].flatMap { $0.isEmpty ? nil : WorkingTree.PartialFile(change: change, excluded: $0) }
        }
        let whole = targets.filter { project.excludedLines[$0.path]?.isEmpty != false }
        return (whole, partial)
    }

    /// The commit that finishes a merge: the merge's staged result plus the ticked files, with the message in the box
    /// (git's prepared one, unless the user rewrote it).
    private func commitMerge(in project: Project, thenPush: Bool) {
        let message = project.commitMessage
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast(L("Write a commit message first", "先写提交说明"))
            focusCommitMessage()
            return
        }
        guard viewer.saveEdits() else { return }
        // In the staging-area mode (#35) the merge takes what is staged, and nothing else.
        let targets = project.isStaging ? [] : project.includedChanges
        project.isCommitting = true
        Task { @MainActor [weak self, weak project] in
            guard let self, let project else { return }
            defer { project.isCommitting = false }
            // As `commitTicked` does.
            await self.trackingWork?.value
            do {
                let result = try await WorkingTree.commitMerge(message: message, adding: targets, in: project.url)
                // Undoing a merge commit would not bring the merge back, only its changes: not offered.
                project.lastCommit = nil
                self.dropStagingUndo(for: project)
                // Lines picked before the merge were picked against the old HEAD.
                if !project.excludedLines.isEmpty { project.excludedLines = [:] }
                if project.commitMessage == message { project.commitMessage = "" }
                self.afterHistoryChanged(project)
                self.showToast(L("Merge committed · \(result.shortHash)", "合并已提交 · \(result.shortHash)"))
                if thenPush { self.push(in: project, asking: self.settings.confirmCommitPush) }
            } catch {
                project.refresh()
                self.showFailure(L("Commit failed", "提交失败"), error, note: self.sandboxNote(for: error))
            }
        }
    }

    var canUndoCommit: Bool { currentProject?.lastCommit != nil }

    /// Moves the branch back past the commit made here; its changes come back, staged, and so does its message.
    func undoLastCommit() {
        guard let project = currentProject, let result = project.lastCommit else {
            showToast(L("No commit made here to undo", "没有可撤销的提交"))
            return
        }
        Task { @MainActor [weak self, weak project] in
            guard let self, let project else { return }
            do {
                try await WorkingTree.undoCommit(result, in: project.url)
                project.lastCommit = nil
                if project.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    project.commitMessage = result.message
                }
                self.afterHistoryChanged(project)
                if let amended = result.amended {
                    self.showToast(L("Amend undone · \(amended.prefix(7)) is back; what it added is staged", "已撤销修改 · \(amended.prefix(7)) 已恢复，新加入的改动在暂存区"))
                } else {
                    self.showToast(L("Commit undone · the changes are back in the list", "已撤销提交 · 改动已放回列表"))
                }
            } catch {
                project.lastCommit = nil
                self.showFailure(L("Could not undo the commit", "无法撤销提交"), error)
            }
        }
    }

    private func afterHistoryChanged(_ project: Project) {
        project.invalidateFiles()
        project.logStale = true
        project.refresh()
        if project.tab == .log { project.loadLog(reset: true) }
    }

    /// Space in the Changes list: ticks or unticks the selected files, all the same way.
    func toggleIncludedSelection(in project: Project) {
        let targets = selectedChanges(in: project)
        guard !targets.isEmpty else { return }
        project.setIncluded(!targets.allSatisfy { project.inclusion($0) == .on }, targets)
    }
}
