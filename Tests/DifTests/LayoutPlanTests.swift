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

    /// The two diagonals cut a target into four triangles, and the nearer edge wins. Every side's sample point is
    /// read as that side, and each side highlights the matching half rectangle with its plus in the centre.
    func testDockSideAndZonesCoverTheFourEdges() {
        let rect = CGRect(x: 100, y: 50, width: 400, height: 300)
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        for side in WindowLayout.DockSide.allCases {
            let point = WindowLayout.sidePoint(in: rect, side: side)
            XCTAssertEqual(WindowLayout.dockSide(at: point, in: rect), side)
            let zone = WindowLayout.dockZone(rect, side: side)
            XCTAssertTrue(zone.contains(point), "\(side)'s sample lies in its half")
            XCTAssertEqual(zone.width, side == .top || side == .bottom ? rect.width : rect.width / 2)
            XCTAssertEqual(zone.height, side == .left || side == .right ? rect.height : rect.height / 2)
            let plus = CGPoint(x: zone.midX, y: zone.midY)
            XCTAssertEqual(WindowLayout.dockSide(at: plus, in: rect), side, "the centre of the half is that side")
        }
        XCTAssertEqual(WindowLayout.dockSide(at: CGPoint(x: rect.minX + 5, y: centre.y), in: rect), .left)
        XCTAssertEqual(WindowLayout.dockSide(at: CGPoint(x: rect.maxX - 5, y: centre.y), in: rect), .right)
        XCTAssertEqual(WindowLayout.dockSide(at: CGPoint(x: centre.x, y: rect.minY + 5), in: rect), .top)
        XCTAssertEqual(WindowLayout.dockSide(at: CGPoint(x: centre.x, y: rect.maxY - 5), in: rect), .bottom)
        // A point in the upper left triangle but nearer the left edge is left, though it is above the middle.
        XCTAssertEqual(WindowLayout.dockSide(at: CGPoint(x: rect.minX + 20, y: rect.minY + 70), in: rect), .left)
        XCTAssertEqual(WindowLayout.dockSide(at: CGPoint(x: rect.minX + 130, y: rect.minY + 20), in: rect), .top)
        // Degenerate rectangles do not divide by zero.
        XCTAssertEqual(WindowLayout.dockSide(at: centre, in: .zero), .top)
    }

    /// Removing a panel leaves its old room to the diff: the other parts hold their sizes and the diff grows by the
    /// removed panel and the line between them.
    func testRemovingAPanelLetsTheDiffAbsorbItsRoom() throws {
        let plan = WindowLayout.plan(for: .standard, sizes: sizes())
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let shown = WindowLayout.Region.usual
        let before = WindowLayout.solve(plan, shown: shown, in: bounds)
        let oldTerminal = try XCTUnwrap(before.rect(.terminal))
        let oldViewer = try XCTUnwrap(before.rect(.viewer))
        let oldList = try XCTUnwrap(before.rect(.list))

        let removal = plan.removing(.terminal, shown: shown, in: bounds)
        let remaining = try XCTUnwrap(removal.plan)
        let lifted = try XCTUnwrap(removal.lifted)
        XCTAssertFalse(WindowLayout.planContains(.terminal, in: remaining.root))
        XCTAssertEqual(lifted.region, .terminal)
        XCTAssertEqual(lifted.width, Double(oldTerminal.width), accuracy: 0.01)
        XCTAssertEqual(lifted.height, Double(oldTerminal.height), accuracy: 0.01)
        XCTAssertEqual(lifted.axis, .column, "it lay in a column with the diff")

        let after = WindowLayout.solve(remaining, shown: shown, in: bounds)
        XCTAssertNil(after.rect(.terminal))
        let newViewer = try XCTUnwrap(after.rect(.viewer))
        let newList = try XCTUnwrap(after.rect(.list))
        XCTAssertEqual(newViewer.width, oldViewer.width, accuracy: 0.01, "the diff keeps its width")
        XCTAssertEqual(newViewer.height, oldViewer.height + oldTerminal.height + 1, accuracy: 0.01,
                       "the diff takes the terminal's height and its line")
        XCTAssertEqual(newList, oldList)
    }

    /// A panel lifted out of a row and dropped beside another panel in that row keeps the width it had; its height
    /// becomes the full height of the row.
    func testSameAxisMoveKeepsThePanelsWidth() throws {
        let plan = WindowLayout.Plan(root: .split(.row, [
            .init(.leaf(.sidebar), .fixed(300)),
            .init(.leaf(.list), .fixed(250)),
            .init(.leaf(.viewer), .flex),
        ]))
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 800)
        let shown: Set<WindowLayout.Region> = [.sidebar, .list, .viewer]
        let removal = plan.removing(.sidebar, shown: shown, in: bounds)
        let live = try XCTUnwrap(removal.plan)
        let lifted = try XCTUnwrap(removal.lifted)
        XCTAssertEqual(lifted.axis, .row)
        XCTAssertEqual(lifted.width, 300, accuracy: 0.01)

        let inserted = try XCTUnwrap(live.inserting(lifted, onto: .viewer, side: .right, shown: shown, in: bounds))
        let solved = WindowLayout.solve(inserted, shown: shown, in: bounds)
        let sidebar = try XCTUnwrap(solved.rect(.sidebar))
        XCTAssertEqual(sidebar.width, 300, accuracy: 0.01, "the old width is kept in the same row")
        XCTAssertEqual(sidebar.height, 800, accuracy: 0.01)
        XCTAssertEqual(WindowLayout.regions(in: inserted.root), [.list, .viewer, .sidebar])
        XCTAssertEqual(solved.rect(.list)?.width, 250)
        XCTAssertEqual(solved.rect(.viewer)?.width ?? 0, 1600 - 300 - 250 - 2, accuracy: 0.01,
                       "the diff takes the remaining width")
    }

    /// Moving a panel to an edge across the way it lay gives it its usual length on that axis instead of the old one.
    func testCrossAxisMoveUsesThePreferredLength() throws {
        let plan = WindowLayout.plan(for: .standard, sizes: sizes())
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let shown = WindowLayout.Region.usual
        let removal = plan.removing(.terminal, shown: shown, in: bounds)
        let live = try XCTUnwrap(removal.plan)
        let lifted = try XCTUnwrap(removal.lifted)
        XCTAssertEqual(lifted.axis, .column)

        // Dropped to the left of the diff: the terminal turns from a bottom strip into a column.
        let inserted = try XCTUnwrap(live.inserting(lifted, onto: .viewer, side: .left, shown: shown, in: bounds))
        let solved = WindowLayout.solve(inserted, shown: shown, in: bounds)
        let terminal = try XCTUnwrap(solved.rect(.terminal))
        XCTAssertEqual(terminal.width, WindowLayout.preferredLength(of: .terminal, along: .row), accuracy: 0.01)
        XCTAssertEqual(terminal.width, 460, accuracy: 0.01)
        XCTAssertEqual(terminal.height, try XCTUnwrap(solved.rect(.viewer)).height, accuracy: 0.01,
                       "it takes the full height of the row it joined")
        // The diff gives up the room and the other panels keep theirs.
        XCTAssertEqual(solved.rect(.list)?.width, 300)
    }

    /// A panel dropped at the bottom of a diff when it came from a column keeps its old height instead of the default.
    func testSameAxisCrossSplitMoveKeepsTheOldHeight() throws {
        let sizes = sizes()
        let plan = WindowLayout.plan(for: .standard, sizes: sizes)
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let shown = WindowLayout.Region.usual
        let removal = plan.removing(.terminal, shown: shown, in: bounds)
        let live = try XCTUnwrap(removal.plan)
        var lifted = try XCTUnwrap(removal.lifted)
        // Pretend it was shortened by the user before the move.
        lifted.height = 222
        let inserted = try XCTUnwrap(live.inserting(lifted, onto: .viewer, side: .bottom, shown: shown, in: bounds))
        let solved = WindowLayout.solve(inserted, shown: shown, in: bounds)
        XCTAssertEqual(try XCTUnwrap(solved.rect(.terminal)).height, 222, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(solved.rect(.terminal)).width, try XCTUnwrap(solved.rect(.viewer)).width)
    }

    /// Inserting a panel takes its room from the diff first, leaving the other panels in the split at their sizes.
    func testInsertionTakesRoomFromTheDiffFirst() throws {
        let plan = WindowLayout.Plan(root: .split(.row, [
            .init(.leaf(.sidebar), .fixed(240)),
            .init(.leaf(.list), .fixed(300)),
            .init(.leaf(.viewer), .flex),
        ]))
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 800)
        let shown: Set<WindowLayout.Region> = [.sidebar, .list, .viewer, .terminal]
        let lift = WindowLayout.Lift(region: .terminal, width: 400, height: 800, axis: .column)
        let inserted = try XCTUnwrap(plan.inserting(lift, onto: .viewer, side: .right, shown: shown, in: bounds))
        let solved = WindowLayout.solve(inserted, shown: shown, in: bounds)
        XCTAssertEqual(solved.rect(.sidebar)?.width, 240)
        XCTAssertEqual(solved.rect(.list)?.width, 300)
        XCTAssertEqual(try XCTUnwrap(solved.rect(.terminal)).width,
                       WindowLayout.preferredLength(of: .terminal, along: .row),
                       accuracy: 0.01, "cross-axis insertion uses the default width")
        XCTAssertEqual(try XCTUnwrap(solved.rect(.viewer)).width, 1600 - 240 - 300 - 460 - 3, accuracy: 0.01,
                       "the diff gives up the new panel's room")
    }

    /// When the diff cannot give the whole length the new panel would like, it gives down to its least first and
    /// only the rest comes from its neighbours, in proportion to what each can spare.
    func testInsertionTakesFromTheDiffBeforeSharingTheRest() throws {
        let plan = WindowLayout.Plan(root: .split(.row, [
            .init(.leaf(.sidebar), .fixed(240)),
            .init(.leaf(.list), .fixed(300)),
            .init(.leaf(.viewer), .flex),
        ]))
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let shown: Set<WindowLayout.Region> = [.sidebar, .list, .viewer, .terminal]
        let lift = WindowLayout.Lift(region: .terminal, width: 400, height: 800, axis: .column)
        let inserted = try XCTUnwrap(plan.inserting(lift, onto: .viewer, side: .right, shown: shown, in: bounds))
        let solved = WindowLayout.solve(inserted, shown: shown, in: bounds)
        let sidebar = try XCTUnwrap(solved.rect(.sidebar))
        let list = try XCTUnwrap(solved.rect(.list))
        let viewer = try XCTUnwrap(solved.rect(.viewer))
        let terminal = try XCTUnwrap(solved.rect(.terminal))
        XCTAssertEqual(terminal.width, 460, accuracy: 0.01)
        XCTAssertEqual(viewer.width, 280, accuracy: 0.01, "the diff goes down to its least first")
        XCTAssertLessThan(sidebar.width, 240, "only the remaining shortfall touches the neighbours")
        XCTAssertGreaterThan(sidebar.width, 200)
        XCTAssertLessThan(list.width, 300)
        XCTAssertGreaterThan(list.width, 236)
        // What each neighbour gave is proportional to the room it had above its least.
        XCTAssertEqual((240 - sidebar.width) / (300 - list.width), 40.0 / 64.0, accuracy: 0.05)
        XCTAssertEqual(sidebar.width + list.width + viewer.width + terminal.width + 3, 1200, accuracy: 0.01)
    }

    /// A drop that would leave a visible panel below its least size is refused.
    func testAnInsertionThatWouldNotFitReturnsNil() {
        let plan = WindowLayout.Plan(root: .leaf(.viewer))
        let bounds = CGRect(x: 0, y: 0, width: 300, height: 300)
        let lift = WindowLayout.Lift(region: .sidebar, width: 240, height: 300, axis: .row)
        XCTAssertNil(plan.inserting(lift, onto: .viewer, side: .left, shown: [.sidebar, .viewer], in: bounds))
        // With enough room the very same drop works.
        let wide = CGRect(x: 0, y: 0, width: 600, height: 300)
        XCTAssertNotNil(plan.inserting(lift, onto: .viewer, side: .left, shown: [.sidebar, .viewer], in: wide))
    }

    /// The diff absorbing a removed panel's room gives way to taking from the neighbours when there is no diff.
    func testRemovingWithoutADiffPassesTheRoomToTheNeighbours() throws {
        let plan = WindowLayout.Plan(root: .split(.row, [
            .init(.leaf(.sidebar), .fixed(200)),
            .init(.leaf(.list), .fixed(240)),
            .init(.leaf(.terminal), .fixed(260)),
        ]))
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 500)
        let shown: Set<WindowLayout.Region> = [.sidebar, .list, .terminal]
        let before = WindowLayout.solve(plan, shown: shown, in: bounds)
        let removal = plan.removing(.list, shown: shown, in: bounds)
        let remaining = try XCTUnwrap(removal.plan)
        let after = WindowLayout.solve(remaining, shown: shown, in: bounds)
        XCTAssertEqual(after.rect(.viewer), nil)
        let sidebarBefore = try XCTUnwrap(before.rect(.sidebar))
        let sidebarAfter = try XCTUnwrap(after.rect(.sidebar))
        let terminalBefore = try XCTUnwrap(before.rect(.terminal))
        let terminalAfter = try XCTUnwrap(after.rect(.terminal))
        XCTAssertGreaterThan(sidebarAfter.width, sidebarBefore.width)
        XCTAssertGreaterThan(terminalAfter.width, terminalBefore.width)
        XCTAssertEqual(sidebarAfter.width + terminalAfter.width + 1, 1000, accuracy: 0.01,
                       "the remaining panels fill the room the removed one left, without a hole")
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

    /// The tree, its hidden parts and the state of the library survive JSON round trips.
    func testPlanAndLibraryRoundTripThroughJSON() throws {
        let plan = WindowLayout.plan(for: .horizontal, sizes: sizes())
        var library = WindowLayout.LayoutLibrary()
        let first = try XCTUnwrap(library.add(name: "Review", plan: plan, hidden: [.terminal, .graph], graphFolded: true))
        let second = try XCTUnwrap(library.add(name: "Office", plan: plan.settingGraphLength(200), hidden: [.sidebar],
                                           graphFolded: false))
        library.activeID = second.id
        library.modifier = .shift
        library.lastPreset = .listTop
        library.serial = 17

        let data = try JSONEncoder().encode(library)
        let decoded = try JSONDecoder().decode(WindowLayout.LayoutLibrary.self, from: data)
        XCTAssertEqual(decoded, library)
        XCTAssertEqual(decoded.activeLayout?.id, second.id)
        XCTAssertEqual(decoded.layout(first.id)?.plan, plan)
        XCTAssertEqual(decoded.layout(first.id)?.hidden, [.terminal, .graph])
        XCTAssertEqual(decoded.layout(first.id)?.graphFolded, true)
        XCTAssertEqual(decoded.modifier, .shift)
        XCTAssertEqual(decoded.serial, 17)
        XCTAssertEqual(decoded.lastPreset, .listTop)
    }
}
