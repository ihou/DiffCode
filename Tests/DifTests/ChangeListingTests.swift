import XCTest
@testable import DifKit

/// The kept rows of the file lists (#121): what is under a folder is found without going through every file, and is what
/// the commands take.
final class ChangeListingTests: XCTestCase {
    private func change(_ path: String, _ kind: FileChange.Kind, _ stage: FileChange.Stage? = nil) -> FileChange {
        var change = FileChange(path: path, oldPath: nil, kind: kind)
        change.stage = stage
        return change
    }

    func testTheFilesUnderARowAreThoseTheCommandsTake() {
        var changes = [
            change("src/app.rs", .modified),
            change("src/app/mod.rs", .added),
            change("src/app-old/mod.rs", .modified),
            change("src/app/views/list.rs", .untracked),
            change("src/数据/表.rs", .untracked),
            change("src0/a.rs", .untracked),
            change("readme.md", .modified),
        ]
        func check(line: UInt = #line) {
            for filter: FileFilter in ["", "mod", "nothing", FileFilter("^src/.*rs$", isPattern: true), FileFilter("(mod", isPattern: true)] {
                for split in [true, false] {
                    let rows = ChangeTree.rows(changes: changes, flat: false, collapsed: [], filter: filter, splitUnversioned: split)
                    let files = FilesByPlace(changes: changes, filter: filter, split: split)
                    let shown = GroupChangeTree.visible(.init(id: UUID(), title: "", branch: nil, changes: changes, collapsed: []), filter: filter)
                    for row in rows where row.file == nil {
                        let found = files.files(under: row.id).map { ChangeRow.fileID($0) }.sorted()
                        let wanted = ChangeTree.files(for: [row.id], in: shown).map { ChangeRow.fileID($0) }.sorted()
                        XCTAssertEqual(found, wanted, "\(row.id) with \(filter.text)", line: line)
                        XCTAssertFalse(found.isEmpty, line: line)
                    }
                    XCTAssertEqual(files.files(under: nil).count, shown.count, line: line)
                }
            }
        }
        check()
        // The staging-area mode's halves (#35), one file in both.
        changes[0].stage = .staged
        changes[1].stage = .staged
        changes.append(change("src/app.rs", .modified, .unstaged))
        check()
    }

    func testAFoldersTickSaysWhetherAllSomeOrNoneGoIn() {
        let changes = [change("a/1", .modified), change("a/2", .modified), change("b/1", .modified)]
        let files = FilesByPlace(changes: changes, filter: "", split: true)
        func tick(_ row: String?, on: Set<String>, mixed: Set<String> = []) -> Inclusion {
            files.inclusion(of: row) { on.contains($0.path) ? .on : mixed.contains($0.path) ? .mixed : .off }
        }
        XCTAssertEqual(tick("d:changes:a", on: ["a/1", "a/2"]), .on)
        XCTAssertEqual(tick("d:changes:a", on: ["a/1"]), .mixed)
        XCTAssertEqual(tick("d:changes:b", on: ["a/1"]), .off)
        XCTAssertEqual(tick("d:changes:b", on: [], mixed: ["b/1"]), .mixed)
        XCTAssertEqual(tick("g:changes", on: ["a/1", "a/2", "b/1"]), .on)
        XCTAssertEqual(tick("g:unversioned", on: ["a/1"]), .off)
        XCTAssertEqual(tick(nil, on: ["a/1"]), .mixed)
    }

    /// Rows are kept while nothing they are made from was written to, and made again after a write of any of it.
    @MainActor
    func testRowsAreMadeAgainOnlyAfterAWrite() {
        let project = Project(url: URL(fileURLWithPath: "/tmp/listing"))
        let kept = Kept<ListingKey, Int>()
        var made = 0
        func rows(filter: FileFilter = "") -> Int {
            kept.value(for: ListingKey(parts: [project.changesPart], flat: false, grouping: false ? .flat : .directory, filter: filter)) { made += 1; return made }
        }
        XCTAssertEqual(rows(), 1)
        XCTAssertEqual(rows(), 1)
        project.status.changes = [change("a", .modified)]
        XCTAssertEqual(rows(), 2)
        XCTAssertEqual(rows(), 2)
        project.collapsed.insert("g:changes")
        XCTAssertEqual(rows(), 3)
        XCTAssertEqual(rows(filter: "a"), 4)
        project.commitFiles = [change("b", .modified)]
        XCTAssertEqual(rows(filter: "a"), 4)
        project.status = RepoStatus()
        XCTAssertEqual(rows(filter: "a"), 5)

        let tree = project.treeRowsKey
        XCTAssertEqual(project.treeRowsKey, tree)
        project.treeExpanded.insert("a")
        XCTAssertNotEqual(project.treeRowsKey, tree)
    }

    @MainActor
    func testTheCommitLineCountsWhatGoesIn() {
        let project = Project(url: URL(fileURLWithPath: "/tmp/totals"))
        var first = change("a", .modified), second = change("b", .modified), new = change("c", .untracked)
        (first.additions, first.deletions) = (5, 2)
        (second.additions, second.deletions) = (3, 0)
        (new.additions, new.deletions) = (100, 0)
        project.status.changes = [first, second, new]
        project.excludedLines["a"] = [ChangeLine(removed: false, line: 1, text: "x"), ChangeLine(removed: true, line: 2, text: "y")]
        let totals = project.commitTotals
        XCTAssertEqual([totals.files, totals.partial, totals.added, totals.deleted], [2, 1, 7, 1])
    }

    func testTheLinesOfVeryManyNewFilesAreNotCounted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dif-many-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: String...) async throws { _ = try await Git.run(arguments, in: root) }
        try await git("init", "-q")
        try await git("-c", "user.name=Test Author", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "start")
        func write(_ range: Range<Int>) throws {
            for i in range { try Data("a\nb\n".utf8).write(to: root.appendingPathComponent("new\(i).txt")) }
        }
        try write(0..<1000)
        let few = try await Git.status(in: root).changes
        XCTAssertEqual(few.count, 1000)
        XCTAssertTrue(few.allSatisfy { $0.additions == 2 })
        try write(1000..<1001)
        let many = try await Git.status(in: root).changes
        XCTAssertEqual(many.count, 1001)
        XCTAssertTrue(many.allSatisfy { $0.additions == nil })
    }

    /// A long list lays out only the rows around the ones on screen, and those always cover the screen.
    func testALongListLaysOutTheRowsAroundTheScreen() {
        XCTAssertEqual(ListPlace.laidOut(of: 0, top: 0), 0..<0)
        XCTAssertEqual(ListPlace.laidOut(of: 1000, top: 400), 0..<1000)
        let count = 30_000, height: CGFloat = 22, screen = 2160 / height
        for offset in stride(from: CGFloat(0), through: CGFloat(count) * height - 2160, by: 997) {
            let range = ListPlace.laidOut(of: count, top: ListPlace.top(at: offset, rowHeight: height))
            let first = offset / height
            XCTAssertTrue(CGFloat(range.lowerBound) <= first && min(CGFloat(count), first + screen) <= CGFloat(range.upperBound), "\(offset): \(range)")
            XCTAssertLessThanOrEqual(range.count, 320)
        }
        // The list became shorter than where it was scrolled to: still a range of its rows.
        XCTAssertEqual(ListPlace.laidOut(of: 1200, top: 20_000), 1199..<1200)
    }

    func testARowIsScrolledToOnlyAsFarAsItTakes() {
        func offset(_ row: Int, centered: Bool = false) -> CGFloat? {
            ListPlace.offset(forRow: row, rowHeight: 20, visible: 1000...1400, centered: centered)
        }
        XCTAssertNil(offset(55))
        XCTAssertEqual(offset(10), 200)
        XCTAssertEqual(offset(0), 0)
        XCTAssertEqual(offset(100), 1628) // its bottom edge, and the list's padding, at the bottom of the screen
        XCTAssertEqual(offset(100, centered: true), 1814)
        XCTAssertEqual(offset(2, centered: true), 0)
    }

    /// Files are staged, or come and go, above those on screen: these stay where they are, and the main row in sight (D#156).
    func testTheRowsOnScreenStayInPlace() {
        struct Row: Identifiable { var id: String }
        func files(_ range: ClosedRange<Int>) -> [String] { range.map { "file\($0)" } }
        // Rows of 20 in a list that shows 200, scrolled by 130: file6, half of it over the edge, to file16.
        let shown = ListPlace.Shown(owner: 1, offset: 130, first: 6, onScreen: files(6...16), main: "file9")
        func offset(_ ids: [String], main: String? = "file9", from shown: ListPlace.Shown) -> CGFloat {
            shown.offset(for: ids.map(Row.init), main: main, rowHeight: 20, height: 200)
        }
        XCTAssertTrue(shown.isStill(in: (["changes"] + files(1...40)).map(Row.init)))
        // file8 goes to the staged ones, with a header and a folder for them: three more rows above file6.
        let staged = ["staged", "src", "staged file8", "changes"] + files(1...7) + files(9...40)
        XCTAssertFalse(shown.isStill(in: staged.map(Row.init)))
        XCTAssertEqual(offset(staged, from: shown), 190)
        XCTAssertEqual(offset(["changes"] + files(3...40), from: shown), 90)
        // file6 and file7 are gone: file8 stays where it is, two places on.
        XCTAssertEqual(offset(["changes"] + files(1...5) + files(8...40), from: shown), 90)
        // Nothing changed above, or none of them is left: where it was, or as far down as there are rows.
        XCTAssertEqual(offset(["changes"] + files(1...9) + files(11...60), from: shown), 130)
        XCTAssertEqual(offset((1...30).map { "other\($0)" }, main: nil, from: shown), 130)
        XCTAssertEqual(offset((1...12).map { "other\($0)" }, main: nil, from: shown), 48)
        XCTAssertEqual(offset(["changes", "file9"], from: shown), 0)
        // The main row would be pushed out of sight, or is another than before: it is shown.
        XCTAssertEqual(offset(["changes"] + files(1...6) + (1...9).map { "new\($0)" } + files(7...40), from: shown), 188)
        let without7 = ["changes"] + files(1...6) + files(8...40)
        XCTAssertEqual(offset(without7, main: "file30", from: shown), 408)
        // One that was out of sight already stays there.
        var elsewhere = shown
        elsewhere.main = "file30"
        XCTAssertEqual(offset(without7, main: "file30", from: elsewhere), 130)
        // At its very top a list shows what comes, with the main row in sight all the same.
        var top = ListPlace.Shown(owner: 1, offset: 0, first: 0, onScreen: ["changes"] + files(1...9), main: "file2")
        XCTAssertEqual(offset(staged, main: "file2", from: top), 0)
        top.main = "file9"
        XCTAssertEqual(offset(staged, main: "file9", from: top), 48)
    }
}
