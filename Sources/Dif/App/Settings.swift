import AppKit
import Observation

/// User preferences, persisted in UserDefaults.
@MainActor
@Observable
final class Settings {
    static let shared = Settings()

    static let uiFontRange: ClosedRange<Double> = 11...17
    static let terminalFontRange: ClosedRange<Double> = 9...24
    /// The sidebar holds the project list and the file tree, so it may grow wider than a plain source list.
    static let sidebarRange: ClosedRange<Double> = 200...480
    /// The commit message box, including its button row; dragged by the line above it.
    static let commitBoxRange: ClosedRange<Double> = 96...640
    static let foldContextRange: ClosedRange<Int> = 0...20

    /// What stands for a commit's author in the Log and the Git graph (#82).
    enum AuthorAvatars: String, CaseIterable {
        /// Their name alone.
        case off
        /// A letter in a circle, coloured by the name.
        case letters
        /// GitHub's picture for the commit email, for a repository on github.com; else the letter.
        case github

        var title: String {
            switch self {
            case .off: return L("Off", "不显示")
            case .letters: return L("Initials", "首字母")
            case .github: return L("GitHub", "GitHub 头像")
            }
        }
    }

    enum Appearance: String, CaseIterable {
        case system, light, dark

        var title: String {
            switch self {
            case .system: return L("System", "跟随系统")
            case .light: return L("Light", "浅色")
            case .dark: return L("Dark", "深色")
            }
        }
    }

    /// The app's own defaults domain: its bundle identifier, or the executable's name for a bare build.
    nonisolated static let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName

    /// The interface language. It is kept where macOS keeps an app's own language, `AppleLanguages` in the app's
    /// defaults (System Settings ▸ General ▸ Language & Region ▸ Applications writes the same key), so what macOS
    /// and Sparkle draw follows it too. The interface reads it once, at launch: a change shows after a restart.
    enum Language: String, CaseIterable {
        case system, english, chinese

        static let key = "AppleLanguages"

        /// Language names are written in their own language, so people find theirs whatever the interface shows.
        var title: String {
            switch self {
            case .system: return L("System", "跟随系统")
            case .english: return "English"
            case .chinese: return "简体中文"
            }
        }

        /// What the app's `AppleLanguages` holds for this choice; nothing means the system's languages apply.
        var appleLanguages: [String]? {
            switch self {
            case .system: return nil
            case .english: return ["en"]
            case .chinese: return ["zh-Hans"]
            }
        }

        /// The choice an app's own `AppleLanguages` stands for. DiffCode shows English for every language but
        /// Chinese, so that is what the others count as.
        init(appleLanguages: [String]?) {
            guard let first = appleLanguages?.first else {
                self = .system
                return
            }
            self = first.hasPrefix("zh") ? .chinese : .english
        }

        /// Whether the interface is in Chinese with this choice, given the system's own languages.
        func isChinese(system: [String]) -> Bool {
            switch self {
            case .system: return system.first?.hasPrefix("zh") ?? false
            case .english: return false
            case .chinese: return true
            }
        }

        /// The choice saved in the app's own domain. Not `defaults.object(forKey:)`, which falls back to the
        /// system's list and would make following the system look like a choice.
        static func stored(in defaults: UserDefaults = .standard, domain: String = Settings.domain) -> Language {
            Language(appleLanguages: defaults.persistentDomain(forName: domain)?[key] as? [String])
        }

        func store(in defaults: UserDefaults = .standard) {
            if let languages = appleLanguages {
                defaults.set(languages, forKey: Self.key)
            } else {
                defaults.removeObject(forKey: Self.key)
            }
        }

        /// The system's languages, leaving out the app's own choice.
        static var systemLanguages: [String] {
            CFPreferencesCopyAppValue(key as CFString, kCFPreferencesAnyApplication) as? [String] ?? []
        }
    }

    var appearance: Appearance
    var lightScheme: String
    var darkScheme: String
    /// The language chosen in Settings. What this launch shows is `Localization.isChinese`.
    var language: Language
    var fontSize: Double
    /// Size of interface text (lists, headers, popups). Everything in the chrome scales from this.
    var uiFontSize: Double
    var terminalFontSize: Double
    /// Font families picked for code and for terminals; nil is the default face (see `MonospaceFonts`).
    var codeFontFamily: String?
    var terminalFontFamily: String?
    var unified: Bool
    var ignoreWhitespace: Bool
    /// Soft-wrap long lines in the viewer instead of scrolling sideways.
    var wrapLines: Bool
    /// Holding the scroll past the end of a diff moves to the next or previous file; off, the scroll just stops there.
    var scrollIntoNextFile: Bool
    /// How a Markdown file is shown (#42): on its own, and as a diff. `MarkdownMode` raw values.
    var markdownFileView: String
    var markdownDiffView: String
    /// Whether rendered Markdown fetches the pictures it names on the web (#42); off, they show as their names.
    var markdownWebPictures: Bool
    /// Fold unchanged code in the viewer, leaving `foldContext` lines around each change (#22).
    var foldUnchanged: Bool
    var foldContext: Int
    var flatList: Bool
    var sidebarWidth: Double
    var listWidth: Double
    var terminalHeight: Double
    /// The lengths only some layouts have (#43): the terminals as a column on the right, the list above the viewer,
    /// and the sidebar over the list in one column.
    var terminalWidth: Double
    var listHeight: Double
    var sidebarHeight: Double
    var columnWidth: Double
    /// Which of the floor plans lays out the window (#43).
    var layout: WindowLayout.Preset
    /// What each window shows of the sidebar, the list and the viewer, as the last one left them: a new window
    /// starts the same, and each then keeps its own.
    var sidebarVisible: Bool
    var listVisible: Bool
    var viewerVisible: Bool
    /// The terminals were on screen when DiffCode last quit, so they come back with it (#40).
    var terminalVisible: Bool
    /// Every terminal tab open when DiffCode last quit, to open again (#88); nil: saved by a version without them.
    var terminalTabs: [SavedTerminalTab]?
    var commitBoxHeight: Double
    /// With the list across the top of the viewer (#43), the commit box stands at its right, this wide; and so do the
    /// selected commit's details in the Log.
    var commitBoxWidth: Double
    var logDetailsWidth: Double
    /// How tall the projects may grow above the file tree, as the user dragged it; nil is automatic.
    var projectsHeight: Double?
    /// The projects as a row of tabs along the top of the window rather than the list in the sidebar (#64).
    var projectTabs: Bool
    /// What stands for a commit's author in the Log and the Git graph (#82).
    var authorAvatars: AuthorAvatars
    /// How tall the selected commit's details are under the Log's commits, as the user dragged them; nil is the
    /// usual height.
    var logDetailsHeight: Double?
    /// The most a commit's message may take of those details, as the user dragged the line under it; nil shares them
    /// out by itself.
    var logMessageHeight: Double?
    /// Repository key → full ref name → explicit favorite choice (including unstarred defaults).
    var branchFavorites: [String: [String: Bool]] = [:]
    /// The Git graph dropdown over the whole window (its Maximize button).
    var gitGraphMaximized: Bool
    /// How wide the Git graph's branch list is, as the user dragged it; nil is the usual width.
    var gitGraphBranchesWidth: Double?
    /// The Git graph shows the selected commit's message and files on its right (#77).
    var gitGraphDetails: Bool
    /// How wide those details are, as the user dragged them; nil is the usual width.
    var gitGraphDetailsWidth: Double?
    /// How much of the side-by-side diff the left side takes, as the user dragged the line between them; nil is half.
    var diffSplit: Double?
    /// Keep the file tree's selection on whatever file the viewer is showing.
    var followFile: Bool
    /// The file tree lists files `.gitignore` leaves out as well (#24, #34).
    var showIgnoredFiles: Bool
    /// The Changes list is git's index, staged and unstaged, and Commit commits what is staged (#35); off, ticks
    /// pick what to commit and the index is left alone.
    var useStagingArea: Bool
    /// Commit and Push shows the push dialog before pushing (#62); off, it pushes to the upstream at once.
    var confirmCommitPush: Bool
    /// The code view's scroll bar drawn wide and strong, as VS Code draws it, so it is easy to find and to grab.
    var prominentScrollbars: Bool
    /// The editor F4 opens the file in, at the line; nil until one is chosen.
    var editor: ExternalEditor?
    /// The AI tool that writes commit messages and reviews commits (#35), a command line such as `claude -p`; nil
    /// until one is chosen.
    var aiCommand: String?
    /// The proxy git uses for remotes over HTTPS and SSH, such as http://127.0.0.1:7890 (#66); nil: git's own settings.
    var networkProxy: String?
    /// How often, in minutes, the remotes of every project are fetched while a window shows (#51); 0 never.
    var autoFetchMinutes: Int
    static let autoFetchChoices = [0, 5, 10, 30, 60]
    /// The user's own shortcuts (#74): a command and its keys as the keymap writes them ("⌥⌘J"), empty for none. Those
    /// not here are the defaults.
    var shortcuts: [String: String] = [:]

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // First launch is dark, as Android Studio's default theme is; a choice made in Settings is kept.
        appearance = Appearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .dark
        func scheme(_ key: String) -> String? {
            defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
        }
        let legacy = scheme("colorScheme") ?? "default"
        lightScheme = scheme("lightColorScheme") ?? legacy
        darkScheme = scheme("darkColorScheme") ?? legacy
        language = Language.stored(in: defaults)
        fontSize = defaults.object(forKey: "fontSize") as? Double ?? 12
        uiFontSize = min(Self.uiFontRange.upperBound, max(Self.uiFontRange.lowerBound, defaults.object(forKey: "uiFontSize") as? Double ?? 13))
        terminalFontSize = min(Self.terminalFontRange.upperBound,
                               max(Self.terminalFontRange.lowerBound, defaults.object(forKey: "terminalFontSize") as? Double ?? 12))
        codeFontFamily = defaults.string(forKey: "codeFontFamily").flatMap { $0.isEmpty ? nil : $0 }
        terminalFontFamily = defaults.string(forKey: "terminalFontFamily").flatMap { $0.isEmpty ? nil : $0 }
        unified = defaults.bool(forKey: "unified")
        ignoreWhitespace = defaults.bool(forKey: "ignoreWhitespace")
        wrapLines = defaults.bool(forKey: "wrapLines")
        scrollIntoNextFile = defaults.bool(forKey: "scrollIntoNextFile")
        markdownFileView = defaults.string(forKey: "markdownFileView") ?? "rendered"
        markdownDiffView = defaults.string(forKey: "markdownDiffView") ?? "source"
        markdownWebPictures = defaults.bool(forKey: "markdownWebPictures")
        foldUnchanged = defaults.bool(forKey: "foldUnchanged")
        foldContext = min(Self.foldContextRange.upperBound,
                          max(Self.foldContextRange.lowerBound, defaults.object(forKey: "foldContext") as? Int ?? 3))
        flatList = defaults.bool(forKey: "flatList")
        let sidebar = defaults.object(forKey: "sidebarWidth") as? Double ?? 240
        sidebarWidth = min(Self.sidebarRange.upperBound, max(Self.sidebarRange.lowerBound, sidebar))
        listWidth = defaults.object(forKey: "listWidth") as? Double ?? 300
        terminalHeight = defaults.object(forKey: "terminalHeight") as? Double ?? 280
        terminalWidth = defaults.object(forKey: "terminalWidth") as? Double ?? WindowLayout.SizeKey.terminalWidth.defaultValue
        listHeight = defaults.object(forKey: "listHeight") as? Double ?? WindowLayout.SizeKey.listHeight.defaultValue
        sidebarHeight = defaults.object(forKey: "sidebarHeight") as? Double ?? WindowLayout.SizeKey.sidebarHeight.defaultValue
        columnWidth = defaults.object(forKey: "columnWidth") as? Double ?? WindowLayout.SizeKey.columnWidth.defaultValue
        // Before the floor plans, the one choice was where the terminals ran (#38): full width is a plan of its own.
        layout = defaults.string(forKey: "layout").flatMap(WindowLayout.Preset.init(rawValue:))
            ?? (defaults.string(forKey: "terminalPlacement") == "fullWidth" ? .terminalBottom : .standard)
        sidebarVisible = defaults.object(forKey: "sidebarVisible") as? Bool ?? true
        listVisible = defaults.object(forKey: "listVisible") as? Bool ?? true
        viewerVisible = defaults.object(forKey: "viewerVisible") as? Bool ?? true
        terminalVisible = defaults.bool(forKey: "terminalVisible")
        commitBoxWidth = defaults.object(forKey: "commitBoxWidth") as? Double ?? 380
        logDetailsWidth = defaults.object(forKey: "logDetailsWidth") as? Double ?? 460
        commitBoxHeight = min(Self.commitBoxRange.upperBound,
                              max(Self.commitBoxRange.lowerBound, defaults.object(forKey: "commitBoxHeight") as? Double ?? 140))
        followFile = defaults.object(forKey: "followFile") as? Bool ?? false
        showIgnoredFiles = defaults.bool(forKey: "showIgnoredFiles")
        useStagingArea = defaults.bool(forKey: "useStagingArea")
        confirmCommitPush = defaults.object(forKey: "confirmCommitPush") as? Bool ?? true
        prominentScrollbars = defaults.bool(forKey: "prominentScrollbars")
        let autoFetch = defaults.object(forKey: "autoFetchMinutes") as? Int ?? 10
        autoFetchMinutes = Self.autoFetchChoices.contains(autoFetch) ? autoFetch : 10
        projectsHeight = (defaults.object(forKey: "projectsHeight") as? Double).map { max(0, $0) }
        projectTabs = defaults.bool(forKey: "projectTabs")
        authorAvatars = AuthorAvatars(rawValue: defaults.string(forKey: "authorAvatars") ?? "") ?? .github
        logDetailsHeight = (defaults.object(forKey: "logDetailsHeight") as? Double).map { max(0, $0) }
        logMessageHeight = (defaults.object(forKey: "logMessageHeight") as? Double).map { max(0, $0) }
        gitGraphMaximized = defaults.bool(forKey: "gitGraphMaximized")
        gitGraphBranchesWidth = (defaults.object(forKey: "gitGraphBranchesWidth") as? Double).map { max(0, $0) }
        gitGraphDetails = defaults.object(forKey: "gitGraphDetails") as? Bool ?? true
        gitGraphDetailsWidth = (defaults.object(forKey: "gitGraphDetailsWidth") as? Double).map { max(0, $0) }
        diffSplit = (defaults.object(forKey: "diffSplit") as? Double).map { min(0.95, max(0.05, $0)) }
        if let command = defaults.string(forKey: "editorCommand"), !command.isEmpty {
            editor = ExternalEditor(name: defaults.string(forKey: "editorName") ?? "", command: command)
        }
        aiCommand = defaults.string(forKey: "aiCommand").flatMap { $0.isEmpty ? nil : $0 }
        networkProxy = defaults.string(forKey: "networkProxy").flatMap { $0.isEmpty ? nil : $0 }
        branchFavorites = defaults.dictionary(forKey: "branchFavorites") as? [String: [String: Bool]] ?? [:]
        terminalTabs = (defaults.array(forKey: "terminalTabs") as? [[String: Any]])?.compactMap(SavedTerminalTab.init(plist:))
        shortcuts = defaults.dictionary(forKey: "shortcuts") as? [String: String] ?? [:]
    }

    func save() {
        defaults.set(appearance.rawValue, forKey: "appearance")
        defaults.set(lightScheme, forKey: "lightColorScheme")
        defaults.set(darkScheme, forKey: "darkColorScheme")
        defaults.set(fontSize, forKey: "fontSize")
        defaults.set(uiFontSize, forKey: "uiFontSize")
        defaults.set(terminalFontSize, forKey: "terminalFontSize")
        defaults.set(codeFontFamily, forKey: "codeFontFamily")  // nil removes the key
        defaults.set(terminalFontFamily, forKey: "terminalFontFamily")
        defaults.set(unified, forKey: "unified")
        defaults.set(ignoreWhitespace, forKey: "ignoreWhitespace")
        defaults.set(wrapLines, forKey: "wrapLines")
        defaults.set(scrollIntoNextFile, forKey: "scrollIntoNextFile")
        defaults.set(markdownFileView, forKey: "markdownFileView")
        defaults.set(markdownDiffView, forKey: "markdownDiffView")
        defaults.set(markdownWebPictures, forKey: "markdownWebPictures")
        defaults.set(foldUnchanged, forKey: "foldUnchanged")
        defaults.set(foldContext, forKey: "foldContext")
        defaults.set(flatList, forKey: "flatList")
        defaults.set(sidebarWidth, forKey: "sidebarWidth")
        defaults.set(listWidth, forKey: "listWidth")
        defaults.set(terminalHeight, forKey: "terminalHeight")
        defaults.set(terminalWidth, forKey: "terminalWidth")
        defaults.set(listHeight, forKey: "listHeight")
        defaults.set(sidebarHeight, forKey: "sidebarHeight")
        defaults.set(columnWidth, forKey: "columnWidth")
        defaults.set(layout.rawValue, forKey: "layout")
        defaults.set(shortcuts, forKey: "shortcuts")
        // The keys before the floor plans, see init.
        defaults.removeObject(forKey: "terminalPlacement")
        defaults.removeObject(forKey: "terminalUnderDiff")
        defaults.set(sidebarVisible, forKey: "sidebarVisible")
        defaults.set(listVisible, forKey: "listVisible")
        defaults.set(viewerVisible, forKey: "viewerVisible")
        defaults.set(terminalVisible, forKey: "terminalVisible")
        defaults.set(commitBoxHeight, forKey: "commitBoxHeight")
        defaults.set(commitBoxWidth, forKey: "commitBoxWidth")
        defaults.set(logDetailsWidth, forKey: "logDetailsWidth")
        defaults.set(followFile, forKey: "followFile")
        defaults.set(showIgnoredFiles, forKey: "showIgnoredFiles")
        defaults.set(useStagingArea, forKey: "useStagingArea")
        defaults.set(confirmCommitPush, forKey: "confirmCommitPush")
        defaults.set(prominentScrollbars, forKey: "prominentScrollbars")
        defaults.set(autoFetchMinutes, forKey: "autoFetchMinutes")
        defaults.set(projectsHeight, forKey: "projectsHeight")  // nil removes the key
        defaults.set(projectTabs, forKey: "projectTabs")
        defaults.set(authorAvatars.rawValue, forKey: "authorAvatars")
        defaults.set(logDetailsHeight, forKey: "logDetailsHeight")
        defaults.set(logMessageHeight, forKey: "logMessageHeight")  // nil removes the key
        defaults.set(branchFavorites, forKey: "branchFavorites")
        if let terminalTabs { defaults.set(terminalTabs.map(\.plist), forKey: "terminalTabs") }
        defaults.set(gitGraphMaximized, forKey: "gitGraphMaximized")
        defaults.set(gitGraphBranchesWidth, forKey: "gitGraphBranchesWidth")  // nil removes the key
        defaults.set(gitGraphDetails, forKey: "gitGraphDetails")
        defaults.set(gitGraphDetailsWidth, forKey: "gitGraphDetailsWidth")
        defaults.set(diffSplit, forKey: "diffSplit")  // nil removes the key
        defaults.set(editor?.name, forKey: "editorName")
        defaults.set(editor?.command, forKey: "editorCommand")
        defaults.set(aiCommand, forKey: "aiCommand")  // nil removes the key
        defaults.set(networkProxy, forKey: "networkProxy")
        // Not the language: it is written when chosen, so that quitting never puts back a stale one over a
        // choice made since in System Settings.
    }

    /// The lengths the layout lays the window out at (#43), under the same keys as here.
    var layoutSizes: WindowLayout.Sizes {
        var sizes = WindowLayout.Sizes()
        for key in WindowLayout.SizeKey.allCases { sizes[key] = self[size: key] }
        return sizes
    }

    subscript(size key: WindowLayout.SizeKey) -> Double {
        get {
            switch key {
            case .sidebarWidth: sidebarWidth
            case .listWidth: listWidth
            case .listHeight: listHeight
            case .terminalHeight: terminalHeight
            case .terminalWidth: terminalWidth
            case .sidebarHeight: sidebarHeight
            case .columnWidth: columnWidth
            }
        }
        set {
            switch key {
            case .sidebarWidth: sidebarWidth = newValue
            case .listWidth: listWidth = newValue
            case .listHeight: listHeight = newValue
            case .terminalHeight: terminalHeight = newValue
            case .terminalWidth: terminalWidth = newValue
            case .sidebarHeight: sidebarHeight = newValue
            case .columnWidth: columnWidth = newValue
            }
        }
    }

    /// Saves a language picked in Settings; it shows from the next launch.
    func chooseLanguage(_ choice: Language) {
        language = choice
        choice.store(in: defaults)
    }

    /// Picks up a language set elsewhere since launch (System Settings ▸ Language & Region ▸ Applications).
    func reloadLanguage() {
        let stored = Language.stored(in: defaults)
        if stored != language { language = stored }
    }

    /// The chosen language is not the one this launch shows, so a restart is due.
    var languageNeedsRestart: Bool {
        language.isChinese(system: Language.systemLanguages) != Localization.isChinese
    }

    func applyAppearance() {
        switch appearance {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    /// Omitting the side keeps the debug command that sets both at once.
    func chooseScheme(_ key: String, dark: Bool? = nil) {
        if dark != true { lightScheme = key }
        if dark != false { darkScheme = key }
        save()
        ThemeLibrary.shared.use(lightScheme, dark: darkScheme)
    }
}

/// A terminal tab to open again when DiffCode starts (#88): the project it belongs to (its key; empty for a tab of the
/// home folder), the folder it was opened in, and whether it was the one last used there.
struct SavedTerminalTab: Equatable {
    var project: String
    var directory: String
    var active: Bool

    init(project: String, directory: String, active: Bool) {
        self.project = project
        self.directory = directory
        self.active = active
    }

    init?(plist: [String: Any]) {
        guard let project = plist["project"] as? String, let directory = plist["directory"] as? String else { return nil }
        self.init(project: project, directory: directory, active: plist["active"] as? Bool ?? false)
    }

    var plist: [String: Any] { ["project": project, "directory": directory, "active": active] }
}
