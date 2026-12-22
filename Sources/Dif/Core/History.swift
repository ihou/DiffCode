import Foundation

// MARK: - Blame

/// Who last changed each line of a file, from `git blame --porcelain`.
struct Blame: Equatable {
    struct Entry: Equatable {
        var hash: String
        var author: String
        var email: String
        var date: Date
        var summary: String
        /// The file's path in this commit (renamed since, it is not the path blamed).
        var path = ""
        /// The commit before this one that had the file, and its path there (`previous` in the porcelain): where the
        /// lines this commit changed came from. Nil for the commit that added the file.
        var previousHash: String?
        var previousPath: String?

        var shortHash: String { String(hash.prefix(7)) }
    }

    var entries: [Entry] = []
    /// The entry of each line, in order; -1 for a line that is not committed yet.
    var lines: [Int32] = []
    /// Where each line was in its commit's version of the file (0-based); -1 for a line that is not committed yet.
    var origins: [Int32] = []
}

extension Git {
    static let uncommittedHash = String(repeating: "0", count: 40)

    /// `rev` nil blames the file in the working tree, where lines not committed yet have no entry.
    static func blame(_ path: String, rev: String?, in dir: URL) async throws -> Blame {
        var args = ["blame", "--porcelain"]
        if let rev { args.append(rev) }
        args += ["--", path]
        return parseBlame(try await run(args, in: dir))
    }

    /// Parses `git blame --porcelain`. Each line comes as a header (`<hash> <orig> <final> [<count>]`), the commit's
    /// details the first time that commit appears, then the line itself after a tab.
    static func parseBlame(_ data: Data) -> Blame {
        var blame = Blame()
        var known: [String: Int32] = [:]
        var current: Int32 = -1
        var describing = false
        var finalLine = 0
        var originLine = 0

        func isHex(_ b: UInt8) -> Bool { (b >= 48 && b <= 57) || (b >= 97 && b <= 102) }
        func text(_ bytes: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int) -> String {
            String(decoding: UnsafeBufferPointer(rebasing: bytes[from..<to]), as: UTF8.self)
        }
        func hasPrefix(_ bytes: UnsafeBufferPointer<UInt8>, _ at: Int, _ end: Int, _ prefix: StaticString) -> Bool {
            let count = prefix.utf8CodeUnitCount
            guard end - at >= count else { return false }
            let p = prefix.utf8Start
            for k in 0..<count where bytes[at + k] != p[k] { return false }
            return true
        }

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let n = bytes.count
            var start = 0
            while start < n {
                var end = start
                while end < n, bytes[end] != 0x0A { end += 1 }
                defer { start = end + 1 }
                guard end > start else { continue }
                if bytes[start] == 0x09 {
                    // The line itself.
                    guard finalLine > 0 else { continue }
                    if blame.lines.count < finalLine {
                        blame.lines.append(contentsOf: repeatElement(-1, count: finalLine - blame.lines.count))
                        blame.origins.append(contentsOf: repeatElement(-1, count: finalLine - blame.origins.count))
                    }
                    blame.lines[finalLine - 1] = current
                    blame.origins[finalLine - 1] = current >= 0 && originLine > 0 ? Int32(originLine - 1) : -1
                } else if end - start >= 41, bytes[start + 40] == 0x20, (0..<40).allSatisfy({ isHex(bytes[start + $0]) }) {
                    // Header: hash, line in the original file, line in this one, [lines in the group].
                    let hash = text(bytes, start, start + 40)
                    var cursor = start + 41
                    var numbers = [0, 0]
                    for k in 0..<2 {
                        while cursor < end, bytes[cursor] >= 48, bytes[cursor] <= 57 {
                            numbers[k] = numbers[k] * 10 + Int(bytes[cursor] - 48)
                            cursor += 1
                        }
                        cursor += 1
                    }
                    originLine = numbers[0]
                    finalLine = numbers[1]
                    if hash == uncommittedHash {
                        current = -1
                        describing = false
                    } else if let index = known[hash] {
                        current = index
                        describing = false
                    } else {
                        current = Int32(blame.entries.count)
                        known[hash] = current
                        blame.entries.append(Blame.Entry(hash: hash, author: "", email: "", date: .distantPast, summary: ""))
                        describing = true
                    }
                } else if current >= 0, !blame.entries[Int(current)].path.isEmpty {
                    // A commit's details are given once; its file's name again only when it had more than one.
                    continue
                } else if current >= 0, hasPrefix(bytes, start, end, "previous ") {
                    // "previous <hash> <path>": the commit before, and the file's path there.
                    let index = Int(current)
                    if end - start >= 50, bytes[start + 49] == 0x20 {
                        blame.entries[index].previousHash = text(bytes, start + 9, start + 49)
                        blame.entries[index].previousPath = unquotePath(text(bytes, start + 50, end))
                    }
                } else if current >= 0, hasPrefix(bytes, start, end, "filename ") {
                    blame.entries[Int(current)].path = unquotePath(text(bytes, start + 9, end))
                } else if describing, current >= 0 {
                    let index = Int(current)
                    if hasPrefix(bytes, start, end, "author ") {
                        blame.entries[index].author = text(bytes, start + 7, end)
                    } else if hasPrefix(bytes, start, end, "author-mail ") {
                        var from = start + 12, to = end
                        if from < to, bytes[from] == 0x3C { from += 1 }      // <
                        if to > from, bytes[to - 1] == 0x3E { to -= 1 }      // >
                        blame.entries[index].email = text(bytes, from, to)
                    } else if hasPrefix(bytes, start, end, "author-time ") {
                        blame.entries[index].date = Date(timeIntervalSince1970: TimeInterval(text(bytes, start + 12, end)) ?? 0)
                    } else if hasPrefix(bytes, start, end, "summary ") {
                        blame.entries[index].summary = text(bytes, start + 8, end)
                    }
                }
            }
        }
        return blame
    }

    /// A path as git writes it in the porcelain: as it is, or in double quotes with C escapes when it has a quote,
    /// a backslash or a control character in it (the rest stays as it is, `core.quotePath` being off).
    static func unquotePath(_ text: String) -> String {
        let bytes = Array(text.utf8)
        guard bytes.count >= 2, bytes.first == 0x22, bytes.last == 0x22 else { return text }
        var out: [UInt8] = []
        var i = 1
        let end = bytes.count - 1
        while i < end {
            let b = bytes[i]
            guard b == 0x5C, i + 1 < end else { out.append(b); i += 1; continue }
            let next = bytes[i + 1]
            if next >= 0x30, next <= 0x37 {
                // Up to three octal digits: one byte.
                var value = 0, k = i + 1
                while k < end, k < i + 4, bytes[k] >= 0x30, bytes[k] <= 0x37 { value = value * 8 + Int(bytes[k] - 0x30); k += 1 }
                out.append(UInt8(truncatingIfNeeded: value))
                i = k
                continue
            }
            let escapes: [UInt8: UInt8] = [0x6E: 0x0A, 0x74: 0x09, 0x72: 0x0D, 0x61: 0x07, 0x62: 0x08, 0x66: 0x0C, 0x76: 0x0B]
            out.append(escapes[next] ?? next)
            i += 2
        }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - File and line history

extension Git {
    /// `--grep` arguments for a Log search, matched case-insensitively and literally.
    static func grepArguments(_ query: String) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? [] : ["-i", "--fixed-strings", "--grep=\(q)"]
    }

    /// Commits that changed `path`, newest first, following it through renames, with the path the file had in each.
    /// - Parameter scope: where the history starts: nothing for HEAD, `--all`, or a revision.
    static func fileHistory(_ path: String, in dir: URL, skip: Int, limit: Int, query: String = "",
                            scope: [String] = []) async throws -> (commits: [Commit], paths: [String: String]) {
        let search = grepArguments(query)
        var args = ["--literal-pathspecs", "log", "--format=%x1e" + logFields, "--decorate=full", "--follow", "--name-only", "-z"]
        if search.isEmpty { args += ["--skip=\(skip)", "--max-count=\(limit)"] }
        let history = parseFileHistory(try await run(args + scope + ["--", path], in: dir, okStatuses: [0, 128]))
        guard !search.isEmpty else { return history }
        // `--follow` loses the file at a rename when `--grep` hides the commit that renamed it. So the whole history
        // is read, and git says which of its commits match, looking under every name the file had.
        let names = Set(history.paths.values).union([path]).sorted()
        let argsForSearch = ["--literal-pathspecs", "log", "--format=%H"] + search + scope + ["--"] + names
        let out = try await runString(argsForSearch, in: dir, okStatuses: [0, 128])
        let matching = Set(out.split(separator: "\n").map(String.init))
        let commits = history.commits.filter { matching.contains($0.hash) }
        return (Array(commits.dropFirst(skip).prefix(limit)), history.paths)
    }

    /// Commits that changed anything under the folder `path`, newest first. Git follows renames for one file only, so
    /// this is what changed under the folder's present name.
    /// - Parameter scope: where the history starts: nothing for HEAD, `--all`, or a revision.
    static func folderHistory(_ path: String, in dir: URL, skip: Int, limit: Int, query: String = "",
                              scope: [String] = []) async throws -> [Commit] {
        let args =
            ["--literal-pathspecs", "log", "--format=\(logFormat)", "--decorate=full"]
            + ["--skip=\(skip)", "--max-count=\(limit)"] + grepArguments(query) + scope + ["--", path]
        return parseLog(try await run(args, in: dir, okStatuses: [0, 128]))
    }

    /// Parses `git log --format=%x1e<fields> --name-only -z`: `\x1e<fields>\0\n<path>\0` per commit.
    static func parseFileHistory(_ data: Data) -> (commits: [Commit], paths: [String: String]) {
        var commits: [Commit] = []
        var paths: [String: String] = [:]
        for record in data.split(separator: 0x1e, omittingEmptySubsequences: true) {
            let nul = record.firstIndex(of: 0) ?? record.endIndex
            guard let commit = parseCommit(record[record.startIndex..<nul]) else { continue }
            commits.append(commit)
            guard nul < record.endIndex else { continue }
            var from = record.index(after: nul)
            while from < record.endIndex, record[from] == 0x0A { from = record.index(after: from) }
            let to = record[from...].firstIndex(of: 0) ?? record.endIndex
            if to > from { paths[commit.hash] = String(decoding: record[from..<to], as: UTF8.self) }
        }
        return (commits, paths)
    }

    /// Commits that changed some lines of a file (`git log -L`), newest first.
    /// - Parameters:
    ///   - lines: 1-based, in the file as `rev` has it; `path` is its path there.
    static func lineHistory(_ path: String, lines: ClosedRange<Int>, rev: String, in dir: URL, skip: Int, limit: Int,
                            query: String = "", author: LogAuthor? = nil) async throws -> [Commit] {
        var args = ["log", "--format=\(logFormat)", "--decorate=full", "--skip=\(skip)", "--max-count=\(limit)", "-s",
                    "-L\(lines.lowerBound),\(lines.upperBound):\(path)"]
        args += grepArguments(query)
        args += author?.logArguments ?? []
        // A hash or HEAD, never something that reads as an option.
        args.append(rev)
        return parseLog(try await run(args, in: dir, okStatuses: [0, 128]))
    }

    /// The history of some lines of a file in the working tree, counted in HEAD (`git log -L` needs lines of a
    /// commit). Nil when HEAD does not have the file or none of the lines.
    /// - Parameters:
    ///   - path: in the working tree; `headPath` is its path in HEAD, if it was renamed since.
    ///   - lines: 0-based, as the file is on disk.
    static func headLines(of path: String, headPath: String, lines: ClosedRange<Int>, in dir: URL) async -> ClosedRange<Int>? {
        async let head = blob(rev: "HEAD", path: headPath, in: dir)
        guard let new = await HostFiles.read(dir.appendingPathComponent(path)), let old = await head,
              let hunks = await DiffLoader.computeHunks(old: old, new: new, ignoreWhitespace: false) else { return nil }
        return Hunk.oldLines(forNew: lines, in: hunks, oldCount: lineCount(of: old))
    }

    /// One commit, by any name git understands.
    static func commit(_ rev: String, in dir: URL) async -> Commit? {
        guard !rev.hasPrefix("-"),
              let data = try? await run(["log", "-1", "--format=\(logFormat)", "--decorate=full", rev, "--"], in: dir) else { return nil }
        return parseLog(data).first
    }
}

// MARK: - Comparing with another commit

extension Git {
    /// The commit a revision names, or nil when it names none.
    static func resolveCommit(_ rev: String, in dir: URL) async -> String? {
        let name = rev.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.hasPrefix("-"),
              let out = try? await runString(["rev-parse", "--verify", "--quiet", name + "^{commit}"], in: dir) else { return nil }
        let hash = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return hash.count == 40 ? hash : nil
    }

    /// Where two lines of history forked: the newest commit both contain.
    static func mergeBase(_ a: String, _ b: String, in dir: URL) async -> String? {
        guard !a.hasPrefix("-"), !b.hasPrefix("-"),
              let out = try? await runString(["merge-base", a, b], in: dir) else { return nil }
        let hash = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return hash.count == 40 ? hash : nil
    }

    /// Everything that differs between commit `base` and the working tree: tracked files as `git diff <base>` sees
    /// them (staged or not), and untracked files, which `base` cannot have. With `head`, what differs between the
    /// two commits instead.
    static func compareFiles(base: String, head: String? = nil, in dir: URL) async throws -> [FileChange] {
        let range = [base] + (head.map { [$0] } ?? [])
        async let namesData = run(["diff", "--name-status", "-z", "-M"] + range + ["--"], in: dir)
        async let statData = run(["diff", "--numstat", "-z", "-M"] + range + ["--"], in: dir)
        async let othersData = head == nil ? run(["ls-files", "-z", "--others", "--exclude-standard"], in: dir) : Data()
        var changes = parseNameStatus(try await namesData)
        let stats = parseNumstat((try? await statData) ?? Data())
        for index in changes.indices {
            if let s = stats[changes[index].path] {
                changes[index].additions = s.0
                changes[index].deletions = s.1
            }
        }
        let tracked = Set(changes.map(\.path))
        let others = ((try? await othersData) ?? Data()).split(separator: 0, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }.filter { !tracked.contains($0) }
        // On another computer (#13), one command counts every untracked file's lines.
        let survey = dir.isSSH ? await HostFiles.survey(dir, paths: others) : [:]
        let counts = countsLines(ofUntracked: others.count)
        for path in others {
            var change = FileChange(path: path, oldPath: nil, kind: .untracked)
            if let lines = dir.isSSH ? survey[path]?.lines : (counts ? lineCount(dir.appendingPathComponent(path)) : nil) {
                change.additions = lines
                change.deletions = 0
            }
            changes.append(change)
        }
        changes.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return changes
    }

    /// One file of several commits picked together in the Log (#72), and the two revisions its diff is between.
    struct CombinedFile: Equatable {
        var change: FileChange
        /// After the newest of the picked commits that changed it.
        var after: String
        /// Before the oldest of them that changed it: that commit's first parent (nil for the first commit of all).
        var before: String?
    }

    /// What several commits picked in the Log changed together (#72); `picked` newest first, as the Log lists them.
    ///
    /// Commits that follow one another, each the first parent of the one above it, are one stretch of history: their
    /// changes are what differs across it, as `git diff <oldest>^ <newest>` has them. Commits picked here and there are
    /// put together file by file, as the JetBrains IDEs put them: only the files they changed, each from before the
    /// first of them that changed it to after the last.
    static func combinedFiles(_ picked: [Commit], in dir: URL) async throws -> [CombinedFile] {
        guard let newest = picked.first, let oldest = picked.last else { return [] }
        if zip(picked, picked.dropFirst()).allSatisfy({ $0.parents.first == $1.hash }) {
            let before = oldest.parents.first
            return try await compareFiles(base: before ?? emptyTree, head: newest.hash, in: dir)
                .map { CombinedFile(change: $0, after: newest.hash, before: before) }
        }
        // Each file they changed, oldest commit first, followed through its renames: the name it had before the first
        // of them and the one after the last, and the two revisions.
        struct Span { var first: String; var last: String; var before: String?; var after: String }
        var spans: [Span] = []
        for commit in picked.reversed() {
            for change in try await commitFiles(commit, in: dir) {
                let was = change.oldPath ?? change.path
                if let index = spans.firstIndex(where: { $0.last == was }) {
                    spans[index].last = change.path
                    spans[index].after = commit.hash
                } else {
                    spans.append(Span(first: was, last: change.path, before: commit.parents.first, after: commit.hash))
                }
            }
        }
        // Then what git sees between the two revisions of each, one command for the files that share them. A file
        // changed and changed back is not listed, as git sees no difference.
        var pairs: [(before: String?, after: String, names: [[String]])] = []
        for span in spans {
            let names = span.first == span.last ? [span.first] : [span.first, span.last]
            if let index = pairs.firstIndex(where: { $0.before == span.before && $0.after == span.after }) {
                pairs[index].names.append(names)
            } else {
                pairs.append((span.before, span.after, [names]))
            }
        }
        var files: [CombinedFile] = []
        var seen = Set<String>()
        for pair in pairs {
            for change in try await changes(between: pair.before ?? emptyTree, and: pair.after, of: pair.names, in: dir)
            where seen.insert(change.path).inserted {
                files.append(CombinedFile(change: change, after: pair.after, before: pair.before))
            }
        }
        return files.sorted { $0.change.path.localizedStandardCompare($1.change.path) == .orderedAscending }
    }

    /// What differs between `base` and `head` in the files named (each by its names on the two sides) and no others.
    private static func changes(between base: String, and head: String, of files: [[String]], in dir: URL) async throws -> [FileChange] {
        var found: [FileChange] = []
        // A few hundred names to a command, so that a command line stays short; a renamed file's two names go in the
        // same one, for git to see the rename.
        for start in stride(from: 0, to: files.count, by: 200) {
            let tail = [base, head, "--"] + files[start..<min(start + 200, files.count)].flatMap { $0 }
            async let namesData = run(["--literal-pathspecs", "diff", "--name-status", "-z", "-M"] + tail, in: dir)
            async let statData = run(["--literal-pathspecs", "diff", "--numstat", "-z", "-M"] + tail, in: dir)
            var changes = parseNameStatus(try await namesData)
            let stats = parseNumstat((try? await statData) ?? Data())
            for index in changes.indices {
                if let s = stats[changes[index].path] {
                    changes[index].additions = s.0
                    changes[index].deletions = s.1
                }
            }
            found += changes
        }
        return found
    }
}

extension Hunk {
    /// The lines of the old text that `lines` of the new text stand for (0-based): unchanged lines one for one,
    /// changed lines the lines they replaced. Nil when all of them are new.
    /// - Parameter hunks: in order, as `git diff -U0` gives them.
    static func oldLines(forNew lines: ClosedRange<Int>, in hunks: [Hunk], oldCount: Int) -> ClosedRange<Int>? {
        var low = Int.max, high = Int.min
        // The first new line after the hunks so far, and how far its old line is from it.
        var cursor = 0, delta = 0
        func unchanged(upTo end: Int) {
            let from = max(lines.lowerBound, cursor), to = min(lines.upperBound, end)
            if from <= to {
                low = min(low, from + delta)
                high = max(high, to + delta)
            }
        }
        for h in hunks {
            unchanged(upTo: h.rightStart - 1)
            if h.rightCount > 0, h.leftCount > 0, h.rightStart <= lines.upperBound, h.rightStart + h.rightCount > lines.lowerBound {
                low = min(low, h.leftStart)
                high = max(high, h.leftStart + h.leftCount - 1)
            }
            cursor = h.rightStart + h.rightCount
            delta = h.leftStart + h.leftCount - cursor
        }
        unchanged(upTo: lines.upperBound)
        low = max(low, 0)
        high = min(high, oldCount - 1)
        return low <= high ? low...high : nil
    }

    /// The line of the old text where `line` of the new text was (0-based): an unchanged line where it stood, a line
    /// of a change where the change starts in the old text (where new lines went in, for lines only added).
    /// - Parameter hunks: in order, as `git diff -U0` gives them.
    static func oldLine(forNew line: Int, in hunks: [Hunk], oldCount: Int) -> Int {
        var delta = 0
        for h in hunks {
            if line < h.rightStart { break }
            if line < h.rightStart + h.rightCount {
                return max(0, min(h.leftStart, oldCount - 1))
            }
            delta = h.leftStart + h.leftCount - (h.rightStart + h.rightCount)
        }
        return max(0, min(line + delta, oldCount - 1))
    }
}
