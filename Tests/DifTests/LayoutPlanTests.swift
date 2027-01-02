import CoreGraphics
import XCTest
@testable import DifKit

/// The custom layout tree: built from each built-in plan, solved into the same rectangles, edited by lifting and
/// dropping panels, and resized by its dividers.
final class LayoutPlanTests: XCTestCase {
    private func sizes() -> WindowLayout.Sizes {
        var sizes = WindowLayout.Sizes()
        sizes[.sidebarWidth] = 240
        sizes[.listWidth] = 300
        sizes[.terminalWidth] = 460
        sizes[.terminalHeight] = 280
        sizes[.sidebarHeight] = 320
        sizes[.listHeight] = 260
        sizes[.columnWidth] = 340
        sizes[.graphHeight] = 310
        sizes[.horizontalSidebarWidth] = 250
        sizes[.graphWidth] = 360
        sizes[.horizontalListWidth] = 310
        sizes[.horizontalTerminalWidth] = 420
        return sizes
    }

    private func assertSameRects(_ a: WindowLayout.Solution, _ b: WindowLayout.Solution, accuracy: CGFloat = 0.01,
                                 _ label: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Set(a.rects.map(\.0)), Set(b.rects.map(\.0)), file: file, line: line)
        for (region, rect) in a.rects {
            guard let other = b.rect(region) else {
                XCTFail("missing \(region) \(label)", file: file, line: line)
                continue
            }
            XCTAssertEqual(rect.minX, other.minX, accuracy: accuracy, "\(region).minX \(label)", file: file, line: line)
            XCTAssertEqual(rect.minY, other.minY, accuracy: accuracy, "\(region).minY \(label)", file: file, line: line)
            XCTAssertEqual(rect.width, other.width, accuracy: accuracy, "\(region).width \(label)", file: file, line: line)
            XCTAssertEqual(rect.height, other.height, accuracy: accuracy, "\(region).height \(label)", file: file, line: line)
        }
        XCTAssertEqual(a.dividers.map(\.line), b.dividers.map(\.line), "\(label) dividers", file: file, line: line)
    }

    /// Every built-in plan, captured as a tree with its lengths, lays out the window just as the built-in plan does
    /// when there is enough room for every preferred length.
    func testBuiltInPlansBecomeTreesThatLayOutTheSame() {
        let bounds = CGRect(x: 0, y: 0, width: 4000, height: 2400)
        let sizes = sizes()
        let shownSets: [Set<WindowLayout.Region>] = [
            WindowLayout.Region.usual,
            Set(WindowLayout.Region.allCases),
            [.sidebar, .viewer],
            [.viewer],
            [.sidebar, .list, .viewer, .terminal, .graph],
            [.sidebar, .list, .viewer],
        ]
        for preset in WindowLayout.Preset.allCases {
            let plan = WindowLayout.plan(for: preset, sizes: sizes)
            for shown in shownSets {
                let builtIn = WindowLayout.solve(preset, shown: shown, in: bounds, sizes: sizes)
                let custom = WindowLayout.solve(plan, shown: shown, in: bounds)
                assertSameRects(custom, builtIn, "\(preset.rawValue) shown=\(shown.map(\.rawValue).sorted())")
            }
        }
    }

    /// Dragging a window narrower shares the room between the panels for the moment, leaves the tree's saved lengths
    /// untouched, and the preferred lengths return when the window grows again.
    func testNarrowingTheWindowDoesNotChangeTheSavedLengths() {
        let plan = WindowLayout.plan(for: .horizontal, sizes: sizes())
        let line = plan.treeLine
        let small = CGRect(x: 0, y: 0, width: 700, height: 360)
        let measurement = WindowLayout.measure(plan, shown: Set(WindowLayout.Region.allCases), in: small)
        XCTAssertTrue(measurement.split(at: [])?.narrow ?? false, "the row is too small for all its leasts")
        XCTAssertEqual(plan.treeLine, line, "the stored tree keeps every fixed length")
        XCTAssertFalse(WindowLayout.isValid(plan, shown: Set(WindowLayout.Region.allCases), in: small))
        let fitted = measurement.solution
        var right: CGFloat = 0
        for (region, rect) in fitted.rects {
            XCTAssertGreaterThan(rect.width, 0, "\(region) still has some room")
            XCTAssertGreaterThan(rect.height, 0, "\(region) still has some room")
            XCTAssertLessThanOrEqual(rect.maxX, small.maxX + 0.5, "\(region) stays inside the window")
            XCTAssertEqual(rect.minX, right, accuracy: 1, "the columns touch without holes")
            right = rect.maxX + 1
        }
        XCTAssertEqual(right - 1, small.maxX, accuracy: 0.5, "the row fills the window exactly")

        // The same tree, laid out in a wide window again, restores the exact preferred sizes.
        let wide = CGRect(x: 0, y: 0, width: 4000, height: 1200)
        let restored = WindowLayout.solve(plan, shown: Set(WindowLayout.Region.allCases), in: wide)
        XCTAssertEqual(restored.rect(.sidebar)?.width, 250)
        XCTAssertEqual(restored.rect(.graph)?.width, 360)
        XCTAssertEqual(restored.rect(.list)?.width, 310)
        XCTAssertEqual(restored.rect(.terminal)?.width, 420)
        XCTAssertEqual(plan.treeLine, line)
    }

    /// A divider drag writes the fixed length of the child its line sizes; the solved rectangles follow at once and
    /// the divider's own limits keep it from squeezing the diff below its least.
    func testSettingAFixedLengthResizesTheTree() throws {
        let plan = WindowLayout.plan(for: .standard, sizes: sizes())
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let shown = WindowLayout.Region.usual
        let before = WindowLayout.solve(plan, shown: shown, in: bounds)
        let sidebarDivider = try XCTUnwrap(before.dividers.first { $0.key == .sidebarWidth })
        XCTAssertEqual(sidebarDivider.plan, WindowLayout.PlanDivider(path: [], child: 0))
        XCTAssertEqual(sidebarDivider.dragged(from: sidebarDivider.length, by: 80), 320, accuracy: 0.01)
        XCTAssertEqual(sidebarDivider.dragged(from: sidebarDivider.length, by: -80), 200, accuracy: 0.01,
                       "the sidebar's least keeps the diff from taking everything")

        var resized = plan
        let target = sidebarDivider.dragged(from: sidebarDivider.length, by: 80)
        resized.setFixedLength(at: [], child: 0, to: target)
        let solved = WindowLayout.solve(resized, shown: shown, in: bounds)
        XCTAssertEqual(try XCTUnwrap(solved.rect(.sidebar)).width, 320, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(solved.rect(.viewer)).width,
                       try XCTUnwrap(before.rect(.viewer)).width - 80, accuracy: 0.01)
        XCTAssertEqual(plan.treeLine, WindowLayout.plan(for: .standard, sizes: sizes()).treeLine,
                       "the original tree is a value and did not change")
    }

    /// Folding the graph only changes the length the window lays out; the saved unfolded height stays in the tree.
    func testFoldingTheGraphKeepsItsUnfoldedHeight() throws {
        let plan = WindowLayout.plan(for: .standard, sizes: sizes())
        XCTAssertEqual(plan.graphFixedLength, 310)
        let folded = plan.settingGraphLength(0)
        XCTAssertEqual(folded.graphFixedLength, 0)
        XCTAssertEqual(plan.graphFixedLength, 310, "the original keeps its height")
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let shown = Set(WindowLayout.Region.allCases)
        let unfoldedSolution = WindowLayout.solve(plan, shown: shown, in: bounds)
        let foldedSolution = WindowLayout.solve(folded, shown: shown, in: bounds)
        XCTAssertEqual(try XCTUnwrap(unfoldedSolution.rect(.graph)).height, 310, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(foldedSolution.rect(.graph)).height, WindowLayout.viewerHeader, accuracy: 0.01)
        XCTAssertEqual(folded.settingGraphLength(310), plan, "unfolding puts the saved tree back")
    }
}
