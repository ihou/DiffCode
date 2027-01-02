import XCTest
@testable import DifKit

final class CommitGraphTests: XCTestCase {
    private func commit(_ hash: String, _ parents: String...) -> Commit {
        Commit(hash: hash, parents: parents, author: "a", email: "", date: Date(), refs: [], subject: hash)
    }

    func testAStraightHistoryStaysInOneLane() {
        let rows = CommitGraph.layout([commit("c", "b"), commit("b", "a"), commit("a")])
        XCTAssertEqual(rows.map(\.column), [0, 0, 0])
        XCTAssertEqual(rows.map(\.width), [1, 1, 1])
        // The tip has nothing above it, the root nothing below.
        XCTAssertFalse(rows[0].segments.contains { $0.span == .intoNode })
        XCTAssertFalse(rows[2].segments.contains { $0.span == .outOfNode })
        XCTAssertTrue(rows[1].segments.contains { $0.span == .intoNode } && rows[1].segments.contains { $0.span == .outOfNode })
    }

    func testABranchAndItsMergeUseASecondLane() {
        //   m        merge of b2 into a2
        //   |\
        //   a2 b2
        //   |  b1
        //   | /
        //   base
        let rows = CommitGraph.layout([
            commit("m", "a2", "b2"),
            commit("a2", "base"),
            commit("b2", "b1"),
            commit("b1", "base"),
            commit("base"),
        ])
        XCTAssertEqual(rows.map(\.column), [0, 0, 1, 1, 0])
        // The merge opens a lane for its second parent.
        XCTAssertTrue(rows[0].segments.contains { $0.span == .outOfNode && $0.to == 1 })
        // While a2 is drawn, the branch passes by in lane 1.
        XCTAssertTrue(rows[1].segments.contains { $0.span == .through && $0.from == 1 })
        // b1 leads to base, which lane 0 already waits for: its line keeps lane 1 down to base rather than opening a third.
        XCTAssertTrue(rows[3].segments.contains { $0.span == .outOfNode && $0.from == 1 && $0.to == 1 })
        XCTAssertEqual(rows.map(\.width).max(), 2)
        // Both lines end in base's dot.
        XCTAssertEqual(rows[4].segments.filter { $0.span == .intoNode }.map(\.from), [0, 1])
        XCTAssertEqual(rows[4].column, 0)
    }

    func testABranchKeepsItsLaneDownToTheCommitItForksFrom() {
        //   t   b2
        //   |   b1
        //   |   |   o2
        //   |   |   o1
        //   |   |   |
        //   |  /    |    t and b fork from main, o from older
        //   main    |
        //   |      /
        //   older
        let rows = CommitGraph.layout([
            commit("t", "main"),
            commit("b2", "b1"), commit("b1", "main"),
            commit("o2", "o1"), commit("o1", "older"),
            commit("main", "older"), commit("older"),
        ])
        XCTAssertEqual(rows.map(\.column), [0, 1, 1, 2, 2, 0, 0])
        // Lane 0 waits for main already when b1 is listed. Bending into it there would draw b as forking above o2,
        // so b's line keeps its lane and colour past o to main's dot.
        let b = rows[1].color
        XCTAssertTrue(rows[2].segments.contains { $0.span == .outOfNode && $0.from == 1 && $0.to == 1 && $0.color == b })
        for row in rows[3...4] {
            XCTAssertTrue(row.segments.contains { $0.span == .through && $0.from == 1 && $0.color == b })
        }
        XCTAssertEqual(rows[5].segments.filter { $0.span == .intoNode }.map(\.from), [0, 1])
        // The same for o's line, which main's lane already leads to.
        XCTAssertEqual(rows[6].segments.filter { $0.span == .intoNode }.map(\.from), [0, 2])
    }

    func testTwoTipsOfUnrelatedBranchesGetTheirOwnLanesAndColours() {
        let rows = CommitGraph.layout([commit("x2", "x1"), commit("y1"), commit("x1")])
        XCTAssertEqual(rows.map(\.column), [0, 1, 0])
        XCTAssertNotEqual(rows[0].color, rows[1].color)
        // Lane 1 is free again after y1, so the graph does not keep growing.
        XCTAssertEqual(rows[2].width, 1)
    }

    func testRefsAreParsedWithTrackingAndPeeledTags() {
        let sep = "\u{1f}", end = "\u{1e}"
        let lines = [
            ["refs/heads/main", "main", "aaa", "", "origin/main", "ahead 2, behind 1", "*", "1700000000", ""],
            ["refs/heads/old", "old", "bbb", "", "origin/old", "gone", " ", "1600000000", ""],
            ["refs/remotes/origin/HEAD", "origin", "aaa", "", "", "", " ", "1700000000", "refs/remotes/origin/main"],
            ["refs/remotes/origin/main", "origin/main", "ccc", "", "", "", " ", "1690000000", ""],
            ["refs/tags/v1", "v1", "tagobject", "ddd", "", "", " ", "1500000000", ""],
        ]
        let refs = Git.parseRefs(Data(lines.map { $0.joined(separator: sep) + end }.joined().utf8))
        XCTAssertEqual(refs.map(\.shortName), ["main", "old", "origin/main", "v1"])
        XCTAssertEqual(refs[0].kind, .local)
        XCTAssertTrue(refs[0].isHead)
        XCTAssertEqual(refs[0].ahead, 2)
        XCTAssertEqual(refs[0].behind, 1)
        XCTAssertTrue(refs[1].upstreamGone)
        XCTAssertEqual(refs[2].kind, .remote)
        XCTAssertEqual(refs[3].kind, .tag)
        XCTAssertEqual(refs[3].target, "ddd")
    }
    // MARK: Search (#78)

    func testASearchJoinsWhatItFindsThroughWhatItLeavesOut() {
        //   m          merge of b2 into a2; the search finds m, a1 and b1
        //   |\
        //   a2 b2
        //   a1 b1
        //   | /
        //   base
        let commits = [commit("m", "a2", "b2"), commit("a2", "a1"), commit("b2", "b1"), commit("a1", "base"), commit("b1", "base"), commit("base")]
        let found = CommitGraph.filtered(commits, limit: 100) { ["m", "a1", "b1"].contains($0.hash) }
        XCTAssertFalse(found.truncated)
        XCTAssertEqual(found.commits.map(\.hash), ["m", "a1", "b1"])
        // The merge's lines lead to the nearest commits found on each side.
        XCTAssertEqual(found.commits[0].parents, ["a1", "b1"])
        // Nothing found below them: their lines end there.
        XCTAssertEqual(found.commits[1].parents, [])
        XCTAssertEqual(found.commits[2].parents, [])
        let rows = CommitGraph.layout(found.commits)
        XCTAssertEqual(rows.map(\.column), [0, 0, 1])
    }

    func testBothSidesOfAMergeLeadingToOneCommitJoinIntoOneLine() {
        let commits = [commit("m", "a", "b"), commit("a", "base"), commit("b", "base"), commit("base")]
        let found = CommitGraph.filtered(commits, limit: 100) { ["m", "base"].contains($0.hash) }
        XCTAssertEqual(found.commits.map(\.parents), [["base"], []])
    }

    func testASearchStopsAtTheLimitAndSaysSo() {
        let commits = [commit("d", "c"), commit("c", "b"), commit("b", "a"), commit("a")]
        let found = CommitGraph.filtered(commits, limit: 2) { _ in true }
        XCTAssertTrue(found.truncated)
        XCTAssertEqual(found.commits.map(\.hash), ["d", "c"])
        // The last one shown still leads on, past the limit, as the last page of the graph does.
        XCTAssertEqual(found.commits[1].parents, ["b"])
    }

    func testAParentOlderThanWhatWasReadIsLeftOut() {
        let found = CommitGraph.filtered([commit("b", "a"), commit("a", "older")], limit: 10) { $0.hash == "b" }
        XCTAssertEqual(found.commits.map(\.parents), [[]])
    }
}

final class CommitTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("dif-commit-tests-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        // The repository's own identity, so the tests do not depend on (or use) the machine's.
        try git("config", "user.name", "Dif Tests")
        try git("config", "user.email", "tests@example.invalid")
        try git("config", "commit.gpgsign", "false")
        try write("src/A.kt", "class A\n")
        try write("src/B.kt", "class B\n")
        try write("old.txt", "old\n")
        try git("add", "-A")
        try git("commit", "-q", "-m", "Initial import")
    }

    override func tearDown() async throws {
        try? fm.removeItem(at: root)
    }

    private func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path))
    }

    private func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = arguments
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitToEnd()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
    }

    private func output(_ arguments: String...) async throws -> String {
        try await Git.runString(arguments, in: root).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func changes() async throws -> [String: FileChange] {
        Dictionary(uniqueKeysWithValues: try await Git.status(in: root).changes.map { ($0.path, $0) })
    }

    /// A merge whose other side deleted a file: git staged the deletion, so the file is in neither the index nor the
    /// working tree, and adding it by name failed with "pathspec did not match" (#48). So did a rename's old path.
    func testAMergeCommitKeepsWhatGitAlreadyStaged() async throws {
        try write("conflict.txt", "line\n")
        try git("add", "conflict.txt")
        try git("commit", "-q", "-m", "Add conflict.txt")
        try git("checkout", "-q", "-b", "incoming")
        try git("rm", "-q", "old.txt")
        try git("mv", "src/B.kt", "src/Bee.kt")
        try write("conflict.txt", "theirs\n")
        try git("commit", "-q", "-am", "Incoming")
        try git("checkout", "-q", "main")
        try write("conflict.txt", "ours\n")
        try git("commit", "-q", "-am", "Main")
        _ = try? await Git.run(["merge", "-q", "--no-ff", "incoming"], in: root) // stops on the conflict
        try write("conflict.txt", "both\n")
        try git("add", "conflict.txt")
        try write("notes.txt", "mine\n") // the user's own, ticked too
        let all = try await Git.status(in: root).changes
        XCTAssertTrue(all.contains { $0.path == "old.txt" })

        _ = try await WorkingTree.commitMerge(message: "Merge incoming", adding: all, in: root)
        let parents = try await output("rev-list", "--parents", "-n", "1", "HEAD")
        XCTAssertEqual(parents.split(separator: " ").count, 3)
        let files = try await output("ls-tree", "-r", "--name-only", "HEAD")
        XCTAssertEqual(Set(files.split(separator: "\n").map(String.init)), ["conflict.txt", "notes.txt", "src/A.kt", "src/Bee.kt"])
        let conflict = try await output("show", "HEAD:conflict.txt")
        XCTAssertEqual(conflict, "both")
    }

    func testOnlyTheTickedFilesAreCommittedAndOtherStagedWorkStaysStaged() async throws {
        try write("src/A.kt", "class A { val x = 1 }\n")
        try write("src/B.kt", "class B { val y = 2 }\n")
        try git("add", "src/B.kt")                 // staged, but not ticked
        try write("src/New.kt", "class New\n")     // untracked, ticked
        try write("notes.txt", "scratch\n")        // untracked, not ticked
        let now = try await changes()

        let result = try await WorkingTree.commit(message: "  Add New and change A\n\nDetails.  ",
                                                  changes: [try XCTUnwrap(now["src/A.kt"]), try XCTUnwrap(now["src/New.kt"])], in: root)
        XCTAssertFalse(result.isRoot)
        XCTAssertEqual(result.fileCount, 2)
        let files = try await output("show", "--name-only", "--format=", "HEAD")
        XCTAssertEqual(Set(files.split(separator: "\n").map(String.init)), ["src/A.kt", "src/New.kt"])
        let message = try await output("log", "-1", "--format=%B")
        XCTAssertEqual(message, "Add New and change A\n\nDetails.")

        let after = try await changes()
        XCTAssertEqual(Set(after.keys), ["src/B.kt", "notes.txt"])
        let staged = try await output("diff", "--cached", "--name-only")
        XCTAssertEqual(staged, "src/B.kt")
    }

    /// Git before 2.25 refuses `--pathspec-from-file` (#145), and the commit is put together in an index of its own
    /// instead: the same commit, with the same left staged and changed.
    func testWithoutAPathListTheCommitIsTheSame() async throws {
        XCTAssertTrue(WorkingTree.lacksPathList("error: unknown option `pathspec-from-file=/tmp/paths'\nusage: git commit [<options>] [--] <pathspec>..."))
        XCTAssertFalse(WorkingTree.lacksPathList("lint: unknown option\nerror: pathspec-from-file"))
        let start = try await output("rev-parse", "HEAD")
        var results: [[String]] = []
        for ownIndex in [false, true] {
            try git("reset", "-q", "--hard", start)
            try git("clean", "-q", "-fd")
            try write("src/A.kt", "class A { val x = 1 }\n")
            try write("src/New.kt", "class New\n")
            try git("mv", "old.txt", "new name.txt")
            try write("src/B.kt", "class B { val y = 2 }\n")
            try git("add", "src/B.kt")             // staged, but not ticked
            try write("notes.txt", "scratch\n")    // untracked, not ticked
            let ticked = try await Git.status(in: root).changes.filter { !["src/B.kt", "notes.txt"].contains($0.path) }
            XCTAssertEqual(ticked.count, 3)
            _ = ownIndex ? try await WorkingTree.commit(message: "Three", whole: ticked, partial: [], in: root)
                         : try await WorkingTree.commit(message: "Three", changes: ticked, in: root)
            results.append([try await output("ls-tree", "-r", "HEAD"), try await output("log", "--format=%s"),
                            try await output("status", "--porcelain"), try await output("ls-files", "-s")])
        }
        XCTAssertEqual(results[0], results[1])
        XCTAssertTrue(results[0][2].contains("src/B.kt"), results[0][2])
    }

    func testARenameIsCommittedWithItsOldPath() async throws {
        try git("mv", "old.txt", "new.txt")
        let now = try await changes()
        let rename = try XCTUnwrap(now["new.txt"])
        XCTAssertEqual(rename.kind, .renamed)
        _ = try await WorkingTree.commit(message: "Rename", changes: [rename], in: root)
        let after = try await changes()
        XCTAssertTrue(after.isEmpty, "\(after.keys)")
    }

    func testAFailedCommitLeavesNewFilesUnversioned() async throws {
        // A hook that refuses every commit, as a linter might.
        let hook = root.appendingPathComponent(".git/hooks/pre-commit")
        try Data("#!/bin/sh\necho 'lint: no'\nexit 1\n".utf8).write(to: hook)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try write("src/New.kt", "class New\n")
        let now = try await changes()
        do {
            _ = try await WorkingTree.commit(message: "Nope", changes: Array(now.values), in: root)
            XCTFail("the hook should have refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("lint: no"), error.localizedDescription)
        }
        let after = try await changes()
        XCTAssertEqual(after["src/New.kt"]?.kind, .untracked)
        let count = try await output("rev-list", "--count", "HEAD")
        XCTAssertEqual(count, "1")
    }

    func testUndoCommitMovesTheBranchBackAndKeepsTheChanges() async throws {
        try write("src/A.kt", "class A { val x = 1 }\n")
        let now = try await changes()
        let result = try await WorkingTree.commit(message: "Change A", changes: Array(now.values), in: root)
        try await WorkingTree.undoCommit(result, in: root)
        let count = try await output("rev-list", "--count", "HEAD")
        XCTAssertEqual(count, "1")
        let after = try await changes()
        XCTAssertEqual(after["src/A.kt"]?.kind, .modified)
        // A second undo finds HEAD elsewhere and refuses.
        do {
            try await WorkingTree.undoCommit(result, in: root)
            XCTFail("HEAD moved; undo must refuse")
        } catch {}
    }

    func testTheFirstCommitOfARepositoryCanBeMadeAndUndone() async throws {
        let fresh = fm.temporaryDirectory.appendingPathComponent("dif-commit-fresh-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: fresh) }
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        root = fresh
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Dif Tests")
        try git("config", "user.email", "tests@example.invalid")
        try git("config", "commit.gpgsign", "false")
        try write("one.txt", "1\n")
        try write("two.txt", "2\n")
        let now = try await changes()
        let result = try await WorkingTree.commit(message: "First", changes: [try XCTUnwrap(now["one.txt"])], in: root)
        XCTAssertTrue(result.isRoot)
        let after = try await changes()
        XCTAssertEqual(Set(after.keys), ["two.txt"])
        try await WorkingTree.undoCommit(result, in: root)
        let status = try await Git.status(in: root)
        XCTAssertTrue(status.isInitial)
    }

    func testEmptyMessageOrNoFilesIsRefusedBeforeGitRuns() async throws {
        try write("src/A.kt", "class A { val x = 1 }\n")
        let now = try await changes()
        do {
            _ = try await WorkingTree.commit(message: "  \n ", changes: Array(now.values), in: root)
            XCTFail("empty message")
        } catch {}
        do {
            _ = try await WorkingTree.commit(message: "Something", changes: [], in: root)
            XCTFail("no files")
        } catch {}
        let count = try await output("rev-list", "--count", "HEAD")
        XCTAssertEqual(count, "1")
    }
}
