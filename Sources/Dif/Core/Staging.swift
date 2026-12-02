import Foundation

enum CommitMode: String, CaseIterable {
    case selection, staging
    var title: String { self == .selection ? L("Selected changes", "选择提交") : L("Staging area", "暂存区模式") }
}

extension Git {
    static func stage(_ changes: [FileChange], in root: URL) async throws {
        let paths = changes.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) }
        try await WorkingTree.git(["add", "-A"], paths: Array(Set(paths)).sorted(), in: root)
    }

    static func unstage(_ changes: [FileChange], in root: URL) async throws {
        let paths = Array(Set(changes.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) })).sorted()
        let head = try await run(["rev-parse", "--verify", "--quiet", "HEAD"], in: root, okStatuses: [0, 1])
        if head.isEmpty {
            try await WorkingTree.git(["rm", "--cached", "-f", "--ignore-unmatch"], paths: paths, in: root)
        } else {
            try await WorkingTree.git(["reset", "--quiet", "HEAD"], paths: paths, in: root)
        }
    }
}

extension WorkingTree {
    /// Commit the real index exactly as it stands; never stage working files implicitly.
    static func commitIndex(message: String, amend: Bool, in root: URL) async throws -> CommitResult {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure(message: L("Write a commit message first", "先写提交说明")) }
        let status = try await Git.status(in: root)
        guard status.conflictCount == 0 else { throw Failure(message: L("Resolve the conflicts first", "请先解决冲突")) }
        guard !status.stagedChanges.isEmpty || amend else { throw Failure(message: L("Stage changes first", "请先暂存修改")) }
        let amended = amend ? try await Git.head(in: root) : nil
        _ = try await Git.run(["commit", "--quiet", "--message", text] + (amend ? ["--amend"] : []), in: root)
        let hash = try await Git.head(in: root)
        let parents = try await Git.runString(["rev-list", "--parents", "-n", "1", hash], in: root)
        return CommitResult(hash: hash, isRoot: parents.split(whereSeparator: \.isWhitespace).count == 1,
                            fileCount: status.stagedChanges.count, message: text, amended: amended)
    }
}
