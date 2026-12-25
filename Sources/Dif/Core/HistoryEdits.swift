import Foundation

/// How far a reset goes, as git's own modes (and the IDE's Reset dialog) put it.
enum ResetMode: String, CaseIterable, Equatable {
    /// The commits after the target come back as staged changes.
    case soft
    /// They come back as local changes (the default).
    case mixed
    /// They and every local change to tracked files are thrown away.
    case hard
    /// They are thrown away; local changes stay, and git refuses if one is in a file those commits touched.
    case keep

    var title: String {
        switch self {
        case .soft: return "Soft"
        case .mixed: return "Mixed"
        case .hard: return "Hard"
        case .keep: return "Keep"
        }
    }

    var detail: String {
        switch self {
        case .soft: return L("The changes of the commits after it come back staged; local changes stay as they are.",
                             "其后提交的改动回到暂存区；本地改动保持不变。")
        case .mixed: return L("The changes of the commits after it come back as local changes, with yours.",
                              "其后提交的改动变回本地改动，和你现有的改动放在一起。")
        case .hard: return L("The commits after it and every local change to tracked files are thrown away. New files stay.",
                             "其后的提交和已跟踪文件的所有本地改动都会丢弃。新文件保留。")
        case .keep: return L("The commits after it are thrown away; your local changes stay. Refused if they touch the same files.",
                             "其后的提交会丢弃，本地改动保留。如果两者改了同一个文件，git 会拒绝。")
        }
    }
}

/// A move of the branch (or of a detached HEAD) that DiffCode made, and how to take it back.
struct HeadMove: Equatable {
    /// The branch that moved; nil for a detached HEAD.
    var branch: String?
    var before: String
    var after: String
    /// How the branch goes back: as the reset was done; `keep` after a merge, rebase, cherry-pick or revert.
    var mode: ResetMode
    /// What a hard reset threw away of the local changes, kept as a stash commit that is in no list (`stash create`).
    var snapshot: String?
}

/// Writing history the way the IDE's Log and branch menus do: cherry-pick, revert, reset, merge, rebase, and deleting
/// and renaming branches. Each is git's own command; DiffCode only remembers enough to take it back.
extension Git {
    static func head(in dir: URL) async throws -> String {
        try await runString(["rev-parse", "--verify", "HEAD"], in: dir).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The checked-out branch's name; nil for a detached HEAD.
    static func currentBranch(in dir: URL) async -> String? {
        let out = (try? await runString(["symbolic-ref", "--quiet", "--short", "HEAD"], in: dir)) ?? ""
        let name = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Where HEAD is now, as a move starting there will record it.
    private static func position(in dir: URL) async throws -> (branch: String?, head: String) {
        (await currentBranch(in: dir), try await head(in: dir))
    }

    /// Whether `ancestor` is in the history of `descendant` (a commit is in its own).
    static func isAncestor(_ ancestor: String, of descendant: String, in dir: URL) async -> Bool {
        (try? await run(["merge-base", "--is-ancestor", ancestor, descendant], in: dir)) != nil
    }

    /// The remote branches that have `commit` in their history ("origin/main"); empty when it was never pushed.
    static func remoteBranches(containing commit: String, in dir: URL) async -> [String] {
        let out = (try? await runString(["branch", "-r", "--format=%(refname:short)", "--contains", commit], in: dir)) ?? ""
        return out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasSuffix("/HEAD") }
    }

    /// The commits `revisions` select ("a..b", or "x", "--not", "--branches"), newest first.
    static func commits(_ revisions: String..., in dir: URL, limit: Int = 50) async -> [Commit] {
        (try? await tryCommits(revisions, in: dir, limit: limit)) ?? []
    }

    /// `commits`, or why git could not tell.
    private static func tryCommits(_ revisions: [String], in dir: URL, limit: Int) async throws -> [Commit] {
        parseLog(try await run(["log", "--format=\(logFormat)", "--max-count=\(limit)"] + revisions + ["--"], in: dir))
    }

    /// How many commits `revisions` select; 0 when git cannot tell.
    static func count(_ revisions: String..., in dir: URL) async -> Int {
        let out = (try? await runString(["rev-list", "--count"] + revisions + ["--"], in: dir)) ?? ""
        return Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// Of `hashes`, those whose changes HEAD already has as another commit (cherry-picked before, or rebased).
    static func alreadyApplied(_ hashes: [String], in dir: URL) async -> Set<String> {
        var applied = Set<String>()
        for hash in hashes.prefix(50) {
            // Lists just `hash`, marked "-" when HEAD has a commit with the same changes.
            let out = (try? await runString(["cherry", "HEAD", hash, hash + "^"], in: dir)) ?? ""
            if out.hasPrefix("-") { applied.insert(hash) }
        }
        return applied
    }

    // MARK: Cherry-pick and revert

    /// Applies `hashes` on top of HEAD as new commits, in the order given (oldest first).
    @discardableResult
    static func cherryPick(_ hashes: [String], in dir: URL) async throws -> HeadMove {
        let (branch, before) = try await position(in: dir)
        _ = try await run(["cherry-pick"] + hashes, in: dir, environment: ["GIT_EDITOR": "true"])
        return HeadMove(branch: branch, before: before, after: try await head(in: dir), mode: .keep)
    }

    /// Adds commits that undo `hashes`, in the order given (newest first), each with git's "Revert …" message.
    @discardableResult
    static func revert(_ hashes: [String], in dir: URL) async throws -> HeadMove {
        let (branch, before) = try await position(in: dir)
        _ = try await run(["revert", "--no-edit"] + hashes, in: dir, environment: ["GIT_EDITOR": "true"])
        return HeadMove(branch: branch, before: before, after: try await head(in: dir), mode: .keep)
    }

    /// Leaves out the commit the operation stopped at and goes on with the rest (rebase, cherry-pick, revert).
    static func skipOperation(_ operation: RepoOperation, in dir: URL) async throws {
        _ = try await run([operation.command, "--skip"], in: dir, environment: ["GIT_EDITOR": "true"])
    }

    // MARK: Reset

    /// Moves the current branch to `target`. Before a hard reset, the local changes it throws away are kept as a
    /// commit in no list, so that the reset can be taken back with them.
    static func reset(to target: String, mode: ResetMode, in dir: URL) async throws -> HeadMove {
        let (branch, before) = try await position(in: dir)
        var snapshot: String?
        if mode == .hard {
            let out = try await runString(["stash", "create"], in: dir).trimmingCharacters(in: .whitespacesAndNewlines)
            snapshot = out.isEmpty ? nil : out
        }
        _ = try await run(["reset", "--quiet", "--" + mode.rawValue, target], in: dir)
        return HeadMove(branch: branch, before: before, after: try await head(in: dir), mode: mode, snapshot: snapshot)
    }

    /// Takes back a move of the branch made here. Refuses once HEAD has moved on, and when going back would drop
    /// commits that were pushed since. Local changes made meanwhile stay (git refuses rather than overwrite them).
    static func undoHeadMove(_ move: HeadMove, in dir: URL) async throws {
        guard let now = try? await position(in: dir), now.branch == move.branch, now.head == move.after else {
            throw WorkingTree.Failure(message: L("HEAD has moved since, so it was left alone.", "之后 HEAD 又变了，所以没有撤销。"))
        }
        // Going back drops the commits `before` does not have (none, after a reset to an older commit).
        if !(await isAncestor(move.after, of: move.before, in: dir)),
           !(await remoteBranches(containing: move.after, in: dir)).isEmpty {
            throw WorkingTree.Failure(message: L("The new commits have been pushed since, so it was left alone.",
                                                 "新的提交已经推送到远程，所以没有撤销。"))
        }
        // A hard reset left a clean working tree; anything in it now is new, and `keep` keeps it.
        let mode: ResetMode = move.mode == .hard ? .keep : move.mode
        _ = try await run(["reset", "--quiet", "--" + mode.rawValue, move.before], in: dir)
        if let snapshot = move.snapshot {
            do {
                _ = try await run(["stash", "apply", "--quiet", snapshot], in: dir)
            } catch {
                throw WorkingTree.Failure(message: L("The branch is back, but the local changes the reset threw away clash with yours. They are kept: git stash apply \(snapshot)",
                                                     "分支已恢复，但重置时丢弃的本地改动与你现在的改动冲突。它们仍然保留着：git stash apply \(snapshot)"))
            }
        }
    }

    // MARK: Merge and rebase

    enum MergeOutcome: Equatable {
        case upToDate, fastForward, merged
        /// It stopped before committing, as asked (squash, no commit): the changes are staged, the commit is the
        /// user's to make.
        case staged(StagedMerge)
    }

    /// How Git ▸ Merge… merges (#133), as git's own options.
    struct MergeOptions: Equatable {
        /// A merge commit even where the branch could just move forward (`--no-ff`).
        var noFastForward = false
        /// The branch's changes as one set of staged changes, with no merge recorded (`--squash`).
        var squash = false
        /// Stop before the merge commit, its changes staged (`--no-commit`).
        var noCommit = false

        /// What git is told. A squash never commits and cannot be told not to fast-forward; without committing, git
        /// would still fast-forward (it says so itself), so no commit means no fast-forward too.
        var arguments: [String] {
            if squash { return ["--squash"] }
            if noCommit { return ["--no-commit", "--no-ff"] }
            return noFastForward ? ["--no-ff"] : []
        }

        /// The merge ends in a commit of its own.
        var commits: Bool { !squash && !noCommit }

        /// What the boxes show: the ones the others decide are ticked or not and cannot be changed.
        var showsNoFastForward: Bool { !squash && (noFastForward || noCommit) }
        var showsNoCommit: Bool { squash || noCommit }
        var noFastForwardApplies: Bool { !squash && !noCommit }
        var noCommitApplies: Bool { !squash }
    }

    /// What a merge that stopped before committing left, to take it back while nothing else changed.
    struct StagedMerge: Equatable {
        var head: String
        /// The staged files as a tree (`write-tree`), to see that nothing else was staged since.
        var tree: String
        var squash: Bool
    }

    /// Merges `ref` into the current branch with git's own message. Stops at conflicts (an error, with the merge in
    /// progress). With `autostash`, local changes in the way are put aside and back.
    static func merge(_ ref: String, options: MergeOptions = MergeOptions(), autostash: Bool, in dir: URL) async throws -> (outcome: MergeOutcome, move: HeadMove) {
        let (branch, before) = try await position(in: dir)
        var args = ["merge", "--no-edit"] + options.arguments
        if autostash { args.append("--autostash") }
        // git's message names the branch as given: "Merge branch 'feature'", not 'refs/heads/feature'.
        let name = await shortestName(ref, in: dir)
        _ = try await run(args + [name], in: dir, environment: ["GIT_EDITOR": "true", "GIT_MERGE_AUTOEDIT": "no"])
        let after = try await head(in: dir)
        if !options.commits {
            // A squash leaves no trace but the staged changes; a merge without its commit leaves MERGE_HEAD.
            let staged = options.squash
                ? (try? await run(["diff", "--cached", "--quiet"], in: dir)) == nil
                : (try? await run(["rev-parse", "--quiet", "--verify", "MERGE_HEAD"], in: dir)) != nil
            if staged, after == before {
                let tree = try await runString(["write-tree"], in: dir).trimmingCharacters(in: .whitespacesAndNewlines)
                return (.staged(StagedMerge(head: after, tree: tree, squash: options.squash)),
                        HeadMove(branch: branch, before: before, after: after, mode: .keep))
            }
        }
        let outcome: MergeOutcome
        if after == before {
            outcome = .upToDate
        } else {
            let parents = try await runString(["rev-list", "--parents", "-n", "1", after], in: dir).split(separator: " ").count - 1
            outcome = parents > 1 ? .merged : .fastForward
        }
        return (outcome, HeadMove(branch: branch, before: before, after: after, mode: .keep))
    }

    /// A squash that stopped at conflicts (#133): git leaves no merge in progress for it, only files to resolve.
    static func squashStopped(in dir: URL) async -> Bool {
        let out = (try? await runString(["diff", "--name-only", "--diff-filter=U"], in: dir)) ?? ""
        return !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Takes back a merge that stopped before committing, or a squash at conflicts (`staged` nil): the staged changes
    /// go, the files the merge changed go back, local changes it did not touch stay. Refuses once HEAD moved or
    /// something else was staged.
    static func undoStagedMerge(_ staged: StagedMerge?, squash: Bool, in dir: URL) async throws {
        if let staged {
            guard (try? await head(in: dir)) == staged.head else {
                throw WorkingTree.Failure(message: L("HEAD has moved since, so it was left alone.", "之后 HEAD 又变了，所以没有撤销。"))
            }
            let tree = (try? await runString(["write-tree"], in: dir))?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard tree == staged.tree else {
                throw WorkingTree.Failure(message: L("Other changes have been staged since, so it was left alone.",
                                                     "之后又暂存了别的改动，所以没有撤销。"))
            }
        }
        guard squash else {
            // It also puts back local changes a retry with them put aside (`--autostash`) holds until the commit.
            _ = try await run(["merge", "--abort"], in: dir)
            return
        }
        // What `merge --abort` does, for a squash that has no merge to abort; it also takes git's SQUASH_MSG away. git
        // would move local changes held for the commit to the stash list; they go back where they were instead.
        let held = (try? await runString(["rev-parse", "--quiet", "--verify", "MERGE_AUTOSTASH"], in: dir))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let held, !held.isEmpty { _ = try await run(["update-ref", "-d", "MERGE_AUTOSTASH"], in: dir) }
        do {
            _ = try await run(["reset", "--quiet", "--merge", "HEAD"], in: dir)
        } catch {
            if let held, !held.isEmpty { _ = try? await run(["update-ref", "MERGE_AUTOSTASH", held], in: dir) }
            throw error
        }
        if let held, !held.isEmpty, (try? await run(["stash", "apply", "--quiet", held], in: dir)) == nil {
            _ = try? await run(["stash", "store", "-m", "autostash", held], in: dir)
            throw WorkingTree.Failure(message: L("The squash is undone, but your local changes put aside for it clash with the files now. They are kept in the stash list.",
                                                 "压缩合并已撤销，但为它暂存的本地改动与现在的文件冲突。它们保留在 Stash 列表中。"))
        }
    }

    /// Local changes a merge put aside (`--autostash`) and holds until its commit, as git does for a squash or a merge
    /// without its commit.
    static func holdsLocalChanges(in dir: URL) async -> Bool {
        (try? await run(["rev-parse", "--quiet", "--verify", "MERGE_AUTOSTASH"], in: dir)) != nil
    }

    /// The message git prepared for a squash's commit (`SQUASH_MSG`), without its comment lines.
    static func squashMessage(in gitDirectory: URL) async -> String? {
        guard let data = await HostFiles.read(gitDirectory.appendingPathComponent("SQUASH_MSG")) else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("#") }
        let message = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : message
    }

    /// Replays the current branch's own commits on top of `ref`. Stops at conflicts (an error, with the rebase in
    /// progress). With `autostash`, local changes are put aside and back (git rebases nothing with them in place).
    static func rebase(onto ref: String, autostash: Bool, in dir: URL) async throws -> HeadMove {
        let (branch, before) = try await position(in: dir)
        var args = ["rebase"]
        if autostash { args.append("--autostash") }
        _ = try await run(args + [ref], in: dir, environment: ["GIT_EDITOR": "true"])
        return HeadMove(branch: branch, before: before, after: try await head(in: dir), mode: .keep)
    }

    /// "feature" for refs/heads/feature, "origin/x" for refs/remotes/origin/x, unless git would take the short
    /// name for something else (a tag of the same name): then the full one.
    static func shortestName(_ fullName: String, in dir: URL) async -> String {
        guard let prefix = ["refs/heads/", "refs/remotes/", "refs/tags/"].first(where: fullName.hasPrefix) else { return fullName }
        let short = String(fullName.dropFirst(prefix.count))
        guard !short.isEmpty, !short.hasPrefix("-") else { return fullName }
        let resolved = (try? await runString(["rev-parse", "--symbolic-full-name", short], in: dir))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return resolved == fullName ? short : fullName
    }

    /// git turned an operation down because of local changes (and not because of conflicts it ran into).
    static func refusedForLocalChanges(_ message: String) -> Bool {
        message.contains("would be overwritten by") || message.contains("commit your changes or stash them")
            || message.contains("Please commit or stash them") || message.contains("cannot rebase: You have unstaged changes")
            || message.contains("cannot rebase: Your index contains uncommitted changes")
    }

    // MARK: Branches

    /// What deleting a local branch came to.
    enum Deletion: Equatable {
        /// It is gone. `tip`: the commit it was at, to bring it back there. `changesIn`: the branch that has all it
        /// changed, where that has other commits for it.
        case done(tip: String, changesIn: String?)
        /// It is still there: these commits are on no other branch, newest first, and no main branch has their changes.
        case unmerged([Commit])
    }

    /// Deletes a local branch; without `force`, only when nothing is lost by it. git itself looks no further than the
    /// branch it follows, or the one checked out, and there for the same commits: a branch merged as one commit (squash)
    /// or rebased is not merged to it (#203).
    static func deleteBranch(_ name: String, force: Bool, in dir: URL) async throws -> Deletion {
        let tip = try await runString(["show-ref", "--verify", "--hash", "refs/heads/" + name], in: dir).trimmingCharacters(in: .whitespacesAndNewlines)
        var changesIn: String?
        if !force {
            do {
                _ = try await run(["branch", "-d", name], in: dir)
                return .done(tip: tip, changesIn: nil)
            } catch let failure as Failure where failure.message.contains("not fully merged") {}
            let own = try await tryCommits([tip, "--not", "--exclude=\(name)", "--branches", "--remotes"], in: dir, limit: 200)
            if !own.isEmpty {
                changesIn = await mainBranch(withChangesOf: tip, but: name, in: dir)
                guard changesIn != nil else { return .unmerged(own) }
            }
        }
        _ = try await run(["branch", "-D", name], in: dir)
        return .done(tip: tip, changesIn: changesIn)
    }

    /// The branches others are merged into, "refs/heads/main" and "main": the one checked out, the usual names, here and
    /// on the remotes, and what a remote has as its default. Never `but` itself, nor two at the same commit.
    private static func mainBranches(but: String, in dir: URL) async -> [(name: String, shortName: String)] {
        let usual: Set<String> = ["main", "master", "develop", "dev", "trunk"]
        let format = "--format=%(objectname)%00%(refname)%00%(refname:short)%00%(symref)%00%(HEAD)"
        let out = (try? await runString(["for-each-ref", format, "refs/heads", "refs/remotes"], in: dir)) ?? ""
        let refs = out.split(separator: "\n").map { $0.split(separator: "\0", omittingEmptySubsequences: false).map(String.init) }.filter { $0.count == 5 }
        let defaults = Set(refs.map { $0[3] }.filter { !$0.isEmpty })
        var found: [(rank: Int, ref: [String])] = []
        for ref in refs where ref[3].isEmpty && ref[1] != "refs/heads/" + but {
            let isRemote = ref[1].hasPrefix("refs/remotes/")
            // "main" of "refs/heads/main", and of "refs/remotes/origin/main".
            let name = ref[1].split(separator: "/", maxSplits: isRemote ? 3 : 2).last.map(String.init) ?? ""
            if ref[4] == "*" {
                found.append((0, ref))
            } else if usual.contains(name) {
                found.append((isRemote ? 2 : 1, ref))
            } else if defaults.contains(ref[1]) {
                found.append((2, ref))
            }
        }
        var seen = Set<String>()
        let sorted = found.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element.ref)
        return sorted.filter { seen.insert($0[0]).inserted }.prefix(8).map { ($0[1], $0[2]) }
    }

    /// The main branch that has everything the branch `name` changed up to `tip`, or had it before others went on from
    /// there: merging `tip` into it changes nothing. Needs git 2.38; none before that.
    private static func mainBranch(withChangesOf tip: String, but name: String, in dir: URL) async -> String? {
        // Commits as "tree commit": first where the branches are now, then those since that may have brought the changes.
        func log(_ args: [String]) async -> [Substring] {
            ((try? await runString(["--literal-pathspecs", "log", "--format=%T %H"] + args, in: dir)) ?? "").split(separator: "\n")
        }
        let mains = await mainBranches(but: name, in: dir)
        var places: [(commit: Substring, branch: String)] = []
        for main in mains { places += await log(["--max-count=1", main.name, "--"]).map { ($0, main.shortName) } }
        for main in mains {
            guard let base = (try? await runString(["merge-base", main.name, tip], in: dir))?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let changed = try? await runString(["diff", "--name-only", "--no-renames", "-z", base, tip], in: dir) else { continue }
            // As many of the files as fit on a command line.
            var room = 8000
            let paths = changed.split(separator: "\0").prefix {
                room -= $0.utf8.count + 3
                return room > 0
            }
            // What it changed it took back: that is nowhere else.
            if paths.isEmpty { return nil }
            places += await log(["--max-count=40", "\(base)..\(main.name)", "--"] + paths.map(String.init)).map { ($0, main.shortName) }
        }
        var seen = Set<Substring>()
        for place in places.filter({ seen.insert($0.commit).inserted }).prefix(60) {
            let parts = place.commit.split(separator: " ")
            guard parts.count == 2 else { return nil }
            do {
                let merged = try await runString(["merge-tree", "--write-tree", "--no-messages", String(parts[1]), tip], in: dir)
                if merged.trimmingCharacters(in: .whitespacesAndNewlines) == parts[0] { return place.branch }
            } catch {
                // A merge with conflicts ends with 1. Anything else: this git cannot tell.
                guard (error as? Failure)?.status == 1 else { return nil }
            }
        }
        return nil
    }

    static func renameBranch(_ name: String, to newName: String, in dir: URL) async throws {
        _ = try await run(["branch", "-m", name, newName], in: dir)
    }

    /// Recreates a deleted local branch where it was, following what it followed.
    static func restoreBranch(_ name: String, at hash: String, upstream: String?, in dir: URL) async throws {
        _ = try await run(["branch", name, hash], in: dir)
        if let upstream {
            _ = try? await run(["branch", "--quiet", "--set-upstream-to=\(upstream)", name], in: dir)
        }
    }

    /// "origin/feature/x" → ("origin", "feature/x"), with the remote names the repository has (one may contain "/").
    static func splitRemoteBranch(_ shortName: String, remotes: [String]) -> (remote: String, branch: String)? {
        let remote = remotes.filter { shortName.hasPrefix($0 + "/") }.max { $0.count < $1.count }
        guard let remote else { return nil }
        let branch = String(shortName.dropFirst(remote.count + 1))
        return branch.isEmpty ? nil : (remote, branch)
    }

    static func deleteRemoteBranch(_ branch: String, remote: String, in dir: URL) async throws {
        _ = try await run(["push", "--quiet", remote, "--delete", "refs/heads/" + branch], in: dir)
    }

    /// Pushes a deleted remote branch back where it was.
    static func restoreRemoteBranch(_ branch: String, remote: String, at hash: String, in dir: URL) async throws {
        _ = try await run(["push", "--quiet", remote, "\(hash):refs/heads/\(branch)"], in: dir)
    }

    // MARK: Force push

    /// Branches DiffCode never force-pushes, as the IDE protects them by default.
    static let protectedBranches: Set<String> = ["main", "master"]

    /// The commits the upstream has and the branch does not: what a force push would take off the remote.
    static func incomingCommits(in dir: URL, limit: Int = 50) async -> [Commit] {
        await commits("HEAD..@{upstream}", in: dir, limit: limit)
    }

    /// The remote and the branch on it that `branch` follows.
    static func upstreamTarget(of branch: String, in dir: URL) async -> (remote: String, branch: String)? {
        func config(_ key: String) async -> String {
            ((try? await runString(["config", "--get", key], in: dir)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let remote = await config("branch.\(branch).remote")
        let merge = await config("branch.\(branch).merge")
        guard !remote.isEmpty, remote != ".", merge.hasPrefix("refs/heads/") else { return nil }
        return (remote, String(merge.dropFirst("refs/heads/".count)))
    }

    /// Pushes `branch` over its upstream, only if the remote branch is still at `expected`, the commit the user was
    /// shown (`--force-with-lease`): commits someone pushed meanwhile are never lost.
    static func forcePush(branch: String, expected: String, in dir: URL) async throws {
        guard let target = await upstreamTarget(of: branch, in: dir) else {
            throw WorkingTree.Failure(message: L("\(branch) follows no remote branch.", "\(branch) 没有跟踪的远程分支。"))
        }
        guard !protectedBranches.contains(target.branch), !protectedBranches.contains(branch) else {
            throw WorkingTree.Failure(message: L("DiffCode never force-pushes \(target.branch).", "DiffCode 不会强制推送 \(target.branch)。"))
        }
        _ = try await run(["push", "--quiet", "--force-with-lease=refs/heads/\(target.branch):\(expected)",
                           target.remote, "refs/heads/\(branch):refs/heads/\(target.branch)"], in: dir)
    }
}
