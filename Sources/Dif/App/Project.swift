import AppKit
import Observation

/// What the list column shows. The file tree lives in the sidebar and is always there.
enum ProjectTab: String { case changes, log }

/// What changes when a linked work tree is added to a repository or goes from it.
enum WorktreesStamp: Equatable {
    /// When the folder git keeps them in last changed; nil without one.
    case folder(Date?)
    /// On another computer (#166), those the look at its status found.
    case listed(String)

    var isNone: Bool {
        switch self {
        case .folder(let changed): changed == nil
        case .listed(let found): found.isEmpty
        }
    }
}

/// The Log narrowed to one file's commits, or to the commits that changed some of its lines.
struct HistoryFilter: Equatable {
    /// The file's path in `rev`, or the folder's.
    var path: String
    /// 1-based lines of the file as `rev` has it; nil for the whole file.
    var lines: ClosedRange<Int>?
    /// Where the history starts, and where `lines` are counted.
    var rev: String = "HEAD"
    /// `path` is a folder: the Log lists the commits that changed anything under it, and each commit only what it
    /// changed there.
    var isFolder = false

    var name: String { (path as NSString).lastPathComponent }

    /// "Main.kt", "Main.kt:12-20", "Sources/".
    var label: String {
        if isFolder { return name + "/" }
        guard let lines else { return name }
        return lines.count > 1 ? "\(name):\(lines.lowerBound)-\(lines.upperBound)" : "\(name):\(lines.lowerBound)"
    }

    /// For a folder's history, whether a commit's change is in the folder: a file moved out of it or into it counts.
    func holds(_ change: FileChange) -> Bool { OneFolder.touches(path, change) }
}

/// The Changes tab comparing the working tree with another commit or branch instead of HEAD:
/// everything that changed since then, committed or not, as when reviewing what an agent did.
/// Or comparing two commits with each other, picked together in the Log or the Git graph, or two branches.
struct Comparison: Equatable {
    /// What was picked: a full ref name or a commit hash. Resolved again on each refresh, since a branch moves.
    var target: String
    /// "main", "a1b2c3d".
    var title: String
    /// Compare with where HEAD (or `other`) and `target` forked, so commits made on `target` since then do not show,
    /// reversed.
    var forkPoint: Bool
    /// The commit compared with.
    var base: String
    /// The newer end, when two commits are compared, or the branch on the right; nil for the working tree.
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

    /// Two branches or tags compared with each other. They move with what is committed and fetched; two commits stay as
    /// they are.
    var isBetweenRefs: Bool { target.hasPrefix("refs/") && other?.target.hasPrefix("refs/") == true }

    /// The same two the other way round; nil with the working tree, which is always on the right, and for a stash.
    var swapped: Comparison? {
        guard let other, stash == nil else { return nil }
        // Where a branch is goes by its name until it is looked up again.
        return Comparison(target: other.target, title: other.title, forkPoint: forkPoint, base: forkPoint ? base : other.hash,
                          other: End(target: target, title: title, hash: forkPoint ? target : base))
    }

    /// The same two sides, wherever their branches are by now.
    func hasSameEnds(as another: Comparison) -> Bool {
        target == another.target && forkPoint == another.forkPoint && other?.target == another.other?.target
    }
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
    /// Said over the list in place of "Commits only on …": what a push sends (#96).
    var heading: String?
    /// The push those commits belong to, when it is not the plain one (#143): the heading has a button for it.
    var push: Push?

    struct Push: Equatable {
        var local: String
        var target: Git.RemoteBranch
    }

    var revisions: [String] { [include, "^" + exclude] }
}

/// The lines between the Log's commits (#94).
struct LogGraph {
    var rows: [GraphRow]
    /// Lanes the widest row touches.
    var lanes: Int
    private var index: [String: Int]

    init(rows: [GraphRow]) {
        self.rows = rows
        lanes = rows.map(\.width).max() ?? 1
        index = Dictionary(rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func row(_ hash: String) -> GraphRow? { index[hash].map { rows[$0] } }

    /// Of the lanes, how many the Log's list `width` wide shows: what fits in a quarter of it, and at least 2.
    static func shown(needed: Int, width: CGFloat, lane: CGFloat) -> Int {
        let fit = Int(((width / 4 - 6) / lane).rounded(.down))
        return max(1, min(needed, max(2, fit)))
    }
}

/// How many commits only each side of a comparison has (#37).
struct CompareCounts: Equatable {
    /// On HEAD (or the later commit) and not on what it is compared with: what HEAD is ahead by.
    var newer: Int
    /// On what HEAD is compared with and not on HEAD: what HEAD is behind by.
    var older: Int
}

/// At most `most` repositories read their status at once (#113): refreshing a folder of hundreds of repositories
/// started a git for each at the same moment. The others wait their turns, first come first served.
actor StatusTurns {
    static let shared = StatusTurns(most: 8)
    private let most: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(most: Int) { self.most = most }

    func take() async {
        if running < most {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// The turn passes to the next one waiting, if any.
    func giveBack() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }
}

/// A repository in the sidebar, with its live status and per-project UI state.
@MainActor
@Observable
final class Project: Identifiable {
    let id = UUID()
    let url: URL
    /// How the repository is saved: its local path or its full SSH address.
    let key: String
    /// The folder's own name (the last part of its address over SSH).
    let folderName: String
    /// A name of its own the user gave the project in DiffCode (#127), shown in its place everywhere; the folder keeps
    /// its name. nil: the folder's name.
    var displayName: String?
    /// What the project goes by wherever it shows.
    var name: String { displayName ?? folderName }

    var status = RepoStatus() {
        didSet {
            versions.status = ListVersion.next()
            narrow()
        }
    }
    /// The folder of the repository that is all that shows, and what of the status is in it (`OneFolder`).
    var narrowed = Narrowed() { didSet { versions.narrowed = ListVersion.next() } }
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
    /// What git kept of its work trees, as of the last look at them (nil: never looked).
    @ObservationIgnored var worktreesStamp: WorktreesStamp?

    /// The project's own icon (its app's, its site's…), shown in the list in place of the monogram; nil while none
    /// was found. Looked for once the row first shows, and again on Refresh.
    var icon: NSImage?
    @ObservationIgnored private var iconLooked = false
    /// Where an icon the user gave it in DiffCode is kept (#183), there or not, and whether `icon` is that one.
    let ownIconFile: URL
    var hasOwnIcon = false
    /// A work tree listed under its repository has a quiet mark, unless the user gave it an icon.
    var showsWorktreeMark: Bool { worktreeOf != nil && !hasOwnIcon }

    var tab: ProjectTab = .changes {
        didSet {
            if showsFiles { showsFiles = false }
            if tab != oldValue { viewerClosed = false; revisionView = nil }
        }
    }
    /// With the file tree as a tab of the list (#167), it is the one on top, over `tab`. Bringing either of those up
    /// (setting `tab`, to the same one too) puts it away.
    var showsFiles = false
    /// The file on screen was closed with the × in the viewer's header (#87): the viewer shows nothing, rather than the
    /// list's first file, until a file is picked again. Picking anything, in a list, the tree or a search, lets go of it.
    var viewerClosed = false

    // Local changes
    var selectedChangeID: String? {
        didSet {
            if selectedChangeID != nil { viewerClosed = false }
            if selectedChangeID != oldValue { revisionView = nil }
        }
    }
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
    /// The repository's git-flow settings as last read (#116), for the Git Flow menu to know what applies.
    @ObservationIgnored var gitFlow: GitFlowState?

    // Branches and remotes
    /// What is running against the repository's branches or remotes, shown by the branch: "Pushing…".
    var activity: String?
    /// A network operation, which can be stopped; a checkout runs to its end.
    var activityCancellable = false
    @ObservationIgnored var activityTask: Task<Void, Never>?
    /// A push without its dialog is being looked into, up to `activity`: pressed again, there is nothing to do.
    @ObservationIgnored var pushBegins = false
    /// `.git`, or a linked worktree's own directory, where git keeps the marker of a merge in progress.
    @ObservationIgnored private(set) var gitDirectory: URL?
    /// What the left side shows for a file in conflict.
    var conflictBase: ConflictBase = .head
    /// "Show Only Conflicts" was clicked (#195): `showsOnlyConflicts` says whether there are any to show.
    var onlyConflicts = false
    /// The merge message put in the box, so that it goes again if the merge is abandoned rather than committed.
    @ObservationIgnored private var prefilledMessage: String?

    /// A file opened by its path (from the tree or a search) rather than picked in the Changes or Log list.
    /// The viewer keeps following it: a diff while it has local changes, the plain file otherwise.
    var browsedPath: String? {
        didSet {
            if browsedPath != nil { viewerClosed = false }
            revisionView = nil
            // Opened, or let go of to show the lists' pick again: the preview tab shows what the lists pick (#120).
            followsList = true
        }
    }
    /// The files kept open above the viewer (#120), in their order: those kept open, and at most one preview tab (not
    /// `pinned`) that each file picked in a list replaces. This project's own; not kept across launches.
    var viewerTabs: [ViewerTab] = []
    /// The tab on screen; nil when there is none, or the one the lists pick has nothing to show.
    var activeTabID: UUID?
    /// The viewer shows what the lists pick, in the preview tab, as it always did. Off while a tab chosen by itself is
    /// on screen: a file kept open, or the preview tab clicked; picking anything in a list puts it back on.
    var followsList = true
    /// A file as a commit had it, opened from the Annotate column's menu (#119). It stays on screen until something
    /// else is picked: a row of a list, a file, a tab. Picking any of them lets go of it.
    var revisionView: DiffRequest? {
        didSet { if revisionView != nil { viewerClosed = false } }
    }

    // Files
    var treeSelectedID: String? {
        didSet {
            // Moved from elsewhere (another file opened, one located): the other picked rows go.
            if treeSelectedID.map({ !treeSelectedIDs.contains($0) }) ?? true { treeSelectedIDs = treeSelectedID.map { [$0] } ?? [] }
        }
    }
    /// Every row picked in the tree (⌘-click, ⇧-click, ⌘A; #124), `treeSelectedID` among them.
    var treeSelectedIDs: Set<String> = []
    var treeExpanded: Set<String> = [] { didSet { versions.treeExpanded = ListVersion.next() } }
    var treeFilter = ""
    var treeMatches: [Fuzzy.Ranked] = [] { didSet { versions.treeMatches = ListVersion.next() } }
    /// Bumped whenever the file index is rebuilt.
    var treeVersion = 0
    var isLoadingTree = false
    /// Bumped to scroll the tree to its selection.
    var treeRevealToken = 0
    /// The row that was just located, highlighted briefly.
    var treeFlashID: String?

    // Log
    var commits: [Commit] = []
    /// The commits picked in the docked graph (#179), as it lists them: the Log shows them, and need not have them.
    var graphPicks: [Commit] = []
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
    /// The Log's commits as a graph (#94), and what they were when it was worked out.
    @ObservationIgnored private var logGraphCache: (key: Int, graph: LogGraph)?

    /// The lines between the Log's commits (#94), a row for each; nil while the Log lists only what a search, an author,
    /// a file's history or a folder picks, whose commits do not join up. Worked out again only when the commits, or the
    /// labels on them, change.
    var logGraph: LogGraph? {
        guard history == nil, logFolder == nil, logAuthor == nil, logQuery.trimmingCharacters(in: .whitespaces).isEmpty, !commits.isEmpty else { return nil }
        var hasher = Hasher()
        for commit in commits {
            hasher.combine(commit.hash)
            hasher.combine(commit.refs)
        }
        let key = hasher.finalize()
        if let cache = logGraphCache, cache.key == key { return cache.graph }
        let graph = LogGraph(rows: CommitGraph.layout(commits))
        logGraphCache = (key, graph)
        return graph
    }
    /// Commits only on each side of the comparison (#37): the newer side (HEAD, or the later commit) and the side
    /// compared with. nil until counted, and for a stash.
    var compareCounts: CompareCounts?
    var hasMoreCommits = true
    var isLoadingLog = false
    var selectedCommitID: String? {
        didSet { if selectedCommitID != oldValue { revisionView = nil } }
    }
    var commitFiles: [FileChange] = [] { didSet { versions.commitFiles = ListVersion.next() } }
    /// The commit whose files are all listed though the project is narrowed to a folder: one from elsewhere was asked for.
    @ObservationIgnored var wholeCommit: String?
    /// How many files of the commit in the Log are not in `commitFiles`, being outside that folder.
    var commitLeftOut = 0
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
    var selectedCommitFileID: String? {
        didSet {
            if selectedCommitFileID != nil { viewerClosed = false }
            if selectedCommitFileID != oldValue { revisionView = nil }
        }
    }
    var commitCollapsed: Set<String> = []

    // History
    /// The Log lists this file's (or these lines') commits instead of a branch's.
    var history: HistoryFilter?
    /// The path the history's file had in each commit listed (it may have been renamed).
    @ObservationIgnored var historyPaths: [String: String] = [:]

    // Comparison
    /// The Changes tab lists what differs from this commit instead of the local changes.
    var comparison: Comparison?
    var compareChanges: [FileChange] = [] { didSet { versions.compareChanges = ListVersion.next() } }
    /// What else differs, outside the folder the project is narrowed to: only counted.
    var compareLeftOut: [FileChange] = []
    var compareSelectedID: String? {
        didSet {
            if compareSelectedID != nil { viewerClosed = false }
            if compareSelectedID != oldValue { revisionView = nil }
        }
    }
    var compareCollapsed: Set<String> = []
    var isLoadingCompare = false
    var compareError: String?

    @ObservationIgnored private var watcher: FileWatcher?
    /// A repository on another computer (#13) has no file events: the store looks at it every few seconds instead.
    @ObservationIgnored private var isPolled = false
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
    /// A path to scroll to once the tree has listed again: ignored files only join the listing after the switch is on.
    @ObservationIgnored var pendingRevealPath: String?
    /// The staging-area mode (#35): the list is the index's two halves, a tick stages, and Commit takes the index.
    var usesStagingArea = false
    /// When the project last changed, in seconds since 1970: the commit checked out was made, or a file not committed yet
    /// was written, whichever is later. Found by each refresh, only while the list is ordered by it (#142).
    @ObservationIgnored private(set) var lastChange: TimeInterval?
    @ObservationIgnored private var headTime: (oid: String, time: TimeInterval?)?
    /// Whether a refresh is on its way or due, so that `lastChange` may be about to move.
    var isBeingRead: Bool { !needsAccess && !isDormant && (refreshTask != nil || refreshScheduled || needsRefreshWhenVisible) }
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
        self.folderName = url.lastPathComponent
        self.ownIconFile = OwnIcon.file(for: key)
    }

    /// On another computer, reached with ssh (#13).
    var isRemote: Bool { url.isSSH }

    /// The repository's changes: each changed file once, or in the staging-area mode what is staged, then what is not.
    /// The Changes list has `listed` of them.
    var changes: [FileChange] { isStaging ? status.split : status.changes }

    /// Each changed file once, staged or not: for counting files and marking them, not for the list.
    var changedFiles: [FileChange] { status.changes }

    /// Whether `change` goes into the next commit: in the staging-area mode, whether it is staged.
    func isIncluded(_ change: FileChange) -> Bool {
        if isStaging { return change.stage == .staged }
        return commitOverrides[change.path] ?? (change.kind != .untracked)
    }

    /// The files that go into the next commit. Narrowed to a folder, only that folder's do.
    var includedChanges: [FileChange] { listed.filter(isIncluded) }

    /// What the next commit takes, for the line over its message.
    struct CommitTotals {
        var files = 0, partial = 0, added = 0, deleted = 0
    }

    var commitTotals: CommitTotals {
        let staging = isStaging, excludedLines = excludedLines
        var totals = CommitTotals()
        for change in listed where isIncluded(change) {
            totals.files += 1
            totals.added += change.additions ?? 0
            totals.deleted += change.deletions ?? 0
            // Lines left out of a file do not count. In the staging-area mode (#35), the index's own counts are exact.
            guard !staging, let out = excludedLines[change.path], !out.isEmpty else { continue }
            totals.partial += 1
            totals.added -= out.reduce(0) { $0 + ($1.removed ? 0 : 1) }
            totals.deleted -= out.reduce(0) { $0 + ($1.removed ? 1 : 0) }
        }
        totals.added = max(0, totals.added)
        totals.deleted = max(0, totals.deleted)
        return totals
    }

    /// Which write each value the lists are made from is at (`ListVersion`). Read through the functions below, which
    /// also read the value: a view that keeps rows by its number is drawn again when it is written to.
    private struct Versions {
        var status = 0, narrowed = 0, commitFiles = 0, compareChanges = 0, treeExpanded = 0, treeMatches = 0
    }
    @ObservationIgnored private var versions = Versions()

    var changesPart: ListingKey.Part {
        _ = (status, narrowed)
        return ListingKey.Part(project: id, version: narrowsChanges ? versions.narrowed : versions.status, isStaging: isStaging,
                               collapsed: collapsed, from: listedFrom, onlyConflicts: showsOnlyConflicts)
    }

    var comparePart: ListingKey.Part {
        _ = compareChanges
        return ListingKey.Part(project: id, version: versions.compareChanges, collapsed: compareCollapsed, from: comparedFrom)
    }

    var commitPart: ListingKey.Part {
        _ = commitFiles
        return ListingKey.Part(project: id, version: versions.commitFiles, collapsed: commitCollapsed, from: commitFilesFrom)
    }

    /// What `treeRows` is made from.
    struct TreeRowsKey: Equatable {
        var project: UUID
        var index: Int
        var expanded: Int
        var matches: Int
        var status: Int
        var from: String
        var isFiltering: Bool
        /// File Details is on, and how many times its numbers were others.
        var showsDetails: Bool
        var details: Int
    }

    /// Whether the tree shows its details column: not for a repository on another computer, whose files cannot be read
    /// from here.
    var showsDetails: Bool { Settings.shared.treeFileDetails && !isRemote }

    var treeRowsKey: TreeRowsKey {
        _ = (status, treeExpanded, treeMatches)
        return TreeRowsKey(project: id, index: treeVersion, expanded: versions.treeExpanded, matches: versions.treeMatches,
                           status: versions.status, from: onlyFolder ?? "",
                           isFiltering: !treeFilter.trimmingCharacters(in: .whitespaces).isEmpty,
                           showsDetails: showsDetails, details: showsDetails ? FileDetails.shared.version(root: url) : 0)
    }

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

    func startWatching() {
        if isRemote {
            isPolled = !isDormant
            return
        }
        guard watcher == nil, !needsAccess, !isDormant else { return }
        watcher = FileWatcher(root: url) { [weak self] changes in
            let project = self
            DispatchQueue.main.async {
                guard let self = project else { return }
                self.fileIndexStale = true
                if changes.gitState {
                    self.graphStale = true
                    if !self.commits.isEmpty { self.logStale = true }
                }
                self.scheduleRefresh()
            }
        }
    }

    func stopWatching() {
        watcher?.stop()
        watcher = nil
        isPolled = false
    }

    /// How the next look at a repository on another computer is planned. nil for one on this Mac or folded away, and for
    /// one that is about to be read anyway.
    func polled(isOnScreen: Bool) -> Polling.Repository? {
        guard isPolled, let computer = url.sshTarget, refreshTask != nil || (hasLoaded && !refreshScheduled) else { return nil }
        return .init(computer: computer, isOnScreen: isOnScreen, isBusy: refreshTask != nil, last: lastRefresh)
    }

    @ObservationIgnored var logStale = false
    /// Git's state may have changed since the docked graph (#165) was read.
    @ObservationIgnored var graphStale = false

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

    /// DiffCode came back to the front with this project on screen: read once more even though it is watched, in case a
    /// change was not told of (#202), its branches too. Not when that was done a moment ago.
    func lookAgain() {
        guard !isPolled, hasLoaded, Date().timeIntervalSince(lastRefresh) >= 2 else { return }
        graphStale = true
        refresh(quietly: true)
    }

    /// As if the last look at it was some time ago, for the tests.
    func forgetLastLook() { lastRefresh = .distantPast }

    /// - Parameter quietly: without the spinner, for a look nobody asked for.
    func refresh(quietly: Bool = false) {
        guard !needsAccess, !isDormant else { return }
        if refreshTask != nil {
            refreshQueued = true
            return
        }
        isRefreshing = !quietly
        needsRefreshWhenVisible = false
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if self.gitDirectory == nil { self.gitDirectory = await Git.gitDirectory(in: self.url) }
                await StatusTurns.shared.take()
                let fresh: RepoStatus
                do {
                    fresh = try await Git.status(in: self.url, gitDirectory: self.gitDirectory, staging: self.usesStagingArea)
                } catch {
                    await StatusTurns.shared.giveBack()
                    throw error
                }
                await StatusTurns.shared.giveBack()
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
                // Named by the status before or after: saved again, rolled back, deleted. Asked before the two are
                // compared, as a file saved twice can have the same status both times.
                if self.showsDetails {
                    FileDetails.shared.changed((fresh.changes + self.status.changes).map(\.path),
                                               headMoved: self.hasLoaded && fresh.headOID != self.status.headOID, root: self.url)
                }
                if fresh != self.status {
                    // On another computer, the only sign that the files changed, and git's state too: a commit, a
                    // checkout or a push in a terminal. Here one more, as macOS does not always tell of every change.
                    self.fileIndexStale = true
                    if fresh.movedSince(self.status) {
                        if self.hasLoaded { self.graphStale = true }
                        if !self.commits.isEmpty { self.logStale = true }
                    }
                    self.status = fresh
                    // The next merge starts with the whole list.
                    if self.onlyConflicts, fresh.conflictCount == 0 { self.onlyConflicts = false }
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
                if Settings.shared.projectOrder == .recent { await self.findLastChange(fresh) }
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
            if let comparison = self.comparison, comparison.other == nil || comparison.isBetweenRefs { self.loadComparison() }
            self.onRefreshed?(self)
            if self.refreshQueued {
                self.refreshQueued = false
                self.scheduleRefresh()
            }
        }
    }

    private func findLastChange(_ status: RepoStatus) async {
        if let oid = status.headOID, headTime?.oid != oid { headTime = (oid, await Git.headTime(in: url)) }
        let written = await HostFiles.lastModified(status.changes.map(\.path), in: url)
        // A clock that is ahead, or a file dated in the future, does not keep a project first for good.
        let times = [status.headOID == nil ? nil : headTime?.time, written].compactMap { $0 }
        lastChange = times.max().map { min($0, Date().timeIntervalSince1970) }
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

    /// Picks this commit alone, or none.
    func pickCommit(_ hash: String?) {
        selectedCommitIDs = hash.map { [$0] } ?? []
        selectedCommitID = hash
    }

    var selectedCommit: Commit? {
        guard let id = selectedCommitID else { return nil }
        return commits.first { $0.id == id } ?? graphPicks.first { $0.id == id }
    }

    /// The commits picked together in the Log (#72), newest first as it lists them; empty unless there are two or more.
    var pickedCommits: [Commit] {
        guard selectedCommitIDs.count > 1 else { return [] }
        let listed = commits.filter { selectedCommitIDs.contains($0.hash) }
        let inGraph = graphPicks.filter { selectedCommitIDs.contains($0.hash) }
        let picked = inGraph.count > listed.count ? inGraph : listed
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
        let query = logQuery, scope = logScope, history = self.history ?? logFolder, author = logAuthor
        let limit = max(Self.logPageSize, atLeast)
        let knowsPaths = !historyPaths.isEmpty
        logTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var page: [Commit] = []
            var paths: [String: String] = [:]
            if let history {
                if history.isFolder {
                    page = (try? await Git.folderHistory(history.path, in: self.url, skip: skip, limit: limit, query: query,
                                                         scope: (author?.logArguments ?? []) + (history.rev != "HEAD" ? [history.rev] : scope))) ?? []
                } else if let lines = history.lines {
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
                let wasListed = self.commits.contains { $0.id == self.selectedCommitID }
                self.commits = page
                // Listed here until now, the commit picked is gone, also when it was picked in the graph (#179).
                if wasListed, !page.contains(where: { $0.id == self.selectedCommitID }) { self.graphPicks = [] }
            } else {
                let known = Set(self.commits.map(\.hash))
                self.commits += page.filter { !known.contains($0.hash) }
            }
            self.hasMoreCommits = page.count >= limit
            self.isLoadingLog = false
            if reset { self.loadUnpushed() }
            if reset, self.selectedCommit == nil {
                self.pickCommit(self.commits.first?.id)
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

    /// Looks for the project's icon, off the main thread: the one the user gave it (#183), else the one recognised in it
    /// (`ProjectIcon`), which a work tree of another project and one on another computer do not have. `again` looks even
    /// if it already did.
    func lookForIcon(again: Bool = false) {
        guard again || !iconLooked else { return }
        // A folder the sandbox does not open yet is looked in once it does.
        iconLooked = !needsAccess
        let own = ownIconFile
        let root = worktreeOf == nil && !isRemote && !needsAccess ? url : nil
        Task.detached(priority: .utility) { [weak self] in
            let given = OwnIcon.read(own, pixels: ProjectIcon.pixels)
            let image = (given ?? root.flatMap { ProjectIcon.thumbnail(in: $0) }).map { image in
                // As wide as it is high at most: a picture of another shape keeps it.
                let side = CGFloat(max(image.width, image.height, 1))
                return NSImage(cgImage: image, size: NSSize(width: 24 * CGFloat(image.width) / side, height: 24 * CGFloat(image.height) / side))
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.hasOwnIcon != (given != nil) { self.hasOwnIcon = given != nil }
                if self.icon !== image { self.icon = image }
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
        if wholeCommit != selectedCommitID { wholeCommit = nil }
        guard let commit = selectedCommit else {
            commitFiles = []
            commitLeftOut = 0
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
                var files = (try? await Git.combinedFiles(picked, in: self.url)) ?? []
                if Task.isCancelled || self.pickedCommits.map(\.hash) != hashes { return }
                files = self.listedInLog(files) { $0.change }
                self.combined = Dictionary(files.map { ($0.change.path, (after: $0.after, before: $0.before)) }, uniquingKeysWith: { a, _ in a })
                self.commitFiles = files.map(\.change)
                self.commitBody = picked.map { "\($0.shortHash)  \($0.subject)" }.joined(separator: "\n")
                let keep = self.selectedCommitFileID.flatMap { id in self.commitFiles.contains { ChangeRow.fileID($0) == id } ? id : nil }
                self.selectedCommitFileID = keep ?? ChangeTree.orderedFiles(from: self.commitFilesFrom, changes: self.commitFiles, flat: false,
                                                                            filter: "", splitUnversioned: false)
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
            var files = (try? await filesResult) ?? []
            let body = await bodyResult
            if Task.isCancelled || self.selectedCommitID != commit.id { return }
            // A folder's history lists only what each commit changed in that folder.
            files = self.listedInLog(files) { $0 }
            self.commitFiles = files
            self.commitBody = body
            self.combined = nil
            // A file's history shows that file in each commit, under whatever name it had there.
            if let history = self.history, !history.isFolder {
                let path = self.historyPaths[commit.hash] ?? history.path
                if let file = files.first(where: { $0.path == path }) ?? files.first(where: { $0.oldPath == path || $0.path == history.path }) {
                    self.selectedCommitFileID = ChangeRow.fileID(file)
                    completion()
                    return
                }
            }
            let keep = self.selectedCommitFileID.flatMap { id in files.contains { ChangeRow.fileID($0) == id } ? id : nil }
            self.selectedCommitFileID = keep ?? ChangeTree.orderedFiles(from: self.commitFilesFrom, changes: files, flat: false, filter: "",
                                                                        splitUnversioned: false)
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
            clearCompared()
            isLoadingCompare = false
            return
        }
        compareTask?.cancel()
        if compareChanges.isEmpty, compareLeftOut.isEmpty { isLoadingCompare = true }
        compareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var current = comparison
            let resolved = comparison.forkPoint
                ? await Git.mergeBase(comparison.other?.target ?? "HEAD", comparison.target, in: self.url)
                : await Git.resolveCommit(comparison.target, in: self.url)
            // What of the two is there no more: deleted since.
            var gone = resolved == nil ? comparison.title : nil
            if let resolved { current.base = resolved }
            if let other = comparison.other {
                if let hash = await Git.resolveCommit(other.target, in: self.url) { current.other?.hash = hash } else { gone = other.title }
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
            guard !Task.isCancelled, let active = self.comparison, active.hasSameEnds(as: comparison) else { return }
            if current != active { self.comparison = current }
            if counts != self.compareCounts { self.compareCounts = counts }
            if let files {
                self.setCompared(files)
                self.compareError = gone.map { L("\($0) no longer exists · showing the last commit found",
                                                 "\($0) 已不存在 · 显示的是上次找到的提交") }
            } else {
                self.compareError = L("Could not compare with \(comparison.title)", "无法与 \(comparison.title) 比较")
            }
            self.isLoadingCompare = false
            self.onRefreshed?(self)
        }
    }

    /// The local change or compared file shown for `path` while comparing.
    func comparedChange(_ path: String) -> FileChange? {
        compareChanges.first { $0.path == path } ?? compareLeftOut.first { $0.path == path }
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
            // A file located before the tree existed can only be scrolled to now — and so can one whose folder only
            // joined the listing on this pass (an ignored file, once ignored files are shown).
            if first, self.treeSelectedID != nil { self.treeRevealToken += 1 }
            if let pending = self.pendingRevealPath, self.treeIndex?.paths.contains(pending) == true {
                for directory in FileTree.ancestors(of: pending) { self.treeExpanded.insert(directory) }
                self.treeSelectedID = TreeRow.fileID(pending)
                self.treeRevealToken += 1
                self.treeFlashID = TreeRow.fileID(pending)
                self.pendingRevealPath = nil
            }
            if self.treeReloadQueued {
                self.treeReloadQueued = false
                self.loadTree()
            }
        }
    }

    /// The rows the tree shows right now: the fuzzy matches while filtering, otherwise the open directories, from the
    /// folder the project is narrowed to if it is.
    func treeRows() -> [TreeRow] {
        guard let index = treeIndex else { return [] }
        var rows: [TreeRow]
        if !treeFilter.trimmingCharacters(in: .whitespaces).isEmpty {
            rows = FileTree.rows(matches: treeMatches, changes: changedFiles, ignored: index.ignoredFiles)
        } else {
            rows = FileTree.rows(from: onlyFolder ?? "", index: index, expanded: treeExpanded, changes: changedFiles)
        }
        if showsDetails { FileDetails.shared.fill(&rows, root: url) }
        return rows
    }

    func updateTreeFilter() {
        treeFilterTask?.cancel()
        let query = treeFilter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, let index = treeIndex else {
            treeMatches = []
            return
        }
        let paths = index.paths, folder = onlyFolder
        treeFilterTask = Task { @MainActor [weak self] in
            let ranked = await Task.detached(priority: .userInitiated) {
                guard let folder else { return Fuzzy.rank(query: query, in: paths, limit: 200, isCancelled: { Task.isCancelled }) }
                return OneFolder.rank(query: query, under: folder, in: paths, limit: 200, isCancelled: { Task.isCancelled })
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
    /// Returns false when the working tree has no such file, or the tree leaves it out.
    @discardableResult
    func revealInTree(_ path: String, flash: Bool) -> Bool {
        if let folder = onlyFolder, !OneFolder.holds(folder, path) { return false }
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
