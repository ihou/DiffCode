import XCTest
@testable import DifKit

/// Preferences kept in the user defaults. The tests write to a defaults domain of their own, emptied before and after
/// each one, never to the test runner's.
final class SettingsTests: XCTestCase {
    private let suite = "DifTests.settings"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    /// The floor plan (#43) starts as the terminals were placed before there were plans (#38): full width is a plan
    /// of its own, and anything else, a first launch included, the standard one.
    @MainActor
    func testTheLayoutStartsWhereTheTerminalsWere() {
        XCTAssertEqual(Settings(defaults: defaults).layout, .standard, "a first launch")

        defaults.set("underDiff", forKey: "terminalPlacement")
        XCTAssertEqual(Settings(defaults: defaults).layout, .standard)

        defaults.set("fullWidth", forKey: "terminalPlacement")
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.layout, .terminalBottom)

        settings.layout = .terminalRight
        settings.save()
        XCTAssertNil(defaults.object(forKey: "terminalPlacement"), "the old key gives way to the plan")
        XCTAssertEqual(Settings(defaults: defaults).layout, .terminalRight)
    }

    /// What shows and how long each part is come back as they were left.
    @MainActor
    func testWhatShowsAndTheLengthsAreKept() {
        let settings = Settings(defaults: defaults)
        XCTAssertTrue(settings.sidebarVisible && settings.listVisible && settings.viewerVisible)
        XCTAssertEqual(settings.layoutSizes, WindowLayout.Sizes(), "every length starts at its default")

        settings.viewerVisible = false
        settings[size: .terminalWidth] = 640
        settings.save()
        let again = Settings(defaults: defaults)
        XCTAssertFalse(again.viewerVisible)
        XCTAssertTrue(again.sidebarVisible)
        XCTAssertEqual(again.terminalWidth, 640)
        XCTAssertEqual(again.layoutSizes[.terminalWidth], 640)
    }

    /// The horizontal plan's columns start from the sidebar, list and terminal preferences and then remember their
    /// own, without touching the other plans' lengths or their ranges (#233).
    @MainActor
    func testHorizontalWidthsAreIndependentAndStartFromTheOtherPlan() {
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.layoutSizes[.horizontalSidebarWidth], 240, "the sidebar's usual width")
        XCTAssertEqual(settings.layoutSizes[.graphWidth], 656, "the Git tree's usual column")
        XCTAssertEqual(settings.layoutSizes[.horizontalListWidth], 300)
        XCTAssertEqual(settings.layoutSizes[.horizontalTerminalWidth], 460)

        settings.sidebarWidth = 400
        settings.listWidth = 500
        settings.terminalWidth = 380
        settings.terminalHeight = 333
        settings.graphHeight = 222
        settings.save()
        let beforeHorizontal = Settings(defaults: defaults)
        XCTAssertEqual(beforeHorizontal.layoutSizes[.horizontalSidebarWidth], 400)
        XCTAssertEqual(beforeHorizontal.layoutSizes[.horizontalListWidth], 500)
        XCTAssertEqual(beforeHorizontal.layoutSizes[.horizontalTerminalWidth], 380)
        XCTAssertNil(defaults.object(forKey: "horizontalSidebarWidth"), "not dragged yet: no horizontal key is written")

        // Switching layout, solving at another size and showing or hiding parts must not write widths.
        beforeHorizontal.layout = .horizontal
        beforeHorizontal.sidebarVisible = false
        beforeHorizontal.terminalVisible = true
        let bounds = CGRect(x: 0, y: 0, width: 1420, height: 720)
        _ = WindowLayout.solve(.horizontal, shown: [.sidebar, .list, .viewer, .terminal], in: bounds,
                               sizes: beforeHorizontal.layoutSizes)
        beforeHorizontal.save()
        XCTAssertNil(defaults.object(forKey: "horizontalSidebarWidth"))
        XCTAssertNil(defaults.object(forKey: "graphWidth"))
        XCTAssertEqual(Settings(defaults: defaults).sidebarWidth, 400)

        // A manual drag writes the horizontal keys only: wider than the old plans' fixed limits, kept apart.
        beforeHorizontal[size: .horizontalSidebarWidth] = 520
        beforeHorizontal[size: .graphWidth] = 900
        beforeHorizontal[size: .horizontalListWidth] = 640
        beforeHorizontal[size: .horizontalTerminalWidth] = 700
        beforeHorizontal.save()
        let after = Settings(defaults: defaults)
        XCTAssertEqual(after.layout, .horizontal)
        XCTAssertEqual(after.layoutSizes[.horizontalSidebarWidth], 520)
        XCTAssertEqual(after.layoutSizes[.graphWidth], 900)
        XCTAssertEqual(after.layoutSizes[.horizontalListWidth], 640)
        XCTAssertEqual(after.layoutSizes[.horizontalTerminalWidth], 700)
        XCTAssertEqual(after.sidebarWidth, 400, "the other plans keep their own widths")
        XCTAssertEqual(after.listWidth, 500)
        XCTAssertEqual(after.terminalWidth, 380)
        XCTAssertEqual(after.terminalHeight, 333, "heights are untouched")
        XCTAssertEqual(after.graphHeight, 222)
        XCTAssertEqual(WindowLayout.SizeKey.sidebarWidth.range.upper, 480)
        XCTAssertEqual(WindowLayout.SizeKey.listWidth.range.upper, 620)
        XCTAssertEqual(WindowLayout.SizeKey.horizontalSidebarWidth.range.upper, .infinity)

        // Going back to an old plan lays it out at its own widths, and back to horizontal at its own.
        after.layout = .terminalRight
        let standard = WindowLayout.solve(.terminalRight, shown: [.sidebar, .list, .viewer, .terminal],
                                          in: CGRect(x: 0, y: 0, width: 3440, height: 1440), sizes: after.layoutSizes)
        XCTAssertEqual(standard.rect(.sidebar)?.width, 400)
        XCTAssertEqual(standard.rect(.list)?.width, 500)
        XCTAssertEqual(standard.rect(.terminal)?.width, 380)
        let horizontal = WindowLayout.solve(.horizontal, shown: [.sidebar, .graph, .list, .viewer, .terminal],
                                            in: CGRect(x: 0, y: 0, width: 3440, height: 1440), sizes: after.layoutSizes)
        XCTAssertEqual(horizontal.rect(.sidebar)?.width, 520)
        XCTAssertEqual(horizontal.rect(.graph)?.width, 900)
        XCTAssertEqual(horizontal.rect(.list)?.width, 640)
        XCTAssertEqual(horizontal.rect(.terminal)?.width, 700)
    }

    /// Old settings load unchanged: an unknown layout falls back, the experimental `customLayout` is left alone and
    /// missing horizontal keys take their defaults without a migration.
    @MainActor
    func testOldSettingsLoadAndUnknownValuesFallBack() {
        defaults.set("custom-layout-unknown", forKey: "layout")
        defaults.set(["panels": "anything"], forKey: "customLayout")
        defaults.set(321.0, forKey: "sidebarWidth")
        defaults.set(444.0, forKey: "terminalWidth")
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.layout, .standard)
        XCTAssertNil(settings.horizontalSidebarWidth)
        XCTAssertEqual(settings.layoutSizes[.horizontalSidebarWidth], 321)
        XCTAssertEqual(settings.layoutSizes[.horizontalTerminalWidth], 444)
        settings.layout = .horizontal
        settings.save()
        XCTAssertEqual(Settings(defaults: defaults).layout, .horizontal)
        XCTAssertNotNil(defaults.object(forKey: "customLayout"), "the experimental key is neither read nor removed")
        XCTAssertEqual(defaults.object(forKey: "sidebarWidth") as? Double, 321)
        XCTAssertEqual(defaults.object(forKey: "terminalWidth") as? Double, 444)
    }
}

/// Holding the scroll past the end of a diff to move to the next file is a setting, off until it is turned on.
@MainActor
final class ScrollIntoNextFileTests: XCTestCase {
    private let suite = "DifTests.scrollIntoNextFile"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeContainer() -> CodeScrollContainer {
        CodeScrollContainer(frame: NSRect(x: 0, y: 0, width: 500, height: 600))
    }

    /// A viewer on these settings with a container attached, as a window has.
    private func attachedViewer(_ settings: Settings) -> (viewer: ViewerModel, container: CodeScrollContainer) {
        let viewer = ViewerModel()
        viewer.settings = settings
        let container = makeContainer()
        viewer.attach(container)
        return (viewer, container)
    }

    func testTheSettingStartsOffAndIsKept() {
        let settings = Settings(defaults: defaults)
        XCTAssertFalse(settings.scrollIntoNextFile)
        settings.scrollIntoNextFile = true
        settings.save()
        XCTAssertTrue(Settings(defaults: defaults).scrollIntoNextFile)
        settings.scrollIntoNextFile = false
        settings.save()
        XCTAssertFalse(Settings(defaults: defaults).scrollIntoNextFile)
    }

    func testTheContainerGetsTheOverscrollOnlyWhileOn() {
        let (viewer, container) = attachedViewer(Settings(defaults: defaults))
        XCTAssertNil(container.onOverscroll, "off by default")

        viewer.setScrollIntoNextFile(true)
        XCTAssertNotNil(container.onOverscroll)
        XCTAssertTrue(Settings(defaults: defaults).scrollIntoNextFile, "saved")

        viewer.setScrollIntoNextFile(false)
        XCTAssertNil(container.onOverscroll)

        viewer.settings.scrollIntoNextFile = true
        let again = makeContainer()
        viewer.attach(again)
        XCTAssertNotNil(again.onOverscroll, "a container attached while on")
    }

    func testEveryViewerFollowsTheSettingChangedInAnother() {
        let settings = Settings(defaults: defaults)
        let (first, firstContainer) = attachedViewer(settings)
        let (second, secondContainer) = attachedViewer(settings)

        first.setScrollIntoNextFile(true)
        XCTAssertNotNil(firstContainer.onOverscroll)
        XCTAssertNotNil(secondContainer.onOverscroll)

        second.setScrollIntoNextFile(false)
        XCTAssertNil(firstContainer.onOverscroll)
        XCTAssertNil(secondContainer.onOverscroll)
    }
}
