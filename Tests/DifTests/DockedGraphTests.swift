import SwiftUI
import XCTest
@testable import DifKit

/// The Git graph docked over the list and the viewer (#165), and the file tree as a tab of the list (#167). Both are off
/// until chosen.
final class DockedGraphTests: XCTestCase {
    private var folder: URL!
    private var store: AppStore!

    @MainActor override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("diffcode-docked-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = AppStore(single: SingleRepository(folder: folder, roots: [], inRepository: false))
        reset()
    }

    @MainActor override func tearDown() async throws {
        reset()
        store.projects.forEach { $0.stopWatching() }
        store.closeDown()
        store = nil
        try? FileManager.default.removeItem(at: folder)
    }

    @MainActor private func reset() {
        store.settings.treeInList = false
        store.settings.graphFolded = false
        store.settings.logListWithGraph = false
        store.settings.gitGraphBranches = true
        store.settings.layout = .standard
        store.settings.graphHeight = WindowLayout.SizeKey.graphHeight.defaultValue
        store.settings.horizontalSidebarWidth = nil
        store.settings.graphWidth = nil
        store.settings.horizontalListWidth = nil
        store.settings.horizontalTerminalWidth = nil
        store.graphVisible = false
        store.sidebarVisible = true
        store.listVisible = true
        store.viewerVisible = true
        store.settings.save()
    }

    /// A repository with `commits` commits on main and a file not committed yet, its project on the store's list.
    @MainActor private func project(_ name: String, commits: Int = 3) async throws -> Project {
        let root = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for line in [["init", "-q", "-b", "main"], ["config", "user.name", "Test Author"], ["config", "user.email", "test@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Git.run(line, in: root)
        }
        for number in 1...commits { _ = try await Git.run(["commit", "-q", "--allow-empty", "-m", "\(name) \(number)"], in: root) }
        try "draft\n".write(to: root.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let project = Project(url: root)
        store.addInstalled(project)
        return project
    }

    @MainActor private func waitUntil(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out: \(what)", file: file, line: line)
    }

    @MainActor private var subjects: [String] { store.gitGraph.rows.map(\.commit.subject) }

    // MARK: The graph

    @MainActor func testTheGraphIsPinnedFoldedAndFollowsTheProject() async throws {
        let shop = try await project("shop"), blog = try await project("blog", commits: 2)
        store.select(shop)
        try await waitUntil("the first look") { shop.hasLoaded && blog.hasLoaded }
        XCTAssertFalse(store.shownRegions.contains(.graph), "until it is asked for")
        XCTAssertEqual(store.drawnRegions, WindowLayout.Region.usual)

        store.toggleGraph()
        XCTAssertTrue(store.graphDocked && store.graphIsOpen && store.settings.graphVisible)
        try await waitUntil("shop's commits") { subjects == ["shop 3", "shop 2", "shop 1"] }

        store.select(blog)
        XCTAssertEqual(store.gitGraph.projectID, blog.id)
        XCTAssertEqual(subjects, [], "never the other project's")
        try await waitUntil("blog's commits") { subjects == ["blog 2", "blog 1"] }

        // Folded it keeps its row and nothing else, and unfolds as tall as it was.
        store.dragGraph(to: 410, from: 300)
        store.setGraphFolded(true)
        XCTAssertTrue(store.graphDocked && !store.graphIsOpen)
        XCTAssertEqual(subjects, [])
        XCTAssertEqual(store.layoutShape.rect(.graph)?.height, CGFloat(WindowLayout.viewerHeader))
        store.select(shop)
        XCTAssertEqual(subjects, [], "nothing is read for a folded graph")
        store.toggleGitGraph()
        XCTAssertTrue(store.graphIsOpen, "its shortcut opens it, in its place")
        XCTAssertNil(store.popup)
        XCTAssertEqual(store.layoutShape.rect(.graph)?.height, 410)
        try await waitUntil("shop's commits again") { subjects == ["shop 3", "shop 2", "shop 1"] }

        // Dragged to little more than its row it folds too, and keeps the height it had before.
        for height in [300.0, 180, 60] { store.dragGraph(to: height, from: 410) }
        XCTAssertTrue(store.graphFolded)
        XCTAssertEqual(store.settings.graphHeight, 410)
        store.dragGraph(to: 60, from: WindowLayout.viewerHeader)
        XCTAssertEqual(store.settings.graphHeight, 410)
        store.dragGraph(to: 200, from: WindowLayout.viewerHeader)
        XCTAssertFalse(store.graphFolded)
        XCTAssertEqual(store.settings.graphHeight, 200)

        store.toggleGraph()
        XCTAssertFalse(store.graphDocked || store.settings.graphVisible)
        XCTAssertEqual(subjects, [])
        store.toggleGitGraph()
        XCTAssertEqual(store.popup, .gitGraph, "it drops down again")

        // From there the pin docks it, with what it shows.
        try await waitUntil("the dropdown's commits") { subjects.count == 3 }
        store.toggleGraph()
        XCTAssertNil(store.popup)
        XCTAssertTrue(store.graphIsOpen)
        XCTAssertEqual(subjects.count, 3)
    }

    /// Alone or with nothing below it, there is nothing to fold it for.
    @MainActor func testAGraphWithNothingUnderItDoesNotFold() async throws {
        let shop = try await project("shop")
        store.select(shop)
        store.toggleGraph()
        store.setGraphFolded(true)
        XCTAssertTrue(store.graphFolded)
        store.showAlone(.graph)
        XCTAssertEqual(store.shownRegions, [.graph])
        XCTAssertFalse(store.graphFolded || store.canFoldGraph)
        store.showAlone(.graph)
        XCTAssertEqual(store.shownRegions, [.sidebar, .list, .viewer, .graph], "back to what showed before")
        XCTAssertTrue(store.graphFolded)
        // The diff alone leaves out the graph, and brings it back.
        store.toggleMaximizeViewer()
        XCTAssertEqual(store.shownRegions, [.viewer])
        store.toggleMaximizeViewer()
        XCTAssertTrue(store.graphDocked)
    }

    /// A commit made elsewhere, in a terminal say, comes on top; what is picked stays picked.
    @MainActor func testADockedGraphShowsNewCommitsAndKeepsWhatIsPicked() async throws {
        let shop = try await project("shop")
        store.select(shop)
        try await waitUntil("the first look") { shop.hasLoaded }
        store.toggleGraph()
        let graph = store.gitGraph
        try await waitUntil("shop's commits") { subjects.count == 3 && !graph.refs.isEmpty }
        let second = graph.rows[1].id
        graph.selectedCommitID = second

        _ = try await Git.run(["commit", "-q", "--allow-empty", "-m", "shop 4"], in: shop.url)
        try await waitUntil("the new commit") { subjects.first == "shop 4" }
        XCTAssertEqual(subjects.count, 4)
        XCTAssertEqual(graph.selectedCommitID, second)

        // A commit checked out moves no branch.
        _ = try await Git.run(["checkout", "-q", "--detach", second], in: shop.url)
        try await waitUntil("HEAD on the commit") { graph.rows.first { $0.id == second }?.commit.refs.contains("HEAD") == true }

        // The one picked is gone: the one HEAD is at takes its place.
        _ = try await Git.run(["checkout", "-q", "main"], in: shop.url)
        try await waitUntil("main again") { graph.rows.first?.commit.refs.contains { $0.hasPrefix("HEAD -> ") } == true }
        graph.selectedCommitID = graph.rows[0].id
        _ = try await Git.run(["commit", "-q", "--amend", "--allow-empty", "-m", "shop 4, said better"], in: shop.url)
        try await waitUntil("the amended commit") { subjects.first == "shop 4, said better" }
        XCTAssertEqual(subjects.count, 4)
        XCTAssertEqual(graph.selectedCommitID, graph.rows[0].id)
    }

    /// A change that comes while the commits are being read is not lost: they are read once more.
    @MainActor func testAChangeWhileTheGraphIsReadIsNotMissed() async throws {
        let shop = try await project("shop")
        store.select(shop)
        store.toggleGraph()
        let graph = store.gitGraph
        try await waitUntil("shop's commits") { subjects.count == 3 }
        try await waitUntil("a quiet graph") { !graph.isLoading }
        shop.stopWatching()
        graph.reload()
        XCTAssertTrue(graph.isLoading)
        graph.refreshIfMoved()
        _ = try await Git.run(["commit", "-q", "--allow-empty", "-m", "shop 4"], in: shop.url)
        try await waitUntil("the new commit") { subjects.first == "shop 4" }
    }

    // MARK: In place of the Log's commits (#179)

    /// Commits `files`, each with a line of its own for this commit, and returns the commit.
    @MainActor private func commit(_ subject: String, _ files: [String], in root: URL) async throws -> String {
        for file in files { try "\(subject)\n".write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8) }
        _ = try await Git.run(["add"] + files, in: root)
        _ = try await Git.run(["commit", "-q", "-m", subject], in: root)
        return String(decoding: try await Git.run(["rev-parse", "HEAD"], in: root), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "shop" with a commit of cart.txt, one of menu.txt and price.txt, and one of cart.txt again, the graph docked.
    @MainActor private func docked() async throws -> (shop: Project, cart: String, menu: String, empty: String) {
        let shop = try await project("shop", commits: 1)
        let cart = try await commit("Add a cart", ["cart.txt"], in: shop.url)
        let menu = try await commit("Add a menu", ["menu.txt", "price.txt"], in: shop.url)
        let empty = try await commit("Empty the cart", ["cart.txt"], in: shop.url)
        store.select(shop)
        shop.refresh()
        store.toggleGraph()
        try await waitUntil("shop's commits") { subjects.count == 4 && !store.gitGraph.isLoading && shop.status.headOID == empty && shop.changes.count == 1 }
        return (shop, cart, menu, empty)
    }

    /// As `waitUntil`, with the Log following the graph meanwhile, as it does with the graph on screen.
    @MainActor private func look(for what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil(what, { store.followDockedGraph(); return condition() }, file: file, line: line)
    }

    /// The commit and the file whose diff is on screen.
    @MainActor private var onScreen: [String]? {
        guard let request = store.viewer.request, case .commit(let hash, _) = request.source else { return nil }
        return [hash, request.path]
    }

    /// A click on commits in the graph, the last of them with the others kept.
    @MainActor private func pick(_ hashes: String...) {
        store.gitGraph.pick(hashes.last, with: Set(hashes))
        store.graphCommitPicked()
    }

    private enum Keyboard { case commits, files, graph, elsewhere }
    /// Where the keyboard was asked to go last.
    @MainActor private var keyboard: Keyboard {
        switch KeyCatcher.pending.token {
        case store.listFocusToken: .commits
        case store.logFilesFocusToken: .files
        case store.gitGraph.graphFocusToken: .graph
        default: .elsewhere
        }
    }

    @MainActor func testACommitPickedInADockedGraphShowsBelowIt() async throws {
        let (shop, cart, menu, empty) = try await docked()
        XCTAssertEqual(shop.tab, .changes, "nothing was picked yet")
        XCTAssertFalse(store.showsGraphDetails, "the list below has them")

        let before = KeyCatcher.pending.token
        pick(menu)
        XCTAssertEqual(KeyCatcher.pending.token, before, "the arrow keys go on through the commits")
        try await look(for: "the commit's first file") { onScreen == [menu, "menu.txt"] }
        XCTAssertEqual(shop.tab, .log)
        XCTAssertTrue(store.graphListsLog(shop))
        XCTAssertEqual(shop.commitFiles.count, 2)
        // Read once: nothing else is to be shown.
        let read = shop.commitPart
        for _ in 0..<10 {
            store.followDockedGraph()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(shop.commitPart, read)

        // Changes shows the local ones again, and the same commit is a click away.
        store.setTab(.changes)
        try await look(for: "the local change") { onScreen == nil && store.viewer.request?.path == "notes.md" }
        XCTAssertEqual(store.gitGraph.selectedCommitID, menu)
        pick(menu)
        XCTAssertEqual(onScreen, [menu, "menu.txt"])

        // Closed with its ×, the diff comes back with another click too.
        store.closeViewerFile()
        XCTAssertNil(onScreen)
        pick(menu)
        try await look(for: "the closed file") { onScreen == [menu, "menu.txt"] }

        // Enter goes down to its files, and Left or Escape back up.
        store.showCommitInLog(menu)
        XCTAssertEqual(keyboard, .files)
        store.focusCommits()
        XCTAssertEqual(keyboard, .graph)

        // Two of them: what they changed together.
        pick(cart, menu)
        try await look(for: "the files of both") { shop.commitFiles.count == 3 }

        // Without the list, the graph has the details beside its commits, and a file picked there comes on screen.
        store.listVisible = false
        XCTAssertTrue(store.showsGraphDetails)
        pick(empty)
        try await look(for: "its file") { onScreen == [empty, "cart.txt"] }
        pick(menu)
        try await look(for: "its first file") { onScreen == [menu, "menu.txt"] }
        store.showCommitInLog(menu, file: shop.commitFiles.first { $0.path == "price.txt" })
        // (Its × had nothing to close: the file picked is the one that comes.)
        try await look(for: "the file picked") { onScreen == [menu, "price.txt"] }
        XCTAssertFalse(store.listVisible, "the list stays hidden")
    }

    /// What the Log shows and what is picked in the graph are the same commit, whichever moves.
    /// A commit amended while the graph lists the commits: when the Log has read the new one before the graph does, it is picked in
    /// both already, and its diff still has to come on screen.
    @MainActor func testAnAmendedCommitShowsWhenTheLogKnowsOfItFirst() async throws {
        let (shop, _, _, empty) = try await docked()
        let graph = store.gitGraph
        store.setTab(.log)
        try await look(for: "the newest commit") { onScreen == [empty, "cart.txt"] }
        shop.stopWatching()
        _ = try await Git.run(["commit", "-q", "--amend", "-m", "Empty the cart for good"], in: shop.url)
        shop.loadLog(reset: true)
        try await waitUntil("the Log's own pick") { shop.selectedCommitID != empty }
        let amended = try XCTUnwrap(shop.selectedCommitID)
        graph.refreshIfMoved()
        // Both have read it before the window next looks whether one has to follow the other.
        try await waitUntil("the amended commit") { graph.selectedCommitID == amended }
        XCTAssertEqual(shop.selectedCommitID, amended)
        XCTAssertEqual(onScreen, [empty, "cart.txt"])
        try await look(for: "its file") { onScreen == [amended, "cart.txt"] }
        XCTAssertEqual(shop.commitBody.trimmingCharacters(in: .whitespacesAndNewlines), "Empty the cart for good")
    }

    @MainActor func testTheLogAndADockedGraphKeepToTheSameCommit() async throws {
        let (shop, cart, menu, empty) = try await docked()
        let blog = try await project("blog", commits: 2)
        let graph = store.gitGraph

        // Its tab brings up the commit picked in the graph.
        store.setTab(.log)
        XCTAssertEqual(keyboard, .files)
        try await look(for: "the newest commit") { onScreen == [empty, "cart.txt"] }

        // Amended, it makes way for the new one.
        _ = try await Git.run(["commit", "-q", "--amend", "-m", "Empty the cart for good"], in: shop.url)
        try await look(for: "the amended commit") { subjects.first == "Empty the cart for good" }
        let amended = graph.rows[0].id
        try await look(for: "its file") { onScreen == [amended, "cart.txt"] }

        // Another project and back: the commit is still the one on screen.
        pick(cart)
        try await look(for: "an older commit") { onScreen == [cart, "cart.txt"] }
        store.select(blog)
        try await look(for: "blog's commits") { subjects == ["blog 2", "blog 1"] }
        store.select(shop)
        try await look(for: "shop's commits") { subjects.count == 4 && !graph.isLoading }
        XCTAssertEqual(graph.selectedCommitID, cart)
        XCTAssertEqual(shop.selectedCommitID, cart)

        // Folded, the Log lists the commits itself, and what is picked there is picked in the graph once it opens.
        store.setGraphFolded(true)
        XCTAssertFalse(store.graphListsLog(shop))
        XCTAssertEqual(onScreen, [cart, "cart.txt"], "what was being read stays")
        shop.pickCommit(menu)
        shop.loadLog(reset: true)
        try await look(for: "the Log's own commits") { shop.commits.count == 4 }
        store.setGraphFolded(false)
        try await look(for: "the graph's again") { subjects.count == 4 && !graph.isLoading }
        XCTAssertEqual(graph.selectedCommitID, menu)
        XCTAssertEqual(shop.selectedCommitID, menu)

        // One the graph does not list shows all the same, with nothing picked in the graph.
        shop.pickCommit(cart)
        graph.rows.removeAll { $0.id == cart }
        store.markInDockedGraph(cart)
        store.followDockedGraph()
        XCTAssertNil(graph.selectedCommitID)
        XCTAssertEqual(shop.selectedCommitID, cart)
    }

    /// A commit that is not listed any more is gone only when it would be: it may be further down than was read.
    @MainActor func testACommitNotListedMayBeFurtherDown() {
        let graph = store.gitGraph
        func rows(_ hashes: String...) -> [GraphRow] {
            CommitGraph.layout(hashes.map { Commit(hash: $0, parents: [], author: "Test Author", email: "test@example.com", date: Date(), refs: [], subject: $0) })
        }
        let before = rows("a", "b", "c", "d")
        graph.rows = rows("new", "a", "b")
        graph.hasMore = true
        XCTAssertFalse(graph.isGone("c", before: before), "the list ends above it")
        XCTAssertFalse(graph.isGone("a", before: before), "it is there")
        XCTAssertFalse(graph.isGone("old", before: before), "it was not there")
        graph.rows = rows("new", "a", "b", "d")
        XCTAssertTrue(graph.isGone("c", before: before), "one from below it is there")
        graph.rows = rows("new", "a", "b")
        graph.hasMore = false
        XCTAssertTrue(graph.isGone("c", before: before), "that is all of them")
        graph.isCapped = true
        XCTAssertFalse(graph.isGone("c", before: before), "all it reads, not all there are")
        graph.release()
    }

    /// The graph on screen: an arrow key in it shows the next commit below, and what else picks one is followed.
    @MainActor func testAKeyInTheDockedGraphShowsTheNextCommitBelow() async throws {
        let (shop, cart, menu, empty) = try await docked()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let parts = VStack(spacing: 0) {
            DockedGitGraph(project: shop).frame(height: 320)
            ProjectPanel(project: shop)
        }
        window.contentView = NSHostingView(rootView: parts.environment(store))
        defer {
            window.contentView = nil
            window.close()
        }
        func list(_ name: String, in view: NSView? = nil) -> KeyCatcher.CatcherView? {
            guard let view = view ?? window.contentView else { return nil }
            if let found = view as? KeyCatcher.CatcherView, found.identifier?.rawValue == name { return found }
            return view.subviews.lazy.compactMap { list(name, in: $0) }.first
        }
        func press(_ code: UInt16, in name: String) throws {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                         characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)
            try XCTUnwrap(list(name)).keyDown(with: try XCTUnwrap(event))
        }
        try await waitUntil("the graph's list") { list(KeyboardListName.graph) != nil && store.gitGraph.selectedCommitID == empty }
        XCTAssertEqual(shop.tab, .changes)
        try press(125, in: KeyboardListName.graph) // ↓
        try await waitUntil("the commit below") { onScreen == [menu, "menu.txt"] }
        XCTAssertEqual(shop.tab, .log)

        // Picked by its right-click, say: the Log goes with the graph.
        store.gitGraph.pick(cart)
        try await waitUntil("the one picked") { onScreen == [cart, "cart.txt"] }

        // Its files are the list below, and Left leads back up to the commits.
        try await waitUntil("the files' list") { list(KeyboardListName.list) != nil }
        try press(123, in: KeyboardListName.list)
        XCTAssertEqual(keyboard, .graph)

        // The commits listed there too, the Log reads its own, the one picked among them.
        store.toggleLogListWithGraph()
        try await waitUntil("the Log's commits") { shop.commits.count == 4 }
        XCTAssertEqual(shop.selectedCommitID, cart)
        XCTAssertEqual(onScreen, [cart, "cart.txt"])
    }

    /// A commit clicked shows below: its card, about to come up under the pointer, would lie over that.
    @MainActor func testAClickPutsACommitsCardAwayUntilThePointerIsElsewhere() {
        let card = CommitHoverCard.shared
        defer { card.hide() }
        let commits = ["a", "b"].map { Commit(hash: $0, parents: [], author: "Test Author", email: "test@example.com", date: Date(), refs: [], subject: $0) }
        card.hover(commits[0], in: nil, inside: true)
        card.input(.scrollWheel)
        XCTAssertEqual(card.current, "a", "the list scrolled to a stop: the card of the commit under the pointer comes")
        card.input(.leftMouseDown)
        XCTAssertNil(card.current)
        card.hover(commits[0], in: nil, inside: true)
        XCTAssertNil(card.current, "the pointer is still there")
        card.hover(commits[0], in: nil, inside: false)
        card.hover(commits[0], in: nil, inside: true)
        XCTAssertEqual(card.current, "a", "back from elsewhere")
        card.input(.keyDown)
        card.hover(commits[1], in: nil, inside: true)
        XCTAssertEqual(card.current, "b", "another one's comes")
        card.input(.leftMouseDown)
        card.hover(commits[0], in: nil, inside: true)
        XCTAssertEqual(card.current, "a")
    }

    /// Other branches, a search, more commits than are read at once: the Log goes with what was asked for, and otherwise
    /// keeps what it shows.
    @MainActor func testTheLogGoesWithABranchOrASearchInADockedGraph() async throws {
        let (shop, cart, menu, empty) = try await docked()
        let graph = store.gitGraph
        _ = try await Git.run(["branch", "old", cart], in: shop.url)
        graph.reload()
        try await look(for: "the new branch") { graph.refs.contains { $0.shortName == "old" } && !graph.isLoading }
        store.setTab(.log)
        pick(menu)
        try await look(for: "the commit's file") { onScreen == [menu, "menu.txt"] }

        // A branch that does not have it: its newest commit.
        graph.pick(try XCTUnwrap(graph.branchRows.first { $0.id.hasSuffix("refs/heads/old") }))
        try await look(for: "the branch's tip") { onScreen == [cart, "cart.txt"] }
        graph.pick(try XCTUnwrap(graph.branchRows.first { $0.id == "scope:all" }))
        try await look(for: "every branch") { subjects.count == 4 && !graph.isLoading && onScreen == [empty, "cart.txt"] }

        // What a search finds, the first of it unless the commit is one of them.
        graph.search("cart")
        try await look(for: "the two of the cart") { subjects.count == 2 && onScreen == [empty, "cart.txt"] }
        graph.search("add a menu")
        try await look(for: "the one of the menu") { subjects.count == 1 && onScreen == [menu, "menu.txt"] }
        graph.search("")
        try await look(for: "all of them again") { subjects.count == 4 && !graph.isLoading }
        XCTAssertEqual(onScreen, [menu, "menu.txt"], "the one picked is listed there too")

        // Read only as far as above it, the graph lets go of it, and the Log shows it all the same.
        graph.rows.removeAll { $0.id != empty }
        store.markInDockedGraph(menu)
        XCTAssertNil(graph.selectedCommitID)
        store.followDockedGraph()
        XCTAssertEqual(onScreen, [menu, "menu.txt"])
        graph.reload()
        try await look(for: "the commits again") { subjects.count == 4 && !graph.isLoading }
        XCTAssertNil(graph.selectedCommitID, "nor does the list move")
        XCTAssertEqual(onScreen, [menu, "menu.txt"])
        XCTAssertEqual(shop.selectedCommitID, menu)
        XCTAssertTrue(store.graphListsLog(shop))
    }

    /// Pinned from the dropdown, the graph takes over from the Log only with a commit picked in it.
    @MainActor func testPinningTheDropdownKeepsTheCommitTheLogShows() async throws {
        let (shop, cart, menu, empty) = try await docked()
        let graph = store.gitGraph
        store.toggleGraph()
        store.setTab(.log)
        XCTAssertEqual(keyboard, .commits)
        shop.loadLog(reset: true)
        try await look(for: "the Log's commits") { shop.commits.count == 4 }
        shop.pickCommit(cart)
        store.commitSelectionChanged(shop)
        try await look(for: "the commit's file") { onScreen == [cart, "cart.txt"] }

        store.toggleGitGraph()
        try await look(for: "the dropdown") { subjects.count == 4 && !graph.isLoading && graph.selectedCommitID == empty }
        XCTAssertEqual(onScreen, [cart, "cart.txt"], "the dropdown leaves the Log alone")
        store.toggleGraph()
        store.followDockedGraph()
        XCTAssertTrue(store.graphListsLog(shop))
        XCTAssertEqual([graph.selectedCommitID, shop.selectedCommitID], [cart, cart])

        store.toggleGraph()
        store.toggleGitGraph()
        try await look(for: "the dropdown again") { subjects.count == 4 && !graph.isLoading }
        pick(menu)
        XCTAssertEqual(shop.selectedCommitID, cart, "nor does a click in it")
        store.toggleGraph()
        try await look(for: "what was picked in it") { onScreen == [menu, "menu.txt"] }

        // With the message alone below it, there is nothing to go down to.
        let details = store.settings.logDetails
        defer { store.settings.logDetails = details }
        store.settings.logDetails = .message
        XCTAssertTrue(store.listIsMessage)
        store.showCommitInLog(menu)
        XCTAssertEqual(keyboard, .graph)
        let asked = KeyCatcher.pending.token
        store.leaveGraph()
        XCTAssertEqual(KeyCatcher.pending.token, asked, "to the diff, not back to the graph")
    }

    /// The first push of a repository sends every commit there is: the graph lists them, all of them picked.
    @MainActor func testCommitsToPushArePickedInADockedGraph() async throws {
        let (shop, cart, menu, empty) = try await docked()
        let graph = store.gitGraph
        let first = graph.rows[3].id
        store.showPushedCommits([empty, menu, cart, first], include: "HEAD", exclude: nil, includeTitle: "main", excludeTitle: "origin/main", in: shop)
        XCTAssertTrue(store.graphListsLog(shop))
        try await look(for: "all of them") { graph.selectedCommitIDs.count == 4 && shop.commitFiles.count >= 3 }
        store.followDockedGraph()
        XCTAssertEqual([shop.selectedCommitIDs.count, shop.pickedCommits.count], [4, 4])

        // Fewer of them, and the Log lists those alone. Pushed, they are picked among all the others.
        store.showPushedCommits([empty, menu], include: "HEAD", exclude: cart, includeTitle: "main", excludeTitle: "origin/main", in: shop)
        XCTAssertFalse(store.graphListsLog(shop))
        try await look(for: "the two to push") { shop.commits.count == 2 && shop.selectedCommitIDs.count == 2 }
        store.endPushedCommits(in: shop)
        store.followDockedGraph()
        XCTAssertTrue(store.graphListsLog(shop))
        XCTAssertEqual(graph.selectedCommitIDs, [empty, menu])
        XCTAssertEqual(shop.pickedCommits.count, 2)
    }

    /// The commits the graph does not tell apart stay the Log's, and all of them can.
    @MainActor func testAFilesHistoryIsListedBelowADockedGraph() async throws {
        let (shop, cart, menu, empty) = try await docked()
        let graph = store.gitGraph
        store.showHistory(path: "cart.txt", in: shop)
        XCTAssertFalse(store.graphListsLog(shop) || store.graphHasLog(shop))
        XCTAssertEqual(keyboard, .commits)
        try await look(for: "the file's commits") { shop.commits.map(\.hash) == [empty, cart] }
        // Its × leads back to the commit picked in the graph.
        store.endHistory()
        try await look(for: "the graph's commit") { store.graphListsLog(shop) && onScreen == [empty, "cart.txt"] }

        // So does a pick in the graph, while the file's commits are still being read too.
        store.showHistory(path: "cart.txt", in: shop)
        pick(menu)
        try await look(for: "the commit's file") { onScreen == [menu, "menu.txt"] }
        XCTAssertNil(shop.history)
        try await look(for: "the branch's commits") { shop.commits.count == 4 }

        // Asked for, the list is there too, with the commit it showed.
        store.toggleLogListWithGraph()
        XCTAssertTrue(store.graphHasLog(shop) && !store.graphListsLog(shop))
        XCTAssertEqual(keyboard, .commits)
        XCTAssertEqual(shop.selectedCommitID, menu)
        shop.pickCommit(cart)
        store.toggleLogListWithGraph()
        store.followDockedGraph()
        XCTAssertEqual(graph.selectedCommitID, cart, "what the list had picked")
        XCTAssertEqual(shop.selectedCommitID, cart)

        // One of them asked for shows alone, though it was picked together with another before.
        pick(cart, empty)
        XCTAssertEqual(shop.pickedCommits.count, 2)
        store.showHistory(HistoryFilter(path: "cart.txt"), in: shop, select: cart)
        try await look(for: "that commit's file") { shop.commits.count == 2 && onScreen == [cart, "cart.txt"] }
        XCTAssertEqual(shop.pickedCommits, [])
    }

    @MainActor func testTheBranchesHideOrGiveWayInANarrowGraph() {
        XCTAssertNil(GitGraphPanel.branchesWidth(shown: false, chosen: 300, panel: 1200))
        XCTAssertNotNil(GitGraphPanel.branchesWidth(chosen: nil, panel: UI.s(420)))
        XCTAssertNil(GitGraphPanel.branchesWidth(chosen: nil, panel: UI.s(380)))
        XCTAssertEqual(GraphColumns.fitting(UI.s(700)), GraphColumns())
        XCTAssertEqual(GraphColumns.fitting(UI.s(500)), GraphColumns(hash: false))
        XCTAssertEqual(GraphColumns.fitting(UI.s(300)), GraphColumns(author: false, date: false, hash: false))
    }

    /// Notifications of changes can be lost (#202), which is what a project nobody watches comes to: coming back to
    /// DiffCode shows what changed all the same, and so do Refresh and the next look at the project's status.
    @MainActor func testAChangeNobodyToldOfShowsInADockedGraph() async throws {
        let shop = try await project("shop", commits: 2)
        shop.stopWatching()
        _ = try await Git.run(["init", "-q", "--bare", "shop.git"], in: folder)
        for line in [["remote", "add", "origin", "../shop.git"], ["push", "-q", "-u", "origin", "main"], ["commit", "-q", "--allow-empty", "-m", "shop 3"]] {
            _ = try await Git.run(line, in: shop.url)
        }
        store.select(shop)
        store.toggleGraph()
        let graph = store.gitGraph
        var toPush: Int? { graph.refs.first { $0.name == "refs/heads/main" }?.ahead }
        shop.refresh()
        try await waitUntil("one commit to push") { toPush == 1 && shop.status.ahead == 1 && !shop.isBeingRead }

        // Pushed in a terminal: HEAD stays where it is, and only the count goes.
        _ = try await Git.run(["push", "-q"], in: shop.url)
        shop.refresh()
        try await waitUntil("nothing left to push") { toPush == 0 && !shop.isBeingRead }

        // A branch made elsewhere changes nothing in the status.
        func lists(_ name: String) -> Bool { graph.refs.contains { $0.shortName == name } }
        _ = try await Git.run(["branch", "one"], in: shop.url)
        shop.forgetLastLook()
        shop.lookAgain()
        XCTAssertFalse(shop.isRefreshing, "nobody asked for it")
        try await waitUntil("the branch, back in DiffCode") { lists("one") && !shop.isBeingRead }
        // Looked at a moment ago: not again.
        shop.lookAgain()
        XCTAssertFalse(shop.isBeingRead)
        _ = try await Git.run(["branch", "two"], in: shop.url)
        store.refreshCurrent()
        try await waitUntil("the branch, after Refresh") { lists("two") }
    }

    // MARK: The file tree as a tab

    @MainActor func testTheFileTreeMovesBetweenTheSidebarAndTheList() async throws {
        let shop = try await project("shop")
        store.select(shop)
        try await waitUntil("the first look") { shop.hasLoaded }
        XCTAssertTrue(store.treeShows)
        XCTAssertFalse(store.showsFilesTab(shop))

        store.setTreeInList(true)
        XCTAssertTrue(store.showsFilesTab(shop) && store.treeShows, "it shows where it went")
        store.setTab(.changes)
        XCTAssertFalse(store.showsFilesTab(shop) || store.treeShows)
        XCTAssertEqual(shop.tab, .changes)
        // ⌘1 brings it up, also with the list hidden.
        store.listVisible = false
        XCTAssertFalse(store.treeShows)
        store.toggleFileTree()
        XCTAssertTrue(store.listVisible && store.showsFilesTab(shop))
        // Whatever brings the Log or Changes up puts it away, the tab under it too.
        shop.tab = .changes
        XCTAssertFalse(store.showsFilesTab(shop))
        store.focusTree()
        store.showHistory(HistoryFilter(path: "notes.md", lines: nil), in: shop)
        XCTAssertEqual(shop.tab, .log)
        XCTAssertFalse(store.showsFilesTab(shop))
        // Locating a file goes to the tree, wherever that is.
        store.locateInTree()
        XCTAssertTrue(store.showsFilesTab(shop))
        // With the sidebar hidden, too: the tab is no part of it.
        store.sidebarVisible = false
        XCTAssertTrue(store.treeShows)

        store.setTreeInList(false)
        XCTAssertTrue(store.sidebarVisible && store.treeShows)
        XCTAssertFalse(store.showsFilesTab(shop))
    }

    /// The viewer goes from a file picked in the tree to what the tab picked shows, though the tab under it was that one.
    @MainActor func testLeavingTheFilesTabShowsTheListsOwnFileAgain() async throws {
        let shop = try await project("shop")
        try "one\n".write(to: shop.url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await Git.run(["add", "a.txt"], in: shop.url)
        _ = try await Git.run(["commit", "-q", "-m", "Add a", "--", "a.txt"], in: shop.url)
        store.select(shop)
        try await waitUntil("the changes") { shop.changes.map(\.path) == ["notes.md"] }
        store.setTreeInList(true)
        store.browse("a.txt", in: shop, line: nil)
        XCTAssertEqual(store.viewer.request?.path, "a.txt")
        store.setTab(.changes)
        XCTAssertNil(shop.browsedPath)
        try await waitUntil("the changed file") { store.viewer.request?.path == "notes.md" }
    }

    /// Pressed again in the graph, its shortcut folds it. In the horizontal plan, where it cannot fold (#233), it goes
    /// back to the list: otherwise the graph would be found folded in the next layout.
    @MainActor func testTheGraphsShortcutFoldsItOnlyWhereItCanFold() async throws {
        let shop = try await project("shop")
        store.select(shop)
        try await waitUntil("the first look") { shop.hasLoaded }
        // The keyboard is in the graph, in a window never shown.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let graph = KeyCatcher.CatcherView()
        graph.identifier = NSUserInterfaceItemIdentifier(KeyboardListName.graph)
        window.contentView?.addSubview(graph)
        let former = store.window
        store.window = window
        defer { store.window = former }
        store.toggleGraph()
        window.makeFirstResponder(graph)
        XCTAssertEqual(store.keyboardRegion, .graph)

        store.settings.layout = .horizontal
        let asked = KeyCatcher.pending.token
        store.toggleGitGraph()
        XCTAssertFalse(store.settings.graphFolded)
        XCTAssertNotEqual(KeyCatcher.pending.token, asked, "the keyboard goes to the list")
        XCTAssertEqual(keyboard, .commits, "the list, whichever it shows")

        store.settings.layout = .standard
        XCTAssertTrue(store.graphIsOpen)
        XCTAssertEqual(store.keyboardRegion, .graph)
        store.toggleGitGraph()
        XCTAssertTrue(store.graphFolded)
    }

    /// In the horizontal plan (#233) the graph is a column between the sidebar and Changes; it does not fold to a row,
    /// keeps its commits through a frozen fold setting, and stays narrow but usable at its least width.
    @MainActor func testHorizontalPlanKeepsTheGraphInItsColumnWithoutFolding() async throws {
        let shop = try await project("shop")
        defer { store.terminals.isVisible = false }
        store.terminals.isVisible = true
        store.select(shop)
        try await waitUntil("the first look") { shop.hasLoaded }
        store.settings.layout = .horizontal
        store.toggleGraph()
        XCTAssertTrue(store.graphDocked && store.graphIsOpen)
        try await waitUntil("shop's commits") { subjects == ["shop 3", "shop 2", "shop 1"] }
        let shape = store.layoutShape
        XCTAssertFalse(store.canFoldGraph, "a column has no panel under it to fold for")
        XCTAssertEqual(shape.dividers.map(\.key), [.horizontalSidebarWidth, .graphWidth, .horizontalListWidth, .horizontalTerminalWidth])
        XCTAssertEqual(shape.rect(.graph)?.width, 656)
        XCTAssertEqual(shape.rect(.graph)?.height, 3000, "the column is the full height")
        XCTAssertEqual(shape.rect(.graph)?.minX, (shape.rect(.sidebar)?.maxX ?? 0) + 1)
        XCTAssertEqual(shape.rect(.list)?.minX, (shape.rect(.graph)?.maxX ?? 0) + 1)

        // Folding is turned away while it is a column, and the commits stay on screen.
        store.setGraphFolded(true)
        XCTAssertFalse(store.graphFolded)
        XCTAssertTrue(store.settings.graphFolded, "the fold choice is kept for the old plans, not applied here")
        XCTAssertTrue(store.graphIsOpen)
        XCTAssertEqual(subjects, ["shop 3", "shop 2", "shop 1"])
        XCTAssertEqual(store.layoutShape.rect(.graph)?.height, 3000)
        // Back in an old plan the fold setting applies again, and back to horizontal the column is open again.
        store.settings.layout = .standard
        XCTAssertTrue(store.graphFolded)
        XCTAssertEqual(store.layoutShape.rect(.graph)?.height, CGFloat(WindowLayout.viewerHeader))
        store.settings.layout = .horizontal
        XCTAssertFalse(store.graphFolded)
        XCTAssertEqual(store.layoutShape.rect(.graph)?.height, 3000)

        // A custom narrow column stops at its least, and unpinning still works.
        store.settings.graphWidth = 280
        XCTAssertEqual(store.layoutShape.rect(.graph)?.width, 280)
        store.settings.graphWidth = 100
        XCTAssertEqual(store.layoutShape.rect(.graph)?.width, 280)
        store.toggleGraph()
        XCTAssertFalse(store.graphDocked || store.settings.graphVisible)
        XCTAssertEqual(subjects, [])

        // With the viewer hidden the layout button is still in the top right, now the terminal's header.
        store.toggleGraph()
        store.viewerVisible = false
        XCTAssertEqual(store.layoutShape.switchesHost, .terminal)
        XCTAssertTrue(store.hostsSwitches(.terminal))
        XCTAssertEqual(store.settings.layout, .horizontal)
        XCTAssertEqual(store.settings.graphHeight, WindowLayout.SizeKey.graphHeight.defaultValue, "the old height is untouched")
    }
}
