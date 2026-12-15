import AppKit
import Observation
import UniformTypeIdentifiers

/// A theme file in the themes folder.
struct CustomTheme: Equatable, Identifiable {
    /// What Settings keeps: `custom:` and the file's name.
    let key: String
    let spec: ThemeSpec
    var name: String { spec.name }
    var id: String { key }
}

/// Combines independently selected light and dark palettes for all renderers and JSON export.
@MainActor
@Observable
final class ThemeLibrary {
    static let shared = ThemeLibrary(key: Settings.shared.lightScheme, dark: Settings.shared.darkScheme, folder: defaultFolder)

    /// Settings' scheme key for a theme file: this and the file's name without `.json`.
    nonisolated static let customPrefix = "custom:"

    nonisolated static var defaultFolder: URL {
        #if DEBUG || DIF_HOOKS
        // Test runs keep their themes away from the real ones.
        if let folder = ProcessInfo.processInfo.environment["DIF_THEMES_DIR"] { return URL(fileURLWithPath: folder, isDirectory: true) }
        #endif
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("DiffCode/Themes", isDirectory: true)
    }

    let folder: URL
    /// The selected keys survive missing or unreadable files.
    private(set) var lightKey: String
    private(set) var darkKey: String
    private(set) var spec: ThemeSpec
    /// Counts the changes of `spec`: views that keep colours of their own compare it with the one theirs came from.
    private(set) var revision = 0
    private(set) var chrome: ChromeColors
    /// The theme files in the folder that read, by name, as of the last look (`refreshCustomThemes`).
    private(set) var customThemes: [CustomTheme] = []

    @ObservationIgnored private var canvasThemes: [Bool: CanvasTheme] = [:]
    // Retain the last good colours while a selected file is being edited or is missing.
    private var selected: [String: ThemeSpec] = [:]

    init(key: String, dark: String? = nil, folder: URL) {
        self.folder = folder
        lightKey = key
        darkKey = dark ?? key
        spec = BuiltinThemes.standard
        chrome = ChromeColors(BuiltinThemes.standard)
        customThemes = Self.customThemes(in: folder)
        spec = resolve()
        chrome = ChromeColors(spec)
    }

    func preview(_ key: String) -> ThemeSpec {
        if let spec = BuiltinThemes.spec(key) { return spec }
        if let spec = customThemes.first(where: { $0.key == key })?.spec ?? selected[key] { return spec }
        var fallback = BuiltinThemes.standard
        if key.hasPrefix(Self.customPrefix) { fallback.name = String(key.dropFirst(Self.customPrefix.count)) }
        return fallback
    }

    private func resolve() -> ThemeSpec {
        let light = preview(lightKey)
        let dark = darkKey == lightKey ? light : preview(darkKey)
        selected = [lightKey: light]
        selected[darkKey] = dark
        if lightKey == darkKey { return light }
        return ThemeSpec(name: "\(light.name) Light + \(dark.name) Dark", light: light.light, dark: dark.dark)
    }

    func use(_ key: String, dark: String? = nil) {
        lightKey = key
        darkKey = dark ?? key
        apply(resolve())
    }

    @discardableResult
    func reloadIfChanged() -> Bool {
        let before = revision
        refreshCustomThemes()
        return before != revision
    }

    private func refreshCustomThemes() {
        let themes = Self.customThemes(in: folder)
        guard themes != customThemes else { return }
        customThemes = themes
        apply(resolve())
    }

    /// The canvas colours of the scheme's light or dark side, made once per change.
    func canvasTheme(dark: Bool) -> CanvasTheme {
        if let theme = canvasThemes[dark] { return theme }
        let theme = CanvasTheme(spec.side(dark: dark), dark: dark, revision: revision)
        canvasThemes[dark] = theme
        return theme
    }

    private func apply(_ spec: ThemeSpec) {
        guard spec != self.spec else { return }
        self.spec = spec
        chrome = ChromeColors(spec)
        revision += 1
        canvasThemes = [:]
        NotificationCenter.default.post(name: .difSchemeChanged, object: nil)
    }

    // MARK: Import and export

    /// Copies a theme file into the themes folder, as it is. A theme of the same name there is replaced: importing a
    /// theme again after editing it is how a change gets in. Returns the key it goes by, its name, and whether one was
    /// replaced; the error says what is wrong with the file.
    func importTheme(from source: URL) throws -> (key: String, name: String, replaced: Bool) {
        let data: Data
        do {
            data = try Data(contentsOf: source)
        } catch {
            throw ThemeFileError(message: L("Couldn't read the file: \(error.localizedDescription)", "无法读取文件：\(error.localizedDescription)"))
        }
        let file = try ThemeFile.read(try Self.text(data))
        let name = file.name ?? source.deletingPathExtension().lastPathComponent
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = ThemeFile.fileStem(name)
        let target = folder.appendingPathComponent(stem + ".json")
        let same = source.standardizedFileURL.resolvingSymlinksInPath() == target.standardizedFileURL.resolvingSymlinksInPath()
        let replaced = fm.fileExists(atPath: target.path) && !same
        if !same { try data.write(to: target, options: .atomic) }
        refreshCustomThemes()
        return (Self.customPrefix + stem, name, replaced)
    }

    /// Writes the scheme in use with every colour, light and dark: a starting point for one's own. A name without an
    /// extension gets `.json`. Returns where it went.
    func exportCurrent(to url: URL) throws -> URL {
        let target = url.pathExtension.isEmpty ? url.appendingPathExtension("json") : url
        try Data(ThemeFile.write(spec).utf8).write(to: target, options: .atomic)
        return target
    }

    func showFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    // MARK: Files

    /// A theme file, its colours filled in; named after the file when it has no name of its own.
    nonisolated static func read(_ url: URL) throws -> ThemeSpec {
        try ThemeFile.read(text(try Data(contentsOf: url))).resolve(fallbackName: url.deletingPathExtension().lastPathComponent)
    }

    /// The theme files in `folder` that read, by name.
    nonisolated static func customThemes(in folder: URL) -> [CustomTheme] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .compactMap { url in
                guard let spec = try? read(url) else { return nil }
                return CustomTheme(key: customPrefix + url.deletingPathExtension().lastPathComponent, spec: spec)
            }
            .sorted { ($0.name.lowercased(), $0.key) < ($1.name.lowercased(), $1.key) }
    }

    private nonisolated static func text(_ data: Data) throws -> String {
        guard let text = String(data: data, encoding: .utf8) else {
            throw ThemeFileError(message: L("Couldn't read the file: it isn't UTF-8 text.", "无法读取文件：它不是 UTF-8 文本。"))
        }
        return text
    }
}

extension AppStore {
    func presentImportTheme() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.prompt = L("Import", "导入")
        panel.message = L("Choose a DiffCode theme file.", "选择一个 DiffCode 主题文件。")
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .OK, let url = panel.url { self?.importTheme(from: url) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }

    /// Copies a theme file into the themes folder and draws in it, or says what is wrong with it.
    func importTheme(from url: URL) {
        do {
            let imported = try ThemeLibrary.shared.importTheme(from: url)
            showToast(imported.replaced ? L("Updated the theme “\(imported.name)”", "已更新主题“\(imported.name)”")
                                        : L("Imported the theme “\(imported.name)”", "已导入主题“\(imported.name)”"))
        } catch {
            showFailure(L("Couldn't import the theme", "无法导入主题"), error)
        }
    }

    func presentExportTheme() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = ThemeFile.fileStem(ThemeLibrary.shared.spec.name) + ".json"
        panel.prompt = L("Export", "导出")
        panel.message = L("Edit the file in any text editor, then import it to use your colors.",
                          "可以用任意文本编辑器修改这个文件，再导入就能用上你的配色。")
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .OK, let url = panel.url { self?.exportTheme(to: url) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }

    func exportTheme(to url: URL) {
        do {
            let written = try ThemeLibrary.shared.exportCurrent(to: url)
            showToast(L("Exported the theme to \(written.lastPathComponent)", "已把主题导出到 \(written.lastPathComponent)"))
        } catch {
            showFailure(L("Couldn't export the theme", "无法导出主题"), error)
        }
    }

    func showThemesFolder() {
        ThemeLibrary.shared.showFolder()
    }
}
