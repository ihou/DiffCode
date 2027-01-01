import SwiftUI
import XCTest
@testable import DifKit

/// The Git graph's list (#181): a row's text right behind its own lines, branch names whole, and dates one can look for.
final class GraphListTests: XCTestCase {
    /// Where the labels of a commit are in a line `width` wide, and how many each stands for.
    @MainActor private func chips(_ refs: [String], _ subject: String, width: CGFloat) -> [(frame: CGRect, count: Int)] {
        final class Found { var chips: [(frame: CGRect, count: Int)] = [] }
        let found = Found()
        let line = LabeledSubject(refs: refs, subject: subject, spacing: 8)
            .frame(width: width, height: 26)
            .overlayPreferenceValue(RefChipFrames.self) { items in
                GeometryReader { proxy in
                    let _ = found.chips = items.map { (proxy[$0.bounds], $0.labels.count) }
                    Color.clear
                }
            }
        let view = NSHostingView(rootView: line)
        view.frame = NSRect(x: 0, y: 0, width: width, height: 26)
        view.layoutSubtreeIfNeeded()
        return found.chips
    }

    @MainActor func testABranchIsNamedWholeWhileTheSubjectKeepsAFewWords() throws {
        let long = "Card payments behind a switch, with receipts sent by mail to whoever asked for one"
        let refs = ["refs/heads/feature/checkout/payment", "refs/heads/feature/checkout/refund", "tag: refs/tags/v1.2.0"]
        let whole = try refs.map { ref in try XCTUnwrap(chips([ref], "", width: 900).first).frame.width }
        func widths(_ refs: [String], _ subject: String, _ width: CGFloat) -> [CGFloat] { chips(refs, subject, width: width).map(\.frame.width) }

        // Whole, also where that leaves the subject less than half the line.
        let one = whole[0] + 8 + UI.s(72) + 1
        XCTAssertLessThan(one / 2, whole[0])
        XCTAssertEqual(widths([refs[0]], long, one), [whole[0]])
        XCTAssertEqual(chips([refs[0]], long, width: one).first?.frame.minX, 0)
        // Not one point more for it: shortened, and the subject keeps its few words.
        let short = try XCTUnwrap(widths([refs[0]], long, one - 21).first)
        XCTAssertEqual(short, whole[0] - 20, accuracy: 2)

        // Further ones show where the subject keeps more beside them; until then they are counted.
        let all = whole.reduce(0, +) + 3 * 8 + UI.s(200)
        XCTAssertEqual(widths(refs, long, all + 1), whole)
        let two = widths(refs, long, all - 5)
        XCTAssertEqual(Array(two.prefix(2)), Array(whole.prefix(2)))
        XCTAssertLessThan(try XCTUnwrap(two.last), whole[2], "a +1")
        XCTAssertEqual(chips(refs, long, width: whole[0] + UI.s(180)).map(\.count), [1, 2])
        // A short subject needs no more than it is.
        XCTAssertEqual(widths(refs, "Fix", whole.reduce(0, +) + 3 * 8 + UI.s(30)), whole)
    }

    /// Beside the lines a branch's label has its line's colour (#219), in light and in dark, and can be read on it.
    @MainActor func testALabelHasTheColourOfItsLine() throws {
        func rgb(_ color: NSColor?, _ look: NSAppearance.Name) throws -> NSColor {
            var found: NSColor?
            try XCTUnwrap(NSAppearance(named: look)).performAsCurrentDrawingAppearance { found = color?.usingColorSpace(.sRGB) }
            return try XCTUnwrap(found)
        }
        func light(_ c: NSColor) -> CGFloat {
            func linear(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent) + 0.05
        }
        func assertSame(_ a: NSColor, _ b: NSColor, _ what: String, line: UInt = #line) {
            for (x, y) in [(a.redComponent, b.redComponent), (a.greenComponent, b.greenComponent), (a.blueComponent, b.blueComponent), (a.alphaComponent, b.alphaComponent)] {
                XCTAssertEqual(x, y, accuracy: 0.004, what, line: line)
            }
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let under = try rgb(Palette.current.elevated, appearance)
            for index in Palette.current.lanes.indices {
                let lane = try rgb(GraphLanes.color(index), appearance), what = "lane \(index), \(appearance.rawValue)"
                let head = RefChip.Look(.head, lane: index), local = RefChip.Look(.local, lane: index), remote = RefChip.Look(.remote, lane: index)
                try assertSame(rgb(head.fill, appearance), lane, what)
                try assertSame(rgb(local.fill, appearance), lane.withAlphaComponent(0.18), what)
                try assertSame(rgb(remote.edge, appearance), lane.withAlphaComponent(0.7), what)
                XCTAssertNil(head.edge)
                XCTAssertNil(local.edge)
                for (text, on, least) in [(head.text, lane, 4.0), (local.text, lane.withAlphaComponent(0.18).over(under), 3.7), (remote.text, under, 3.7)] {
                    let a = try light(rgb(text, appearance)), b = light(on)
                    XCTAssertGreaterThan(max(a, b) / min(a, b), least, what)
                }
                // A tag is on no line of its own.
                try assertSame(rgb(RefChip.Look(.tag, lane: index).text, appearance), rgb(RefChip.Look(.tag, lane: nil).text, appearance), what)
            }
            // With no lines, by kind.
            try assertSame(rgb(RefChip.Look(.head, lane: nil).text, appearance), rgb(Palette.current.added, appearance), "checked out")
            try assertSame(rgb(RefChip.Look(.local, lane: nil).text, appearance), rgb(Palette.current.accent, appearance), "local")
            XCTAssertNil(RefChip.Look(.remote, lane: nil).edge)
        }
    }

    @MainActor func testACommitOfTheLastDaySaysHowLongAgoAndAnOlderOneItsDay() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 10, minute: 30)))
        func text(_ ago: TimeInterval, chinese: Bool) -> String { BranchDateFormat.commit(now - ago, now: now, chinese: chinese, timeZone: zone) }
        XCTAssertEqual([text(20, chinese: false), text(20, chinese: true)], ["now", "刚刚"])
        XCTAssertEqual(text(13 * 3600, chinese: false), "13h ago")
        XCTAssertEqual(text(13 * 3600, chinese: true).filter { $0 != " " }, "13小时前")
        XCTAssertFalse(text(86_300, chinese: false).contains("2026"))
        XCTAssertEqual([text(86_400, chinese: false), text(86_400, chinese: true)], ["2026-12-20", "2026-12-20"])
        XCTAssertEqual(text(40 * 86_400, chinese: true), "2026-11-11")
        // From a clock that runs ahead by days.
        XCTAssertEqual(text(-3 * 86_400, chinese: false), "2026-12-24")
        XCTAssertEqual(BranchDateFormat.commit(Date(timeIntervalSince1970: 0), now: now), "")
    }

    /// In the list itself: each row's labels right behind the lines that run through it.
    @MainActor func testARowStartsBehindItsOwnLines() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diffcode-rows-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ line: String...) async throws { _ = try await Git.run(line, in: root) }
        try await git("init", "-q", "-b", "main")
        for (key, value) in [("user.name", "Test Author"), ("user.email", "test@example.com"), ("commit.gpgsign", "false")] { try await git("config", key, value) }
        try await git("commit", "-q", "--allow-empty", "-m", "Start")
        for name in ["prices", "search", "stock"] {
            try await git("checkout", "-q", "-b", name, "main")
            try await git("commit", "-q", "--allow-empty", "-m", name)
        }
        let store = AppStore(single: SingleRepository(folder: root, roots: [], inRepository: true)), project = Project(url: root)
        store.addInstalled(project)
        store.select(project)
        // Shown already where another run of the tests left it so.
        if !store.graphVisible { store.toggleGraph() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: DockedGitGraph(project: project).environment(store))
        defer {
            window.contentView = nil
            window.close()
            project.stopWatching()
            store.graphVisible = false
            store.settings.save()
            store.closeDown()
        }
        func rows(in view: NSView?) -> [GraphLanes.LanesView] {
            guard let view else { return [] }
            if let lanes = view as? GraphLanes.LanesView { return [lanes] }
            return view.subviews.flatMap { rows(in: $0) }
        }
        var found: [GraphLanes.LanesView] = []
        for _ in 0..<500 where found.count < 4 || found.contains(where: { $0.chips.isEmpty }) {
            try await Task.sleep(nanoseconds: 10_000_000)
            found = rows(in: window.contentView).filter { $0.row != nil }
        }
        // Each branch keeps a lane of its own down to Start: all three lines come into its dot.
        XCTAssertEqual(found.compactMap { $0.row?.width }.sorted(), [1, 2, 3, 3])
        for lanes in found {
            let row = try XCTUnwrap(lanes.row), chip = try XCTUnwrap(lanes.chips.first, row.commit.subject)
            XCTAssertEqual(chip.frame.minX, 8 + GraphLanes.width(lanes: row.width) + 8, accuracy: 0.5, row.commit.subject)
        }
    }
}
