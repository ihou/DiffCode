import AppKit
import XCTest
@testable import DifKit

/// Files of one side of a comparison copied over those of the other (#201). The Trash here is a folder of the test's own,
/// but in the one test that is about the real one.
@MainActor
final class OverwritingTests: XCTestCase {
    private var folder: URL!
    private var left: URL { folder.appendingPathComponent("left") }
    private var right: URL { folder.appendingPathComponent("right") }
    private var window: NSWindow?

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("dif-overwriting-\(UUID().uuidString)")
        for name in ["left", "right", "bin"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        window?.close()
        window = nil
        try? FileManager.default.removeItem(at: folder)
    }

    /// Moves into the folder `bin`.
    private var bin: @Sendable (URL) throws -> URL {
        let bin = folder.appendingPathComponent("bin")
        return { url in
            let place = bin.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: place)
            return place
        }
    }

    private let noBin: @Sendable (URL) throws -> URL = { _ in throw WorkingTree.Failure(message: "there is no Trash here") }

    private func write(_ root: URL, _ files: [String: String]) throws {
        for (path, text) in files {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
    }

    /// Every file and link below `root` with what is in it, and every folder with nothing in it.
    private func all(_ root: URL) throws -> [String: String] {
        let fm = FileManager.default
        var found: [String: String] = [:]
        for path in try fm.subpathsOfDirectory(atPath: root.path) {
            let full = root.appendingPathComponent(path).path
            switch try fm.attributesOfItem(atPath: full)[.type] as? FileAttributeType {
            case .typeDirectory?: if try fm.contentsOfDirectory(atPath: full).isEmpty { found[path] = "a folder" }
            case .typeSymbolicLink?: found[path] = "-> " + (try fm.destinationOfSymbolicLink(atPath: full))
            default: found[path] = try String(contentsOfFile: full, encoding: .utf8)
            }
        }
        return found
    }

    private func run(_ items: [(String, Bool)], withoutTrash: Bool = false, trash: (@Sendable (URL) throws -> URL)? = nil) async throws -> Overwriting.Outcome {
        let items = items.map { Overwriting.Item(from: left.appendingPathComponent($0.0), path: $0.0, replaces: $0.1) }
        let right = right
        return try await Overwriting.$trash.withValue(trash ?? bin) { try await Overwriting.overwrite(items, in: right, withoutTrash: withoutTrash) }
    }

    private func fill() throws {
        try write(left, ["src/a.txt": "new a", "src/deep/er/b.txt": "new b", "c.txt": "new c"])
        try write(right, ["src/a.txt": "old a", "c.txt": "old c", "other.txt": "other"])
    }

    // MARK: Copying

    func testFilesAreReplacedAndAddedAndAllOfItComesBack() async throws {
        try fill()
        let before = try all(right), longAgo = Date(timeIntervalSinceNow: -100_000)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: left.appendingPathComponent("c.txt").path)
        let out = try await run([("src/a.txt", true), ("src/deep/er/b.txt", false), ("c.txt", true)])
        XCTAssertEqual([out.replaced, out.added, out.refused.count], [2, 1, 0])
        XCTAssertEqual(try all(right), ["src/a.txt": "new a", "src/deep/er/b.txt": "new b", "c.txt": "new c", "other.txt": "other"])
        XCTAssertGreaterThan(try XCTUnwrap(WorkingTree.stamp(right.appendingPathComponent("c.txt"))).modified, longAgo.addingTimeInterval(50_000), "as of now")
        XCTAssertEqual(out.record.entries.map(\.moved), [true, false, true])
        XCTAssertEqual(out.record.createdFolders, ["src/deep/er", "src/deep"])
        let (restored, skipped) = await WorkingTree.undo(out.record)
        XCTAssertEqual([restored.count, skipped], [3, 0])
        XCTAssertEqual(try all(right), before)
        XCTAssertEqual(try all(left).count, 3, "the side copied from stays as it is")
        XCTAssertEqual(try all(folder.appendingPathComponent("bin")), [:])
    }

    func testTheOldFileIsInTheTrashAndComesOutOfIt() async throws {
        try fill()
        let out = try await Overwriting.overwrite([.init(from: left.appendingPathComponent("c.txt"), path: "c.txt", replaces: true)], in: right)
        let place = try XCTUnwrap(out.record.entries.first?.backup)
        defer { try? FileManager.default.removeItem(at: place) }
        XCTAssertTrue(place.path.contains("/.Trash"), place.path)
        XCTAssertEqual(try String(contentsOf: place, encoding: .utf8), "old c")
        _ = await WorkingTree.undo(out.record)
        XCTAssertNil(WorkingTree.stamp(place))
        XCTAssertEqual(try all(right)["c.txt"], "old c")
    }

    func testWhatChangedSinceIsLeftAloneByUndoing() async throws {
        try fill()
        let out = try await run([("src/a.txt", true), ("c.txt", true)])
        try write(right, ["c.txt": "typed since"])
        let (restored, skipped) = await WorkingTree.undo(out.record)
        XCTAssertEqual([restored.count, skipped], [1, 1])
        XCTAssertEqual(try all(right), ["src/a.txt": "old a", "c.txt": "typed since", "other.txt": "other"])
    }

    /// Taken out of the Trash by hand meanwhile: what was copied stays, rather than nothing.
    func testWithoutTheOldFileUndoingTakesNothingAway() async throws {
        try fill()
        let out = try await run([("c.txt", true)])
        try FileManager.default.removeItem(at: XCTUnwrap(out.record.entries[0].backup))
        let (_, skipped) = await WorkingTree.undo(out.record)
        XCTAssertEqual(skipped, 1)
        XCTAssertEqual(try all(right)["c.txt"], "new c")
    }

    func testWhatIsInTheWayStaysAndTheOthersGoOn() async throws {
        try fill()
        let fm = FileManager.default
        try write(left, ["one": "1", "two": "2", "three/x.txt": "3", "four/x.txt": "4"])
        try write(right, ["one/kept.txt": "kept", "two": "made meanwhile", "three": "a file"])
        let elsewhere = folder.appendingPathComponent("elsewhere")
        try write(elsewhere, ["kept.txt": "kept"])
        try fm.createSymbolicLink(at: right.appendingPathComponent("four"), withDestinationURL: elsewhere)
        let before = try all(right)
        let out = try await run([("one", true), ("two", false), ("three/x.txt", false), ("four/x.txt", false), ("gone.txt", true), ("gone/new.txt", false)])
        XCTAssertEqual(out.refused.filter { !$0.hasNoTrash }.map(\.path), ["one", "two", "three/x.txt", "four/x.txt", "gone.txt", "gone/new.txt"])
        XCTAssertEqual([out.replaced, out.added, out.record.entries.count, out.record.createdFolders.count], [0, 0, 0, 0])
        XCTAssertEqual(try all(right), before, "not even an empty folder is new")
        XCTAssertEqual(try all(elsewhere), ["kept.txt": "kept"])
        let next = try await run([("one", true), ("c.txt", true)])
        XCTAssertEqual([next.replaced, next.refused.count], [1, 1])
        XCTAssertEqual(try all(right)["c.txt"], "new c")
    }

    func testAFileIsNeverCopiedOverItself() async throws {
        try write(right, ["a.txt": "the only one"])
        let itself = Overwriting.Item(from: right.appendingPathComponent("a.txt"), path: "a.txt", replaces: true)
        let right = right
        let out = try await Overwriting.$trash.withValue(bin) { try await Overwriting.overwrite([itself], in: right) }
        XCTAssertEqual([out.replaced, out.refused.count], [0, 1])
        // A link that leads to it would lead to itself in its place.
        try FileManager.default.createSymbolicLink(at: left.appendingPathComponent("a.txt"), withDestinationURL: right.appendingPathComponent("a.txt"))
        let link = try await run([("a.txt", true)])
        XCTAssertEqual([link.replaced, link.refused.count], [0, 1])
        XCTAssertEqual(try all(right), ["a.txt": "the only one"])
    }

    func testALinkIsCopiedAsALinkAndAPipeNotAtAll() async throws {
        try fill()
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: left.appendingPathComponent("link").path, withDestinationPath: "c.txt")
        try fm.createSymbolicLink(atPath: right.appendingPathComponent("link").path, withDestinationPath: "nowhere")
        let out = try await run([("link", true)])
        XCTAssertEqual(try all(right)["link"], "-> c.txt")
        let (_, skipped) = await WorkingTree.undo(out.record)
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(try all(right)["link"], "-> nowhere")
        XCTAssertEqual(mkfifo(left.appendingPathComponent("pipe").path, 0o600), 0)
        let pipe = try await run([("pipe", false)])
        XCTAssertEqual([pipe.added, pipe.refused.count], [0, 1])
    }

    func testALockedFileCanBeCopiedAndIsNotReplaced() async throws {
        try fill()
        let fm = FileManager.default
        func lock(_ file: URL, _ locked: Bool) throws { try fm.setAttributes([.immutable: locked], ofItemAtPath: file.path) }
        let from = left.appendingPathComponent("c.txt"), to = right.appendingPathComponent("src/a.txt")
        try lock(from, true)
        try lock(to, true)
        defer { for file in [from, to] { try? lock(file, false) } }
        let out = try await run([("c.txt", true), ("src/a.txt", true)])
        XCTAssertEqual([out.replaced, out.refused.count], [1, 1])
        XCTAssertEqual(try all(right), ["src/a.txt": "old a", "c.txt": "new c", "other.txt": "other"])
        XCTAssertEqual(try fm.attributesOfItem(atPath: right.appendingPathComponent("c.txt").path)[.immutable] as? Bool, false)
    }

    func testItStopsAfterTheFileItIsAt() async throws {
        try fill()
        let items = ["src/a.txt", "c.txt"].map { Overwriting.Item(from: left.appendingPathComponent($0), path: $0, replaces: true) }
        let right = right, bin = bin
        let work = Task {
            try await Overwriting.$trash.withValue(bin) {
                try await Overwriting.overwrite(items, in: right) { _ in withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let out = try await work.value
        XCTAssertEqual([out.replaced, out.refused.count], [1, 0])
        XCTAssertEqual(try all(right), ["src/a.txt": "new a", "c.txt": "old c", "other.txt": "other"])
    }

    /// On a volume without a Trash a file is replaced only once that was agreed to, and then kept to be undone.
    func testWithoutATrashNothingIsReplacedUnasked() async throws {
        try fill()
        let before = try all(right)
        let out = try await run([("c.txt", true)], trash: noBin)
        XCTAssertEqual(out.refused, [.init(path: "c.txt", reason: "there is no Trash here", hasNoTrash: true)])
        XCTAssertEqual(try all(right), before)
        let agreed = try await run([("c.txt", true), ("src/deep/er/b.txt", false)], withoutTrash: true, trash: noBin)
        XCTAssertEqual([agreed.replaced, agreed.added], [1, 1])
        XCTAssertEqual(try all(right)["c.txt"], "new c")
        let (_, skipped) = await WorkingTree.undo(agreed.record)
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(try all(right), before)
        agreed.record.discard()
    }

    // MARK: Two folders

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<3000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("waited for \(what)")
    }

    private func settled(_ store: AppStore) -> Bool { !store.isApplyingEdit && store.folders?.isComparing == false && store.folders?.outcome != nil }

    private func compared() async throws -> (AppStore, FolderComparisonModel) {
        try write(left, ["same.txt": "=", "src/a.txt": "left a\n", "src/b.txt": "left b\n", "src/new.txt": "only left\n"])
        try write(right, ["same.txt": "=", "src/a.txt": "right a\n", "src/b.txt": "right b\n", "other.txt": "only right\n"])
        let store = AppStore(comparesFolders: true)
        store.dropFolders([left, right], on: .left)
        try await waitFor("the comparison") { settled(store) }
        return (store, try XCTUnwrap(store.folders))
    }

    private func menu(_ store: AppStore, _ files: [FileChange]) -> [NSMenuItem] {
        let menu = NSMenu()
        store.addOverwriteItems(to: menu, files)
        return menu.items
    }

    private func titles(_ store: AppStore, _ row: String) -> [String] { menu(store, store.folders?.files(under: row) ?? []).map(\.title) }

    private func choose(_ store: AppStore, _ row: String, _ title: String) throws {
        let item = try XCTUnwrap(menu(store, store.folders?.files(under: row) ?? []).first { $0.title == title })
        _ = item.target?.perform(item.action, with: item)
    }

    private func agree(_ store: AppStore, trash: (@Sendable (URL) throws -> URL)? = nil) {
        Overwriting.$trash.withValue(trash ?? bin) { store.answerDialog(confirmed: true) }
    }

    func testAMenuIsForTheFilesUnderTheRowsPicked() async throws {
        let (store, folders) = try await compared()
        defer { store.closeDown() }
        XCTAssertEqual(titles(store, "f:src/a.txt"), ["Replace Right with Left…", "Replace Left with Right…"])
        XCTAssertEqual(titles(store, "f:src/new.txt"), ["Copy to the Right…"])
        XCTAssertEqual(titles(store, "f:other.txt"), ["Copy to the Left…"])
        XCTAssertEqual(titles(store, "g:differ"), ["Replace Right with Left (2 Files)…", "Replace Left with Right (2 Files)…"])
        XCTAssertEqual(titles(store, "d:left:src"), ["Copy to the Right…"], "a folder has the files of its own group")
        folders.pickedIDs = ["f:src/a.txt", "f:src/new.txt", "f:other.txt"]
        XCTAssertEqual(titles(store, "f:src/new.txt"), ["Replace Right with Left (2 Files)…", "Replace Left with Right (2 Files)…"])
        XCTAssertEqual(titles(store, "f:src/b.txt"), ["Replace Right with Left…", "Replace Left with Right…"], "a row that is not picked is for itself")
        folders.filter = "a.t"
        XCTAssertEqual(titles(store, "f:src/new.txt"), ["Replace Right with Left…", "Replace Left with Right…"], "what the filter hides is not in it")
    }

    func testFilesGoOverOnceAgreedToAndComeBack() async throws {
        let (store, folders) = try await compared()
        defer { store.closeDown() }
        let before = try all(right)
        folders.select("f:src/a.txt")
        folders.pickedIDs = ["f:src/a.txt", "f:src/new.txt", "f:other.txt"]
        try choose(store, "f:src/a.txt", "Replace Right with Left (2 Files)…")
        let dialog = try XCTUnwrap(store.dialog)
        XCTAssertEqual([dialog.title, dialog.confirmTitle], ["Replace a file on the right with the one on the left?", "Replace"])
        XCTAssertEqual(dialog.style, .destructive)
        XCTAssertTrue(dialog.message.contains("/right") && dialog.message.contains("One of the files") && dialog.message.contains("Trash"), dialog.message)
        XCTAssertEqual(dialog.items.map(\.title), ["a.txt", "new.txt"])
        XCTAssertEqual(dialog.items.map(\.kind), [.modified, .added])
        store.answerDialog(confirmed: false)
        XCTAssertFalse(store.isApplyingEdit)
        XCTAssertEqual(try all(right), before, "nothing before that")

        try choose(store, "f:src/a.txt", "Replace Right with Left (2 Files)…")
        agree(store)
        XCTAssertEqual(store.overwriting?.total, 2)
        XCTAssertTrue(menu(store, folders.files(under: "f:src/b.txt")).allSatisfy { ($0 as? ClosureMenuItem)?.enabledWhen?() == false }, "one at a time")
        try await waitFor("the copies") { settled(store) }
        XCTAssertEqual(try all(right), ["same.txt": "=", "src/a.txt": "left a\n", "src/b.txt": "right b\n", "src/new.txt": "only left\n", "other.txt": "only right\n"])
        XCTAssertNil(try all(left)["other.txt"])
        XCTAssertEqual(folders.outcome?.changes.map(\.path), ["other.txt", "src/b.txt"])
        XCTAssertEqual(folders.outcome?.same, 3)
        XCTAssertEqual(folders.selectedID, "f:other.txt")
        XCTAssertEqual(folders.pickedIDs, ["f:other.txt"])
        XCTAssertEqual(store.viewer.request?.path, "other.txt", "the next one is on screen")
        XCTAssertEqual(store.toast, "On the right, 1 replaced and 1 new")

        store.undoEdit()
        try await waitFor("the undoing") { settled(store) }
        XCTAssertEqual(try all(right), before)
        XCTAssertEqual(folders.outcome?.changes.map(\.path), ["other.txt", "src/a.txt", "src/b.txt", "src/new.txt"])
    }

    /// Other folders are compared by the time the files are copied.
    func testAListOfOtherFoldersStaysWhole() async throws {
        let (store, folders) = try await compared()
        defer { store.closeDown() }
        let third = folder.appendingPathComponent("third"), bin = bin
        try write(third, ["src/a.txt": "third a\n"])
        let gate = DispatchSemaphore(value: 0)
        try choose(store, "f:src/a.txt", "Replace Right with Left…")
        agree(store) { url in
            gate.wait()
            return try bin(url)
        }
        store.setComparedFolder(third, .right)
        try await waitFor("the other comparison") { folders.outcome != nil && !folders.isComparing }
        gate.signal()
        try await waitFor("the copy") { settled(store) }
        XCTAssertEqual(try all(right)["src/a.txt"], "left a\n")
        XCTAssertEqual(folders.outcome?.changes.contains { $0.path == "src/a.txt" }, true)
    }

    func testNewFilesAloneAreCopiedWithoutAWordOfReplacing() async throws {
        let (store, _) = try await compared()
        defer { store.closeDown() }
        try choose(store, "g:right", "Copy to the Left…")
        let dialog = try XCTUnwrap(store.dialog)
        XCTAssertEqual([dialog.title, dialog.confirmTitle], ["Copy “other.txt” to the left?", "Copy"])
        XCTAssertEqual(dialog.style, .info)
        XCTAssertFalse(dialog.message.contains("Trash"))
        agree(store)
        try await waitFor("the copy") { settled(store) }
        XCTAssertEqual(try all(left)["other.txt"], "only right\n")
        XCTAssertEqual(store.toast, "Copied other.txt to the left")
    }

    func testWhatCouldNotBeCopiedIsNamedAndNothingGoesWithoutATrashUnasked() async throws {
        let (store, folders) = try await compared()
        defer { store.closeDown() }
        try write(right, ["src/new.txt": "made meanwhile"])
        folders.pickedIDs = ["f:src/a.txt", "f:src/new.txt"]
        try choose(store, "f:src/a.txt", "Replace Right with Left (2 Files)…")
        agree(store, trash: noBin)
        try await waitFor("the end") { settled(store) }
        XCTAssertEqual(store.dialog?.title, "“new.txt” was not copied")
        XCTAssertEqual(folders.outcome?.changes.count, 4)
        XCTAssertFalse(store.canUndoEdit)
        store.answerDialog(confirmed: true)
        XCTAssertEqual(store.dialog?.title, "“a.txt” could not be moved to the Trash")
        XCTAssertEqual(store.dialog?.output, "there is no Trash here")
        XCTAssertEqual(try all(right)["src/a.txt"], "right a\n")
        agree(store, trash: noBin)
        try await waitFor("the copy") { settled(store) }
        XCTAssertEqual(try all(right)["src/a.txt"], "left a\n")
        XCTAssertNil(store.dialog)
        store.undoEdit()
        try await waitFor("the undoing") { settled(store) }
        XCTAssertEqual(try all(right)["src/a.txt"], "right a\n")
    }

    func testClosingWaitsForTheFiles() async throws {
        let (store, _) = try await compared()
        defer { store.closeDown() }
        try choose(store, "g:differ", "Replace Right with Left (2 Files)…")
        agree(store)
        XCTAssertTrue(store.isOverwriting)
        var goesOn: Bool?
        store.waitForOverwriting("later") { goesOn = $0 }
        XCTAssertNil(goesOn, "not in the middle of it")
        try await waitFor("the end") { goesOn != nil }
        XCTAssertEqual(goesOn, true)
        XCTAssertFalse(store.isOverwriting)
        XCTAssertEqual(try all(right)["src/b.txt"], "left b\n")
    }

    // MARK: Two files

    private func open(_ files: URL...) async throws -> (AppStore, CodeCanvasView) {
        let store = AppStore(comparesTexts: true)
        store.bootstrap()
        let container = CodeScrollContainer(frame: NSRect(x: 0, y: 0, width: 1000, height: 500))
        let window = NSWindow(contentRect: container.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = container
        self.window = window
        store.viewer.attach(container)
        store.readTexts(zip(files, [Side.left, .right]).map { ($0, $1) })
        try await waitFor("both files") { store.viewer.focusedHunk == 0 }
        return (store, container.canvas)
    }

    private func text(_ store: AppStore, _ side: Side) -> String { store.viewer.document?.buffer(side).lines.joined(separator: "\n") ?? "nil" }

    func testOfTwoFilesEitherCanBeReplaced() async throws {
        try write(folder, ["old.txt": "one\ntwo\n", "new.txt": "one\n2\n"])
        let new = folder.appendingPathComponent("new.txt")
        let (store, _) = try await open(folder.appendingPathComponent("old.txt"), new)
        defer { store.closeDown() }
        XCTAssertFalse(store.undoesOverwriting)
        XCTAssertEqual(store.textContextMenu().items.suffix(2).map(\.title), ["Replace Right with Left…", "Replace Left with Right…"])
        store.askToOverwriteFile(.right)
        XCTAssertEqual(store.dialog?.title, "Replace “new.txt” on the right with “old.txt”?")
        agree(store)
        try await waitFor("the file read again") { text(store, .right) == "one\ntwo\n" }
        XCTAssertEqual(try String(contentsOf: new, encoding: .utf8), "one\ntwo\n")
        XCTAssertEqual(store.toast, "Replaced new.txt on the right")
        XCTAssertTrue(store.undoesOverwriting, "that comes before undoing in the text")
        store.undoEdit()
        try await waitFor("the old text") { text(store, .right) == "one\n2\n" }
        XCTAssertEqual(try String(contentsOf: new, encoding: .utf8), "one\n2\n")
        XCTAssertFalse(store.undoesOverwriting)
    }

    func testTypingOverAFileIsNotWhatIsCopied() async throws {
        try write(folder, ["a/x.txt": "one\n", "b/x.txt": "two\n"])
        let a = folder.appendingPathComponent("a/x.txt")
        let (store, canvas) = try await open(a, folder.appendingPathComponent("b/x.txt"))
        defer { store.closeDown() }
        for side in [Side.left, .right] {
            canvas.takeSide(side)
            canvas.placeCaret(line: 0)
            canvas.insertText("typed ", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        store.askToOverwriteFile(.left)
        XCTAssertEqual(store.dialog?.title, "Replace “x.txt” on the left with the one on the right?")
        XCTAssertTrue(store.dialog?.message.contains("typed on the right is not saved") == true, store.dialog?.message ?? "")
        agree(store)
        try await waitFor("the file read again") { text(store, .left) == "two\n" }
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "two\n")
        XCTAssertEqual(text(store, .right), "typed two\n")
        XCTAssertFalse(store.undoesOverwriting, "⌘Z is for what was typed")
        canvas.takeSide(.left)
        canvas.undoTyping()
        XCTAssertEqual(text(store, .left), "typed one\n")
    }

    /// The file a link leads to is what is shown, and what is replaced: the link stays one.
    func testALinkStaysALink() async throws {
        try write(folder, ["left/x.txt": "one\n", "elsewhere/real.txt": "two\n"])
        let link = right.appendingPathComponent("x.txt"), real = folder.appendingPathComponent("elsewhere/real.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let (store, _) = try await open(left.appendingPathComponent("x.txt"), link)
        defer { store.closeDown() }
        store.askToOverwriteFile(.right)
        XCTAssertEqual(store.dialog?.title, "Replace “real.txt” on the right with “x.txt”?")
        agree(store)
        try await waitFor("the file read again") { text(store, .right) == "one\n" }
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "one\n")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
    }

    func testAServersFileReplacesOneHereButIsNotReplaced() async throws {
        let launcher = SSH.launcher
        SSH.launcher = { _, _ in ("/bin/sh", ["-c", "exec /bin/sh"]) }
        defer { SSH.launcher = launcher }
        try write(folder, ["here.yml": "a: 1\n", "there.yml": "a: 2\n"])
        let here = folder.appendingPathComponent("here.yml")
        let target = SSHTarget(user: "me", host: "stand-in-replaced", port: nil)
        let (store, _) = try await open(here, URL.ssh(target, path: folder.appendingPathComponent("there.yml").path))
        defer { store.closeDown() }
        XCTAssertTrue(store.canOverwriteFile(.left))
        XCTAssertFalse(store.canOverwriteFile(.right))
        store.askToOverwriteFile(.right)
        XCTAssertNil(store.dialog)
        store.askToOverwriteFile(.left)
        agree(store)
        try await waitFor("the file read again") { text(store, .left) == "a: 2\n" }
        XCTAssertEqual(try String(contentsOf: here, encoding: .utf8), "a: 2\n")
    }
}
