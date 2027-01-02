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
    /// What the Log's details show (D#102): the message over the files, as always, or only one of them.
    enum LogDetails: String, CaseIterable {
        case all, message, files

        var title: String {
            switch self {
            case .all: return L("All", "全部")
            case .message: return L("Message", "信息")
            case .files: return L("Files", "文件")
            }
        }
    }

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

    /// What a double-click on a branch does in the Git graph (#131), in its list or on a commit; tags keep asking to
    /// check out.
    enum BranchDoubleClick: String, CaseIterable {
        /// Checks it out; one checked out in another work tree brings that one up.
        case checkout
        /// Lists what the current branch changed since it forked from that one.
        case compare
        /// Nothing at all: a double-click is easy to land by accident, and both actions are in the right-click menu.
        case doNothing

        var title: String {
            switch self {
            case .checkout: return L("Check out", "检出")
            case .compare: return L("Show changes", "查看变更")
            case .doNothing: return L("None", "无")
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
    /// The cursor's shape in terminals, unless the program there chooses one (#121).
    var terminalCursor: TerminalCursor
    /// The editing caret's shape in code (#128).
    var codeCursor: CodeCursor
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
    /// What is typed over a list of files is a regular expression (#213).
    var filtersByPattern: Bool
    /// The tests and the images of a list of files under headers of their own (`FilesApart`). Saved as "testsApart": it was
    /// for the tests alone at first.
    var filesApart: Bool
    /// Untracked files are listed among the changes instead of under a header of their own (#222).
    var newFilesAmong: Bool
    /// The features pointed out already, or in use without that (`FeatureTip`).
    var seenTips: Set<String>
    var sidebarWidth: Double
    var listWidth: Double
    var terminalHeight: Double
    /// The lengths only some layouts have (#43): the terminals as a column on the right, the list above the viewer,
    /// and the sidebar over the list in one column.
    var terminalWidth: Double
    var listHeight: Double
    var sidebarHeight: Double
    var columnWidth: Double
    /// How tall the Git graph is while it is docked over the list and the viewer (#165), unfolded.
    var graphHeight: Double
    /// The columns of the horizontal plan (#233), kept apart from the other plans' lengths so dragging there never
    /// changes them. Nil until dragged in: the plan then takes the sidebar, list and terminal widths as they are.
    var horizontalSidebarWidth: Double?
    /// The Git graph as a column, left of Changes, in the horizontal plan (#233).
    var graphWidth: Double?
    var horizontalListWidth: Double?
    var horizontalTerminalWidth: Double?
    /// The docked graph is folded to its toolbar.
    var graphFolded: Bool
    /// The built-in plans' own folded state, kept while a custom layout supplies the window's.
    var presetGraphFolded: Bool
    /// The Log lists the commits below a docked graph too (#179), rather than only what is picked in the graph.
    var logListWithGraph: Bool
    /// Which of the floor plans lays out the window (#43).
    var layout: WindowLayout.Preset
    /// The user's saved custom layouts, which one is in use, the quick-adjust modifier and the last built-in picked.
    var layoutLibrary: WindowLayout.LayoutLibrary
    /// The parts the built-in plans hide, kept apart from a custom layout's own visibility so switching back restores it.
    var presetHiddenRegions: Set<WindowLayout.Region>
    /// What each window shows of the sidebar, the list and the viewer, as the last one left them: a new window
    /// starts the same, and each then keeps its own.
    var sidebarVisible: Bool
    var listVisible: Bool
    var viewerVisible: Bool
    /// The Git graph is docked over the list and the viewer (#165), rather than dropping down from a branch.
    var graphVisible: Bool
    /// The file tree is a tab beside Changes and Log (#167), rather than under the projects in the sidebar.
    var treeInList: Bool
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
    /// Where the projects show: a list in the sidebar, tabs along the top (#64), or pictures at the left edge (#148).
    var projectPlace: ProjectPlace
    /// The projects as the user dragged them, or the one changed last first (#142).
    var projectOrder: ProjectOrder
    /// What stands for a commit's author in the Log and the Git graph (#82).
    var authorAvatars: AuthorAvatars
    /// How tall the selected commit's details are under the Log's commits, as the user dragged them; nil is the
    /// usual height.
    var logDetailsHeight: Double?
    /// The most a commit's message may take of those details, as the user dragged the line under it; nil shares them
    /// out by itself.
    var logMessageHeight: Double?
    /// What the selected commit's details show (D#102).
    var logDetails: LogDetails
    /// The app a double-click opens the file tree's files in (#104), an app bundle's path; nil: DiffCode shows them.
    var treeOpenApp: String?
    /// Repository key → full ref name → explicit favorite choice (including unstarred defaults).
    var branchFavorites: [String: [String: Bool]] = [:]
    /// Repository key → how the Git graph's branch list was last folded (#131): "s:<section>" for each closed section,
    /// "p:<folder>" for each open folder. A repository not here gets the first look: its current branch's folder
    /// and origin open.
    var branchFolds: [String: [String]] = [:]
    /// What a double-click on a branch does in the Git graph (#131).
    var branchDoubleClick: BranchDoubleClick
    /// A system notification when a command that ran for a while in a terminal finishes in the background (#134).
    var notifyCommandEnd: Bool
    /// `diffcode terminal` may open terminal tabs and run commands in them (#226). Off until the user turns it on; the
    /// command itself reads it too, to say so.
    var terminalFromCommandLine: Bool
    /// The Git graph dropdown over the whole window (its Maximize button).
    var gitGraphMaximized: Bool
    /// The Git graph shows its branch list, on its left (#165).
    var gitGraphBranches: Bool
    /// How wide the Git graph's branch list is, as the user dragged it; nil is the usual width.
    var gitGraphBranchesWidth: Double?
    /// The Git graph shows the selected commit's message and files on its right (#77).
    var gitGraphDetails: Bool
    /// How wide those details are, as the user dragged them; nil is the usual width.
    var gitGraphDetailsWidth: Double?
    /// A file in conflict shows in three panes (#178): HEAD's version, the result and the incoming one; off, in two.
    var threePaneMerge: Bool
    /// How much of the side-by-side diff the left side takes, as the user dragged the line between them; nil is half.
    var diffSplit: Double?
    /// Keep the file tree's selection on whatever file the viewer is showing.
    var followFile: Bool
    /// The file tree lists files `.gitignore` leaves out as well (#24, #34).
    var showIgnoredFiles: Bool
    /// The file tree shows each file's size, write time and last commit beside its name. Off until asked for.
    var treeFileDetails: Bool
    /// The Changes list is git's index, staged and unstaged, and Commit commits what is staged (#35); off, ticks
    /// pick what to commit and the index is left alone.
    var useStagingArea: Bool
    /// Commit and Push shows the push dialog before pushing (#62); off, it pushes to the upstream at once.
    var confirmCommitPush: Bool
    /// main and master can be force-pushed like other branches (#228).
    var forcePushProtected: Bool
    /// The commit button pushes after the commit, and says so (#121): the way last picked in its menu.
    var commitThenPush: Bool
    /// What git's settings said about pulls ("none", "merge", "rebase") when the other way was picked last (`pullWay`).
    var pullsOtherwise: [String]
    /// The code view's scroll bar drawn wide and strong, as VS Code draws it, so it is easy to find and to grab.
    var prominentScrollbars: Bool
    /// The file in miniature beside the code (#126).
    var showMinimap: Bool
    /// The editors files are opened in, at the line (#215): F4's, and others for a file's menu.
    var editors = KeptEditors()
    /// The AI tool that writes commit messages and reviews commits (#35), a command line such as `claude -p`; nil
    /// until one is chosen.
    var aiCommand: String?
    /// A service with an OpenAI-compatible API (#123), kept while a command is used.
    var aiEndpoint: AIEndpoint?
    /// The service writes the commit messages, not the command.
    var aiUsesEndpoint: Bool
    /// The service's key is in the Keychain. The key itself is never in the settings.
    var aiHasKey: Bool
    /// What writes commit messages: the command or the service, whichever is in use.
    var aiTool: AITool? {
        if aiUsesEndpoint, let aiEndpoint { return .endpoint(aiEndpoint) }
        return aiCommand.map(AITool.command)
    }
    /// Whether commits can be reviewed: that takes a command, in a terminal. With only a service there is no review;
    /// with nothing chosen yet, the review asks for a command.
    var offersReview: Bool { aiCommand != nil || !aiUsesEndpoint }
    /// How generated commit messages are written (#123).
    var messageStyle: MessageStyle
    /// The user's own requirements for them, kept while another style is chosen.
    var messageRequirements: String
    /// What the prompt asks for: requirements left empty ask for nothing of their own.
    var messageFormat: AICommand.MessageFormat {
        switch messageStyle {
        case .recent: .recent
        case .conventional: .conventional
        case .custom: messageRequirements.isEmpty ? .recent : .custom(messageRequirements)
        }
    }
    enum MessageStyle: String {
        case recent, conventional, custom
    }
    /// The proxy git uses for remotes over HTTPS and SSH, such as http://127.0.0.1:7890 (#66); nil: git's own settings.
    var networkProxy: String?
    /// The command new terminals on this Mac run, such as `/opt/homebrew/bin/fish` (#92); nil: the login shell.
    var terminalShell: String?
    /// Each project's scripts (#121), by its key; a worktree has its repository's.
    var projectScripts: [String: [ProjectScript]] = [:]
    /// The scripts every project has (#136).
    var globalScripts: [ProjectScript] = []
    /// The names the user gave projects in DiffCode (#127), by the project's key; their folders keep their own.
    var projectNames: [String: String] = [:]
    /// The folder of its repository a project is narrowed to ("src/pay"), by the project's key.
    var projectFolders: [String: String] = [:]
    /// The files the user marked (#221), by the project's key.
    var fileMarks: [String: Set<String>] = [:]
    /// The lines of files the user marked (#221), by the project's key and the file's path, from the top of each file down.
    var lineMarks: [String: [String: [LineMark]]] = [:]
    /// How often, in minutes, the remotes of every project are fetched while a window shows (#51); 0 never.
    var autoFetchMinutes: Int
    static let autoFetchChoices = [0, 5, 10, 30, 60]
    /// How many levels down a chosen folder that is not a repository is searched for repositories (D#101). Two
    /// unless changed, as this Mac always searched (Windows and Linux searched three, and still do).
    var scanDepth: Int
    nonisolated static let scanDepths = 1...8
    nonisolated static let defaultScanDepth = 2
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
        terminalCursor = TerminalCursor(rawValue: defaults.string(forKey: "terminalCursor") ?? "") ?? .block
        codeCursor = CodeCursor(rawValue: defaults.string(forKey: "codeCursor") ?? "") ?? .bar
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
        filtersByPattern = defaults.bool(forKey: "filtersByPattern")
        filesApart = defaults.bool(forKey: "testsApart")
        newFilesAmong = defaults.bool(forKey: "newFilesAmong")
        seenTips = Set(defaults.stringArray(forKey: "seenTips") ?? [])
        let sidebar = defaults.object(forKey: "sidebarWidth") as? Double ?? 240
        sidebarWidth = min(Self.sidebarRange.upperBound, max(Self.sidebarRange.lowerBound, sidebar))
        listWidth = defaults.object(forKey: "listWidth") as? Double ?? 300
        terminalHeight = defaults.object(forKey: "terminalHeight") as? Double ?? 280
        terminalWidth = defaults.object(forKey: "terminalWidth") as? Double ?? WindowLayout.SizeKey.terminalWidth.defaultValue
        listHeight = defaults.object(forKey: "listHeight") as? Double ?? WindowLayout.SizeKey.listHeight.defaultValue
        sidebarHeight = defaults.object(forKey: "sidebarHeight") as? Double ?? WindowLayout.SizeKey.sidebarHeight.defaultValue
        columnWidth = defaults.object(forKey: "columnWidth") as? Double ?? WindowLayout.SizeKey.columnWidth.defaultValue
        graphHeight = defaults.object(forKey: "graphHeight") as? Double ?? WindowLayout.SizeKey.graphHeight.defaultValue
        horizontalSidebarWidth = defaults.object(forKey: "horizontalSidebarWidth") as? Double
        graphWidth = defaults.object(forKey: "graphWidth") as? Double
        horizontalListWidth = defaults.object(forKey: "horizontalListWidth") as? Double
        horizontalTerminalWidth = defaults.object(forKey: "horizontalTerminalWidth") as? Double
        let savedFolded = defaults.bool(forKey: "graphFolded")
        let savedPresetFolded = (defaults.object(forKey: "presetGraphFolded") as? Bool) ?? savedFolded
        logListWithGraph = defaults.bool(forKey: "logListWithGraph")
        // Before the floor plans, the one choice was where the terminals ran (#38): full width is a plan of its own.
        layout = defaults.string(forKey: "layout").flatMap(WindowLayout.Preset.init(rawValue:))
            ?? (defaults.string(forKey: "terminalPlacement") == "fullWidth" ? .terminalBottom : .standard)
        let savedSidebarVisible = defaults.object(forKey: "sidebarVisible") as? Bool ?? true
        let savedListVisible = defaults.object(forKey: "listVisible") as? Bool ?? true
        let savedViewerVisible = defaults.object(forKey: "viewerVisible") as? Bool ?? true
        let savedGraphVisible = defaults.bool(forKey: "graphVisible")
        treeInList = defaults.bool(forKey: "treeInList")
        let savedTerminalVisible = defaults.bool(forKey: "terminalVisible")
        let savedLibrary = (defaults.data(forKey: "layoutLibrary"))
            .flatMap { try? JSONDecoder().decode(WindowLayout.LayoutLibrary.self, from: $0) }
            ?? WindowLayout.LayoutLibrary()
        var baseHidden = Set<WindowLayout.Region>()
        if !savedSidebarVisible { baseHidden.insert(.sidebar) }
        if !savedListVisible { baseHidden.insert(.list) }
        if !savedViewerVisible { baseHidden.insert(.viewer) }
        if !savedGraphVisible { baseHidden.insert(.graph) }
        if !savedTerminalVisible { baseHidden.insert(.terminal) }
        let savedPresetHidden = (defaults.data(forKey: "presetHiddenRegions"))
            .flatMap { try? JSONDecoder().decode(Set<WindowLayout.Region>.self, from: $0) } ?? baseHidden
        // A custom layout that was in use when DiffCode last quit comes back with its own panels and folded graph.
        let active = savedLibrary.activeLayout
        sidebarVisible = active.map { !$0.hidden.contains(.sidebar) } ?? savedSidebarVisible
        listVisible = active.map { !$0.hidden.contains(.list) } ?? savedListVisible
        viewerVisible = active.map { !$0.hidden.contains(.viewer) } ?? savedViewerVisible
        graphVisible = active.map { !$0.hidden.contains(.graph) } ?? savedGraphVisible
        graphFolded = active?.graphFolded ?? savedFolded
        presetGraphFolded = savedPresetFolded
        terminalVisible = active.map { !$0.hidden.contains(.terminal) } ?? savedTerminalVisible
        layoutLibrary = savedLibrary
        presetHiddenRegions = savedPresetHidden
        commitBoxWidth = defaults.object(forKey: "commitBoxWidth") as? Double ?? 380
        logDetailsWidth = defaults.object(forKey: "logDetailsWidth") as? Double ?? 460
        commitBoxHeight = min(Self.commitBoxRange.upperBound,
                              max(Self.commitBoxRange.lowerBound, defaults.object(forKey: "commitBoxHeight") as? Double ?? 140))
        followFile = defaults.object(forKey: "followFile") as? Bool ?? false
        showIgnoredFiles = defaults.bool(forKey: "showIgnoredFiles")
        treeFileDetails = defaults.bool(forKey: "treeFileDetails")
        useStagingArea = defaults.bool(forKey: "useStagingArea")
        confirmCommitPush = defaults.object(forKey: "confirmCommitPush") as? Bool ?? true
        forcePushProtected = defaults.bool(forKey: "forcePushProtected")
        commitThenPush = defaults.bool(forKey: "commitThenPush")
        pullsOtherwise = defaults.stringArray(forKey: "pullsOtherwise") ?? []
        prominentScrollbars = defaults.bool(forKey: "prominentScrollbars")
        showMinimap = defaults.bool(forKey: "showMinimap")
        let autoFetch = defaults.object(forKey: "autoFetchMinutes") as? Int ?? 10
        autoFetchMinutes = Self.autoFetchChoices.contains(autoFetch) ? autoFetch : 10
        let depth = defaults.object(forKey: "scanDepth") as? Int ?? Self.defaultScanDepth
        scanDepth = Self.scanDepths.contains(depth) ? depth : Self.defaultScanDepth
        projectsHeight = (defaults.object(forKey: "projectsHeight") as? Double).map { max(0, $0) }
        projectPlace = defaults.string(forKey: "projectPlace").flatMap(ProjectPlace.init) ?? (defaults.bool(forKey: "projectTabs") ? .tabs : .list)
        projectOrder = ProjectOrder(rawValue: defaults.string(forKey: "projectOrder") ?? "") ?? .manual
        authorAvatars = AuthorAvatars(rawValue: defaults.string(forKey: "authorAvatars") ?? "") ?? .github
        branchDoubleClick = BranchDoubleClick(rawValue: defaults.string(forKey: "branchDoubleClick") ?? "") ?? .checkout
        notifyCommandEnd = defaults.bool(forKey: "notifyCommandEnd")
        terminalFromCommandLine = defaults.bool(forKey: "terminalFromCommandLine")
        logDetailsHeight = (defaults.object(forKey: "logDetailsHeight") as? Double).map { max(0, $0) }
        logMessageHeight = (defaults.object(forKey: "logMessageHeight") as? Double).map { max(0, $0) }
        logDetails = LogDetails(rawValue: defaults.string(forKey: "logDetails") ?? "") ?? .all
        treeOpenApp = defaults.string(forKey: "treeOpenApp").flatMap { $0.isEmpty ? nil : $0 }
        gitGraphMaximized = defaults.bool(forKey: "gitGraphMaximized")
        gitGraphBranches = defaults.object(forKey: "gitGraphBranches") as? Bool ?? true
        gitGraphBranchesWidth = (defaults.object(forKey: "gitGraphBranchesWidth") as? Double).map { max(0, $0) }
        gitGraphDetails = defaults.object(forKey: "gitGraphDetails") as? Bool ?? true
        gitGraphDetailsWidth = (defaults.object(forKey: "gitGraphDetailsWidth") as? Double).map { max(0, $0) }
        threePaneMerge = defaults.object(forKey: "threePaneMerge") as? Bool ?? true
        diffSplit = (defaults.object(forKey: "diffSplit") as? Double).map { min(0.95, max(0.05, $0)) }
        func editor(_ name: String?, _ command: String?) -> ExternalEditor? {
            command.flatMap { $0.isEmpty ? nil : ExternalEditor(name: name ?? "", command: $0) }
        }
        editors = KeptEditors(first: editor(defaults.string(forKey: "editorName"), defaults.string(forKey: "editorCommand")),
                              all: (defaults.array(forKey: "editors") as? [[String: String]] ?? []).compactMap { editor($0["name"], $0["command"]) })
        aiCommand = defaults.string(forKey: "aiCommand").flatMap { $0.isEmpty ? nil : $0 }
        let address = defaults.string(forKey: "aiAddress") ?? "", model = defaults.string(forKey: "aiModel") ?? ""
        let hasEndpoint = !address.isEmpty && !model.isEmpty
        aiEndpoint = hasEndpoint ? AIEndpoint(address: address, model: model) : nil
        aiUsesEndpoint = hasEndpoint && defaults.string(forKey: "aiSource") == "api"
        aiHasKey = hasEndpoint && defaults.bool(forKey: "aiHasKey")
        messageStyle = defaults.string(forKey: "messageStyle").flatMap(MessageStyle.init(rawValue:)) ?? .recent
        messageRequirements = defaults.string(forKey: "messageRequirements") ?? ""
        networkProxy = defaults.string(forKey: "networkProxy").flatMap { $0.isEmpty ? nil : $0 }
        terminalShell = defaults.string(forKey: "terminalShell").flatMap { $0.isEmpty ? nil : $0 }
        projectScripts = (defaults.dictionary(forKey: "projectScripts") as? [String: [[String: String]]] ?? [:])
            .mapValues { $0.compactMap(ProjectScript.init(plist:)) }
        globalScripts = (defaults.array(forKey: "globalScripts") as? [[String: String]] ?? []).compactMap(ProjectScript.init(plist:))
        projectNames = (defaults.dictionary(forKey: "projectNames") as? [String: String] ?? [:]).filter { !$0.value.isEmpty }
        projectFolders = (defaults.dictionary(forKey: "projectFolders") as? [String: String] ?? [:]).filter { !$0.value.isEmpty }
        lineMarks = (defaults.dictionary(forKey: "lineMarks") as? [String: [String: [[String]]]] ?? [:]).mapValues { files in
            files.mapValues { $0.compactMap(LineMark.init(stored:)) }.filter { !$0.value.isEmpty }
        }.filter { !$0.value.isEmpty }
        fileMarks = (defaults.dictionary(forKey: "fileMarks") as? [String: [String]] ?? [:]).mapValues { Set($0) }.filter { !$0.value.isEmpty }
        branchFavorites = defaults.dictionary(forKey: "branchFavorites") as? [String: [String: Bool]] ?? [:]
        branchFolds = defaults.dictionary(forKey: "branchFolds") as? [String: [String]] ?? [:]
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
        defaults.set(terminalCursor.rawValue, forKey: "terminalCursor")
        defaults.set(codeCursor.rawValue, forKey: "codeCursor")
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
        defaults.set(filtersByPattern, forKey: "filtersByPattern")
        defaults.set(filesApart, forKey: "testsApart")
        defaults.set(newFilesAmong, forKey: "newFilesAmong")
        defaults.set(seenTips.sorted(), forKey: "seenTips")
        defaults.set(sidebarWidth, forKey: "sidebarWidth")
        defaults.set(listWidth, forKey: "listWidth")
        defaults.set(terminalHeight, forKey: "terminalHeight")
        defaults.set(terminalWidth, forKey: "terminalWidth")
        defaults.set(listHeight, forKey: "listHeight")
        defaults.set(sidebarHeight, forKey: "sidebarHeight")
        defaults.set(columnWidth, forKey: "columnWidth")
        defaults.set(graphHeight, forKey: "graphHeight")
        defaults.set(horizontalSidebarWidth, forKey: "horizontalSidebarWidth")
        defaults.set(graphWidth, forKey: "graphWidth")
        defaults.set(horizontalListWidth, forKey: "horizontalListWidth")
        defaults.set(horizontalTerminalWidth, forKey: "horizontalTerminalWidth")
        defaults.set(graphFolded, forKey: "graphFolded")
        defaults.set(presetGraphFolded, forKey: "presetGraphFolded")
        defaults.set(logListWithGraph, forKey: "logListWithGraph")
        defaults.set(layout.rawValue, forKey: "layout")
        if let data = try? JSONEncoder().encode(layoutLibrary) {
            defaults.set(data, forKey: "layoutLibrary")
        } else {
            defaults.removeObject(forKey: "layoutLibrary")
        }
        if let data = try? JSONEncoder().encode(presetHiddenRegions) {
            defaults.set(data, forKey: "presetHiddenRegions")
        } else {
            defaults.removeObject(forKey: "presetHiddenRegions")
        }
        defaults.set(shortcuts, forKey: "shortcuts")
        // The keys before the floor plans, see init.
        defaults.removeObject(forKey: "terminalPlacement")
        defaults.removeObject(forKey: "terminalUnderDiff")
        defaults.set(sidebarVisible, forKey: "sidebarVisible")
        defaults.set(listVisible, forKey: "listVisible")
        defaults.set(viewerVisible, forKey: "viewerVisible")
        defaults.set(graphVisible, forKey: "graphVisible")
        defaults.set(treeInList, forKey: "treeInList")
        defaults.set(terminalVisible, forKey: "terminalVisible")
        defaults.set(commitBoxHeight, forKey: "commitBoxHeight")
        defaults.set(commitBoxWidth, forKey: "commitBoxWidth")
        defaults.set(logDetailsWidth, forKey: "logDetailsWidth")
        defaults.set(followFile, forKey: "followFile")
        defaults.set(showIgnoredFiles, forKey: "showIgnoredFiles")
        defaults.set(treeFileDetails, forKey: "treeFileDetails")
        defaults.set(useStagingArea, forKey: "useStagingArea")
        defaults.set(confirmCommitPush, forKey: "confirmCommitPush")
        defaults.set(forcePushProtected, forKey: "forcePushProtected")
        defaults.set(commitThenPush, forKey: "commitThenPush")
        defaults.set(pullsOtherwise, forKey: "pullsOtherwise")
        defaults.set(prominentScrollbars, forKey: "prominentScrollbars")
        defaults.set(showMinimap, forKey: "showMinimap")
        defaults.set(autoFetchMinutes, forKey: "autoFetchMinutes")
        defaults.set(scanDepth, forKey: "scanDepth")
        defaults.set(projectsHeight, forKey: "projectsHeight")  // nil removes the key
        defaults.set(projectPlace.rawValue, forKey: "projectPlace")
        // What versions before 0.54 read.
        defaults.set(projectPlace == .tabs, forKey: "projectTabs")
        defaults.set(projectOrder.rawValue, forKey: "projectOrder")
        defaults.set(authorAvatars.rawValue, forKey: "authorAvatars")
        defaults.set(branchDoubleClick.rawValue, forKey: "branchDoubleClick")
        defaults.set(notifyCommandEnd, forKey: "notifyCommandEnd")
        defaults.set(terminalFromCommandLine, forKey: "terminalFromCommandLine")
        defaults.set(logDetailsHeight, forKey: "logDetailsHeight")
        defaults.set(logMessageHeight, forKey: "logMessageHeight")  // nil removes the key
        defaults.set(logDetails.rawValue, forKey: "logDetails")
        defaults.set(treeOpenApp, forKey: "treeOpenApp")  // nil removes the key
        defaults.set(branchFavorites, forKey: "branchFavorites")
        defaults.set(branchFolds, forKey: "branchFolds")
        if let terminalTabs { defaults.set(terminalTabs.map(\.plist), forKey: "terminalTabs") }
        defaults.set(gitGraphMaximized, forKey: "gitGraphMaximized")
        defaults.set(gitGraphBranches, forKey: "gitGraphBranches")
        defaults.set(gitGraphBranchesWidth, forKey: "gitGraphBranchesWidth")  // nil removes the key
        defaults.set(gitGraphDetails, forKey: "gitGraphDetails")
        defaults.set(gitGraphDetailsWidth, forKey: "gitGraphDetailsWidth")
        defaults.set(threePaneMerge, forKey: "threePaneMerge")
        defaults.set(diffSplit, forKey: "diffSplit")  // nil removes the key
        defaults.set(editors.first?.name, forKey: "editorName")
        defaults.set(editors.first?.command, forKey: "editorCommand")
        // Only what the two before leave out; nil removes the key.
        defaults.set(editors.all == (editors.first.map { [$0] } ?? []) ? nil : editors.all.map { ["name": $0.name, "command": $0.command] }, forKey: "editors")
        defaults.set(aiCommand, forKey: "aiCommand")  // nil removes the key
        defaults.set(aiEndpoint?.address, forKey: "aiAddress")
        defaults.set(aiEndpoint?.model, forKey: "aiModel")
        defaults.set(aiUsesEndpoint ? "api" : nil, forKey: "aiSource")
        defaults.set(aiHasKey, forKey: "aiHasKey")  // whether there is one, not the key
        defaults.set(messageStyle.rawValue, forKey: "messageStyle")
        defaults.set(messageRequirements, forKey: "messageRequirements")
        defaults.set(networkProxy, forKey: "networkProxy")
        defaults.set(terminalShell, forKey: "terminalShell")
        defaults.set(projectScripts.mapValues { $0.map(\.plist) }, forKey: "projectScripts")
        defaults.set(globalScripts.map(\.plist), forKey: "globalScripts")
        defaults.set(projectNames, forKey: "projectNames")
        defaults.set(projectFolders, forKey: "projectFolders")
        defaults.set(fileMarks.mapValues { $0.sorted() }, forKey: "fileMarks")
        defaults.set(lineMarks.mapValues { $0.mapValues { $0.map(\.stored) } }, forKey: "lineMarks")
        // Not the language: it is written when chosen, so that quitting never puts back a stale one over a
        // choice made since in System Settings.
    }

    /// The lengths a preset's tree is captured at for a custom layout: the graph keeps its unfolded height even
    /// when it is folded on screen, so the new card can unfold it again.
    var layoutPlanSizes: WindowLayout.Sizes {
        var sizes = layoutSizes
        if graphFolded { sizes[.graphHeight] = graphHeight }
        return sizes
    }

    /// The lengths the layout lays the window out at (#43), under the same keys as here.
    var layoutSizes: WindowLayout.Sizes {
        var sizes = WindowLayout.Sizes()
        for key in WindowLayout.SizeKey.allCases { sizes[key] = self[size: key] }
        // Folded, the docked graph is as low as it goes: its toolbar.
        if graphFolded { sizes[.graphHeight] = 0 }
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
            case .graphHeight: graphHeight
            case .horizontalSidebarWidth: horizontalSidebarWidth ?? sidebarWidth
            case .graphWidth: graphWidth ?? WindowLayout.SizeKey.graphWidth.defaultValue
            case .horizontalListWidth: horizontalListWidth ?? listWidth
            case .horizontalTerminalWidth: horizontalTerminalWidth ?? terminalWidth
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
            case .graphHeight: graphHeight = newValue
            case .horizontalSidebarWidth: horizontalSidebarWidth = newValue
            case .graphWidth: graphWidth = newValue
            case .horizontalListWidth: horizontalListWidth = newValue
            case .horizontalTerminalWidth: horizontalTerminalWidth = newValue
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

/// The editing caret's shape in code (#128): a bar between characters, as it always was, or a block or an underline
/// on the character after it. In the order of the terminal's, so the two rows of Settings line up.
enum CodeCursor: String, CaseIterable {
    case block, bar, underline

    var title: String {
        switch self {
        case .block: return TerminalCursor.block.title
        case .bar: return TerminalCursor.bar.title
        case .underline: return TerminalCursor.underline.title
        }
    }
}

/// A terminal tab to open again when DiffCode starts (#88): the project it belongs to (its key; empty for a tab of the
/// home folder), the folder it was opened in, and whether it was the one last used there. One divided into panes (#121)
/// has their layout too, with each pane's folder, and which was used last; `directory` is then that pane's.
struct SavedTerminalTab: Equatable {
    var project: String
    var directory: String
    var active: Bool
    /// nil for a tab of one pane, as every tab was before there were panes.
    var panes: PaneTree<String>?
    var activePane = 0

    init(project: String, directory: String, active: Bool, panes: PaneTree<String>? = nil, activePane: Int = 0) {
        self.project = project
        self.directory = directory
        self.active = active
        self.panes = panes
        self.activePane = activePane
    }

    init?(plist: [String: Any]) {
        guard let project = plist["project"] as? String, let directory = plist["directory"] as? String else { return nil }
        self.init(project: project, directory: directory, active: plist["active"] as? Bool ?? false)
        if let words = plist["panes"] as? [String], let panes = PaneTree(encoded: words), panes.isSplit {
            self.panes = panes
            activePane = plist["pane"] as? Int ?? 0
        }
    }

    var plist: [String: Any] {
        var out: [String: Any] = ["project": project, "directory": directory, "active": active]
        if let panes {
            out["panes"] = panes.encoded
            out["pane"] = activePane
        }
        return out
    }
}
