import Foundation

/// A repository on a POSIX host. Authentication and host verification belong to system OpenSSH.
struct SSHRepository: Equatable, Sendable {
    let host: String
    let path: String
    let configuration: URL?
    let port: Int?
    let authentication: SSHAuthentication?

    init(host: String, path: String, configuration: URL? = nil, port: Int? = nil, authentication: SSHAuthentication? = nil) throws {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-@:")
        let parts = host.split(separator: "@", omittingEmptySubsequences: false)
        guard !host.isEmpty, !host.hasPrefix("-"), !host.contains(":"), parts.count <= 2,
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") }), host.unicodeScalars.allSatisfy(allowed.contains) else {
            throw SSHFailure(message: L("Enter an SSH host alias or user@hostname.", "请输入 SSH 主机别名或 user@hostname。"))
        }
        guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("\n"), !path.contains("\r") else {
            throw SSHFailure(message: L("Enter an absolute repository path, such as /home/me/project.", "请输入仓库绝对路径，例如 /home/me/project。"))
        }
        guard port == nil || (1...65535).contains(port!) else { throw SSHFailure(message: L("Invalid SSH port", "SSH 端口无效")) }
        if let authentication {
            guard authentication.method != .key || (authentication.identity?.hasPrefix("/") == true),
                  authentication.method != .password || authentication.credential != nil else {
                throw SSHFailure(message: L("Invalid SSH authentication", "SSH 认证配置无效"))
            }
        }
        self.authentication = authentication
        self.port = port
        self.host = host
        self.path = path
        self.configuration = configuration
    }

    init(url: URL) throws {
        guard url.scheme == "ssh", let hostname = url.host, url.password == nil,
              url.fragment == nil else { throw SSHFailure(message: L("Invalid SSH repository location", "SSH 仓库位置无效")) }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard items.allSatisfy({ $0.name == "auth" }), items.count <= 1 else { throw SSHFailure(message: L("Invalid SSH connection options", "SSH 连接选项无效")) }
        let authentication: SSHAuthentication?
        if let encoded = items.first?.value {
            guard let data = Data(base64Encoded: encoded) else { throw SSHFailure(message: L("Invalid SSH authentication", "SSH 认证配置无效")) }
            authentication = try JSONDecoder().decode(SSHAuthentication.self, from: data)
        } else { authentication = nil }
        try self.init(host: (url.user.map { $0 + "@" } ?? "") + hostname, path: url.path, port: url.port, authentication: authentication)
    }

    var url: URL {
        var components = URLComponents()
        components.scheme = "ssh"
        let parts = host.split(separator: "@", maxSplits: 1).map(String.init)
        components.host = parts.last!
        if parts.count == 2 { components.user = parts[0] }
        components.port = port
        components.path = path
        if let authentication, let data = try? JSONEncoder().encode(authentication) {
            components.queryItems = [URLQueryItem(name: "auth", value: data.base64EncodedString())]
        }
        return components.url!
    }

    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    var arguments: [String] {
        (configuration.map { ["-F", $0.path] } ?? []) + (port.map { ["-p", String($0)] } ?? []) + (authentication?.arguments ?? ["-o", "BatchMode=yes"]) + ["-T", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10",
         "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2", "--", host]
    }

    func command(_ words: [String]) -> String {
        "cd " + Self.quote(path) + " && " + words.map(Self.quote).joined(separator: " ")
    }

    func execute(_ script: String, input: Data? = nil, timeout: TimeInterval = 300, okStatuses: Set<Int32> = [0]) async throws -> Data {
        try await SSHProcess.run(arguments: arguments + [script], timeout: timeout, okStatuses: okStatuses,
                                 credential: authentication?.credential, input: input)
    }

    func git(_ words: [String], okStatuses: Set<Int32> = [0], environment: [String: String] = [:]) async throws -> Data {
        let env = ["GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C", "GIT_EDITOR": "true", "GIT_MERGE_AUTOEDIT": "no"]
            .merging(environment) { _, value in value }
        return try await execute(command(["env"] + env.sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value } + [
            "git", "--no-pager", "-c", "color.ui=false", "-c", "core.quotepath=false"
        ] + words), okStatuses: okStatuses)
    }

    func status() async throws -> RepoStatus {
        // Ensure the entered folder is the root: status paths are repository-relative, not cwd-relative.
        let prefix = try await git(["rev-parse", "--show-prefix"])
        guard String(decoding: prefix, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SSHFailure(message: L("Use the repository root directory, not a subfolder.", "请填写仓库根目录，而不是子目录。"))
        }
        return Git.parseStatus(try await git(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"]))
    }

    func readFile(_ path: String) async throws -> Data {
        guard !path.hasPrefix("/"), !path.split(separator: "/").contains(".."), !path.contains("\0") else {
            throw SSHFailure(message: L("Invalid repository-relative path", "仓库相对路径无效"))
        }
        let file = "./" + path
        // Do not follow links or read devices/FIFOs. Read errors must not look like file deletions.
        let q = Self.quote(file)
        let script = "cd " + Self.quote(self.path) + " && if [ -L " + q + " ]; then printf '%s' 'Symbolic links are not supported in this preview' >&2; exit 1; elif [ -f " + q + " ]; then head -c " + String(DiffLoader.maxTextBytes + 1) + " " + q + "; else printf '%s' 'File disappeared or is not a regular file; refresh the repository' >&2; exit 1; fi"
        return try await SSHProcess.run(arguments: arguments + [script], credential: authentication?.credential)
    }

    func snapshot(_ change: FileChange, base: String) async throws -> DiffLoader.Snapshot {
        guard !change.isSubmodule else {
            throw SSHFailure(message: L("Submodule contents are not supported in this preview. Open the submodule as a repository.", "预览版暂不显示子模块内容，请将子模块单独作为仓库打开。"))
        }
        let old: Data?
        if change.kind == .added || change.kind == .untracked { old = nil }
        else { old = try await git(["show", base + ":" + (change.oldPath ?? change.path)]) }
        let new: Data?
        if change.kind == .deleted { new = nil }
        else {
            new = try await readFile(change.path)
        }
        return DiffLoader.Snapshot(old: old, new: new)
    }
}

struct SSHFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Bounded output, deadline and cancellation keep an unreachable server from hanging a window.
enum SSHProcess {
    private final class Job: @unchecked Sendable {
        let lock = NSLock()
        var process: Process?
        var stopped = false
        func attach(_ process: Process) {
            lock.lock()
            self.process = process
            if stopped, process.isRunning { process.terminate() }
            lock.unlock()
        }
        func stop() {
            lock.lock()
            stopped = true
            if let process, process.isRunning { process.terminate() }
            lock.unlock()
        }
    }

    static func run(arguments: [String], executable: String = "/usr/bin/ssh", timeout: TimeInterval = 30, okStatuses: Set<Int32> = [0], credential: String? = nil, input: Data? = nil) async throws -> Data {
        let job = Job()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: executable)
                    process.arguments = arguments
                    process.environment = AppEnvironment.childEnvironment
                    process.standardInput = FileHandle.nullDevice
                    // A private input file avoids pipe deadlocks and SIGPIPE if SSH exits early.
                    let inputURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    var inputFile: FileHandle?
                    defer { try? inputFile?.close(); try? FileManager.default.removeItem(at: inputURL) }
                    if let input {
                        guard FileManager.default.createFile(atPath: inputURL.path, contents: input, attributes: [.posixPermissions: 0o600]),
                              let file = try? FileHandle(forReadingFrom: inputURL) else {
                            continuation.resume(throwing: SSHFailure(message: L("Cannot prepare SSH input", "无法准备 SSH 输入"))); return
                        }
                        inputFile = file
                        process.standardInput = file
                    }
                    let out = Pipe()
                    process.standardOutput = out
                    // A file avoids stderr pipe deadlocks; it contains only diagnostics and is removed afterwards.
                    let errorURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    guard FileManager.default.createFile(atPath: errorURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                          let errorFile = try? FileHandle(forUpdating: errorURL) else {
                        continuation.resume(throwing: SSHFailure(message: L("Cannot create SSH diagnostic file", "无法创建 SSH 诊断文件"))); return
                    }
                    defer { try? errorFile.close(); try? FileManager.default.removeItem(at: errorURL) }
                    process.standardError = errorFile
                    do {
                        let askpass = try credential.map(SSHAskpass.init)
                        defer { withExtendedLifetime(askpass) {} }
                        if let askpass { process.environment?.merge(askpass.environment) { _, new in new } }
                        try process.run()
                        job.attach(process)
                        let deadline = DispatchWorkItem { job.stop() }
                        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                        defer { deadline.cancel() }
                        var data = Data()
                        var oversized = false
                        while true {
                            let chunk = out.fileHandleForReading.readData(ofLength: 65536)
                            if chunk.isEmpty { break }
                            if data.count + chunk.count > DiffLoader.maxTextBytes {
                                oversized = true
                                job.stop()
                                break
                            }
                            data.append(chunk)
                        }
                        try? out.fileHandleForReading.close()
                        process.waitUntilExit()
                        job.lock.lock(); let stopped = job.stopped; job.lock.unlock()
                        if oversized { throw SSHFailure(message: L("Remote output exceeds the 12 MB preview limit.", "远程内容超过预览版的 12 MB 限制。")) }
                        if stopped { throw SSHFailure(message: L("SSH request interrupted. The remote operation may have completed; refresh and check before retrying.", "SSH 请求中断，远端操作可能已完成；请刷新并检查结果后再重试。")) }
                        if !okStatuses.contains(process.terminationStatus) {
                            try errorFile.seek(toOffset: 0)
                            let diagnostic = try errorFile.read(upToCount: 8192) ?? Data()
                            var message = String(decoding: diagnostic, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                            let output = String(decoding: data.prefix(4096), as: UTF8.self)
                            if output.contains("CONFLICT") || message.isEmpty { message = output + "\n" + message }
                            if process.terminationStatus == 255 { message += L("\nConnection lost or refused. Check remote state before retrying a write.", "\n连接中断或被拒绝，重试写操作前请检查远端状态。") }
                            throw Git.Failure(status: process.terminationStatus, message: message)
                        }
                        continuation.resume(returning: data)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { job.stop() }
    }
}
