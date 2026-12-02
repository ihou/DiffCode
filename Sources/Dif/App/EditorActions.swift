import AppKit

/// F4: the file on screen, opened in the user's own editor or IDE at the line they are on.
extension AppStore {
    /// Opens the file the viewer shows at the caret's line (or the line in view), on its current side.
    func openInEditor() {
        guard let request = viewer.request else { return }
        let place = viewer.container?.canvas.editorLocation() ?? (line: 1, column: 1)
        openInEditor(root: request.root, path: request.path, line: place.line, column: place.column)
    }

    /// Opens `path` of the repository at `root` in the chosen editor, asking which one first if none is chosen.
    func openInEditor(root: URL, path: String, line: Int = 1, column: Int = 1) {
        guard root.isFileURL else { return }
        let file = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: file.path) else {
            showToast(L("\(file.lastPathComponent) is not in the working tree", "工作区里没有 \(file.lastPathComponent)"))
            return
        }
        guard let editor = settings.editor else {
            chooseEditor { [weak self] in self?.openInEditor(root: root, path: path, line: line, column: column) }
            return
        }
        EditorLauncher.open(file.path, line: line, column: column, with: editor, in: root) { [weak self] output in
            self?.editorFailed(editor, output: output)
        }
    }

    /// ⇧F4: the selected project's folder, opened in the chosen editor; a JetBrains IDE opens it as a project.
    func openProjectInEditor() {
        guard let project = currentProject else { return }
        openProjectInEditor(project)
    }

    /// Opens the folder of `project` in the chosen editor, asking which one first if none is chosen.
    func openProjectInEditor(_ project: Project) {
        guard !project.isRemote else { return }
        let folder = project.url
        guard FileManager.default.fileExists(atPath: folder.path) else {
            showToast(L("The folder \(folder.lastPathComponent) is gone", "文件夹 \(folder.lastPathComponent) 不存在了"))
            return
        }
        guard let editor = settings.editor else {
            chooseEditor { [weak self] in self?.openProjectInEditor(project) }
            return
        }
        EditorLauncher.open(folder: folder, with: editor) { [weak self] output in
            self?.editorFailed(editor, output: output, project: true)
        }
    }

    /// Asks which editor F4 opens files in: one of those installed, or a command. Then runs `then`.
    func chooseEditor(then: (() -> Void)? = nil) {
        let editors = EditorDetection.installed()
        guard !editors.isEmpty else { return editEditorCommand(then: then) }
        var request = DialogRequest(
            style: .info, symbol: "square.and.pencil",
            title: L("Open files in which editor?", "用哪个编辑器打开文件？"),
            message: L("F4 opens the file on screen there, at the line you are on. You can change it in Settings.",
                       "按 F4 会在这里选的编辑器中打开当前文件，并跳到你所在的行。之后可以在设置里更改。"),
            confirmTitle: then == nil ? L("Choose", "选择") : L("Open", "打开"))
        request.choices = editors.map { DialogRequest.Choice(title: $0.name, detail: EditorCommand.location(of: $0.command)) }
            + [DialogRequest.Choice(title: L("Custom Command…", "自定义命令…"),
                                    detail: L("For any editor that opens a file at a line from the command line",
                                              "适用于任何能用命令行打开文件并跳到指定行的编辑器"))]
        request.choice = editors.firstIndex { $0.command == settings.editor?.command } ?? 0
        request.onAnswer = { [weak self] answer in
            guard let self else { return }
            if answer.choice < editors.count {
                self.setEditor(editors[answer.choice])
                then?()
            } else {
                self.editEditorCommand(then: then)
            }
        }
        ask(request)
    }

    /// Asks for the command that opens a file at a line, starting from the one in use.
    func editEditorCommand(then: (() -> Void)? = nil) {
        let current = settings.editor
        var request = DialogRequest(
            style: .info, symbol: "terminal",
            title: L("Editor command", "编辑器命令"),
            message: L("The command that opens a file at a line. DiffCode fills in {file}, {line} and {column}; a program that is not in a standard place is looked up in your shell's PATH.",
                       "用来打开文件并跳到指定行的命令。DiffCode 会把 {file}、{line} 和 {column} 换成文件路径、行号和列号；不在常用位置的程序会按你的 shell 的 PATH 查找。"),
            confirmTitle: then == nil ? L("Save", "保存") : L("Open", "打开"))
        request.input = .init(placeholder: EditorCommand.example, text: current?.command ?? "", problem: EditorCommand.problem)
        request.onSubmit = { [weak self] command in
            let name = command == current?.command ? current?.name : nil
            self?.setEditor(ExternalEditor(name: name ?? EditorCommand.name(of: command), command: command))
            then?()
        }
        ask(request)
    }

    func setEditor(_ editor: ExternalEditor?) {
        settings.editor = editor
        settings.save()
    }

    /// "Open in GoLand" for a file in a list: at the line the viewer is on when it shows that file, else at the top.
    func addOpenInEditorItem(to menu: NSMenu, root: URL, path: String) {
        guard root.isFileURL else { return }
        guard AppEnvironment.canOpenEditors else { return }
        menu.addItem(ClosureMenuItem(openInEditorTitle) { [weak self] in
            guard let self else { return }
            if let request = self.viewer.request, request.root == root, request.path == path,
               let place = self.viewer.container?.canvas.editorLocation() {
                self.openInEditor(root: root, path: path, line: place.line, column: place.column)
            } else {
                self.openInEditor(root: root, path: path)
            }
        })
    }

    /// What the menus call the command: the editor's own name once there is one.
    var openInEditorTitle: String {
        guard let name = settings.editor?.name, !name.isEmpty else { return L("Open in Editor…", "在编辑器中打开…") }
        return L("Open in \(name)", "在 \(name) 中打开")
    }

    /// What the menus call opening the whole project (⇧F4): the editor's own name once there is one.
    var openProjectInEditorTitle: String {
        guard let name = settings.editor?.name, !name.isEmpty else { return L("Open Project in Editor…", "在编辑器中打开项目…") }
        return L("Open Project in \(name)", "在 \(name) 中打开项目")
    }

    private func editorFailed(_ editor: ExternalEditor, output: String, project: Bool = false) {
        let title = project ? L("Could not open the project in \(editor.name)", "没能在 \(editor.name) 中打开项目")
                            : L("Could not open the file in \(editor.name)", "没能在 \(editor.name) 中打开文件")
        var request = DialogRequest(style: .caution, symbol: "exclamationmark.triangle", title: title,
                                    message: L("The editor command failed:", "编辑器命令失败了："),
                                    confirmTitle: L("Change Editor…", "更换编辑器…"))
        request.output = output
        request.cancelTitle = L("Close", "关闭")
        request.onConfirm = { [weak self] in self?.chooseEditor() }
        ask(request)
    }
}

/// Runs an editor's command for a file and a line, or for a whole folder.
enum EditorLauncher {
    /// Starts `editor` on `file`. `failed` gets what the editor said when it could not start or ended in failure.
    @MainActor
    static func open(_ file: String, line: Int, column: Int, with editor: ExternalEditor, in directory: URL,
                     failed: @escaping @MainActor @Sendable (String) -> Void) {
        run(EditorCommand.arguments(editor.command, file: file, line: line, column: column), of: editor, in: directory, failed: failed)
    }

    /// Starts `editor` on a whole folder, a project's.
    @MainActor
    static func open(folder: URL, with editor: ExternalEditor, failed: @escaping @MainActor @Sendable (String) -> Void) {
        run(EditorCommand.folderArguments(editor.command, folder: folder.path), of: editor, in: folder, failed: failed)
    }

    @MainActor
    private static func run(_ words: [String]?, of editor: ExternalEditor, in directory: URL,
                            failed: @escaping @MainActor @Sendable (String) -> Void) {
        guard var arguments = words else { return failed(editor.command) }
        let program = arguments.removeFirst()
        let process = Process()
        if let path = locate(program) {
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
        } else {
            // Somewhere only the user's shell knows about, as `goland` is once the Toolbox App put it on the PATH.
            process.executableURL = URL(fileURLWithPath: Shell.path)
            process.arguments = ["-l", "-i", "-c", "exec \"$0\" \"$@\"", program] + arguments
        }
        process.currentDirectoryURL = directory
        process.environment = AppEnvironment.childEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return failed("\(program): \(error.localizedDescription)")
        }
        let report: @Sendable (String) -> Void = { text in Task { @MainActor in failed(text) } }
        let running = Running(process: process, errors: errors.fileHandleForReading)
        let exited = L("\(program) exited with status", "\(program) 退出，状态码")
        // An IDE that was not running may live on in this process for hours, talking on stderr all the while: read
        // it to the end on a thread of its own, so the pipe never fills, and keep only the last of it.
        Thread.detachNewThread {
            var tail = Data()
            while true {
                let chunk = running.errors.availableData
                if chunk.isEmpty { break }
                tail.append(chunk)
                if tail.count > 8192 { tail = tail.suffix(4096) }
            }
            running.process.waitUntilExit()
            let status = running.process.terminationStatus
            guard status != 0 else { return }
            let text = String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            report(text.isEmpty ? "\(exited) \(status)." : text)
        }
    }

    /// A started editor, handed to the thread that waits for it.
    private final class Running: @unchecked Sendable {
        let process: Process
        let errors: FileHandle

        init(process: Process, errors: FileHandle) {
            self.process = process
            self.errors = errors
        }
    }

    /// Where `program` is: as written when it has a path, else in the PATH DiffCode was started with or in the
    /// places editors put their command-line tools. Nil when it is in none of them.
    static func locate(_ program: String, environment: [String: String] = AppEnvironment.childEnvironment) -> String? {
        let fm = FileManager.default
        if program.contains("/") {
            let path = (program as NSString).expandingTildeInPath
            return fm.isExecutableFile(atPath: path) ? path : nil
        }
        let home = fm.homeDirectoryForCurrentUser.path
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + [
            "/usr/local/bin", "/opt/homebrew/bin", home + "/.local/bin", home + "/bin",
            home + "/Library/Application Support/JetBrains/Toolbox/scripts",
        ]
        return folders.lazy.map { ($0 as NSString).appendingPathComponent(program) }.first { fm.isExecutableFile(atPath: $0) }
    }
}
