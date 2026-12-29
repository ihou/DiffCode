import XCTest
@testable import DifKit

/// What is typed over a list of files: words, or a regular expression (#213).
final class FileFilterTests: XCTestCase {
    private let paths = ["app/build.gradle", "app/src/Cart.kt", "app/src/CartTest.kt", "docs/a b.md", "web/cart.ts"]

    private func kept(_ filter: FileFilter) -> [String] {
        let finder = filter.finder
        return paths.filter(finder.keeps)
    }

    func testWordsAreLookedForAnywhereInThePath() {
        XCTAssertEqual(kept(""), paths)
        XCTAssertEqual(kept("  "), paths)
        XCTAssertEqual(kept(" cart "), ["app/src/Cart.kt", "app/src/CartTest.kt", "web/cart.ts"])
        XCTAssertEqual(kept(".kt"), ["app/src/Cart.kt", "app/src/CartTest.kt"], "a dot is a dot")
        XCTAssertEqual(kept("cart.*"), [], "and a star a star")
        XCTAssertFalse(FileFilter("(").isBroken)
    }

    func testAPatternIsMatchedAgainstThePath() {
        func pattern(_ text: String) -> [String] { kept(FileFilter(text, isPattern: true)) }
        XCTAssertEqual(pattern(#"cart\.(kt|ts)$"#), ["app/src/Cart.kt", "web/cart.ts"], "in upper and lower case alike")
        XCTAssertEqual(pattern("^app/(?!src)"), ["app/build.gradle"])
        XCTAssertEqual(pattern("a b"), ["docs/a b.md"])
        XCTAssertEqual(pattern(" b"), ["docs/a b.md"], "a space at its start is part of it")
        XCTAssertEqual(pattern("  "), paths, "but nothing else than spaces is no pattern")
    }

    func testAPatternNotTypedToItsEndFindsNothingAndSaysSo() {
        let filter = FileFilter("(cart", isPattern: true)
        XCTAssertTrue(filter.isBroken)
        XCTAssertEqual(kept(filter), [])
        XCTAssertFalse(FileFilter("(cart)", isPattern: true).isBroken)
        XCTAssertFalse(FileFilter("", isPattern: true).isBroken)
        XCTAssertEqual(filter.rank(paths, limit: 9).count, 0)
    }

    /// One such pattern would hold the window for hours.
    func testAPatternThatTakesForEverIsGivenUp() {
        let slow = String(repeating: "a", count: 60) + "!"
        let finder = FileFilter("^(a+)+$", isPattern: true).finder
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual((0..<500).filter { finder.keeps("\(slow)\($0)") }, [])
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }

    func testTheTreeFindsByAPatternInTheOrderOfThePaths() {
        let found = FileFilter("cart", isPattern: true).rank(paths, limit: 2)
        XCTAssertEqual(found.map(\.path), ["app/src/Cart.kt", "app/src/CartTest.kt"])
        XCTAssertEqual(found.first?.positions, [8, 9, 10, 11])
        XCTAssertEqual(FileFilter("^", isPattern: true).rank(["数据/表.rs"], limit: 9).first?.positions, [], "a place is no text")
        XCTAssertEqual(FileFilter("表", isPattern: true).rank(["数据/表.rs"], limit: 9).first?.positions, [7, 8, 9], "in bytes, as the fuzzy search has them")
        // Fuzzily without: the best first.
        XCTAssertEqual(FileFilter("crt").rank(paths, limit: 9).first?.path, "web/cart.ts")
        // From the folder the project is narrowed to, and marked in the whole path.
        let inside = OneFolder.rank(FileFilter("^cart", isPattern: true), under: "app/src", in: paths, limit: 9)
        XCTAssertEqual(inside.map(\.path), ["app/src/Cart.kt", "app/src/CartTest.kt"])
        XCTAssertEqual(inside.first?.positions, [8, 9, 10, 11])
    }

    @MainActor func testEveryListOfFilesTakesThePattern() async throws {
        let store = AppStore(single: SingleRepository(folder: FileManager.default.temporaryDirectory, roots: [], inRepository: false))
        let project = Project(url: FileManager.default.temporaryDirectory)
        store.projects = [project]
        defer { store.settings.filtersByPattern = false; store.settings.save(); store.closeDown() }
        store.settings.filtersByPattern = false
        (project.filter, project.treeFilter, store.groupFilter) = ("a.c", "a.c", "a.c")
        XCTAssertEqual([project.fileFilter, project.treeFileFilter, store.groupFileFilter], ["a.c", "a.c", "a.c"])
        let key = ListingKey(parts: [], flat: true, grouping: true ? .flat : .directory, filter: project.fileFilter)
        store.togglePatternFilter()
        let pattern = FileFilter("a.c", isPattern: true)
        XCTAssertEqual([project.fileFilter, project.treeFileFilter, store.groupFileFilter], [pattern, pattern, pattern])
        XCTAssertNotEqual(ListingKey(parts: [], flat: true, grouping: true ? .flat : .directory, filter: project.fileFilter), key, "the rows are made again")
        XCTAssertTrue(Settings().filtersByPattern, "kept for the next launch")
        store.togglePatternFilter()
        XCTAssertFalse(Settings().filtersByPattern)
    }
}
