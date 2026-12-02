import Foundation

/// File operations run where the URL lives; remote paths never reach local FileManager.
enum Files {
    static func shell(_ url: URL, _ script: String, input: Data? = nil) async throws -> Data {
        let repository = try SSHRepository(url: url.repositoryURL(path: "/"))
        return try await repository.execute(script, input: input)
    }
    static func read(_ url: URL) async throws -> Data {
        if url.isFileURL {
            let type = try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            guard type == .typeRegular else {
                throw SSHFailure(message: L("Only regular files can be read for editing", "只能读取普通文件进行编辑"))
            }
            return try Data(contentsOf: url)
        }
        let q = SSHRepository.quote(url.path)
        return try await shell(url, "test -f \(q) && test ! -L \(q) && head -c \(DiffLoader.maxTextBytes + 1) \(q)")
    }
    static func exists(_ url: URL) async throws -> Bool {
        if url.isFileURL { return FileManager.default.fileExists(atPath: url.path) }
        let q = SSHRepository.quote(url.path)
        let data = try await shell(url, "if [ -e \(q) ] || [ -L \(q) ]; then printf yes; fi")
        return data == Data("yes".utf8)
    }
    static func directory(in root: URL) async throws -> URL {
        if root.isFileURL { return try WorkingTree.makeBackupDirectory() }
        let data = try await shell(root, "umask 077; mktemp -d /tmp/diffcode.XXXXXXXX")
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard path.hasPrefix("/tmp/diffcode.") else { throw SSHFailure(message: L("Cannot create remote temporary directory", "无法创建远程临时目录")) }
        return root.repositoryURL(path: path)
    }
    static func discard(_ url: URL) {
        if url.isFileURL { try? FileManager.default.removeItem(at: url) }
        else { Task { try? await remove(url) } }
    }
    static func mkdir(_ url: URL) async throws {
        if url.isFileURL { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return }
        _ = try await shell(url, "mkdir -p " + SSHRepository.quote(url.path))
    }
    static func copy(_ from: URL, to: URL) async throws {
        if from.isFileURL && to.isFileURL { try FileManager.default.copyItem(at: from, to: to); return }
        guard from.host == to.host, from.port == to.port, from.user == to.user else { throw SSHFailure(message: L("File copy must stay on the same host", "只能在同一主机内复制文件")) }
        _ = try await shell(from, "cp -pP " + SSHRepository.quote(from.path) + " " + SSHRepository.quote(to.path))
    }
    static func move(_ from: URL, to: URL) async throws {
        if from.isFileURL && to.isFileURL { try FileManager.default.moveItem(at: from, to: to); return }
        _ = try await shell(from, "mv " + SSHRepository.quote(from.path) + " " + SSHRepository.quote(to.path))
    }
    static func remove(_ url: URL) async throws {
        if url.isFileURL { try FileManager.default.removeItem(at: url); return }
        guard url.path != "/", !url.path.isEmpty else { throw SSHFailure(message: L("Invalid removal path", "删除路径无效")) }
        _ = try await shell(url, "rm -rf " + SSHRepository.quote(url.path))
    }
    static func write(_ data: Data, to url: URL) async throws {
        if url.isFileURL { try data.write(to: url); return }
        _ = try await shell(url, "umask 077; cat > " + SSHRepository.quote(url.path), input: data)
    }
    /// Upload first, compare again on the server, then rename beside the original.
    /// Other applications are not locked; a concurrent external writer can still race the final rename.
    static func replace(_ url: URL, expected: Data, data: Data) async throws {
        if url.isFileURL {
            guard try readLocal(url) == expected else { throw SSHFailure(message: L("File changed before saving", "文件在保存前已被修改")) }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.truncate(atOffset: UInt64(data.count))
            try handle.synchronize()
            return
        }
        let directory = try await directory(in: url)
        defer { discard(directory) }
        let old = directory.appendingPathComponent("old"), new = directory.appendingPathComponent("new")
        try await write(expected, to: old)
        try await write(data, to: new)
        let q = SSHRepository.quote(url.path)
        let script = """
        set -e
        test -f \(q) && test ! -L \(q) && test -w \(q)
        tmp=$(mktemp \(SSHRepository.quote(url.path + ".diffcode.XXXXXXXX")))
        trap 'rm -f "$tmp"' EXIT HUP INT TERM
        cp -p \(q) "$tmp"
        cat \(SSHRepository.quote(new.path)) > "$tmp"
        if ! cmp -s \(q) \(SSHRepository.quote(old.path)); then echo 'File changed before saving; refresh before retrying' >&2; exit 1; fi
        mv -f "$tmp" \(q)
        """
        _ = try await shell(url, script)
    }
    private static func readLocal(_ url: URL) throws -> Data { try Data(contentsOf: url) }
    static func stamp(_ url: URL) async throws -> WorkingTree.Stamp? {
        if url.isFileURL { return WorkingTree.stamp(url) }
        let q = SSHRepository.quote(url.path)
        let script = """
        if [ -L \(q) ]; then printf 'link '; readlink \(q)
        elif [ -f \(q) ]; then cksum < \(q); (stat -f '%z %m %p' \(q) 2>/dev/null || stat -c '%s %Y %a' \(q))
        elif [ -e \(q) ]; then echo 'Not a regular file' >&2; exit 1
        fi
        """
        let data = try await shell(url, script)
        guard !data.isEmpty else { return nil }
        return WorkingTree.Stamp(size: 0, modified: .distantPast, fingerprint: data)
    }
}
