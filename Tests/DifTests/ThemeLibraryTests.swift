import XCTest
@testable import DifKit

/// The colour scheme in use and the themes folder (#26): importing copies a file in, exporting writes the whole scheme
/// out, and a theme file edited in place is read again.
@MainActor
final class ThemeLibraryTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var folder: URL { root.appendingPathComponent("Themes") }

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("dif-themes-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? fm.removeItem(at: root)
    }

    private func write(_ text: String, to name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? root).appendingPathComponent(name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    func testABuiltInSchemeIsPickedByItsKey() throws {
        let library = ThemeLibrary(key: "default", folder: folder)
        XCTAssertEqual(library.spec, BuiltinThemes.standard)
        library.use("dracula")
        XCTAssertEqual(library.spec, BuiltinThemes.spec("dracula"))
        XCTAssertEqual(library.lightKey, "dracula")
        // Unknown, or a theme file that is gone: the default colours, the choice kept.
        let unknown = ThemeLibrary(key: "monokai", folder: folder)
        XCTAssertEqual(unknown.lightKey, "monokai")
        XCTAssertEqual(unknown.spec, BuiltinThemes.standard)
        let gone = ThemeLibrary(key: "custom:Gone", folder: folder)
        XCTAssertEqual(gone.spec.name, "Gone", "shown by its name")
        XCTAssertEqual(gone.spec.light, BuiltinThemes.standard.light)
        XCTAssertEqual(gone.spec.dark, BuiltinThemes.standard.dark)
    }

    func testAnImportedThemeIsCopiedIntoTheThemesFolderAndUsed() throws {
        let library = ThemeLibrary(key: "default", folder: folder)
        let text = "{\"name\": \"Night: Owl\", \"base\": \"dracula\", \"dark\": {\"ui.accent\": \"#82AAFF\"}}"
        let source = try write(text, to: "Downloads/download.json")
        let imported = try library.importTheme(from: source)
        XCTAssertEqual(imported.key, "custom:Night- Owl")
        XCTAssertEqual(imported.name, "Night: Owl")
        XCTAssertFalse(imported.replaced)
        let copied = folder.appendingPathComponent("Night- Owl.json")
        XCTAssertEqual(try String(contentsOf: copied, encoding: .utf8), text, "copied as it is")
        XCTAssertEqual(library.customThemes.map(\.key), [imported.key])
        XCTAssertEqual(library.spec, BuiltinThemes.standard)

        library.use(imported.key)
        let dracula = try XCTUnwrap(BuiltinThemes.spec("dracula"))
        XCTAssertEqual(library.spec.name, "Night: Owl")
        XCTAssertEqual(library.spec.dark[.accent], 0x82AAFFFF)
        XCTAssertEqual(library.spec.dark[.window], dracula.dark[.window])
        XCTAssertEqual(library.spec.light, dracula.light)

        // The file that is already there: nothing to replace.
        XCTAssertFalse(try library.importTheme(from: copied).replaced)
        // Edited elsewhere and imported again: replaces the copy, and is read again when picked.
        let edited = try write(text.replacingOccurrences(of: "#82AAFF", with: "#C792EA"), to: "Downloads/edited.json")
        let again = try library.importTheme(from: edited)
        XCTAssertTrue(again.replaced)
        library.use(again.key)
        XCTAssertEqual(library.spec.dark[.accent], 0xC792EAFF)
        XCTAssertEqual(library.customThemes.count, 1)
    }

    func testABrokenFileIsRefusedWithTheReason() throws {
        let library = ThemeLibrary(key: "default", folder: folder)
        let source = try write("{\"colors\": {\"editor.background\": \"#282A36\"}}", to: "vscode.json")
        XCTAssertThrowsError(try library.importTheme(from: source)) { error in
            XCTAssertTrue(error.localizedDescription.contains("DiffCode"), error.localizedDescription)
        }
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("vscode.json").path))
        XCTAssertThrowsError(try library.importTheme(from: root.appendingPathComponent("missing.json")))
        XCTAssertEqual(library.spec, BuiltinThemes.standard)
    }

    func testAnExportReadsBackAsTheSameScheme() throws {
        let library = ThemeLibrary(key: "solarized", folder: folder)
        let written = try library.exportCurrent(to: root.appendingPathComponent("Mine"))
        XCTAssertEqual(written.lastPathComponent, "Mine.json")
        XCTAssertEqual(try ThemeLibrary.read(written), BuiltinThemes.spec("solarized"))
        XCTAssertEqual(try library.exportCurrent(to: root.appendingPathComponent("Other.theme")).lastPathComponent, "Other.theme")
    }

    func testMixedExportAndRecoveryOfOneSide() throws {
        let text = ##"{"name":"Night","base":"dracula","dark":{"ui.window":"#282A36"}}"##
        let file = try write(text, to: "Night.json", in: folder)
        let library = ThemeLibrary(key: "solarized", dark: "custom:Night", folder: folder)
        let mixed = library.spec
        XCTAssertEqual(mixed.name, "Solarized Light + Night Dark")
        XCTAssertEqual(mixed.light, BuiltinThemes.spec("solarized")?.light)
        XCTAssertEqual(mixed.dark, BuiltinThemes.spec("dracula")?.dark)
        let exported = try library.exportCurrent(to: root.appendingPathComponent("Mix.json"))
        XCTAssertEqual(try ThemeLibrary.read(exported), mixed)
        try fm.removeItem(at: file)
        library.reloadIfChanged()
        XCTAssertEqual(library.spec, mixed)
        let restarted = ThemeLibrary(key: "solarized", dark: "custom:Night", folder: folder)
        XCTAssertEqual(restarted.spec.dark, BuiltinThemes.standard.dark)
        XCTAssertEqual(restarted.spec.light, mixed.light)
        _ = try write(text, to: "Night.json", in: folder)
        XCTAssertTrue(restarted.reloadIfChanged())
        XCTAssertEqual(restarted.spec, mixed)
    }

    func testTheFolderListsTheFilesThatRead() throws {
        _ = try write("{\"name\": \"b theme\", \"dark\": {\"ui.window\": \"#111\"}}", to: "b.json", in: folder)
        _ = try write("{\"dark\": {\"ui.window\": \"#222\"}}", to: "A.json", in: folder)
        _ = try write("{\"dark\": {", to: "broken.json", in: folder)
        _ = try write("{\"dark\": {\"ui.window\": \"#333\"}}", to: "notes.txt", in: folder)
        let listed = ThemeLibrary.customThemes(in: folder)
        XCTAssertEqual(listed.map(\.key), ["custom:A", "custom:b"])
        XCTAssertEqual(listed.map(\.name), ["A", "b theme"])
        XCTAssertEqual(ThemeLibrary.customThemes(in: root.appendingPathComponent("nowhere")), [])
    }

    func testAnEditedThemeFileShowsItsNewColors() throws {
        let file = try write("{\"dark\": {\"ui.window\": \"#101010\"}}", to: "Mine.json", in: folder)
        let library = ThemeLibrary(key: "custom:Mine", folder: folder)
        XCTAssertEqual(library.spec.name, "Mine")
        XCTAssertEqual(library.spec.dark[.window], 0x101010FF)
        let revision = library.revision
        XCTAssertEqual(library.canvasTheme(dark: true).revision, revision)
        XCTAssertFalse(library.reloadIfChanged(), "nothing changed")

        _ = try write("{\"dark\": {\"ui.window\": \"#202020\"}}", to: "Mine.json", in: folder)
        // A file system that keeps whole seconds: make the change visible.
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: file.path)
        XCTAssertTrue(library.reloadIfChanged())
        XCTAssertEqual(library.spec.dark[.window], 0x202020FF)
        XCTAssertEqual(library.revision, revision + 1)
        XCTAssertEqual(library.canvasTheme(dark: true).revision, revision + 1, "canvases make their colours again")

        // Broken while being edited: the colours stay.
        _ = try write("{\"dark\": {", to: "Mine.json", in: folder)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: file.path)
        XCTAssertFalse(library.reloadIfChanged())
        XCTAssertEqual(library.spec.dark[.window], 0x202020FF)
    }
}
