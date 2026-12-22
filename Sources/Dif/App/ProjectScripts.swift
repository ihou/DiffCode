import AppKit

/// A command a project's right-click menu runs in a terminal (#121): "Dev server", `npm run dev`.
struct ProjectScript: Equatable {
    var name: String
    var command: String

    init(name: String, command: String) {
        self.name = name
        self.command = command
    }

    init?(plist: [String: String]) {
        guard let name = plist["name"], let command = plist["command"] else { return nil }
        self.init(name: name, command: command)
    }

    var plist: [String: String] { ["name": name, "command": command] }
}

/// Which projects have a script (#136): all of them, or the one it was added in.
enum ScriptScope: Int, CaseIterable {
    case everyProject, thisProject

    var title: String {
        switch self {
        case .everyProject: return L("All projects", "所有项目")
        case .thisProject: return L("This project only", "仅此项目")
        }
    }
}

/// A project's scripts (#121): its own, and those every project has (#136). They are kept in DiffCode's own settings:
/// nothing is written to the repository. A project's own stay when it leaves the list, for when it is added again.
extension AppStore {
    static let scriptsDialogTag = "scripts"

    /// Whether scripts run there: not in an edition without terminals, nor on a Windows computer over SSH, whose shell
    /// takes none of this.
    func canRunScripts(in project: Project) -> Bool {
        AppEnvironment.hasTerminal && !project.needsAccess && !(project.isRemote && SSH.isDrivePath(project.url.remotePath))
    }

    /// Whose scripts `project` has: its own, or for a worktree those of its repository, listed or not.
    func scriptsOwner(of project: Project) -> String {
        if let main = project.worktreeOf.flatMap({ id in projects.first { $0.id == id } }) { return main.key }
        return Self.mainRepository(gitDirectory: project.gitDirectory) ?? project.key
    }

    /// The repository of a worktree whose git directory is `…/shop/.git/worktrees/feature` (`…/shop`, or a bare
    /// repository's own folder); nil for any other.
    static func mainRepository(gitDirectory: URL?) -> String? {
        guard let folder = gitDirectory?.deletingLastPathComponent(), folder.lastPathComponent == "worktrees" else { return nil }
        let shared = folder.deletingLastPathComponent()
        return (shared.lastPathComponent == ".git" ? shared.deletingLastPathComponent() : shared).projectKey
    }

    /// What the project can run: its own scripts, then those of every project.
    func scripts(of project: Project) -> [ProjectScript] {
        let owner = scriptsOwner(of: project)
        return scripts(.thisProject, owner: owner) + scripts(.everyProject, owner: owner)
    }

    func scripts(_ scope: ScriptScope, of project: Project) -> [ProjectScript] { scripts(scope, owner: scriptsOwner(of: project)) }

    private func scripts(_ scope: ScriptScope, owner: String) -> [ProjectScript] {
        scope == .everyProject ? settings.globalScripts : settings.projectScripts[owner] ?? []
    }

    private func setScripts(_ scripts: [ProjectScript], _ scope: ScriptScope, owner: String) {
        switch scope {
        case .everyProject: settings.globalScripts = scripts
        case .thisProject: settings.projectScripts[owner] = scripts.isEmpty ? nil : scripts
        }
        settings.save()
    }

    // MARK: Running

    /// Runs a script in a terminal tab of its own, named after it, in the project's folder.
    func runScript(_ script: ProjectScript, in project: Project) {
        run(named: script.name, banner: script.command, in: project) { shell in
            if let target = project.url.sshTarget {
                return ScriptCommand.remoteLine(command: script.command, target: target, directory: project.url.remotePath)
            }
            return ScriptCommand.localLine(command: script.command, shell: shell)
        }
    }

    /// ▶ beside the first line of a script: the file runs the same way, from the project's folder.
    func runFile(_ path: String, firstLine: String, in project: Project) {
        guard let file = ScriptCommand.fileLine(path: path, firstLine: firstLine) else { return }
        run(named: (path as NSString).lastPathComponent, banner: ScriptCommand.fileWord(path), in: project) { shell in
            if let target = project.url.sshTarget {
                return ScriptCommand.remoteLine(file: file, target: target, directory: project.url.remotePath)
            }
            return ScriptCommand.localLine(file: file, shell: shell)
        }
    }

    private func run(named name: String, banner: String, in project: Project, line: @escaping (Shell.Launch) -> String) {
        // What was typed goes to the file first: it may be the script, or what the script builds.
        guard canRunScripts(in: project), viewer.saveEdits() else { return }
        Task { @MainActor [weak self, weak project] in
            // Over SSH the file is on its way there.
            let deadline = Date().addingTimeInterval(10)
            while let self, !self.viewer.remoteWritesOnTheirWay.isEmpty, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            guard let self, let project, self.projects.contains(where: { $0.id == project.id }) else { return }
            if project.id != self.selectedProjectID { self.select(project) }
            let start = TerminalStart(line: line(Shell.launch(self.settings.terminalShell)), banner: "$ " + banner, name: name)
            self.terminals.open(in: project, start: start)
        }
    }

    // MARK: Editing

    /// Edit Scripts…: the project's own scripts and those of every project (#136), each with buttons to run it, move it,
    /// edit it and delete it.
    func editScripts(of project: Project) {
        guard canRunScripts(in: project) else { return }
        ask(scriptsRequest(of: project))
    }

    private func scriptsRequest(of project: Project) -> DialogRequest {
        let owner = scriptsOwner(of: project)
        let name = URL(projectKey: owner).lastPathComponent
        let reopen: @MainActor @Sendable () -> Void = { [weak self, weak project] in
            if let self, let project { self.editScripts(of: project) }
        }
        var request = DialogRequest(style: .info, symbol: "play.rectangle", title: L("Scripts of “\(name)”", "“\(name)”的脚本"),
                                    confirmTitle: L("Done", "完成"), cancelTitle: nil)
        request.tag = Self.scriptsDialogTag
        request.width = 580
        // The list's lines: a heading over each kind there is, and which script each other line is.
        var lines: [(scope: ScriptScope, index: Int)?] = []
        for scope in [ScriptScope.thisProject, .everyProject] {
            let scripts = scripts(scope, owner: owner)
            guard !scripts.isEmpty else { continue }
            lines.append(nil)
            request.items.append(.init(title: scope == .everyProject ? scope.title : L("“\(name)” only", "仅“\(name)”"), isHeader: true))
            for index in scripts.indices {
                lines.append((scope, index))
                request.items.append(.init(title: scripts[index].name, detail: scripts[index].command, symbol: "terminal", truncatesMiddle: true, actions: [
                    .init(symbol: "play.fill", help: L("Run", "运行")),
                    .init(symbol: "arrow.up", help: L("Move Up", "上移"), isEnabled: index > 0),
                    .init(symbol: "arrow.down", help: L("Move Down", "下移"), isEnabled: index < scripts.count - 1),
                    .init(symbol: "pencil", help: L("Edit…", "编辑…")),
                    .init(symbol: "minus.circle", help: L("Delete", "删除"), destructive: true),
                ]))
            }
        }
        request.message = lines.isEmpty
            ? L("None yet. Add a command you run often, such as a build or a dev server, and run it from the project's right-click menu. Scripts are kept in DiffCode's settings, not in the repository.",
                "还没有脚本。把常用的命令（编译、启动开发服务器……）加进来，就能从项目的右键菜单运行。脚本保存在 DiffCode 的设置里，不会写进仓库。")
            : L("Each runs in a new terminal tab, in the folder of the project it is run for. They are kept in DiffCode's settings, not in the repository.",
                "每个脚本在新的终端标签里运行，位置是所选项目的文件夹。脚本保存在 DiffCode 的设置里，不会写进仓库。")
        request.alternateTitle = L("Add Script…", "添加脚本…")
        request.onAlternate = { [weak self] in self?.askScript(nil, owner: owner, then: reopen) }
        request.onItemAction = { [weak self, weak project] line, action in
            guard let self, let project, lines.indices.contains(line), let (scope, index) = lines[line] else { return }
            let scripts = self.scripts(scope, owner: owner)
            guard scripts.indices.contains(index) else { return }
            var changed = scripts
            switch action {
            case 0: return self.runScript(scripts[index], in: project)
            case 1 where index > 0: changed.swapAt(index, index - 1)
            case 2 where index < scripts.count - 1: changed.swapAt(index, index + 1)
            case 3: return self.askScript((scope, index), owner: owner, then: reopen)
            case 4:
                changed.remove(at: index)
                self.showToast(L("Deleted the script \(scripts[index].name)", "已删除脚本 \(scripts[index].name)"),
                               action: ToastAction(title: L("Undo", "撤销")) { [weak self] in
                    guard let self else { return }
                    self.setScripts(scripts, scope, owner: owner)
                    if self.isShowingScripts { reopen() }
                })
            default: break
            }
            self.setScripts(changed, scope, owner: owner)
            reopen()
        }
        return request
    }

    private var isShowingScripts: Bool { popup == .dialog && dialog?.tag == Self.scriptsDialogTag }

    /// The name, the command and the projects of a new script, or of `edited`; the list comes back after it. A new one is
    /// for all projects unless said otherwise (#136).
    private func askScript(_ edited: (scope: ScriptScope, index: Int)?, owner: String, then reopen: @escaping () -> Void) {
        let script = edited.map { scripts($0.scope, owner: owner)[$0.index] }
        // Both kinds are in one menu: a name stands for one script there.
        let taken = [ScriptScope.thisProject, .everyProject].flatMap { scope in
            scripts(scope, owner: owner).enumerated().filter { edited?.scope != scope || edited?.index != $0.offset }.map(\.element.name)
        }
        var request = DialogRequest(style: .info, symbol: script == nil ? "plus.circle" : "pencil",
                                    title: script.map { L("Edit the script “\($0.name)”", "编辑脚本“\($0.name)”") } ?? L("Add a script", "添加脚本"),
                                    confirmTitle: script == nil ? L("Add", "添加") : L("Save", "保存"))
        request.message = URL(projectKey: owner).isSSH
            ? L("The command is run on that computer, by your login shell there, in the project's folder.", "命令在那台电脑上由你的登录 shell 运行，位置是项目的文件夹。")
            : L("The command is run as if typed in a terminal, in the project's folder.", "命令就像在终端里输入一样运行，位置是项目的文件夹。")
        let name = URL(projectKey: owner).lastPathComponent
        request.choices = ScriptScope.allCases.map { scope in
            .init(title: scope.title, detail: scope == .everyProject ? L("In the menu of every project", "出现在每个项目的菜单里")
                  : L("In the menu of “\(name)” and its worktrees", "只出现在“\(name)”和它的 worktree 的菜单里"))
        }
        request.choice = (edited?.scope ?? .everyProject).rawValue
        request.input = .init(placeholder: L("Dev server", "开发服务器"), text: script?.name ?? "", label: L("Name", "名称"),
                              problem: { Self.scriptNameProblem($0, taken: taken) })
        request.secondInput = .init(placeholder: "npm run dev", text: script?.command ?? "", label: L("Command", "命令"),
                                    problem: { $0.trimmingCharacters(in: .whitespaces).isEmpty ? L("Type the command", "请填写命令") : nil })
        request.width = 520
        request.onAnswer = { [weak self] answer in
            guard let self else { return }
            let new = ProjectScript(name: answer.text.trimmingCharacters(in: .whitespaces), command: answer.secondText.trimmingCharacters(in: .whitespaces))
            let scope = ScriptScope(rawValue: answer.choice) ?? .everyProject
            var changed = self.scripts(scope, owner: owner)
            if let edited, edited.scope == scope, changed.indices.contains(edited.index) {
                changed[edited.index] = new
            } else {
                // For other projects than it was: it leaves the ones it was with.
                if let edited {
                    var left = self.scripts(edited.scope, owner: owner)
                    if left.indices.contains(edited.index) { left.remove(at: edited.index) }
                    self.setScripts(left, edited.scope, owner: owner)
                }
                changed.append(new)
            }
            self.setScripts(changed, scope, owner: owner)
            reopen()
        }
        request.onCancel = reopen
        ask(request)
    }

    /// Why a script cannot go by this name.
    nonisolated static func scriptNameProblem(_ name: String, taken: [String]) -> String? {
        let name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return L("Name the script", "请填写名称") }
        return taken.contains(name) ? L("There is already a script with this name", "已经有同名的脚本") : nil
    }
}
