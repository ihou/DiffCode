import AppKit
import Observation

/// What the list column shows. The file tree lives in the sidebar and is always there.
enum ProjectTab: String { case changes, log }

/// The Log narrowed to one file's commits, or to the commits that changed some of its lines.
struct HistoryFilter: Equatable {
    /// The file's path in `rev`.
    var path: String
    /// 1-based lines of the file as `rev` has it; nil for the whole file.
    var lines: ClosedRange<Int>?
    /// Where the history starts, and where `lines` are counted.
    var rev: String = "HEAD"

    var name: String { (path as NSString).lastPathComponent }

    /// "Main.kt", "Main.kt:12-20".
    var label: String {
        guard let lines else { return name }
        return lines.count > 1 ? "\(name):\(lines.lowerBound)-\(lines.upperBound)" : "\(name):\(lines.lowerBound)"
    }
}

/// The Changes tab comparing the working tree with another commit or branch instead of HEAD:
/// everything that changed since then, committed or not, as when reviewing what an agent did.
/// Or comparing two commits with each other, picked together in the Log or the Git graph.
struct Comparison: Equatable {
    /// What was picked: a full ref name or a commit hash. Resolved again on each refresh, since a branch moves.
    var target: String
    /// "main", "a1b2c3d".
    var title: String
    /// Compare with where HEAD and `target` forked, so commits made on `target` since then do not show, reversed.
    var forkPoint: Bool
    /// The commit compared with.
    var base: String
    /// The newer end, when two commits are compared; nil for the working tree.
    var other: End?
    /// The stash shown, when the list holds what a stash put aside (against the commit it was made on).
    var stash: StashEntry?

    struct End: Equatable {
        var target: String
        var title: String
        var hash: String
    }

    /// The commit on the right, or nil for the working tree.
    var head: String? { other?.hash }
}

/// One side of a comparison as the Log lists it (#37): the commits on `include` that `exclude` does not have.
struct LogRange: Equatable {
    /// Full ref names, hashes or "HEAD".
    var include: String
    var exclude: String
    /// "feature/login", "main".
    var includeTitle: String
    var excludeTitle: String
    /// Which side of the comparison this is: its newer side (HEAD, or the later commit) or the side compared with.
    var newerSide: Bool

    var revisions: [String] { [include, "^" + exclude] }
}

/// How many commits only each side of a comparison has (#37).
struct CompareCounts: Equatable {
    /// On HEAD (or the later commit) and not on what it is compared with: what HEAD is ahead by.
    var newer: Int
    /// On what HEAD is compared with and not on HEAD: what HEAD is behind by.
    var older: Int
}

/// A repository in the sidebar, with its live status and per-project UI state.
@MainActor
@Observable
final class Project: Identifiable {
    let id = UUID()
    let url: URL
    /// How the repository is saved: its local path or its full SSH address.
    let key: String
    var name: String

    var status = RepoStatus()
    var hasLoaded = false
    var isRefreshing = false
    var errorMessage: String?
    /// The sandbox no longer opens this project's folder (Mac App Store edition): it stays listed, but nothing in it
    /// can be read until the user grants it again.
    var needsAccess = false

    /// A linked work tree shown under its repository: the project of the main work tree.
    var worktreeOf: UUID?
    /// Listed because git has it as a work tree, not because the user added it: never saved, and gone with the work tree.
    var isDerived = false
    /// Folded away in the sidebar (only a derived work tree is): no watching and no status until it is in sight.
    @ObservationIgnored var isDormant = false
    /// When the folder git keeps its work trees in last changed, as of the last look at them (nil: never looked).
    @ObservationIgnored var worktreesStamp: Date??

    /// The project's own icon (its app's, its site's…), shown in the list in place of the monogram; nil while none
    /// was found. Looked for once the row first shows, and again on Refresh.
    var icon: NSImage?
    @ObservationIgnored private var iconLooked = false

    var tab: ProjectTab = .changes

    // Local changes
    var selectedChangeID: String?
    /// Every selected row of the Changes list, for commands that act on several files. Includes `selectedChangeID`.
    var selectedChangeIDs: Set<String> = []
    var collapsed: Set<String> = []
    var filter = ""

    // Commit
    /// Ticks the user changed. Everything else follows the default: tracked changes ticked, unversioned files not.
    var commitOverrides: [String: Bool] = [:] {
        didSet { onInclusionChanged?() }
    }
    /// Changed lines left out of the next commit, by file: the rest of a ticked file goes in.
    var excludedLines: [String: Set<ChangeLine>] = [:] {
        didSet { onInclusionChanged?() }
    }
    /// Called when what goes into the next commit changes, so the viewer's ticks follow.
    @ObservationIgnored var onInclusionChanged: (() -> Void)?
    /// A tick in the staging-area mode (#35): stage the files (true) or take them out of the index.
    @ObservationIgnored var onStage: ((Bool, [FileChange]) -> Void)?
    /// A tick on a new file outside that mode: add the untracked files to git (true), or take the new ones out again.
    @ObservationIgnored var onTrack: ((Bool, [FileChange]) -> Void)?
    var commitMessage = ""
    var isCommitting = false
    /// The last commit made here in this session, while it can still be undone.
    var lastCommit: WorkingTree.CommitResult?
    /// The next commit replaces the last one (Amend), starting from its message.
    var amend = false
    /// Remote branches that already have the commit Amend would replace.
    var amendPushedTo: [String] = []
    /// What was in the message box before Amend filled in the last commit's message, and that message.
    @ObservationIgnored var amendDraft: (before: String, filled: String)?

    // Branches and remotes
    /// What is running against the repository's branches or remotes, shown by the branch: "Pushing…".
    var activity: String?
    /// A network operation, which can be stopped; a checkout runs to its end.
    var activityCancellable = false
    @ObservationIgnored var activityTask: Task<Void, Never>?
    /// `.git`, or a linked worktree's own directory, where git keeps the marker of a merge in progress.
    @ObservationIgnored private(set) var gitDirectory: URL?
    /// What the left side shows for a file in conflict.
    var conflictBase: ConflictBase = .head
    /// The merge message put in the box, so that it goes again if the merge is abandoned rather than committed.
    @ObservationIgnored private var prefilledMessage: String?

    /// A file opened by its path (from the tree or a search) rather than picked in the Changes or Log list.
    /// The viewer keeps following it: a diff while it has local changes, the plain file otherwise.
    var browsedPath: String?

    // Files
    var treeSelectedID: String?
    var treeExpanded: Set<String> = []
    var treeFilter = ""
    var treeMatches: [Fuzzy.Ranked] = []
    /// Bumped whenever the file index is rebuilt.
    var treeVersion = 0
    var isLoadingTree = false
    /// Bumped to scroll the tree to its selection.
    var treeRevealToken = 0
    /// The row that was just located, highlighted briefly.
    var treeFlashID: String?

    // Log
    var commits: [Commit] = []
    /// Every selected commit (⌘-click), for comparing two. Includes `selectedCommitID`.
    var selectedCommitIDs: Set<String> = []
    var logQuery = ""
    var logAllBranches = false
    /// The branches (or tags) whose history the Log lists instead of HEAD's, as full ref names: ticked in its branch
    /// menu (#73) or picked in the Git graph. Empty for HEAD's.
    var logRefs: [String] = []
    /// The commits one side of a comparison has and the other does not (#37), listed instead of HEAD's history.
    var logRange: LogRange?
    /// The author whose commits alone the Log lists (#58); nil for everyone's.
    var logAuthor: LogAuthor?
    /// Who wrote what the Log lists, most commits first, for the author menu, and whom commits here are made as.
    var logAuthors: [LogAuthor] = []
    var me: LogAuthor?
    /// What `logAuthors` was read for: the Log's scope at a HEAD.
    @ObservationIgnored private var logAuthorsKey: String?
    /// Commits only on each side of the comparison (#37): the newer side (HEAD, or the later commit) and the side
    /// compared with. nil until counted, and for a stash.
    var compareCounts: CompareCounts?
    var hasMoreCommits = true
    var isLoadingLog = false
    var selectedCommitID: String?
    var commitFiles: [FileChange] = []
    var commitBody = ""
    /// The branches that hold the selected commit (#82), local ones first; nil while they are read.
    var commitBranches: [String]?
    /// The commits on no remote yet (#82), read with each reload of the Log.
    var unpushed: Set<String> = []
    /// A remote is on github.com, which has its authors' pictures (#82).
    var onGitHub = false
    /// Several commits picked together (#72): for each file listed, the two commits its diff is between. nil while
    /// one commit is picked.
    var combined: [String: (after: String, before: String?)]?
    var selectedCommitFileID: String?
    var commitCollapsed: Set<String> = []

    // History
    /// The Log lists this file's (or these lines') commits instead of a branch's.
    var history: HistoryFilter?
    /// The path the history's file had in each commit listed (it may have been renamed).
    @ObservationIgnored var historyPaths: [String: String] = [:]

    // Comparison
    /// The Changes tab lists what differs from this commit instead of the local changes.
    var comparison: Comparison?
    var compareChanges: [FileChange] = []
    var compareSelectedID: String?
    var compareCollapsed: Set<String> = []
    var isLoadingCompare = false
    var compareError: String?

    @ObservationIgnored private var watcher: FileWatcher?
    /// A repository on another computer (#13) has no file events: it is asked again every few seconds instead.
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var pollTicks = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var refreshScheduled = false
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var logTask: Task<Void, Never>?
    @ObservationIgnored private var commitTask: Task<Void, Never>?
    @ObservationIgnored private var unpushedTask: Task<Void, Never>?
    @ObservationIgnored private var branchesTask: Task<Void, Never>?
    @ObservationIgnored private var compareTask: Task<Void, Never>?
    @ObservationIgnored private var fileIndex: [String]?
    @ObservationIgnored private var fileIndexStale = true
    @ObservationIgnored private var fileIndexTask: Task<[String], Never>?
    @ObservationIgnored private(set) var treeIndex: FileTreeIndex?
    @ObservationIgnored private var treeTask: Task<Void, Never>?
    @ObservationIgnored private var treeFilterTask: Task<Void, Never>?
    @ObservationIgnored private var treeReloadQueued = false
    @ObservationIgnored private var treeStamp: String?
    @ObservationIgnored private var treeForceReload = false
    /// Set while the window is hidden; the refresh runs when it comes back.
    @ObservationIgnored var needsRefreshWhenVisible = false
    /// The tree lists ignored files too (Show Ignored Files).
    @ObservationIgnored var showsIgnored = false
    /// The staging-area mode (#35): the list is the index's two halves, a tick stages, and Commit takes the index.
    var usesStagingArea = false
    /// In the mode, once the status has been read split: until then the list stays as it was rather than empty.
    var isStaging: Bool { usesStagingArea && status.isSplit }

    /// Called on the main thread after each status refresh.
    @ObservationIgnored var onRefreshed: ((Project) -> Void)?
    /// Called on the main thread when watched files change (before the debounced refresh).
    @ObservationIgnored var isVisibleProvider: () -> Bool = { true }

    static let logPageSize = 200

    init(url: URL) {
        let standardizedURL = url.standardizedFileURL
        self.url = standardizedURL
        self.key = standardizedURL.projectKey
        self.name = url.lastPathComponent
    }

    /// On another computer, reached with ssh (#13).
    var isRemote: Bool { url.isSSH }

    /// The Changes list: each changed file once, or in the staging-area mode what is staged, then what is not.
    var changes: [FileChange] { isStaging ? status.staged + status.unstaged : status.changes }

    /// Each changed file once, staged or not: for counting files and marking them, not for the list.
    var changedFiles: [FileChange] { status.changes }

    /// Whether `change` goes into the next commit: in the staging-area mode, whether it is staged.
    func isIncluded(_ change: FileChange) -> Bool {
        if isStaging { return change.stage == .staged }
        return commitOverrides[change.path] ?? (change.kind != .untracked)
    }

    var includedChanges: [FileChange] { changes.filter(isIncluded) }

    /// A file's tick in the Changes list: mixed when some of its lines stay out of the commit.
    func inclusion(_ change: FileChange) -> Inclusion {
        guard isIncluded(change) else { return .off }
        if isStaging { return .on }
        return excludedLines[change.path]?.isEmpty == false ? .mixed : .on
    }

    /// The files of `changes` that are on disk, to drag out of the window.
    func existingURLs(_ changes: [FileChange]) -> [URL] {
        // Files on another computer cannot be dragged out as files of this Mac.
        guard !isRemote else { return [] }
        return changes.compactMap { change in
            guard change.kind != .deleted else { return nil }
            let url = url.appendingPathComponent(change.path)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    /// Ticks or unticks whole files: lines picked in them before are forgotten.
    func setIncluded(_ included: Bool, _ changes: [FileChange]) {
        // In the staging-area mode (#35) a tick is git's index: the store stages or unstages.
        if isStaging {
            onStage?(included, changes)
            return
        }
        var overrides = commitOverrides, excluded = excludedLines
        var tracking: [FileChange] = []
        for change in changes {
            let standard = change.kind != .untracked
            overrides[change.path] = included == standard ? nil : included
            excluded[change.path] = nil
            if included ? change.kind == .untracked : change.kind == .added { tracking.append(change) }
        }
        if overrides != commitOverrides { commitOverrides = overrides }
        if excluded != excludedLines { excludedLines = excluded }
        // Ticking an unversioned file adds it to git, so it moves up among the changes; unticking a new file takes it
        // out of git again, back among the unversioned files. The tick shows at once and holds until the lists are
        // read again; it is let go of there, once the file's state says the same.
        if !tracking.isEmpty { onTrack?(included, tracking) }
    }

    /// The two sides of a branch or commit comparison, for its commit counts (#37): the newer one (the current branch,
    /// or the later commit) and the one compared with. nil for a stash or with no comparison.
    var comparisonSides: (newer: String, older: String)? {
        guard let comparison, comparison.stash == nil else { return nil }
        return (comparison.other?.title ?? status.branch ?? "HEAD", comparison.title)
    }

    /// What the Log lists: a comparison's one side (#37), every branch, the branches picked (#73), or HEAD.
    var logScope: [String] {
        if let range = logRange { return range.revisions }
        if logAllBranches { return ["--all"] }
        return logRefs
    }

    /// "main", "main, origin/feature", "main, dev +2" for the Log's branch filter.
    var logRefsLabel: String? {
        let names = logRefs.map(Self.shortRefName)
        switch names.count {
        case 0: return nil
        case 1, 2: return names.joined(separator: ", ")
        default: return "\(names[0]), \(names[1]) +\(names.count - 2)"
        }
    }

    /// "main", "origin/main", "v1.0" for a full ref name.
    static func shortRefName(_ ref: String) -> String {
        for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] where ref.hasPrefix(prefix) {
            return String(ref.dropFirst(prefix.count))
        }
        return ref
    }

    /// Ticks or unticks a branch in the Log's branch filter (#73).
    func toggleLogRef(_ name: String) {
        if let index = logRefs.firstIndex(of: name) { logRefs.remove(at: index) } else { logRefs.append(name) }
        logAllBranches = false
        logRange = nil
        loadLog(reset: true)
    }

    /// The current branch, or every branch, in the Log (#73).
    func showLogBranches(all: Bool) {
        logAllBranches = all
        logRefs = []
        logRange = nil
        loadLog(reset: true)
    }
    var branchLabel: String {
        status.branch ?? (status.headOID.map { String($0.prefix(7)) } ?? (status.isInitial ? L("no commits", "无提交") : "—"))
    }

    // MARK: Watching and refresh

    /// Seconds between looks at a repository on another computer: while DiffCode is in front, and behind other apps
    /// (still in sight, as when an agent works in a terminal next to it).
    static let remotePollSeconds = 5.0
    static let remoteBackgroundPollTicks = 3

    func startWatching() {
        if isRemote {
            guard pollTimer == nil, !isDormant else { return }
            let timer = Timer(timeInterval: Self.remotePollSeconds, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pollTicks += 1
                    guard NSApp.isActive || self.pollTicks % Self.remoteBackgroundPollTicks == 0 else { return }
                    self.scheduleRefresh()
                }
            }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
            return
        }
        guard watcher == nil, !needsAccess, !isDormant else { return }
        watcher = FileWatcher(root: url) { [weak self] _, gitStateChanged in
            let project = self
            DispatchQueue.main.async {
                guard let self = project else { return }
                self.fileIndexStale = true
                if gitStateChanged, !self.commits.isEmpty { self.logStale = true }
                self.scheduleRefresh()
            }
        }
    }

    func stopWatching() {
        watcher?.stop()
        watcher = nil
        pollTimer?.invalidate()
        pollTimer = nil
    }

    @ObservationIgnored var logStale = false

    /// Coalesces bursts of file events (a build can produce thousands) into at most ~1 refresh/second.
    func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        let delay = max(0.25, 1.0 - Date().timeIntervalSince(lastRefresh))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            if self.isVisibleProvider() {
                self.refresh()
            } else {
                self.needsRefreshWhenVisible = true
            }
        }
    }

    func refresh() {
        guard !needsAccess, !isDormant else { return }
        if refreshTask != nil {
            refreshQueued = true
            return
        }
        isRefreshing = true
        needsRefreshWhenVisible = false
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if self.gitDirectory == nil { self.gitDirectory = await Git.gitDirectory(in: self.url) }
                let fresh = try await Git.status(in: self.url, gitDirectory: self.gitDirectory, staging: self.usesStagingArea)
                // A merge that stopped for conflicts has its commit message ready; it goes in the box, as in the IDE.
                if fresh.operation == .merge, self.status.operation != .merge,
                   self.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let directory = self.gitDirectory, let prepared = await Git.preparedMessage(in: directory) {
                    self.commitMessage = prepared
                    self.prefilledMessage = prepared
                } else if fresh.operation != .merge, let prefilled = self.prefilledMessage {
                    if self.commitMessage == prefilled { self.commitMessage = "" }
                    self.prefilledMessage = nil
                }
                if fresh != self.status {
                    if self.isRemote {
                        // What file events say for a folder on this Mac: the files changed, and git's state too.
                        self.fileIndexStale = true
                        if fresh.headOID != self.status.headOID || fresh.branch != self.status.branch, !self.commits.isEmpty {
                            self.logStale = true
                        }
                    }
                    self.status = fresh
                }
                // Ticks of files that are no longer changed mean nothing, and must not come back if the file changes again.
                // A tick that is what the file's state says anyway (a file just added to git) is let go of, so it does not
                // hold the file ticked once its state changes again (an addition taken back with ⌘Z).
                let paths = Set(fresh.changes.map(\.path))
                let standard = Dictionary(fresh.changes.map { ($0.path, $0.kind != .untracked) }, uniquingKeysWith: { a, _ in a })
                let kept = self.commitOverrides.filter { path, ticked in standard[path].map { $0 != ticked } ?? false }
                if kept != self.commitOverrides { self.commitOverrides = kept }
                if self.excludedLines.keys.contains(where: { !paths.contains($0) }) {
                    self.excludedLines = self.excludedLines.filter { paths.contains($0.key) }
                }
                self.errorMessage = nil
            } catch {
                self.errorMessage = error.localizedDescription
            }
            self.hasLoaded = true
            self.isRefreshing = false
            self.lastRefresh = Date()
            self.refreshTask = nil
            if self.logStale, self.tab == .log {
                self.logStale = false
                self.loadLog(reset: true)
            }
            // Files edited, or a commit made: what differs from the commit compared with changes too.
            // Two commits compared with each other stay as they are.
            if let comparison = self.comparison, comparison.other == nil { self.loadComparison() }
            self.onRefreshed?(self)
            if self.refreshQueued {
                self.refreshQueued = false
                self.scheduleRefresh()
            }
        }
    }

    // MARK: Requests

    func request(for change: FileChange, ignoreWhitespace: Bool) -> DiffRequest {
        let head = status.isInitial ? Git.emptyTree : "HEAD"
        // The staging-area mode's halves (#35): HEAD against the index, and the index against the working tree.
        switch change.stage {
        case .staged:
            return DiffRequest(root: url, path: change.path, oldPath: change.oldPath, kind: change.kind,
                               source: .staged(base: head), ignoreWhitespace: ignoreWhitespace, indexVersion: change.indexHash)
        case .unstaged where change.kind != .conflicted && change.kind != .untracked:
            return DiffRequest(root: url, path: change.path, oldPath: nil, kind: change.kind,
                               source: .worktree(base: Git.indexRev), ignoreWhitespace: ignoreWhitespace, indexVersion: change.indexHash)
        default:
            let base = change.kind == .conflicted ? conflictBase.rev : head
            return DiffRequest(root: url, path: change.path, oldPath: change.oldPath, kind: change.kind,
                               source: .worktree(base: base), ignoreWhitespace: ignoreWhitespace)
        }
    }

    func request(for change: FileChange, in commit: Commit, ignoreWhitespace: Bool) -> DiffRequest {
        // Of several commits picked together (#72), between the two the file's changes are between.
        let (hash, parent) = combined?[change.path].map { ($0.after, $0.before) } ?? (commit.hash, commit.parents.first)
        return DiffRequest(root: url, path: change.path, oldPath: change.oldPath, kind: change.kind,
                           source: .commit(hash: hash, parent: parent), ignoreWhitespace: ignoreWhitespace)
    }

    var selectedCommit: Commit? {
        guard let id = selectedCommitID else { return nil }
        return commits.first { $0.id == id }
    }

    /// The commits picked together in the Log (#72), newest first as it lists them; empty unless there are two or more.
    var pickedCommits: [Commit] {
        guard selectedCommitIDs.count > 1 else { return [] }
        let picked = commits.filter { selectedCommitIDs.contains($0.hash) }
        return picked.count > 1 ? picked : []
    }

    // MARK: Log

    /// - Parameters:
    ///   - atLeast: load this many commits in one go, so a commit picked further down (in the Git graph) is in the list.
    ///   - completion: runs once the page is in place, unless a newer load replaced this one.
    func loadLog(reset: Bool, atLeast: Int = 0, completion: (() -> Void)? = nil) {
        if isLoadingLog, !reset { return }
        logTask?.cancel()
        isLoadingLog = true
        let skip = reset ? 0 : commits.count
        let query = logQuery, scope = logScope, history = self.history, author = logAuthor
        let limit = max(Self.logPageSize, atLeast)
        let knowsPaths = !historyPaths.isEmpty
        logTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var page: [Commit] = []
            var paths: [String: String] = [:]
            if let history {
                if let lines = history.lines {
                    async let commits = Git.lineHistory(history.path, lines: lines, rev: history.rev, in: self.url,
                                                        skip: skip, limit: limit, query: query, author: author)
                    // `git log -L` cannot name the file in each commit; the file's own history can.
                    if reset || !knowsPaths {
                        paths = (try? await Git.fileHistory(history.path, in: self.url, skip: 0, limit: 5000, scope: [history.rev]))?.paths ?? [:]
                    }
                    page = (try? await commits) ?? []
                } else {
                    // From the commit asked for (a file deleted since, say), otherwise from what the Log lists.
                    let result = try? await Git.fileHistory(history.path, in: self.url, skip: skip, limit: limit, query: query,
                                                            scope: (author?.logArguments ?? []) + (history.rev != "HEAD" ? [history.rev] : scope))
                    page = result?.commits ?? []
                    paths = result?.paths ?? [:]
                }
            } else {
                page = (try? await Git.log(in: self.url, skip: skip, limit: limit, query: query, scope: scope, author: author)) ?? []
            }
            if Task.isCancelled { return }
            if reset { self.historyPaths = paths } else { self.historyPaths.merge(paths) { old, _ in old } }
            if reset {
                self.commits = page
            } else {
                let known = Set(self.commits.map(\.hash))
                self.commits += page.filter { !known.contains($0.hash) }
            }
            self.hasMoreCommits = page.count >= limit
            self.isLoadingLog = false
            if reset { self.loadUnpushed() }
            if reset, self.selectedCommit == nil {
                self.selectedCommitID = self.commits.first?.id
            }
            completion?()
        }
    }

    /// Reads which commits are on no remote yet, and whether GitHub hosts the repository (#82).
    func loadUnpushed() {
        unpushedTask?.cancel()
        unpushedTask = Task { @MainActor [weak self, url] in
            let remotes = await Git.remoteURLs(in: url)
            let unpushed = await Git.unpushedCommits(in: url, remotes: remotes)
            guard let self, !Task.isCancelled else { return }
            if self.unpushed != unpushed { self.unpushed = unpushed }
            let github = Git.isOnGitHub(remotes)
            if self.onGitHub != github { self.onGitHub = github }
        }
    }

    /// Reads the branches that hold the selected commit (#82), for the line under its message.
    private func loadCommitBranches(_ hash: String) {
        branchesTask?.cancel()
        commitBranches = nil
        branchesTask = Task { @MainActor [weak self, url] in
            let branches = await Git.branches(containing: hash, in: url)
            guard let self, !Task.isCancelled, self.selectedCommitID == hash else { return }
            self.commitBranches = branches
        }
    }

    /// Reads who wrote what the Log lists, for its author menu (#58), unless that is known for this scope and HEAD.
    func loadLogAuthors() {
        let scope = logScope
        let key = scope.joined(separator: " ") + "@" + (status.headOID ?? "-")
        guard key != logAuthorsKey else { return }
        logAuthorsKey = key
        Task { @MainActor [weak self, url] in
            async let authors = Git.logAuthors(in: url, scope: scope)
            async let identity = Git.identity(in: url)
            let (list, me) = await (authors, identity)
            guard let self, self.logAuthorsKey == key else { return }
            self.logAuthors = list
            self.me = me
        }
    }

    /// Looks for the project's icon (`ProjectIcon`), off the main thread; `again` looks even if it already did.
    func lookForIcon(again: Bool = false) {
        guard !isRemote, !needsAccess, again || !iconLooked else { return }
        iconLooked = true
        let root = url
        Task.detached(priority: .utility) { [weak self] in
            let image = ProjectIcon.thumbnail(in: root).map { NSImage(cgImage: $0, size: NSSize(width: 24, height: 24)) }
            await MainActor.run { [weak self] in
                guard let self, self.icon !== image else { return }
                self.icon = image
            }
        }
    }

    /// Lists only `author`'s commits in the Log (#58), or everyone's.
    func filterLog(by author: LogAuthor?) {
        guard author != logAuthor else { return }
        logAuthor = author
        loadLog(reset: true)
    }

    /// Loads the file list of the selected commit. `completion` runs once the list is in place.
    func loadSelectedCommit(completion: @escaping () -> Void) {
        commitTask?.cancel()
        guard let commit = selectedCommit else {
            commitFiles = []
            commitBody = ""
            combined = nil
            selectedCommitFileID = nil
            completion()
            return
        }
        // Several commits picked (#72): what they changed together, and their subjects in place of one message.
        let picked = pickedCommits
        if !picked.isEmpty {
            let hashes = picked.map(\.hash)
            commitTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let files = (try? await Git.combinedFiles(picked, in: self.url)) ?? []
                if Task.isCancelled || self.pickedCommits.map(\.hash) != hashes { return }
                self.combined = Dictionary(files.map { ($0.change.path, (after: $0.after, before: $0.before)) }, uniquingKeysWith: { a, _ in a })
                self.commitFiles = files.map(\.change)
                self.commitBody = picked.map { "\($0.shortHash)  \($0.subject)" }.joined(separator: "\n")
                let keep = self.selectedCommitFileID.flatMap { id in self.commitFiles.contains { ChangeRow.fileID($0) == id } ? id : nil }
                self.selectedCommitFileID = keep ?? ChangeTree.orderedFiles(changes: self.commitFiles, flat: false, filter: "", splitUnversioned: false)
                    .first.map { ChangeRow.fileID($0) }
                completion()
            }
            return
        }
        loadCommitBranches(commit.hash)
        commitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            async let filesResult = Git.commitFiles(commit, in: self.url)
            async let bodyResult = Git.commitBody(commit.hash, in: self.url)
            let files = (try? await filesResult) ?? []
            let body = await bodyResult
            if Task.isCancelled || self.selectedCommitID != commit.id { return }
            self.commitFiles = files
            self.commitBody = body
            self.combined = nil
            // A file's history shows that file in each commit, under whatever name it had there.
            if let history = self.history {
                let path = self.historyPaths[commit.hash] ?? history.path
                if let file = files.first(where: { $0.path == path }) ?? files.first(where: { $0.oldPath == path || $0.path == history.path }) {
                    self.selectedCommitFileID = ChangeRow.fileID(file)
                    completion()
                    return
                }
            }
            let keep = self.selectedCommitFileID.flatMap { id in files.contains { ChangeRow.fileID($0) == id } ? id : nil }
            self.selectedCommitFileID = keep ?? ChangeTree.orderedFiles(changes: files, flat: false, filter: "", splitUnversioned: false)
                .first.map { ChangeRow.fileID($0) }
            completion()
        }
    }

    // MARK: Comparison

    /// Lists what differs from the commit compared with, resolving it again first: a branch may have moved,
    /// and a fork point moves with HEAD.
    func loadComparison() {
        guard let comparison else {
            compareTask?.cancel()
            compareChanges = []
            isLoadingCompare = false
            return
        }
        compareTask?.cancel()
        if compareChanges.isEmpty { isLoadingCompare = true }
        compareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var current = comparison
            let resolved = comparison.forkPoint
                ? await Git.mergeBase("HEAD", comparison.target, in: self.url)
                : await Git.resolveCommit(comparison.target, in: self.url)
            if let resolved { current.base = resolved }
            if let other = comparison.other, let hash = await Git.resolveCommit(other.target, in: self.url) {
                current.other?.hash = hash
            }
            let files = if let stash = comparison.stash {
                try? await Git.stashFiles(stash, in: self.url)
            } else {
                try? await Git.compareFiles(base: current.base, head: current.head, in: self.url)
            }
            // The commits on each side (#37): against the branch itself, not where it forked, so both directions count.
            let counts = comparison.stash != nil ? nil
                : await Git.leftRightCounts(comparison.target, current.other?.hash ?? "HEAD", in: self.url)
                    .map { CompareCounts(newer: $0.right, older: $0.left) }
            guard !Task.isCancelled, let active = self.comparison, active.target == comparison.target,
                  active.forkPoint == comparison.forkPoint else { return }
            if current != active { self.comparison = current }
            if counts != self.compareCounts { self.compareCounts = counts }
            if let files {
                if files != self.compareChanges { self.compareChanges = files }
                self.compareError = resolved == nil ? L("\(comparison.title) no longer exists · showing the last commit found",
                                                        "\(comparison.title) 已不存在 · 显示的是上次找到的提交") : nil
            } else {
                self.compareError = L("Could not compare with \(comparison.title)", "无法与 \(comparison.title) 比较")
            }
            self.isLoadingCompare = false
            self.onRefreshed?(self)
        }
    }

    /// The local change or compared file shown for `path` while comparing.
    func comparedChange(_ path: String) -> FileChange? {
        compareChanges.first { $0.path == path }
    }

    func request(compared change: FileChange, with comparison: Comparison, ignoreWhitespace: Bool) -> DiffRequest {
        var source: DiffRequest.Source = comparison.head.map { .commit(hash: $0, parent: comparison.base) } ?? .worktree(base: comparison.base)
        // A stash's new files are in a commit of their own.
        if change.kind == .untracked, let untracked = comparison.stash?.untracked {
            source = .commit(hash: untracked, parent: comparison.base)
        }
        return DiffRequest(root: url, path: change.path, oldPath: change.oldPath, kind: change.kind, source: source,
                           ignoreWhitespace: ignoreWhitespace)
    }

    // MARK: File index (Go to File)

    /// Every file in the repository. Serves the cached list instantly and refreshes it when stale.
    func files() async -> [String] {
        if let cached = fileIndex, !fileIndexStale { return cached }
        if let running = fileIndexTask { return await running.value }
        let task = Task<[String], Never> { [url] in await Git.listFiles(in: url) }
        fileIndexTask = task
        let list = await task.value
        await MainActor.run {
            self.fileIndex = list
            self.fileIndexStale = false
            self.fileIndexTask = nil
        }
        return list
    }

    var cachedFiles: [String]? { fileIndex }

    /// Forces the next `files()` call, and the tree, to list the repository again.
    func invalidateFiles() {
        fileIndexStale = true
        treeForceReload = true
    }

    /// Makes the tree list the repository again the next time it is shown.
    func invalidateTree() {
        treeForceReload = true
    }

    // MARK: File tree

    /// Changes whenever the set of files in the working tree may have: HEAD moved, or something was added,
    /// removed, renamed or is untracked. Edits to tracked files leave it alone, so an agent rewriting
    /// files never makes the tree list the repository again.
    private var listingStamp: String {
        var stamp = status.headOID ?? "-"
        for change in status.changes where change.kind != .modified {
            stamp += "\n\(change.kind.rawValue) \(change.path)"
        }
        return stamp
    }

    /// Builds the tree from the current file listing; a no-op when the tree is already up to date.
    /// Waits for the first status, which the listing is keyed on; the refresh that delivers it calls again.
    func loadTree() {
        guard hasLoaded else { return }
        let stamp = listingStamp
        let current = treeIndex != nil && !treeForceReload && stamp == treeStamp
        // An ignored file coming or going changes nothing git reports: while they show, they are listed again (that
        // listing stops at folders ignored as a whole, so it is cheap).
        if current, !showsIgnored { return }
        if treeTask != nil {
            treeReloadQueued = true
            return
        }
        if treeIndex != nil, !current { fileIndexStale = true }
        treeForceReload = false
        treeStamp = stamp
        isLoadingTree = treeIndex == nil
        treeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let first = self.treeIndex == nil
            let list = current ? Array(self.treeIndex?.listedPaths ?? []) : await self.files()
            let ignored = self.showsIgnored ? await Git.listIgnored(in: self.url) : []
            if self.treeIndex?.isBuilt(from: list, ignored: ignored) != true || self.treeIndex?.listedFoldersChanged() == true {
                // Ignored folders are read from disk when opened: not on another computer (#13), where they stay closed.
                let folder: URL? = self.isRemote ? nil : self.url
                let index = await Task.detached(priority: .userInitiated) { FileTreeIndex(paths: list, ignored: ignored, folder: folder) }.value
                self.treeIndex = index
                self.treeVersion += 1
                if !self.treeFilter.isEmpty { self.updateTreeFilter() }
            }
            self.isLoadingTree = false
            self.treeTask = nil
            // A file located before the tree existed can only be scrolled to now.
            if first, self.treeSelectedID != nil { self.treeRevealToken += 1 }
            if self.treeReloadQueued {
                self.treeReloadQueued = false
                self.loadTree()
            }
        }
    }

    /// The rows the tree shows right now: the fuzzy matches while filtering, otherwise the open directories.
    func treeRows() -> [TreeRow] {
        guard let index = treeIndex else { return [] }
        if !treeFilter.trimmingCharacters(in: .whitespaces).isEmpty {
            return FileTree.rows(matches: treeMatches, changes: changedFiles, ignored: index.ignoredFiles)
        }
        return FileTree.rows(index: index, expanded: treeExpanded, changes: changedFiles)
    }

    func updateTreeFilter() {
        treeFilterTask?.cancel()
        let query = treeFilter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, let index = treeIndex else {
            treeMatches = []
            return
        }
        let paths = index.paths
        treeFilterTask = Task { @MainActor [weak self] in
            let ranked = await Task.detached(priority: .userInitiated) {
                Fuzzy.rank(query: query, in: paths, limit: 200, isCancelled: { Task.isCancelled })
            }.value
            guard let self, !Task.isCancelled else { return }
            self.treeMatches = ranked
            // Keep the selection on a visible row so ↩ always opens something.
            if !ranked.contains(where: { TreeRow.fileID($0.path) == self.treeSelectedID }) {
                self.treeSelectedID = ranked.first.map { TreeRow.fileID($0.path) }
            }
        }
    }

    /// Opens the directories above `path`, selects it and scrolls it into view.
    /// Returns false when the working tree has no such file.
    @discardableResult
    func revealInTree(_ path: String, flash: Bool) -> Bool {
        if let index = treeIndex, !index.paths.contains(path) { return false }
        if !treeFilter.isEmpty {
            treeFilter = ""
            treeMatches = []
        }
        for directory in FileTree.ancestors(of: path) { treeExpanded.insert(directory) }
        let id = TreeRow.fileID(path)
        treeSelectedID = id
        treeRevealToken += 1
        if flash {
            treeFlashID = id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                if self?.treeFlashID == id { self?.treeFlashID = nil }
            }
        }
        return true
    }
}
