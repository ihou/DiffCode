import AppKit
import Observation
import SwiftUI

/// The Git graph dropdown: the repository's branches and tags, and the commit graph of whichever is picked.
///
/// Loaded when the dropdown opens and dropped when another project's is opened, so nothing is kept
/// around for a dropdown that is closed.
@MainActor
@Observable
final class GitGraphModel {
    enum Scope: Hashable {
        case all
        /// HEAD, for a detached checkout that no branch row stands for.
        case head
        /// Full ref names: one branch or tag picked, or several, ⌘-clicked in the branch list (#73).
        case refs([String])
    }

    struct BranchRow: Identifiable, Equatable {
        enum Kind: Equatable {
            case section(key: String, title: String, count: Int, expanded: Bool)
            case group(key: String, title: String, count: Int, expanded: Bool)
            case scope(Scope, title: String, symbol: String)
            case ref(GitRef)
        }

        var id: String
        var kind: Kind
        var depth: Int = 0
        var fullName: Bool = false

        var isSelectable: Bool {
            if case .section = kind { return false }
            if case .group = kind { return false }
            return true
        }
    }

    static let pageSize = 400
    /// The most commits the dropdown loads. Each row shown stays in memory while it is open (about 25 KB, so
    /// thousands of rows cost tens of megabytes); the Log, with its search, is the place for older history.
    static let maxCommits = 1200
    /// How many recently checked-out local branches the Recent section lists.
    static let maxRecentBranches = 5

    @ObservationIgnored weak var store: AppStore?

    private(set) var projectID: UUID?
    /// The repository the graph shows, to read a commit's whole message from.
    var repositoryURL: URL? { projectID.flatMap { store?.project($0) }?.url }
    var scope: Scope = .all
    var refs: [GitRef] = [] {
        didSet { revealHeadPath() }
    }
    /// Local branch names checked out most recently (newest first), from HEAD's reflog.
    var recentCheckouts: [String] = []
    /// The branches checked out in the repository's work trees ("refs/heads/x"), read with `refs`.
    @ObservationIgnored var checkedOut: Set<String> = []
    /// The repository's remotes and where each is ("origin" → its URL), read with `refs`, for the branches' menus.
    @ObservationIgnored var remoteURLs: [String: String] = [:]
    /// The commits on no remote yet (#82), read with `refs`.
    var unpushed: Set<String> = []
    /// A remote is on github.com, which has the authors' pictures (#82).
    var onGitHub = false
    var avatars: Settings.AuthorAvatars { store?.settings.authorAvatars ?? .off }
    var rows: [GraphRow] = []
    /// Lanes the graph needs: as many as its widest row touches. How many show depends on the room
    /// (`GraphLanes.shownLanes`).
    var laneCount = 1
    var hasMore = false
    /// There is more history than `maxCommits`, and the dropdown stops there.
    var isCapped = false
    var isLoading = false
    var errorText: String?
    var selectedCommitID: String?
    /// Every selected commit (⌘-click), for comparing two. Includes `selectedCommitID`.
    var selectedCommitIDs: Set<String> = []
    var selectedBranchID: String? = "scope:all"
    /// Every branch row ⌘-clicked (#73), whose branches the graph shows together. Includes `selectedBranchID`.
    var selectedBranchIDs: Set<String> = []
    var branchFilter = ""
    var collapsedSections: Set<String> = ["tags"]
    var favoriteOverrides: [String: Bool] = [:]
    var expandedPaths: Set<String> = ["remote:origin"]
    private var revealedHead: String?
    var graphFocusToken = 2_000_000
    var branchFocusToken = 3_000_000

    // Search (#78)
    /// What the search box over the commits holds: words of a message, an author, or the start of a hash.
    private(set) var query = ""
    /// Whose commits alone the graph shows, picked in the author menu (#78).
    private(set) var author: LogAuthor?
    /// Who wrote the commits of the scope, most first, for the author menu.
    var authors: [LogAuthor] = []
    @ObservationIgnored private var authorsKey: Scope?
    /// Whom commits here are made as, read with the authors, for the menu's Me.
    @ObservationIgnored private var identity: LogAuthor?
    /// The search looked through only the scope's newest `searchLimit` commits.
    var searchedPart = false
    /// How many of the scope's newest commits the search looks through, whole messages and all.
    static let searchLimit = 20_000
    /// What the search looks through: the scope's newest commits, read once a filter is on and let go with it.
    @ObservationIgnored private var searched: [Commit]?
    @ObservationIgnored private var searchedByHash: [String: Commit] = [:]
    @ObservationIgnored private var searchedScope: Scope?
    /// The scope whose commits are being read for the search.
    @ObservationIgnored private var searchingScope: Scope?
    /// The commits shown while searching, with their parents joined up through those left out: what the right-click
    /// menu tells the branch's commits by. The rows keep each commit's own parents.
    @ObservationIgnored private var linked: [Commit]?

    var isFiltering: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty || author != nil }

    /// While searching, the commits a row's lines lead to, joined up through those left out; nil otherwise.
    func linkedParents(of hash: String) -> [String]? {
        linked?.first { $0.hash == hash }?.parents
    }

    // Details (#77)
    /// What the pane on the right shows of the selected commit: its whole message and the files it changed.
    struct Details {
        var hash: String
        var message: String
        var files: [FileChange]
        /// The branches that hold it (#82), local ones first; nil while they are read.
        var branches: [String]?
    }

    var details: Details?
    @ObservationIgnored private var detailsTask: Task<Void, Never>?

    @ObservationIgnored private var root: URL?
    @ObservationIgnored private var commits: [Commit] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var refsTask: Task<Void, Never>?

    /// Called as the dropdown opens: reloads, since commits and branches may have moved since last time.
    func prepare(for project: Project) {
        if projectID != project.id {
            projectID = project.id
            root = project.url
            scope = .all
            selectedBranchID = "scope:all"
            selectedCommitID = nil
            branchFilter = ""
            collapsedSections = ["tags"]
            expandedPaths = ["remote:origin"]
            revealedHead = nil
            refs = []
            recentCheckouts = []
            rows = []
            commits = []
            unpushed = []
            onGitHub = false
            query = ""
            author = nil
            authors = []
            authorsKey = nil
            identity = nil
            details = nil
        }
        favoriteOverrides = (store?.settings ?? Settings.shared).branchFavorites[project.key] ?? [:]
        dropSearch()
        reloadRefs()
        load(reset: true)
        focusGraph()
    }

    /// Reads the branches and the graph again, keeping what is picked (after a checkout, a fetch or a push).
    func reload() {
        dropSearch()
        authorsKey = nil
        reloadRefs()
        load(reset: true)
    }

    /// Lets go of everything loaded; the dropdown is closed.
    func release() {
        task?.cancel()
        refsTask?.cancel()
        detailsTask?.cancel()
        commits = []
        rows = []
        details = nil
        dropSearch()
        isLoading = false
    }

    func focusGraph() {
        graphFocusToken += 1
        KeyCatcher.pending = (graphFocusToken, CACurrentMediaTime())
    }

    func focusBranches() {
        branchFocusToken += 1
        KeyCatcher.pending = (branchFocusToken, CACurrentMediaTime())
    }

    func pick(_ row: BranchRow) {
        switch row.kind {
        case .section(let key, _, _, _):
            if collapsedSections.contains(key) { collapsedSections.remove(key) } else { collapsedSections.insert(key) }
        case .group(let key, _, _, _):
            guard branchFilter.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            if expandedPaths.contains(key) { expandedPaths.remove(key) } else { expandedPaths.insert(key) }
        case .scope(let scope, _, _):
            setScope(scope, branchID: row.id)
        case .ref(let ref):
            setScope(.refs([ref.name]), branchID: row.id)
        }
    }

    /// Several branch rows ⌘-clicked (#73): the graph shows their branches together, in the order of the list.
    func pick(rows picked: Set<String>, in rows: [BranchRow]) {
        var seen = Set<String>()
        let names = rows.filter { picked.contains($0.id) }.compactMap { row -> String? in
            if case .ref(let ref) = row.kind, seen.insert(ref.name).inserted { return ref.name }
            return nil
        }
        selectedBranchIDs = picked
        // Down to one again, that one alone.
        if !names.isEmpty { setScope(.refs(names), branchID: selectedBranchID ?? "") }
    }

    private func setScope(_ scope: Scope, branchID: String) {
        if case .refs(let names) = scope, names.count > 1 {} else { selectedBranchIDs = [branchID] }
        selectedBranchID = branchID
        guard scope != self.scope else { return }
        self.scope = scope
        selectedCommitID = nil
        load(reset: true)
    }

    var scopeTitle: String {
        switch scope {
        case .all: return L("All branches", "全部分支")
        case .head: return "HEAD"
        case .refs(let names):
            let short = names.map { name in refs.first { $0.name == name }?.shortName ?? name }
            switch short.count {
            case 0: return "HEAD"
            case 1, 2: return short.joined(separator: ", ")
            default: return "\(short[0]), \(short[1]) +\(short.count - 2)"
            }
        }
    }

    // MARK: Loading

    private func reloadRefs() {
        guard let root else { return }
        refsTask?.cancel()
        refsTask = Task { @MainActor [weak self] in
            async let refs = (try? await Git.refs(in: root)) ?? []
            async let checkedOut = Git.checkedOutBranches(in: root)
            async let remotes = Git.remoteURLs(in: root)
            async let recent = Git.recentBranches(in: root)
            let (loaded, busy, urls, recentNames) = await (refs, checkedOut, remotes, recent)
            guard let self, !Task.isCancelled else { return }
            self.checkedOut = busy
            self.remoteURLs = urls
            if loaded != self.refs { self.refs = loaded }
            if recentNames != self.recentCheckouts { self.recentCheckouts = recentNames }
            let github = Git.isOnGitHub(urls)
            if github != self.onGitHub { self.onGitHub = github }
            let unpushed = await Git.unpushedCommits(in: root, remotes: urls)
            guard !Task.isCancelled else { return }
            if unpushed != self.unpushed { self.unpushed = unpushed }
        }
    }

    func load(reset: Bool) {
        guard let root else { return }
        if isFiltering {
            search()
            return
        }
        if isLoading, !reset { return }
        task?.cancel()
        isLoading = true
        let skip = reset ? 0 : commits.count
        let scope = self.scope
        task = Task { @MainActor [weak self] in
            var page: [Commit] = []
            var failure: String?
            do {
                switch scope {
                case .all: page = try await Git.log(in: root, skip: skip, limit: Self.pageSize, query: "", allBranches: true)
                case .head: page = try await Git.log(in: root, skip: skip, limit: Self.pageSize, query: "", allBranches: false)
                case .refs(let names): page = try await Git.log(in: root, skip: skip, limit: Self.pageSize, query: "", scope: names)
                }
            } catch {
                failure = error.localizedDescription
            }
            guard let self, !Task.isCancelled else { return }
            if reset {
                self.commits = page
            } else {
                let known = Set(self.commits.map(\.hash))
                self.commits += page.filter { !known.contains($0.hash) }
            }
            self.rows = CommitGraph.layout(self.commits)
            self.linked = nil
            self.laneCount = max(1, self.rows.lazy.map(\.width).max() ?? 1)
            let full = page.count >= Self.pageSize
            self.hasMore = full && self.commits.count < Self.maxCommits
            self.isCapped = full && !self.hasMore
            self.errorText = failure
            self.isLoading = false
            if self.selectedCommitID == nil || !self.rows.contains(where: { $0.id == self.selectedCommitID }) {
                self.selectedCommitID = self.initialSelection()
            }
        }
    }

    // MARK: Search (#78)

    /// The search box's text changed.
    func search(_ text: String) {
        let was = isFiltering
        query = text
        filterChanged(was: was)
    }

    /// Someone picked in the author menu, or All Authors (nil).
    func filter(by author: LogAuthor?) {
        let was = isFiltering
        self.author = author
        filterChanged(was: was)
    }

    private func filterChanged(was: Bool) {
        if isFiltering {
            search()
        } else if was {
            // Back to the whole graph, paged as before.
            dropSearch()
            load(reset: true)
        }
    }

    /// Shows what the search finds, reading the scope's commits first when they are not at hand.
    private func search() {
        guard let root else { return }
        if let searched, searchedScope == scope {
            applySearch(searched)
            return
        }
        // Typing on while they are read: the search runs on what the box holds once they are in.
        if searchingScope == scope { return }
        task?.cancel()
        isLoading = true
        let scope = self.scope
        searchingScope = scope
        task = Task { @MainActor [weak self] in
            var all: [Commit] = []
            var failure: String?
            do {
                all = try await Git.graphHistory(in: root, scope: Self.arguments(scope), limit: Self.searchLimit)
            } catch {
                failure = error.localizedDescription
            }
            guard let self, !Task.isCancelled else { return }
            self.searchingScope = nil
            self.errorText = failure
            self.isLoading = false
            guard self.isFiltering else { return }
            self.searched = all
            self.searchedScope = scope
            self.searchedByHash = Dictionary(all.map { ($0.hash, $0) }, uniquingKeysWith: { first, _ in first })
            self.applySearch(all)
        }
    }

    private func applySearch(_ all: [Commit]) {
        let needle = query.trimmingCharacters(in: .whitespaces)
        let author = self.author
        let found = CommitGraph.filtered(all, limit: Self.maxCommits) { Self.matches($0, needle: needle, author: author) }
        // Laid out with the parents joined up, shown with their own.
        rows = CommitGraph.layout(found.commits).map { row in
            GraphRow(commit: searchedByHash[row.id] ?? row.commit, column: row.column, color: row.color, segments: row.segments, width: row.width)
        }
        linked = found.commits
        laneCount = max(1, rows.lazy.map(\.width).max() ?? 1)
        hasMore = false
        isCapped = found.truncated
        searchedPart = all.count >= Self.searchLimit
        if selectedCommitID == nil || !rows.contains(where: { $0.id == selectedCommitID }) {
            selectedCommitID = rows.first?.id
        }
    }

    private func dropSearch() {
        if searchingScope != nil { task?.cancel() }
        searched = nil
        searchedByHash = [:]
        searchedScope = nil
        searchingScope = nil
        linked = nil
        searchedPart = false
    }

    /// Whether the search shows `commit`: one `author` wrote (any, when nil) whose message, author or address holds
    /// `needle`, or whose hash starts with it.
    nonisolated static func matches(_ commit: Commit, needle: String, author: LogAuthor?) -> Bool {
        if let author, !author.wrote(commit) { return false }
        guard !needle.isEmpty else { return true }
        if needle.count >= 4, needle.allSatisfy(\.isHexDigit), commit.hash.hasPrefix(needle.lowercased()) { return true }
        return [commit.subject, commit.body, commit.author, commit.email].contains {
            $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// What `git log` lists for `scope`.
    nonisolated static func arguments(_ scope: Scope) -> [String] {
        switch scope {
        case .all: ["--all"]
        case .head: []
        case .refs(let names): names
        }
    }

    /// Reads who wrote the scope's commits for the author menu, unless that is done.
    func loadAuthors() async {
        guard let root, authorsKey != scope else { return }
        let scope = self.scope
        async let list = Git.logAuthors(in: root, scope: Self.arguments(scope))
        async let me = Git.identity(in: root)
        let (authors, identity) = await (list, me)
        guard scope == self.scope else { return }
        self.authors = authors
        self.identity = identity
        authorsKey = scope
    }

    /// Whom commits here are made as, for the author menu's Me.
    var me: LogAuthor? { identity ?? projectID.flatMap { store?.project($0) }?.me }

    // MARK: Details (#77)

    /// Reads the selected commit's message and files for the pane on the right, unless they are there.
    func loadDetails() {
        guard let root, let id = selectedCommitID, let commit = rows.first(where: { $0.id == id })?.commit else {
            detailsTask?.cancel()
            details = nil
            return
        }
        if details?.hash == id { return }
        detailsTask?.cancel()
        detailsTask = Task { @MainActor [weak self] in
            // Going through the list with the arrows reads only the commit it stops on.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            async let files = Git.commitFiles(commit, in: root)
            async let message = Git.commitBody(commit.hash, in: root)
            // Slower in a long history, so the message and files show first.
            async let branches = Git.branches(containing: commit.hash, in: root)
            let (list, text) = ((try? await files) ?? [], await message)
            guard let self, !Task.isCancelled, self.selectedCommitID == id else { return }
            self.details = Details(hash: id, message: text.isEmpty ? commit.subject : text, files: list)
            let holding = await branches
            guard !Task.isCancelled, self.details?.hash == id else { return }
            self.details?.branches = holding
        }
    }

    /// A local branch with no upstream whose tip no remote has (#82): one with an upstream says ↑ and how many.
    func isNeverPushed(_ row: BranchRow) -> Bool {
        guard case .ref(let ref) = row.kind, ref.kind == .local, ref.upstream == nil else { return false }
        return unpushed.contains(ref.target)
    }

    /// The picked branch's tip, or the commit HEAD is on.
    private func initialSelection() -> String? {
        if case .refs(let names) = scope, let name = names.first, let target = refs.first(where: { $0.name == name })?.target,
           rows.contains(where: { $0.id == target }) {
            return target
        }
        let head = rows.first { row in row.commit.refs.contains { $0 == "HEAD" || $0.hasPrefix("HEAD -> ") } }
        return (head ?? rows.first)?.id
    }

    /// A row's right-click menu. Picks the row, as a right-click does in the IDE.
    func contextMenu(for row: GraphRow) -> NSMenu {
        let menu = NSMenu()
        if selectedCommitIDs.contains(row.id), let pair = store?.pickedPair(selectedCommitIDs, in: rows.map(\.commit)) {
            menu.addItem(ClosureMenuItem(L("Compare \(pair.older.shortHash) with \(pair.newer.shortHash)",
                                           "比较 \(pair.older.shortHash) 与 \(pair.newer.shortHash)")) { [weak self] in
                self?.store?.compareCommits(pair.older, pair.newer)
            })
            menu.addItem(.separator())
        } else {
            selectedCommitID = row.id
        }
        menu.addItem(ClosureMenuItem(L("Show in Log", "在历史中查看")) { [weak self] in self?.store?.showCommitInLog(row.id) })
        menu.addItem(ClosureMenuItem(L("Compare with Working Tree", "与工作区比较")) { [weak self] in
            self?.store?.compare(with: row.commit.hash, title: row.commit.shortHash, forkPoint: false)
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("New Branch Here…", "在此新建分支…")) { [weak self] in
            self?.store?.newBranch(from: row.commit.hash, startTitle: row.commit.shortHash)
        })
        menu.addItem(ClosureMenuItem(L("New Tag Here…", "在此新建标签…")) { [weak self] in
            guard let self, let store = self.store, let project = self.projectID.flatMap({ store.project($0) }) else { return }
            store.newTag(at: row.commit, in: project)
        })
        menu.addItem(ClosureMenuItem(L("Checkout Revision…", "检出此版本…")) { [weak self] in
            self?.store?.checkoutRevision(row.commit.hash, title: row.commit.shortHash)
        })
        menu.addItem(.separator())
        if let store, let project = projectID.flatMap({ store.project($0) }) {
            let list = rows.map(\.commit)
            // While searching, the branch's commits are told apart by the ones on screen joined up through those left
            // out; what the menu acts on keeps its own parents.
            store.addHistoryEditItems(to: menu, commit: row.commit, commits: store.menuCommits(row.commit, picked: selectedCommitIDs, in: list),
                                      list: linked ?? list, project: project)
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(L("Export Archive…", "导出压缩包…")) { [weak store] in
                store?.exportArchive(row.commit.hash, title: row.commit.shortHash, in: project)
            })
            store.addReviewItem(to: menu, hash: row.commit.hash, shortHash: row.commit.shortHash, in: project)
            menu.addItem(.separator())
        }
        menu.addItem(ClosureMenuItem(L("Copy Hash", "复制哈希")) { [weak self] in self?.copy(row.commit.hash) })
        menu.addItem(ClosureMenuItem(L("Copy Message", "复制提交信息")) { [weak self] in self?.copy(row.commit.subject) })
        return menu
    }

    func branchMenu(for row: BranchRow) -> NSMenu? {
        guard case .ref(let ref) = row.kind else { return nil }
        return refMenu(ref)
    }

    /// The right-click menu of labels on a commit (#36): the branch's or tag's own for one, and for the labels a "+N"
    /// stands for, each one's in a submenu. Nil when none of them is a branch or tag the dropdown knows.
    func labelMenu(_ labels: [RefLabel]) -> NSMenu? {
        let found = labels.compactMap(ref(for:))
        if labels.count == 1 { return found.first.map(refMenu) }
        guard !found.isEmpty else { return nil }
        let menu = NSMenu()
        for ref in found {
            let item = NSMenuItem(title: ref.shortName, action: nil, keyEquivalent: "")
            item.submenu = refMenu(ref)
            menu.addItem(item)
        }
        return menu
    }

    /// A double-click on a branch, in the list or on a commit, checks it out; on a tag, it asks first, as Checkout Tag…
    /// does.
    func checkout(_ label: RefLabel) {
        guard let ref = ref(for: label) else { return }
        checkout(ref)
    }

    func checkout(_ ref: GitRef) {
        guard let store else { return }
        store.checkout(ref, in: projectID.flatMap { store.project($0) })
    }

    private func ref(for label: RefLabel) -> GitRef? {
        refs.first { $0.name == label.ref }
    }

    /// A branch's or tag's right-click menu: what changed since it, compared with the working tree.
    func refMenu(_ ref: GitRef) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(isFavorite(ref) ? L("Remove from Favorites", "取消收藏") : L("Add to Favorites", "添加到收藏")) { [weak self] in
            self?.toggleFavorite(ref)
        })
        menu.addItem(.separator())
        if !(ref.kind == .local && ref.isHead) {
            let title = ref.kind == .tag ? L("Checkout Tag…", "检出标签…") : L("Checkout", "检出")
            menu.addItem(ClosureMenuItem(title) { [weak self] in self?.checkout(ref) })
        }
        if let upstream = Self.updatableUpstream(ref, checkedOut: checkedOut) {
            menu.addItem(ClosureMenuItem(L("Update from \(upstream)", "从 \(upstream) 更新")) { [weak self] in
                guard let self, let store = self.store else { return }
                store.updateBranch(ref, in: self.projectID.flatMap { store.project($0) })
            })
        }
        menu.addItem(ClosureMenuItem(L("New Branch from \(ref.shortName)…", "从 \(ref.shortName) 新建分支…")) { [weak self] in
            self?.store?.newBranch(from: ref.name, startTitle: ref.shortName)
        })
        menu.addItem(.separator())
        if ref.kind != .tag {
            menu.addItem(ClosureMenuItem(L("Show Changes Since Forking from \(ref.shortName)", "查看自与 \(ref.shortName) 分叉以来的变更")) { [weak self] in
                self?.store?.compare(with: ref.name, title: ref.shortName, forkPoint: true)
            })
        }
        menu.addItem(ClosureMenuItem(L("Compare with Working Tree", "与工作区比较")) { [weak self] in
            self?.store?.compare(with: ref.name, title: ref.shortName, forkPoint: false)
        })
        menu.addItem(.separator())
        if let store, let project = projectID.flatMap({ store.project($0) }) {
            store.addBranchEditItems(to: menu, ref: ref, project: project, remoteURLs: remoteURLs)
            menu.addItem(ClosureMenuItem(L("Export Archive…", "导出压缩包…")) { [weak store] in
                store?.exportArchive(ref.name, title: ref.shortName, in: project)
            })
        }
        menu.addItem(ClosureMenuItem(L("Copy Name", "复制名称")) { [weak self] in self?.copy(ref.shortName) })
        return menu
    }

    /// The branch the graph's Pull brings up to date (#84): the local branch picked in its list when it is not the one
    /// checked out and can follow its upstream without a checkout; nil pulls the current branch.
    var pullTarget: GitRef? {
        guard selectedBranchIDs.count <= 1, let id = selectedBranchID, let name = Self.refName(for: id) else { return nil }
        guard let ref = refs.first(where: { $0.name == name }), Self.updatableUpstream(ref, checkedOut: checkedOut) != nil else { return nil }
        return ref
    }

    private static func refName(for rowID: String) -> String? {
        if rowID.hasPrefix("ref:") { return String(rowID.dropFirst(4)) }
        if rowID.hasPrefix("recent:ref:") { return String(rowID.dropFirst(11)) }
        return nil
    }

    /// The upstream a local branch can be brought up to without a checkout (`git fetch <remote> x:x`): one it follows
    /// that still exists, while no work tree has the branch checked out. Git refuses those; the one checked out here pulls.
    static func updatableUpstream(_ ref: GitRef, checkedOut: Set<String>) -> String? {
        guard ref.kind == .local, !ref.isHead, !ref.upstreamGone, !checkedOut.contains(ref.name) else { return nil }
        return ref.upstream
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        store?.showToast(L("Copied", "已复制"))
    }

    // MARK: Branch list

    func isFavorite(_ row: BranchRow) -> Bool {
        guard case .ref(let ref) = row.kind else { return false }
        return isFavorite(ref)
    }

    func isFavorite(_ ref: GitRef) -> Bool {
        if let choice = favoriteOverrides[ref.name] { return choice }
        let parts = pathName(ref).split(separator: "/")
        let branch = ref.kind == .remote ? parts.dropFirst().joined(separator: "/") : pathName(ref)
        return ref.kind != .tag && ["main", "master"].contains(branch)
    }

    func toggleFavorite(_ ref: GitRef) {
        favoriteOverrides[ref.name] = !isFavorite(ref)
        if let store, let root {
            store.settings.branchFavorites[root.projectKey] = favoriteOverrides
            store.settings.save()
        }
    }

    /// Git's disambiguated short name can include "heads/" or "tags/" when names collide.
    private func pathName(_ ref: GitRef) -> String {
        let prefix: String
        switch ref.kind {
        case .local: prefix = "refs/heads/"
        case .remote: prefix = "refs/remotes/"
        case .tag: prefix = "refs/tags/"
        }
        return ref.name.hasPrefix(prefix) ? String(ref.name.dropFirst(prefix.count)) : ref.shortName
    }

    /// Only a new checkout opens its ancestors; refreshing respects manual collapses.
    private func revealHeadPath() {
        let head = refs.first { $0.kind == .local && $0.isHead }
        guard head?.name != revealedHead else { return }
        revealedHead = head?.name
        guard let head else { return }
        let parts = pathName(head).split(separator: "/").map(String.init)
        for depth in 1..<parts.count {
            expandedPaths.insert("local:" + parts.prefix(depth).joined(separator: "/"))
        }
    }

    private func pathRows(_ refs: [GitRef], section: String, depth: Int, filtering: Bool) -> [BranchRow] {
        // Sort siblings by status and node kind, then by natural name; never mix directories with ordinary refs.
        var order: [String] = []
        var groups: [String: [GitRef]] = [:]
        for ref in refs {
            let parts = pathName(ref).split(separator: "/").map(String.init)
            let key = parts.prefix(depth + 1).joined(separator: "/")
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(ref)
        }
        func rank(_ path: String) -> Int {
            guard let ref = groups[path]?.first else { return 3 }
            if pathName(ref).split(separator: "/").count > depth + 1 { return 2 }
            if ref.kind == .local && ref.isHead { return 0 }
            return isFavorite(ref) ? 1 : 3
        }
        order.sort {
            let a = rank($0), b = rank($1)
            if a != b { return a < b }
            let comparison = $0.localizedStandardCompare($1)
            return comparison == .orderedSame ? $0 < $1 : comparison == .orderedAscending
        }
        // Remote names sit one level inside the Remote category; path indices stay unchanged.
        let rowDepth = depth + (section == "remote" ? 1 : 0)
        var rows: [BranchRow] = []
        for path in order {
            guard let children = groups[path], let first = children.first else { continue }
            let parts = pathName(first).split(separator: "/")
            if parts.count == depth + 1 {
                rows.append(BranchRow(id: "ref:" + first.name, kind: .ref(first), depth: rowDepth))
            } else {
                let key = section + ":" + path
                let expanded = filtering || expandedPaths.contains(key)
                rows.append(BranchRow(id: "group:" + key, kind: .group(key: key, title: String(parts[depth]), count: children.count, expanded: expanded), depth: rowDepth))
                if expanded { rows += pathRows(children, section: section, depth: depth + 1, filtering: filtering) }
            }
        }
        return rows
    }

    /// Local branches checked out most recently that still exist, capped at `maxRecentBranches`.
    private var recentLocalRefs: [GitRef] {
        guard !recentCheckouts.isEmpty else { return [] }
        let locals = Dictionary(refs.filter { $0.kind == .local }.map { (pathName($0), $0) }, uniquingKeysWith: { first, _ in first })
        var result: [GitRef] = []
        result.reserveCapacity(Self.maxRecentBranches)
        for name in recentCheckouts {
            guard let ref = locals[name] else { continue }
            result.append(ref)
            if result.count == Self.maxRecentBranches { break }
        }
        return result
    }

    var branchRows: [BranchRow] {
        let needle = branchFilter.trimmingCharacters(in: .whitespaces).lowercased()
        let matching = needle.isEmpty ? refs : refs.filter { $0.shortName.lowercased().contains(needle) }
        var rows: [BranchRow] = [
            BranchRow(id: "scope:all", kind: .scope(.all, title: L("All branches", "全部分支"), symbol: "point.3.connected.trianglepath.dotted")),
        ]
        if !refs.isEmpty, !refs.contains(where: { $0.kind == .local && $0.isHead }) {
            rows.append(BranchRow(id: "scope:head", kind: .scope(.head, title: L("HEAD (detached)", "HEAD（游离）"), symbol: "smallcircle.filled.circle")))
        }
        let recent = needle.isEmpty ? recentLocalRefs : recentLocalRefs.filter {
            $0.shortName.lowercased().contains(needle) || pathName($0).lowercased().contains(needle)
        }
        if !recent.isEmpty {
            let expanded = !needle.isEmpty || !collapsedSections.contains("recent")
            rows.append(BranchRow(id: "section:recent", kind: .section(key: "recent", title: L("Recent", "最近分支"), count: recent.count, expanded: expanded)))
            if expanded {
                rows += recent.map { BranchRow(id: "recent:ref:" + $0.name, kind: .ref($0), depth: 0, fullName: true) }
            }
        }
        let sections: [(String, String, GitRef.Kind)] = [
            ("local", L("Local", "本地分支"), .local),
            ("remote", L("Remote", "远程分支"), .remote),
            ("tags", L("Tags", "标签"), .tag),
        ]
        for (key, title, kind) in sections {
            let list = matching.filter { $0.kind == kind }
            guard !list.isEmpty else { continue }

            // While filtering, every section with a match is open.
            let expanded = !needle.isEmpty || !collapsedSections.contains(key)
            rows.append(BranchRow(id: "section:" + key, kind: .section(key: key, title: title, count: list.count, expanded: expanded)))
            if expanded {
                rows += pathRows(list, section: key, depth: 0, filtering: !needle.isEmpty)
            }
        }
        return rows
    }
}

extension AppStore {
    /// The dropdown's Maximize / Restore button: over the whole window or under its branch, kept between launches.
    func toggleGitGraphMaximized() {
        settings.gitGraphMaximized.toggle()
        settings.save()
    }

    /// ⌥⌘B: opens the current project's Git graph under its branch in the sidebar, or closes it.
    func toggleGitGraph() {
        if popup == .gitGraph {
            dismissPopup()
            return
        }
        guard let project = currentProject else { return }
        // With the sidebar hidden the dropdown takes the top left corner.
        let label = sidebarVisible ? branchLabelFrames[project.id] : nil
        openGitGraph(for: project, anchor: label.map { CGPoint(x: $0.minX, y: $0.maxY + 4) })
    }

    /// A click on a project's branch: opens that project's Git graph under it, picking the project, or closes it.
    func toggleGitGraph(for project: Project, anchor: CGPoint) {
        if popup == .gitGraph, gitGraph.projectID == project.id {
            dismissPopup()
            return
        }
        if selectedProjectID != project.id { select(project) }
        openGitGraph(for: project, anchor: anchor)
    }

    /// Closes the Git graph, also one waiting under a question (#84): conflicts are resolved in the window.
    func closeGitGraph() {
        if popup == .gitGraph {
            dismissPopup(restoreFocus: false)
        } else if graphUnderDialog {
            graphUnderDialog = false
            gitGraph.release()
        }
    }

    private func openGitGraph(for project: Project, anchor: CGPoint?) {
        gitGraphAnchor = anchor
        gitGraph.prepare(for: project)
        present(.gitGraph)
    }

    /// Shows a commit picked in the graph in the Log, with the same branches listed and the same search, and closes the
    /// graph. `file`: one of its files picked in the graph's details (#77), whose diff then shows.
    func showCommitInLog(_ hash: String, file: FileChange? = nil) {
        guard let project = currentProject else { return }
        let index = gitGraph.rows.firstIndex { $0.id == hash } ?? 0
        project.logRange = nil
        switch gitGraph.scope {
        case .all:
            project.logAllBranches = true
            project.logRefs = []
        case .head:
            project.logAllBranches = false
            project.logRefs = []
        case .refs(let names):
            project.logAllBranches = false
            project.logRefs = names
        }
        project.logQuery = gitGraph.query.trimmingCharacters(in: .whitespaces)
        project.logAuthor = gitGraph.author
        dismissPopup(restoreFocus: false)
        if !listVisible { withAnimation(.snappy(duration: 0.2)) { listVisible = true } }
        project.browsedPath = nil
        project.tab = .log
        project.selectedCommitID = hash
        // Enough of the history in one go that the commit is in the list, however far down the graph it was.
        project.loadLog(reset: true, atLeast: index + 50) { [weak self, weak project] in
            guard let self, let project else { return }
            if project.commits.contains(where: { $0.hash == hash }) { project.selectedCommitID = hash }
            // Kept by the files' loading when the commit has it.
            if let file { project.selectedCommitFileID = ChangeRow.fileID(file) }
            self.commitSelectionChanged(project)
        }
        focusList()
    }
}

/// Formats branch commit timestamps in English or Simplified Chinese to match the app language.
@MainActor
enum BranchDateFormat {
    private static let enRelative = makeRelative(locale: Locale(identifier: "en_US"))
    private static let zhRelative = makeRelative(locale: Locale(identifier: "zh_Hans"))
    private static let enExact = makeExact(chinese: false, timeZone: .current)
    private static let zhExact = makeExact(chinese: true, timeZone: .current)

    static func relative(_ date: Date, now: Date = Date(), chinese: Bool = Localization.isChinese) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "" }
        if abs(now.timeIntervalSince(date)) < 60 {
            return chinese ? "刚刚" : "just now"
        }
        return (chinese ? zhRelative : enRelative).localizedString(for: date, relativeTo: now)
    }

    static func exact(_ date: Date, chinese: Bool = Localization.isChinese, timeZone: TimeZone = .current) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "" }
        if timeZone == .current {
            return (chinese ? zhExact : enExact).string(from: date)
        }
        return makeExact(chinese: chinese, timeZone: timeZone).string(from: date)
    }

    private static func makeRelative(locale: Locale) -> RelativeDateTimeFormatter {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .full
        return formatter
    }

    private static func makeExact(chinese: Bool, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: chinese ? "zh_Hans" : "en_US")
        formatter.timeZone = timeZone
        formatter.dateFormat = chinese ? "yyyy年M月d日 HH:mm" : "MMM d, yyyy HH:mm"
        return formatter
    }
}
