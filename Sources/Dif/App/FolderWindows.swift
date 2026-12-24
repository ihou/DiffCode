import AppKit

/// A window of one folder's repositories (#27), opened by `diffcode` in a terminal, Finder's Services menu or File ▸
/// Open Folder in New Window. It lists them alone and leaves the user's project list to the main window.
struct SingleRepository: Equatable {
    /// The folder asked for.
    var folder: URL
    /// The repositories it stands for: the one it is in, or those inside it (the ones inside those come later).
    var roots: [URL]
    /// The folder is in the first of them (or is it), rather than holding them.
    var inRepository: Bool
    /// A work tree or a group of them already lists everything the user chose.
    var lookInside = true

    /// What tells this window from another folder's: the repository the folder is in, as git names it (whichever of
    /// its folders was asked for, and whatever link led there), or the folder itself.
    var identity: String { ((inRepository ? roots.first : nil) ?? folder).standardizedFileURL.path }

    /// The window's title, for the Window menu and Mission Control: the repository's name, or the folder's.
    var title: String { URL(fileURLWithPath: identity).lastPathComponent }

    /// The folder's repositories: the one it is in, or those in it, `depth` levels down; nil when there are none.
    static func find(_ folder: URL, depth: Int) async -> SingleRepository? {
        let chosen = await Git.selection(for: folder, depth: depth)
        guard !chosen.roots.isEmpty else { return nil }
        return SingleRepository(folder: folder, roots: chosen.roots, inRepository: chosen.inRepository, lookInside: chosen.lookInside)
    }

    /// The repositories the window lists: no more than a folder adds to the project list (#113), and whether some
    /// were left out (the search goes one past, to tell).
    var listed: (roots: [URL], cut: Bool) {
        (Array(roots.prefix(Git.discoveryLimit)), roots.count > Git.discoveryLimit)
    }
}

/// What a `diffcode://` link asks for, as the `diffcode` command makes them: `diffcode://main` the main window,
/// `diffcode://open/<id>` the folder the command left in a request file of that name. Only the user's own programs can
/// write there (the user's temporary folder), so a link from a web page opens no folder.
enum OpenRequest: Equatable {
    case main
    case folder(URL)

    /// Where the command leaves its requests: `DiffCode-open` in the user's temporary folder.
    static var requestsFolder: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("DiffCode-open", isDirectory: true)
    }

    /// The request of a link; nil for anything else (a file, another app's link, a request no longer there). A
    /// request is taken: its file goes.
    init?(_ url: URL, requests: URL = OpenRequest.requestsFolder) {
        guard url.scheme?.lowercased() == "diffcode" else { return nil }
        switch url.host()?.lowercased() {
        case "main":
            self = .main
        case "open":
            let id = url.lastPathComponent
            guard (1...64).contains(id.count), id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
            let file = requests.appendingPathComponent(id)
            guard let data = try? Data(contentsOf: file) else { return nil }
            try? FileManager.default.removeItem(at: file)
            guard let path = String(data: data, encoding: .utf8), path.hasPrefix("/") else { return nil }
            self = .folder(URL(fileURLWithPath: path, isDirectory: true))
        default:
            return nil
        }
    }
}

/// The `diffcode` command (#27): a link in /usr/local/bin to the script inside the app, made once from Settings with
/// an administrator's password, as an editor's command-line tool is.
@MainActor
enum CommandLineTool {
    static let link = "/usr/local/bin/diffcode"

    /// The script inside the app; nil in a build without it (the App Store edition, `swift run`).
    static var script: URL? {
        Sandbox.isActive ? nil : Bundle.main.url(forResource: "diffcode", withExtension: nil)
    }

    /// The link is there and leads to this app's script.
    static var isInstalled: Bool {
        guard let script, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link) else { return false }
        return URL(fileURLWithPath: target).standardizedFileURL.path == script.standardizedFileURL.path
    }

    /// The shell command that makes the link.
    static func linkCommand(to script: String) -> String {
        "mkdir -p /usr/local/bin && ln -sf \(shellQuoted(script)) \(shellQuoted(link))"
    }

    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Text inside an AppleScript string.
    static func appleScriptQuoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Makes the link, asking for an administrator's password; `done(true)` once it is there, `done(false)` when the
    /// user cancelled or it failed.
    static func install(done: @escaping @MainActor (Bool) -> Void) {
        guard let script else { done(false); return }
        let prompt = L("DiffCode wants to install the diffcode command in /usr/local/bin.", "DiffCode 要把 diffcode 命令安装到 /usr/local/bin。")
        let source = "do shell script \(appleScriptQuoted(linkCommand(to: script.path))) with prompt \(appleScriptQuoted(prompt)) with administrator privileges"
        Task { @MainActor in
            let ran = await runAppleScript(source)
            done(ran && isInstalled)
        }
    }

    /// Runs AppleScript in `osascript`, off the main thread (the password dialog waits for the user); whether it
    /// succeeded.
    nonisolated private static func runAppleScript(_ source: String) async -> Bool {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", source]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
    }
}
