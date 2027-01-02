import AppKit
import Observation
import SwiftUI

/// The Git graph: the repository's branches and tags, and the commit graph of whichever is picked. It drops down from a
/// branch, or is docked over the list and the viewer (#165).
///
/// Loaded when it opens. Closed, it keeps no commits, only the branches of the projects it was last open for, to have
/// them at once the next time (#162).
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
    /// The folds came from what was kept for the repository (#131): the branch first seen checked out leaves them be.
    @ObservationIgnored private var keepFolds = false
    /// Other commits were asked for, by a branch or a search: the first of them is picked, unless the one picked is
    /// among them.
    @ObservationIgnored private var askedAnew = false
    /// The commit picked was clicked, or reached with the arrow keys, since the graph opened.
    @ObservationIgnored var pickedByHand = false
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
        let files: [FileChange]
        /// Whether there are files to set apart among others (`FilesApart`).
        let isMixed: Bool
        /// The branches that hold it (#82), local ones first; nil while they are read.
        var branches: [String]?

        init(hash: String, message: String, files: [FileChange]) {
            (self.hash, self.message, self.files, isMixed) = (hash, message, files, ApartMix(files).isMixed)
        }
    }

    var details: Details? { didSet { if details?.hash != oldValue?.hash { pickedRow = nil } } }
    /// The folders folded among a commit's files, and the headers of those set apart.
    var folded = ChangeTree.apartHeaders
    /// The row picked among them where that shows no diff: a folder's, or any row while a file would lead to the Log.
    var pickedRow: String?
    /// The one repository the lists' keys ask for: a commit is told by its hash.
    static let listID = UUID()
    @ObservationIgnored private var detailsTask: Task<Void, Never>?

    /// What was read of a project's branches when its graph was last open: shown at once when it opens again, until they
    /// have been read anew (#162).
    private struct ReadBranches {
        var project: UUID
        var refs: [GitRef]
        var recentCheckouts: [String]
        var checkedOut: Set<String>
        var remoteURLs: [String: String]
        var unpushed: Set<String>
        var onGitHub: Bool
    }

    /// The branches of the projects whose graph was open before, the last one at the end.
    @ObservationIgnored private var kept: [ReadBranches] = []
    /// Of how many projects the branches are kept, those looked at last.
    static let keptBranches = 10
    var keptProjects: [UUID] { kept.map(\.project) }

    @ObservationIgnored private var root: URL?
    @ObservationIgnored private var commits: [Commit] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var refsTask: Task<Void, Never>?
    /// Git's state changed while the commits were being read, maybe from before: they are read once more.
    @ObservationIgnored private var readAgain = false

    /// Called as the graph opens: reloads, since commits and branches may have moved since last time. Docked (#165), it
    /// follows the project on screen and leaves the keyboard where it is.
    func prepare(for project: Project, takesKeyboard: Bool = true) {
        if projectID != project.id {
            let known = branchesKept(for: project)
            projectID = project.id
            root = project.url
            scope = .all
            selectedBranchID = "scope:all"
            pick(nil)
            askedAnew = false
            branchFilter = ""
            collapsedSections = ["tags"]
            expandedPaths = ["remote:origin"]
            revealedHead = nil
            refs = []
            recentCheckouts = known?.recentCheckouts ?? []
            checkedOut = known?.checkedOut ?? []
            remoteURLs = known?.remoteURLs ?? [:]
            rows = []
            commits = []
            unpushed = known?.unpushed ?? []
            onGitHub = known?.onGitHub ?? false
            query = ""
            author = nil
            authors = []
            authorsKey = nil
            identity = nil
            details = nil
            keepFolds = false
            if let folds = (store?.settings ?? Settings.shared).branchFolds[project.key] { restoreFolds(folds) }
            // After the folds, which the current branch opens or leaves as when the branches have just been read.
            if let known { refs = known.refs }
        }
        favoriteOverrides = (store?.settings ?? Settings.shared).branchFavorites[project.key] ?? [:]
        pickedByHand = false
        dropSearch()
        reloadRefs()
        load(reset: true)
        if takesKeyboard { focusGraph() }
    }

    /// Puts by what was read of the branches of the project shown so far, and hands over what was put by of `project`'s.
    private func branchesKept(for project: Project) -> ReadBranches? {
        if let projectID {
            kept.append(ReadBranches(project: projectID, refs: refs, recentCheckouts: recentCheckouts, checkedOut: checkedOut,
                                     remoteURLs: remoteURLs, unpushed: unpushed, onGitHub: onGitHub))
        }
        let known = kept.first { $0.project == project.id }
        kept.removeAll { $0.project == project.id || store?.project($0.project) == nil }
        kept.removeFirst(max(0, kept.count - Self.keptBranches))
        return known
    }

    /// Reads the branches and the graph again, keeping what is picked (after a checkout, a fetch or a push).
    func reload() {
        reloadRefs()
        reloadCommits()
    }

    /// Reads the commits again, as many as there were.
    private func reloadCommits() {
        dropSearch()
        authorsKey = nil
        load(reset: true, atLeast: commits.count)
    }

    /// Git's state may have changed while the graph is docked (#165): reads the branches again, and the commits too once
    /// a branch, a tag or HEAD is at another one. What is picked stays, and so does the place in the list.
    func refreshIfMoved() {
        if isLoading {
            readAgain = true
            return
        }
        reloadRefs { [weak self] moved in
            guard let self, moved || self.headMoved else { return }
            self.reloadCommits()
        }
    }

    /// HEAD is at another commit than the one the rows show it at. A checkout of a commit rather than a branch moves
    /// nothing else.
    private var headMoved: Bool {
        guard let head = projectID.flatMap({ store?.project($0) })?.status.headOID else { return false }
        let shown = rows.first(where: Self.isHead)?.id
        return shown != head && (shown != nil || rows.contains { $0.id == head })
    }

    private static func isHead(_ row: GraphRow) -> Bool {
        row.commit.refs.contains { $0 == "HEAD" || $0.hasPrefix("HEAD -> ") }
    }

    /// Lets go of the commits; the graph is closed. The branches stay for the next time, those still being read too.
    func release() {
        readAgain = false
        task?.cancel()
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
            saveFolds()
        case .group(let key, _, _, _):
            guard branchFilter.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            if expandedPaths.contains(key) { expandedPaths.remove(key) } else { expandedPaths.insert(key) }
            saveFolds()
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

    /// The list's main row moved: to one of several picked together, which stay, or to another alone.
    func pick(main id: String, in rows: [BranchRow]) {
        if selectedBranchIDs.count > 1, selectedBranchIDs.contains(id) {
            selectedBranchID = id
        } else if let row = rows.first(where: { $0.id == id }) {
            pick(row)
        }
    }

    private func setScope(_ scope: Scope, branchID: String) {
        if case .refs(let names) = scope, names.count > 1 {} else { selectedBranchIDs = [branchID] }
        selectedBranchID = branchID
        guard scope != self.scope else { return }
        self.scope = scope
        pick(nil)
        askedAnew = true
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

    /// - Parameter then: called with whether a branch or a tag is another than before.
    private func reloadRefs(then: ((Bool) -> Void)? = nil) {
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
            let moved = loaded != self.refs
            if moved { self.refs = loaded }
            if recentNames != self.recentCheckouts { self.recentCheckouts = recentNames }
            let github = Git.isOnGitHub(urls)
            if github != self.onGitHub { self.onGitHub = github }
            then?(moved)
            let unpushed = await Git.unpushedCommits(in: root, remotes: urls)
            guard !Task.isCancelled else { return }
            if unpushed != self.unpushed { self.unpushed = unpushed }
        }
    }

    /// - Parameter atLeast: how many commits a `reset` reads when that is more than a page: those that were there.
    func load(reset: Bool, atLeast: Int = 0) {
        guard let root else { return }
        if isFiltering {
            search()
            return
        }
        if isLoading, !reset { return }
        task?.cancel()
        isLoading = true
        let skip = reset ? 0 : commits.count
        let limit = max(Self.pageSize, atLeast)
        let scope = self.scope
        task = Task { @MainActor [weak self] in
            var page: [Commit] = []
            var failure: String?
            do {
                switch scope {
                case .all: page = try await Git.log(in: root, skip: skip, limit: limit, query: "", allBranches: true)
                case .head: page = try await Git.log(in: root, skip: skip, limit: limit, query: "", allBranches: false)
                case .refs(let names): page = try await Git.log(in: root, skip: skip, limit: limit, query: "", scope: names)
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
            let before = self.rows
            self.rows = CommitGraph.layout(self.commits)
            self.linked = nil
            self.laneCount = max(1, self.rows.lazy.map(\.width).max() ?? 1)
            let full = page.count >= limit
            self.hasMore = full && self.commits.count < Self.maxCommits
            self.isCapped = full && !self.hasMore
            self.errorText = failure
            self.isLoading = false
            self.settlePick(before)
            self.readOnceMore()
        }
    }

    func lists(_ hash: String) -> Bool { rows.contains { $0.id == hash } }

    /// Whether `hash`, one of the rows `before`, is gone from the commits, as one amended is, rather than further down
    /// than they were read this time: all of them were, or one from below it is still there.
    func isGone(_ hash: String, before: [GraphRow]) -> Bool {
        guard let at = before.firstIndex(where: { $0.id == hash }) else { return false }
        let listed = Set(rows.map(\.id))
        return !listed.contains(hash) && (!hasMore && !isCapped || before[(at + 1)...].contains { listed.contains($0.id) })
    }

    /// Picks these commits, `main` the one shown, or none.
    func pick(_ main: String?, with others: Set<String> = []) {
        selectedCommitIDs = main.map { others.union([$0]) } ?? []
        selectedCommitID = main
    }

    /// Other rows took the place of those `before`: the commit picked stays picked where they list it, and otherwise
    /// makes way for the first of a search, for the tip of the branch, or for HEAD.
    private func settlePick(_ before: [GraphRow]) {
        let asked = askedAnew
        askedAnew = false
        if let selectedCommitID, lists(selectedCommitID) { return }
        // The docked graph picks what the Log shows below it (#179), and leaves that be when it does not list it. Only a
        // commit that is gone makes way for another.
        if !asked, let store, let project = projectID.flatMap({ store.project($0) }), let shown = store.commitInLog(project) {
            if before.isEmpty { return store.markInDockedGraph(shown) }
            guard let selectedCommitID, isGone(selectedCommitID, before: before) else { return pick(nil) }
        }
        pick(isFiltering ? rows.first?.id : initialSelection())
    }

    /// The commits are in. Git's state changed meanwhile: once more, with the branches.
    private func readOnceMore() {
        guard readAgain else { return }
        readAgain = false
        reload()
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
        guard was || isFiltering else { return }
        askedAnew = true
        if isFiltering {
            search()
        } else {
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
            self.readOnceMore()
        }
    }

    private func applySearch(_ all: [Commit]) {
        let needle = query.trimmingCharacters(in: .whitespaces)
        let author = self.author
        let found = CommitGraph.filtered(all, limit: Self.maxCommits) { Self.matches($0, needle: needle, author: author) }
        let before = rows
        // Laid out with the parents joined up, shown with their own.
        rows = CommitGraph.layout(found.commits).map { row in
            GraphRow(commit: searchedByHash[row.id] ?? row.commit, column: row.column, color: row.color, segments: row.segments, width: row.width)
        }
        linked = found.commits
        laneCount = max(1, rows.lazy.map(\.width).max() ?? 1)
        hasMore = false
        isCapped = found.truncated
        searchedPart = all.count >= Self.searchLimit
        settlePick(before)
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
        case .all: Git.allBranchesScope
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
        return (rows.first(where: Self.isHead) ?? rows.first)?.id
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
        } else if selectedCommitIDs.contains(row.id) {
            selectedCommitID = row.id
        } else {
            pick(row.id)
        }
        menu.addItem(ClosureMenuItem(L("Show in Log", "在历史中查看")) { [weak self] in self?.store?.showCommitInLog(row.id) })
        menu.addItem(ClosureMenuItem(L("Compare with Working Tree", "与工作区比较")) { [weak self] in
            self?.store?.compare(with: row.commit.hash, title: row.commit.shortHash, forkPoint: false)
        })
        menu.addItem(ClosureMenuItem(L("Compare with Branch…", "与分支比较…")) { [weak self] in self?.store?.showComparePicker(for: .init(row.commit)) })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("New Branch Here…", "在此新建分支…")) { [weak self] in
            self?.store?.newBranch(from: row.commit.hash, startTitle: row.commit.shortHash)
        })
        menu.addItem(ClosureMenuItem(L("New Tag Here…", "在此新建标签…")) { [weak self] in
            guard let self, let store = self.store, let project = self.projectID.flatMap({ store.project($0) }) else { return }
            store.newTag(at: row.commit, in: project)
        })
        if let store, let project = projectID.flatMap({ store.project($0) }) {
            store.addTagItems(to: menu, commit: row.commit, in: project, remotes: Array(remoteURLs.keys))
        }
        menu.addItem(ClosureMenuItem(L("Checkout Revision…", "检出此版本…")) { [weak self] in
            self?.store?.checkoutRevision(row.commit.hash, title: row.commit.shortHash)
        })
        menu.addItem(.separator())
        if let store, let project = projectID.flatMap({ store.project($0) }) {
            let list = rows.map(\.commit)
            // While searching, the branch's commits are told apart by the ones on screen joined up through those left
            // out; what the menu acts on keeps its own parents.
            let picked = store.menuCommits(row.commit, picked: selectedCommitIDs, in: list)
            store.addHistoryEditItems(to: menu, commit: row.commit, commits: picked, list: linked ?? list, project: project)
            menu.addItem(.separator())
            store.addPatchItems(to: menu, .commits(picked), in: project)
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
        let menu = refMenu(ref)
        if let (first, second) = pickedRefs(with: row), let store, let project = projectID.flatMap({ store.project($0) }) {
            let (a, b) = (first.shortName, second.shortName)
            let items = [ClosureMenuItem(L("Compare \(a) with \(b)", "比较 \(a) 与 \(b)")) { [weak store] in
                             store?.compareRefs(first, second, forkPoint: false, in: project)
                         },
                         ClosureMenuItem(L("Show Changes on \(b) Since Forking from \(a)", "查看 \(b) 自与 \(a) 分叉以来的变更")) { [weak store] in
                             store?.compareRefs(first, second, forkPoint: true, in: project)
                         },
                         .separator()]
            for (index, item) in items.enumerated() { menu.insertItem(item, at: index) }
        }
        return menu
    }

    /// The two branches or tags picked together in the list (⌘-click), the one picked first first, when `row` is one of
    /// them. Nil unless exactly two are.
    private func pickedRefs(with row: BranchRow) -> (GitRef, GitRef)? {
        guard case .refs(let names) = scope, names.count == 2, selectedBranchIDs.contains(row.id) else { return nil }
        // The main row is the one picked last.
        let last = selectedBranchID.flatMap(Self.refName)
        let ordered = names[0] == last ? [names[1], names[0]] : names
        let found = ordered.compactMap { name in refs.first { $0.name == name } }
        return found.count == 2 ? (found[0], found[1]) : nil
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

    /// A double-click on a branch, in the list or on a commit: checks it out, or with Settings › 双击分支 on 查看变更
    /// (#131) lists what the current branch changed since it forked from it. On a tag it asks first, as Checkout Tag…
    /// does; on the current branch, which has nothing to compare, it says so.
    func open(_ label: RefLabel) {
        guard let ref = ref(for: label) else { return }
        open(ref)
    }

    func open(_ ref: GitRef) {
        let choice = (store?.settings ?? Settings.shared).branchDoubleClick
        // Nothing at all, for a hand that lands on a branch twice.
        if choice == .doNothing { return }
        let compare = choice == .compare
        if compare, ref.kind != .tag, !(ref.kind == .local && ref.isHead), let store {
            store.compare(with: ref.name, title: ref.shortName, forkPoint: true, in: projectID.flatMap { store.project($0) })
        } else {
            checkout(ref)
        }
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
        menu.addItem(ClosureMenuItem(L("Compare with Branch…", "与分支比较…")) { [weak self] in self?.store?.showComparePicker(for: .init(ref)) })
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

    /// How the branch list is folded, as kept for the repository (#131).
    var folds: [String] {
        (collapsedSections.map { "s:" + $0 } + expandedPaths.map { "p:" + $0 }).sorted()
    }

    /// Folds the branch list as it was kept, in place of the first look.
    func restoreFolds(_ folds: [String]) {
        collapsedSections = Set(folds.filter { $0.hasPrefix("s:") }.map { String($0.dropFirst(2)) })
        expandedPaths = Set(folds.filter { $0.hasPrefix("p:") }.map { String($0.dropFirst(2)) })
        keepFolds = true
    }

    /// Keeps how the branch list is folded for the repository, for the next time and the next launch (#131).
    private func saveFolds() {
        guard let store, let root else { return }
        let folds = folds
        guard store.settings.branchFolds[root.projectKey] != folds else { return }
        store.settings.branchFolds[root.projectKey] = folds
        store.settings.save()
    }

    /// Only a new checkout opens its ancestors; refreshing respects manual collapses, and the branch first seen checked
    /// out leaves kept folds be (#131).
    private func revealHeadPath() {
        let head = refs.first { $0.kind == .local && $0.isHead }
        // The first branches read with kept folds: whatever is checked out, a branch or none, leaves them be.
        if keepFolds, !refs.isEmpty {
            keepFolds = false
            revealedHead = head?.name
            return
        }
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

    /// Local branches checked out most recently that still exist, capped at `maxRecentBranches`. None while there are no
    /// more local branches than that: right below, the same ones are listed (#202).
    private var recentLocalRefs: [GitRef] {
        guard !recentCheckouts.isEmpty else { return [] }
        let locals = Dictionary(refs.filter { $0.kind == .local }.map { (pathName($0), $0) }, uniquingKeysWith: { first, _ in first })
        guard locals.count > Self.maxRecentBranches else { return [] }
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

    /// ⌥⌘B: opens the current project's Git graph under its branch in the sidebar, or closes it. The docked one (#165) it
    /// brings the keyboard to, unfolded, and pressed again there folds. Where it cannot fold, as in the single row
    /// (#233), the keyboard goes back to the list.
    func toggleGitGraph() {
        if popup == .gitGraph {
            dismissPopup()
            return
        }
        guard let project = currentProject else { return }
        if graphDocked {
            guard keyboardRegion == .graph, !graphFolded else { return focusDockedGraph() }
            if canFoldGraph { setGraphFolded(true) } else { leaveGraph() }
            return
        }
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
        let same = selectedProjectID == project.id
        if !same { select(project) }
        if graphDocked {
            if same { toggleGitGraph() } else { focusDockedGraph() }
            return
        }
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

    // MARK: Docked, in place of the Log's commits (#179)

    /// The docked graph has the commits the Log of `project` would list: not those of a file, of a comparison or of a
    /// push, nor of the folder the project is narrowed to, as the graph is the whole repository's.
    func graphHasLog(_ project: Project) -> Bool {
        project.id == selectedProjectID && graphIsOpen && project.history == nil && project.logRange == nil && project.onlyFolder == nil
    }

    /// The Log leaves the commits to the docked graph, and shows only what is picked in it: its message and files.
    func graphListsLog(_ project: Project) -> Bool { !settings.logListWithGraph && graphHasLog(project) }

    /// The list is a commit's message alone below the docked graph: nothing in it takes the keyboard.
    var listIsMessage: Bool {
        guard settings.logDetails == .message, let project = currentProject else { return false }
        return project.tab == .log && !showsFilesTab(project) && graphListsLog(project)
    }

    /// Lists the commits in the Log below a docked graph too, as for those older than the graph goes; or no more.
    func toggleLogListWithGraph() {
        settings.logListWithGraph.toggle()
        settings.save()
        // The commit on screen stays, wherever it was picked.
        if let project = currentProject { showLogPickInGraph(project) }
        focusList()
    }

    /// The commit the Log shows on its own while the docked graph lists them.
    func commitInLog(_ project: Project) -> String? {
        guard project.tab == .log, !showsFilesTab(project), graphListsLog(project) else { return nil }
        return project.selectedCommit?.hash
    }

    /// The graph's details beside its commits: not over a list that shows the picked commit itself.
    var showsGraphDetails: Bool { settings.gitGraphDetails && !graphDetailsAreBelow }
    var graphDetailsAreBelow: Bool { graphDocked && listVisible }

    /// A commit was picked in the graph. Docked, its message and files show below it, and the first file's diff.
    func graphCommitPicked() {
        gitGraph.pickedByHand = true
        guard let project = currentProject, gitGraph.projectID == project.id, graphIsOpen, gitGraph.selectedCommitID != nil else { return }
        if groupInView != nil { selectedGroup = nil }
        // It listed a file's commits, or a comparison's: back to the branch's.
        if project.history != nil || project.logRange != nil {
            project.history = nil
            project.logRange = nil
            project.historyPaths = [:]
            project.commits = []
            project.loadLog(reset: true)
        }
        project.tab = .log
        // The viewer follows the Log again.
        project.browsedPath = nil
        // Closed with its ×, the diff comes back with a pick of the same commit too.
        let closed = project.selectedCommitFileID == nil
        if !takeGraphPick(project) {
            if closed { commitSelectionChanged(project) } else { syncViewer() }
        }
    }

    /// What is picked in the graph is what the Log shows. Returns whether that was something else until now.
    @discardableResult
    private func takeGraphPick(_ project: Project) -> Bool {
        guard let hash = gitGraph.selectedCommitID else { return false }
        // Picked before a search that leaves them out, the others wait until they are listed again.
        let together = gitGraph.selectedCommitIDs
        let several = together.contains(hash)
        let picks = gitGraph.rows.lazy.map(\.commit).filter { $0.hash == hash || several && together.contains($0.hash) }
        let ids = Set(picks.map(\.hash))
        guard ids.contains(hash), project.selectedCommit?.hash != hash || project.selectedCommitIDs != ids
                || project.commitAskedFor != hash else { return false }
        project.graphPicks = Array(picks)
        project.selectedCommitIDs = ids
        project.selectedCommitID = hash
        commitSelectionChanged(project)
        return true
    }

    /// What the docked graph has picked and what the Log shows, for the one to follow the other.
    struct DockedPick: Equatable {
        var picked: String?
        var together: Set<String>
        var rows: Int
        var shown: String?
    }

    /// Nil while the Log does not go with a docked graph.
    var dockedPick: DockedPick? {
        guard let project = currentProject, gitGraph.projectID == project.id, project.tab == .log, !showsFilesTab(project),
              graphListsLog(project) else { return nil }
        return DockedPick(picked: gitGraph.selectedCommitID, together: gitGraph.selectedCommitIDs, rows: gitGraph.rows.count,
                          shown: project.selectedCommit?.hash)
    }

    /// With the Log on top, the commit it shows is the one picked in the graph, however it came to be picked: a branch
    /// picked goes to its tip, and a commit that is gone makes way for another.
    func followDockedGraph() {
        if dockedPick != nil, let project = currentProject { takeGraphPick(project) }
    }

    /// The Log shows a commit that was picked elsewhere (in the Annotate column, say): the docked graph picks it too, with
    /// those picked together with it. When it does not list them all, it picks nothing, and the Log goes on showing them.
    func markInDockedGraph(_ hash: String) {
        guard let project = currentProject, gitGraph.projectID == project.id, graphIsOpen else { return }
        let together = project.selectedCommitIDs.contains(hash) ? project.selectedCommitIDs : [hash]
        let all = gitGraph.rows.lazy.filter { together.contains($0.id) }.count == together.count
        gitGraph.pick(all ? hash : nil, with: together)
    }

    /// The file of `commit` whose diff the Log has on screen, or had last, for the graph's list of the commit's files.
    func fileOnScreen(of commit: Commit, in project: Project) -> String? {
        project.tab == .log && !showsFilesTab(project) && project.selectedCommitID == commit.hash ? project.selectedCommitFileID : nil
    }

    /// The docked graph picks what the Log of `project` shows, if it lists the commits in its place.
    func showLogPickInGraph(_ project: Project) {
        if let hash = commitInLog(project) { markInDockedGraph(hash) }
    }

    /// Nothing is picked in the docked graph for now: the Log is about to show other commits of `project`.
    func clearDockedPick(_ project: Project) {
        if gitGraph.projectID == project.id, graphIsOpen { gitGraph.pick(nil) }
    }

    /// Shows a commit picked in the graph in the Log, with the same branches listed and the same search, and closes the
    /// graph, but for a docked one. `file`: one of its files picked in the graph's details (#77), whose diff then shows.
    func showCommitInLog(_ hash: String, file: FileChange? = nil) {
        guard let project = currentProject else { return }
        // Docked, the graph goes on listing the commits: the keyboard goes to the files below, or the file picked beside
        // the commits comes on screen.
        if gitGraph.projectID == project.id, graphIsOpen, file != nil || !settings.logListWithGraph {
            if gitGraph.selectedCommitID != hash { markInDockedGraph(hash) }
            if let file {
                project.askForCommitFile(hash, file.path)
                project.selectedCommitFileID = ChangeRow.fileID(file)
            }
            graphCommitPicked()
            if file == nil { focusList() }
            return
        }
        let row = gitGraph.rows.firstIndex { $0.id == hash }
        let index = row ?? 0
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
        project.pickCommit(hash)
        // The history of the folder the project is narrowed to may not have it: it shows all the same.
        project.graphPicks = project.onlyFolder == nil ? [] : row.map { [gitGraph.rows[$0].commit] } ?? []
        // Enough of the history in one go that the commit is in the list, however far down the graph it was.
        project.loadLog(reset: true, atLeast: index + 50) { [weak self, weak project] in
            guard let self, let project else { return }
            if project.commits.contains(where: { $0.hash == hash }) { project.pickCommit(hash) }
            // Kept by the files' loading when the commit has it.
            if let file {
                if let picked = project.selectedCommitID { project.askForCommitFile(picked, file.path) }
                project.selectedCommitFileID = ChangeRow.fileID(file)
            }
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
    private static let enShort = makeRelative(locale: Locale(identifier: "en_US"), style: .numeric, units: .abbreviated)
    private static let zhShort = makeRelative(locale: Locale(identifier: "zh_Hans"), style: .numeric, units: .abbreviated)
    private static let day = makeDay(timeZone: .current)
    private static let enExact = makeExact(chinese: false, timeZone: .current)
    private static let zhExact = makeExact(chinese: true, timeZone: .current)

    static func relative(_ date: Date, now: Date = Date(), chinese: Bool = Localization.isChinese) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "" }
        if abs(now.timeIntervalSince(date)) < 60 {
            return chinese ? "刚刚" : "just now"
        }
        return (chinese ? zhRelative : enRelative).localizedString(for: date, relativeTo: now)
    }

    /// When a commit in the Git graph was made (#181): how long ago within a day, and the day itself for older ones,
    /// which one looks for by date.
    static func commit(_ date: Date, now: Date = Date(), chinese: Bool = Localization.isChinese, timeZone: TimeZone = .current) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "" }
        let age = abs(now.timeIntervalSince(date))
        if age < 60 { return chinese ? "刚刚" : "now" }
        if age < 86_400 { return (chinese ? zhShort : enShort).localizedString(for: date, relativeTo: now) }
        return (timeZone == .current ? day : makeDay(timeZone: timeZone)).string(from: date)
    }

    static func exact(_ date: Date, chinese: Bool = Localization.isChinese, timeZone: TimeZone = .current) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "" }
        if timeZone == .current {
            return (chinese ? zhExact : enExact).string(from: date)
        }
        return makeExact(chinese: chinese, timeZone: timeZone).string(from: date)
    }

    private static func makeRelative(locale: Locale, style: RelativeDateTimeFormatter.DateTimeStyle = .named,
                                     units: RelativeDateTimeFormatter.UnitsStyle = .full) -> RelativeDateTimeFormatter {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.dateTimeStyle = style
        formatter.unitsStyle = units
        return formatter
    }

    /// "2026-12-20", whatever calendar and digits the system uses.
    private static func makeDay(timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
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
