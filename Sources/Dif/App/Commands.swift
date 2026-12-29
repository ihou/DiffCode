import AppKit

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem, NSMenuItemValidation {
    private var handler: (() -> Void)?
    /// Whether it can run now. A disabled item also lets its key through to the view that has the keyboard.
    var enabledWhen: (() -> Bool)?
    /// Whether it can run, for a menu made anew each time it opens. `isEnabled` alone does not last: AppKit asks every
    /// item again as the menu opens (`validateMenuItem`), and sets it to the answer.
    var isAvailable: Bool {
        get { enabledWhen?() ?? true }
        set {
            isEnabled = newValue
            enabledWhen = { newValue }
        }
    }

    convenience init(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [], handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: key)
        self.keyEquivalentModifierMask = modifiers
        self.target = self
        self.handler = handler
    }

    @objc private func fire() { handler?() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { enabledWhen?() ?? true }
}

/// A user-invocable action. One table feeds the menu bar, Find Action, and the keymap sheet,
/// so a shortcut can never be documented one way and bound another.
struct AppCommand: Identifiable {
    enum Group: String, CaseIterable {
        case file, view, navigate, git, terminal

        var title: String {
            switch self {
            case .file: return L("File", "文件")
            case .view: return L("View", "视图")
            case .navigate: return L("Navigate", "导航")
            case .git: return "Git"
            case .terminal: return L("Terminal", "终端")
            }
        }
    }

    let id: String
    let title: String
    let symbol: String
    let group: Group
    var key = ""
    var modifiers: NSEvent.ModifierFlags = []
    /// Shown instead of the derived label, for shortcuts that are not menu key equivalents (double Shift).
    var shortcutLabel: String?
    var separatorBefore = false
    /// The submenu of its group's menu it goes in ("Git Flow"), under `menuTitle` there.
    var submenu: String?
    var menuTitle: String?
    /// Its key counts only while a terminal has the keyboard, and there comes before another command's: ⌘D divides a
    /// terminal, and shows the diff anywhere else (#121).
    var inTerminal = false
    /// Whether the command can run now; its key goes on to the view with the keyboard while it cannot.
    var isEnabled: (() -> Bool)?
    let action: () -> Void

    var shortcut: String {
        shortcutLabel ?? KeyLabel.describe(key: key, modifiers: modifiers)
    }

    /// Its keys are handled outside the menu (double Shift, ⌫ in a list), so they can't be changed (#74).
    var isFixed: Bool { shortcutLabel != nil }

    /// Where a name has what was typed (in lower case): 0 where it begins with it, 1 where a word in it does, 2 only
    /// inside a word, nil nowhere. Chinese sets no words apart, so there it always begins one.
    static func place(of typed: String, in name: String) -> Int? {
        func isLatin(_ character: Character?) -> Bool {
            character.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
        }
        let name = name.lowercased()
        if name.hasPrefix(typed) { return 0 }
        var place: Int?
        var rest = name.startIndex..<name.endIndex
        while let hit = name.range(of: typed, range: rest) {
            guard isLatin(typed.first), isLatin(name[..<hit.lowerBound].last) else { return 1 }
            place = 2
            rest = name.index(after: hit.lowerBound)..<name.endIndex
        }
        return place
    }

    func matches(key: String, modifiers: NSEvent.ModifierFlags) -> Bool {
        !key.isEmpty && self.key == key && self.modifiers == modifiers
    }
}

enum KeyLabel {
    static func function(_ n: Int) -> String {
        String(UnicodeScalar(UInt32(NSF1FunctionKey + n - 1))!)
    }

    static let leftArrow = String(UnicodeScalar(UInt32(NSLeftArrowFunctionKey))!)
    static let rightArrow = String(UnicodeScalar(UInt32(NSRightArrowFunctionKey))!)
    static let upArrow = String(UnicodeScalar(UInt32(NSUpArrowFunctionKey))!)
    static let downArrow = String(UnicodeScalar(UInt32(NSDownArrowFunctionKey))!)

    static func describe(key: String, modifiers: NSEvent.ModifierFlags) -> String {
        guard let scalar = key.unicodeScalars.first else { return "" }
        var label = ""
        if modifiers.contains(.control) { label += "⌃" }
        if modifiers.contains(.option) { label += "⌥" }
        if modifiers.contains(.shift) { label += "⇧" }
        if modifiers.contains(.command) { label += "⌘" }
        let value = Int(scalar.value)
        if value >= NSF1FunctionKey, value <= NSF35FunctionKey {
            label += "F\(value - NSF1FunctionKey + 1)"
        } else if let name = names.first(where: { $0.key == key })?.label {
            label += name
        } else {
            label += key.uppercased()
        }
        return label
    }

    /// Keys with a sign of their own, as menus show them.
    private static let names: [(key: String, label: String)] = [
        ("\r", "↩"), (" ", "Space"), ("\t", "⇥"), ("\u{1b}", "⎋"), ("\u{7f}", "⌫"),
        (String(UnicodeScalar(UInt32(NSUpArrowFunctionKey))!), "↑"), (String(UnicodeScalar(UInt32(NSDownArrowFunctionKey))!), "↓"),
        (String(UnicodeScalar(UInt32(NSLeftArrowFunctionKey))!), "←"), (String(UnicodeScalar(UInt32(NSRightArrowFunctionKey))!), "→"),
        (String(UnicodeScalar(UInt32(NSHomeFunctionKey))!), "↖"), (String(UnicodeScalar(UInt32(NSEndFunctionKey))!), "↘"),
        (String(UnicodeScalar(UInt32(NSPageUpFunctionKey))!), "⇞"), (String(UnicodeScalar(UInt32(NSPageDownFunctionKey))!), "⇟"),
        (String(UnicodeScalar(UInt32(NSDeleteFunctionKey))!), "⌦"),
    ]

    /// The key and modifiers a label names, as `describe` writes it: "⌥⌘J", "F4", "⇧⌘]" (#74).
    static func parse(_ label: String) -> (key: String, modifiers: NSEvent.ModifierFlags)? {
        var modifiers: NSEvent.ModifierFlags = []
        var rest = Substring(label.trimmingCharacters(in: .whitespaces))
        let signs: [(Character, NSEvent.ModifierFlags)] = [("⌃", .control), ("⌥", .option), ("⇧", .shift), ("⌘", .command)]
        while rest.count > 1, let first = rest.first, let flag = signs.first(where: { $0.0 == first })?.1 {
            modifiers.insert(flag)
            rest = rest.dropFirst()
        }
        let name = String(rest)
        if let key = names.first(where: { $0.label == name })?.key { return (key, modifiers) }
        if name.count > 1, name.first == "F", let n = Int(name.dropFirst()), (1...35).contains(n) { return (function(n), modifiers) }
        guard name.count == 1 else { return nil }
        return (name.lowercased(), modifiers)
    }

    /// The key a key press is, as the commands name keys: the character the key types with no modifier held
    /// (so ⇧⌘] is "]" with ⇧), or the function key's own.
    static func key(of event: NSEvent) -> String? {
        if let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first, (0xF700...0xF8FF).contains(scalar.value) {
            return String(scalar)
        }
        switch event.keyCode {
        case 36, 76: return "\r"
        case 48: return "\t"
        case 49: return " "
        case 51: return "\u{7f}"
        case 53: return "\u{1b}"
        default: break
        }
        guard let typed = event.characters(byApplyingModifiers: []), typed.count == 1 else { return nil }
        return typed.lowercased()
    }
}

extension AppStore {
    /// A way to another pane of the terminal's tab, in the menu's submenu of them.
    private func paneCommand(_ id: String, _ title: String, _ menuTitle: String, _ symbol: String, _ key: String,
                             _ modifiers: NSEvent.ModifierFlags, _ action: @escaping (TerminalManager) -> Void) -> AppCommand {
        AppCommand(id: id, title: title, symbol: symbol, group: .terminal, key: key, modifiers: modifiers,
                   submenu: L("Go to Pane", "切换分屏"), menuTitle: menuTitle, inTerminal: true,
                   isEnabled: { [weak self] in self?.terminals.canMoveBetweenPanes == true }) { [weak self] in
            if let self { action(self.terminals) }
        }
    }

    /// Every command, with the user's own shortcuts (#74) in place of the defaults.
    var commands: [AppCommand] { Keymap.apply(settings.shortcuts, to: defaultCommands) }

    /// Shortcuts mirror Android Studio's default macOS keymap wherever an equivalent action exists.
    var defaultCommands: [AppCommand] {
        let viewer = self.viewer
        // Part by part: as one expression the list was more than an older compiler (Xcode 26.3) takes on.
        var all: [AppCommand] = [
            // File
            AppCommand(id: "project.add", title: L("Add Project…", "添加项目…"), symbol: "plus.rectangle.on.folder", group: .file,
                       key: "n", modifiers: .command) { [weak self] in self?.presentAddProject() },
            // One not on this Mac yet, from its address (#196).
            AppCommand(id: "project.clone", title: L("Clone Repository…", "克隆仓库…"), symbol: "arrow.down.circle",
                       group: .file) { [weak self] in self?.presentClone() },
            // A repository on another computer, over SSH (#13).
            AppCommand(id: "project.addSSH", title: L("Add Repository over SSH…", "通过 SSH 添加仓库…"), symbol: "network",
                       group: .file) { [weak self] in self?.presentAddSSHProject() },
            // A folder's repositories in a window of their own, leaving this window's list as it is (#27).
            AppCommand(id: "project.openWindow", title: L("Open Folder in New Window…", "在新窗口中打开文件夹…"), symbol: "macwindow.badge.plus",
                       group: .file) { [weak self] in self?.presentOpenFolderWindow() },
            // Two texts pasted or typed, in a window of their own (#135).
            AppCommand(id: "file.compareText", title: L("Compare Text…", "比较文本…"), symbol: "arrow.left.arrow.right", group: .file,
                       key: "n", modifiers: [.command, .option]) { [weak self] in self?.presentTextComparison() },
            // Two files, picked, in a window of their own (#174).
            AppCommand(id: "file.compareFiles", title: L("Compare Files…", "比较文件…"), symbol: "doc.on.doc", group: .file) { [weak self] in
                self?.presentFileComparison()
            },
            // Two folders, file by file, in a window of their own (#146).
            AppCommand(id: "file.compareFolders", title: L("Compare Folders…", "比较文件夹…"), symbol: "folder", group: .file) { [weak self] in
                self?.presentFolderComparison()
            },
            AppCommand(id: "git.refresh", title: L("Refresh", "刷新"), symbol: "arrow.clockwise", group: .file,
                       key: "r", modifiers: .command) { [weak self] in self?.refreshCurrent() },
            // The name the project on screen goes by in DiffCode (#127); its folder keeps its own.
            AppCommand(id: "project.rename", title: L("Rename Project…", "重命名项目…"), symbol: "pencil", group: .file,
                       isEnabled: { [weak self] in self?.currentProject != nil }) { [weak self] in self?.renameCurrentProject() },
            // And its icon (#183).
            AppCommand(id: "project.icon", title: L("Change Project Icon…", "更换项目图标…"), symbol: "photo", group: .file,
                       isEnabled: { [weak self] in self?.currentProject != nil }) { [weak self] in self?.changeCurrentProjectIcon() },
            // Out of the folder the project on screen is narrowed to.
            AppCommand(id: "project.whole", title: L("Show Whole Repository", "显示整个仓库"), symbol: "folder", group: .file,
                       isEnabled: { [weak self] in self?.currentProject != nil }) { [weak self] in self?.showWholeCurrentRepository() },
            // Edits are written on their own a moment after typing stops; this writes them now.
            AppCommand(id: "file.save", title: L("Save", "保存"), symbol: "square.and.arrow.down", group: .file,
                       key: "s", modifiers: .command) { viewer.saveNow() },
            AppCommand(id: "file.exportHTML", title: L("Export as HTML…", "导出为 HTML…"), symbol: "safari", group: .file,
                       separatorBefore: true, isEnabled: { viewer.markdownMode != nil }) { [weak self] in
                self?.presentMarkdownExport(.html)
            },
            AppCommand(id: "file.exportPDF", title: L("Export as PDF…", "导出为 PDF…"), symbol: "doc.richtext", group: .file,
                       isEnabled: { viewer.markdownMode != nil }) { [weak self] in
                self?.presentMarkdownExport(.pdf)
            },
            AppCommand(id: "file.reveal", title: L("Reveal in Finder", "在 Finder 中显示"), symbol: "folder", group: .file,
                       separatorBefore: true) { [weak self] in
                self?.revealInFinder()
            },
            // From a file's own window to the main one.
            AppCommand(id: Self.showInProjectCommand, title: Self.showInProjectTitle, symbol: "sidebar.left",
                       group: .file) { [weak self] in self?.showInProject() },
            // F4 in a terminal is the terminal program's (Midnight Commander edits with it).
            AppCommand(id: "file.openInEditor", title: L("Open in Editor", "在编辑器中打开"), symbol: "square.and.pencil", group: .file,
                       key: KeyLabel.function(4), isEnabled: { [weak self] in self?.terminals.focusedID == nil }) { [weak self] in
                self?.openInEditor()
            },
            // The whole project, as an IDE opens it; ⇧F4, like F4, is a terminal program's while a terminal has the keys.
            AppCommand(id: "project.openInEditor", title: L("Open Project in Editor", "在编辑器中打开项目"), symbol: "arrow.up.forward.app",
                       group: .file, key: KeyLabel.function(4), modifiers: .shift,
                       isEnabled: { [weak self] in self?.terminals.focusedID == nil && self?.currentProject != nil }) { [weak self] in
                self?.openProjectInEditor()
            },
            AppCommand(id: "file.copyWholePath", title: L("Copy Path", "复制路径"), symbol: "doc.on.doc", group: .file) { [weak self] in
                self?.copyWholePath()
            },
            // Its name before there were two (#124) was Copy Path: the id and the keys stay.
            AppCommand(id: "file.copyPath", title: L("Copy Relative Path", "复制相对路径"), symbol: "doc.on.doc", group: .file,
                       key: "c", modifiers: [.command, .shift]) { [weak self] in self?.copyPath() },
            AppCommand(id: "file.copyReference", title: L("Copy Path with Line Number", "复制路径和行号"), symbol: "number", group: .file,
                       key: "c", modifiers: [.command, .shift, .option]) { [weak self] in self?.copyPath(withLine: true) },
            // #115: as `git diff` writes it, for a chat with an AI. No key of its own; one can be given in Settings (#74).
            AppCommand(id: "file.copyChange", title: L("Copy Current Change", "复制当前这处变更"), symbol: "doc.on.clipboard",
                       group: .file) { [weak self] in self?.copyCurrentChange() },

            // View
            AppCommand(id: "view.projects", title: L("Sidebar", "侧边栏"), symbol: "sidebar.left", group: .view,
                       key: "s", modifiers: [.command, .control]) { [weak self] in self?.toggleSidebar() },
            AppCommand(id: "view.files", title: L("Project Files", "项目文件"), symbol: "folder", group: .view,
                       key: "1", modifiers: .command) { [weak self] in self?.toggleFileTree() },
            AppCommand(id: "view.changes", title: L("Local Changes", "本地变更"), symbol: "list.bullet.indent", group: .view,
                       key: "0", modifiers: .command) { [weak self] in self?.toggleTab(.changes) },
            AppCommand(id: "view.log", title: L("Git Log", "提交历史"), symbol: "clock.arrow.circlepath", group: .view,
                       key: "9", modifiers: .command) { [weak self] in self?.toggleTab(.log) },
            AppCommand(id: "view.terminal", title: L("Terminal", "终端"), symbol: "terminal", group: .view,
                       key: KeyLabel.function(12), modifiers: .option) { [weak self] in self?.terminals.toggle() },
            AppCommand(id: "view.viewer", title: L("Diff (Show/Hide)", "diff（显示 / 隐藏）"), symbol: "doc.text.magnifyingglass",
                       group: .view) { [weak self] in self?.toggleViewer() },
            AppCommand(id: "view.maximize", title: L("Diff Only", "只看 diff"), symbol: "arrow.up.left.and.arrow.down.right",
                       group: .view, key: KeyLabel.function(12), modifiers: [.command, .shift]) { [weak self] in self?.toggleMaximizeViewer() },
            // Above Changes and the diff (#165), and the file tree beside Changes and Log (#167).
            AppCommand(id: "view.graph", title: L("Pin or Unpin the Git Graph", "固定 / 取消固定 Git 树"), symbol: "pin", group: .view,
                       isEnabled: { [weak self] in self?.availableRegions.contains(.graph) == true }) { [weak self] in self?.toggleGraph() },
            AppCommand(id: "view.treePlace", title: L("Move the File Tree: Sidebar / Tab Beside Changes", "切换文件树的位置：侧边栏 / 变更旁的标签"),
                       symbol: "folder", group: .view) { [weak self] in
                guard let self else { return }
                self.setTreeInList(!self.settings.treeInList)
            },
            // No key of its own: ⌘W closes the window or the terminal's tab. One can be given in Settings (#74).
            // With files open in tabs (#120), the tab on screen.
            AppCommand(id: "view.closeFile", title: L("Close File", "关闭文件"), symbol: "xmark", group: .view,
                       isEnabled: { viewer.request != nil }) { [weak self] in self?.closeViewerFile() },
        ]
        all += WindowLayout.Preset.allCases.map { preset in
            // Each floor plan (#43), by name: "Layout: Terminal Right".
            AppCommand(id: "view.layout.\(preset.rawValue)", title: L("Layout: ", "布局：") + preset.title,
                       symbol: "rectangle.3.group", group: .view) { [weak self] in self?.setLayout(preset) }
        }
        all += [
            AppCommand(id: "view.unified", title: L("Toggle Side-by-Side / Unified", "切换 并排 / 合并 视图"), symbol: "rectangle.split.2x1",
                       group: .view, key: "v", modifiers: [.command, .option], separatorBefore: true) { viewer.toggleUnified() },
            AppCommand(id: "view.whitespace", title: L("Ignore Whitespace", "忽略空白差异"), symbol: "space", group: .view,
                       key: "w", modifiers: [.command, .option]) { viewer.toggleWhitespace() },
            AppCommand(id: "view.fold", title: L("Collapse Unchanged Lines", "折叠未变更的行"), symbol: "arrow.down.and.line.horizontal.and.arrow.up",
                       group: .view) { viewer.toggleFolding() },
            // Blocks of code (#114), with the IDE's keys.
            AppCommand(id: "view.foldBlock", title: L("Collapse Block", "折叠代码块"), symbol: "chevron.right", group: .view,
                       key: "-", modifiers: .command, isEnabled: { viewer.canFoldCode }) { viewer.foldBlock() },
            AppCommand(id: "view.unfoldBlock", title: L("Expand Block", "展开代码块"), symbol: "chevron.down", group: .view,
                       key: "=", modifiers: .command, isEnabled: { viewer.canFoldCode }) { viewer.unfoldBlock() },
            AppCommand(id: "view.foldAll", title: L("Collapse All Blocks", "全部折叠"), symbol: "chevron.right.2", group: .view,
                       key: "-", modifiers: [.command, .shift], isEnabled: { viewer.canFoldCode }) { viewer.foldAllBlocks() },
            AppCommand(id: "view.unfoldAll", title: L("Expand All Blocks", "全部展开"), symbol: "chevron.down.2", group: .view,
                       key: "=", modifiers: [.command, .shift], isEnabled: { viewer.canFoldCode }) { viewer.unfoldAllBlocks() },
            AppCommand(id: "view.wrap", title: L("Soft-Wrap Lines", "自动换行"), symbol: "arrow.turn.down.left", group: .view) { viewer.toggleWrap() },
            AppCommand(id: "view.minimap", title: L("Show or Hide the Minimap", "显示 / 隐藏代码缩略图"), symbol: "sidebar.right", group: .view) { viewer.toggleMinimap() },
            AppCommand(id: "view.markdown", title: L("Switch Markdown View: Rendered / Side by Side / Source", "切换 Markdown 视图：渲染 / 并排 / 源码"),
                       symbol: "doc.richtext", group: .view, key: "m", modifiers: [.command, .shift],
                       isEnabled: { viewer.markdownMode != nil }) { viewer.cycleMarkdownMode() },
            AppCommand(id: "view.grouping", title: L("Group Files: Folders, Flat, or Modules", "文件分组：目录 / 平铺 / 模块"), symbol: "list.bullet", group: .view) { [weak self] in
                self?.cycleGrouping()
            },
            AppCommand(id: "view.foldList", title: L("Collapse the File Groups", "收起文件分组"), symbol: "arrow.down.right.and.arrow.up.left", group: .view) { [weak self] in
                self?.foldAllGroups()
            },
            AppCommand(id: "view.unfoldList", title: L("Expand the File Groups", "展开文件分组"), symbol: "arrow.up.left.and.arrow.down.right", group: .view) { [weak self] in
                self?.unfoldAllGroups()
            },
            AppCommand(id: "view.testsApart", title: L("Group Tests and Images Separately", "测试和图片单独分组"), symbol: "testtube.2", group: .view) { [weak self] in
                self?.toggleFilesApart()
            },
            // The projects' list (#132), as its header's buttons do; during a search, what the search found.
            AppCommand(id: "projects.expandAll", title: L("Expand All Projects", "全部展开项目"), symbol: "arrow.up.and.line.horizontal.and.arrow.down",
                       group: .view, isEnabled: { [weak self] in self?.canExpandAllProjects == true }) { [weak self] in self?.expandAllProjects() },
            AppCommand(id: "projects.collapseAll", title: L("Collapse All Projects", "全部折叠项目"), symbol: "arrow.down.and.line.horizontal.and.arrow.up",
                       group: .view, isEnabled: { [weak self] in self?.canCollapseAllProjects == true }) { [weak self] in self?.collapseAllProjects() },
            AppCommand(id: "view.fontUp", title: L("Increase Font Size", "增大字号"), symbol: "textformat.size.larger", group: .view,
                       key: ".", modifiers: [.control, .shift], separatorBefore: true) { viewer.changeFontSize(by: 1) },
            AppCommand(id: "view.fontDown", title: L("Decrease Font Size", "减小字号"), symbol: "textformat.size.smaller", group: .view,
                       key: ",", modifiers: [.control, .shift]) { viewer.changeFontSize(by: -1) },
            AppCommand(id: "view.uiFontUp", title: L("Increase Interface Font Size", "增大界面字号"), symbol: "plus.magnifyingglass", group: .view) { [weak self] in
                self?.changeInterfaceFontSize(by: 1)
            },
            AppCommand(id: "view.uiFontDown", title: L("Decrease Interface Font Size", "减小界面字号"), symbol: "minus.magnifyingglass", group: .view) { [weak self] in
                self?.changeInterfaceFontSize(by: -1)
            },
            AppCommand(id: "view.theme", title: L("Switch Light / Dark Theme", "切换 浅色 / 深色 主题"), symbol: "circle.lefthalf.filled", group: .view) { [weak self] in
                guard let self else { return }
                let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                self.settings.appearance = dark ? .light : .dark
                self.settings.save()
                self.settings.applyAppearance()
            },

            // Navigate
            AppCommand(id: "nav.everywhere", title: L("Search Everywhere", "随处搜索"), symbol: "magnifyingglass", group: .navigate,
                       shortcutLabel: "⇧⇧") { [weak self] in self?.showQuickOpen(.all) },
            AppCommand(id: "nav.file", title: L("Go to File…", "查找文件…"), symbol: "doc.text.magnifyingglass", group: .navigate,
                       key: "o", modifiers: [.command, .shift]) { [weak self] in self?.showQuickOpen(.files) },
            AppCommand(id: "nav.findInPath", title: L("Find in Files…", "在文件中查找…"), symbol: "text.magnifyingglass", group: .navigate,
                       key: "f", modifiers: [.command, .shift]) { [weak self] in self?.showFindInPath() },
            AppCommand(id: "nav.action", title: L("Find Action…", "查找操作…"), symbol: "command", group: .navigate,
                       key: "a", modifiers: [.command, .shift]) { [weak self] in self?.showQuickOpen(.actions) },
            AppCommand(id: "nav.recent", title: L("Recent Files", "最近的文件"), symbol: "clock", group: .navigate,
                       key: "e", modifiers: .command) { [weak self] in self?.showQuickOpen(.recent) },
            AppCommand(id: "nav.line", title: L("Go to Line…", "跳转到行…"), symbol: "arrow.right.to.line", group: .navigate,
                       key: "l", modifiers: .command) { [weak self] in
                guard let self, self.viewer.isTextDocument else { return }
                self.present(.goToLine)
            },
            AppCommand(id: "nav.outline", title: L("Markdown Outline…", "Markdown 大纲…"), symbol: "list.bullet.indent", group: .navigate,
                       key: KeyLabel.function(12), modifiers: .command, isEnabled: { viewer.markdownMode != nil }) { [weak self] in
                guard let self, self.viewer.markdownMode != nil else { return }
                self.present(.outline)
            },
            AppCommand(id: "nav.nextDiff", title: L("Next Difference", "下一处差异"), symbol: "arrow.down", group: .navigate,
                       key: KeyLabel.function(7), separatorBefore: true) { viewer.stepDifference(1) },
            AppCommand(id: "nav.prevDiff", title: L("Previous Difference", "上一处差异"), symbol: "arrow.up", group: .navigate,
                       key: KeyLabel.function(7), modifiers: .shift) { viewer.stepDifference(-1) },
            // In the IDE these keys mean "next tab" wherever you are; with a terminal focused they walk the terminals.
            AppCommand(id: "nav.nextFile", title: L("Compare Next File", "下一个文件"), symbol: "arrow.right.doc.on.clipboard", group: .navigate,
                       key: "]", modifiers: [.command, .shift]) { [weak self] in
                guard let self, !self.terminals.cycle(1) else { return }
                self.stepFile(1)
            },
            AppCommand(id: "nav.prevFile", title: L("Compare Previous File", "上一个文件"), symbol: "arrow.left.doc.on.clipboard", group: .navigate,
                       key: "[", modifiers: [.command, .shift]) { [weak self] in
                guard let self, !self.terminals.cycle(-1) else { return }
                self.stepFile(-1)
            },
            // The files open above the viewer (#120), as an editor steps its tabs; with a terminal focused, the
            // terminal's own tabs, as these keys always did there.
            AppCommand(id: "nav.nextFileTab", title: L("Next File Tab", "下一个文件标签"), symbol: "chevron.right.2", group: .navigate,
                       key: "\t", modifiers: .control,
                       isEnabled: { [weak self] in self?.canStepTabs == true }) { [weak self] in
                guard let self, !self.terminals.cycle(1) else { return }
                self.stepTab(1)
            },
            AppCommand(id: "nav.prevFileTab", title: L("Previous File Tab", "上一个文件标签"), symbol: "chevron.left.2", group: .navigate,
                       key: "\t", modifiers: [.control, .shift],
                       isEnabled: { [weak self] in self?.canStepTabs == true }) { [weak self] in
                guard let self, !self.terminals.cycle(-1) else { return }
                self.stepTab(-1)
            },
            AppCommand(id: "nav.locate", title: L("Select Opened File in Tree", "在文件树中定位当前文件"), symbol: "scope", group: .navigate,
                       key: KeyLabel.function(1), modifiers: .option) { [weak self] in self?.locateInTree() },
            AppCommand(id: "view.ignoredFiles", title: L("Show Ignored Files in Tree", "在文件树中显示被忽略的文件"), symbol: "eye",
                       group: .view) { [weak self] in self?.toggleIgnoredFiles() },
            AppCommand(id: "view.fileDetails", title: L("Show File Details in Tree", "在文件树中显示文件详情"), symbol: "list.bullet.rectangle",
                       group: .view) { [weak self] in self?.toggleFileDetails() },
            AppCommand(id: "nav.showDiff", title: L("Show Diff", "查看差异"), symbol: "arrow.left.arrow.right", group: .navigate,
                       key: "d", modifiers: .command, separatorBefore: true) { [weak self] in self?.focusViewer() },
            AppCommand(id: "nav.nextProject", title: L("Next Project", "下一个项目"), symbol: "chevron.down.square", group: .navigate,
                       key: "]", modifiers: [.command, .option]) { [weak self] in self?.selectProject(offset: 1) },
            AppCommand(id: "nav.prevProject", title: L("Previous Project", "上一个项目"), symbol: "chevron.up.square", group: .navigate,
                       key: "[", modifiers: [.command, .option]) { [weak self] in self?.selectProject(offset: -1) },
            // No key of its own: one can be given in Settings (#155).
            AppCommand(id: "nav.searchProjects", title: L("Search Projects…", "搜索项目…"), symbol: "magnifyingglass", group: .navigate,
                       isEnabled: { [weak self] in self?.projects.isEmpty == false }) { [weak self] in self?.searchProjects() },
            // As in a browser, while the projects show as tabs (#64); else the keys go on to the view with the keyboard.
            AppCommand(id: "nav.nextTab", title: L("Next Project Tab", "下一个项目标签"), symbol: "chevron.right.square", group: .navigate,
                       key: KeyLabel.rightArrow, modifiers: [.command, .option],
                       isEnabled: { [weak self] in self?.hasProjectTabs == true }) { [weak self] in self?.selectTab(offset: 1) },
            AppCommand(id: "nav.prevTab", title: L("Previous Project Tab", "上一个项目标签"), symbol: "chevron.left.square", group: .navigate,
                       key: KeyLabel.leftArrow, modifiers: [.command, .option],
                       isEnabled: { [weak self] in self?.hasProjectTabs == true }) { [weak self] in self?.selectTab(offset: -1) },
            AppCommand(id: "help.keymap", title: L("Keymap…", "快捷键…"), symbol: "keyboard", group: .navigate,
                       key: "/", modifiers: .command, separatorBefore: true) { [weak self] in self?.present(.keymap) },

            // Git. Dif reads the repository and otherwise leaves it alone; these are the exceptions.
            AppCommand(id: "git.commit", title: L("Commit…", "提交…"), symbol: "checkmark.circle", group: .git,
                       key: "k", modifiers: .command) { [weak self] in self?.commitShortcut() },
            AppCommand(id: "git.commitPush", title: L("Commit and Push…", "提交并推送…"), symbol: "arrow.up.circle", group: .git,
                       key: "k", modifiers: [.command, .option]) { [weak self] in self?.commitCurrent(thenPush: true) },
            AppCommand(id: "git.amend", title: L("Amend Last Commit", "修改上次提交 (Amend)"), symbol: "pencil.circle",
                       group: .git) { [weak self] in self?.toggleAmend() },
            AppCommand(id: "git.stagingArea", title: L("Use the Staging Area (On/Off)", "使用暂存区（开 / 关）"), symbol: "tray.2",
                       group: .git) { [weak self] in
                guard let self else { return }
                self.setStagingArea(!self.settings.useStagingArea)
            },
            AppCommand(id: "git.generateMessage", title: L("Generate Commit Message with AI", "用 AI 生成提交说明"), symbol: "sparkles",
                       group: .git) { [weak self] in self?.generateCommitMessage() },
            AppCommand(id: "git.reviewHead", title: L("Review Last Commit with AI", "用 AI 审查上次提交"), symbol: "text.magnifyingglass",
                       group: .git) { [weak self] in self?.reviewLastCommit() },
            AppCommand(id: "git.undoCommit", title: L("Undo Last Commit", "撤销上次提交"), symbol: "arrow.uturn.backward.circle",
                       group: .git) { [weak self] in self?.undoLastCommit() },
            AppCommand(id: "git.push", title: L("Push…", "推送…"), symbol: "arrow.up", group: .git,
                       key: "k", modifiers: [.command, .shift], separatorBefore: true) { [weak self] in self?.push() },
            AppCommand(id: "git.pull", title: L("Update Project (Pull)…", "更新项目 (拉取)…"), symbol: "arrow.down", group: .git) { [weak self] in
                self?.askToPull()
            },
            AppCommand(id: "git.fetch", title: L("Fetch", "获取远程更新"), symbol: "arrow.triangle.2.circlepath", group: .git) { [weak self] in
                self?.fetch()
            },
            AppCommand(id: "git.remotes", title: L("Manage Remotes…", "管理远程仓库…"), symbol: "network", group: .git) { [weak self] in
                self?.manageRemotes()
            },
            AppCommand(id: "git.newBranch", title: L("New Branch…", "新建分支…"), symbol: "arrow.triangle.branch", group: .git) { [weak self] in
                self?.newBranch()
            },
            AppCommand(id: "git.renameBranch", title: L("Rename Current Branch…", "重命名当前分支…"), symbol: "pencil", group: .git) { [weak self] in
                self?.renameCurrentBranch()
            },
            // The word as well where the title is Chinese: 标签 is a tab too, and "tag" is what is typed in Find Action (#158).
            AppCommand(id: "git.newTag", title: L("New Tag…", "新建标签 (Tag)…"), symbol: "tag", group: .git,
                       isEnabled: { [weak self] in self?.currentProject != nil }) { [weak self] in self?.newTag() },
            // As the IDE's Git ▸ Merge… (#133): pick a branch, tick git's options.
            AppCommand(id: "git.merge", title: L("Merge…", "合并…"), symbol: "arrow.triangle.merge", group: .git,
                       isEnabled: { [weak self] in self?.currentProject != nil }) { [weak self] in self?.showMergePicker() },
            // Git Flow (#116): a submenu of the Git menu; "Git Flow: …" in Find Action.
            AppCommand(id: "git.flow.init", title: L("Git Flow: Initialize…", "Git Flow：初始化…"), symbol: "arrow.triangle.branch",
                       group: .git, separatorBefore: true, submenu: "Git Flow", menuTitle: L("Initialize Git Flow…", "初始化 Git Flow…"),
                       isEnabled: { [weak self] in self?.currentProject != nil }) { [weak self] in self?.initGitFlow() },
        ]
        all += GitFlow.Kind.allCases.flatMap { kind -> [AppCommand] in
            [AppCommand(id: "git.flow.start." + kind.rawValue, title: "Git Flow" + L(": ", "：") + Self.flowStartTitle(kind),
                        symbol: "arrow.triangle.branch", group: .git, separatorBefore: true, submenu: "Git Flow",
                        menuTitle: Self.flowStartTitle(kind), isEnabled: { [weak self] in self?.currentProject != nil }) { [weak self] in
                 self?.startFlow(kind)
             },
             AppCommand(id: "git.flow.finish." + kind.rawValue, title: "Git Flow" + L(": ", "：") + Self.flowFinishTitle(kind),
                        symbol: "arrow.triangle.merge", group: .git, submenu: "Git Flow", menuTitle: Self.flowFinishTitle(kind),
                        isEnabled: { [weak self] in self?.canFinishFlow(kind) ?? false }) { [weak self] in
                 self?.finishFlow(kind)
             }]
        }
        all += [
            AppCommand(id: "git.stash", title: L("Stash Changes…", "Stash 改动…"), symbol: "tray.and.arrow.down", group: .git,
                       separatorBefore: true) { [weak self] in self?.stashChanges() },
            AppCommand(id: "git.stashes", title: L("Stashes…", "Stash 列表…"), symbol: "tray.full", group: .git) { [weak self] in
                self?.showStashes()
            },
            AppCommand(id: "git.continue", title: L("Continue Merge / Rebase", "继续合并 / 变基"), symbol: "play.circle", group: .git,
                       separatorBefore: true) { [weak self] in
                self?.continueOperation()
            },
            AppCommand(id: "git.abort", title: L("Abort Merge / Rebase…", "中止合并 / 变基…"), symbol: "xmark.octagon", group: .git) { [weak self] in
                self?.abortOperation()
            },
            AppCommand(id: "git.graph", title: L("Branches and Git Graph…", "分支与 Git 树…"), symbol: "point.3.connected.trianglepath.dotted", group: .git,
                       key: "b", modifiers: [.command, .option], separatorBefore: true) { [weak self] in self?.toggleGitGraph() },
            AppCommand(id: "git.annotate", title: L("Annotate with Git Blame", "逐行追溯 (Blame)"), symbol: "person.text.rectangle",
                       group: .git, separatorBefore: true) { viewer.toggleAnnotate() },
            AppCommand(id: "git.history", title: L("Show History for Current File", "查看当前文件的历史"), symbol: "clock.arrow.circlepath",
                       group: .git) { [weak self] in self?.showHistoryForCurrentFile() },
            AppCommand(id: "git.historySelection", title: L("Show History for Selection", "查看所选内容的历史"),
                       symbol: "text.line.first.and.arrowtriangle.forward", group: .git) { [weak self] in self?.showHistoryForSelection() },
            AppCommand(id: "git.compare", title: L("Compare with Branch…", "与分支比较…"), symbol: "arrow.left.arrow.right",
                       group: .git) { [weak self] in self?.showComparePicker() },
            AppCommand(id: "git.endCompare", title: L("Stop Comparing", "退出比较"), symbol: "xmark.circle", group: .git) { [weak self] in
                self?.endComparison()
            },
            AppCommand(id: "git.rollback", title: L("Rollback…", "回滚…"), symbol: "arrow.uturn.backward", group: .git,
                       key: "z", modifiers: [.command, .option], separatorBefore: true) { [weak self] in self?.rollbackInContext() },
            AppCommand(id: "git.rollbackHunk", title: L("Rollback Current Change", "回滚当前这处变更"), symbol: "arrow.uturn.backward.square",
                       group: .git) { [weak self] in self?.rollbackCurrentHunk() },
            AppCommand(id: "git.delete", title: L("Delete New Files…", "删除新增的文件…"), symbol: "trash", group: .git,
                       shortcutLabel: "⌫") { [weak self] in self?.deleteInContext() },
            AppCommand(id: "git.undo", title: L("Undo Rollback / Delete", "撤销回滚 / 删除"), symbol: "arrow.uturn.forward", group: .git,
                       shortcutLabel: "⌘Z", separatorBefore: true) { [weak self] in self?.undoEdit() },

            // Terminal
            AppCommand(id: "term.new", title: L("New Terminal Tab", "新建终端标签"), symbol: "plus.rectangle", group: .terminal,
                       key: "t", modifiers: .command) { [weak self] in self?.terminals.newTab() },
            AppCommand(id: "term.newHome", title: L("New Terminal Tab in Home Folder", "在主目录新建终端标签"), symbol: "house",
                       group: .terminal) { [weak self] in self?.terminals.openHome() },
            // As in the IDE (Maximize Tool Window): the terminals fill the window, and go back.
            AppCommand(id: "term.maximize", title: L("Maximize Terminal", "最大化终端"), symbol: "arrow.up.left.and.arrow.down.right",
                       group: .terminal, key: "'", modifiers: [.command, .shift]) { [weak self] in self?.terminals.toggleMaximized() },
            // As in Terminal; ⌘1–⌘9 pick a tab by its place while a terminal has the keyboard.
            AppCommand(id: "term.nextTab", title: L("Next Terminal Tab", "下一个终端标签"), symbol: "chevron.down", group: .terminal,
                       shortcutLabel: "⌃⇥") { [weak self] in _ = self?.terminals.cycle(1) },
            AppCommand(id: "term.prevTab", title: L("Previous Terminal Tab", "上一个终端标签"), symbol: "chevron.up", group: .terminal,
                       shortcutLabel: "⌃⇧⇥") { [weak self] in _ = self?.terminals.cycle(-1) },
            // Panes of a tab (#121), with iTerm2's keys; ⌥⌘ with the arrows, its way between panes, switches project tabs here.
            AppCommand(id: "term.splitRight", title: L("Split Terminal Right", "终端向右分屏"), symbol: "rectangle.split.2x1", group: .terminal,
                       key: "d", modifiers: .command, separatorBefore: true, inTerminal: true,
                       isEnabled: { [weak self] in self?.terminals.focusedID != nil }) { [weak self] in self?.terminals.split(.row) },
            AppCommand(id: "term.splitDown", title: L("Split Terminal Down", "终端向下分屏"), symbol: "rectangle.split.1x2", group: .terminal,
                       key: "d", modifiers: [.command, .shift], inTerminal: true,
                       isEnabled: { [weak self] in self?.terminals.focusedID != nil }) { [weak self] in self?.terminals.split(.column) },
            paneCommand("term.paneLeft", L("Go to Terminal Pane on the Left", "切到左边的终端分屏"), L("Left", "左边"), "arrow.left",
                        KeyLabel.leftArrow, [.control, .command]) { $0.moveFocus(.left) },
            paneCommand("term.paneRight", L("Go to Terminal Pane on the Right", "切到右边的终端分屏"), L("Right", "右边"), "arrow.right",
                        KeyLabel.rightArrow, [.control, .command]) { $0.moveFocus(.right) },
            paneCommand("term.paneUp", L("Go to Terminal Pane Above", "切到上边的终端分屏"), L("Above", "上边"), "arrow.up",
                        KeyLabel.upArrow, [.control, .command]) { $0.moveFocus(.up) },
            paneCommand("term.paneDown", L("Go to Terminal Pane Below", "切到下边的终端分屏"), L("Below", "下边"), "arrow.down",
                        KeyLabel.downArrow, [.control, .command]) { $0.moveFocus(.down) },
            paneCommand("term.nextPane", L("Next Terminal Pane", "下一个终端分屏"), L("Next", "下一个"), "chevron.forward.square",
                        "]", .command) { $0.stepPane(1) },
            paneCommand("term.prevPane", L("Previous Terminal Pane", "上一个终端分屏"), L("Previous", "上一个"), "chevron.backward.square",
                        "[", .command) { $0.stepPane(-1) },
            AppCommand(id: "term.focus", title: L("Focus Terminal", "聚焦终端"), symbol: "terminal", group: .terminal) { [weak self] in
                self?.terminals.focusActive()
            },
            AppCommand(id: "term.editScripts", title: L("Edit Project Scripts…", "编辑项目脚本…"), symbol: "play.rectangle", group: .terminal,
                       isEnabled: { [weak self] in
                guard let self, let project = self.currentProject else { return false }
                return self.canRunScripts(in: project)
            }) { [weak self] in
                guard let self, let project = self.currentProject else { return }
                self.editScripts(of: project)
            },
            AppCommand(id: "term.insertPath", title: L("Insert File Path into Terminal", "把当前文件路径插入终端"), symbol: "text.insert", group: .terminal,
                       key: "t", modifiers: [.command, .option]) { [weak self] in self?.insertReferenceInTerminal() },
            // ⌘K belongs to Commit; with a terminal focused, Commit hands it to the terminal.
            AppCommand(id: "term.clear", title: L("Clear Terminal", "清空终端"), symbol: "clear", group: .terminal,
                       shortcutLabel: "⌘K", separatorBefore: true) { [weak self] in self?.terminals.clearFocused() },
            AppCommand(id: "term.close", title: L("Close Terminal Pane or Tab", "关闭终端分屏或标签"), symbol: "xmark.rectangle", group: .terminal) { [weak self] in
                _ = self?.terminals.closeFocused()
            },
        ]
        // The whole list, not only the last part added to it.
        return all
        .filter { AppEnvironment.hasTerminal || ($0.group != .terminal && $0.id != "view.terminal") }
        // The sandbox runs no ssh, and writes only in folders granted one by one.
        .filter { !AppEnvironment.isAppStore || !["project.addSSH", "project.clone"].contains($0.id) }
        .filter { AppEnvironment.canOpenEditors || !["file.openInEditor", "project.openInEditor"].contains($0.id) }
        .filter { AppEnvironment.canRunAI || !["git.generateMessage", "git.reviewHead"].contains($0.id) }
        .filter { settings.offersReview || $0.id != "git.reviewHead" }
        + editionCommands
    }

    /// The scripts the current project runs (#121), for Find Action: not in the menu bar, nor given keys, as they come and go with
    /// the project.
    var scriptCommands: [AppCommand] {
        guard let project = currentProject, canRunScripts(in: project) else { return [] }
        return scripts(of: project).enumerated().map { index, script in
            AppCommand(id: "script.\(index)." + script.name, title: L("Run Script: \(script.name)", "运行脚本：\(script.name)"), symbol: "play",
                       group: .terminal) { [weak self, weak project] in
                if let self, let project { self.runScript(script, in: project) }
            }
        }
    }

    /// The commands a search in Find Action finds, for what was typed in lower case. In a Chinese interface their
    /// English names count as well, as people know git's words ("push", "fetch"): `english` is the name of one found by
    /// that alone, to be shown beside the other.
    ///
    /// First come the names that begin with what was typed, "Push…" before "Commit and Push…", then those in which a word
    /// does, "New Tag…" before "Staging Area"; of those alike, the ones on screen before the English ones, and then as
    /// the menus have them.
    func commands(named typed: String) -> [(command: AppCommand, english: String?)] {
        let offered = offeredCommands
        var english: [String: String] = [:]
        if Localization.isChinese {
            let same = Localization.speaking(chinese: false) { offeredCommands }
            english = Dictionary(same.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        }
        var found = [[(command: AppCommand, english: String?)]](repeating: [], count: 6)
        for command in offered {
            let shown = AppCommand.place(of: typed, in: command.title).map { $0 * 2 }
            let other = english[command.id].flatMap { AppCommand.place(of: typed, in: $0) }.map { $0 * 2 + 1 }
            guard let place = [shown, other].compactMap({ $0 }).min() else { continue }
            found[place].append((command, place == other ? english[command.id] : nil))
        }
        return found.flatMap { $0 }
    }

    /// The App Store edition reaches only the folders it was given.
    private var editionCommands: [AppCommand] {
        guard FolderAccess.shared.isNeeded else { return [] }
        return [
            AppCommand(id: "project.grantAccess", title: L("Grant Folder Access…", "授权访问文件夹…"), symbol: "lock.open", group: .file,
                       separatorBefore: true) { [weak self] in self?.presentGrantFolderAccess() },
        ]
    }
}
