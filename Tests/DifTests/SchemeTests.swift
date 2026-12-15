import AppKit
import XCTest
@testable import DifKit

/// The colour schemes Settings offers, each with a light and a dark side: DiffCode's own, Solarized and Dracula built in
/// (from `themes/`), and theme files (#26).
@MainActor
final class SchemeTests: XCTestCase {
    /// Notifications are posted on the main thread here, so a plain counter is enough.
    private final class Counter: @unchecked Sendable { var count = 0 }

    private static func rgb(_ color: CGColor) -> UInt32 {
        let srgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)!
        let c = srgb.components!
        return UInt32((c[0] * 255).rounded()) << 16 | UInt32((c[1] * 255).rounded()) << 8 | UInt32((c[2] * 255).rounded())
    }

    private func rgb(_ color: NSColor, dark: Bool) -> UInt32 {
        var value: UInt32 = 0
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance { value = Self.rgb(color.cgColor) }
        return value
    }

    func testEachSchemeHasALightAndADarkSide() throws {
        let standard = ChromeColors(BuiltinThemes.standard)
        let solarizedSpec = try XCTUnwrap(BuiltinThemes.spec("solarized"))
        let solarized = ChromeColors(solarizedSpec)
        XCTAssertEqual(rgb(standard.window, dark: false), 0xFFFFFF)
        XCTAssertEqual(rgb(standard.window, dark: true), 0x1E1F22)
        XCTAssertEqual(rgb(solarized.window, dark: false), 0xFDF6E3, "base3")
        XCTAssertEqual(rgb(solarized.window, dark: true), 0x002B36, "base03")
        XCTAssertEqual(rgb(solarized.sidebar, dark: false), 0xEEE8D5, "base2")
        XCTAssertEqual(rgb(solarized.accent, dark: true), 0x268BD2)
        XCTAssertEqual(rgb(solarized.status(.modified), dark: false), 0x268BD2)
        XCTAssertEqual(rgb(solarized.status(nil), dark: false), rgb(solarized.textPrimary, dark: false))

        for key in BuiltinThemes.keys {
            let spec = try XCTUnwrap(BuiltinThemes.spec(key))
            for dark in [false, true] {
                let theme = CanvasTheme(spec.side(dark: dark), dark: dark, revision: 7)
                XCTAssertEqual(theme.revision, 7)
                XCTAssertEqual(theme.isDark, dark)
                XCTAssertEqual(Self.rgb(theme.background), rgb(ChromeColors(spec).window, dark: dark), "the diff sits on the window's colour")
                XCTAssertEqual(Self.rgb(theme.accent), rgb(ChromeColors(spec).accent, dark: dark))
                XCTAssertEqual(theme.syntax.count, 10)
            }
        }
        let solarizedLight = CanvasTheme(solarizedSpec.light, dark: false, revision: 0)
        let solarizedDark = CanvasTheme(solarizedSpec.dark, dark: true, revision: 0)
        XCTAssertEqual(Self.rgb(solarizedLight.text), 0x657B83, "base00")
        XCTAssertEqual(Self.rgb(solarizedDark.text), 0x839496, "base0")
        XCTAssertEqual(Self.rgb(solarizedLight.syntax[1]), 0x859900, "keywords are green")
        XCTAssertEqual(Self.rgb(CanvasTheme(BuiltinThemes.standard.light, dark: false, revision: 0).removedMark), 0xE5534B)
        XCTAssertEqual(TerminalTheme(solarizedSpec.light).ansi, TerminalTheme(solarizedSpec.dark).ansi)
        XCTAssertEqual(TerminalTheme(solarizedSpec.light).background, 0xFDF6E3)
        XCTAssertEqual(TerminalTheme(solarizedSpec.dark).background, 0x002B36)
        XCTAssertEqual(TerminalTheme(BuiltinThemes.standard.dark).ansi.count, 16)

        // Dracula's light purple takes dark text and ticks; Alucard's dark purple light ones. DiffCode's own: white.
        let dracula = try XCTUnwrap(BuiltinThemes.spec("dracula"))
        XCTAssertEqual(rgb(ChromeColors(dracula).onAccent, dark: true), 0x282A36)
        XCTAssertEqual(rgb(ChromeColors(dracula).onAccent, dark: false), 0xFFFBEB)
        XCTAssertEqual(Self.rgb(CanvasTheme(dracula.dark, dark: true, revision: 0).onAccent), 0x282A36)
        XCTAssertEqual(rgb(standard.onAccent, dark: true), 0xFFFFFF)
        XCTAssertEqual(rgb(ChromeColors(dracula).lanes[0], dark: true), 0xBD93F9, "lanes have two sides too")
        XCTAssertEqual(rgb(ChromeColors(dracula).lanes[0], dark: false), 0x644AC9)
        XCTAssertEqual(TerminalTheme(dracula.dark).background, 0x282A36)
    }

    func testLegacyChoiceAndPartialMigration() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("solarized", forKey: "colorScheme")
        let legacy = Settings(defaults: defaults)
        XCTAssertEqual(legacy.lightScheme, "solarized")
        XCTAssertEqual(legacy.darkScheme, "solarized")
        defaults.set("dracula", forKey: "darkColorScheme")
        let migrated = Settings(defaults: defaults)
        migrated.save()
        defaults.removeObject(forKey: "colorScheme")
        for mode in Settings.Appearance.allCases {
            migrated.appearance = mode
            migrated.save()
            let restored = Settings(defaults: defaults)
            XCTAssertEqual(restored.lightScheme, "solarized")
            XCTAssertEqual(restored.darkScheme, "dracula")
        }
    }

    /// Picking a scheme is saved, announced once, and reaches the terminals and the commit graph.
    func testChoosingASchemeIsSavedAndReachesTerminalsAndTheGraph() {
        let settings = Settings.shared
        let defaults = UserDefaults.standard
        let saved = defaults.persistentDomain(forName: Settings.domain)
        let before = (settings.lightScheme, settings.darkScheme)
        let heard = Counter()
        let observer = NotificationCenter.default.addObserver(forName: .difSchemeChanged, object: nil, queue: nil) { _ in heard.count += 1 }
        defer {
            NotificationCenter.default.removeObserver(observer)
            settings.chooseScheme(before.0, dark: false)
            settings.chooseScheme(before.1, dark: true)
            if let saved { defaults.setPersistentDomain(saved, forName: Settings.domain) } else { defaults.removePersistentDomain(forName: Settings.domain) }
        }

        settings.chooseScheme("default")
        heard.count = 0
        let revision = ThemeLibrary.shared.revision
        settings.chooseScheme("solarized")
        XCTAssertEqual(settings.lightScheme, "solarized")
        XCTAssertEqual(defaults.string(forKey: "darkColorScheme"), "solarized")
        XCTAssertEqual(heard.count, 1)
        XCTAssertEqual(ThemeLibrary.shared.revision, revision + 1)
        settings.chooseScheme("solarized")
        XCTAssertEqual(heard.count, 1, "the same pick again changes nothing")
        XCTAssertEqual(TerminalTheme.current(for: NSAppearance(named: .aqua)!).background, 0xFDF6E3)
        XCTAssertEqual(TerminalTheme.current(for: NSAppearance(named: .darkAqua)!).background, 0x002B36)
        XCTAssertEqual(rgb(GraphLanes.color(0), dark: false), 0x268BD2)
        XCTAssertEqual(rgb(Palette.window, dark: false), 0xFDF6E3)
        XCTAssertEqual(Self.rgb(ThemeLibrary.shared.canvasTheme(dark: true).background), 0x002B36)

        settings.chooseScheme("dracula", dark: true)
        XCTAssertEqual(defaults.string(forKey: "lightColorScheme"), "solarized")
        XCTAssertEqual(TerminalTheme.current(for: NSAppearance(named: .aqua)!).background, 0xFDF6E3)
        XCTAssertEqual(rgb(Palette.window, dark: false), 0xFDF6E3)
        XCTAssertEqual(defaults.string(forKey: "darkColorScheme"), "dracula")
        XCTAssertEqual(heard.count, 2)
        XCTAssertEqual(rgb(GraphLanes.color(0), dark: true), 0xBD93F9)
        XCTAssertEqual(rgb(Palette.onAccent, dark: true), 0x282A36)

        settings.chooseScheme("default")
        XCTAssertEqual(defaults.string(forKey: "darkColorScheme"), "default")
        XCTAssertEqual(heard.count, 3)
        XCTAssertEqual(TerminalTheme.current(for: NSAppearance(named: .aqua)!).background, 0xFFFFFF)
        XCTAssertEqual(rgb(GraphLanes.color(0), dark: false), 0x5C92F7)
    }
}
