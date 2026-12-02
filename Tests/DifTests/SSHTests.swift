import XCTest
@testable import DifKit

final class SSHTests: XCTestCase {
    func testConnectionValidation() throws {
        XCTAssertThrowsError(try SSHRepository(host: "-oProxyCommand=bad", path: "/repo"))
        XCTAssertThrowsError(try SSHRepository(host: "host; whoami", path: "/repo"))
        XCTAssertThrowsError(try SSHRepository(host: "host", path: "~/repo"))
        XCTAssertThrowsError(try SSHRepository(host: "host", path: "/repo\0bad"))
        let repo = try SSHRepository(host: "me@dev-host", path: "/home/me/repo")
        XCTAssertTrue(repo.arguments.contains("BatchMode=yes"))
        XCTAssertTrue(repo.arguments.contains("StrictHostKeyChecking=yes"))
        XCTAssertEqual(Array(repo.arguments.suffix(2)), ["--", "me@dev-host"])
    }

    func testShellQuotingPreservesLiteralNames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ssh test ' \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try SSHRepository(host: "test", path: root.path)
        let value = "a'b $(printf injected); `whoami`\nfile"
        let data = try await SSHProcess.run(arguments: ["-c", repo.command(["printf", "%s", value])], executable: "/bin/sh")
        XCTAssertEqual(String(decoding: data, as: UTF8.self), value)
    }

    func testProcessFailureAndTimeout() async throws {
        do {
            _ = try await SSHProcess.run(arguments: ["-c", "printf 'connection failed' >&2; exit 7"], executable: "/bin/sh")
            XCTFail("Expected failure")
        } catch { XCTAssertEqual(error.localizedDescription, "connection failed") }
        let start = Date()
        do {
            _ = try await SSHProcess.run(arguments: ["10"], executable: "/bin/sleep", timeout: 0.1)
            XCTFail("Expected timeout")
        } catch { XCTAssertLessThan(Date().timeIntervalSince(start), 3) }
    }

    func testOutputLimit() async throws {
        do {
            _ = try await SSHProcess.run(arguments: ["-c", "head -c 13000000 /dev/zero"], executable: "/bin/sh")
            XCTFail("Expected bounded output failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("12 MB")) }
    }

    func testCancellation() async throws {
        let task = Task { try await SSHProcess.run(arguments: ["10"], executable: "/bin/sleep") }
        try await Task.sleep(for: .milliseconds(100))
        let start = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertLessThan(Date().timeIntervalSince(start), 3) }
    }

    func testSnapshotUsesSuppliedBytesAndPreservesEditingMetadata() async {
        let request = DiffRequest(root: URL(fileURLWithPath: "/nonexistent"), path: "test.swift", kind: .modified, source: .worktree(base: "HEAD"))
        let document = await DiffLoader.load(request, snapshot: .init(old: Data("let x = 1\n".utf8), new: Data("let x = 2\n".utf8)))
        XCTAssertEqual(document.left.lines.first, "let x = 1")
        XCTAssertEqual(document.right.lines.first, "let x = 2")
        XCTAssertEqual(document.hunks.count, 1)
        XCTAssertNotNil(document.editing)
    }

    func testAddedAndDeletedSnapshots() async {
        let request = DiffRequest(root: URL(fileURLWithPath: "/nonexistent"), path: "new.txt", kind: .untracked, source: .worktree(base: Git.emptyTree))
        let added = await DiffLoader.load(request, snapshot: .init(old: nil, new: Data("new\n".utf8)))
        XCTAssertEqual(added.hunks.first?.rightCount, 1)
        let deleted = await DiffLoader.load(request, snapshot: .init(old: Data("old\n".utf8), new: nil))
        XCTAssertEqual(deleted.hunks.first?.leftCount, 1)
        XCTAssertNotNil(added.editing)
        XCTAssertNil(deleted.editing)
    }
}

final class SSHIntegrationTests: XCTestCase {
    /// Run against a loopback sshd with an isolated config, never the user's repositories or keys.
    func testRealSSHRepository() async throws {
        guard let config = ProcessInfo.processInfo.environment["DIFFCODE_SSH_TEST_CONFIG"] else {
            throw XCTSkip("Set DIFFCODE_SSH_TEST_CONFIG to an isolated config with a diffcode-test host")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SSH fixture ' \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) async throws {
            _ = try await Git.run(["-c", "user.name=SSH Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false"] + args, in: root)
        }
        func write(_ path: String, _ text: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(path))
        }
        try await git(["init", "-q", "-b", "main"])
        try write("changed ' 中文.txt", "before\n")
        try write("deleted.txt", "deleted\n")
        try write("old.txt", "renamed\n")
        try await git(["add", "-A"])
        try await git(["commit", "-q", "-m", "Fixture"])
        try write("changed ' 中文.txt", "after\n")
        try FileManager.default.removeItem(at: root.appendingPathComponent("deleted.txt"))
        try await git(["mv", "old.txt", "new.txt"])
        try write("$(touch INJECTED).txt", "untracked\n")
        let index = try Data(contentsOf: root.appendingPathComponent(".git/index"))
        let repo = try SSHRepository(host: "diffcode-test", path: root.path, configuration: URL(fileURLWithPath: config))
        let status = try await repo.status()
        XCTAssertEqual(status.branch, "main")
        XCTAssertEqual(status.changes.count, 4)
        let base = try XCTUnwrap(status.headOID)
        for change in status.changes {
            let snapshot = try await repo.snapshot(change, base: base)
            switch change.kind {
            case .modified:
                XCTAssertEqual(snapshot.old, Data("before\n".utf8))
                XCTAssertEqual(snapshot.new, Data("after\n".utf8))
            case .deleted: XCTAssertNil(snapshot.new)
            case .renamed: XCTAssertEqual(snapshot.old, snapshot.new)
            case .untracked: XCTAssertNil(snapshot.old)
            default: XCTFail("Unexpected change")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("INJECTED").path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(".git/index")), index, "Reading must not rewrite the index")
        let changed = try XCTUnwrap(status.changes.first { $0.kind == .modified })
        try FileManager.default.removeItem(at: root.appendingPathComponent(changed.path))
        do { _ = try await repo.snapshot(changed, base: base); XCTFail("Missing file must fail, not look deleted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("File disappeared")) }
    }
}

final class LocationTests: XCTestCase {
    func testArchiveRoundTripAndHostIsolation() throws {
        let local = URL(fileURLWithPath: "/workspace/repo")
        let a = try SSHRepository(host: "me@alpha", path: "/workspace/repo", port: 2222).url
        let b = try SSHRepository(host: "me@beta", path: "/workspace/repo", port: 2222).url
        let urls = [local, a, b]
        XCTAssertEqual(try ProjectArchive.read(ProjectArchive.write(urls)), urls)
        XCTAssertEqual(Set(urls.map(\.repositoryKey)).count, 3)
        XCTAssertEqual(ProjectTree.parents(urls.map(\.repositoryKey)), [nil, nil, nil])
        let child = a.repositoryURL(path: "/worktrees/feature")
        XCTAssertEqual(try SSHRepository(url: child).host, "me@alpha")
        XCTAssertEqual(try SSHRepository(url: child).port, 2222)
        XCTAssertFalse(child.isFileURL)
    }

    func testUnknownArchiveVersionIsRejected() throws {
        let archive = ProjectArchive(version: 99, locations: [])
        XCTAssertThrowsError(try ProjectArchive.read(JSONEncoder().encode(archive)))
    }

    func testRemoteWorktreeParsingKeepsSpacesAndNewlines() {
        let list = Git.parseWorktreesNUL("worktree /repo with space\0HEAD abc\0branch refs/heads/main\0\0worktree /trees/line\nbreak\0HEAD def\0branch refs/heads/feature\0\0worktree /gone\0prunable missing\0\0")
        XCTAssertEqual(list.count, 3)
        XCTAssertEqual(list[1].path, "/trees/line\nbreak")
        XCTAssertTrue(list[2].isPrunable)
    }

    func testRemoteWritesCannotFallBackToLocalGit() async throws {
        let url = try SSHRepository(host: "unreachable.invalid", path: "/tmp/repo").url
        do { _ = try await Git.run(["status"], in: url); XCTFail("Must use SSH") }
        catch { XCTAssertTrue(error.localizedDescription.contains("ssh") || error.localizedDescription.contains("hostname")) }
    }

    func testRemotePlainFileIsEditableAndHistoryIsReadOnly() async {
        let root = URL(string: "ssh://me@server/repo")!
        let file = DiffRequest(root: root, path: "test.txt", source: .file)
        let doc = await DiffLoader.load(file, snapshot: .init(old: nil, new: Data("remote\n".utf8)))
        XCTAssertEqual(doc.right.lines.first, "remote")
        XCTAssertNotNil(doc.editing)
        let commit = DiffRequest(root: root, path: "test.txt", kind: .modified, source: .commit(hash: "abc", parent: "def"))
        let history = await DiffLoader.load(commit, snapshot: .init(old: Data("old\n".utf8), new: Data("new\n".utf8)))
        XCTAssertEqual(history.hunks.count, 1)
        XCTAssertNil(history.editing)
    }

    func testRemoteGitRoutingOnConfiguredHost() async throws {
        guard let value = ProcessInfo.processInfo.environment["DIFFCODE_REMOTE_URL"], let url = URL(string: value) else {
            throw XCTSkip("Set DIFFCODE_REMOTE_URL for read-only testing on a configured host")
        }
        let status = try await Git.status(in: url)
        XCTAssertNotNil(status.headOID)
        let list = Git.parseWorktreesNUL(try await Git.runString(["worktree", "list", "--porcelain", "-z"], in: url))
        XCTAssertFalse(list.isEmpty)
        XCTAssertEqual(list.first?.path, url.path)
        let files = await Git.listFiles(in: url)
        XCTAssertFalse(files.isEmpty)
        let commits = try await Git.log(in: url, skip: 0, limit: 3, query: "", allBranches: false)
        XCTAssertFalse(commits.isEmpty)
        let plain = await DiffLoader.load(DiffRequest(root: url, path: ".gitignore", source: .file))
        guard case .text = plain.content else { return XCTFail("Remote plain file failed") }
        XCTAssertNotNil(plain.editing)
        if let entry = list.dropFirst().first {
            let child = url.repositoryURL(path: entry.path)
            let changes = try await Git.status(in: child)
            if let change = changes.changes.first(where: { $0.kind == .modified }) {
                let doc = await DiffLoader.load(DiffRequest(root: child, path: change.path, kind: change.kind, source: .worktree(base: "HEAD")))
                guard case .text = doc.content else { return XCTFail("Remote worktree diff failed") }
                XCTAssertNotNil(doc.editing)
                XCTAssertFalse(doc.hunks.isEmpty)
            }
        }
    }
}

final class AuthenticationTests: XCTestCase {
    func testLegacyArchiveAndAuthenticatedWorktrees() throws {
        let legacy = Data(#"{"version":1,"locations":[{"ssh":{"host":"me@host","path":"/repo"}}]}"#.utf8)
        XCTAssertNil(try SSHRepository(url: ProjectArchive.read(legacy)[0]).authentication)
        for method in [SSHAuthentication.Method.password, .key] {
            let auth = SSHAuthentication(method: method, identity: method == .key ? "/keys/my key" : nil, credential: "credential-id")
            let repo = try SSHRepository(host: "me@host", path: "/repo", port: 2222, authentication: auth)
            let restored = try SSHRepository(url: ProjectArchive.read(ProjectArchive.write([repo.url]))[0])
            XCTAssertEqual(restored.authentication, auth)
            let child = try SSHRepository(url: restored.url.repositoryURL(path: "/trees/feature"))
            XCTAssertEqual(child.authentication, auth)
            XCTAssertEqual(child.port, 2222)
            XCTAssertFalse(child.arguments.contains("credential-id"))
            XCTAssertEqual(repo.url.repositoryKey, "ssh://me@host:2222/repo")
            XCTAssertTrue(child.arguments.contains("StrictHostKeyChecking=yes"))
        }
    }

    func testKeyArgumentsAndInvalidAuthentication() throws {
        let repo = try SSHRepository(host: "host", path: "/repo", authentication: .init(method: .key, identity: "/keys/a b", credential: nil))
        XCTAssertTrue(repo.arguments.contains("BatchMode=yes"))
        XCTAssertTrue(repo.arguments.contains("/keys/a b"))
        XCTAssertTrue(repo.arguments.contains("IdentitiesOnly=yes"))
        XCTAssertThrowsError(try SSHRepository(host: "host", path: "/repo", authentication: .init(method: .password)))
        XCTAssertThrowsError(try SSHRepository(host: "host", path: "/repo", authentication: .init(method: .key, identity: "relative")))
    }

    func testAskpassLifecycle() async throws {
        // Opt in because Keychain access can require an interactive system prompt.
        guard ProcessInfo.processInfo.environment["DIFFCODE_KEYCHAIN_TEST"] == "1" else { throw XCTSkip("Set DIFFCODE_KEYCHAIN_TEST=1 for Keychain integration") }
        let id = UUID().uuidString
        let secret = "test ' $() secret"
        try SSHCredentials.save(secret, id: id)
        defer { SSHCredentials.remove(id) }
        var helper: SSHAskpass? = try SSHAskpass(credential: id)
        let directory = helper!.directory
        let executable = helper!.environment["SSH_ASKPASS"]!
        let output = try await SSHProcess.run(arguments: [], executable: executable)
        XCTAssertEqual(output, Data(secret.utf8))
        let processOutput = try await SSHProcess.run(arguments: ["-c", "exec \"$SSH_ASKPASS\""], executable: "/bin/sh", credential: id)
        XCTAssertEqual(processOutput, Data(secret.utf8))
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o700)
        helper = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}
