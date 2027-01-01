import XCTest
@testable import DifKit

/// Where the parts of the window go (#43), against `Tests/Layout/cases.txt`, which the Rust port is checked against
/// too: the two lay out the same windows alike, to the point.
final class WindowLayoutTests: XCTestCase {
    private static let casesFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Layout/cases.txt")

    private static func number(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.2f", v)
    }

    private static func rect(_ r: CGRect) -> String {
        "\(number(r.minX)),\(number(r.minY)) \(number(r.width))x\(number(r.height))"
    }

    /// A solution in the words of the cases.
    static func describe(_ s: WindowLayout.Solution) -> String {
        var out = ""
        for (region, r) in s.rects { out += "\(region.rawValue) \(rect(r))\n" }
        for d in s.dividers {
            out += "| \(d.key.rawValue) \(rect(d.line)) \(d.sign > 0 ? "+" : "-") \(number(d.length)) \(number(d.least))...\(number(d.most))\n"
        }
        out += "host \(s.switchesHost?.rawValue ?? "none")\n"
        return out
    }

    /// `standard 1300x860 sidebar list viewer terminal`, then sizes that differ from the defaults (`terminalHeight=500`).
    static func run(_ input: String) -> String {
        var words = input.split(separator: " ").map(String.init)[...]
        let preset = WindowLayout.Preset(rawValue: words.removeFirst())!
        let size = words.removeFirst().split(separator: "x").map { Double($0)! }
        var shown = Set<WindowLayout.Region>()
        var sizes = WindowLayout.Sizes()
        for word in words {
            let pair = word.split(separator: "=")
            if pair.count == 2 {
                sizes[WindowLayout.SizeKey(rawValue: String(pair[0]))!] = Double(pair[1])!
            } else {
                shown.insert(WindowLayout.Region(rawValue: word)!)
            }
        }
        return describe(WindowLayout.solve(preset, shown: shown, in: CGRect(x: 0, y: 0, width: size[0], height: size[1]), sizes: sizes))
    }

    func testCases() throws {
        let whole = try String(contentsOf: Self.casesFile, encoding: .utf8)
        var count = 0
        for chunk in whole.components(separatedBy: "=== ").dropFirst() {
            let lines = chunk.components(separatedBy: "\n")
            let name = lines[0]
            let rest = lines.dropFirst().joined(separator: "\n").components(separatedBy: "--->\n")
            XCTAssertEqual(rest.count, 2, name)
            let actual = Self.run(rest[0].trimmingCharacters(in: .whitespacesAndNewlines))
            XCTAssertEqual(actual.trimmingCharacters(in: .whitespacesAndNewlines),
                           rest[1].trimmingCharacters(in: .whitespacesAndNewlines), name)
            count += 1
        }
        XCTAssertGreaterThan(count, 20)
    }

    func testEveryPlanCoversTheWindowWithWhatShows() {
        let bounds = CGRect(x: 0, y: 0, width: 1300, height: 860)
        for preset in WindowLayout.Preset.allCases {
            for hidden in [nil] + WindowLayout.Region.allCases.map(Optional.some) {
                let shown = Set(WindowLayout.Region.allCases.filter { $0 != hidden })
                let s = WindowLayout.solve(preset, shown: shown, in: bounds, sizes: .init())
                XCTAssertEqual(Set(s.rects.map(\.0)), shown, "\(preset)")
                let area = s.rects.map { $0.1.width * $0.1.height }.reduce(0, +) + s.dividers.map { $0.line.width * $0.line.height }.reduce(0, +)
                XCTAssertEqual(area, bounds.width * bounds.height, accuracy: 0.5, "\(preset) without \(String(describing: hidden))")
            }
        }
    }

    func testDraggingKeepsToTheRoomThereIs() {
        let s = WindowLayout.solve(.standard, shown: WindowLayout.Region.usual, in: CGRect(x: 0, y: 0, width: 1300, height: 860), sizes: .init())
        let terminal = s.dividers.first { $0.key == .terminalHeight }!
        // Up makes the terminals taller, as far as the viewer's least.
        XCTAssertEqual(terminal.dragged(from: 280, by: -100), 380)
        XCTAssertEqual(terminal.dragged(from: 280, by: -10_000), terminal.most)
        XCTAssertEqual(terminal.dragged(from: 280, by: 10_000), 120)
    }

    /// Dragged up, the terminals cover the viewer but for its header, however tall the interface makes it (#99);
    /// the sidebar and the list beside them stay as they are.
    func testTheTerminalsMayCoverTheViewerButForItsHeader() {
        let all = WindowLayout.Region.usual
        let bounds = CGRect(x: 0, y: 0, width: 1300, height: 860)
        let s = WindowLayout.solve(.standard, shown: all, in: bounds, sizes: .init(), header: 53)
        let terminal = s.dividers.first { $0.key == .terminalHeight }!
        XCTAssertEqual(terminal.dragged(from: 280, by: -10_000), 860 - 53 - 1)
        var sizes = WindowLayout.Sizes()
        sizes[.terminalHeight] = terminal.dragged(from: 280, by: -10_000)
        let covered = WindowLayout.solve(.standard, shown: all, in: bounds, sizes: sizes, header: 53)
        XCTAssertEqual(covered.rect(.viewer)?.height, 53)
        XCTAssertEqual(covered.rect(.sidebar)?.height, 860)
        XCTAssertEqual(covered.rect(.list)?.height, 860)
    }

    // MARK: Horizontal plan (#233)

    private static let horizontalAll: Set<WindowLayout.Region> = [.sidebar, .graph, .list, .viewer, .terminal]
    private static let horizontalBounds = CGRect(x: 0, y: 0, width: 3440, height: 1440)

    private func horizontalWidths(_ solution: WindowLayout.Solution) -> [Double] {
        WindowLayout.horizontalOrder.compactMap { solution.rect($0).map { Double($0.width) } }
    }

    private func horizontalSolve(_ sizes: WindowLayout.Sizes, shown: Set<WindowLayout.Region> = WindowLayoutTests.horizontalAll,
                                 in bounds: CGRect = WindowLayoutTests.horizontalBounds) -> WindowLayout.Solution {
        WindowLayout.solve(.horizontal, shown: shown, in: bounds, sizes: sizes)
    }

    private func horizontalDrag(_ key: WindowLayout.SizeKey, by moved: Double, from start: WindowLayout.Sizes,
                                shown: Set<WindowLayout.Region> = WindowLayoutTests.horizontalAll,
                                in bounds: CGRect = WindowLayoutTests.horizontalBounds,
                                file: StaticString = #filePath, line: UInt = #line) -> WindowLayout.Sizes {
        guard let result = WindowLayout.horizontalDrag(key, by: moved, shown: shown, in: bounds, from: start) else {
            XCTFail("could not drag \(key) by \(moved)", file: file, line: line)
            return start
        }
        return result
    }

    /// Every visible column shares the full height, covers the workspace exactly with one-point lines between them, and
    /// none is zero wide or below its normal least.
    private func assertHorizontalCovers(_ solution: WindowLayout.Solution, shown: Set<WindowLayout.Region> = WindowLayoutTests.horizontalAll,
                                        temporary: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let visible = WindowLayout.horizontalOrder.filter { shown.contains($0) }
        XCTAssertEqual(solution.rects.map(\.0), visible, file: file, line: line)
        var at = Double(solution.bounds.minX)
        for (region, rect) in solution.rects {
            XCTAssertEqual(Double(rect.minX), at, accuracy: 0.001, "\(region)", file: file, line: line)
            XCTAssertEqual(Double(rect.minY), Double(solution.bounds.minY), accuracy: 0.001, file: file, line: line)
            XCTAssertEqual(Double(rect.height), Double(solution.bounds.height), accuracy: 0.001, file: file, line: line)
            XCTAssertGreaterThan(rect.width, 0, "\(region)", file: file, line: line)
            if !temporary {
                XCTAssertGreaterThanOrEqual(Double(rect.width), region.least(.row, header: 0) - 0.001, "\(region)",
                                            file: file, line: line)
            }
            at = Double(rect.maxX) + 1
        }
        XCTAssertEqual(Double(solution.rects.last?.1.maxX ?? solution.bounds.minX), Double(solution.bounds.maxX), accuracy: 0.001,
                       file: file, line: line)
        XCTAssertEqual(solution.dividers.count, max(0, visible.count - 1), file: file, line: line)
        let total = solution.rects.map { Double($0.1.width) }.reduce(0, +) + Double(solution.dividers.count)
        XCTAssertEqual(total, Double(solution.bounds.width), accuracy: 0.001, file: file, line: line)
    }

    /// §1.2: dragging Git tree / Changes follows the pointer through the table, gives way down the row, and pulling back
    /// to the start puts every column back exactly.
    func testHorizontalDraggingFollowsTheNeighbourAndPassesItOn() {
        let base = WindowLayout.Sizes()
        let initial = horizontalSolve(base)
        assertHorizontalCovers(initial)
        XCTAssertEqual(horizontalWidths(initial), [240, 656, 300, 1780, 460])
        let snapshot = WindowLayout.horizontalSnapshot(initial, base: base)
        let steps: [(Double, [Double])] = [
            (0, [240, 656, 300, 1780, 460]),
            (40, [240, 696, 260, 1780, 460]),
            (64, [240, 720, 236, 1780, 460]),
            (100, [240, 756, 236, 1744, 460]),
            (40, [240, 696, 260, 1780, 460]),
            (0, [240, 656, 300, 1780, 460])
        ]
        for (moved, expected) in steps {
            let result = horizontalDrag(.graphWidth, by: moved, from: snapshot)
            let solved = horizontalSolve(result)
            assertHorizontalCovers(solved)
            XCTAssertEqual(horizontalWidths(solved), expected, "moved \(moved)")
        }
    }

    /// A drag in the other direction, past every limit and back, and all four lines: widths never go below the leasts
    /// or leave the workspace, and returning to the start restores the exact widths.
    func testHorizontalDragReversesAtLimitsAndAcrossFourLines() {
        let base = WindowLayout.Sizes()
        let initial = horizontalSolve(base)
        let snapshot = WindowLayout.horizontalSnapshot(initial, base: base)
        let start = horizontalWidths(initial)
        for (moved, expected) in [(-40.0, [240, 616, 340, 1780, 460]),
                                  (-100.0, [240, 556, 400, 1780, 460]),
                                  (0.0, start)] {
            XCTAssertEqual(horizontalWidths(horizontalSolve(horizontalDrag(.graphWidth, by: moved, from: snapshot))), expected)
        }
        XCTAssertEqual(horizontalWidths(horizontalSolve(horizontalDrag(.graphWidth, by: 5000, from: snapshot))),
                       [240, 2480, 236, 280, 200])
        XCTAssertEqual(horizontalWidths(horizontalSolve(horizontalDrag(.graphWidth, by: -5000, from: snapshot))),
                       [200, 280, 716, 1780, 460])
        for moved in [5000.0, 0, -5000.0] {
            let solved = horizontalSolve(horizontalDrag(.graphWidth, by: moved, from: snapshot))
            assertHorizontalCovers(solved)
        }
        XCTAssertEqual(horizontalWidths(horizontalSolve(horizontalDrag(.graphWidth, by: 0, from: snapshot))), start)

        // Each line in turn, dragged both ways past every limit and returned.
        let keys: [WindowLayout.SizeKey] = [.horizontalSidebarWidth, .graphWidth, .horizontalListWidth, .horizontalTerminalWidth]
        for key in keys {
            for moved in [-5000.0, -37, 37, 5000.0] {
                let solved = horizontalSolve(horizontalDrag(key, by: moved, from: snapshot))
                assertHorizontalCovers(solved)
            }
            let returned = horizontalDrag(key, by: 0, from: snapshot)
            XCTAssertEqual(horizontalWidths(horizontalSolve(returned)), start, "\(key)")
        }
        // The line beside the terminals belongs to the terminals, whose dragging right shrinks them (sign -).
        XCTAssertEqual(horizontalWidths(horizontalSolve(horizontalDrag(.horizontalTerminalWidth, by: -40, from: snapshot))),
                       [240, 656, 300, 1740, 500])
    }

    /// After letting go, the next drag starts from the widths that were left.
    func testHorizontalDragStartsAgainFromTheNewWidths() {
        let base = WindowLayout.Sizes()
        let initial = horizontalSolve(base)
        let firstSnapshot = WindowLayout.horizontalSnapshot(initial, base: base)
        let firstSizes = horizontalDrag(.graphWidth, by: 100, from: firstSnapshot)
        let first = horizontalSolve(firstSizes)
        XCTAssertEqual(horizontalWidths(first), [240, 756, 236, 1744, 460])
        let secondSnapshot = WindowLayout.horizontalSnapshot(first, base: firstSizes)
        let second = horizontalSolve(horizontalDrag(.graphWidth, by: 100, from: secondSnapshot))
        XCTAssertEqual(horizontalWidths(second), [240, 856, 236, 1644, 460])
        // Within the second drag, pulling back to its own start returns the first result.
        let back = horizontalSolve(horizontalDrag(.graphWidth, by: 0, from: secondSnapshot))
        XCTAssertEqual(horizontalWidths(back), [240, 756, 236, 1744, 460])
    }

    /// Hidden columns leave the drag path, so the nearest visible one gives way first, then the next; without the
    /// viewer the rightmost visible column acts as the flex.
    func testHorizontalHiddenColumnsPassTheDragOnInVisibleOrder() {
        let base = WindowLayout.Sizes()
        let noGraph = WindowLayoutTests.horizontalAll.subtracting([.graph])
        let graphHidden = horizontalSolve(base, shown: noGraph)
        assertHorizontalCovers(graphHidden, shown: noGraph)
        XCTAssertEqual(horizontalWidths(graphHidden), [240, 300, 2437, 460])
        let graphHiddenSnapshot = WindowLayout.horizontalSnapshot(graphHidden, base: base)
        let draggedSidebar = horizontalSolve(horizontalDrag(.horizontalSidebarWidth, by: 100, from: graphHiddenSnapshot, shown: noGraph), shown: noGraph)
        assertHorizontalCovers(draggedSidebar, shown: noGraph)
        XCTAssertEqual(horizontalWidths(draggedSidebar), [340, 236, 2401, 460])

        let noViewer = WindowLayoutTests.horizontalAll.subtracting([.viewer])
        let viewerHidden = horizontalSolve(base, shown: noViewer)
        assertHorizontalCovers(viewerHidden, shown: noViewer)
        XCTAssertEqual(horizontalWidths(viewerHidden), [240, 656, 300, 2241])
        XCTAssertEqual(viewerHidden.dividers.map(\.key), [.horizontalSidebarWidth, .graphWidth, .horizontalListWidth])
        let viewerHiddenSnapshot = WindowLayout.horizontalSnapshot(viewerHidden, base: base)
        let draggedList = horizontalSolve(horizontalDrag(.horizontalListWidth, by: 100, from: viewerHiddenSnapshot, shown: noViewer),
                                          shown: noViewer)
        assertHorizontalCovers(draggedList, shown: noViewer)
        XCTAssertEqual(horizontalWidths(draggedList), [240, 656, 400, 2141])

        let noList = WindowLayoutTests.horizontalAll.subtracting([.list])
        let listHidden = horizontalSolve(base, shown: noList)
        assertHorizontalCovers(listHidden, shown: noList)
        XCTAssertEqual(horizontalWidths(listHidden), [240, 656, 2081, 460])
        let listHiddenSnapshot = WindowLayout.horizontalSnapshot(listHidden, base: base)
        let draggedGraph = horizontalSolve(horizontalDrag(.graphWidth, by: 100, from: listHiddenSnapshot, shown: noList),
                                           shown: noList)
        assertHorizontalCovers(draggedGraph, shown: noList)
        XCTAssertEqual(horizontalWidths(draggedGraph), [240, 756, 1981, 460])
    }

    /// Resizing takes from the viewer first, then shares what is needed among the columns by their room over the
    /// least; below 1200 pt the plan scales by those leasts, dragging stops, and nothing is written back.
    func testHorizontalWindowResizingCompressesAndRestores() {
        let sizes = WindowLayout.Sizes()
        let heights: [(Double, [Double])] = [
            (3440, [240, 656, 300, 1780, 460]),
            (1420, [211, 391, 255, 282, 277]),
            (1200, [200, 280, 236, 280, 200]),
            (880, [146, 205, 172, 207, 146]),
            (3440, [240, 656, 300, 1780, 460])
        ]
        for (width, expected) in heights {
            let bounds = CGRect(x: 0, y: 0, width: width, height: 720)
            let solved = horizontalSolve(sizes, in: bounds)
            assertHorizontalCovers(solved, temporary: width < 1200)
            XCTAssertEqual(horizontalWidths(solved), expected, "width \(width)")
            XCTAssertEqual(sizes, WindowLayout.Sizes(), "the saved widths are never touched by a layout solve")
        }
        // 880 pt is too narrow for every least and divider: dragging is disabled and changes nothing.
        let narrowBounds = CGRect(x: 0, y: 0, width: 880, height: 520)
        let narrow = horizontalSolve(sizes, in: narrowBounds)
        let narrowSnapshot = WindowLayout.horizontalSnapshot(narrow, base: sizes)
        XCTAssertNil(WindowLayout.horizontalDrag(.graphWidth, by: 100, shown: WindowLayoutTests.horizontalAll,
                                                 in: narrowBounds, from: narrowSnapshot))
        XCTAssertEqual(horizontalWidths(horizontalSolve(narrowSnapshot, in: narrowBounds)), [146, 205, 172, 207, 146])
        // At exactly 1200 pt every column is at its least, so a drag stays at the snapshot.
        let criticalBounds = CGRect(x: 0, y: 0, width: 1200, height: 720)
        let critical = horizontalSolve(sizes, in: criticalBounds)
        let criticalSnapshot = WindowLayout.horizontalSnapshot(critical, base: sizes)
        let criticalDrag = horizontalDrag(.graphWidth, by: 100, from: criticalSnapshot, in: criticalBounds)
        XCTAssertEqual(criticalDrag, criticalSnapshot)
        XCTAssertTrue(WindowLayout.horizontalChanges(from: criticalSnapshot, to: criticalDrag).isEmpty)
        XCTAssertEqual(horizontalWidths(horizontalSolve(criticalDrag, in: criticalBounds)), horizontalWidths(critical))
    }

    /// Crossing back past the start into a side with no room left returns to the exact start snapshot instead of
    /// returning nil (which would leave the previous frame's preview standing) - in either direction.
    func testHorizontalDragCrossingIntoNoSlackReturnsToTheStart() {
        let bounds = CGRect(x: 0, y: 0, width: 3440, height: 1440)
        var leftMin = WindowLayout.Sizes()
        leftMin[.horizontalSidebarWidth] = 200
        let leftInitial = horizontalSolve(leftMin, in: bounds)
        let leftSnapshot = WindowLayout.horizontalSnapshot(leftInitial, base: leftMin)
        let movedRight = horizontalDrag(.horizontalSidebarWidth, by: 40, from: leftSnapshot, in: bounds)
        XCTAssertEqual(horizontalWidths(horizontalSolve(movedRight, in: bounds)).first, 240)
        // Straight from +40 to -5, without a 0 event in between: the sidebar is already at its least.
        let crossedLeft = horizontalDrag(.horizontalSidebarWidth, by: -5, from: leftSnapshot, in: bounds)
        XCTAssertEqual(crossedLeft, leftSnapshot)
        XCTAssertTrue(WindowLayout.horizontalChanges(from: leftSnapshot, to: crossedLeft).isEmpty)
        XCTAssertEqual(horizontalWidths(horizontalSolve(crossedLeft, in: bounds)), horizontalWidths(leftInitial))

        // The other way: the viewer and terminal are already at their leasts on the right of list/viewer.
        let wide = CGRect(x: 0, y: 0, width: 2000, height: 720)
        var rightMin = WindowLayout.Sizes()
        rightMin[.horizontalSidebarWidth] = 300
        rightMin[.graphWidth] = 700
        rightMin[.horizontalListWidth] = 516
        rightMin[.horizontalTerminalWidth] = 200
        let rightInitial = horizontalSolve(rightMin, in: wide)
        XCTAssertEqual(horizontalWidths(rightInitial), [300, 700, 516, 280, 200])
        let rightSnapshot = WindowLayout.horizontalSnapshot(rightInitial, base: rightMin)
        let movedLeft = horizontalDrag(.horizontalListWidth, by: -40, from: rightSnapshot, in: wide)
        XCTAssertEqual(horizontalWidths(horizontalSolve(movedLeft, in: wide)), [300, 700, 476, 320, 200])
        // Straight from -40 to +5: the viewer and terminal have no room to give.
        let crossedRight = horizontalDrag(.horizontalListWidth, by: 5, from: rightSnapshot, in: wide)
        XCTAssertEqual(crossedRight, rightSnapshot)
        XCTAssertTrue(WindowLayout.horizontalChanges(from: rightSnapshot, to: crossedRight).isEmpty)
        XCTAssertEqual(horizontalWidths(horizontalSolve(crossedRight, in: wide)), horizontalWidths(rightInitial))
    }

    /// At a squeezed window only the columns the drag changed are saved. Keeping the preview holds the dragged
    /// geometry without a jump, while untouched columns recover their saved widths when the window grows again.
    func testHorizontalDragAtASqueezedWindowSavesOnlyMovedColumnsAndKeepsItsDisplay() {
        let saved = WindowLayout.Sizes()
        let squeezedBounds = CGRect(x: 0, y: 0, width: 1420, height: 720)
        let squeezed = horizontalSolve(saved, in: squeezedBounds)
        XCTAssertEqual(horizontalWidths(squeezed), [211, 391, 255, 282, 277])
        let snapshot = WindowLayout.horizontalSnapshot(squeezed, base: saved)
        let dragged = horizontalDrag(.graphWidth, by: 10, from: snapshot, in: squeezedBounds)
        XCTAssertEqual(horizontalWidths(horizontalSolve(dragged, in: squeezedBounds)), [211, 401, 245, 282, 277])

        let changed = WindowLayout.horizontalChanges(from: snapshot, to: dragged)
        XCTAssertEqual(changed, [.graphWidth, .horizontalListWidth])
        var committed = saved
        for key in changed { committed[key] = dragged[key] }
        XCTAssertEqual(committed[.graphWidth], 401)
        XCTAssertEqual(committed[.horizontalListWidth], 245)
        XCTAssertEqual(committed[.horizontalSidebarWidth], 240, "the squeezed sidebar width is not written")
        XCTAssertEqual(committed[.horizontalTerminalWidth], 460, "the squeezed terminal width is not written")

        // Widened to 3440 after the preview is dropped, the untouched columns recover and the moved ones stay.
        XCTAssertEqual(horizontalWidths(horizontalSolve(committed, in: WindowLayoutTests.horizontalBounds)),
                       [240, 401, 245, 2090, 460])
        // Returning to this drag's start leaves every preference untouched and the display where it began.
        let returned = horizontalDrag(.graphWidth, by: 0, from: snapshot, in: squeezedBounds)
        XCTAssertTrue(WindowLayout.horizontalChanges(from: snapshot, to: returned).isEmpty)
        XCTAssertEqual(horizontalWidths(horizontalSolve(returned, in: squeezedBounds)), [211, 391, 255, 282, 277])
    }

    /// A hidden column keeps its saved width, and a flexible column (the terminal without the viewer) is left out of
    /// the saved changes too; the preview keeps the squeezed display stable at the current window.
    func testHorizontalDragIgnoresHiddenAndSubstituteFlexColumns() {
        let saved = WindowLayout.Sizes()
        let bounds = CGRect(x: 0, y: 0, width: 1420, height: 720)

        // Viewer hidden: terminal is the flexible rightmost column.
        let noViewer = WindowLayoutTests.horizontalAll.subtracting([.viewer])
        let squeezedNoViewer = horizontalSolve(saved, shown: noViewer, in: bounds)
        XCTAssertEqual(horizontalWidths(squeezedNoViewer), [240, 656, 300, 221])
        let noViewerSnapshot = WindowLayout.horizontalSnapshot(squeezedNoViewer, base: saved)
        XCTAssertEqual(noViewerSnapshot[.horizontalTerminalWidth], saved[.horizontalTerminalWidth],
                       "the flexible column is left to the solver")
        let draggedNoViewer = horizontalDrag(.horizontalListWidth, by: 10, from: noViewerSnapshot, shown: noViewer, in: bounds)
        XCTAssertEqual(WindowLayout.horizontalChanges(from: noViewerSnapshot, to: draggedNoViewer), [.horizontalListWidth])
        XCTAssertEqual(draggedNoViewer[.horizontalTerminalWidth], saved[.horizontalTerminalWidth])
        XCTAssertEqual(horizontalWidths(horizontalSolve(draggedNoViewer, shown: noViewer, in: bounds)), [240, 656, 310, 211])

        // Sidebar hidden: its saved width stays out of the snapshot's squeezed widths.
        let noSidebar = WindowLayoutTests.horizontalAll.subtracting([.sidebar])
        let squeezedNoSidebar = horizontalSolve(saved, shown: noSidebar, in: bounds)
        XCTAssertEqual(horizontalWidths(squeezedNoSidebar), [506, 274, 281, 356])
        let noSidebarSnapshot = WindowLayout.horizontalSnapshot(squeezedNoSidebar, base: saved)
        XCTAssertEqual(noSidebarSnapshot[.horizontalSidebarWidth], saved[.horizontalSidebarWidth])
        let draggedNoSidebar = horizontalDrag(.graphWidth, by: 10, from: noSidebarSnapshot, shown: noSidebar, in: bounds)
        XCTAssertEqual(WindowLayout.horizontalChanges(from: noSidebarSnapshot, to: draggedNoSidebar),
                       [.graphWidth, .horizontalListWidth])
        XCTAssertEqual(draggedNoSidebar[.horizontalSidebarWidth], saved[.horizontalSidebarWidth])
        XCTAssertEqual(horizontalWidths(horizontalSolve(draggedNoSidebar, shown: noSidebar, in: bounds)), [516, 264, 281, 356])

        var committed = saved
        for key in WindowLayout.horizontalChanges(from: noSidebarSnapshot, to: draggedNoSidebar) { committed[key] = draggedNoSidebar[key] }
        XCTAssertEqual(committed[.horizontalSidebarWidth], 240)
        XCTAssertEqual(committed[.horizontalTerminalWidth], 460)
        XCTAssertEqual(horizontalWidths(horizontalSolve(committed, shown: noSidebar, in: WindowLayoutTests.horizontalBounds)),
                       [516, 264, 2197, 460])
    }

    /// A single column left showing takes the whole workspace, with no line to drag.
    func testHorizontalWithOneColumnFillsTheWorkspace() {
        let bounds = WindowLayoutTests.horizontalBounds
        for region in WindowLayoutTests.horizontalAll {
            let solved = horizontalSolve(WindowLayout.Sizes(), shown: [region], in: bounds)
            XCTAssertEqual(solved.rects.count, 1)
            XCTAssertEqual(solved.rect(region), bounds)
            XCTAssertTrue(solved.dividers.isEmpty)
            XCTAssertEqual(solved.switchesHost, region)
            XCTAssertNil(WindowLayout.horizontalDrag(.graphWidth, by: 40, shown: [region], in: bounds, from: WindowLayout.Sizes()))
        }
    }

    /// A preview belongs to the plan, parts and workspace it was dragged in; any change stops it applying so an old
    /// drag can never override a layout made since.
    func testHorizontalPreviewStopsApplyingWhenTheLayoutContextChanges() {
        let all = WindowLayoutTests.horizontalAll
        let bounds = CGRect(x: 0, y: 0, width: 1420, height: 720)
        let preview = DragPreview(preset: .horizontal, shown: all, size: bounds.size, header: 39, sizes: .init())
        XCTAssertTrue(preview.matches(preset: .horizontal, shown: all, bounds: bounds, header: 39))
        XCTAssertFalse(preview.matches(preset: .standard, shown: all, bounds: bounds, header: 39))
        XCTAssertFalse(preview.matches(preset: .horizontal, shown: all.subtracting([.viewer]), bounds: bounds, header: 39))
        XCTAssertFalse(preview.matches(preset: .horizontal, shown: all,
                                       bounds: CGRect(x: 0, y: 0, width: 3440, height: 1440), header: 39))
        XCTAssertFalse(preview.matches(preset: .horizontal, shown: all, bounds: bounds, header: 40))
    }

    /// At 880 pt with all five columns, and with the viewer hidden, the layout button's host is the rightmost column
    /// and has room in the header; the columns still cover the whole workspace without collapsing.
    func testHorizontalLayoutButtonHostStaysOnScreenAt880() {
        let bounds = CGRect(x: 0, y: 0, width: 880, height: 520)
        let all = horizontalSolve(WindowLayout.Sizes(), in: bounds)
        XCTAssertEqual(horizontalWidths(all), [146, 205, 172, 207, 146])
        XCTAssertEqual(all.switchesHost, .viewer)
        XCTAssertEqual(all.topRight, .terminal)
        XCTAssertEqual(all.rect(.viewer)?.width, 207)

        let withoutViewer = horizontalSolve(WindowLayout.Sizes(), shown: WindowLayoutTests.horizontalAll.subtracting([.viewer]),
                                            in: bounds)
        XCTAssertEqual(horizontalWidths(withoutViewer), [191, 268, 225, 193])
        XCTAssertEqual(withoutViewer.switchesHost, .terminal)
        XCTAssertEqual(withoutViewer.topRight, .terminal)
        XCTAssertEqual(withoutViewer.rect(.terminal)?.width, 193)
    }

    /// A custom Git tree width takes part in the row and the columns around it take the remainder.
    func testHorizontalCustomGraphWidthAndOwnKeys() {
        var sizes = WindowLayout.Sizes()
        sizes[.graphWidth] = 900
        let solved = horizontalSolve(sizes)
        assertHorizontalCovers(solved)
        XCTAssertEqual(horizontalWidths(solved), [240, 900, 300, 1536, 460])
        XCTAssertEqual(WindowLayout.SizeKey.graphWidth.range.lower, 280)
        XCTAssertEqual(WindowLayout.SizeKey.graphWidth.defaultValue, 656)
        XCTAssertEqual(WindowLayout.SizeKey.graphWidth.range.upper, .infinity)
        // The old plans keep their own fixed upper limits.
        XCTAssertEqual(WindowLayout.SizeKey.sidebarWidth.range.upper, 480)
        XCTAssertEqual(WindowLayout.SizeKey.listWidth.range.upper, 620)
        // Last in the cards, with its terminals stacked as a column and the list not spread across the top.
        XCTAssertEqual(WindowLayout.Preset.allCases.last, .horizontal)
        XCTAssertEqual(WindowLayout.Preset.allCases.count, 7)
        XCTAssertTrue(WindowLayout.Preset.horizontal.terminalColumn)
        XCTAssertFalse(WindowLayout.Preset.horizontal.listAcross)
        XCTAssertTrue(WindowLayout.Preset.terminalRight.terminalColumn)
    }
}
