import Foundation

/// Persist the execution location, not just a path: two hosts may have identical folder names.
enum RepositoryLocation: Codable, Equatable {
    case local(path: String)
    case ssh(host: String, path: String, port: Int?, authentication: SSHAuthentication?)

    init(url: URL) throws {
        if url.isFileURL { self = .local(path: url.standardizedFileURL.path) }
        else {
            let repository = try SSHRepository(url: url)
            self = .ssh(host: repository.host, path: repository.path, port: repository.port, authentication: repository.authentication)
        }
    }

    var url: URL {
        get throws {
            switch self {
            case .local(let path):
                guard path.hasPrefix("/") else { throw SSHFailure(message: L("Invalid local repository path", "本地仓库路径无效")) }
                return URL(fileURLWithPath: path)
            case .ssh(let host, let path, let port, let authentication): return try SSHRepository(host: host, path: path, port: port, authentication: authentication).url
            }
        }
    }
}

struct ProjectArchive: Codable {
    var version = 2
    var locations: [RepositoryLocation]

    static func read(_ data: Data) throws -> [URL] {
        let archive = try JSONDecoder().decode(Self.self, from: data)
        guard (1...2).contains(archive.version) else { throw SSHFailure(message: L("Unsupported project list version: \(archive.version)", "不支持的项目列表版本：\(archive.version)")) }
        return try archive.locations.map { try $0.url }
    }

    static func write(_ urls: [URL]) throws -> Data {
        try JSONEncoder().encode(Self(locations: try urls.map(RepositoryLocation.init)))
    }
}

extension URL {
    var repositoryKey: String {
        if isFileURL { return standardizedFileURL.path }
        var components = URLComponents(url: self, resolvingAgainstBaseURL: false)!
        components.query = nil
        return components.url!.absoluteString
    }
    var isSSH: Bool { scheme == "ssh" }

    /// Keep the host when git returns an absolute path from a remote machine.
    func repositoryURL(path: String) -> URL {
        guard isSSH, var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return URL(fileURLWithPath: path)
        }
        components.path = path
        return components.url!
    }
}
