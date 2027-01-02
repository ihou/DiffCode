import AppKit
import XCTest
@testable import DifKit

/// The diff's reading position: the content row and relative place under the viewport's middle stay put while panels
/// move, wrap again, or the window changes width, and the top and bottom edges stay sticky.
final class LayoutReadingAnchorTests: XCTestCase {
    @MainActor
    private final class Harness {
        let window: NSWindow
        let container: CodeScrollContainer

        init(width: CGFloat = 620, height: CGFloat = 320) {
            let frame = NSRect(x: 0, y: 0, width: width, height: height)
            container = CodeScrollContainer(frame: frame)
            window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = container
            container.canvas.wrapsLines = true
            let lines = (0..<140).map { index in
                "line \(index) " + String(repeating: "alpha beta gamma delta ", count: 12)
            }
            let doc = DiffDocument(left: .empty, right: TextBuffer(lines: lines), hunks: [],
                                   language: .detect(path: "a.txt"))
            container.show(doc, mode: .single, preserveScroll: false)
            container.layoutSubtreeIfNeeded()
            container.canvas.flush()
        }

        func resize(width: CGFloat) {
            let height = container.frame.height
            container.frame = NSRect(x: 0, y: 0, width: width, height: height)
            container.layout()
            container.canvas.flush()
        }

        deinit { MainActor.assumeIsolated { window.close() } }
    }

    @MainActor
    func testCenterRowAndFractionSurviveWidthChanges() throws {
        let h = Harness()
        h.container.scroll(toY: 1400, animated: false)
        let anchor = try XCTUnwrap(h.container.captureReadingAnchor())
        XCTAssertEqual(anchor.edge, .center)
        XCTAssertGreaterThan(anchor.row, 0)
        h.container.pendingReadingAnchor = anchor

        for width in [420.0, 760.0, 360.0, 620.0] {
            h.resize(width: width)
            XCTAssertEqual(h.container.pendingReadingAnchor, anchor, "the anchor stays armed through every pass")
            let after = try XCTUnwrap(h.container.captureReadingAnchor())
            XCTAssertEqual(after.edge, .center)
            XCTAssertEqual(after.row, anchor.row, "the same content row stays under the middle at width \(width)")
            XCTAssertEqual(after.fraction, anchor.fraction, accuracy: 0.05,
                           "and the same place within the wrapped row")
        }
    }

    @MainActor
    func testTopAndBottomEdgesStaySticky() throws {
        let h = Harness()
        h.container.scroll(toY: 0, animated: false)
        let top = try XCTUnwrap(h.container.captureReadingAnchor())
        XCTAssertEqual(top.edge, .top)
        h.container.pendingReadingAnchor = top
        h.resize(width: 400)
        let topAfter = try XCTUnwrap(h.container.captureReadingAnchor())
        XCTAssertEqual(topAfter.edge, .top)
        XCTAssertEqual(h.container.scrollY, 0, accuracy: 0.5)

        h.container.pendingReadingAnchor = nil
        h.container.scroll(toY: 10_000_000, animated: false)
        let bottom = try XCTUnwrap(h.container.captureReadingAnchor())
        XCTAssertEqual(bottom.edge, .bottom)
        let bottomY = h.container.scrollY
        h.container.pendingReadingAnchor = bottom
        h.resize(width: 320)
        XCTAssertEqual(try XCTUnwrap(h.container.captureReadingAnchor()).edge, .bottom)
        let narrowerBottom = h.container.scrollY
        XCTAssertGreaterThan(narrowerBottom, bottomY, "more wrapping makes the document taller, still resting at its end")

        h.resize(width: 800)
        XCTAssertEqual(try XCTUnwrap(h.container.captureReadingAnchor()).edge, .bottom)
        XCTAssertLessThan(h.container.scrollY, narrowerBottom, "wider wrapping shortens the document, still at its end")
    }

    @MainActor
    func testAnchorDoesNotDriftAcrossSeveralTemporarySteps() throws {
        let h = Harness()
        h.container.scroll(toY: 1400, animated: false)
        let anchor = try XCTUnwrap(h.container.captureReadingAnchor())
        h.container.pendingReadingAnchor = anchor
        for width in [500.0, 360.0, 480.0, 300.0, 620.0] {
            h.resize(width: width)
            let now = try XCTUnwrap(h.container.captureReadingAnchor())
            XCTAssertEqual(now.edge, .center)
            XCTAssertEqual(now.row, anchor.row)
            XCTAssertEqual(now.fraction, anchor.fraction, accuracy: 0.05)
        }
        // With the anchor cleared, scrolling and resizing are free again.
        h.container.pendingReadingAnchor = nil
        h.container.scroll(toY: 0, animated: false)
        h.resize(width: 400)
        XCTAssertEqual(try XCTUnwrap(h.container.captureReadingAnchor()).edge, .top)
    }

    /// Entering the editor arms the round's anchor and keeps it across temporary layout passes until the round ends;
    /// a quick drag does the same once the panel is lifted.
    @MainActor
    func testEditorAndQuickDragKeepTheReadingAnchorUntilTheRoundEnds() async throws {
        let defaults = ownDefaults()
        let settings = Settings(defaults: defaults)
        settings.wrapLines = true
        var library = WindowLayout.LayoutLibrary()
        let plan = WindowLayout.plan(for: .standard, sizes: WindowLayout.Sizes())
        let card = try XCTUnwrap(library.add(name: "Review", plan: plan,
                                             hidden: [.list, .terminal, .graph], graphFolded: false))
        library.activeID = card.id
        settings.layoutLibrary = library
        let store = AppStore(settings: settings)
        let container = CodeScrollContainer(frame: NSRect(x: 0, y: 0, width: 759, height: 320))
        let window = NSWindow(contentRect: container.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer {
            window.contentView = nil
            window.close()
            store.closeDown()
        }
        store.viewer.attach(container)
        let lines = (0..<140).map { index in
            "line \(index) " + String(repeating: "alpha beta gamma delta ", count: 12)
        }
        let doc = DiffDocument(left: .empty, right: TextBuffer(lines: lines), hunks: [],
                               language: .detect(path: "a.txt"))
        container.show(doc, mode: .single, preserveScroll: false)
        container.layoutSubtreeIfNeeded()
        container.canvas.flush()
        store.setLayoutBounds(CGRect(x: 0, y: 0, width: 759, height: 320))
        container.scroll(toY: 1200, animated: false)
        let before = try XCTUnwrap(container.captureReadingAnchor())
        XCTAssertEqual(before.edge, .center)

        XCTAssertTrue(store.startEditingCustomLayout())
        let editingAnchor = try XCTUnwrap(store.layoutFlow.editReadingAnchor)
        XCTAssertEqual(editingAnchor.row, before.row)
        XCTAssertEqual(container.pendingReadingAnchor, editingAnchor,
                       "entering the editor arms its anchor straight away")
        container.frame = NSRect(x: 0, y: 0, width: 420, height: 320)
        container.layout()
        container.canvas.flush()
        let duringEdit = try XCTUnwrap(container.captureReadingAnchor())
        XCTAssertEqual(duringEdit.row, editingAnchor.row)
        XCTAssertEqual(duringEdit.fraction, editingAnchor.fraction, accuracy: 0.05)
        store.cancelLayoutEdit()
        XCTAssertEqual(container.pendingReadingAnchor, editingAnchor, "the anchor stays through the settle step")
        store.releaseReadingAnchor(after: 0.05)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNil(container.pendingReadingAnchor, "it is let go once the round is over")

        // A quick drag captures the reading place when the header is pressed and arms it when the panel lifts.
        container.scroll(toY: 1100, animated: false)
        let quickBefore = try XCTUnwrap(container.captureReadingAnchor())
        let start = CGPoint(x: 100, y: 10)
        store.layoutModifierFlagsChanged([.option])
        store.layoutMouseMoved(to: start)
        XCTAssertEqual(store.layoutFlow.quickHover, .sidebar)
        store.layoutMouseDown(at: start)
        XCTAssertNil(container.pendingReadingAnchor, "pressing a header alone does not arm anything")
        store.layoutMouseDragged(to: CGPoint(x: start.x + 30, y: start.y))
        let quickAnchor = try XCTUnwrap(store.layoutFlow.quickReadingAnchor)
        XCTAssertEqual(quickAnchor.row, quickBefore.row)
        XCTAssertEqual(container.pendingReadingAnchor, quickAnchor)
        container.frame = NSRect(x: 0, y: 0, width: 380, height: 320)
        container.layout()
        container.canvas.flush()
        let duringDrag = try XCTUnwrap(container.captureReadingAnchor())
        XCTAssertEqual(duringDrag.row, quickAnchor.row)
        XCTAssertEqual(duringDrag.fraction, quickAnchor.fraction, accuracy: 0.05)
        store.cancelLayoutGesture()
        XCTAssertEqual(container.pendingReadingAnchor, quickAnchor)
        store.releaseReadingAnchor(after: 0.05)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNil(container.pendingReadingAnchor)
    }
}
