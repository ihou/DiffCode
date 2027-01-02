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
}
