import XCTest
@testable import DifKit

final class GoToPathTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("GoToPath-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("src/main/java"), withIntermediateDirectories: true)
        try "x".write(to: folder.appendingPathComponent("src/main/java/A.java"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// The same reading `goToPath` does: `~` expanded, a relative path taken from the project, everything else refused.
    private func relative(_ typed: String) -> String? {
        let expanded = (typed as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : folder.appendingPathComponent(expanded)
        let root = folder.standardizedFileURL.path
        let target = url.standardizedFileURL
        guard target.path == root || target.path.hasPrefix(root + "/") else { return nil }
        return target.path == root ? "" : String(target.path.dropFirst(root.count + 1))
    }

    func testAPathInsideTheProjectIsReadRelativeToIt() {
        XCTAssertEqual(relative("src/main/java/A.java"), "src/main/java/A.java")
        XCTAssertEqual(relative("./src/main/java/A.java"), "src/main/java/A.java")
        XCTAssertEqual(relative("."), "")
        XCTAssertEqual(relative(folder.appendingPathComponent("src").path), "src")
        // `~` names the home folder, which is not in this project.
        if !NSHomeDirectory().hasPrefix(folder.path) { XCTAssertNil(relative("~/Documents")) }
    }

    func testAPathOutsideTheProjectIsRefused() {
        XCTAssertNil(relative("/etc/hosts"))
        XCTAssertNil(relative("../next-door"))
        XCTAssertNil(relative(folder.path + "-sibling"))
    }
}
