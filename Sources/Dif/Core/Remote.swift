import Foundation

/// What git is in the middle of: a merge, rebase, cherry-pick or revert that stopped for the user to resolve conflicts.
enum RepoOperation: String, Equatable {
    case merge, rebase, cherryPick, revert

    /// "Merging", for the banner over the Changes list.
    var title: String {
        switch self {
        case .merge: return L("Merging", "正在合并")
        case .rebase: return L("Rebasing", "正在变基")
        case .cherryPick: return L("Cherry-picking", "正在拣选")
        case .revert: return L("Reverting", "正在还原")
        }
    }

    /// The git command that continues or abandons it.
    var command: String {
        switch self {
        case .merge: return "merge"
        case .rebase: return "rebase"
        case .cherryPick: return "cherry-pick"
        case .revert: return "revert"
        }
    }
}

/// How a pull joins the branch with what came in, when they have both moved on.
enum PullMode: Equatable {
    /// Whatever the user's git settings say (`pull.rebase`, `pull.ff`).
    case configured
    case merge
    case rebase
}

/// What bringing a branch that is not checked out up to its upstream came to.
enum BranchUpdate: Equatable {
    /// Moved forward to the upstream, by this many commits.
    case updated(Int)
    /// The upstream has nothing the branch lacks; `ahead` of the branch's own commits are not on it yet.
    case upToDate(ahead: Int)
    /// Each has commits the other lacks: only a merge or a rebase brings them together, on the branch checked out.
    case diverged(ahead: Int, behind: Int)
}

/// Branches, remotes and git's interrupted operations. Each runs git as the user would in a terminal; nothing here
/// forces anything (no `--force`, no `reset --hard`).
extension Git {
    /// The repository's own directory: `.git`, or a linked worktree's directory inside the main one.
    static func gitDirectory(in dir: URL) async -> URL? {
        guard let out = try? await runString(["rev-parse", "--absolute-git-dir"], in: dir) else { return nil }
        let path = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : dir.repositoryURL(path: path)
    }

    static func operationAt(_ directory: URL) async throws -> RepoOperation? {
        if directory.isFileURL { return operation(in: directory) }
        let q = SSHRepository.quote(directory.path)
        let data = try await Files.shell(directory, "cd " + q + " && if [ -d rebase-merge ] || [ -d rebase-apply ]; then printf rebase; elif [ -f MERGE_HEAD ]; then printf merge; elif [ -f CHERRY_PICK_HEAD ]; then printf cherryPick; elif [ -f REVERT_HEAD ]; then printf revert; fi")
        return RepoOperation(rawValue: String(decoding: data, as: UTF8.self))
    }

    static func preparedMessageAt(_ directory: URL) async -> String? {
        guard let data = try? await Files.read(directory.appendingPathComponent("MERGE_MSG")) else { return nil }
        let text = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("#") }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// What git is in the middle of, from the marker files it keeps in its directory.
    static func operation(in gitDirectory: URL) -> RepoOperation? {
        let fm = FileManager.default
        func exists(_ name: String) -> Bool { fm.fileExists(atPath: gitDirectory.appendingPathComponent(name).path) }
        if exists("rebase-merge") || exists("rebase-apply") { return .rebase }
        if exists("MERGE_HEAD") { return .merge }
        if exists("CHERRY_PICK_HEAD") { return .cherryPick }
        if exists("REVERT_HEAD") { return .revert }
        return nil
    }

    /// The message git prepared for the commit that finishes a merge (`MERGE_MSG`), without its comment lines.
    static func preparedMessage(in gitDirectory: URL) -> String? {
        guard let text = try? String(contentsOf: gitDirectory.appendingPathComponent("MERGE_MSG"), encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("#") }
        let message = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : message
    }

    // MARK: Branches

    /// Why `name` cannot be a new branch, or nil when it can. Mirrors `git check-ref-format --branch`, without a process.
    static func branchNameProblem(_ name: String, existing: Set<String>) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return L("Type a name", "请输入名称") }
        if existing.contains(trimmed) { return L("A branch named “\(trimmed)” already exists", "已有名为“\(trimmed)”的分支") }
        let bad = trimmed.hasPrefix("-") || trimmed.hasPrefix("/") || trimmed.hasSuffix("/") || trimmed.hasSuffix(".")
            || trimmed.hasSuffix(".lock") || trimmed.contains("..") || trimmed.contains("//") || trimmed.contains("@{")
            || trimmed == "@" || trimmed == "HEAD" || trimmed.split(separator: "/").contains { $0.hasPrefix(".") }
            || trimmed.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || " ~^:?*[\\".unicodeScalars.contains($0) }
        return bad ? L("Not a valid branch name", "不是有效的分支名") : nil
    }

    static func switchBranch(_ name: String, in dir: URL) async throws {
        _ = try await run(["switch", "--quiet", "--no-guess", name], in: dir)
    }

    /// Creates `name` at `start` (HEAD when nil) and switches to it.
    static func createBranch(_ name: String, at start: String?, in dir: URL) async throws {
        _ = try await run(["switch", "--quiet", "--no-track", "-c", name] + (start.map { [$0] } ?? []), in: dir)
    }

    /// A local branch following the remote branch `remote` ("origin/feature"), switched to.
    static func trackBranch(_ remote: String, as local: String, in dir: URL) async throws {
        _ = try await run(["switch", "--quiet", "-c", local, "--track", remote], in: dir)
    }

    /// Checks out a commit with no branch (a detached HEAD), to look at or build an old version.
    static func detach(at commit: String, in dir: URL) async throws {
        _ = try await run(["switch", "--quiet", "--detach", commit], in: dir)
    }

    /// The files a checkout refused to overwrite, from git's message; empty when that was not why it failed.
    static func overwrittenFiles(_ message: String) -> [String] {
        guard message.contains("would be overwritten by") else { return [] }
        var files: [String] = []
        var listing = false
        for line in message.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.contains("would be overwritten by") { listing = true; continue }
            guard listing else { continue }
            if line.hasPrefix("\t") { files.append(line.trimmingCharacters(in: .whitespaces)) } else if !files.isEmpty { break }
        }
        return files
    }

    // MARK: Stash (for a checkout that carries the local changes over)

    static func stash(message: String, in dir: URL) async throws {
        _ = try await run(["stash", "push", "--quiet", "--message", message], in: dir)
    }

    static func unstash(in dir: URL) async throws {
        _ = try await run(["stash", "pop", "--quiet"], in: dir)
    }

    // MARK: Remotes

    static func remotes(in dir: URL) async -> [String] {
        let out = (try? await runString(["remote"], in: dir)) ?? ""
        return out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Brings every remote's branches up to date, dropping the ones deleted there.
    static func fetch(in dir: URL) async throws {
        _ = try await run(["fetch", "--all", "--prune", "--quiet"], in: dir)
    }

    /// - Parameter autostash: puts local changes aside first and back afterwards.
    static func pull(mode: PullMode, autostash: Bool, in dir: URL) async throws {
        var args = ["pull", "--quiet"]
        switch mode {
        case .configured: break
        case .merge: args.append("--no-rebase")
        case .rebase: args.append("--rebase")
        }
        // A merge commit takes git's own message; there is no editor to ask.
        if mode != .rebase { args.append("--no-edit") }
        if autostash { args.append("--autostash") }
        _ = try await run(args, in: dir, environment: ["GIT_EDITOR": "true", "GIT_MERGE_AUTOEDIT": "no"])
    }

    /// Where a branch's upstream is fetched from: its remote ("." for this repository) and the branch there
    /// ("refs/heads/x"), when both are plain enough to hand to `git fetch` as they are.
    static func fetchSource(of branch: String, in dir: URL) async -> (remote: String, merge: String)? {
        func config(_ key: String) async -> String {
            ((try? await runString(["config", "--get", key], in: dir)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let remote = await config("branch.\(branch).remote")
        let merge = await config("branch.\(branch).merge")
        let plain = merge.hasPrefix("refs/heads/") && !merge.contains(":") && !merge.contains("*") && !merge.contains(where: \.isWhitespace)
        guard plain, !remote.isEmpty, !remote.hasPrefix("-") else { return nil }
        return (remote, merge)
    }

    /// Brings a branch that is not checked out up to its upstream (`git fetch <remote> x:x`), leaving HEAD, the index
    /// and the work tree as they are. Only ever forward; git refuses a branch checked out in any work tree.
    static func updateBranch(_ branch: String, in dir: URL) async throws -> BranchUpdate {
        guard let source = await fetchSource(of: branch, in: dir) else {
            throw WorkingTree.Failure(message: L("\(branch) follows no remote branch.", "\(branch) 没有跟踪的远程分支。"))
        }
        let local = "refs/heads/" + branch
        let before = await resolveCommit(local, in: dir)
        var rejection: Failure?
        do {
            _ = try await run(["fetch", "--quiet", source.remote, "\(source.merge):\(local)"], in: dir)
        } catch let failure as Failure where failure.status == 1 {
            // Turned away as not a fast-forward (a failure to reach the remote, or a branch checked out somewhere, is 128).
            rejection = failure
        }
        if let before, let after = await resolveCommit(local, in: dir), before != after {
            let count = ((try? await runString(["rev-list", "--count", "\(before)..\(after)"], in: dir)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .updated(Int(count) ?? 0)
        }
        guard let rejection else { return .upToDate(ahead: 0) }
        // Which way it is, the upstream's tip tells: fetched on its own, which also brings the upstream's tracking
        // branch along (some versions of git leave that behind with the rejection).
        _ = try await run(["fetch", "--quiet", source.remote, source.merge], in: dir)
        let counts = (try? await runString(["rev-list", "--left-right", "--count", "\(local)...FETCH_HEAD"], in: dir)) ?? ""
        let numbers = counts.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard numbers.count == 2 else { throw rejection }
        let (ahead, behind) = (numbers[0], numbers[1])
        if ahead > 0, behind == 0 { return .upToDate(ahead: ahead) }
        if ahead > 0, behind > 0 { return .diverged(ahead: ahead, behind: behind) }
        throw rejection
    }

    /// The branches checked out in the repository's work trees ("refs/heads/x"), which git moves only from there.
    static func checkedOutBranches(in dir: URL) async -> Set<String> {
        Set(await worktrees(in: dir).compactMap(\.branch))
    }

    /// Pushes the current branch to its upstream, or to `remote` under its own name (then tracked from there).
    static func push(branch: String, setUpstreamTo remote: String?, in dir: URL) async throws {
        var args = ["push", "--quiet"]
        if let remote { args += ["--set-upstream", remote, "HEAD:refs/heads/" + branch] }
        _ = try await run(args, in: dir)
    }

    /// Commits a push would send: those not on the upstream, or with none, those on no branch of `remote`.
    static func outgoingCommits(upstream: String?, remote: String?, in dir: URL, limit: Int = 50) async -> [Commit] {
        var args = ["log", "--format=\(logFormat)", "--max-count=\(limit)"]
        if upstream != nil {
            args += ["@{upstream}..HEAD"]
        } else if let remote {
            args += ["HEAD", "--not", "--remotes=\(remote)"]
        } else {
            args += ["HEAD"]
        }
        guard let data = try? await run(args, in: dir) else { return [] }
        return parseLog(data)
    }

    /// Why a push was turned away, in git's words: the remote has commits the branch does not.
    static func isRejectedAsBehind(_ message: String) -> Bool {
        message.contains("[rejected]") && (message.contains("non-fast-forward") || message.contains("fetch first"))
    }

    // MARK: Interrupted operations

    static func continueOperation(_ operation: RepoOperation, in dir: URL) async throws {
        // The commit message is git's own, as prepared; no editor opens.
        _ = try await run([operation.command, "--continue"], in: dir, environment: ["GIT_EDITOR": "true"])
    }

    static func abortOperation(_ operation: RepoOperation, in dir: URL) async throws {
        _ = try await run([operation.command, "--abort"], in: dir)
    }
}

// MARK: - Conflicts

/// The two versions of a file in conflict: HEAD's, and the one being merged in (the incoming commit, branch or stash).
enum ConflictSide {
    case ours, theirs

    var flag: String { self == .ours ? "--ours" : "--theirs" }
}

extension Git {
    /// Tells git a file in conflict is resolved, as it now is on disk.
    static func markResolved(_ paths: [String], in dir: URL) async throws {
        _ = try await run(["--literal-pathspecs", "add", "--"] + paths, in: dir)
    }

    /// Resolves a file in conflict by taking one side whole.
    static func takeSide(_ side: ConflictSide, path: String, in dir: URL) async throws {
        _ = try await run(["--literal-pathspecs", "checkout", side.flag, "--", path], in: dir)
        try await markResolved([path], in: dir)
    }

    /// Whether `data` still has git's conflict markers in it (a line starting with `<<<<<<< ` or `>>>>>>> `).
    static func hasConflictMarkers(_ data: Data) -> Bool {
        var atLineStart = true
        var index = data.startIndex
        while index < data.endIndex {
            let byte = data[index]
            if atLineStart, byte == UInt8(ascii: "<") || byte == UInt8(ascii: ">") {
                let end = data.index(index, offsetBy: 8, limitedBy: data.endIndex) ?? data.endIndex
                let run = data[index..<end]
                if run.count == 8, run.dropLast().allSatisfy({ $0 == byte }), run.last == UInt8(ascii: " ") || run.last == 0x0A || run.last == 0x0D {
                    return true
                }
            }
            atLineStart = byte == 0x0A
            index = data.index(after: index)
        }
        return false
    }
}

/// One conflict git wrote into a file: HEAD's lines, the base's (with `merge.conflictStyle = diff3`), the incoming
/// lines, between marker lines. Line numbers are 0-based rows of the file.
struct ConflictBlock: Equatable {
    /// The `<<<<<<<` line.
    var start: Int
    /// The `|||||||` line, when the common ancestor's lines are shown too.
    var base: Int?
    /// The `=======` line.
    var middle: Int
    /// The `>>>>>>>` line.
    var end: Int

    var ours: Range<Int> { (start + 1)..<(base ?? middle) }
    var theirs: Range<Int> { (middle + 1)..<end }

    /// Every complete conflict in `lines`, in order. A marker line is seven of its character, then a space or nothing.
    static func find(in lines: [String]) -> [ConflictBlock] {
        func marker(_ line: String, _ character: Character) -> Bool {
            guard line.count >= 7 else { return false }
            let prefix = line.prefix(7)
            guard prefix.allSatisfy({ $0 == character }) else { return false }
            return line.count == 7 || line.dropFirst(7).first == " " || line.dropFirst(7).first == "\r"
        }
        var blocks: [ConflictBlock] = []
        var start: Int?, base: Int?, middle: Int?
        for (index, line) in lines.enumerated() {
            guard let first = line.first, first == "<" || first == "|" || first == "=" || first == ">" else { continue }
            if marker(line, "<") {
                (start, base, middle) = (index, nil, nil)
            } else if start != nil, middle == nil, base == nil, marker(line, "|") {
                base = index
            } else if start != nil, middle == nil, marker(line, "=") {
                middle = index
            } else if let s = start, let m = middle, marker(line, ">") {
                blocks.append(ConflictBlock(start: s, base: base, middle: m, end: index))
                (start, base, middle) = (nil, nil, nil)
            }
        }
        return blocks
    }

    /// The lines that replace the whole block for `choice`.
    func resolution(_ choice: ConflictChoice, in lines: [String]) -> [String] {
        switch choice {
        case .ours: return Array(lines[ours])
        case .theirs: return Array(lines[theirs])
        case .both: return Array(lines[ours]) + Array(lines[theirs])
        }
    }
}

enum ConflictChoice: Equatable { case ours, theirs, both }

/// Which version of a file in conflict the left side of the viewer shows; the right side is the file itself.
enum ConflictBase: String, CaseIterable {
    case head, base, incoming

    /// For `git cat-file`: HEAD's version, or the index stage git keeps for the conflict (1 base, 3 incoming).
    var rev: String {
        switch self {
        case .head: return "HEAD"
        case .base: return ":1"
        case .incoming: return ":3"
        }
    }

    var title: String {
        switch self {
        case .head: return "HEAD"
        case .base: return L("Base", "共同祖先")
        case .incoming: return L("Incoming", "传入")
        }
    }
}
