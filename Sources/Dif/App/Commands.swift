import AppKit

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem, NSMenuItemValidation {
    private var handler: (() -> Void)?
    /// Whether it can run now. A disabled item also lets its key through to the view that has the keyboard.
    var enabledWhen: (() -> Bool)?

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
    /// Whether the command can run now; its key goes on to the view with the keyboard while it cannot.
    var isEnabled: (() -> Bool)?
    let action: () -> Void

    var shortcut: String {
        shortcutLabel ?? KeyLabel.describe(key: key, modifiers: modifiers)
    }

    /// Its keys are handled outside the menu (double Shift, ⌫ in a list), so they can't be changed (#74).
    var isFixed: Bool { shortcutLabel != nil }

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
    /// Every command, with the user's own shortcuts (#74) in place of the defaults.
    var commands: [AppCommand] { Keymap.apply(settings.shortcuts, to: defaultCommands) }

    /// Shortcuts mirror Android Studio's default macOS keymap wherever an equivalent action exists.
    var defaultCommands: [AppCommand] {
        let viewer = self.viewer
        return [
            // File
            AppCommand(id: "project.add", title: L("Add Project…", "添加项目…"), symbol: "plus.rectangle.on.folder", group: .file,
                       key: "n", modifiers: .command) { [weak self] in self?.presentAddProject() },
            // A repository on another computer, over SSH (#13).
            AppCommand(id: "project.addSSH", title: L("Add Repository over SSH…", "通过 SSH 添加仓库…"), symbol: "network",
                       group: .file) { [weak self] in self?.presentAddSSHProject() },
            // A folder's repositories in a window of their own, leaving this window's list as it is (#27).
            AppCommand(id: "project.openWindow", title: L("Open Folder in New Window…", "在新窗口中打开文件夹…"), symbol: "macwindow.badge.plus",
                       group: .file) { [weak self] in self?.presentOpenFolderWindow() },
            AppCommand(id: "git.refresh", title: L("Refresh", "刷新"), symbol: "arrow.clockwise", group: .file,
                       key: "r", modifiers: .command) { [weak self] in self?.refreshCurrent() },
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
            AppCommand(id: "file.copyPath", title: L("Copy Path", "复制路径"), symbol: "doc.on.doc", group: .file,
                       key: "c", modifiers: [.command, .shift]) { [weak self] in self?.copyPath() },
            AppCommand(id: "file.copyReference", title: L("Copy Path with Line Number", "复制路径和行号"), symbol: "number", group: .file,
                       key: "c", modifiers: [.command, .shift, .option]) { [weak self] in self?.copyPath(withLine: true) },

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
        ] + WindowLayout.Preset.allCases.map { preset in
            // Each floor plan (#43), by name: "Layout: Terminal Right".
            AppCommand(id: "view.layout.\(preset.rawValue)", title: L("Layout: ", "布局：") + preset.title,
                       symbol: "rectangle.3.group", group: .view) { [weak self] in self?.setLayout(preset) }
        } + [
            AppCommand(id: "view.unified", title: L("Toggle Side-by-Side / Unified", "切换 并排 / 合并 视图"), symbol: "rectangle.split.2x1",
                       group: .view, key: "v", modifiers: [.command, .option], separatorBefore: true) { viewer.toggleUnified() },
            AppCommand(id: "view.whitespace", title: L("Ignore Whitespace", "忽略空白差异"), symbol: "space", group: .view,
                       key: "w", modifiers: [.command, .option]) { viewer.toggleWhitespace() },
            AppCommand(id: "view.fold", title: L("Collapse Unchanged Lines", "折叠未变更的行"), symbol: "arrow.down.and.line.horizontal.and.arrow.up",
                       group: .view) { viewer.toggleFolding() },
            AppCommand(id: "view.wrap", title: L("Soft-Wrap Lines", "自动换行"), symbol: "arrow.turn.down.left", group: .view) { viewer.toggleWrap() },
            AppCommand(id: "view.markdown", title: L("Switch Markdown View: Rendered / Side by Side / Source", "切换 Markdown 视图：渲染 / 并排 / 源码"),
                       symbol: "doc.richtext", group: .view, key: "m", modifiers: [.command, .shift],
                       isEnabled: { viewer.markdownMode != nil }) { viewer.cycleMarkdownMode() },
            AppCommand(id: "view.flat", title: L("Toggle Tree / Flat List", "切换 目录树 / 平铺列表"), symbol: "list.bullet", group: .view) { [weak self] in
                guard let self else { return }
                self.settings.flatList.toggle()
                self.settings.save()
            },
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
            AppCommand(id: "nav.locate", title: L("Select Opened File in Tree", "在文件树中定位当前文件"), symbol: "scope", group: .navigate,
                       key: KeyLabel.function(1), modifiers: .option) { [weak self] in self?.locateInTree() },
            AppCommand(id: "view.ignoredFiles", title: L("Show Ignored Files in Tree", "在文件树中显示被忽略的文件"), symbol: "eye",
                       group: .view) { [weak self] in self?.toggleIgnoredFiles() },
            AppCommand(id: "nav.showDiff", title: L("Show Diff", "查看差异"), symbol: "arrow.left.arrow.right", group: .navigate,
                       key: "d", modifiers: .command, separatorBefore: true) { [weak self] in self?.focusViewer() },
            AppCommand(id: "nav.nextProject", title: L("Next Project", "下一个项目"), symbol: "chevron.down.square", group: .navigate,
                       key: "]", modifiers: [.command, .option]) { [weak self] in self?.selectProject(offset: 1) },
            AppCommand(id: "nav.prevProject", title: L("Previous Project", "上一个项目"), symbol: "chevron.up.square", group: .navigate,
                       key: "[", modifiers: [.command, .option]) { [weak self] in self?.selectProject(offset: -1) },
            // As in a browser, while the projects show as tabs (#64); else the keys go on to the view with the keyboard.
            AppCommand(id: "nav.nextTab", title: L("Next Project Tab", "下一个项目标签"), symbol: "chevron.right.square", group: .navigate,
                       key: KeyLabel.rightArrow, modifiers: [.command, .option],
                       isEnabled: { [weak self] in self?.usesTabs == true }) { [weak self] in self?.selectTab(offset: 1) },
            AppCommand(id: "nav.prevTab", title: L("Previous Project Tab", "上一个项目标签"), symbol: "chevron.left.square", group: .navigate,
                       key: KeyLabel.leftArrow, modifiers: [.command, .option],
                       isEnabled: { [weak self] in self?.usesTabs == true }) { [weak self] in self?.selectTab(offset: -1) },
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
            AppCommand(id: "git.pull", title: L("Update Project (Pull)", "更新项目 (拉取)"), symbol: "arrow.down", group: .git) { [weak self] in
                self?.pull()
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
            AppCommand(id: "term.focus", title: L("Focus Terminal", "聚焦终端"), symbol: "terminal", group: .terminal) { [weak self] in
                self?.terminals.focusActive()
            },
            AppCommand(id: "term.insertPath", title: L("Insert File Path into Terminal", "把当前文件路径插入终端"), symbol: "text.insert", group: .terminal,
                       key: "t", modifiers: [.command, .option]) { [weak self] in self?.insertReferenceInTerminal() },
            // ⌘K belongs to Commit; with a terminal focused, Commit hands it to the terminal.
            AppCommand(id: "term.clear", title: L("Clear Terminal", "清空终端"), symbol: "clear", group: .terminal,
                       shortcutLabel: "⌘K", separatorBefore: true) { [weak self] in self?.terminals.clearFocused() },
            AppCommand(id: "term.close", title: L("Close Terminal Tab", "关闭终端标签"), symbol: "xmark.rectangle", group: .terminal) { [weak self] in
                _ = self?.terminals.closeFocused()
            },
        ]
        .filter { AppEnvironment.hasTerminal || ($0.group != .terminal && $0.id != "view.terminal") }
        // The sandbox runs no ssh.
        .filter { !AppEnvironment.isAppStore || $0.id != "project.addSSH" }
        .filter { AppEnvironment.canOpenEditors || !["file.openInEditor", "project.openInEditor"].contains($0.id) }
        .filter { AppEnvironment.canRunAI || !["git.generateMessage", "git.reviewHead"].contains($0.id) }
        + editionCommands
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
