import Foundation

/// Thin async wrapper around the `git` executable.
///
/// Shelling out keeps Dif tiny (no libgit2) and guarantees results match what the
/// user sees on the command line. Every call sets `GIT_OPTIONAL_LOCKS=0` so a
/// background refresh never takes the index lock away from the user's own git.
enum Git {
    struct Failure: Error, LocalizedError {
        let status: Int32
        let message: String
        var errorDescription: String? { message.isEmpty ? "git exited with status \(status)" : message }
    }

    /// SHA of git's well-known empty tree; used as the base of a repo with no commits.
    static let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    /// What the index has (stage 0), as a revision before a path: `:0:path`.
    static let indexRev = ":0"

    /// The system's shim, which picks the developer tools' git through xcrun.
    private static let shim = "/usr/bin/git"

    /// Resolved on first use. The shim costs ~10ms per launch and refuses to run in the App Sandbox at all,
    /// so the binary itself is used wherever one exists.
    static var executable: String {
        executableLock.lock()
        defer { executableLock.unlock() }
        if let resolvedExecutable { return resolvedExecutable }
        let found = locateExecutable()
        resolvedExecutable = found
        return found
    }

    /// Looks again, after the user installed the developer tools.
    static func relocateExecutable() {
        executableLock.lock()
        resolvedExecutable = nil
        executableLock.unlock()
    }

    private static let executableLock = NSLock()
    nonisolated(unsafe) private static var resolvedExecutable: String?

    /// The proxy fetch, pull and push go through (Settings → Network proxy, #66), for git on this Mac; nil: git's
    /// own settings and the environment's.
    static var proxy: String? {
        get { proxyLock.lock(); defer { proxyLock.unlock() }; return proxyValue }
        set {
            let value = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            proxyLock.lock(); proxyValue = (value?.isEmpty ?? true) ? nil : value; proxyLock.unlock()
        }
    }
    private static let proxyLock = NSLock()
    nonisolated(unsafe) private static var proxyValue: String?

    /// What tells git to use the proxy, before the command: `http.proxy` for HTTP and HTTPS remotes, and for a
    /// command that reaches a remote, an ssh whose ProxyCommand is this app relaying through it (SSH remotes, see
    /// `ProxyRelay`) — unless git is already told how to run ssh (GIT_SSH, GIT_SSH_COMMAND, core.sshCommand),
    /// which is then left alone.
    static func proxyArguments(_ proxy: String?, command: [String] = [], in dir: URL? = nil,
                               environment: [String: String] = [:],
                               relay: String? = Bundle.main.executablePath) -> [String] {
        guard let proxy else { return [] }
        var arguments = ["-c", "http.proxy=\(proxy)"]
        if let dir, let relay, reachesRemote(command), environment["GIT_SSH_COMMAND"] == nil, environment["GIT_SSH"] == nil,
           ProxyRelay.parse(proxy) != nil, !setsOwnSSH(in: dir, environment: environment) {
            arguments += ["-c", "core.sshCommand=\(ProxyRelay.sshCommand(relay: relay))"]
        }
        return arguments
    }

    /// Whether git's arguments are a command that talks to a remote.
    static func reachesRemote(_ command: [String]) -> Bool {
        var words = command.makeIterator()
        while let word = words.next() {
            if word == "-c" || word == "-C" { _ = words.next(); continue }
            if word.hasPrefix("-") { continue }
            return ["fetch", "pull", "push", "ls-remote", "clone", "remote", "submodule"].contains(word)
        }
        return false
    }

    /// Whether the repository's git config (any level) sets core.sshCommand.
    private static func setsOwnSSH(in dir: URL, environment: [String: String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = ["config", "--get", "core.sshCommand"]
        p.currentDirectoryURL = dir
        p.environment = environment
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 && !String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func locateExecutable() -> String {
        let fm = FileManager.default
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) { return found }
        guard !Sandbox.isActive else { return shim }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        probe.arguments = ["-f", "git"]
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError = FileHandle.nullDevice
        if (try? probe.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if probe.terminationStatus == 0, fm.isExecutableFile(atPath: path) { return path }
        }
        return shim
    }

    /// Real git binaries, in the order a shell would most likely find them: Homebrew's, then the active developer
    /// directory's (what `xcode-select -p` names), then the Command Line Tools' and Xcode's.
    static var candidates: [String] {
        var list = ["/opt/homebrew/bin/git", "/usr/local/bin/git"]
        if let developer = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !developer.isEmpty {
            list.append(developer + "/usr/bin/git")
        }
        if let active = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") {
            list.append(active + "/usr/bin/git")
        }
        list.append("/Library/Developer/CommandLineTools/usr/bin/git")
        list.append("/Applications/Xcode.app/Contents/Developer/usr/bin/git")
        return list
    }

    /// False only in the sandbox with no developer tools installed: then nothing here can work.
    static var isAvailable: Bool { !Sandbox.isActive || executable != shim }

    private static let gitVariables = ["GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "GIT_PAGER": "cat", "LC_ALL": "C"]

    /// Commands that can run hooks, which call tools from the user's PATH (a linter, `node`).
    static let hookCommands: Set<String> = ["am", "checkout", "cherry-pick", "clone", "commit", "merge", "pull", "push",
                                            "rebase", "revert", "switch", "worktree"]

    /// The git command in `args`, past the options before it (`--literal-pathspecs`, `-c name=value`).
    static func subcommand(_ args: [String]) -> String? {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "-c" || arg == "-C" {
                index += 2
            } else if arg.hasPrefix("-") {
                index += 1
            } else {
                return arg
            }
        }
        return nil
    }

    /// The tools' environment (the login shell's PATH, #25) with git's own settings. A command that can run hooks,
    /// started while the login shell is still being read (in the first moment after launch), waits for its PATH.
    ///
    /// In the sandbox `$HOME` is the app's container, where git finds none of the user's settings. Once the user
    /// granted their home folder, git gets the real one and behaves as in a shell (settings, includes, global ignores);
    /// with only the settings file granted, it reads that. Checked on every launch, since a grant can come at any time.
    /// Never a file it cannot read: git stops on a settings file the sandbox refuses rather than skipping it.
    private static func environment(for args: [String]) -> [String: String] {
        let runsHooks = subcommand(args).map(hookCommands.contains) ?? false
        var env = AppEnvironment.toolEnvironment(waitingUpTo: runsHooks ? 5 : 0)
        env.merge(gitVariables) { _, git in git }
        guard Sandbox.isActive else { return env }
        if Sandbox.canReadHome {
            env["HOME"] = Sandbox.realHome
        } else if FileManager.default.isReadableFile(atPath: Sandbox.globalGitConfig) {
            env["GIT_CONFIG_GLOBAL"] = Sandbox.globalGitConfig
        }
        return env
    }

    private static let baseArgs = ["--no-pager", "-c", "core.quotepath=false", "-c", "color.ui=false"]

    /// One pipe's output, read by the caller only after the group has finished.
    private final class OutputBuffer: @unchecked Sendable {
        var data = Data()
        var error: POSIXError?

        /// - Parameter onText: handed each piece as it arrives, one after another.
        init(_ handle: FileHandle, group: DispatchGroup, queue: DispatchQueue, onText: (@Sendable (String) -> Void)? = nil) {
            let channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: queue) { _ in
                try? handle.close()
            }
            group.enter()
            if onText != nil { channel.setLimit(lowWater: 1) }
            channel.read(offset: 0, length: Int.max, queue: queue) { done, data, error in
                if let data {
                    self.data.append(contentsOf: data)
                    if let onText, !data.isEmpty { onText(String(decoding: data, as: UTF8.self)) }
                }
                if done {
                    if error != 0 { self.error = POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
                    group.leave()
                }
            }
            channel.close()
        }
    }

    /// The parse state of a `git grep` stream, touched only by the stream's chunks, which come one at a time.
    private final class GrepState: @unchecked Sendable {
        var pending = Data()
        var total = 0
    }

    /// Lets a cancelled Swift task terminate the underlying process.
    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var isCancelled = false

        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return isCancelled }

        func attach(_ p: Process) {
            lock.lock(); process = p; let c = isCancelled; lock.unlock()
            if c, p.isRunning { p.terminate() }
        }

        func cancel() {
            lock.lock(); isCancelled = true; let p = process; lock.unlock()
            if let p, p.isRunning { p.terminate() }
        }
    }

    private static func makeProcess(_ args: [String], in dir: URL, extraEnvironment: [String: String] = [:]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        var env = environment(for: args).merging(extraEnvironment) { _, extra in extra }
        let proxy = proxy
        p.arguments = baseArgs + proxyArguments(proxy, command: args, in: dir, environment: env) + args
        // For this app relaying an SSH remote's connection (`--proxy-relay`), started by ssh, started by git.
        if let proxy { env[ProxyRelay.environmentKey] = proxy }
        p.currentDirectoryURL = dir
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        return p
    }

    /// Runs git and returns stdout. Throws `Failure` unless the exit status is in `okStatuses`.
    /// - Parameter environment: added to git's usual environment (`GIT_INDEX_FILE`, `GIT_EDITOR`).
    /// - Parameter input: what git reads on its standard input (`update-ref --stdin`); nothing when nil.
    /// - Parameter onErrorText: what git writes to its standard error, as it does (its progress); on this Mac only.
    static func run(_ args: [String], in dir: URL, okStatuses: Set<Int32> = [0], environment extra: [String: String] = [:],
                    input: Data? = nil, onErrorText: (@Sendable (String) -> Void)? = nil) async throws -> Data {
        if let target = dir.sshTarget {
            return try await runRemote(args, in: dir.remotePath, on: target, okStatuses: okStatuses, environment: extra, input: input)
        }
        let box = ProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                let queue = DispatchQueue.global(qos: .userInitiated)
                queue.async {
                    let p = makeProcess(args, in: dir, extraEnvironment: extra)
                    let out = Pipe(), err = Pipe()
                    p.standardOutput = out
                    p.standardError = err
                    let feed = input.map { _ in Pipe() }
                    if let feed {
                        p.standardInput = feed
                        // A git that stops reading early must not take the app down with SIGPIPE.
                        _ = fcntl(feed.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                    }
                    let finished = DispatchGroup()
                    finished.enter()
                    p.terminationHandler = { _ in finished.leave() }
                    do {
                        try p.run()
                    } catch {
                        finished.leave()
                        cont.resume(throwing: error)
                        return
                    }
                    box.attach(p)
                    if let feed, let input {
                        let handle = feed.fileHandleForWriting
                        let data = input.withUnsafeBytes { DispatchData(bytes: $0) }
                        DispatchIO.write(toFileDescriptor: handle.fileDescriptor, data: data, runningHandlerOn: queue) { _, _ in
                            try? handle.close()
                        }
                    }

                    // A burst of refreshes can exhaust GCD's workers if they block waiting for pipe I/O.
                    let output = OutputBuffer(out.fileHandleForReading, group: finished, queue: queue)
                    let errors = OutputBuffer(err.fileHandleForReading, group: finished, queue: queue, onText: onErrorText)
                    finished.notify(queue: queue) {
                        if box.cancelled {
                            cont.resume(throwing: CancellationError())
                        } else if let error = output.error ?? errors.error {
                            cont.resume(throwing: error)
                        } else if okStatuses.contains(p.terminationStatus) {
                            cont.resume(returning: output.data)
                        } else {
                            var msg = String(decoding: errors.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                            // Some commands report on stdout (a merge's CONFLICT lines); keep that too, briefly.
                            let out = String(decoding: output.data.prefix(4096), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !out.isEmpty, out.contains("CONFLICT") || msg.isEmpty { msg = msg.isEmpty ? out : out + "\n" + msg }
                            cont.resume(throwing: Failure(status: p.terminationStatus, message: msg))
                        }
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// `run` for a repository on another computer (#13): the same command in one of its ssh connections.
    private static func runRemote(_ args: [String], in directory: String, on target: SSHTarget, okStatuses: Set<Int32>,
                                  environment extra: [String: String], input: Data?) async throws -> Data {
        let reply = try await SSH.git(baseArgs + args, in: directory, on: target, environment: extra, input: input)
        try Task.checkCancellation()
        guard okStatuses.contains(reply.status) else {
            var msg = reply.errorText
            let out = String(decoding: reply.output.prefix(4096), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !out.isEmpty, out.contains("CONFLICT") || msg.isEmpty { msg = msg.isEmpty ? out : out + "\n" + msg }
            throw Failure(status: reply.status, message: msg)
        }
        return reply.output
    }

    static func runString(_ args: [String], in dir: URL, okStatuses: Set<Int32> = [0],
                          environment extra: [String: String] = [:], input: Data? = nil) async throws -> String {
        String(decoding: try await run(args, in: dir, okStatuses: okStatuses, environment: extra, input: input), as: UTF8.self)
    }

    /// Streams stdout in chunks, one after another on a background thread. Return `false` from `onChunk` to stop
    /// early (the process is terminated).
    static func stream(_ args: [String], in dir: URL, onChunk: @escaping @Sendable (Data) -> Bool) async throws {
        if dir.isSSH {
            // A remote command's output comes back whole: one chunk.
            let data = try await run(args, in: dir, okStatuses: Set(0...255))
            if !data.isEmpty { _ = onChunk(data) }
            return
        }
        let box = ProcessBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let p = makeProcess(args, in: dir)
                    let out = Pipe()
                    p.standardOutput = out
                    p.standardError = FileHandle.nullDevice
                    do { try p.run() } catch { cont.resume(throwing: error); return }
                    box.attach(p)
                    let handle = out.fileHandleForReading
                    while true {
                        let chunk = handle.availableData
                        if chunk.isEmpty { break }
                        if box.cancelled || !onChunk(chunk) {
                            if p.isRunning { p.terminate() }
                            break
                        }
                    }
                    p.waitUntilExit()
                    if box.cancelled { cont.resume(throwing: CancellationError()) } else { cont.resume() }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    // MARK: - Repository discovery

    /// The repository root containing `url`, or nil when it is not inside a work tree.
    static func repositoryRoot(for url: URL) async -> URL? {
        guard let out = try? await runString(["rev-parse", "--show-toplevel"], in: url) else { return nil }
        let path = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : url.sibling(atPath: path)
    }

    /// The repository a folder is in, and the folder's path there: slashes, from its top, "" for the top itself. The
    /// place is as git gives it, whatever links led to it and in whatever case. Nil outside any work tree.
    static func folderInRepository(_ folder: URL) async -> (root: URL, path: String)? {
        guard let out = try? await runString(["rev-parse", "--show-toplevel", "--show-prefix"], in: folder) else { return nil }
        let lines = out.split(separator: "\n", omittingEmptySubsequences: false).map { $0.hasSuffix("\r") ? String($0.dropLast()) : String($0) }
        guard let top = lines.first, !top.isEmpty else { return nil }
        let prefix = lines.count > 1 ? lines[1] : ""
        return (folder.sibling(atPath: top), prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix)
    }

    /// Why git would not take a folder as a repository, when the reason is not just that there is none.
    struct Refusal: Equatable {
        /// Git's own words, without "fatal: ".
        var message: String
        /// For a repository that belongs to another user: the command git suggests to trust it.
        var trustCommand: String?
    }

    /// Asks git why the folder is no repository. Nil when it simply is none (or is one after all): "No Git repository
    /// found there" is then the truth. Otherwise git's reason, such as a repository owned by another user, which git
    /// refuses unless trusted with `safe.directory` (issue #7: a repository inside WSL, opened from Windows).
    static func refusal(at directory: URL, environment: [String: String] = [:]) async -> Refusal? {
        do {
            _ = try await runString(["rev-parse", "--show-toplevel"], in: directory, environment: environment)
            return nil
        } catch let failure as Failure {
            return parseRefusal(failure.message)
        } catch {
            return nil
        }
    }

    static func parseRefusal(_ text: String) -> Refusal? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first(where: { !$0.isEmpty }), !first.contains("not a git repository") else { return nil }
        var message = first
        for prefix in ["fatal: ", "error: "] where message.hasPrefix(prefix) { message.removeFirst(prefix.count) }
        let trust = lines.first { $0.hasPrefix("git config") && $0.contains("safe.directory") }
        return Refusal(message: message, trustCommand: trust)
    }

    /// One of a repository's work trees, as `git worktree list` has it.
    struct Worktree: Equatable {
        var path: String
        /// "refs/heads/x"; nil when detached or bare.
        var branch: String?
        var isBare = false
        /// Git's record of a work tree whose folder is gone.
        var isPrunable = false
    }

    /// The repository's work trees, the main one first. Empty when git could not say.
    static func worktrees(in dir: URL) async -> [Worktree] {
        if dir.isSSH {
            guard let (root, said) = await SSH.worktrees(in: dir) else { return [] }
            var list = parseWorktrees(said)
            // A git before 2.7 cannot list them: the one asked is what is known.
            if list.isEmpty { list = [Worktree(path: root)] }
            // By the path it was asked by: a link to its folder there names it too, which cannot be looked up from here.
            for index in list.indices where list[index].path == root { list[index].path = dir.remotePath }
            return list
        }
        guard let text = try? await runString(["worktree", "list", "--porcelain"], in: dir) else { return [] }
        return parseWorktrees(text)
    }

    /// Adds a linked worktree at `path` with `branch` checked out there (#104); `create` makes the branch first, from
    /// the current HEAD.
    static func addWorktree(at path: String, branch: String, create: Bool, in dir: URL) async throws {
        _ = try await run(["worktree", "add"] + (create ? ["-b", branch, "--", path] : ["--", path, branch]), in: dir)
    }

    /// Deletes a linked worktree's folder and git's note of it (#104); its branch stays. `force` throws away its
    /// changes, which git otherwise refuses to.
    static func removeWorktree(at path: String, force: Bool, in dir: URL) async throws {
        _ = try await run(["worktree", "remove"] + (force ? ["--force"] : []) + ["--", path], in: dir)
    }

    /// The work tree other than `here` that has `branch` ("refs/heads/x") checked out (#131), as a URL like `here`'s;
    /// one whose folder is gone is left to git to explain.
    static func worktree(holding branch: String, in list: [Worktree], except here: URL) -> URL? {
        list.lazy.filter { $0.branch == branch && !$0.isPrunable }
            .map { here.sibling(atPath: $0.path) }
            .first { !sameFolder($0, here) }
    }

    /// Whether two folders are one: git prints a work tree's real path, and a project may have been added by a link to
    /// it.
    static func sameFolder(_ a: URL, _ b: URL) -> Bool { folderKey(a) == folderKey(b) }

    /// What `sameFolder` compares: the real path of a folder on this Mac, the whole address of one on another computer.
    static func folderKey(_ url: URL) -> String {
        url.isSSH ? url.projectKey : url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func parseWorktrees(_ text: String) -> [Worktree] {
        var list: [Worktree] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("worktree ") {
                list.append(Worktree(path: String(line.dropFirst("worktree ".count))))
            } else if !list.isEmpty {
                if line.hasPrefix("branch ") { list[list.count - 1].branch = String(line.dropFirst("branch ".count)) }
                if line == "bare" { list[list.count - 1].isBare = true }
                if line.hasPrefix("prunable") { list[list.count - 1].isPrunable = true }
            }
        }
        return list
    }

    /// The most repositories one chosen folder adds: a folder of a hundred services and their work trees fits (#113).
    static let discoveryLimit = 300

    /// The repository a folder the user chose stands for: the one it is in. Not a folder inside one that holds
    /// repositories of its own (#111), as a workspace in a home folder kept in git does, or work trees of others (#121):
    /// that one stands for those, as a plain folder does, `depth` levels down. Nil for a plain folder. On another
    /// computer, the one it is in, as before.
    static func chosenRepository(for directory: URL, depth: Int = Settings.defaultScanDepth) async -> URL? {
        guard let root = await repositoryRoot(for: directory) else { return nil }
        if directory.isSSH || FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) { return root }
        return nestedRepositories(in: directory, maxDepth: depth).contains { standsAlone($0, in: root) } ? nil : root
    }

    /// The repositories in a folder that stands for those (`chosenRepository` is nil), `depth` levels down: in one inside
    /// a repository, not that one's own work trees.
    static func repositoriesHeld(in directory: URL, depth: Int = Settings.defaultScanDepth) async -> [URL] {
        let around = await repositoryRoot(for: directory)
        return nestedRepositories(in: directory, maxDepth: depth).filter { found in around.map { standsAlone(found, in: $0) } ?? true }
    }

    /// The repositories a folder the user chose stands for: the one it is in, or those inside a plain folder
    /// (`depth` levels down, D#101), each followed by the independent repositories inside it (a workspace that is a
    /// repository itself, with others in it).
    static func repositories(for directory: URL, depth: Int = Settings.defaultScanDepth) async -> [URL] {
        await discover(for: directory, depth: depth).repositories
    }

    /// `repositories(for:)`, and whether the folder holds more than `most`, so some were left out.
    static func discover(for directory: URL, depth: Int = Settings.defaultScanDepth,
                         most: Int = discoveryLimit) async -> (repositories: [URL], cut: Bool) {
        var found: [URL] = []
        var seen = Set<String>()
        var cut = false
        func add(_ repository: URL) async {
            let key = repository.isSSH ? repository.projectKey : repository.standardizedFileURL.path
            guard !seen.contains(key) else { return }
            guard found.count < most else { cut = true; return }
            seen.insert(key)
            found.append(repository)
            for inner in await repositories(inside: repository) { await add(inner) }
        }
        if directory.isSSH {
            // On another computer (#13): the repository named, or the repositories in a plain folder, found by one command
            // there. Each with those inside it (#125), as here.
            if let root = await repositoryRoot(for: directory) {
                await add(root)
            } else {
                for repository in await SSH.nestedRepositories(in: directory, maxDepth: depth) { await add(repository) }
            }
        } else if let root = await chosenRepository(for: directory, depth: depth) {
            await add(root)
        } else {
            for repository in await repositoriesHeld(in: directory, depth: depth) { await add(repository) }
        }
        return (found, cut)
    }

    /// The independent repositories in a repository's work tree, by what git says of its folders: one git does
    /// not track is a candidate, and an ignored one counts only when it is a repository itself, so nothing is
    /// looked for inside `node_modules` and the like. Its submodules too, once checked out (#110), as `.gitmodules`
    /// names them. Not hidden folders git does not track, and not linked work trees, which belong to a repository
    /// rather than stand beside it.
    static func repositories(inside repository: URL) async -> [URL] {
        if repository.isSSH { return await SSH.repositories(inside: repository) }
        let list = ["ls-files", "-z", "--others", "--exclude-standard", "--directory", "--no-empty-directory"]
        async let untrackedOutput = try? run(list, in: repository)
        async let ignoredOutput = try? run(list + ["--ignored"], in: repository)
        let hasModules = FileManager.default.fileExists(atPath: repository.appendingPathComponent(".gitmodules").path)
        func folders(_ data: Data?) -> [URL] {
            (data ?? Data()).split(separator: 0).compactMap { entry in
                guard entry.last == UInt8(ascii: "/") else { return nil }
                let path = String(decoding: entry.dropLast(), as: UTF8.self)
                guard !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return nil }
                return repository.appendingPathComponent(path, isDirectory: true)
            }
        }
        var found: [URL] = []
        for folder in folders(await untrackedOutput) {
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) {
                if isIndependentRepository(folder) { found.append(folder) }
            } else {
                found += nestedRepositories(in: folder).filter(isIndependentRepository)
            }
        }
        found += folders(await ignoredOutput).filter(isIndependentRepository)
        // Each entry is the key, a line break and the path.
        let modulesOutput = hasModules
            ? try? await run(["config", "-z", "--file", ".gitmodules", "--get-regexp", #"^submodule\..*\.path$"#], in: repository) : nil
        let modules = (modulesOutput ?? Data()).split(separator: 0).compactMap { entry -> URL? in
            guard let value = entry.split(separator: UInt8(ascii: "\n"), maxSplits: 1).dropFirst().first else { return nil }
            return repository.appendingPathComponent(String(decoding: value, as: UTF8.self), isDirectory: true)
        }
        let listed = Set(found.map(\.standardizedFileURL.path))
        found += modules.filter { !listed.contains($0.standardizedFileURL.path) && isIndependentRepository($0) }
        return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Whether a folder is a repository of its own: `.git` is a folder, or a file that names one elsewhere
    /// (`--separate-git-dir`). A linked work tree's `.git` file points into its repository's `worktrees`.
    static func isIndependentRepository(_ folder: URL) -> Bool {
        let dotGit = folder.appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return false }
        if isDirectory.boolValue { return true }
        guard let text = try? String(contentsOf: dotGit, encoding: .utf8) else { return false }
        return !text.replacingOccurrences(of: "\\", with: "/").contains("/worktrees/")
    }

    /// Whether a repository found in a folder inside another one (`around`) stands for itself there: one of its own, or a
    /// work tree linked to one elsewhere, as a folder in a workspace holds a work tree of each service (#121). The work
    /// trees of `around` belong to it.
    private static func standsAlone(_ folder: URL, in around: URL) -> Bool {
        if isIndependentRepository(folder) { return true }
        guard let own = commonGitDirectory(of: folder), let its = commonGitDirectory(of: around) else { return false }
        return own != its
    }

    /// The directory a repository and its linked work trees share, by what the folder's `.git` says; nil when that is not
    /// there.
    private static func commonGitDirectory(of folder: URL) -> String? {
        func named(_ text: String, from base: URL) -> URL {
            let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return path.hasPrefix("/") ? URL(fileURLWithPath: path) : base.appendingPathComponent(path)
        }
        let dotGit = folder.appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return nil }
        var shared = dotGit
        if !isDirectory.boolValue {
            guard let text = try? String(contentsOf: dotGit, encoding: .utf8), text.hasPrefix("gitdir:") else { return nil }
            shared = named(String(text.dropFirst("gitdir:".count)), from: folder)
        }
        // A work tree's own directory names the shared one, from there: "../..".
        if let text = try? String(contentsOf: shared.appendingPathComponent("commondir"), encoding: .utf8) { shared = named(text, from: shared) }
        return (try? shared.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath
    }

    /// Repositories directly inside a plain folder (handy for multi-repo workspaces).
    static func nestedRepositories(in url: URL, maxDepth: Int = 2) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        func scan(_ dir: URL, depth: Int) {
            guard depth <= maxDepth,
                  let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                            options: [.skipsHiddenFiles]) else { return }
            for entry in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                if fm.fileExists(atPath: entry.appendingPathComponent(".git").path) {
                    found.append(entry)
                } else {
                    scan(entry, depth: depth + 1)
                }
                // One past the most a folder adds, so `discover` can tell some were left out.
                if found.count > discoveryLimit { return }
            }
        }
        scan(url, depth: 1)
        return found
    }
}

// MARK: - Status

struct FileChange: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case modified, added, deleted, renamed, untracked, conflicted

        var letter: String {
            switch self {
            case .modified: return "M"
            case .added: return "A"
            case .deleted: return "D"
            case .renamed: return "R"
            case .untracked: return "U"
            case .conflicted: return "!"
            }
        }
    }

    var path: String
    var oldPath: String?
    var kind: Kind
    var isSubmodule = false
    var additions: Int?
    var deletions: Int?
    /// In the staging-area mode (#35), which half of the change this is: what the index has against HEAD (staged), or
    /// the working tree against the index (unstaged). Nil in the usual list, where it is the working tree against HEAD.
    var stage: Stage?
    /// `git status`'s two columns: the index against HEAD (X) and the working tree against the index (Y).
    var indexState: Character = " "
    var worktreeState: Character = " "
    /// The blob the index has for the file: it changes when only the index does.
    var indexHash: String?
    /// For a file in conflict, the sides that have it; also for one that was added since, which git takes for resolved,
    /// until the merge is done (discussion 156).
    var conflict: ConflictSides?

    enum Stage: Hashable {
        case staged, unstaged
    }

    /// How much of a change in the usual list the index holds already (#57).
    enum IndexShare: Hashable {
        /// All of it: `git add` took the file as it is.
        case all
        /// Some: staged, then changed again in the working tree.
        case part
    }

    /// Nil when nothing of it is staged, and for new and conflicted files, which the index cannot hold in part.
    var indexShare: IndexShare? {
        guard stage == nil, kind != .untracked, kind != .conflicted, indexState != " ", indexState != "?" else { return nil }
        return worktreeState == " " ? .all : .part
    }

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var directory: String { (path as NSString).deletingLastPathComponent }
}

struct RepoStatus: Equatable {
    var branch: String?
    var headOID: String?
    var upstream: String?
    var ahead = 0
    var behind = 0
    var isInitial = false
    var changes: [FileChange] = []
    /// The staging-area mode's two lists (#35), when they were asked for: `changes` split into what is staged and what
    /// is not, a file with both in each.
    var staged: [FileChange] = []
    var unstaged: [FileChange] = []
    /// `staged` then `unstaged`: the list the staging-area mode shows.
    var split: [FileChange] = []
    /// Whether `staged` and `unstaged` were asked for: until a status read with them arrives, the lists are not split.
    var isSplit = false
    /// A merge, rebase, cherry-pick or revert that stopped for the user.
    var operation: RepoOperation?
    /// On another computer, the linked work trees git has there (#166), as `Git.state` tells them.
    var worktrees: String?

    var conflictCount: Int { changes.reduce(0) { $0 + ($1.kind == .conflicted ? 1 : 0) } }

    var shortHead: String { headOID.map { String($0.prefix(7)) } ?? "" }

    /// HEAD, its branch or the branch it follows is at another commit than `before`: a commit, a checkout, a fetch, or a
    /// push, which moves no more than how far the two are apart.
    func movedSince(_ before: RepoStatus) -> Bool {
        headOID != before.headOID || branch != before.branch || upstream != before.upstream || ahead != before.ahead || behind != before.behind
    }
}

extension Git {
    /// - Parameter staging: also split the changes into staged and unstaged ones, for the staging-area mode (#35).
    static func status(in dir: URL, gitDirectory: URL? = nil, staging: Bool = false) async throws -> RepoStatus {
        let data = try await run(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"], in: dir)
        var status = parseStatus(data)
        status.isSplit = staging
        if let gitDirectory { (status.operation, status.worktrees) = await state(in: gitDirectory) }
        if status.operation != nil { await noteAddedConflicts(in: &status.changes, of: dir) }
        if !status.changes.isEmpty {
            await applyNumstat(to: &status, in: dir)
            if staging {
                (status.staged, status.unstaged) = stagingEntries(status.changes)
                await applyStagingNumstat(to: &status, in: dir)
                status.split = status.staged + status.unstaged
            }
        }
        return status
    }

    /// The staging-area mode's lists (#35): a change whose index differs from HEAD is staged, one whose working tree
    /// differs from the index is not, and a file with both is in each. Each takes the kind of its own column.
    /// New and conflicted files are unstaged.
    static func stagingEntries(_ changes: [FileChange]) -> (staged: [FileChange], unstaged: [FileChange]) {
        var staged: [FileChange] = [], unstaged: [FileChange] = []
        for change in changes {
            var entry = change
            entry.additions = nil
            entry.deletions = nil
            if change.kind == .untracked || change.kind == .conflicted {
                entry.additions = change.additions
                entry.deletions = change.deletions
                entry.stage = .unstaged
                unstaged.append(entry)
                continue
            }
            if change.indexState != " " {
                var item = entry
                item.stage = .staged
                switch change.indexState {
                case "A": item.kind = .added
                case "D": item.kind = .deleted
                case "R": item.kind = .renamed
                case "C": item.kind = .added
                default: item.kind = .modified
                }
                if item.kind != .renamed { item.oldPath = nil }
                staged.append(item)
            }
            if change.worktreeState != " " {
                var item = entry
                item.stage = .unstaged
                item.oldPath = nil
                switch change.worktreeState {
                case "D": item.kind = .deleted
                // Added with `git add -N`: the index has the path, empty.
                case "A": item.kind = .added
                default: item.kind = .modified
                }
                unstaged.append(item)
            }
        }
        return (staged, unstaged)
    }

    private static func applyStagingNumstat(to status: inout RepoStatus, in dir: URL) async {
        // Without HEAD, `--cached` compares with nothing, as the first commit will.
        let staged = (try? await run(["diff", "--cached", "--numstat", "-z", "-M"], in: dir)).map(parseNumstat) ?? [:]
        let unstaged = (try? await run(["diff", "--numstat", "-z"], in: dir)).map(parseNumstat) ?? [:]
        for index in status.staged.indices {
            if let s = staged[status.staged[index].path] { (status.staged[index].additions, status.staged[index].deletions) = s }
        }
        for index in status.unstaged.indices where status.unstaged[index].kind != .untracked {
            if let s = unstaged[status.unstaged[index].path] { (status.unstaged[index].additions, status.unstaged[index].deletions) = s }
        }
    }

    /// Parses `git status --porcelain=v2 --branch -z`.
    static func parseStatus(_ data: Data) -> RepoStatus {
        var status = RepoStatus()
        let tokens = data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            i += 1
            guard let first = token.first else { continue }
            switch first {
            case "#":
                let parts = token.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count >= 3 else { continue }
                switch parts[1] {
                case "branch.oid":
                    if parts[2] == "(initial)" { status.isInitial = true } else { status.headOID = parts[2] }
                case "branch.head":
                    status.branch = parts[2] == "(detached)" ? nil : parts[2]
                case "branch.upstream":
                    status.upstream = parts[2]
                case "branch.ab":
                    for piece in parts[2].split(separator: " ") {
                        if piece.hasPrefix("+") { status.ahead = Int(piece.dropFirst()) ?? 0 }
                        if piece.hasPrefix("-") { status.behind = Int(piece.dropFirst()) ?? 0 }
                    }
                default: break
                }
            case "1":
                // 1 XY sub mH mI mW hH hI path
                let f = token.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false).map(String.init)
                guard f.count == 9 else { continue }
                var change = FileChange(path: f[8], oldPath: nil, kind: kind(xy: f[1]), isSubmodule: f[2].hasPrefix("S"))
                columns(f[1], hash: f[7], into: &change)
                status.changes.append(change)
            case "2":
                // 2 XY sub mH mI mW hH hI Xscore path <NUL> origPath
                let f = token.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false).map(String.init)
                let orig = i < tokens.count ? tokens[i] : nil
                i += 1
                guard f.count == 10 else { continue }
                var k = kind(xy: f[1])
                var old = orig
                // A copy leaves the source in place, so present it as a plain addition.
                if f[8].hasPrefix("C") { k = .added; old = nil } else if k == .modified { k = .renamed }
                var change = FileChange(path: f[9], oldPath: old, kind: k, isSubmodule: f[2].hasPrefix("S"))
                columns(f[1], hash: f[7], into: &change)
                status.changes.append(change)
            case "u":
                // u XY sub m1 m2 m3 mW h1 h2 h3 path
                let f = token.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false).map(String.init)
                guard f.count == 11 else { continue }
                // A side that deleted the file has no mode for it.
                status.changes.append(FileChange(path: f[10], oldPath: nil, kind: .conflicted, isSubmodule: f[2].hasPrefix("S"),
                                                 indexState: "U", worktreeState: "U",
                                                 conflict: ConflictSides(ours: f[4] != "000000", theirs: f[5] != "000000")))
            case "?":
                status.changes.append(FileChange(path: String(token.dropFirst(2)), oldPath: nil, kind: .untracked,
                                                 indexState: "?", worktreeState: "?"))
            default:
                break
            }
        }
        status.changes.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return status
    }

    /// The two columns of an entry, "." standing for no change, and the index's blob of it.
    private static func columns(_ xy: String, hash: String, into change: inout FileChange) {
        let chars = Array(xy)
        guard chars.count == 2 else { return }
        change.indexState = chars[0] == "." ? " " : chars[0]
        change.worktreeState = chars[1] == "." ? " " : chars[1]
        change.indexHash = hash
    }

    /// Collapses the index (X) and worktree (Y) columns into one HEAD-vs-worktree verdict,
    /// which is how Android Studio's "Changes" list presents things.
    private static func kind(xy: String) -> FileChange.Kind {
        let chars = Array(xy)
        guard chars.count == 2 else { return .modified }
        let x = chars[0], y = chars[1]
        if x == "U" || y == "U" { return .conflicted }
        if y == "D" || x == "D" { return .deleted }
        if x == "A" { return .added }
        if x == "R" { return .renamed }
        return .modified
    }

    private static func applyNumstat(to status: inout RepoStatus, in dir: URL) async {
        let base = status.isInitial ? emptyTree : "HEAD"
        var stats: [String: (Int, Int)] = [:]
        if let data = try? await run(["diff", "--numstat", "-z", "-M", base], in: dir) {
            stats = parseNumstat(data)
        }
        let root = dir
        // On another computer (#13) one command looks at every changed file: the untracked ones' lines, and each one's
        // stamp, which tells the diff on screen that its file changed.
        var survey: [String: HostFiles.Survey] = [:]
        if root.isSSH {
            survey = await HostFiles.survey(root, paths: status.changes.filter { $0.kind != .deleted }.map(\.path))
            HostFiles.remember(survey, in: root)
        }
        let counts = countsLines(ofUntracked: status.changes.reduce(0) { $0 + ($1.kind == .untracked ? 1 : 0) })
        for idx in status.changes.indices {
            let change = status.changes[idx]
            if let s = stats[change.path] {
                status.changes[idx].additions = s.0
                status.changes[idx].deletions = s.1
            } else if change.kind == .untracked, root.isSSH, let lines = survey[change.path]?.lines {
                status.changes[idx].additions = lines
                status.changes[idx].deletions = 0
            } else if change.kind == .untracked, !root.isSSH, counts, let lines = lineCount(root.appendingPathComponent(change.path)) {
                // Untracked files are invisible to `git diff`; their lines are counted directly.
                status.changes[idx].additions = lines
                status.changes[idx].deletions = 0
            }
        }
    }

    /// Whether the lines of that many untracked files are counted. Each file has to be opened and read, at every look
    /// at the repository: with tens of thousands (#121) that took far longer than git's own list, which waited for it.
    static func countsLines(ofUntracked count: Int) -> Bool { count <= 1000 }

    /// Lines in a text file of up to 512 KB; nil for anything bigger, binary or unreadable.
    static func lineCount(_ url: URL) -> Int? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 512 * 1024,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), !TextCodec.looksBinary(data) else { return nil }
        return lineCount(of: data)
    }

    /// Lines as git counts them: a last line without a newline counts, a final newline adds none.
    static func lineCount(of data: Data) -> Int {
        var lines = data.reduce(into: 0) { if $1 == 0x0A { $0 += 1 } }
        if let last = data.last, last != 0x0A { lines += 1 }
        return lines
    }

    /// Parses `git diff --numstat -z`. Renames are emitted as `a\tb\t\0old\0new\0`.
    static func parseNumstat(_ data: Data) -> [String: (Int, Int)] {
        var result: [String: (Int, Int)] = [:]
        let tokens = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            i += 1
            let f = token.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3 else { continue }
            var path = f[2]
            if path.isEmpty, i + 1 < tokens.count {
                path = tokens[i + 1]
                i += 2
            }
            guard let added = Int(f[0]), let deleted = Int(f[1]) else { continue } // "-" marks binary
            result[path] = (added, deleted)
        }
        return result
    }
}

// MARK: - Log

struct Commit: Identifiable, Hashable {
    var hash: String
    var parents: [String]
    var author: String
    var email: String
    var date: Date
    var refs: [String]
    var subject: String
    var body: String = ""

    var id: String { hash }
    var shortHash: String { String(hash.prefix(7)) }
    var isMerge: Bool { parents.count > 1 }
}

extension Git {
    /// One commit's fields, separated by 0x1f; `logFormat` ends each record with 0x1e.
    static let logFields = "%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%D%x1f%s"
    static let logFormat = logFields + "%x1e"

    /// - Parameter ref: a full ref name (`refs/heads/x`) whose history to list instead of HEAD's. Ignored with `allBranches`.
    static func log(in dir: URL, skip: Int, limit: Int, query: String, allBranches: Bool, ref: String? = nil) async throws -> [Commit] {
        try await log(in: dir, skip: skip, limit: limit, query: query, scope: allBranches ? ["--all"] : (ref.map { [$0] } ?? []))
    }

    /// - Parameter scope: what to list: nothing for HEAD, `--all`, a full ref name, or a range such as
    ///   `["HEAD", "^refs/heads/main"]`. None of these can be read as another option.
    /// - Parameter author: lists only their commits (#58).
    static func log(in dir: URL, skip: Int, limit: Int, query: String, scope: [String] = [], author: LogAuthor? = nil) async throws -> [Commit] {
        // Full ref names, so a local "feature/x" and a remote "origin/x" can be told apart.
        let byWhom = author?.logArguments ?? []
        var args = ["log", "--format=\(logFormat)", "--decorate=full", "--skip=\(skip)", "--max-count=\(limit)", "--date-order"] + byWhom + scope
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            // Match the subject/body or the author, case-insensitively.
            args += ["-i", "--fixed-strings", "--grep=\(q)"]
        }
        let data = try await run(args, in: dir, okStatuses: [0, 128])
        var commits = parseLog(data)
        if !q.isEmpty, skip == 0 {
            // A query that looks like a hash should also find that commit; author matches are merged in too.
            if q.count >= 4, q.allSatisfy({ $0.isHexDigit }),
               let hit = try? await run(["log", "-1", "--format=\(logFormat)", "--decorate=full"] + byWhom + [q], in: dir) {
                let direct = parseLog(hit)
                commits = direct + commits.filter { c in !direct.contains(where: { $0.hash == c.hash }) }
            }
            // With an author picked, the query looks in their messages only.
            if author == nil, let byAuthor = try? await run(["log", "--format=\(logFormat)", "--decorate=full", "--max-count=\(limit)", "-i", "--author=\(q)"]
                                             + scope, in: dir) {
                let seen = Set(commits.map(\.hash))
                commits += parseLog(byAuthor).filter { !seen.contains($0.hash) }
                commits.sort { $0.date > $1.date }
            }
        }
        return commits
    }

    /// How many commits only `left` has and only `right` has (`git rev-list --left-right --count left...right`); nil
    /// when either cannot be resolved.
    static func leftRightCounts(_ left: String, _ right: String, in dir: URL) async -> (left: Int, right: Int)? {
        guard let output = try? await runString(["rev-list", "--left-right", "--count", "\(left)...\(right)", "--"], in: dir) else { return nil }
        let numbers = output.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        return numbers.count == 2 ? (numbers[0], numbers[1]) : nil
    }

    static func parseLog(_ data: Data) -> [Commit] {
        data.split(separator: 0x1e, omittingEmptySubsequences: true).compactMap(parseCommit)
    }

    /// One record of `logFields`.
    static func parseCommit(_ record: Data) -> Commit? {
        let fields = record.split(separator: 0x1f, omittingEmptySubsequences: false).map {
            String(decoding: $0, as: UTF8.self)
        }
        guard fields.count >= 7 else { return nil }
        let hash = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard hash.count >= 7 else { return nil }
        let refs = fields[5].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return Commit(
            hash: hash,
            parents: fields[1].split(separator: " ").map(String.init),
            author: fields[2],
            email: fields[3],
            date: Date(timeIntervalSince1970: TimeInterval(fields[4]) ?? 0),
            refs: refs,
            subject: fields[6],
            // `graphHistory` reads the body too, after the subject.
            body: fields.count > 7 ? fields[7].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        )
    }

    /// The newest `limit` commits `scope` lists (HEAD's when it is empty), children before parents, each with its whole
    /// message: what the Git graph's search and author filter look through (#78).
    static func graphHistory(in dir: URL, scope: [String], limit: Int) async throws -> [Commit] {
        let data = try await run(["log", "--format=\(logFields)%x1f%b%x1e", "--decorate=full", "--max-count=\(limit)", "--date-order"] + scope,
                                 in: dir, okStatuses: [0, 128])
        return parseLog(data)
    }

    static func commitBody(_ hash: String, in dir: URL) async -> String {
        ((try? await runString(["log", "-1", "--format=%B", hash], in: dir)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Files touched by a commit, compared against its first parent (or the empty tree for a root commit).
    static func commitFiles(_ commit: Commit, in dir: URL) async throws -> [FileChange] {
        let base = commit.parents.first ?? emptyTree
        async let namesData = run(["diff", "--name-status", "-z", "-M", base, commit.hash], in: dir)
        async let statData = run(["diff", "--numstat", "-z", "-M", base, commit.hash], in: dir)
        let stats = parseNumstat((try? await statData) ?? Data())
        var changes = parseNameStatus(try await namesData)
        for idx in changes.indices {
            if let s = stats[changes[idx].path] {
                changes[idx].additions = s.0
                changes[idx].deletions = s.1
            }
        }
        return changes
    }

    /// Parses `git diff --name-status -z`: `M\0path\0`, `R100\0old\0new\0`.
    static func parseNameStatus(_ data: Data) -> [FileChange] {
        let tokens = data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        var changes: [FileChange] = []
        var i = 0
        while i < tokens.count {
            let code = tokens[i]
            i += 1
            guard let letter = code.first, i < tokens.count else { break }
            switch letter {
            case "R":
                guard i + 1 < tokens.count else { return changes }
                changes.append(FileChange(path: tokens[i + 1], oldPath: tokens[i], kind: .renamed))
                i += 2
            case "C":
                guard i + 1 < tokens.count else { return changes }
                changes.append(FileChange(path: tokens[i + 1], oldPath: nil, kind: .added))
                i += 2
            case "A":
                changes.append(FileChange(path: tokens[i], oldPath: nil, kind: .added)); i += 1
            case "D":
                changes.append(FileChange(path: tokens[i], oldPath: nil, kind: .deleted)); i += 1
            case "U":
                changes.append(FileChange(path: tokens[i], oldPath: nil, kind: .conflicted)); i += 1
            default:
                changes.append(FileChange(path: tokens[i], oldPath: nil, kind: .modified)); i += 1
            }
        }
        changes.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return changes
    }

    /// Blob contents at `rev:path`, or nil when the path does not exist in that revision.
    static func blob(rev: String, path: String, in dir: URL) async -> Data? {
        try? await run(["cat-file", "blob", "\(rev):\(path)"], in: dir)
    }

    /// How long to wait before each further try at something that may be held for a moment, by what writes or scans it.
    static let retryPauses: [UInt64] = [40_000_000, 120_000_000, 360_000_000]

    /// `blob` for a diff, which must not take a version it could not read for one that is not there: the whole file would
    /// show as new (#172). Nil when `rev` has no file at `path`; git failing at it is an error, after a few tries, as it does
    /// at times while something else writes to the repository.
    static func readBlob(rev: String, path: String, in dir: URL) async throws -> Data? {
        var pauses = retryPauses[...]
        while true {
            do {
                return try await run(["cat-file", "blob", "\(rev):\(path)"], in: dir)
            } catch {
                // The other computer (#13) was not reached: its connection has tries of its own.
                if error is CancellationError || error is SSHError { throw error }
                if let there = try? await hasFile(rev: rev, path: path, in: dir), !there { return nil }
                guard let pause = pauses.popFirst() else { throw error }
                try await Task.sleep(nanoseconds: pause)
            }
        }
    }

    /// Whether `rev` lists a file at `path`: not a folder, nor a submodule.
    private static func hasFile(rev: String, path: String, in dir: URL) async throws -> Bool {
        // The index, or what a conflict has there: "100644 <hash> <stage>\t<path>".
        let stage = rev.hasPrefix(":") ? " " + rev.dropFirst() : ""
        let listed = try await runString(stage.isEmpty ? ["ls-tree", "--full-tree", "-z", rev, "--", path]
                                                       : ["ls-files", "-s", "-z", "--", ":(top,literal)\(path)"], in: dir)
        return listed.split(separator: "\0").contains { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, parts[1] == path, parts[0].hasSuffix(stage) else { return false }
            return parts[0].hasPrefix("100") || parts[0].hasPrefix("120")
        }
    }

    /// Every tracked and untracked-but-not-ignored file, relative to the repository root. A file whose deletion is
    /// staged is no longer in the index but is still a change: it is listed too, as one deleted only on disk is.
    static func listFiles(in dir: URL) async -> [String] {
        guard let data = try? await run(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], in: dir) else { return [] }
        let deleted = (try? await run(["diff", "--cached", "--name-only", "--diff-filter=D", "-M", "-z"], in: dir)) ?? Data()
        var seen = Set<String>()
        var files: [String] = []
        for token in data.split(separator: 0, omittingEmptySubsequences: true) + deleted.split(separator: 0, omittingEmptySubsequences: true) {
            let path = String(decoding: token, as: UTF8.self)
            if seen.insert(path).inserted { files.append(path) }
        }
        return files
    }

    /// What `.gitignore` and the other exclude files leave out, relative to the repository root. A folder an ignore
    /// pattern matches is listed once, with a trailing slash, rather than file by file: `node_modules/` costs one line.
    /// (`ls-files --ignored --directory` would miss an ignored file inside an untracked folder; `status` does not.)
    static func listIgnored(in dir: URL) async -> [String] {
        let args = ["status", "--porcelain", "-z", "--ignored=matching", "--untracked-files=normal", "--no-renames",
                    "--ignore-submodules=all"]
        guard let data = try? await run(args, in: dir) else { return [] }
        return data.split(separator: 0, omittingEmptySubsequences: true).compactMap { entry in
            entry.starts(with: "!! ".utf8) ? String(decoding: entry.dropFirst(3), as: UTF8.self) : nil
        }
    }
}

// MARK: - Grep

struct GrepHit: Hashable {
    var path: String
    var line: Int
    var column: Int
    var text: String
}

struct GrepOptions: Equatable {
    var caseSensitive = false
    var wholeWord = false
    var regex = false
    var fileMask = ""
}

extension Git {
    /// Streams `git grep` matches. Covers tracked and untracked files while honouring .gitignore.
    static func grep(_ pattern: String, options: GrepOptions, in dir: URL, limit: Int,
                     onHits: @escaping @Sendable ([GrepHit]) -> Void) async throws {
        var args = ["grep", "-n", "--column", "-I", "--untracked", "--null", "--no-color"]
        args.append(options.regex ? "-E" : "-F")
        if !options.caseSensitive { args.append("-i") }
        if options.wholeWord { args.append("-w") }
        args += ["-e", pattern]
        let masks = options.fileMask.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }).map(String.init)
        if !masks.isEmpty {
            args.append("--")
            args += masks.map { $0.contains("*") || $0.contains("/") ? $0 : "*\($0)*" }
        }

        let state = GrepState()
        try await stream(args, in: dir) { chunk in
            state.pending.append(chunk)
            var hits: [GrepHit] = []
            // Records are newline-terminated; hold back a trailing partial record for the next chunk.
            var cursor = state.pending.startIndex
            while let newline = state.pending[cursor...].firstIndex(of: 0x0A) {
                let record = state.pending[cursor..<newline]
                cursor = state.pending.index(after: newline)
                if let hit = parseGrepRecord(record) {
                    hits.append(hit)
                    state.total += 1
                    if state.total >= limit { break }
                }
            }
            state.pending = Data(state.pending[cursor...])
            if !hits.isEmpty { onHits(hits) }
            return state.total < limit
        }
    }

    /// One `--null` record: `path\0line\0column\0text`.
    static func parseGrepRecord(_ record: Data) -> GrepHit? {
        let parts = record.split(separator: 0, maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4,
              let line = Int(String(decoding: parts[1], as: UTF8.self)),
              let column = Int(String(decoding: parts[2], as: UTF8.self)) else { return nil }
        var textData = parts[3]
        if textData.last == 0x0D { textData = textData.dropLast() }
        // Minified files can put megabytes on one line; keep only a window around the match.
        var col = column
        if textData.count > 400 {
            let start = max(0, column - 1 - 120)
            let end = min(textData.count, start + 400)
            textData = textData[(textData.startIndex + start)..<(textData.startIndex + end)]
            col = column - start
        }
        return GrepHit(path: String(decoding: parts[0], as: UTF8.self), line: line, column: col,
                       text: String(decoding: textData, as: UTF8.self))
    }
}
