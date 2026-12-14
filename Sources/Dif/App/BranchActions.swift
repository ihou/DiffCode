import AppKit
import SwiftUI

/// Switching and creating branches, talking to remotes (fetch, pull, push), and finishing or abandoning a merge or
/// rebase that stopped for conflicts. Each step is git's own command, run as the user would in a terminal; nothing is
/// forced, and a refusal shows git's words.
extension AppStore {
    // MARK: Running

    /// Runs `work` as the project's one branch or remote operation, named by its branch (`title`) until it ends.
    /// - Parameter cancellable: a network operation, which the Git graph offers to stop.
    func runActivity(_ title: String, cancellable: Bool = false, in project: Project,
                             _ work: @escaping @MainActor () async -> Void) {
        if let running = project.activity {
            showToast(L("Wait for “\(running)” to finish", "请等“\(running)”完成"))
            return
        }
        project.activity = title
        project.activityCancellable = cancellable
        // An automatic fetch of the same repository gives way first, so the two never contend for its refs.
        let fetching = AutoFetcher.giveWay(project)
        project.activityTask = Task { @MainActor [weak project] in
            await fetching?.value
            await work()
            project?.activity = nil
            project?.activityTask = nil
        }
    }

    func cancelActivity(in project: Project) {
        guard project.activityCancellable else { return }
        project.activityTask?.cancel()
    }

    /// HEAD or the branches moved: the lists, the tree and an open Git graph follow.
    func afterBranchesChanged(_ project: Project) {
        project.invalidateFiles()
        project.logStale = true
        project.refresh()
        if project.tab == .log { project.loadLog(reset: true) }
        if popup == .gitGraph, gitGraph.projectID == project.id { gitGraph.reload() }
    }

    /// What to try when git could not reach or sign in to a remote.
    func remoteNote(_ error: Error) -> String? {
        let message = error.localizedDescription
        if Sandbox.isActive, !Sandbox.canReadHome,
           message.contains("ssh") || message.contains("Permission denied") || message.contains("Host key") {
            return L("The App Store version can use your SSH keys and settings only once you grant your home folder: File ▸ Grant Folder Access…",
                     "App Store 版需要你授权个人文件夹后才能使用 SSH 密钥与设置：文件 ▸ 授权访问文件夹…")
        }
        if message.contains("terminal prompts disabled") || message.contains("could not read Username")
            || message.contains("could not read Password") || message.contains("Authentication failed") {
            return L("Git could not ask for a password here. Run the same command once in a terminal, so that your keychain or credential helper remembers it.",
                     "Git 在这里无法询问密码。请在终端里运行一次同样的命令，让钥匙串或凭据助手记住它。")
        }
        if message.contains("Permission denied (publickey") || message.contains("Host key verification failed")
            || message.contains("passphrase") {
            return L("SSH could not sign in on its own. Add your key to the agent (ssh-add --apple-use-keychain), or connect once in a terminal to accept the server's key.",
                     "SSH 无法自动登录。请把密钥加入 agent（ssh-add --apple-use-keychain），或在终端里连接一次以接受服务器指纹。")
        }
        return sandboxNote(for: error)
    }

    // MARK: Checkout

    /// Switches to a branch. A remote branch gets a local branch of the same name that follows it, as in the IDE;
    /// a tag is checked out without a branch.
    func checkout(_ ref: GitRef, in project: Project? = nil) {
        guard let project = project ?? currentProject else { return }
        switch ref.kind {
        case .local:
            guard !ref.isHead else {
                showToast(L("\(ref.shortName) is already checked out", "已经在 \(ref.shortName) 上"))
                return
            }
            switchTo(ref.shortName, in: project) { try await Git.switchBranch(ref.shortName, in: project.url) }
        case .remote:
            // "origin/feature/x" becomes "feature/x".
            let local = ref.shortName.split(separator: "/", maxSplits: 1).dropFirst().first.map(String.init) ?? ref.shortName
            Task { @MainActor [weak self] in
                let refs = (try? await Git.refs(in: project.url)) ?? []
                guard let self else { return }
                if let existing = refs.first(where: { $0.kind == .local && $0.shortName == local }) {
                    if existing.upstream == ref.shortName {
                        if existing.isHead {
                            self.showToast(L("\(local) is already checked out", "已经在 \(local) 上"))
                        } else {
                            self.switchTo(local, in: project) { try await Git.switchBranch(local, in: project.url) }
                        }
                    } else {
                        // The name is taken by a branch that follows something else: pick another.
                        self.newBranch(from: ref.name, startTitle: ref.shortName, tracking: ref.shortName, in: project)
                    }
                } else {
                    self.switchTo(local, in: project) { try await Git.trackBranch(ref.shortName, as: local, in: project.url) }
                }
            }
        case .tag:
            checkoutRevision(ref.target, title: ref.shortName, in: project)
        }
    }

    /// Checks out a commit without a branch, after saying what that means.
    func checkoutRevision(_ hash: String, title: String, in project: Project? = nil) {
        guard let project = project ?? currentProject else { return }
        var request = DialogRequest(style: .caution, symbol: "smallcircle.filled.circle",
                                    title: L("Check out \(title) without a branch?", "不带分支检出 \(title)？"),
                                    message: L("HEAD will point at the commit itself (a detached HEAD), to look at or build that version. Commits made there belong to no branch: create a branch first to keep them.",
                                               "HEAD 将直接指向这个提交（游离 HEAD），适合查看或构建这个版本。在这里做的提交不属于任何分支：要保留它们，请先新建分支。"),
                                    confirmTitle: L("Check Out", "检出"))
        request.onConfirm = { [weak self] in
            self?.switchTo(title, in: project) { try await Git.detach(at: hash, in: project.url) }
        }
        ask(request)
    }

    /// Asks for a name, then creates a branch at `start` (HEAD when nil) and switches to it, local changes and all.
    /// - Parameter tracking: a remote branch the new one follows.
    func newBranch(from start: String? = nil, startTitle: String? = nil, tracking: String? = nil, in project: Project? = nil) {
        guard let project = project ?? currentProject else { return }
        Task { @MainActor [weak self] in
            let existing = Set(((try? await Git.refs(in: project.url)) ?? []).filter { $0.kind == .local }.map(\.shortName))
            guard let self else { return }
            var request = DialogRequest(style: .info, symbol: "arrow.triangle.branch",
                                        title: startTitle.map { L("New branch from \($0)", "从 \($0) 新建分支") } ?? L("New branch", "新建分支"),
                                        message: L("It is checked out right away; your local changes come along.", "创建后立即检出，本地改动会一起带过去。"),
                                        confirmTitle: L("Create", "创建"))
            request.input = .init(placeholder: L("Branch name", "分支名"), problem: { Git.branchNameProblem($0, existing: existing) })
            request.onSubmit = { [weak self] name in
                self?.switchTo(name, in: project) {
                    if let tracking {
                        try await Git.trackBranch(tracking, as: name, in: project.url)
                    } else {
                        try await Git.createBranch(name, at: start, in: project.url)
                    }
                }
            }
            self.ask(request)
        }
    }

    /// Runs a checkout. When local changes are in the way, offers to carry them over (Smart Checkout).
    private func switchTo(_ title: String, in project: Project, _ attempt: @escaping () async throws -> Void) {
        guard project.status.operation == nil else {
            showToast(L("Finish or abort the \(project.status.operation!.command) first", "请先完成或中止当前的 \(project.status.operation!.command)"))
            return
        }
        guard viewer.saveEdits() else { return }
        runActivity(L("Checking out \(title)…", "正在检出 \(title)…"), in: project) { [weak self] in
            do {
                try await attempt()
                guard let self else { return }
                self.afterBranchesChanged(project)
                self.showToast(L("Checked out \(title)", "已检出 \(title)"))
            } catch {
                guard let self else { return }
                let message = (error as? Git.Failure)?.message ?? ""
                let files = Git.overwrittenFiles(message)
                if !files.isEmpty, !message.contains("untracked working tree files") {
                    self.offerSmartCheckout(title, files: files, in: project, attempt)
                } else {
                    self.showFailure(L("Could not check out \(title)", "无法检出 \(title)"), error)
                }
            }
        }
    }

    private func offerSmartCheckout(_ title: String, files: [String], in project: Project, _ attempt: @escaping () async throws -> Void) {
        var request = DialogRequest(style: .caution, symbol: "arrow.triangle.branch",
                                    title: L("Your changes would be overwritten by \(title)", "检出 \(title) 会覆盖你的本地改动"),
                                    message: L("Smart Checkout puts your changes aside, checks out \(title), then puts them back. Where they clash, the files show up as conflicts to resolve.",
                                               "智能检出会先把改动放到一边，检出 \(title) 后再放回来。有冲突的文件会显示为冲突，待你解决。"),
                                    confirmTitle: L("Smart Checkout", "智能检出"))
        (request.items, request.hiddenCount) = DialogRequest.files(files.map { FileChange(path: $0, oldPath: nil, kind: .modified) })
        request.onConfirm = { [weak self] in self?.smartCheckout(title, in: project, attempt) }
        ask(request)
    }

    private func smartCheckout(_ title: String, in project: Project, _ attempt: @escaping () async throws -> Void) {
        runActivity(L("Checking out \(title)…", "正在检出 \(title)…"), in: project) { [weak self] in
            do {
                try await Git.stash(message: "DiffCode: before checking out \(title)", in: project.url)
            } catch {
                self?.showFailure(L("Could not put your changes aside", "无法暂存你的改动"), error)
                return
            }
            do {
                try await attempt()
            } catch {
                // Could not switch after all: the changes go back where they were.
                try? await Git.unstash(in: project.url)
                self?.afterBranchesChanged(project)
                self?.showFailure(L("Could not check out \(title)", "无法检出 \(title)"), error)
                return
            }
            do {
                try await Git.unstash(in: project.url)
                self?.afterBranchesChanged(project)
                self?.showToast(L("Checked out \(title) · your changes came along", "已检出 \(title) · 本地改动已带过来"))
            } catch {
                guard let self else { return }
                self.afterBranchesChanged(project)
                var request = DialogRequest(style: .caution, symbol: "exclamationmark.triangle",
                                            title: L("Checked out \(title) · some of your changes clash with it", "已检出 \(title) · 部分本地改动与它冲突"),
                                            message: L("The clashing files are marked as conflicts in the Changes list: resolve them there. Your changes also stay in git's stash (stash@{0}) until you drop it.",
                                                       "冲突的文件已在变更列表中标出，请在那里解决。你的改动也仍保存在 git 的 stash（stash@{0}）里，直到你删除它。"),
                                            confirmTitle: L("OK", "好"), cancelTitle: nil)
                request.output = error.localizedDescription
                self.ask(request)
            }
        }
    }

    // MARK: Remotes

    /// Brings every remote's branches up to date.
    func fetch(in project: Project? = nil) {
        guard let project = project ?? currentProject else { return }
        runActivity(L("Fetching…", "正在获取…"), cancellable: true, in: project) { [weak self] in
            do {
                try await Git.fetch(in: project.url)
                AutoFetcher.fetched(project)
                let counts = try? await Git.runString(["rev-list", "--left-right", "--count", "HEAD...@{upstream}"], in: project.url)
                guard let self else { return }
                self.afterBranchesChanged(project)
                let behind = counts.flatMap { Int($0.split(whereSeparator: \.isWhitespace).last ?? "") } ?? 0
                self.showToast(behind > 0 ? L("Fetched · ↓\(behind) to pull", "已获取 · 有 \(behind) 个提交可拉取") : L("Fetched · up to date", "已获取 · 已是最新"))
            } catch is CancellationError {
                self?.afterBranchesChanged(project)
            } catch {
                guard let self else { return }
                self.showFailure(L("Fetch failed", "获取失败"), error, note: self.remoteNote(error))
            }
        }
    }

    /// Update Project: brings the upstream's commits into the current branch.
    func pull(in project: Project? = nil, mode: PullMode = .configured, autostash: Bool = false) {
        guard let project = project ?? currentProject else { return }
        guard let branch = project.status.branch else {
            showToast(L("No branch is checked out (detached HEAD) · nothing to pull into", "当前不在任何分支上（游离 HEAD）· 无法拉取"))
            return
        }
        guard let upstream = project.status.upstream else {
            showToast(L("\(branch) follows no remote branch · push it first", "\(branch) 没有跟踪的远程分支 · 请先推送"))
            return
        }
        if let operation = project.status.operation {
            showToast(L("Finish or abort the \(operation.command) first", "请先完成或中止当前的 \(operation.command)"))
            return
        }
        guard viewer.saveEdits() else { return }
        runActivity(L("Pulling…", "正在拉取…"), cancellable: true, in: project) { [weak self] in
            let before = await Git.resolveCommit("HEAD", in: project.url)
            do {
                try await Git.pull(mode: mode, autostash: autostash, in: project.url)
                let after = await Git.resolveCommit("HEAD", in: project.url)
                var count = 0
                // What came in from the upstream, not the merge commit or replayed commits of one's own.
                if let before, let after, before != after,
                   let out = try? await Git.runString(["rev-list", "--count", "\(before)..@{upstream}"], in: project.url) {
                    count = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                }
                let clashes = (try? await Git.runString(["diff", "--name-only", "--diff-filter=U"], in: project.url)) ?? ""
                guard let self else { return }
                self.afterBranchesChanged(project)
                if !clashes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // The pull went through, but putting the local changes back clashed with it.
                    self.showConflictsNotice(L("Pulled · your local changes clash with what came in", "已拉取 · 本地改动与拉下来的内容冲突"),
                                             note: L("Your changes also stay in git's stash until you drop it.", "你的改动也仍保存在 git 的 stash 里，直到你删除它。"))
                } else if before == after {
                    self.showToast(L("Already up to date with \(upstream)", "已是最新，与 \(upstream) 一致"))
                } else {
                    self.showToast(count == 1 ? L("Pulled 1 commit from \(upstream)", "已从 \(upstream) 拉取 1 个提交")
                                              : L("Pulled \(count) commits from \(upstream)", "已从 \(upstream) 拉取 \(count) 个提交"))
                }
            } catch is CancellationError {
                self?.afterBranchesChanged(project)
            } catch {
                guard let self else { return }
                self.afterBranchesChanged(project)
                let message = (error as? Git.Failure)?.message ?? ""
                if message.contains("divergent branches") {
                    self.askHowToReconcile(branch, upstream, in: project, autostash: autostash)
                } else if !autostash, message.contains("would be overwritten by merge") || message.contains("cannot pull with rebase")
                            || message.contains("commit or stash them") || message.contains("commit your changes or stash them") {
                    self.offerAutostashPull(upstream, mode: mode, in: project, error: error)
                } else if let directory = project.gitDirectory, Git.operation(in: directory) != nil {
                    self.showConflictsNotice(L("The pull stopped at conflicts", "拉取在冲突处停下了"), note: nil)
                } else {
                    self.showFailure(L("Pull failed", "拉取失败"), error, note: self.remoteNote(error))
                }
            }
        }
    }

    /// Brings a branch that is not checked out up to its upstream (`git fetch <remote> x:x`), leaving HEAD, the index
    /// and the work tree as they are. Only ever forward: a branch that parted from its upstream is offered a checkout.
    func updateBranch(_ ref: GitRef, in project: Project? = nil) {
        guard let project = project ?? currentProject, ref.kind == .local, ref.name.hasPrefix("refs/heads/"),
              let upstream = ref.upstream else { return }
        let branch = String(ref.name.dropFirst("refs/heads/".count))
        runActivity(L("Updating \(branch)…", "正在更新 \(branch)…"), cancellable: true, in: project) { [weak self] in
            do {
                let result = try await Git.updateBranch(branch, in: project.url)
                guard let self else { return }
                // The upstream came in even when the branch could not follow it: the lists show it either way.
                self.afterBranchesChanged(project)
                switch result {
                case .updated(let count):
                    self.showToast(count == 1 ? L("Updated \(branch) · 1 commit from \(upstream)", "已更新 \(branch) · 从 \(upstream) 拉取 1 个提交")
                                              : L("Updated \(branch) · \(count) commits from \(upstream)", "已更新 \(branch) · 从 \(upstream) 拉取 \(count) 个提交"))
                case .upToDate(ahead: 0):
                    self.showToast(L("\(branch) is up to date", "\(branch) 已是最新"))
                case .upToDate(let ahead):
                    self.showToast(L("\(branch) is up to date · ahead of \(upstream) by \(ahead)", "\(branch) 已是最新 · 本地多 \(ahead) 个提交"))
                case .diverged(let ahead, let behind):
                    self.offerCheckoutToPull(ref, branch: branch, upstream: upstream, ahead: ahead, behind: behind, in: project)
                }
            } catch is CancellationError {
                self?.afterBranchesChanged(project)
            } catch {
                guard let self else { return }
                self.afterBranchesChanged(project)
                self.showFailure(L("Update failed", "更新失败"), error, note: self.remoteNote(error))
            }
        }
    }

    /// Brings every branch picked in the Git graph up to its upstream (#84), each as `updateBranch` brings one, one
    /// after another, with HEAD, the index and the work tree left as they are. One branch goes the way of
    /// `updateBranch`, with its own words; several are summed up once they are all done.
    func updateBranchesFromUpstream(_ refs: [GitRef], in project: Project? = nil) {
        guard let project = project ?? currentProject else { return }
        let branches = refs.compactMap { ref -> (GitRef, String)? in
            guard ref.kind == .local, ref.name.hasPrefix("refs/heads/"), ref.upstream != nil else { return nil }
            return (ref, String(ref.name.dropFirst("refs/heads/".count)))
        }
        guard let first = branches.first else {
            showToast(L("The branches picked follow no remote branch · there is nothing to update them from",
                        "选中的分支没有跟踪的远程分支 · 无处更新"))
            return
        }
        if branches.count == 1 { return updateBranch(first.0, in: project) }
        let count = branches.count
        runActivity(L("Updating \(count) branches…", "正在更新 \(count) 个分支…"), cancellable: true, in: project) { [weak self] in
            var updated = 0, level = 0
            var diverged: [String] = []
            var failure: (branch: String, error: Error)?
            for (_, branch) in branches {
                do {
                    switch try await Git.updateBranch(branch, in: project.url) {
                    case .updated: updated += 1
                    case .upToDate: level += 1
                    case .diverged: diverged.append(branch)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    if failure == nil { failure = (branch, error) }
                }
            }
            guard let self else { return }
            // The upstreams came in even where the branches could not follow: the lists show it either way.
            self.afterBranchesChanged(project)
            if let failure {
                self.showFailure(L("Could not update \(failure.branch)", "无法更新 \(failure.branch)"), failure.error,
                                 note: self.remoteNote(failure.error))
                return
            }
            var message = updated == 0
                ? L("\(count) branches checked · none had anything to bring in", "\(count) 个分支 · 都没有可拉取的内容")
                : L("Updated \(updated) of \(count) branches", "已更新 \(count) 个分支中的 \(updated) 个")
            if !diverged.isEmpty {
                message += L(" · \(diverged.joined(separator: ", ")) parted from their upstreams: check one out, then pull",
                             " · \(diverged.joined(separator: "、")) 与上游分叉了：检出后再拉取")
            } else if level > 0 {
                message += L(" · \(level) already up to date", " · \(level) 个已是最新")
            }
            self.showToast(message)
        }
    }

    /// A branch and its upstream each have commits the other lacks: a merge or a rebase brings them together, and
    /// those work on the branch that is checked out.
    private func offerCheckoutToPull(_ ref: GitRef, branch: String, upstream: String, ahead: Int, behind: Int, in project: Project) {
        func commits(_ n: Int) -> String { n == 1 ? L("1 commit", "1 个提交") : L("\(n) commits", "\(n) 个提交") }
        let (theirs, mine) = (commits(behind), commits(ahead))
        var request = DialogRequest(style: .caution, symbol: "arrow.triangle.branch",
                                    title: L("\(branch) and \(upstream) have diverged", "\(branch) 和 \(upstream) 已经分叉"),
                                    message: L("\(upstream) has \(theirs) that \(branch) does not, and \(branch) has \(mine) of its own. Only a merge or a rebase brings them together, and those happen on the branch that is checked out: check out \(branch), then pull.",
                                               "\(upstream) 有 \(theirs)是 \(branch) 没有的，\(branch) 自己也有 \(mine)。只有合并或变基能把两边合到一起，而这要在检出的分支上做：先检出 \(branch)，再拉取。"),
                                    confirmTitle: L("Check Out", "检出"), cancelTitle: L("Close", "关闭"))
        request.onConfirm = { [weak self] in self?.checkout(ref, in: project) }
        ask(request)
    }

    private func askHowToReconcile(_ branch: String, _ upstream: String, in project: Project, autostash: Bool) {
        var request = DialogRequest(style: .info, symbol: "arrow.triangle.merge",
                                    title: L("\(branch) and \(upstream) both have new commits", "\(branch) 与 \(upstream) 各有新提交"),
                                    message: L("Merge joins them with a merge commit. Rebase replays your commits on top of \(upstream).",
                                               "合并：用一个合并提交把两边连起来。变基：把你的提交重新接在 \(upstream) 之后。"),
                                    confirmTitle: L("Merge", "合并"))
        request.alternateTitle = L("Rebase", "变基")
        request.onConfirm = { [weak self] in self?.pull(in: project, mode: .merge, autostash: autostash) }
        request.onAlternate = { [weak self] in self?.pull(in: project, mode: .rebase, autostash: autostash) }
        ask(request)
    }

    private func offerAutostashPull(_ upstream: String, mode: PullMode, in project: Project, error: Error) {
        var request = DialogRequest(style: .caution, symbol: "tray.and.arrow.down",
                                    title: L("Your local changes are in the way", "本地改动挡住了拉取"),
                                    message: L("Put them aside, pull from \(upstream), then put them back? Where they clash, the files show up as conflicts to resolve.",
                                               "先把它们放到一边，从 \(upstream) 拉取，再放回来？有冲突的文件会显示为冲突，待你解决。"),
                                    confirmTitle: L("Stash, Pull, Put Back", "暂存后拉取再恢复"))
        request.output = error.localizedDescription
        request.onConfirm = { [weak self] in self?.pull(in: project, mode: mode, autostash: true) }
        ask(request)
    }

    func showConflictsNotice(_ title: String, note: String?) {
        let request = DialogRequest(style: .caution, symbol: "exclamationmark.triangle", title: title,
                                    message: [L("The files in conflict are marked in the Changes list. Open one to pick a side for each conflict, then mark it resolved.",
                                                "冲突的文件已在变更列表中标出。打开文件为每处冲突选择保留哪一边，然后标记为已解决。"), note]
                                        .compactMap { $0 }.joined(separator: "\n\n"),
                                    confirmTitle: L("OK", "好"), cancelTitle: nil)
        ask(request)
    }

    /// ⇧⌘K: lists the commits a push would send, and pushes them on ↩.
    /// - Parameter asking: false for Commit and Push with its dialog switched off (#62): the push goes at once. A branch
    ///   with no upstream yet, or one that has to pull first, is always asked about.
    func push(in project: Project? = nil, asking: Bool = true) {
        guard let project = project ?? currentProject else { return }
        guard let branch = project.status.branch else {
            showToast(L("No branch is checked out (detached HEAD) · nothing to push", "当前不在任何分支上（游离 HEAD）· 无法推送"))
            return
        }
        Task { @MainActor [weak self] in
            let remotes = await Git.remotes(in: project.url)
            let upstream = project.status.upstream
            // With no upstream yet: the only remote, or "origin" among several.
            let remote = upstream != nil ? nil : (remotes.count == 1 ? remotes.first : (remotes.contains("origin") ? "origin" : nil))
            guard let self else { return }
            guard upstream != nil || remote != nil else {
                self.showToast(remotes.isEmpty ? L("This repository has no remote to push to", "这个仓库没有可推送的远程")
                                               : L("Several remotes and no upstream · push once in a terminal to pick one", "有多个远程且没有上游 · 请先在终端里推送一次以选定远程"))
                return
            }
            let commits = await Git.outgoingCommits(upstream: upstream, remote: remote, in: project.url)
            let target = upstream ?? "\(remote ?? "origin")/\(branch)"
            if let upstream {
                // The upstream has commits the branch does not: pull them, or, when the branch was rewritten, force.
                let incoming = await Git.incomingCommits(in: project.url)
                if !incoming.isEmpty {
                    if commits.isEmpty {
                        self.showToast(L("Nothing to push · \(upstream) has commits to pull", "没有要推送的提交 · \(upstream) 有可拉取的提交"))
                    } else {
                        let protected = await Git.upstreamTarget(of: branch, in: project.url).map { Git.protectedBranches.contains($0.branch) } ?? true
                        let expected = await Git.resolveCommit("@{upstream}", in: project.url)
                        self.offerReconcile(branch: branch, upstream: upstream, incoming: incoming,
                                            forceTo: protected || Git.protectedBranches.contains(branch) ? nil : expected, in: project)
                    }
                    return
                }
            }
            guard !commits.isEmpty || upstream == nil else {
                self.showToast(L("Nothing to push · \(branch) is level with \(target)", "没有要推送的提交 · \(branch) 与 \(target) 一致"))
                return
            }
            if !asking && upstream != nil {
                self.performPush(branch: branch, remote: remote, target: target, count: commits.count, in: project)
                return
            }
            let title: String
            if upstream == nil {
                title = L("Push \(branch) to \(remote ?? "origin")?", "把 \(branch) 推送到 \(remote ?? "origin")？")
            } else {
                title = commits.count == 1 ? L("Push 1 commit to \(target)?", "推送 1 个提交到 \(target)？")
                                           : L("Push \(commits.count) commits to \(target)?", "推送 \(commits.count) 个提交到 \(target)？")
            }
            var request = DialogRequest(style: .info, symbol: "arrow.up.circle", title: title, confirmTitle: L("Push", "推送"))
            if upstream == nil {
                request.message = commits.isEmpty
                    ? L("\(target) is created at a commit the remote already has, and \(branch) follows it from now on.",
                        "将在远程已有的提交上创建 \(target)，此后 \(branch) 跟踪它。")
                    : L("\(target) does not exist yet: it is created, and \(branch) follows it from now on.",
                        "\(target) 还不存在：将创建它，此后 \(branch) 跟踪它。")
            }
            request.items = commits.prefix(6).map { DialogRequest.Item(title: $0.subject, detail: $0.shortHash, symbol: "smallcircle.filled.circle") }
            request.hiddenCount = max(0, commits.count - 6)
            request.onConfirm = { [weak self] in
                self?.performPush(branch: branch, remote: remote, target: target, count: commits.count, in: project)
            }
            self.ask(request)
        }
    }

    /// The branch and its upstream have both moved on. Pulling is the way, unless the branch was rewritten on
    /// purpose (amend, rebase, reset): then Force Push replaces the upstream's commits.
    /// - Parameter forceTo: the upstream's commit a force push may replace; nil where force is not offered (main, master).
    private func offerReconcile(branch: String, upstream: String, incoming: [Commit], forceTo: String?, in project: Project) {
        var request = DialogRequest(style: .caution, symbol: "arrow.triangle.branch",
                                    title: L("\(branch) and \(upstream) have both moved on", "\(branch) 与 \(upstream) 各自有了新提交"),
                                    message: forceTo == nil
                                        ? L("\(upstream) has the commits below, which \(branch) does not. Pull them first, then push.",
                                            "\(upstream) 有下面这些 \(branch) 没有的提交。请先拉取，再推送。")
                                        : L("\(upstream) has the commits below, which \(branch) does not. Pull them first, then push. If \(branch) was rewritten on purpose (amend, rebase, reset), Force Push replaces them on the remote instead.",
                                            "\(upstream) 有下面这些 \(branch) 没有的提交。请先拉取，再推送。如果 \(branch) 是有意改写的（修改提交、变基、重置），可以用“强制推送”在远程替换掉它们。"),
                                    confirmTitle: L("Pull", "拉取"))
        request.items = incoming.prefix(5).map { DialogRequest.Item(title: $0.subject, detail: $0.shortHash, symbol: "smallcircle.filled.circle") }
        request.hiddenCount = max(0, incoming.count - 5)
        request.onConfirm = { [weak self] in self?.pull(in: project) }
        if let forceTo {
            request.alternateTitle = L("Force Push…", "强制推送…")
            request.onAlternate = { [weak self] in
                self?.confirmForcePush(branch: branch, upstream: upstream, incoming: incoming, expected: forceTo, in: project)
            }
        }
        ask(request)
    }

    private func confirmForcePush(branch: String, upstream: String, incoming: [Commit], expected: String, in project: Project) {
        var request = DialogRequest(style: .destructive, symbol: "exclamationmark.triangle",
                                    title: L("Force push \(branch) to \(upstream)?", "强制推送 \(branch) 到 \(upstream)？"),
                                    message: L("\(upstream) becomes \(branch) as it is here, and the commits below go off the remote, for everyone who uses it. If someone pushed to \(upstream) since it was last fetched, nothing is overwritten.",
                                               "\(upstream) 会变成本地 \(branch) 的样子，下面这些提交会从远程去掉，影响所有使用它的人。如果上次获取后有人推送过 \(upstream)，则不会覆盖任何内容。"),
                                    confirmTitle: L("Force Push", "强制推送"))
        request.items = incoming.prefix(5).map { DialogRequest.Item(title: $0.subject, detail: $0.shortHash, symbol: "minus.circle") }
        request.hiddenCount = max(0, incoming.count - 5)
        request.onConfirm = { [weak self] in
            self?.runActivity(L("Force pushing…", "正在强制推送…"), cancellable: true, in: project) { [weak self] in
                do {
                    try await Git.forcePush(branch: branch, expected: expected, in: project.url)
                    guard let self else { return }
                    self.afterBranchesChanged(project)
                    self.showToast(L("Force-pushed \(branch) to \(upstream)", "已强制推送 \(branch) 到 \(upstream)"))
                } catch is CancellationError {
                    self?.afterBranchesChanged(project)
                } catch {
                    guard let self else { return }
                    self.afterBranchesChanged(project)
                    let stale = (error as? Git.Failure)?.message.contains("stale info") == true
                    self.showFailure(L("Force push failed", "强制推送失败"), error,
                                     note: stale ? L("\(upstream) has moved on since it was last fetched, so nothing was overwritten. Fetch, look at what came in, then decide again.",
                                                     "\(upstream) 在上次获取后又有了新提交，所以没有覆盖任何内容。请先获取，看看新来的提交，再决定。")
                                                 : self.remoteNote(error))
                }
            }
        }
        ask(request)
    }

    private func performPush(branch: String, remote: String?, target: String, count: Int, in project: Project) {
        runActivity(L("Pushing…", "正在推送…"), cancellable: true, in: project) { [weak self] in
            do {
                try await Git.push(branch: branch, setUpstreamTo: remote, in: project.url)
                guard let self else { return }
                self.afterBranchesChanged(project)
                if count == 0 {
                    self.showToast(L("Pushed \(branch) to \(target)", "已推送 \(branch) 到 \(target)"))
                } else {
                    self.showToast(count == 1 ? L("Pushed 1 commit to \(target)", "已推送 1 个提交到 \(target)")
                                              : L("Pushed \(count) commits to \(target)", "已推送 \(count) 个提交到 \(target)"))
                }
            } catch is CancellationError {
                self?.afterBranchesChanged(project)
            } catch {
                guard let self else { return }
                if let failure = error as? Git.Failure, Git.isRejectedAsBehind(failure.message) {
                    var request = DialogRequest(style: .caution, symbol: "arrow.down.circle",
                                                title: L("Push rejected: \(target) has commits you don't have", "推送被拒绝：\(target) 有你本地没有的提交"),
                                                message: L("Pull them first, then push again.", "请先拉取，再推送。"),
                                                confirmTitle: L("Pull", "拉取"))
                    request.output = failure.message
                    request.onConfirm = { [weak self] in self?.pull(in: project) }
                    self.ask(request)
                } else {
                    self.showFailure(L("Push failed", "推送失败"), error, note: self.remoteNote(error))
                }
            }
        }
    }

    // MARK: Merge or rebase in progress

    /// Continue in the banner: the rebase, cherry-pick or revert goes on; a merge is finished by committing it.
    func continueOperation(in project: Project? = nil) {
        guard let project = project ?? currentProject, let operation = project.status.operation else { return }
        guard project.status.conflictCount == 0 else {
            showToast(L("Resolve the conflicts first", "请先解决冲突"))
            return
        }
        if operation == .merge {
            focusCommitMessage()
            commitCurrent()
            return
        }
        guard viewer.saveEdits() else { return }
        runActivity(L("Continuing the \(operation.command)…", "正在继续 \(operation.command)…"), in: project) { [weak self] in
            do {
                try await Git.continueOperation(operation, in: project.url)
                guard let self else { return }
                self.afterBranchesChanged(project)
                self.showToast(L("Done", "已完成"))
            } catch {
                guard let self else { return }
                self.afterBranchesChanged(project)
                if let directory = project.gitDirectory, Git.operation(in: directory) != nil,
                   let clashes = try? await Git.runString(["diff", "--name-only", "--diff-filter=U"], in: project.url),
                   !clashes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.showConflictsNotice(L("Stopped at more conflicts", "又在冲突处停下了"), note: nil)
                } else {
                    self.showFailure(L("Could not continue the \(operation.command)", "无法继续 \(operation.command)"), error)
                }
            }
        }
    }

    /// Abort in the banner: back to how things were before the merge or rebase started.
    func abortOperation(in project: Project? = nil) {
        guard let project = project ?? currentProject, let operation = project.status.operation else { return }
        var request = DialogRequest(style: .destructive, symbol: "xmark.octagon",
                                    title: L("Abort the \(operation.command)?", "中止 \(operation.command)？"),
                                    message: L("The branch goes back to where it was before the \(operation.command) started, and what it brought in is dropped, conflict resolutions included.",
                                               "分支会回到 \(operation.command) 开始之前的状态，它带来的改动（包括已解决的冲突）都会丢弃。"),
                                    confirmTitle: L("Abort", "中止"))
        request.onConfirm = { [weak self] in
            self?.runActivity(L("Aborting…", "正在中止…"), in: project) { [weak self] in
                do {
                    try await Git.abortOperation(operation, in: project.url)
                    self?.afterBranchesChanged(project)
                    self?.showToast(L("Aborted · back to where you were", "已中止 · 回到了开始之前"))
                } catch {
                    self?.afterBranchesChanged(project)
                    self?.showFailure(L("Could not abort the \(operation.command)", "无法中止 \(operation.command)"), error)
                }
            }
        }
        ask(request)
    }
}

// MARK: - Conflicts

extension AppStore {
    /// Tells git the file is resolved. Asks first if it still has conflict markers in it.
    func markResolved(_ path: String, in project: Project) {
        guard viewer.saveEdits() else { return }
        let url = project.url.appendingPathComponent(path)
        let resolve: () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                do {
                    try await Git.markResolved([path], in: project.url)
                    project.refresh()
                    self?.showToast(L("Marked \((path as NSString).lastPathComponent) as resolved", "已将 \((path as NSString).lastPathComponent) 标记为已解决"))
                } catch {
                    self?.showFailure(L("Could not mark it as resolved", "无法标记为已解决"), error)
                }
            }
        }
        let ask = { [weak self] in
            var request = DialogRequest(style: .caution, symbol: "exclamationmark.triangle",
                                        title: L("\((path as NSString).lastPathComponent) still has conflict markers", "\((path as NSString).lastPathComponent) 里还有冲突标记"),
                                        message: L("Lines starting with <<<<<<< or >>>>>>> are still in the file. Mark it as resolved anyway?",
                                                   "文件里还有以 <<<<<<< 或 >>>>>>> 开头的行。仍然标记为已解决？"),
                                        confirmTitle: L("Mark as Resolved", "标记为已解决"))
            request.onConfirm = { resolve() }
            self?.ask(request)
        }
        guard url.isSSH else {
            if let data = try? Data(contentsOf: url), Git.hasConflictMarkers(data) { ask() } else { resolve() }
            return
        }
        // On another computer (#13) the file is read there first.
        Task { @MainActor in
            if let data = await HostFiles.read(url), Git.hasConflictMarkers(data) { ask() } else { resolve() }
        }
    }

    /// Resolves a file by taking HEAD's version, or the incoming one, whole.
    func takeSide(_ side: ConflictSide, path: String, in project: Project) {
        let name = (path as NSString).lastPathComponent
        var request = DialogRequest(style: .caution, symbol: "arrow.triangle.merge",
                                    title: side == .ours ? L("Keep HEAD’s version of \(name)?", "保留 HEAD 版本的 \(name)？")
                                                         : L("Take the incoming version of \(name)?", "采用传入版本的 \(name)？"),
                                    message: L("The other side’s changes to this file are dropped, and so are edits made to it during the merge.",
                                               "另一边对这个文件的改动会被丢弃，合并过程中对它的编辑也会丢弃。"),
                                    confirmTitle: side == .ours ? L("Keep HEAD’s", "保留 HEAD 的") : L("Take Incoming", "采用传入的"))
        request.onConfirm = { [weak self] in
            Task { @MainActor [weak self] in
                do {
                    try await Git.takeSide(side, path: path, in: project.url)
                    project.refresh()
                    self?.syncViewer()
                    self?.showToast(L("Resolved \(name)", "已解决 \(name)"))
                } catch {
                    self?.showFailure(L("Could not resolve \(name)", "无法解决 \(name)"), error)
                }
            }
        }
        ask(request)
    }
}
