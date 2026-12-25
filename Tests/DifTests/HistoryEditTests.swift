import XCTest
@testable import DifKit

/// A repository of its own for each test, with a bare one beside it standing in for the server where a test needs it.
class GitFixture: XCTestCase {
    var root: URL!
    var scratch: URL!
    let fm = FileManager.default

    override func setUp() async throws {
        scratch = fm.temporaryDirectory.appendingPathComponent("dif-history-edit-\(UUID().uuidString)")
        root = scratch.appendingPathComponent("work")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try identify(root)
        try write("a.txt", "one\ntwo\nthree\n")
        try write("b.txt", "bee\n")
        try git("add", "-A")
        try git("commit", "-q", "-m", "Initial import")
    }

    override func tearDown() async throws {
        try? fm.removeItem(at: scratch)
    }

    /// The repository's own identity, so the tests do not depend on (or use) the machine's.
    func identify(_ dir: URL) throws {
        try git("config", "user.name", "Dif Tests", in: dir)
        try git("config", "user.email", "tests@example.invalid", in: dir)
        try git("config", "commit.gpgsign", "false", in: dir)
    }

    func write(_ path: String, _ text: String, in dir: URL? = nil) throws {
        try Data(text.utf8).write(to: (dir ?? root).appendingPathComponent(path))
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func git(_ arguments: String..., in dir: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = arguments
        process.currentDirectoryURL = dir ?? root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitToEnd()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }

    func output(_ arguments: String..., in dir: URL? = nil) async throws -> String {
        try await Git.runString(arguments, in: dir ?? root).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func commit(_ path: String, _ text: String, _ message: String) async throws -> String {
        try write(path, text)
        try git("add", path)
        try git("commit", "-q", "-m", message)
        return try await output("rev-parse", "HEAD")
    }

    func changes() async throws -> [String: FileChange] {
        Dictionary(uniqueKeysWithValues: try await Git.status(in: root).changes.map { ($0.path, $0) })
    }

    /// A bare repository with main pushed to it, as origin, followed by main.
    @discardableResult
    func addRemote() throws -> URL {
        let remote = scratch.appendingPathComponent("origin.git")
        try git("init", "-q", "--bare", "-b", "main", remote.path, in: scratch)
        try git("remote", "add", "origin", remote.path)
        try git("push", "-q", "-u", "origin", "main")
        return remote
    }

    /// Another clone of the remote, as a colleague's.
    func colleague(_ remote: URL) throws -> URL {
        let other = scratch.appendingPathComponent("colleague")
        try git("clone", "-q", remote.path, other.path, in: scratch)
        try identify(other)
        return other
    }
}

// MARK: - Amend

final class AmendTests: GitFixture {
    func testAmendTakesInMoreFilesAndANewMessageAndStaysOneCommit() async throws {
        let first = try await commit("a.txt", "one\ntwo\nthree\nfour\n", "Add four")
        try write("b.txt", "bee\nhive\n")
        let now = try await changes()
        let result = try await WorkingTree.commit(message: "Add four and a hive", changes: [try XCTUnwrap(now["b.txt"])], amend: true, in: root)
        XCTAssertEqual(result.amended, first)
        XCTAssertNotEqual(result.hash, first)
        let count = try await output("rev-list", "--count", "HEAD")
        XCTAssertEqual(count, "2")
        let message = try await output("log", "-1", "--format=%B")
        XCTAssertEqual(message, "Add four and a hive")
        let files = try await output("show", "--name-only", "--format=", "HEAD")
        XCTAssertEqual(Set(files.split(separator: "\n").map(String.init)), ["a.txt", "b.txt"])
        let after = try await changes()
        XCTAssertTrue(after.isEmpty, "\(after.keys)")
    }

    func testAmendingOnlyTheMessageLeavesStagedWorkOutOfIt() async throws {
        let first = try await commit("a.txt", "one\ntwo\nthree\nfour\n", "Add fuor")
        try write("b.txt", "bee\nstaged\n")
        try git("add", "b.txt")
        let result = try await WorkingTree.commit(message: "Add four", changes: [], amend: true, in: root)
        XCTAssertEqual(result.amended, first)
        XCTAssertEqual(result.fileCount, 0)
        let message = try await output("log", "-1", "--format=%B")
        XCTAssertEqual(message, "Add four")
        let treeDiff = try await output("diff", "--name-only", first, "HEAD")
        XCTAssertEqual(treeDiff, "", "only the message changed")
        let staged = try await output("diff", "--cached", "--name-only")
        XCTAssertEqual(staged, "b.txt")
    }

    func testUndoingAnAmendBringsBackTheCommitItReplaced() async throws {
        let first = try await commit("a.txt", "one\ntwo\nthree\nfour\n", "Add four")
        try write("b.txt", "bee\nhive\n")
        let now = try await changes()
        let result = try await WorkingTree.commit(message: "Add four and more", changes: Array(now.values), amend: true, in: root)
        try await WorkingTree.undoCommit(result, in: root)
        let head = try await output("rev-parse", "HEAD")
        XCTAssertEqual(head, first)
        let message = try await output("log", "-1", "--format=%B")
        XCTAssertEqual(message, "Add four")
        // What the amend added is back, staged, and on disk as it was.
        let staged = try await output("diff", "--cached", "--name-only")
        XCTAssertEqual(staged, "b.txt")
        XCTAssertEqual(try read("b.txt"), "bee\nhive\n")
    }

    func testAPartialAmendTakesOnlyThePickedLines() async throws {
        let first = try await commit("b.txt", "bee\nb\n", "Bee")
        try write("a.txt", "zero\none\ntwo\nthree\nfour\n")
        let now = try await changes()
        let change = try XCTUnwrap(now["a.txt"])
        // Leave the added "four" out: only "zero" goes in.
        let partial = WorkingTree.PartialFile(change: change, excluded: [ChangeLine(removed: false, line: 4, text: "four")])
        let result = try await WorkingTree.commit(message: "Bee and zero", whole: [], partial: [partial], amend: true, in: root)
        XCTAssertEqual(result.amended, first)
        let committed = try await output("show", "HEAD:a.txt")
        XCTAssertEqual(committed, "zero\none\ntwo\nthree")
        XCTAssertEqual(try read("a.txt"), "zero\none\ntwo\nthree\nfour\n", "the working tree is not touched")
        let count = try await output("rev-list", "--count", "HEAD")
        XCTAssertEqual(count, "2")
        XCTAssertFalse(result.isRoot)
        let files = try await output("show", "--name-only", "--format=", "HEAD")
        XCTAssertEqual(Set(files.split(separator: "\n").map(String.init)), ["a.txt", "b.txt"], "the amended commit keeps its own change")
    }

    func testThereIsNothingToAmendBeforeTheFirstCommit() async throws {
        let fresh = scratch.appendingPathComponent("fresh")
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main", in: fresh)
        try identify(fresh)
        try write("one.txt", "1\n", in: fresh)
        let status = try await Git.status(in: fresh)
        do {
            _ = try await WorkingTree.commit(message: "First", changes: status.changes, amend: true, in: fresh)
            XCTFail("an unborn branch has nothing to amend")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no commit to amend") || error.localizedDescription.contains("没有可以修改"),
                          error.localizedDescription)
        }
    }
}

// MARK: - Stash

final class StashTests: GitFixture {
    func testParsesTheList() {
        let a = String(repeating: "a", count: 40), b = String(repeating: "b", count: 40)
        let c = String(repeating: "c", count: 40), u = String(repeating: "d", count: 40)
        let text = "\(a)\u{1f}\(b) \(c)\u{1f}1700000000\u{1f}stash@{0}\u{1f}On main: try the parser\u{1e}\n"
            + "\(c)\u{1f}\(b) \(c) \(u)\u{1f}1690000000\u{1f}stash@{1}\u{1f}WIP on feature/x: 1234567 Subject: with a colon\u{1e}\n"
            + "\(b)\u{1f}\(c) \(a)\u{1f}1680000000\u{1f}stash@{2}\u{1f}On (no branch): detached\u{1e}"
        let list = Git.parseStashes(Data(text.utf8))
        XCTAssertEqual(list.count, 3)
        XCTAssertEqual(list[0].hash, a)
        XCTAssertEqual(list[0].base, b)
        XCTAssertNil(list[0].untracked)
        XCTAssertEqual(list[0].title, "try the parser")
        XCTAssertEqual(list[0].branch, "main")
        XCTAssertEqual(list[0].name, "stash@{0}")
        XCTAssertEqual(list[1].untracked, u)
        XCTAssertEqual(list[1].title, "1234567 Subject: with a colon")
        XCTAssertEqual(list[1].branch, "feature/x")
        XCTAssertEqual(list[1].index, 1)
        XCTAssertNil(list[2].branch)
        XCTAssertEqual(list[2].date, Date(timeIntervalSince1970: 1680000000))
    }

    func testStashedChangesComeBackAndTheStashStaysUntilPopped() async throws {
        try write("a.txt", "one\n2\nthree\n")
        let entryPushed = try await Git.stashPush(message: "  halfway  ", includeUntracked: false, in: root)
        let entry = try XCTUnwrap(entryPushed)
        XCTAssertEqual(entry.title, "halfway")
        XCTAssertEqual(entry.branch, "main")
        let clean = try await changes()
        XCTAssertTrue(clean.isEmpty)
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")

        let files = try await Git.stashFiles(entry, in: root)
        XCTAssertEqual(files.map(\.path), ["a.txt"])
        XCTAssertEqual(files.first?.kind, .modified)

        try await Git.stashApply(entry, drop: false, in: root)
        XCTAssertEqual(try read("a.txt"), "one\n2\nthree\n")
        let kept = await Git.stashes(in: root)
        XCTAssertEqual(kept.map(\.hash), [entry.hash])

        try git("checkout", "--", "a.txt")
        try await Git.stashApply(entry, drop: true, in: root)
        XCTAssertEqual(try read("a.txt"), "one\n2\nthree\n")
        let gone = await Git.stashes(in: root)
        XCTAssertTrue(gone.isEmpty)
    }

    func testAStashIsFoundByItsCommitAfterTheListMoved() async throws {
        try write("a.txt", "first\n")
        let olderPushed = try await Git.stashPush(message: "older", includeUntracked: false, in: root)
        let older = try XCTUnwrap(olderPushed)
        try write("b.txt", "second\n")
        let newerPushed = try await Git.stashPush(message: "newer", includeUntracked: false, in: root)
        let newer = try XCTUnwrap(newerPushed)
        XCTAssertEqual(older.index, 0, "read when it was the newest")
        // "older" is stash@{1} now; acting on it by its old name would hit "newer".
        try await Git.stashDrop(older, in: root)
        let left = await Git.stashes(in: root)
        XCTAssertEqual(left.map(\.hash), [newer.hash])
        do {
            try await Git.stashApply(older, drop: false, in: root)
            XCTFail("a dropped stash is no longer in the list")
        } catch {}
    }

    func testADroppedStashCanBeListedAgain() async throws {
        try write("a.txt", "dropped\n")
        let entryPushed = try await Git.stashPush(message: "keep me", includeUntracked: false, in: root)
        let entry = try XCTUnwrap(entryPushed)
        try await Git.stashDrop(entry, in: root)
        let empty = await Git.stashes(in: root)
        XCTAssertTrue(empty.isEmpty)
        try await Git.stashRestore(entry, in: root)
        let back = await Git.stashes(in: root)
        XCTAssertEqual(back.map(\.hash), [entry.hash])
        XCTAssertEqual(back.first?.title, "keep me")
        try await Git.stashApply(try XCTUnwrap(back.first), drop: true, in: root)
        XCTAssertEqual(try read("a.txt"), "dropped\n")
    }

    func testNewFilesGoOnlyWhenAsked() async throws {
        try write("new.txt", "fresh\nfile\n")
        let nothing = try await Git.stashPush(message: "", includeUntracked: false, in: root)
        XCTAssertNil(nothing, "new files alone stay unless included")
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("new.txt").path))

        try write("a.txt", "changed\n")
        let entryPushed = try await Git.stashPush(message: "", includeUntracked: true, in: root)
        let entry = try XCTUnwrap(entryPushed)
        XCTAssertNotNil(entry.untracked)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("new.txt").path))
        XCTAssertTrue(entry.message.hasPrefix("WIP on main"), entry.message)
        let files = try await Git.stashFiles(entry, in: root)
        let byPath = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) })
        XCTAssertEqual(byPath["a.txt"]?.kind, .modified)
        XCTAssertEqual(byPath["new.txt"]?.kind, .untracked)
        XCTAssertEqual(byPath["new.txt"]?.additions, 2)

        try await Git.stashApply(entry, drop: true, in: root)
        XCTAssertEqual(try read("new.txt"), "fresh\nfile\n")
    }

    func testAClashKeepsTheStash() async throws {
        try write("a.txt", "stashed\n")
        let entryPushed = try await Git.stashPush(message: "clash", includeUntracked: false, in: root)
        let entry = try XCTUnwrap(entryPushed)
        _ = try await commit("a.txt", "committed\n", "Meanwhile")
        do {
            try await Git.stashApply(entry, drop: true, in: root)
            XCTFail("the stash clashes with the new commit")
        } catch {}
        let now = try await changes()
        XCTAssertEqual(now["a.txt"]?.kind, .conflicted)
        let kept = await Git.stashes(in: root)
        XCTAssertEqual(kept.map(\.hash), [entry.hash], "git keeps a stash it could not apply cleanly")
    }
}

// MARK: - Cherry-pick, revert, reset

final class HistoryEditTests: GitFixture {
    func testCherryPickAppliesACommitOfAnotherBranchAndCanBeUndone() async throws {
        try git("switch", "-q", "-c", "feature")
        let picked = try await commit("b.txt", "bee\nfeature\n", "Feature work")
        try git("switch", "-q", "main")
        // main moves on, so the copy has another parent than the original.
        let before = try await commit("a.txt", "one\ntwo\nthree\nmain\n", "Main work")
        let move = try await Git.cherryPick([picked], in: root)
        XCTAssertEqual(move.branch, "main")
        XCTAssertEqual(move.before, before)
        let subject = try await output("log", "-1", "--format=%s")
        XCTAssertEqual(subject, "Feature work")
        XCTAssertNotEqual(move.after, picked, "a new commit, not the same one")
        let applied = await Git.alreadyApplied([picked], in: root)
        XCTAssertEqual(applied, [picked], "its changes are on main now")

        try await Git.undoHeadMove(move, in: root)
        let head = try await output("rev-parse", "HEAD")
        XCTAssertEqual(head, before)
        XCTAssertEqual(try read("b.txt"), "bee\n")
        let none = await Git.alreadyApplied([picked], in: root)
        XCTAssertTrue(none.isEmpty)
    }

    func testACherryPickThatClashesWaitsForTheUser() async throws {
        try git("switch", "-q", "-c", "feature")
        let picked = try await commit("a.txt", "one\nfeature\nthree\n", "Feature line")
        try git("switch", "-q", "main")
        _ = try await commit("a.txt", "one\nmain\nthree\n", "Main line")
        do {
            try await Git.cherryPick([picked], in: root)
            XCTFail("both changed the same line")
        } catch {}
        let found = await Git.gitDirectory(in: root)
        let directory = try XCTUnwrap(found)
        XCTAssertEqual(Git.operation(in: directory), .cherryPick)
        try await Git.skipOperation(.cherryPick, in: root)
        XCTAssertNil(Git.operation(in: directory))
        XCTAssertEqual(try read("a.txt"), "one\nmain\nthree\n")
    }

    func testRevertAddsACommitThatUndoesOne() async throws {
        let target = try await commit("a.txt", "one\ntwo\nthree\nfour\n", "Add four")
        _ = try await commit("b.txt", "bee\nlater\n", "Later")
        let move = try await Git.revert([target], in: root)
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")
        XCTAssertEqual(try read("b.txt"), "bee\nlater\n")
        let subject = try await output("log", "-1", "--format=%s")
        XCTAssertEqual(subject, "Revert \"Add four\"")
        try await Git.undoHeadMove(move, in: root)
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\nfour\n")
    }

    func testSoftAndMixedResetBringTheChangesBack() async throws {
        let base = try await output("rev-parse", "HEAD")
        _ = try await commit("a.txt", "one\ntwo\nthree\nfour\n", "Add four")
        let soft = try await Git.reset(to: base, mode: .soft, in: root)
        let staged = try await output("diff", "--cached", "--name-only")
        XCTAssertEqual(staged, "a.txt")
        try await Git.undoHeadMove(soft, in: root)
        let clean = try await changes()
        XCTAssertTrue(clean.isEmpty)

        let mixed = try await Git.reset(to: base, mode: .mixed, in: root)
        let unstaged = try await output("diff", "--name-only")
        XCTAssertEqual(unstaged, "a.txt")
        let nothingStaged = try await output("diff", "--cached", "--name-only")
        XCTAssertEqual(nothingStaged, "")
        try await Git.undoHeadMove(mixed, in: root)
        let head = try await output("log", "-1", "--format=%s")
        XCTAssertEqual(head, "Add four")
    }

    func testAHardResetCanBeUndoneWithTheLocalChangesItThrewAway() async throws {
        let base = try await output("rev-parse", "HEAD")
        _ = try await commit("a.txt", "one\ntwo\nthree\nfour\n", "Add four")
        try write("b.txt", "bee\nlocal\n")
        let move = try await Git.reset(to: base, mode: .hard, in: root)
        XCTAssertNotNil(move.snapshot)
        XCTAssertEqual(try read("b.txt"), "bee\n")
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\n")
        // Something new meanwhile, in a file the reset did not touch, stays.
        try write("new.txt", "new\n")
        try await Git.undoHeadMove(move, in: root)
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\nfour\n")
        XCTAssertEqual(try read("b.txt"), "bee\nlocal\n")
        XCTAssertEqual(try read("new.txt"), "new\n")
    }

    func testKeepRefusesToOverwriteLocalChanges() async throws {
        let base = try await output("rev-parse", "HEAD")
        _ = try await commit("a.txt", "one\ntwo\nthree\nfour\n", "Add four")
        try write("a.txt", "local\n")
        do {
            _ = try await Git.reset(to: base, mode: .keep, in: root)
            XCTFail("the commit and the local change are in the same file")
        } catch {}
        XCTAssertEqual(try read("a.txt"), "local\n")
        let subject = try await output("log", "-1", "--format=%s")
        XCTAssertEqual(subject, "Add four")
    }

    func testUndoRefusesOnceHeadMovedOn() async throws {
        let base = try await output("rev-parse", "HEAD")
        _ = try await commit("a.txt", "one\ntwo\nthree\nfour\n", "Add four")
        let move = try await Git.reset(to: base, mode: .mixed, in: root)
        try git("add", "a.txt")
        try git("commit", "-q", "-m", "Again")
        do {
            try await Git.undoHeadMove(move, in: root)
            XCTFail("HEAD moved since the reset")
        } catch {}
        // Nor on another branch that happens to be at the same commit.
        let other = try await Git.reset(to: base, mode: .mixed, in: root)
        try git("stash", "-q")
        try git("switch", "-q", "-c", "elsewhere")
        do {
            try await Git.undoHeadMove(other, in: root)
            XCTFail("another branch is checked out")
        } catch {}
    }

    func testUndoRefusesToDropCommitsThatWerePushedSince() async throws {
        try addRemote()
        let before = try await output("rev-parse", "HEAD")
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("b.txt", "bee\nfeature\n", "Feature")
        try git("switch", "-q", "main")
        let (_, move) = try await Git.merge("refs/heads/feature", autostash: false, in: root)
        XCTAssertEqual(move.before, before)
        try git("push", "-q", "origin", "main")
        do {
            try await Git.undoHeadMove(move, in: root)
            XCTFail("the merged commits are on origin/main now")
        } catch {}
    }

    // MARK: Merge and rebase

    func testMergeFastForwardsMergesOrFindsNothingToDo() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("b.txt", "bee\nfeature\n", "Feature")
        try git("switch", "-q", "main")
        let ff = try await Git.merge("refs/heads/feature", autostash: false, in: root)
        XCTAssertEqual(ff.outcome, .fastForward)
        let again = try await Git.merge("refs/heads/feature", autostash: false, in: root)
        XCTAssertEqual(again.outcome, .upToDate)

        try git("switch", "-q", "feature")
        _ = try await commit("b.txt", "bee\nfeature\nmore\n", "More feature")
        try git("switch", "-q", "main")
        _ = try await commit("a.txt", "one\ntwo\nthree\nmain\n", "Main")
        let merged = try await Git.merge("refs/heads/feature", autostash: false, in: root)
        XCTAssertEqual(merged.outcome, .merged)
        let subject = try await output("log", "-1", "--format=%s")
        XCTAssertEqual(subject, "Merge branch 'feature'")
        let short = await Git.shortestName("refs/heads/feature", in: root)
        XCTAssertEqual(short, "feature")
        try git("tag", "feature", "HEAD~1")
        let shadowed = await Git.shortestName("refs/heads/feature", in: root)
        XCTAssertEqual(shadowed, "refs/heads/feature", "a tag of the same name would win")
        try await Git.undoHeadMove(merged.move, in: root)
        let back = try await output("log", "-1", "--format=%s")
        XCTAssertEqual(back, "Main")
    }

    func testAMergeInTheWayOfLocalChangesIsRefusedThenGoesThroughWithThemPutAside() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("a.txt", "one\ntwo\nthree\nfeature\n", "Feature")
        try git("switch", "-q", "main")
        try write("a.txt", "local\none\ntwo\nthree\n")
        do {
            _ = try await Git.merge("refs/heads/feature", autostash: false, in: root)
            XCTFail("the local change is in a file the merge changes")
        } catch {
            XCTAssertTrue(Git.refusedForLocalChanges(error.localizedDescription), error.localizedDescription)
        }
        let result = try await Git.merge("refs/heads/feature", autostash: true, in: root)
        XCTAssertEqual(result.outcome, .fastForward)
        XCTAssertEqual(try read("a.txt"), "local\none\ntwo\nthree\nfeature\n")
    }

    func testAMergeThatClashesWaits() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("a.txt", "one\nfeature\nthree\n", "Feature")
        try git("switch", "-q", "main")
        _ = try await commit("a.txt", "one\nmain\nthree\n", "Main")
        do {
            _ = try await Git.merge("refs/heads/feature", autostash: false, in: root)
            XCTFail("both changed the same line")
        } catch {
            XCTAssertFalse(Git.refusedForLocalChanges(error.localizedDescription))
        }
        let found = await Git.gitDirectory(in: root)
        let directory = try XCTUnwrap(found)
        XCTAssertEqual(Git.operation(in: directory), .merge)
    }

    // MARK: Git ▸ Merge… (#133)

    /// feature adds c.txt and a line to b.txt; main has a commit of its own, so the branches have forked.
    private func forkedFeature() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("b.txt", "bee\nfeature\n", "Feature line")
        _ = try await commit("c.txt", "sea\n", "Feature file")
        try git("switch", "-q", "main")
        _ = try await commit("a.txt", "one\ntwo\nthree\nmain\n", "Main")
    }

    func testMergeOptionsSayWhatGitIsTold() {
        var options = Git.MergeOptions()
        XCTAssertEqual(options.arguments, [])
        XCTAssertTrue(options.commits)
        options.noFastForward = true
        XCTAssertEqual(options.arguments, ["--no-ff"])
        options.noCommit = true
        XCTAssertEqual(options.arguments, ["--no-commit", "--no-ff"])
        XCTAssertFalse(options.noFastForwardApplies, "without committing it never fast-forwards")
        XCTAssertTrue(options.showsNoFastForward)
        options.noFastForward = false
        XCTAssertEqual(options.arguments, ["--no-commit", "--no-ff"], "no commit alone still keeps git from fast-forwarding")
        XCTAssertTrue(options.showsNoFastForward)
        options.squash = true
        XCTAssertEqual(options.arguments, ["--squash"])
        XCTAssertFalse(options.commits)
        XCTAssertFalse(options.noCommitApplies)
        XCTAssertTrue(options.showsNoCommit, "a squash never commits")
        XCTAssertFalse(options.showsNoFastForward, "git refuses --squash with --no-ff")
    }

    func testMergeWithNoFastForwardMakesAMergeCommit() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("b.txt", "bee\nfeature\n", "Feature")
        try git("switch", "-q", "main")
        let before = try await output("rev-parse", "HEAD")
        let result = try await Git.merge("refs/heads/feature", options: Git.MergeOptions(noFastForward: true), autostash: false, in: root)
        XCTAssertEqual(result.outcome, .merged, "it could have fast-forwarded")
        let subject = try await output("log", "-1", "--format=%s")
        XCTAssertEqual(subject, "Merge branch 'feature'")
        try await Git.undoHeadMove(result.move, in: root)
        let back = try await output("rev-parse", "HEAD")
        XCTAssertEqual(back, before)
    }

    func testASquashStagesTheBranchFillsNoMergeAndCanBeTakenBack() async throws {
        try await forkedFeature()
        try write("a.txt", "one\ntwo\nthree\nmain\nlocal\n")   // a local change the squash does not touch
        let before = try await output("rev-parse", "HEAD")
        let result = try await Git.merge("refs/heads/feature", options: Git.MergeOptions(squash: true), autostash: false, in: root)
        guard case .staged(let staged) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertTrue(staged.squash)
        let head = try await output("rev-parse", "HEAD")
        XCTAssertEqual(head, before, "a squash commits nothing")
        let cached = try await output("diff", "--cached", "--name-only")
        XCTAssertEqual(cached, "b.txt\nc.txt")
        let found = await Git.gitDirectory(in: root)
        let directory = try XCTUnwrap(found)
        XCTAssertNil(Git.operation(in: directory), "no merge is in progress")
        let message = await Git.squashMessage(in: directory)
        XCTAssertTrue(message?.hasPrefix("Squashed commit of the following:") == true, message ?? "")
        XCTAssertTrue(message?.contains("Feature file") == true)

        try await Git.undoStagedMerge(staged, squash: true, in: root)
        let status = try await output("status", "--porcelain")
        XCTAssertEqual(status, "M a.txt")
        XCTAssertEqual(try read("a.txt"), "one\ntwo\nthree\nmain\nlocal\n", "the local change stays")
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("c.txt").path))
        XCTAssertFalse(fm.fileExists(atPath: directory.appendingPathComponent("SQUASH_MSG").path))
    }

    func testASquashWithLocalChangesPutAsideGetsThemBackOnUndo() async throws {
        try await forkedFeature()
        try write("b.txt", "bee\nlocal\n")   // in the way of the squash
        do {
            _ = try await Git.merge("refs/heads/feature", options: Git.MergeOptions(squash: true), autostash: false, in: root)
            XCTFail("the local change is in a file the squash changes")
        } catch {
            XCTAssertTrue(Git.refusedForLocalChanges(error.localizedDescription), error.localizedDescription)
        }
        let result = try await Git.merge("refs/heads/feature", options: Git.MergeOptions(squash: true), autostash: true, in: root)
        guard case .staged(let staged) = result.outcome else { return XCTFail("\(result.outcome)") }
        let holds = await Git.holdsLocalChanges(in: root)
        XCTAssertTrue(holds, "git holds them until the commit")
        try await Git.undoStagedMerge(staged, squash: true, in: root)
        XCTAssertEqual(try read("b.txt"), "bee\nlocal\n", "back where they were, not in the stash list")
        let stashes = try await output("stash", "list")
        XCTAssertEqual(stashes, "")
        let after = await Git.holdsLocalChanges(in: root)
        XCTAssertFalse(after)
    }

    func testASquashOfNothingNewIsUpToDate() async throws {
        try git("branch", "old")
        _ = try await commit("b.txt", "bee\nmain\n", "Main")
        let result = try await Git.merge("refs/heads/old", options: Git.MergeOptions(squash: true), autostash: false, in: root)
        XCTAssertEqual(result.outcome, .upToDate)
    }

    func testAMergeWithoutItsCommitWaitsWithTheMergeInProgressAndUndoAbortsIt() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("b.txt", "bee\nfeature\n", "Feature")
        try git("switch", "-q", "main")
        let before = try await output("rev-parse", "HEAD")
        // Fast-forwardable: without --no-ff git would just move the branch.
        let result = try await Git.merge("refs/heads/feature", options: Git.MergeOptions(noCommit: true), autostash: false, in: root)
        guard case .staged(let staged) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertFalse(staged.squash)
        let head = try await output("rev-parse", "HEAD")
        XCTAssertEqual(head, before)
        let found = await Git.gitDirectory(in: root)
        let directory = try XCTUnwrap(found)
        XCTAssertEqual(Git.operation(in: directory), .merge)
        let prepared = await Git.preparedMessage(in: directory)
        XCTAssertEqual(prepared, "Merge branch 'feature'")

        try await Git.undoStagedMerge(staged, squash: false, in: root)
        XCTAssertNil(Git.operation(in: directory))
        let status = try await output("status", "--porcelain")
        XCTAssertEqual(status, "")
    }

    func testUndoOfAStagedMergeRefusesOnceSomethingElseWasStaged() async throws {
        try await forkedFeature()
        let result = try await Git.merge("refs/heads/feature", options: Git.MergeOptions(squash: true), autostash: false, in: root)
        guard case .staged(let staged) = result.outcome else { return XCTFail("\(result.outcome)") }
        try write("a.txt", "edited\n")
        try git("add", "a.txt")
        do {
            try await Git.undoStagedMerge(staged, squash: true, in: root)
            XCTFail("a.txt was staged since")
        } catch {}
        let cached = try await output("diff", "--cached", "--name-only")
        XCTAssertEqual(cached, "a.txt\nb.txt\nc.txt", "nothing was taken back")
    }

    func testASquashThatClashesLeavesConflictsButNoMerge() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("a.txt", "one\nfeature\nthree\n", "Feature")
        _ = try await commit("c.txt", "sea\n", "Feature file")
        try git("switch", "-q", "main")
        _ = try await commit("a.txt", "one\nmain\nthree\n", "Main")
        do {
            _ = try await Git.merge("refs/heads/feature", options: Git.MergeOptions(squash: true), autostash: false, in: root)
            XCTFail("both changed the same line")
        } catch {}
        let stopped = await Git.squashStopped(in: root)
        XCTAssertTrue(stopped)
        let found = await Git.gitDirectory(in: root)
        let directory = try XCTUnwrap(found)
        XCTAssertNil(Git.operation(in: directory), "a squash leaves no merge to abort")
        try await Git.undoStagedMerge(nil, squash: true, in: root)
        let status = try await output("status", "--porcelain")
        XCTAssertEqual(status, "")
        XCTAssertEqual(try read("a.txt"), "one\nmain\nthree\n")
        let after = await Git.squashStopped(in: root)
        XCTAssertFalse(after)
    }

    func testAPlainMergeThatClashesIsNotTakenForASquash() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("a.txt", "one\nfeature\nthree\n", "Feature")
        try git("switch", "-q", "main")
        _ = try await commit("a.txt", "one\nmain\nthree\n", "Main")
        do {
            _ = try await Git.merge("refs/heads/feature", options: Git.MergeOptions(noFastForward: true), autostash: false, in: root)
            XCTFail("both changed the same line")
        } catch {}
        let found = await Git.gitDirectory(in: root)
        let directory = try XCTUnwrap(found)
        XCTAssertEqual(Git.operation(in: directory), .merge, "the existing conflict flow, with Abort, takes it")
    }

    func testMergeListsBranchesButTheCurrentOneFavouritesFirst() {
        func ref(_ name: String, _ kind: GitRef.Kind, head: Bool = false) -> GitRef {
            let prefix = kind == .local ? "refs/heads/" : (kind == .remote ? "refs/remotes/" : "refs/tags/")
            var r = GitRef(name: prefix + name, shortName: name, kind: kind, target: "", upstream: nil, date: Date())
            r.isHead = head
            return r
        }
        // As git lists them: most recent first.
        let refs = [ref("topic", .local, head: true), ref("origin/topic", .remote), ref("v1.0", .tag), ref("fix", .local),
                    ref("origin/main", .remote), ref("main", .local), ref("old", .local)]
        let names = QuickOpenModel.mergeCandidates(refs, favorites: [:]).map(\.shortName)
        XCTAssertEqual(names, ["main", "origin/main", "fix", "old", "origin/topic"])
        let starred = QuickOpenModel.mergeCandidates(refs, favorites: ["refs/heads/old": true, "refs/remotes/origin/main": false])
        XCTAssertEqual(starred.map(\.shortName), ["main", "old", "fix", "origin/topic", "origin/main"])
    }

    func testRebaseReplaysTheBranchOnTopAndCanBeUndone() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("b.txt", "bee\nfeature\n", "Feature")
        try git("switch", "-q", "main")
        _ = try await commit("a.txt", "one\ntwo\nthree\nmain\n", "Main")
        try git("switch", "-q", "feature")
        let move = try await Git.rebase(onto: "refs/heads/main", autostash: false, in: root)
        XCTAssertEqual(move.branch, "feature")
        let main = try await output("rev-parse", "main")
        let parent = try await output("rev-parse", "HEAD^")
        XCTAssertEqual(parent, main)
        try await Git.undoHeadMove(move, in: root)
        let head = try await output("rev-parse", "HEAD")
        XCTAssertEqual(head, move.before)
    }

    func testARebaseThatClashesWaits() async throws {
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("a.txt", "one\nfeature\nthree\n", "Feature")
        try git("switch", "-q", "main")
        _ = try await commit("a.txt", "one\nmain\nthree\n", "Main")
        try git("switch", "-q", "feature")
        do {
            _ = try await Git.rebase(onto: "refs/heads/main", autostash: false, in: root)
            XCTFail("both changed the same line")
        } catch {}
        let found = await Git.gitDirectory(in: root)
        let directory = try XCTUnwrap(found)
        XCTAssertEqual(Git.operation(in: directory), .rebase)
        try await Git.abortOperation(.rebase, in: root)
        XCTAssertNil(Git.operation(in: directory))
    }

    // MARK: Branches

    func testABranchWithCommitsOfItsOwnIsOnlyDeletedByForceAndComesBack() async throws {
        try addRemote()
        try git("switch", "-q", "-c", "feature")
        _ = try await commit("b.txt", "bee\nfeature\n", "Feature")
        try git("push", "-q", "-u", "origin", "feature")
        _ = try await commit("b.txt", "bee\nfeature\nunpushed\n", "Unpushed")
        let unpushedTip = try await output("rev-parse", "HEAD")
        try git("switch", "-q", "main")
        guard case .unmerged(let own) = try await Git.deleteBranch("feature", force: false, in: root) else { return XCTFail("deleted") }
        XCTAssertEqual(own.map(\.subject), ["Unpushed"], "origin/feature has the first one")
        let forced = try await Git.deleteBranch("feature", force: true, in: root)
        XCTAssertEqual(forced, .done(tip: unpushedTip, changesIn: nil))
        let gone = try await output("branch", "--list", "feature")
        XCTAssertEqual(gone, "")
        try await Git.restoreBranch("feature", at: unpushedTip, upstream: "origin/feature", in: root)
        let back = try await output("rev-parse", "feature")
        XCTAssertEqual(back, unpushedTip)
        let upstream = try await output("rev-parse", "--abbrev-ref", "feature@{upstream}")
        XCTAssertEqual(upstream, "origin/feature")
    }

    /// Two commits on feat/docs, and one of main's own since; main is checked out. Returns where the branch is.
    private func forkDocs(_ start: String) async throws -> String {
        try git("switch", "-q", "-C", "main", start)
        try git("switch", "-q", "-c", "feat/docs")
        _ = try await commit("a.txt", "1\ntwo\n3\n4\n5\n6\n7\n8\n9\n", "One")
        try write("logo.bin", "\0\u{1}one")
        try git("add", "logo.bin")
        let tip = try await commit("a.txt", "1\ntwo\n3\n4\n5\n6\n7\neight\n9\n", "Two")
        try git("switch", "-q", "main")
        _ = try await commit("b.txt", "b\n", "Other")
        return tip
    }

    /// A branch is deleted without a question once nothing is lost by it, however it was merged (#203).
    func testABranchGoesOnceItsChangesAreElsewhere() async throws {
        let start = try await commit("a.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n", "Start")
        try git("branch", "test")
        func delete() async throws -> Git.Deletion { try await Git.deleteBranch("feat/docs", force: false, in: root) }
        // Whether git can say what a merge would come to.
        let canTell = (try? await Git.run(["merge-tree", "--write-tree", "HEAD", "HEAD"], in: root)) != nil

        // Merged into main, with another branch checked out: the same commits are there.
        var tip = try await forkDocs(start)
        try git("merge", "-q", "--no-ff", "--no-edit", "feat/docs")
        try git("switch", "-q", "test")
        var result = try await delete()
        XCTAssertEqual(result, .done(tip: tip, changesIn: nil))
        guard canTell else { return }

        // As one commit, and main has gone on since, on the same line too.
        tip = try await forkDocs(start)
        try git("merge", "-q", "--squash", "feat/docs")
        try git("commit", "-q", "-m", "Docs")
        _ = try await commit("a.txt", "1\n2 again\n3\n4\n5\n6\n7\neight\n9\n", "Later")
        try git("switch", "-q", "test")
        result = try await delete()
        XCTAssertEqual(result, .done(tip: tip, changesIn: "main"))

        // One after the other onto main.
        tip = try await forkDocs(start)
        try git("cherry-pick", "feat/docs~1", "feat/docs")
        result = try await delete()
        XCTAssertEqual(result, .done(tip: tip, changesIn: "main"))

        // A server that merged it that way, and the branch checked out here has nothing of it.
        tip = try await forkDocs(start)
        try addRemote()
        try git("merge", "-q", "--squash", "feat/docs")
        try git("commit", "-q", "-m", "Docs")
        try git("push", "-q", "origin", "main")
        try git("reset", "-q", "--hard", "HEAD~1")
        result = try await delete()
        XCTAssertEqual(result, .done(tip: tip, changesIn: "origin/main"))
        try git("remote", "remove", "origin")

        // One that took its changes back: they are nowhere else, so it stays.
        tip = try await forkDocs(start)
        try git("switch", "-q", "feat/docs")
        try git("revert", "--no-edit", "HEAD", "HEAD~1")
        try git("switch", "-q", "main")
        guard case .unmerged(let taken) = try await delete() else { return XCTFail("deleted, though it is all taken back") }
        XCTAssertEqual(taken.count, 4)
        try git("branch", "-D", "feat/docs")

        // Only a part of it, or the same file changed another way: it stays too.
        for wholeCommit in [true, false] {
            tip = try await forkDocs(start)
            if wholeCommit {
                try git("cherry-pick", "feat/docs~1")
            } else {
                try git("checkout", "-q", "feat/docs", "--", "a.txt")
                _ = try await commit("logo.bin", "\0\u{1}another", "Part")
            }
            guard case .unmerged(let own) = try await delete() else { return XCTFail("deleted, \(wholeCommit)") }
            XCTAssertEqual(own.map(\.subject), ["Two", "One"])
            let there = try await output("rev-parse", "feat/docs")
            XCTAssertEqual(there, tip)
            try git("branch", "-D", "feat/docs")
        }
    }

    func testRenamingABranchKeepsWhatItFollows() async throws {
        try addRemote()
        try git("switch", "-q", "-c", "feature")
        try git("push", "-q", "-u", "origin", "feature")
        try await Git.renameBranch("feature", to: "feature-2", in: root)
        let current = await Git.currentBranch(in: root)
        XCTAssertEqual(current, "feature-2")
        let upstream = try await output("rev-parse", "--abbrev-ref", "feature-2@{upstream}")
        XCTAssertEqual(upstream, "origin/feature")
    }

    func testARemoteBranchNameSplitsAtTheLongestRemote() {
        XCTAssertTrue(Git.splitRemoteBranch("origin/feature/x", remotes: ["origin"]).map { $0 == ("origin", "feature/x") } ?? false)
        XCTAssertTrue(Git.splitRemoteBranch("up/stream/main", remotes: ["up", "up/stream"]).map { $0 == ("up/stream", "main") } ?? false)
        XCTAssertNil(Git.splitRemoteBranch("fork/main", remotes: ["origin"]))
        XCTAssertNil(Git.splitRemoteBranch("origin/", remotes: ["origin"]))
    }

    func testARemoteBranchCanBeDeletedAndPushedBack() async throws {
        let remote = try addRemote()
        try git("switch", "-q", "-c", "feature")
        let tip = try await commit("b.txt", "bee\nfeature\n", "Feature")
        try git("push", "-q", "-u", "origin", "feature")
        try await Git.deleteRemoteBranch("feature", remote: "origin", in: root)
        let after = try await output("branch", "--list", "feature", in: remote)
        XCTAssertEqual(after, "")
        try await Git.restoreRemoteBranch("feature", remote: "origin", at: tip, in: root)
        let back = try await output("rev-parse", "feature", in: remote)
        XCTAssertEqual(back, tip)
    }

    // MARK: Force push

    func testForcePushReplacesTheRemoteOnlyWhereItWasExpected() async throws {
        let remote = try addRemote()
        try git("switch", "-q", "-c", "feature")
        let old = try await commit("b.txt", "bee\nfeature\n", "Feature")
        try git("push", "-q", "-u", "origin", "feature")
        // Amend the pushed commit: the branch and its upstream now each have one the other has not.
        try git("commit", "-q", "--amend", "-m", "Feature, reworded")
        let incoming = await Git.incomingCommits(in: root)
        XCTAssertEqual(incoming.map(\.hash), [old])
        let target = await Git.upstreamTarget(of: "feature", in: root)
        XCTAssertEqual(target?.remote, "origin")
        XCTAssertEqual(target?.branch, "feature")

        // A colleague pushes meanwhile; what this clone last saw of origin/feature is out of date.
        let other = try colleague(remote)
        try git("switch", "-q", "feature", in: other)
        try write("c.txt", "theirs\n", in: other)
        try git("add", "c.txt", in: other)
        try git("commit", "-q", "-m", "Colleague", in: other)
        try git("push", "-q", "origin", "feature", in: other)
        do {
            try await Git.forcePush(branch: "feature", expected: old, in: root)
            XCTFail("the remote moved since it was expected at \(old)")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("stale info"), error.localizedDescription)
        }
        let theirs = try await output("log", "-1", "--format=%s", "feature", in: remote)
        XCTAssertEqual(theirs, "Colleague", "nothing was overwritten")

        // Once fetched (and looked at), what is there now is what the force push expects, and it goes through.
        try git("fetch", "-q", "origin")
        let current = try await output("rev-parse", "origin/feature")
        try await Git.forcePush(branch: "feature", expected: current, in: root)
        let replaced = try await output("rev-parse", "feature", in: remote)
        let local = try await output("rev-parse", "feature")
        XCTAssertEqual(replaced, local)
    }

    func testMainIsNeverForcePushed() async throws {
        try addRemote()
        let pushed = try await output("rev-parse", "HEAD")
        try git("commit", "-q", "--amend", "-m", "Rewritten")
        do {
            try await Git.forcePush(branch: "main", expected: pushed, in: root)
            XCTFail("main is protected")
        } catch {}
    }

    func testCountsAndListsOfCommits() async throws {
        let base = try await output("rev-parse", "HEAD")
        _ = try await commit("a.txt", "1\n", "One")
        _ = try await commit("a.txt", "2\n", "Two")
        let count = await Git.count("\(base)..HEAD", in: root)
        XCTAssertEqual(count, 2)
        let listed = await Git.commits("\(base)..HEAD", in: root)
        XCTAssertEqual(listed.map(\.subject), ["Two", "One"])
        let none = await Git.count("no-such-ref..HEAD", in: root)
        XCTAssertEqual(none, 0)
    }
}

final class MenuCommitsTests: XCTestCase {
    private func commit(_ hash: String, _ parents: [String]) -> Commit {
        Commit(hash: hash, parents: parents, author: "", email: "", date: Date(), refs: [], subject: hash)
    }

    @MainActor
    func testTheCommitsHeadHasAreFoundThroughTheirParents() {
        // d is HEAD, a merge of c (on the branch) and x (merged in); y is on another branch.
        let list = [commit("y", ["b"]), commit("d", ["c", "x"]), commit("x", ["a"]), commit("c", ["b"]), commit("b", ["a"]), commit("a", [])]
        XCTAssertEqual(AppStore.commitsInHead(list, head: "d"), ["d", "c", "x", "b", "a"])
        XCTAssertEqual(AppStore.commitsInHead(list, head: "y"), ["y", "b", "a"])
        XCTAssertNil(AppStore.commitsInHead(list, head: "elsewhere"), "HEAD not in the list: nothing can be told")
        XCTAssertNil(AppStore.commitsInHead(list, head: nil))
    }
}

final class AcknowledgementsTests: XCTestCase {
    func testEachEditionCreditsWhatItHasInside() {
        let saved = AppEnvironment.edition
        defer { AppEnvironment.edition = saved }
        AppEnvironment.edition = .direct
        XCTAssertEqual(Acknowledgements.included.map(\.name), ["SwiftTerm", "Sparkle"])
        AppEnvironment.edition = .appStore
        XCTAssertEqual(Acknowledgements.included.map(\.name), ["SwiftTerm"])
    }

    /// `DIF_BUILT_APP=/path/DiffCode.app swift test --filter Acknowledgements` checks a bundle the build script made.
    @MainActor
    func testABuiltAppCarriesTheLicensesItCredits() throws {
        guard let path = ProcessInfo.processInfo.environment["DIF_BUILT_APP"] else { throw XCTSkip("no built app given") }
        let bundle = try XCTUnwrap(Bundle(url: URL(fileURLWithPath: path)))
        for component in Acknowledgements.components {
            let text = try XCTUnwrap(Acknowledgements.licenseText(component, in: bundle), component.name)
            XCTAssertTrue(text.contains("Permission is hereby granted"), component.name)
        }
        let credits = Acknowledgements.credits(in: bundle).string
        XCTAssertTrue(credits.contains("SwiftTerm") && credits.contains("Miguel de Icaza"), credits.prefix(200).description)
        XCTAssertTrue(credits.contains("Sparkle") && credits.contains("Andy Matuschak"))
    }

    func testTheLicensesAreInThePackages() throws {
        // The build copies these into the app; they must exist where Scripts/build-app.sh looks.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for path in [".build/checkouts/SwiftTerm/LICENSE", ".build/artifacts/sparkle/Sparkle/LICENSE"] {
            let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertTrue(text.contains("Permission is hereby granted"), path)
        }
    }
}
