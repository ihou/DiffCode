import SwiftUI

/// The same add-project flow as a local folder; authentication is saved with the project.
struct ConnectionView: View {
    @Environment(AppStore.self) private var store
    @State private var host = UserDefaults.standard.string(forKey: "ssh.host") ?? ""
    @State private var path = UserDefaults.standard.string(forKey: "ssh.path") ?? ""
    @State private var port = ""
    @State private var method = SSHAuthentication.Method.configuration
    @State private var secret = ""
    @State private var identity = ""
    @State private var error: String?
    @State private var connecting = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(L("Add SSH Project", "添加 SSH 项目"), systemImage: "network").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow { Text(L("Host", "主机")); TextField("user@host", text: $host) }
                GridRow { Text(L("Port", "端口")); TextField(L("Default", "默认"), text: $port) }
                GridRow {
                    Text(L("Authentication", "认证"))
                    Picker("", selection: $method) {
                        Text(L("SSH configuration", "SSH 配置")).tag(SSHAuthentication.Method.configuration)
                        Text(L("Password", "密码")).tag(SSHAuthentication.Method.password)
                        Text(L("Private key", "私钥")).tag(SSHAuthentication.Method.key)
                    }.labelsHidden().onChange(of: method) { secret = "" }
                }
                if method == .key {
                    GridRow {
                        Text(L("Private key", "私钥"))
                        HStack {
                            TextField("~/.ssh/id_ed25519", text: $identity)
                            Button(L("Choose…", "选择…")) {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = false
                                panel.allowsMultipleSelection = false
                                panel.showsHiddenFiles = true
                                if panel.runModal() == .OK { identity = panel.url?.path ?? "" }
                            }
                        }
                    }
                }
                if method != .configuration {
                    GridRow {
                        Text(method == .password ? L("Password", "密码") : L("Passphrase", "私钥口令"))
                        SecureField(method == .password ? "" : L("Optional", "可留空"), text: $secret)
                    }
                }
                GridRow { Text(L("Repository", "仓库")); TextField("/home/me/project", text: $path) }
            }.textFieldStyle(.roundedBorder).disabled(connecting)
            if let error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if connecting { ProgressView().controlSize(.small); Text(L("Connecting…", "连接中…")) }
                Spacer()
                Button(L("Cancel", "取消")) { task?.cancel(); store.addingSSH = false }.keyboardShortcut(.cancelAction)
                Button(L("Add", "添加")) { connect() }.keyboardShortcut(.defaultAction).disabled(connecting)
            }
        }.padding(24).frame(width: 550)
        .onDisappear { task?.cancel() }
    }

    private func connect() {
        do {
            let portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
            if !portText.isEmpty, Int(portText) == nil { throw SSHFailure(message: L("Invalid port", "端口无效")) }
            let key = (identity as NSString).expandingTildeInPath
            if method == .key, !FileManager.default.isReadableFile(atPath: key) {
                throw SSHFailure(message: L("Choose a readable private key file", "请选择可读取的私钥文件"))
            }
            if method == .password, secret.isEmpty { throw SSHFailure(message: L("Enter a password", "请输入密码")) }
            let credential = method != .configuration && !secret.isEmpty ? UUID().uuidString : nil
            let authentication = method == .configuration ? nil : SSHAuthentication(method: method, identity: method == .key ? key : nil, credential: credential)
            let repository = try SSHRepository(host: host, path: path, port: Int(portText), authentication: authentication)
            if let credential { try SSHCredentials.save(secret, id: credential) }
            error = nil
            connecting = true
            task = Task { @MainActor in
                defer { connecting = false }
                do {
                    try await store.addSSHProject(repository)
                    UserDefaults.standard.set(repository.host, forKey: "ssh.host")
                    UserDefaults.standard.set(repository.path, forKey: "ssh.path")
                } catch {
                    if let credential { SSHCredentials.remove(credential) }
                    if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        } catch { self.error = error.localizedDescription }
    }
}
