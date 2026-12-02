import Foundation
import Security

struct SSHAuthentication: Codable, Equatable, Sendable {
    enum Method: String, Codable, CaseIterable { case configuration, password, key }
    var method: Method
    var identity: String?
    var credential: String?

    var arguments: [String] {
        switch method {
        case .configuration: return ["-o", "BatchMode=yes"]
        case .password: return ["-o", "BatchMode=no", "-o", "PreferredAuthentications=password", "-o", "NumberOfPasswordPrompts=1"]
        case .key: return ["-o", credential == nil ? "BatchMode=yes" : "BatchMode=no", "-o", "PreferredAuthentications=publickey", "-o", "IdentitiesOnly=yes", "-i", identity ?? ""]
        }
    }
}

enum SSHCredentials {
    private static let service = "local.diffcode.ssh.credentials"
    static func save(_ secret: String, id: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id,
            kSecValueData as String: Data(secret.utf8)]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw SSHFailure(message: L("Cannot save SSH credential (\(status))", "无法保存 SSH 凭据（\(status)）")) }
    }
    static func read(_ id: String) throws -> Data {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw SSHFailure(message: L("SSH credential unavailable in Keychain. Add the connection again.", "钥匙串中的 SSH 凭据不可用，请重新添加连接。"))
        }
        return data
    }
    static func remove(_ id: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id] as CFDictionary)
    }
}

/// OpenSSH asks this per-request helper for the secret. Neither argv nor the
/// environment contains the secret; the private directory is removed on every exit.
final class SSHAskpass {
    let directory: URL
    let environment: [String: String]
    init(credential: String) throws {
        let secret = try SSHCredentials.read(credential)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("diffcode-ssh-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let helper = directory.appendingPathComponent("askpass")
        let value = directory.appendingPathComponent("value")
        do {
            guard FileManager.default.createFile(atPath: value.path, contents: secret, attributes: [.posixPermissions: 0o600]),
                  FileManager.default.createFile(atPath: helper.path, contents: Data(("#!/bin/sh\nexec /bin/cat " + SSHRepository.quote(value.path) + "\n").utf8), attributes: [.posixPermissions: 0o700]) else {
                throw SSHFailure(message: L("Cannot prepare SSH authentication", "无法准备 SSH 认证"))
            }
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
        environment = ["SSH_ASKPASS": helper.path, "SSH_ASKPASS_REQUIRE": "force", "DISPLAY": "diffcode:0"]
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}
