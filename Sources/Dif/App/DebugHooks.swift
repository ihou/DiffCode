#if DEBUG || DIF_HOOKS
import AppKit

/// Developer-only automation, driven by environment variables. Compiled into debug builds
/// (and release builds made with `-Xswiftc -DDIF_HOOKS`); the shipping app does not contain it.
///
///     DIF_ACTIONS="split;select:src/Main.kt;key:f7"   run UI actions after launch (see `perform`)
///     DIF_SNAPSHOT=/path/out.png                      write the window to a PNG and quit
///     DIF_SNAPSHOT_SCREEN=1                           …as composited on screen rather than re-rendered
///     DIF_BENCH=1                                     print scroll timings and quit
///     DIF_SIZE=1400x860  DIF_DELAY=1.2                window size / seconds before the first action
///     DIF_THEMES_DIR=/path/themes                     the themes folder, instead of the real one
///     DIF_BEHIND=1                                    the window stays behind all others and takes no key: a test run
///                                                     does not get in the way of whoever is at the computer
/// Where in its window a synthesized event happened; a CoreGraphics call with no public header, for test runs only.
@_silgen_name("CGEventSetWindowLocation")
private func CGEventSetWindowLocation(_ event: CGEvent, _ location: CGPoint)

/// Holds a one-shot notification observer so its own handler can remove it.
/// Scroll events sent one after another, and the gaps between the frames drawn while they come.
@MainActor
private final class WheelBurst: NSObject {
    private static var running: WheelBurst?
    private var link: CADisplayLink?
    private var frames: [CFTimeInterval] = []
    private var timer: Timer?
    private var started = CACurrentMediaTime()
    private var count = 0

    static func start(window: NSWindow, content: NSView, x: Double, y: Double, count: Int, points: Double) {
        let burst = WheelBurst()
        running = burst
        let link = content.displayLink(target: burst, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        burst.link = link
        burst.count = count
        let base = content.convert(NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y), to: nil)
        var sent = 0
        let timer = Timer(timeInterval: 0.016, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard sent < count else {
                    burst.timer?.invalidate()
                    burst.finish()
                    return
                }
                sent += 1
                // Down for the first half, back up for the second.
                let amount = sent <= count / 2 ? -points : points
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                       wheel1: Int32(amount), wheel2: 0, wheel3: 0) else { return }
                if let field = CGEventField(rawValue: 51) { cg.setIntegerValueField(field, value: Int64(window.windowNumber)) }
                CGEventSetWindowLocation(cg, CGPoint(x: base.x, y: window.frame.height - base.y))
                if let event = NSEvent(cgEvent: cg) { NSApp.postEvent(event, atStart: false) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        burst.timer = timer
    }

    @objc private func frame(_ link: CADisplayLink) { frames.append(link.timestamp) }

    private func finish() {
        link?.invalidate()
        let gaps = zip(frames.dropFirst(), frames).map { ($0 - $1) * 1000 }.sorted()
        let mean = gaps.reduce(0, +) / Double(max(1, gaps.count))
        let long = gaps.filter { $0 > 25 }.count
        let elapsed = CACurrentMediaTime() - started
        FileHandle.standardError.write(Data(String(format: "wheelburst events=%d took=%.2fs (%.1fms each) frames=%d mean=%.1fms p95=%.1fms max=%.1fms over25ms=%d\n",
            count, elapsed, elapsed * 1000 / Double(max(1, count)), frames.count, mean,
            gaps.isEmpty ? 0 : gaps[Int(Double(gaps.count) * 0.95)], gaps.last ?? 0, long).utf8))
        Self.running = nil
    }
}

private final class MenuObserver: @unchecked Sendable {
    var token: NSObjectProtocol?
}

private enum StoreLayoutDebug {
    /// The workspace's bounds in layout points, set once the window has laid out; a fallback for hooks that run first.
    @MainActor
    static func bounds(_ store: AppStore) -> CGRect {
        if store.layoutBounds.width > 1, store.layoutBounds.height > 1 { return store.layoutBounds }
        let content = store.window?.contentView?.bounds ?? .zero
        let bounds = CGRect(x: 0, y: 0, width: max(0, content.width - store.railWidth),
                            height: max(0, content.height - store.tabsHeight))
        store.setLayoutBounds(bounds)
        return bounds
    }
}

@MainActor
enum DebugHooks {
    /// The window later actions act on, once `inwindow:` picked one of a folder's; nil is the main window.
    private static var target: AppStore?
    /// `DIF_BEHIND`.
    static let staysBehind = ProcessInfo.processInfo.environment["DIF_BEHIND"] != nil

    static func run(store: AppStore, window: NSWindow) {
        let env = ProcessInfo.processInfo.environment
        let actions = (env["DIF_ACTIONS"] ?? "").split(separator: ";").map(String.init)
        let snapshot = env["DIF_SNAPSHOT"]
        let bench = env["DIF_BENCH"] != nil
        guard !actions.isEmpty || snapshot != nil || bench else { return }
        if let size = env["DIF_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            window.setContentSize(NSSize(width: size[0], height: size[1]))
            window.center()
        }

        let delay = Double(env["DIF_DELAY"] ?? "") ?? 1.2
        // Space actions from the previous one, not from launch. Long, coalesced deadlines can otherwise
        // send a modifier release before the preceding mouse-down has even reached the window.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            for action in actions {
                perform(action, store: target ?? store)
                try? await Task.sleep(for: .milliseconds(600))
            }
            if bench {
                benchmark(store: store)
                try? await Task.sleep(for: .seconds(4))
            }
            if let snapshot {
                try? await Task.sleep(for: .milliseconds(600))
                write(window: target?.window ?? window, to: snapshot)
                target?.terminals.terminateAll()
                store.terminals.terminateAll() // so the "still running" confirmation does not hold up an unattended run
                // Nor may a question an action left open (a quit waiting on one would never finish).
                if store.dialog != nil { store.answerDialog(confirmed: false) }
                if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
                // Changes that could not be saved would ask too; a test run's copies are thrown away anyway.
                (NSApp.delegate as? AppDelegate)?.quitConfirmed = true
                NSApp.terminate(nil)
            } else if bench {
                store.terminals.terminateAll()
                NSApp.terminate(nil)
            }
        }
    }

    /// The wait of AppKit's tooltip manager and of the first view's dynamic one (SwiftUI's `.help`), in seconds.
    private static func tooltipDelays(in content: NSView?) -> String {
        func double(_ object: NSObject, _ name: String) -> String {
            guard let ivar = class_getInstanceVariable(object_getClass(object), name),
                  ivar_getTypeEncoding(ivar).map({ String(cString: $0) }) == "d" else { return "?" }
            return "\(UnsafeRawPointer(Unmanaged.passUnretained(object).toOpaque()).advanced(by: ivar_getOffset(ivar)).load(as: Double.self))"
        }
        var parts: [String] = []
        if let manager = (NSClassFromString("NSToolTipManager") as? NSObject.Type)?
            .perform(NSSelectorFromString("sharedToolTipManager"))?.takeUnretainedValue() as? NSObject {
            parts.append("appkit=\(double(manager, "_toolTipDelay"))")
        }
        func find(_ view: NSView) -> NSObject? {
            if let owner = view.trackingAreas.compactMap({ $0.owner as? NSObject })
                .first(where: { String(describing: type(of: $0)).contains("Tooltip") }) { return owner }
            return view.subviews.lazy.compactMap(find).first
        }
        if let content, let dynamic = find(content) { parts.append("help=\(double(dynamic, "_displayToolTipDelay"))") }
        return parts.joined(separator: " ")
    }

    /// "x,y" in window points from the top-left: a pointer move handed to the owners of the tracking areas under it.
    private static func hover(_ argument: String, store: AppStore) -> [String] {
        guard let window = store.window, let content = window.contentView else { return [] }
        let xy = argument.split(separator: ",").compactMap { Double($0) }
        guard xy.count == 2 else { return [] }
        let location = NSPoint(x: xy[0], y: content.bounds.height - xy[1])
        let now = ProcessInfo.processInfo.systemUptime
        guard let moved = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [], timestamp: now,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 0, pressure: 0) else { return [] }
        var lines: [String] = ["key=\(window.isKeyWindow) active=\(NSApp.isActive)"]
        // From the window's frame view: the title bar's own views (the project tabs) are outside the content view.
        let root = content.superview ?? content
        var view = root.hitTest(root.superview?.convert(location, from: nil) ?? location)
        while let current = view {
            for area in current.trackingAreas {
                let inside = area.rect.contains(current.convert(location, from: nil)) || area.options.contains(.inVisibleRect)
                let owner = area.owner.map { String(describing: type(of: $0)).prefix(30).description } ?? "-"
                lines.append("area opts=\(area.options.rawValue) owner=\(owner) inside=\(inside)")
                guard inside, let responder = area.owner as? NSResponder else { continue }
                if area.options.contains(.mouseEnteredAndExited),
                   let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: location, modifierFlags: [], timestamp: now,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                      trackingNumber: 0, userData: nil) {
                    responder.mouseEntered(with: enter)
                }
                if area.options.contains(.mouseMoved) { responder.mouseMoved(with: moved) }
            }
            if current === root { break }
            view = current.superview
        }
        return lines
    }

    /// The middle of the Git graph's label `name`, in window points from the top-left.
    private static func chipPoint(_ name: String, in content: NSView) -> CGPoint? {
        func find(_ view: NSView) -> CGPoint? {
            if let lanes = view as? GraphLanes.LanesView,
               let chip = lanes.chips.first(where: { $0.labels.count == 1 && $0.labels[0].name == name }) {
                let point = lanes.convert(CGPoint(x: chip.frame.midX, y: chip.frame.midY), to: content)
                return CGPoint(x: point.x, y: content.isFlipped ? point.y : content.bounds.height - point.y)
            }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(content)
    }

    private static func pasteText(_ argument: String, store: AppStore) {
        let halves = argument.split(separator: "|", maxSplits: 1).map(String.init)
        guard halves.count == 2, let canvas = store.viewer.container?.canvas,
              let text = try? String(contentsOfFile: halves[1], encoding: .utf8) else { return }
        let board = NSPasteboard(name: NSPasteboard.Name("app.dif.tests"))
        board.clearContents()
        board.setString(text, forType: .string)
        canvas.pasteboard = board
        canvas.takeSide(halves[0] == "left" ? .left : .right)
        let revision = store.viewer.diffRevision
        let started = CACurrentMediaTime()
        canvas.paste(nil)
        canvas.flush()
        CATransaction.flush()
        let pasted = CACurrentMediaTime()
        // The gaps between the ticks of a quick timer are what the main thread was busy with.
        var last = pasted, longest = 0.0
        let timer = Timer(timeInterval: 0.002, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = CACurrentMediaTime()
                longest = max(longest, now - last)
                last = now
                let compared = store.viewer.diffRevision > revision
                guard compared || now - pasted > 5 else { return }
                pasteTimer?.invalidate()
                pasteTimer = nil
                FileHandle.standardError.write(Data(String(format: "textpaste %@: paste %.1f ms, longest hold-up after it %.1f ms, %@ after %.0f ms\n",
                    halves[0], (pasted - started) * 1000, longest * 1000, compared ? "compared" : "NOT compared", (now - started) * 1000).utf8))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pasteTimer = timer
    }

    private static var pasteTimer: Timer?

    /// "stalls:40": from here on, each time the main thread was busy for that many milliseconds or longer, how long and
    /// after which action.
    private static func reportStalls(over least: Double) {
        let began = CACurrentMediaTime()
        var last = began
        stallTimer?.invalidate()
        let timer = Timer(timeInterval: 0.002, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = CACurrentMediaTime()
                if (now - last) * 1000 >= least {
                    FileHandle.standardError.write(Data(String(format: "stall %.0f ms at %.2f s after %@\n",
                                                               (now - last) * 1000, now - began, lastAction).utf8))
                }
                last = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        stallTimer = timer
    }

    private static var stallTimer: Timer?
    private static var lastAction = ""

    private static func perform(_ action: String, store: AppStore) {
        let parts = action.split(separator: ":", maxSplits: 1).map(String.init)
        let argument = parts.count > 1 ? parts[1] : ""
        if stallTimer != nil { lastAction = action }
        switch parts[0] {
        case "unified": if !store.settings.unified { store.viewer.toggleUnified() }
        case "split": if store.settings.unified { store.viewer.toggleUnified() }
        case "light": store.settings.appearance = .light; store.settings.applyAppearance()
        case "dark": store.settings.appearance = .dark; store.settings.applyAppearance()
        case "lightscheme": store.settings.chooseScheme(argument, dark: false)
        case "darkscheme": store.settings.chooseScheme(argument, dark: true)
        case "scheme":
            // "scheme:dracula" / "scheme:custom:Mine", as Settings keeps them.
            store.settings.chooseScheme(argument)
        case "importtheme":
            // "importtheme:/path/theme.json", as if picked by Import Theme… (DIF_THEMES_DIR keeps it out of the real folder).
            store.importTheme(from: URL(fileURLWithPath: argument))
        case "exporttheme":
            store.exportTheme(to: URL(fileURLWithPath: argument))
        case "log": store.setTab(.log)
        case "changes": store.setTab(.changes)
        case "folderwindow":
            // "folderwindow:/path": as `diffcode /path` opens it (#27).
            (NSApp.delegate as? AppDelegate)?.openFolderWindow(URL(fileURLWithPath: argument))
        case "comparetext":
            // File ▸ Compare Text… (#135); `inwindow:1` then takes later actions to its window.
            store.presentTextComparison()
        case "comparefiles":
            // "comparefiles:/a|me@server:/b": as `diffcode a b` opens them (#198); without an argument, File ▸ Compare
            // Files… `inwindow:1` then takes later actions to the window.
            let sides = argument.components(separatedBy: "|")
            if sides.count == 2, let pair = ComparedFiles.pair(sides[0], sides[1]) { store.compareFiles(pair[0], pair[1]) } else { store.presentFileComparison() }
        case "comparefolders":
            // "comparefolders:/a|/b": File ▸ Compare Folders… with both picked (#146); `inwindow:1` then takes later actions
            // to its window. Without an argument the window stays empty.
            let compared = (NSApp.delegate as? AppDelegate)?.openFolderComparison()
            let picked = argument.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
            if picked.count > 0 { compared?.setComparedFolder(picked[0], .left) }
            if picked.count > 1 { compared?.setComparedFolder(picked[1], .right) }
        case "codexturns":
            // "codexturns:path": the file menu's Codex Edit History (#206) for a file of the current project; `inwindow:1` then
            // takes later actions to its window.
            if let project = store.currentProject { (NSApp.delegate as? AppDelegate)?.openCodexTurns(root: project.url, path: argument) }
        case "codexpick":
            // "codexpick:1": the second turn of the list, as a click on it.
            if let turns = store.codexTurns?.turns, let index = Int(argument), turns.indices.contains(index) { store.pickCodexTurn(turns[index].id) }
        case "codexstate":
            let model = store.codexTurns
            let turns = model?.turns.map { "\($0.id) +\($0.comparison.additions) -\($0.comparison.deletions) \($0.title.prefix(40))" } ?? []
            FileHandle.standardError.write(Data("""
                codex: used=\(store.currentProject?.usesCodex ?? false) looking=\(model?.isLooking ?? false) picked=\(model?.selectedID ?? "-") \
                turns=[\(turns.joined(separator: " | "))] viewer=\(describeViewer(store))\n
                """.utf8))
        case "folderpick":
            // "folderpick:path": the file's row, as a click on it.
            store.folders?.selectedID = ChangeRow.fileID(argument)
        case "folderpicks":
            // "folderpicks:path|path": several rows, as ⌘-clicks on them.
            let ids = argument.split(separator: "|").map { ChangeRow.fileID(String($0)) }
            store.folders?.select(ids.first)
            store.folders?.pickedIDs = Set(ids)
        case "overwrite":
            // "overwrite:right": the menu's Replace Right with Left… for the rows picked, or of two files (#201).
            let to: Side = argument == "left" ? .left : .right
            if let folders = store.folders {
                let menu = NSMenu()
                store.addOverwriteItems(to: menu, folders.files(under: folders.selectedID ?? ""))
                if let item = menu.items.first(where: { $0.title.contains(to == .right ? L("Right with", "覆盖右侧") : L("Left with", "覆盖左侧")) || menu.items.count == 1 }) {
                    _ = item.target?.perform(item.action, with: item)
                }
            } else {
                store.askToOverwriteFile(to)
            }
        case "overwritestop": store.stopOverwriting()
        case "folderignored": store.toggleIgnoredInFolders()
        case "folderstate":
            let folders = store.folders, outcome = folders?.outcome
            FileHandle.standardError.write(Data("""
                folders: comparing=\(folders?.isComparing ?? false) changes=\(outcome?.changes.count ?? -1) same=\(outcome?.same ?? -1) \
                ignored=\(outcome?.ignored ?? -1) picked=\(folders?.selectedID ?? "-") hunks=\(store.viewer.hunkCount) \
                titles=\(store.viewer.document?.leftTitle ?? "-")|\(store.viewer.document?.rightTitle ?? "-")\n
                """.utf8))
        case "textload":
            // "textload:left|/path": a file dropped on that side.
            let halves = argument.split(separator: "|", maxSplits: 1).map(String.init)
            if halves.count == 2 { store.readTexts([(URL(fileURLWithPath: halves[1]), halves[0] == "left" ? .left : .right)]) }
        case "textreread": store.readWrittenTexts()
        case "textpaste":
            // "textpaste:left|/path": what the file holds, pasted into that side from a pasteboard of the tests' own;
            // prints how long the window was held up and when the differences were there.
            pasteText(argument, store: store)
        case "textswap": store.swapTexts()
        case "textclear": store.clearTexts()
        case "textstate":
            let viewer = store.viewer, doc = viewer.document, canvas = viewer.container?.canvas
            FileHandle.standardError.write(Data("""
                texts: titles=\(viewer.textTitles) lines=\(doc?.left.lines.count ?? 0),\(doc?.right.lines.count ?? 0) \
                hunks=\(viewer.hunkCount) focused=\(viewer.focusedHunk.map(String.init) ?? "-") side=\(canvas?.editSide == .left ? "left" : "right") \
                caret=\(canvas?.editSelection.map { "\($0.head.row + 1):\($0.head.column)" } ?? "-") note=\(doc?.note ?? "-") \
                key=\(store.window?.isKeyWindow == true) responder=\(store.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "-") toast=\(store.toast ?? "-")

                """.utf8))
        case "openurl":
            // "openurl:diffcode://open/<id>": a link, as the `diffcode` command hands one over.
            if let url = URL(string: argument) { (NSApp.delegate as? AppDelegate)?.application(NSApp, open: [url]) }
        case "given":
            // "given:/a|/b": files and folders dropped on the window.
            store.takeDropped(argument.split(separator: "|").map { URL(fileURLWithPath: String($0)) })
        case "showinproject": store.showInProject()
        case "winsize":
            // "winsize:560x400": the window made that large, as by its corner.
            let size = argument.split(separator: "x").compactMap { Double($0) }
            if size.count == 2 { store.window?.setContentSize(NSSize(width: size[0], height: size[1])) }
        case "service":
            // "service:/path": Finder's Services ▸ Open in DiffCode on that folder.
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("DiffCodeTest-\(UUID().uuidString)"))
            pasteboard.clearContents()
            pasteboard.writeObjects([URL(fileURLWithPath: argument) as NSURL])
            var error: NSString?
            (NSApp.delegate as? AppDelegate)?.openInDiffCode(pasteboard, userData: nil, error: &error)
            pasteboard.releaseGlobally()
        case "inwindow":
            // "inwindow:1": later actions act on the first window of a folder; "inwindow:0", on the main window.
            let windows = (NSApp.delegate as? AppDelegate)?.folderWindowsForTesting ?? []
            let index = Int(argument) ?? 0
            target = index >= 1 && index <= windows.count ? windows[index - 1].store : nil
        case "closewindow":
            // "closewindow:1": the first window of a folder, as its close button closes it.
            let windows = (NSApp.delegate as? AppDelegate)?.folderWindowsForTesting ?? []
            if let index = Int(argument), index >= 1, index <= windows.count { windows[index - 1].window.performClose(nil) }
        case "mainwindow": (NSApp.delegate as? AppDelegate)?.showMainWindow()
        case "windowstate":
            // Every window: its title, whether it is in front or out of sight, and the projects it lists.
            let delegate = NSApp.delegate as? AppDelegate
            var lines = ["windows: \((delegate?.folderWindowsForTesting.count ?? 0) + 1)"]
            let all = [(delegate?.mainStoreForTesting.window, delegate?.mainStoreForTesting)] + (delegate?.folderWindowsForTesting ?? []).map { ($0.window, $0.store) }
            for (window, owner) in all {
                guard let window, let owner else { continue }
                let state = window.isKeyWindow ? "key" : window.isVisible ? "visible" : "hidden"
                let projects = owner.projects.map(\.name).joined(separator: ",")
                lines.append("  \(window.title) [\(state)] single=\(owner.single?.identity ?? "-") file=\(owner.singleFile?.url.path ?? "-") projects=\(projects) selected=\(owner.currentProject?.name ?? "-")")
            }
            print(lines.joined(separator: "\n"))
        case "project":
            if let project = store.projects.first(where: { $0.name == argument }) { store.select(project) }
        case "next": store.viewer.stepDifference(1)
        case "nextfile": store.stepFile(1)
        case "open": if let project = store.currentProject { store.openFile(in: project, path: argument, line: nil) }
        case "select":
            // "select:+a.txt" picks the staged row of the staging-area mode (#35).
            if let project = store.currentProject {
                project.selectedChangeID = stagingRowID(argument, in: project)
                store.changeSelectionChanged(project)
            }
        case "pick":
            // "pick:a.txt": a click on the row in the Changes list, as the list reports it (#120).
            if let project = store.currentProject {
                project.selectedChangeID = stagingRowID(argument, in: project)
                store.pickedInChanges(project)
                store.changeSelectionChanged(project)
            }
        case "dblclick":
            // "dblclick:a.txt": a double-click on the row in the Changes list: its tab is kept open (#120).
            if let project = store.currentProject {
                project.selectedChangeID = stagingRowID(argument, in: project)
                store.pickedInChanges(project)
                store.changeSelectionChanged(project)
                store.pinPreview()
                store.focusViewer()
            }
        case "treedbl":
            // "treedbl:src/a.txt": a double-click on the file tree's row; the app chosen for it in Settings wins (#104).
            if let project = store.currentProject {
                for directory in FileTree.ancestors(of: argument) { project.treeExpanded.insert(directory) }
                store.openFromTree(argument, in: project, keep: true)
            }
        case "pin": store.pinPreview()
        case "vtab", "vclose", "vpin", "vunpin", "vcloseothers", "vcloseright":
            // "vtab:2": the third tab of the viewer clicked; "vclose:0" its × (#120).
            if let project = store.currentProject, let index = Int(argument), project.viewerTabs.indices.contains(index) {
                let id = project.viewerTabs[index].id
                switch parts[0] {
                case "vtab": store.activateTab(id, in: project)
                case "vclose": store.closeTab(id, in: project)
                case "vpin": store.pinTab(id, in: project)
                case "vunpin": store.unpinTab(id, in: project)
                case "vcloseothers": store.closeOtherTabs(id, in: project)
                default: store.closeTabsToTheRight(id, in: project)
                }
            }
        case "vcloseall": if let project = store.currentProject { store.closeAllTabs(in: project) }
        case "vnext": store.stepTab(1)
        case "vprev": store.stepTab(-1)
        case "vtabs":
            // The viewer's tabs: "*" the one on screen, "~" the preview tab, then what the viewer shows.
            if let project = store.currentProject {
                let tabs = project.viewerTabs.map { tab in
                    (tab.id == project.activeTabID ? "*" : "") + (tab.pinned ? "" : "~") + tab.request.path
                        + (tab.commit.map { "@" + $0.prefix(7) } ?? "")
                }
                FileHandle.standardError.write(Data(("vtabs: [\(tabs.joined(separator: ", "))] follows=\(project.followsList) "
                    + "viewer=\(store.viewer.request?.path ?? "-") selected=\(project.selectedChangeID ?? "-") tree=\(project.treeSelectedID ?? "-")\n").utf8))
            }
        case "staging": store.setStagingArea(argument != "off") // "staging:on|off" (#35)
        case "tick":
            // "tick:a.txt" or "tick:+a.txt": clicks a file's tick in the Changes list.
            if let project = store.currentProject, let change = project.changes.first(where: { ChangeRow.fileID($0) == stagingRowID(argument, in: project) }) {
                project.setIncluded(project.inclusion(change) != .on, [change])
            }
        case "changerows":
            // The Changes list's rows with their ticks: "[x]", "[ ]", "[-]".
            if let project = store.currentProject {
                let rows = ChangeTree.rows(changes: project.changes, flat: store.settings.flatList, collapsed: project.collapsed,
                                           filter: project.fileFilter, splitUnversioned: true)
                let text = rows.map { row -> String in
                    let indent = String(repeating: "  ", count: row.depth)
                    switch row.kind {
                    case .group(let title, let count): return "\(indent)# \(title) (\(count))"
                    case .directory(let name, _): return "\(indent)\(name)/"
                    case .repository(let title, _, _): return "\(indent)@ \(title)"
                    case .file(let change):
                        let tick: String
                        switch project.inclusion(change) { case .on: tick = "[x]"; case .off: tick = "[ ]"; case .mixed: tick = "[-]" }
                        return "\(indent)\(tick) \(change.path) \(change.kind) +\(change.additions ?? 0)-\(change.deletions ?? 0)"
                    }
                }
                let status = project.status
                FileHandle.standardError.write(Data("""
                    change rows (staging=\(project.isStaging) ahead=\(status.ahead) behind=\(status.behind) upstream=\(status.upstream ?? "-")):
                    \(text.joined(separator: "\n"))

                    """.utf8))
            }
        case "multi":
            // "multi:a.kt,b.kt" selects several rows of the Changes list; an id with a colon ("g:unversioned") is used as is.
            if let project = store.currentProject {
                let ids = argument.split(separator: ",").map { $0.contains(":") ? String($0) : ChangeRow.fileID(String($0)) }
                project.selectedChangeIDs = Set(ids)
                project.selectedChangeID = ids.last
            }
        case "rollback", "askrollback":
            // The selection, or the named file. "ask…" shows the confirmation instead of going ahead.
            if let project = store.currentProject {
                let targets = argument.isEmpty ? store.selectedChanges(in: project) : project.changes.filter { $0.path == argument }
                store.rollback(targets, in: project, confirm: parts[0] == "askrollback")
            }
        case "trash", "asktrash":
            if let project = store.currentProject {
                let targets = argument.isEmpty ? store.selectedChanges(in: project) : project.changes.filter { $0.path == argument }
                store.delete(targets, in: project, confirm: parts[0] == "asktrash")
            }
        case "treerename", "treedelete", "treemove":
            // #81: "treerename:src/a.js" and "treedelete:src" ask as the tree's menu does; "treemove:src/a.js|lib/a.js"
            // moves straight away, as a drop does. A path the listing has no file at is taken for a folder.
            guard let project = store.currentProject else { break }
            let halves = argument.split(separator: "|", maxSplits: 1).map(String.init)
            let isDirectory = !(project.treeIndex?.paths.contains(halves[0]) ?? true)
            switch parts[0] {
            case "treerename": store.rename(halves[0], isDirectory: isDirectory, in: project)
            case "treedelete": store.deleteFromTree([TreeRow(id: argument, path: halves[0], name: halves[0], depth: 0, isDirectory: isDirectory)], in: project)
            default: if halves.count == 2 { store.move([TreeMove(path: halves[0], destination: halves[1], isDirectory: isDirectory)], in: project) }
            }
        case "treestate":
            if let project = store.currentProject {
                let line = "tree: selected=\(project.treeSelectedID ?? "-") picked=\(project.treeSelectedIDs.sorted()) key=\(store.window?.isKeyWindow ?? false) browsed=\(project.browsedPath ?? "-") expanded=\(project.treeExpanded.sorted()) "
                    + "changes=\(project.changes.map { "\($0.kind.letter) \($0.oldPath.map { $0 + "→" } ?? "")\($0.path)" }) toast=\(store.toast ?? "-")\n"
                FileHandle.standardError.write(Data(line.utf8))
            }
        case "reverthunk":
            store.rollbackHunk(Int(argument) ?? 0)
        case "committick":
            // "committick:2": clicks the commit tick of change 2 of the file on screen.
            store.toggleCommitHunk(Int(argument) ?? 0)
        case "commitlines":
            // "commitlines:include" or "commitlines:exclude": the selected lines, as the viewer's menu does.
            store.setSelectedLines(included: argument == "include")
        case "commitstate":
            // What of the file on screen goes into the next commit, and what its ticks show.
            guard let project = store.currentProject else { break }
            let change = store.viewerChange(in: project)
            let excluded = change.flatMap { project.excludedLines[$0.path] } ?? []
            let removed = excluded.filter(\.removed).map(\.line).sorted(), added = excluded.filter { !$0.removed }.map(\.line).sorted()
            let ticks = store.viewer.container?.canvas.commitTicks
            let rows = project.changes.map { "\($0.name)=\(project.inclusion($0))" }.joined(separator: ",")
            FileHandle.standardError.write(Data("commitstate: file=\(change?.path ?? "-") pickable=\(store.pickableChange(in: project) != nil) ticks=\(ticks == nil ? "none" : (ticks!.included ? "included" : "unticked")) removed=\(removed) added=\(added) hunks=[\(store.viewer.container?.canvas.visibleTickStates ?? "")] rows=\(rows) sel=\(store.viewer.container?.canvas.selection.map { "\($0.lower.row)-\($0.upper.row)" } ?? "-") lines=\(store.viewer.container?.canvas.selectedSourceLines().map { "\($0.side == .left ? "L" : "R")\($0.line)" } ?? [])\n".utf8))
        case "viewermenu":
            // "viewermenu" prints the viewer's right-click menu; "viewermenu:<hunk>" as if over that change;
            // "viewermenu:<hunk>|<title prefix>" runs that item.
            let pieces = argument.split(separator: "|", maxSplits: 1).map(String.init)
            store.viewer.container?.canvas.noteContextHunk(pieces.first.flatMap { Int($0) })
            guard let menu = store.viewerContextMenu() else { break }
            if pieces.count == 2 {
                if let item = menu.items.first(where: { $0.title.hasPrefix(pieces[1]) }), let action = item.action {
                    NSApp.sendAction(action, to: item.target, from: item)
                } else {
                    FileHandle.standardError.write(Data("viewermenu: no item \(pieces[1])\n".utf8))
                }
            } else {
                FileHandle.standardError.write(Data("viewermenu: \(menu.items.map { $0.isSeparatorItem ? "—" : $0.title })\n".utf8))
            }
        case "annomenu":
            // "annomenu:<line>" prints the Annotate column's menu (#119) for that line (1-based), with "(off)" after the
            // items that cannot be used; "annomenu:<line>|<title prefix>" runs that item.
            let pieces = argument.split(separator: "|", maxSplits: 1).map(String.init)
            guard let canvas = store.viewer.container?.canvas else { break }
            canvas.noteContextAnnotation(line: pieces.first.flatMap { Int($0) }.map { $0 - 1 })
            guard let menu = store.viewerContextMenu() else { break }
            if pieces.count == 2 {
                if let item = menu.items.first(where: { $0.title.hasPrefix(pieces[1]) }), let action = item.action {
                    if (item as? ClosureMenuItem)?.validateMenuItem(item) == false {
                        FileHandle.standardError.write(Data("annomenu: \(item.title) is off\n".utf8))
                    } else {
                        NSApp.sendAction(action, to: item.target, from: item)
                    }
                } else {
                    FileHandle.standardError.write(Data("annomenu: no item \(pieces[1])\n".utf8))
                }
            } else {
                let titles = menu.items.map { item -> String in
                    if item.isSeparatorItem { return "—" }
                    return (item as? ClosureMenuItem)?.validateMenuItem(item) == false ? item.title + " (off)" : item.title
                }
                FileHandle.standardError.write(Data("annomenu: \(titles)\n".utf8))
            }
        case "copychange":
            // "copychange:<hunk>": Copy This Change (#115), onto a pasteboard of the test's own, not the user's; printed.
            let board = NSPasteboard(name: NSPasteboard.Name("app.dif.tests.copychange"))
            let copied = store.copyChange(Int(argument) ?? 0, to: board)
            let text = board.string(forType: .string) ?? "-"
            board.releaseGlobally()
            FileHandle.standardError.write(Data("copychange: copied=\(copied) toast=\(store.toast ?? "-")\n\(text)<<end\n".utf8))
        case "treecopy":
            // "treecopy:path": ⌘C on that row, onto a pasteboard of the test's own; prints what a pasting app would get.
            guard let project = store.currentProject, let row = project.treeRows().first(where: { $0.path == argument }) else { break }
            let board = NSPasteboard(name: NSPasteboard.Name("app.dif.tests.treecopy"))
            store.copyFiles(FileTree.outermost(FileTree.targets(row, picked: project.treeSelectedIDs, in: project.treeRows())).map(\.path), in: project, to: board)
            let urls = (board.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? []
            FileHandle.standardError.write(Data("treecopy: files=\(urls.map(\.lastPathComponent)) toast=\(store.toast ?? "-")\n".utf8))
            board.releaseGlobally()
        case "undo":
            store.undoEdit()
        case "find":
            store.showFindInPath()
            store.finder.query = argument
            store.finder.search()
        case "findstate":
            // The project on screen, and the projects the Find in Files results come from.
            let owners = Set(store.finder.hits.map(\.projectID)).compactMap { store.project($0)?.name }.sorted()
            FileHandle.standardError.write(Data(("findstate: current=\(store.currentProject?.name ?? "-") popup=\(String(describing: store.popup)) "
                + "query=\(store.finder.query) hits=\(store.finder.hits.count) from=\(owners.joined(separator: ","))\n").utf8))
        case "quick":
            store.showQuickOpen(.files)
            store.quickOpen.query = argument
            store.quickOpen.update()
        case "everywhere":
            store.showQuickOpen(.all)
            store.quickOpen.query = argument
            store.quickOpen.update()
        case "actions": store.showQuickOpen(.actions)
        case "keymap": store.present(.keymap)
        case "settings": store.present(.settings)
        case "keymaprecord":
            // "keymaprecord:<command id>": as a click on that line of the keymap (#74).
            store.shortcutRecorder.start(argument, in: store)
        case "keymapstate":
            let keys = ["nav.file", "nav.line", "view.wrap", "git.commit"].map { "\($0)=\(store.shortcutLabel($0))" }
            let recording = store.shortcutRecorder.commandID ?? "-"
            FileHandle.standardError.write(Data("keymap: recording=\(recording) mine=\(store.settings.shortcuts.sorted { $0.key < $1.key }) \(keys.joined(separator: " ")) toast=\(store.toast ?? "-")\n".utf8))
        // "settingssection:git": Settings opened at that group (general, themes, fonts, viewer, git, tools).
        case "settingssection":
            SettingsView.lastSection = SettingsView.Section(rawValue: argument) ?? .general
            store.present(.settings)
        case "language":
            // "language:system|english|chinese", as picked in Settings.
            if let choice = Settings.Language(rawValue: argument) { store.settings.chooseLanguage(choice) }
        case "languagestate":
            let settings = store.settings
            let stored = UserDefaults.standard.persistentDomain(forName: Settings.domain)?[Settings.Language.key] as? [String]
            FileHandle.standardError.write(Data(("language: chosen=\(settings.language.rawValue) stored=\(stored ?? []) "
                + "showing=\(Localization.isChinese ? "zh" : "en") restart=\(settings.languageNeedsRestart) "
                + "system=\(Settings.Language.systemLanguages.prefix(2)) domain=\(Settings.domain)\n").utf8))
        case "restart": store.restart()
        case "infile":
            store.viewer.findQuery = argument
            store.viewer.showFind()
        case "scroll": store.viewer.container?.scroll(toY: CGFloat(Double(argument) ?? 0), animated: false)
        case "line": store.viewer.reveal(line: Int(argument) ?? 1)
        case "selectlines":
            // "selectlines:3-9" selects whole rows in the right pane.
            let bounds = argument.split(separator: "-").compactMap { Int($0) }
            if bounds.count == 2, let canvas = store.viewer.container?.canvas {
                canvas.selection = TextSelection(pane: .right, anchor: TextPosition(row: bounds[0], column: 4),
                                                 head: TextPosition(row: bounds[1], column: 12))
            }
        case "tab": store.setTab(argument == "log" ? .log : .changes)
        case "files": store.focusTree()
        case "sidebar": store.toggleSidebar()
        case "locate": store.locateInTree()
        case "expand": store.currentProject?.treeExpanded.insert(argument)
        case "tree":
            // "tree:app/src/Main.kt" selects a file row, as a click would.
            if let project = store.currentProject {
                for directory in FileTree.ancestors(of: argument) { project.treeExpanded.insert(directory) }
                project.treeSelectedID = TreeRow.fileID(argument)
                project.treeRevealToken += 1
                store.treeSelectionChanged(project)
            }
        case "treefilter": store.currentProject?.treeFilter = argument
        case "ignoredfiles": if store.settings.showIgnoredFiles != (argument != "off") { store.toggleIgnoredFiles() } // "ignoredfiles:on|off"
        case "filedetails": if store.settings.treeFileDetails != (argument != "off") { store.toggleFileDetails() } // "filedetails:on|off"
        case "treerows":
            // The tree's visible rows: "~" marks an ignored one, "/" a folder; " · " follows a file's details.
            let rows = store.currentProject?.treeRows() ?? []
            let text = rows.map { row -> String in
                var line = String(repeating: "  ", count: row.depth) + (row.isIgnored ? "~" : "") + row.name + (row.isDirectory ? "/" : "")
                if let detail = row.detail {
                    line += " · " + FileDetails.sizeText(detail.size) + " · " + FileDetails.dateText(detail.modified)
                    if let committed = detail.committed { line += " · " + FileDetails.dateText(committed) }
                }
                return line
            }
            FileHandle.standardError.write(Data("tree rows (ignored shown=\(store.settings.showIgnoredFiles), details=\(store.settings.treeFileDetails)):\n\(text.joined(separator: "\n"))\n".utf8))
        case "terminal": store.terminals.toggle()
        case "termpanel": store.terminals.isVisible.toggle()
        case "newterm": store.terminals.openInCurrentProject()
        case "openterminal":
            // "openterminal:<folder>|<title>|<close 0/1>|<background 0/1>|<word>[|<word>…]": what `diffcode terminal` leaves (#226).
            if let request = TerminalRequest(Data((argument.replacingOccurrences(of: "|", with: "\0") + "\0").utf8)) {
                (NSApp.delegate as? AppDelegate)?.openTerminal(request)
            }
        case "type":
            // Types a line into the active terminal and presses Return.
            if let session = store.terminals.shown(in: store.currentProject) {
                session.view.send(txt: argument + "\r")
            }
        case "termlink":
            // "termlink:x,y" in window points from the top-left: what ⌘ held there shows (#106), and the address.
            guard let session = store.terminals.shown(in: store.currentProject), let window = store.window,
                  let height = window.contentView?.bounds.height else { break }
            let xy = argument.split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2 else { break }
            let url = session.view.debugShowLink(at: NSPoint(x: xy[0], y: height - xy[1]))
            FileHandle.standardError.write(Data("termlink \(url ?? "none")\n".utf8))
        case "termcursor": if let cursor = TerminalCursor(rawValue: argument) { store.setTerminalCursor(cursor) } // "termcursor:bar" (#121)
        case "termhome": store.terminals.openHome()
        case "termclose":
            // As the ✕ of the tab that shows (#75).
            if let session = store.terminals.shown(in: store.currentProject) { store.terminals.close(session) }
        case "termlist":
            FileHandle.standardError.write(Data("termlist: shown=\(store.terminals.listShown) visible=\(store.terminals.isVisible)\n".utf8))
        case "termmax": store.terminals.toggleMaximized()
        case "termsplit": store.terminals.split(argument == "down" ? .column : .row) // "termsplit:right|down" (#121)
        case "termpanes":
            // Each pane of the tab that shows: its place, its terminal's size, "*" the one used last, "!" the keyboard there;
            // then the dividers, in window points from the top-left, for "termdrag".
            let manager = store.terminals
            guard let tab = manager.shownTab(in: store.currentProject) else { break }
            let layout = PaneLayout(tab.panes, in: CGRect(origin: .zero, size: manager.paneArea))
            var origin = CGPoint.zero
            if let first = layout.panes.first, let box = manager.session(first.id)?.view.superview, let height = store.window?.contentView?.bounds.height {
                let frame = box.convert(box.bounds, to: nil)
                origin = CGPoint(x: frame.minX - first.frame.minX, y: height - frame.maxY - first.frame.minY)
            }
            let lines = layout.panes.compactMap { pane -> String? in
                guard let session = manager.session(pane.id) else { return nil }
                let terminal = session.view.getTerminal()
                return (pane.id == tab.active ? "*" : "") + (pane.id == manager.focusedID ? "!" : "")
                    + "\(Int(pane.frame.minX)),\(Int(pane.frame.minY)) \(Int(pane.frame.width))x\(Int(pane.frame.height)) \(terminal.cols)x\(terminal.rows) alpha=\(session.view.alphaValue) \(session.directory.lastPathComponent)"
            }
            let dividers = layout.dividers.map { "\(Int(origin.x + $0.line.midX)),\(Int(origin.y + $0.line.midY))" }
            FileHandle.standardError.write(Data("termpanes: \(lines.joined(separator: " | ")) dividers: \(dividers.joined(separator: " "))\n".utf8))
        case "termdrag", "termmenu":
            // "termdrag:x1,y1,x2,y2": a drag in window points from the top-left (a pane's divider, a selection);
            // "termmenu:x,y": the titles of the menu a right click there opens.
            let v = argument.split(separator: ",").compactMap { Double($0) }
            guard v.count >= 2, let window = store.window, let height = window.contentView?.bounds.height else { break }
            func event(_ type: NSEvent.EventType, _ x: Double, _ y: Double) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: height - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            }
            if parts[0] == "termmenu" {
                guard let click = event(.rightMouseDown, v[0], v[1]), let content = window.contentView?.superview,
                      let hit = content.hitTest(content.convert(click.locationInWindow, from: nil)) else { break }
                let items = hit.menu(for: click)?.items.map { $0.isSeparatorItem ? "-" : "\($0.title) [\(KeyLabel.describe(key: $0.keyEquivalent, modifiers: $0.keyEquivalentModifierMask))]" } ?? []
                FileHandle.standardError.write(Data("termmenu \(type(of: hit)): \(items.joined(separator: ", "))\n".utf8))
            } else if v.count == 4 {
                for e in [event(.leftMouseDown, v[0], v[1]), event(.leftMouseDragged, (v[0] + v[2]) / 2, (v[1] + v[3]) / 2),
                          event(.leftMouseDragged, v[2], v[3]), event(.leftMouseUp, v[2], v[3])].compactMap({ $0 }) {
                    NSApp.postEvent(e, atStart: false)
                }
            }
        case "termmaxframes":
            // "termmaxframes:/dir/prefix": maximizes (or restores) and captures the window as the panel grows, with the
            // shown terminal's size at each moment, so the animation and the single resize at its end can be checked.
            store.terminals.toggleMaximized()
            for (index, delay) in [0.04, 0.09, 0.14, 0.2, 0.27, 0.4].enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    guard let window = store.window else { return }
                    write(window: window, to: "\(argument)-\(index).png")
                    let shown = store.terminals.shown(in: store.currentProject)
                    let size = shown.map { "\($0.view.getTerminal().cols)x\($0.view.getTerminal().rows)" } ?? "-"
                    FileHandle.standardError.write(Data("frame \(index) at \(delay)s: terminal=\(size)\n".utf8))
                }
            }
        case "termtab":
            // "termtab:3" picks the third tab in the list; "termtab:+1" / "termtab:-1" steps, as ⌃Tab does.
            let manager = store.terminals
            if argument.hasPrefix("+") || argument.hasPrefix("-"), let delta = Int(argument) {
                if manager.focused == nil, let shown = manager.shown(in: store.currentProject) { manager.focus(shown) }
                _ = manager.cycle(delta)
            } else if let number = Int(argument) {
                manager.select(number: number)
            }
        case "tip":
            // "tip:filesApart": the feature's bubble, whatever keeps it away; "tip:use" and "tip:close" press its buttons.
            switch argument {
            case "use", "close": store.answerTip(using: argument == "use")
            default: FeatureTip(rawValue: argument).map(store.pointOut)
            }
        case "projecttabs":
            // The project tabs in the row (#64), the one on screen marked.
            let active = store.activeTab
            let row = store.shownTabs.map { ($0.key == active ? "*" : "") + URL(fileURLWithPath: $0.key).lastPathComponent }
            FileHandle.standardError.write(Data("projecttabs: uses=\(store.usesTabs) rail=\(store.usesRail) \(row.joined(separator: " "))\n".utf8))
        case "tabs":
            // The tab list as the panel shows it, the shown tab marked, and how big the shown terminal is.
            let manager = store.terminals
            let shown = manager.shown(in: store.currentProject), shownTab = manager.shownTab(in: store.currentProject)
            let list = manager.listedTabs.map { tab -> String in
                let owner = tab.projectID.flatMap { store.project($0)?.name } ?? "~"
                return (tab.id == shownTab?.id ? "*" : "") + owner + (manager.focusedID.map(tab.panes.contains) == true ? "(focus)" : "")
            }
            let size = shown.map { "\($0.view.getTerminal().cols)x\($0.view.getTerminal().rows)" } ?? "-"
            let responder = store.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "-"
            let mounted = shown.map { "inWindow=\($0.view.window != nil) wants=\($0.wantsFocus)" } ?? "-"
            FileHandle.standardError.write(Data("tabs: \(list.joined(separator: " ")) project=\(store.currentProject?.name ?? "-") maximized=\(manager.isMaximized) visible=\(manager.isVisible) size=\(size) responder=\(responder) \(mounted)\n".utf8))
        case "termstate":
            store.terminals.sessions.forEach { $0.pollForeground() }
            let lines = store.terminals.sessions.map { "\($0.processName)|\($0.title.suffix(30)) busy=\($0.isBusy) working=\($0.isWorking) attention=\($0.needsAttention) started=\($0.isStarted) cols=\($0.view.getTerminal().cols) rows=\($0.view.getTerminal().rows)" }
            FileHandle.standardError.write(Data("terminals: visible=\(store.terminals.isVisible) focused=\(store.terminals.focusedID != nil) \(lines)\n".utf8))
        case "termtext":
            // The visible text of the newest terminal, without trailing blank lines.
            if let session = store.terminals.sessions.last {
                let terminal = session.view.getTerminal()
                let rows = (0..<terminal.rows).compactMap { terminal.getLine(row: $0)?.translateToString(trimRight: true) }
                let text = rows.reversed().drop(while: \.isEmpty).reversed().joined(separator: "\n")
                FileHandle.standardError.write(Data("termtext:\n\(text)\n--\n".utf8))
            }
        // AI command (#35)
        case "aicommand": store.setAICommand(argument)
        case "aiendpoint":
            // "aiendpoint:http://127.0.0.1:8000/v1|model|key": a service of the test's own. Nothing prints the key.
            let bits = argument.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            store.setAIEndpoint(address: bits.first ?? "", model: bits.count > 1 ? bits[1] : "", key: bits.count > 2 ? APIKey(bits[2]) : nil)
        case "aiendpointdialog": store.editAIEndpoint()
        case "aigenerate": store.generateCommitMessage()
        case "messagestyle":
            // "messagestyle:conventional", "messagestyle:custom" (the dialog), "messagestyle:custom=Start with…".
            let halves = argument.split(separator: "=", maxSplits: 1).map(String.init)
            if halves.count > 1 { store.setMessageRequirements(halves[1]) } else { store.setMessageStyle(Settings.MessageStyle(rawValue: argument) ?? .recent) }
        case "aireview": store.reviewLastCommit()
        case "aistate":
            let running = store.messageGenerations.map { target, generation -> String in
                let status = "[\(generation.status(at: Date())) | \(generation.progress.line ?? "-")]"
                switch target {
                case .project(let id): return (store.project(id)?.name ?? "?") + status
                case .group(let folder): return store.groupName(folder) + status
                }
            }
            let target = running.isEmpty ? "-" : running.sorted().joined(separator: ",")
            FileHandle.standardError.write(Data("ai: command=\(store.settings.aiCommand ?? "-") tool=\(store.settings.aiTool?.name ?? "-") hasKey=\(store.settings.aiHasKey) generating=\(target) message=\((store.groupInView.map { store.groupMessage($0) } ?? store.currentProject?.commitMessage ?? "").debugDescription) toast=\(store.toast ?? "-") dialog=\(store.dialog?.title ?? "-") output=\((store.dialog?.output ?? "").prefix(200).debugDescription) terminals=\(store.terminals.sessions.count)\n".utf8))
        case "termpixels":
            // "termpixels[:/abs/out.png]": the focused terminal's layer scale and where each view up the chain lands
            // on the screen's pixel grid; with a path, the layer's own pixels as Core Animation shows them.
            guard let session = store.terminals.sessions.first(where: { $0.id == store.terminals.focusedID }) ?? store.terminals.sessions.first,
                  let window = store.window else { break }
            var out = "termpixels backing=\(window.backingScaleFactor) contentsScale=\(session.view.layer?.contentsScale ?? -1) font=\(session.view.font.fontName) \(session.view.font.pointSize)\n"
            var view: NSView? = session.view
            while let current = view {
                let inWindow = current.convert(current.bounds, to: nil)
                let px = window.convertToBacking(inWindow)
                let layer = current.layer.map { "layer.frame=\($0.frame) scale=\($0.contentsScale)" } ?? "no layer"
                out += "  \(type(of: current)) window=\(inWindow) px.origin=(\(px.origin.x), \(px.origin.y)) \(layer)\n"
                view = current.superview
            }
            FileHandle.standardError.write(Data(out.utf8))
            if !argument.isEmpty, let contents = session.view.layer?.contents {
                if CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
                    let image = contents as! CGImage // swiftlint:disable:this force_cast
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: argument))
                    FileHandle.standardError.write(Data("termpixels image \(image.width)x\(image.height)\n".utf8))
                } else {
                    FileHandle.standardError.write(Data("termpixels contents \(type(of: contents)) \(String(describing: contents).prefix(120))\n".utf8))
                }
            }
        case "termline":
            // The focused terminal's cursor line, and whether an input method is composing there.
            if let session = store.terminals.sessions.first(where: { $0.id == store.terminals.focusedID }) ?? store.terminals.sessions.first {
                let terminal = session.view.getTerminal()
                let row = terminal.getCursorLocation().y
                let line = terminal.getLine(row: row)?.translateToString(trimRight: true) ?? ""
                FileHandle.standardError.write(Data("termline \(line) marked=\(session.view.hasMarkedText())\n".utf8))
            } else {
                FileHandle.standardError.write(Data("termline none (\(store.terminals.sessions.count) sessions)\n".utf8))
            }
        case "termwheel":
            // "termwheel:<notches>" a mouse wheel over the focused terminal, up positive; "termwheel:<points>|px" a
            // trackpad's. It goes the way a real wheel's does: event monitors first, then the view under it.
            guard let session = store.terminals.sessions.first(where: { $0.id == store.terminals.focusedID }) ?? store.terminals.sessions.first,
                  let window = store.window else { break }
            let values = argument.split(separator: "|")
            let pixels = values.count > 1
            let view = session.view
            let inWindow = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: pixels ? .pixel : .line, wheelCount: 1,
                                   wheel1: Int32(Double(values.first ?? "") ?? 0), wheel2: 0, wheel3: 0) else { break }
            // The window it is for (CoreGraphics' window-number field) and where in it, from the top-left: without
            // them AppKit makes an event with no window, which the terminal rightly leaves alone.
            if let field = CGEventField(rawValue: 51) { cg.setIntegerValueField(field, value: Int64(window.windowNumber)) }
            CGEventSetWindowLocation(cg, CGPoint(x: inWindow.x, y: window.frame.height - inWindow.y))
            if let event = NSEvent(cgEvent: cg) {
                FileHandle.standardError.write(Data("termwheel at=\(event.locationInWindow) precise=\(event.hasPreciseScrollingDeltas) dy=\(event.scrollingDeltaY)\n".utf8))
                NSApp.postEvent(event, atStart: false)
            }
        case "wheelat":
            // "wheelat:x,y,<notches>" a mouse wheel at x,y in window points from the top-left, up positive;
            // "wheelat:x,y,<points>,px" a trackpad's. Through the app's queue, like a real one.
            let v = argument.split(separator: ",")
            guard v.count >= 3, let window = store.window, let content = window.contentView,
                  let x = Double(v[0]), let y = Double(v[1]), let amount = Double(v[2]),
                  let cg = CGEvent(scrollWheelEvent2Source: nil, units: v.count > 3 ? .pixel : .line, wheelCount: 1,
                                   wheel1: Int32(amount), wheel2: 0, wheel3: 0) else { break }
            let base = content.convert(NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y), to: nil)
            if let field = CGEventField(rawValue: 51) { cg.setIntegerValueField(field, value: Int64(window.windowNumber)) }
            CGEventSetWindowLocation(cg, CGPoint(x: base.x, y: window.frame.height - base.y))
            if let event = NSEvent(cgEvent: cg) { NSApp.postEvent(event, atStart: false) }
        case "gestureat":
            // "gestureat:x,y,<dx>,<dy>" two fingers on a trackpad at x,y in window points from the top-left: they go so far in ten steps,
            // and what they moved runs on a little. Through the app's queue.
            let v = argument.split(separator: ",").compactMap { Double($0) }
            guard v.count == 4, let window = store.window, let content = window.contentView else { break }
            let base = content.convert(NSPoint(x: v[0], y: content.isFlipped ? v[1] : content.bounds.height - v[1]), to: nil)
            let steps: [(part: Double, phase: Int64, momentum: Int64)] = [(0, 128, 0), (0.1, 1, 0)] + Array(repeating: (0.1, 2, 0), count: 9)
                + [(0, 4, 0), (0.05, 0, 1), (0.05, 0, 2), (0, 0, 3)]
            for (index, step) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.012 * Double(index)) {
                    guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(v[3] * step.part),
                                           wheel2: Int32(v[2] * step.part), wheel3: 0) else { return }
                    cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: step.phase)
                    cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: step.momentum)
                    for number in [51, 91, 92] as [UInt32] {
                        if let field = CGEventField(rawValue: number) { cg.setIntegerValueField(field, value: Int64(window.windowNumber)) }
                    }
                    CGEventSetWindowLocation(cg, CGPoint(x: base.x, y: window.frame.height - base.y))
                    if let event = NSEvent(cgEvent: cg) { NSApp.postEvent(event, atStart: false) }
                }
            }
        case "scrollat":
            // "scrollat:x,y" where the scroll view under x,y (window points from the top-left) stands, and how tall
            // its content is.
            let xy = argument.split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2, let content = store.window?.contentView else { break }
            let point = NSPoint(x: xy[0], y: content.isFlipped ? xy[1] : content.bounds.height - xy[1])
            func scrollViews(in view: NSView) -> [NSScrollView] {
                view.subviews.flatMap { sub -> [NSScrollView] in (sub as? NSScrollView).map { [$0] } ?? [] + scrollViews(in: sub) }
            }
            // The innermost one there that is on screen.
            guard let scroll = scrollViews(in: content).last(where: {
                !$0.isHiddenOrHasHiddenAncestor && $0.convert($0.bounds, to: content).contains(point)
            }) else {
                FileHandle.standardError.write(Data("scrollat none\n".utf8))
                break
            }
            let clip = scroll.contentView.bounds
            FileHandle.standardError.write(Data(("scrollat y=\(clip.origin.y) visible=\(clip.height) " +
                "content=\(scroll.documentView?.frame.height ?? -1) flipped=\(scroll.documentView?.isFlipped ?? false)\n").utf8))
        case "stalls": reportStalls(over: Double(argument) ?? 40)
        case "scrollbench":
            // "scrollbench:x,y": scrolls the scroll view under x,y (window points from the top-left) down and back up
            // 8 points at a time, drawing each step, and prints how long the steps took.
            let xy = argument.split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2, let window = store.window, let content = window.contentView else { break }
            let point = NSPoint(x: xy[0], y: content.isFlipped ? xy[1] : content.bounds.height - xy[1])
            func scrollViews(in view: NSView) -> [NSScrollView] {
                view.subviews.flatMap { sub -> [NSScrollView] in (sub as? NSScrollView).map { [$0] } ?? [] + scrollViews(in: sub) }
            }
            guard let scroll = scrollViews(in: content).last(where: {
                !$0.isHiddenOrHasHiddenAncestor && $0.convert($0.bounds, to: content).contains(point)
            }), let document = scroll.documentView else {
                FileHandle.standardError.write(Data("scrollbench none\n".utf8))
                break
            }
            let room = max(0, document.frame.height - scroll.contentView.bounds.height)
            let down = stride(from: CGFloat(8), through: room, by: 8).map { $0 }
            var samples: [Double] = []
            for y in down + down.reversed() + [0] {
                let started = CACurrentMediaTime()
                scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? y : room - y))
                scroll.reflectScrolledClipView(scroll.contentView)
                window.displayIfNeeded()
                CATransaction.flush()
                samples.append((CACurrentMediaTime() - started) * 1000)
            }
            samples.sort()
            let mean = samples.reduce(0, +) / Double(max(1, samples.count))
            FileHandle.standardError.write(Data(String(format: "scrollbench steps=%d content=%.0f mean=%.2fms p50=%.2fms p95=%.2fms max=%.2fms\n",
                samples.count, document.frame.height, mean, samples[samples.count / 2], samples[Int(Double(samples.count) * 0.95)],
                samples.last ?? 0).utf8))
        case "wheelburst":
            // "wheelburst:x,y,<events>,<points>": trackpad-style scroll events at x,y (window points from the top-left)
            // every 16 ms through the app's queue, and how evenly the window drew meanwhile.
            let v = argument.split(separator: ",").compactMap { Double($0) }
            guard v.count == 4, let window = store.window, let content = window.contentView else { break }
            WheelBurst.start(window: window, content: content, x: v[0], y: v[1], count: Int(v[2]), points: v[3])
        case "hidewindow": store.window?.orderOut(nil)
        case "hideapp": NSApp.hide(nil)
        case "showwindow": store.window?.makeKeyAndOrderFront(nil)
        case "termscreen":
            // The focused terminal's screen as the program drew it, and the modes that decide what the wheel does.
            if let session = store.terminals.sessions.first(where: { $0.id == store.terminals.focusedID }) ?? store.terminals.sessions.first {
                let terminal = session.view.getTerminal()
                let lines = (0..<terminal.rows).map { terminal.getLine(row: $0)?.translateToString(trimRight: true) ?? "" }
                let head = "termscreen alternate=\(terminal.isCurrentBufferAlternate) mouse=\(terminal.mouseMode) appCursor=\(terminal.applicationCursor) scroll=\(String(format: "%.3f", session.view.scrollPosition))"
                FileHandle.standardError.write(Data(([head] + lines.map { "| " + $0 }).joined(separator: "\n").utf8 + Data("\n".utf8)))
            }
        case "focusviewer": store.focusViewer()
        case "focustree": store.focusTree()
        case "projectstate":
            // What the sandbox lets each project do: whether its folder is open, what git said.
            let lines = store.projects.map { p in
                "\(p.url.path) access=\(!p.needsAccess) loaded=\(p.hasLoaded) changes=\(p.changes.count) branch=\(p.branchLabel) " +
                    "worktree=\(p.worktreeOf != nil) derived=\(p.isDerived) dormant=\(p.isDormant) " +
                    "deferred=\(p.needsRefreshWhenVisible) visible=\(store.isWindowVisible) error=\(p.errorMessage ?? "-")"
            }
            FileHandle.standardError.write(Data("""
                projects: sandbox=\(Sandbox.isActive) git=\(Git.executable) gitMissing=\(store.gitMissing) home=\(Sandbox.canReadHome) \
                gitconfig=\(Sandbox.canReadGlobalGitConfig) grants=\(FolderAccess.shared.granted.keys.sorted())
                \(lines.joined(separator: "\n"))

                """.utf8))
        case "fold":
            // "fold:api": folds or unfolds the repositories inside the project of that name.
            if let project = store.projects.first(where: { $0.name == argument }) { store.toggleCollapsed(project) }
        case "rediscover":
            // The sidebar menu's Refresh on the current project.
            if let project = store.currentProject { store.refreshAndDiscover(project) }
        case "addproject": store.addProjects([URL(fileURLWithPath: argument)])
        // Add by Path (#227), the lines parted by |.
        case "addpaths": store.addListed(argument.replacingOccurrences(of: "|", with: "\n"))
        case "onlyfolder":
            // "onlyfolder:src/pay" narrows the current project to that folder, "onlyfolder:-" shows it whole again;
            // "onlyfolder:commit" is the row under a commit's files, "onlyfolder:menu" lists the chip's menu; "onlystate"
            // says what shows.
            guard let project = store.currentProject else { break }
            switch argument {
            case "-": store.showWholeRepository(project)
            case "commit": store.showWholeCommit(in: project)
            case "menu":
                FileHandle.standardError.write(Data("onlyfolder: \(store.widerFoldersMenu(project).items.map(\.title))\n".utf8))
            default: store.showOnly(argument, in: project)
            }
        case "onlystate":
            guard let project = store.currentProject else { break }
            let rows = ChangeTree.rows(from: project.listedFrom, changes: project.listed, flat: store.settings.flatList, collapsed: project.collapsed,
                                       filter: project.fileFilter, splitUnversioned: true)
            let picked = project.selectedCommit?.subject ?? "-", folder = project.onlyFolder ?? "-"
            let parts: [String] = [
                "folder: only=\(folder) narrows=\(project.narrowsChanges)",
                "listed=\(project.listed.map(\.path)) of \(project.changedFiles.count) left=\(project.leftOut) rows=\(rows.count)",
                "tree=\(project.treeRows().map(\.path).prefix(12))",
                "commits=\(project.commits.map(\.subject)) picked=\(picked) files=\(project.commitFiles.map(\.path)) left=\(project.commitLeftOut)",
                "compared=\(project.compareChanges.map(\.path)) left=\(project.compareLeftOut.count)",
                "saved=\(store.settings.projectFolders.values.sorted())",
                "toast=\(store.toast ?? "-") action=\(store.toastAction?.title ?? "-")",
            ]
            FileHandle.standardError.write(Data((parts.joined(separator: " ") + "\n").utf8))
        case "projecticon":
            // "projecticon:/a/picture.png" gives the current project an icon (#183), "projecticon:-" takes it away again;
            // "projecticon:/a/picture.png|name" does it to the listed project of that name.
            let parts = argument.split(separator: "|", maxSplits: 1).map(String.init)
            guard let picture = parts.first,
                  let project = parts.count > 1 ? store.projects.first(where: { $0.name == parts[1] }) : store.currentProject else { break }
            if picture == "-" { store.restoreIcon(of: project) } else { store.setIcon(from: URL(fileURLWithPath: picture), of: project) }
        case "renameproject":
            // "renameproject" asks for the current project's name in DiffCode (#127); "renameproject:Name" gives it one,
            // "renameproject:" with nothing after the colon is not told apart: use "renameproject:-" to clear it.
            guard let project = store.currentProject else { break }
            if argument.isEmpty { store.renameCurrentProject() } else { store.setDisplayName(argument == "-" ? "" : argument, of: project) }
        case "scripts":
            // "scripts" opens the current project's scripts (#121); "scripts:Name=command" adds one ("scripts:*Name=command"
            // for every project), "scripts:run Name" runs it, "scripts:add" asks for a new one, "scripts:file" clicks ▶ beside the first line of the file on screen; "scriptstate" lists what there is.
            guard let project = store.currentProject else { break }
            if argument.isEmpty {
                store.editScripts(of: project)
            } else if argument == "add" {
                store.editScripts(of: project)
                store.answerDialogAlternate()
            } else if argument == "file" {
                guard let canvas = store.viewer.container?.canvas, let rect = canvas.runRect, let content = store.window?.contentView else { break }
                let point = content.convert(CGPoint(x: rect.midX, y: rect.midY), from: canvas)
                perform("click:\(point.x),\(content.isFlipped ? point.y : content.bounds.height - point.y)", store: store)
            } else if argument.hasPrefix("run ") {
                store.scripts(of: project).first { $0.name == argument.dropFirst(4) }.map { store.runScript($0, in: project) }
            } else if let equals = argument.firstIndex(of: "=") {
                let everyones = argument.hasPrefix("*")
                let script = ProjectScript(name: String(argument[..<equals].dropFirst(everyones ? 1 : 0)),
                                           command: String(argument[argument.index(after: equals)...]))
                if everyones {
                    store.settings.globalScripts.append(script)
                } else {
                    store.settings.projectScripts[store.scriptsOwner(of: project), default: []].append(script)
                }
            }
        case "scriptstate":
            let owners = store.settings.projectScripts.map { "\($0.key): \($0.value.map { "\($0.name)=\($0.command)" })" }
            let run = store.viewer.container?.canvas.runRect.map { "\(Int($0.minX)),\(Int($0.minY))" } ?? "-"
            FileHandle.standardError.write(Data("scripts: \(owners) every project: \(store.settings.globalScripts.map(\.name)) project=\(store.currentProject.map(store.scripts(of:))?.map(\.name) ?? []) ▶=\(run) file=\(store.viewer.request?.path ?? "-")\n".utf8))
        case "notify":
            // "notify:on" and "notify:off" set the switch without asking the system, "notify:refused" shows it as refused,
            // "notify:print" prints the notes in place of posting them (#134), "notify:left" is DiffCode going to the
            // background, which a window that was never in front does not do.
            switch argument {
            case "refused": CommandNotifier.shared.isRefused = true
            case "left": store.terminals.leftFront(); store.terminals.updatePolling()
            case "print":
                CommandNotifier.shared.deliver = { FileHandle.standardError.write(Data("note: \($0.title) | \($0.body)\n".utf8)) }
            default:
                store.settings.notifyCommandEnd = argument == "on"
                store.terminals.updatePolling()
            }
        case "rowterminal":
            // "rowterminal:api": Open Terminal Here in the menu of the project or the folder group of that name (#121).
            if let project = store.projects.first(where: { $0.name == argument }) {
                store.openTerminal(in: project)
            } else if let folder = store.projectGroups.first(where: { store.groupName($0) == argument }) {
                store.openTerminal(inGroup: folder)
            }
        case "closefile": store.closeViewerFile()
        // As ⌘W in this window, which a window that stays behind does not get.
        case "closefront": (NSApp.delegate as? AppDelegate)?.closeFront(in: store.window)
        case "pause": break
        case "groupfold":
            // "groupfold:ws": folds or unfolds the group of the folder of that name (#32).
            if let folder = store.projectGroups.first(where: { store.groupName($0) == argument }) { store.toggleCollapsed(group: folder) }
        case "groupselect":
            // "groupselect:ws": a click on the group of the folder of that name: its repositories' changes in one list.
            if let folder = store.projectGroups.first(where: { store.groupName($0) == argument }) { store.selectGroup(folder) }
        case "grouppick":
            // "grouppick:api/src/A.kt": picks the file of the repository whose path from the group's folder starts the
            // argument; "grouppick:api" picks that repository's header.
            guard let folder = store.groupInView else { break }
            for project in store.groupProjects(folder) {
                let title = store.groupTitle(project, in: folder)
                if argument == title { store.pickInGroup(GroupChangeTree.headerID(project.id)); break }
                if argument.hasPrefix(title + "/") {
                    store.pickInGroup(GroupChangeTree.id(project.id, ChangeRow.fileID(String(argument.dropFirst(title.count + 1)))))
                    break
                }
            }
        case "grouptick":
            // "grouptick:api": the tick of the row picked (or of that repository's header) clicked.
            guard let folder = store.groupInView else { break }
            if argument.isEmpty {
                store.toggleGroupInclusion(store.groupSelectedFiles())
            } else if let project = store.groupProjects(folder).first(where: { store.groupTitle($0, in: folder) == argument }) {
                store.toggleGroupInclusion(store.groupFiles(for: [GroupChangeTree.headerID(project.id)], in: folder))
            }
        case "groupall":
            // Every row of the group's list selected, as ⌘A there does.
            if let folder = store.groupInView { store.groupSelectedIDs = Set(store.groupListing(store.groupMembers(folder)).rows.map(\.id)) }
        case "grouprollback":
            // Rollback… on the group's selection: one question for every repository in it (answer with dialogok).
            store.rollbackInGroup(store.groupSelectedFiles())
        case "grouptrash":
            store.deleteInGroup(store.groupSelectedFiles())
        case "groupmsg":
            if let folder = store.groupInView { store.groupMessages[folder] = argument.replacingOccurrences(of: "\\n", with: "\n") }
        case "grouprows":
            // The group's list as it is drawn: depth, tick, id; and what the viewer shows.
            guard let folder = store.groupInView else {
                FileHandle.standardError.write(Data("grouprows: no group\n".utf8))
                break
            }
            let members = store.groupMembers(folder)
            let listing = store.groupListing(members)
            let rows = listing.rows
            let projects = store.groupInView.map(store.groupProjects) ?? []
            let ticks = Dictionary(rows.map { ($0.id, store.groupInclusion($0, members: projects, listing)) }, uniquingKeysWith: { first, _ in first })
            let lines = rows.map { row -> String in
                let tick = ticks[row.id] == .on ? "[x]" : (ticks[row.id] == .mixed ? "[-]" : "[ ]")
                let label: String
                switch row.kind {
                case .repository(let title, let branch, let count): label = "\(title) (\(branch ?? "-")) \(count)"
                case .group(let title, let count): label = "\(title) \(count)"
                case .directory(let name, let count): label = "\(name)/ \(count)"
                case .file(let change): label = change.path + " " + change.kind.letter
                }
                let mark = row.id == store.groupSelection ? " <" : ""
                return String(repeating: "  ", count: row.depth) + tick + " " + label + mark
            }
            let shown = store.viewer.request.map { "\($0.root.lastPathComponent)/\($0.path)" } ?? "-"
            FileHandle.standardError.write(Data("""
                grouprows: group=\((folder as NSString).lastPathComponent) current=\(store.currentProject?.name ?? "-") viewer=\(shown) \
                message=\(store.groupMessage(folder).debugDescription)
                \(lines.joined(separator: "\n"))

                """.utf8))
        case "groupstate":
            let lines = store.projectLines.map { line -> String in
                switch line {
                case .group(let index, let members): return "[group \(store.projectGroups[index]) members=\(members.count)]"
                case .project(let row): return String(repeating: "  ", count: row.depth) + store.projects[row.index].name
                }
            }
            FileHandle.standardError.write(Data("groups: \(store.projectGroups) collapsed=\(store.collapsedProjects.sorted())\n\(lines.joined(separator: "\n"))\n".utf8))
            // The less used below the divider (#64), and the list's order.
            FileHandle.standardError.write(Data("""
                setaside: \(store.setAsideProjects.map { ($0 as NSString).lastPathComponent }) folded=\(store.setAsideFolded) \
                order=\(store.projects.map(\.name)) selected=\(store.currentProject?.name ?? "-")

                """.utf8))
        case "shot":
            // "shot:/path/out.png": the window as it is now, without quitting.
            if let window = store.window { write(window: window, to: argument) }
        case "popshot":
            // "popshot:/path/out.png": the popover that is open (its own window, so `shot` misses it), e.g. the floor
            // plans (#43).
            if let window = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }) {
                write(window: window, to: argument)
                FileHandle.standardError.write(Data("popover: \(Int(window.frame.width))x\(Int(window.frame.height))\n".utf8))
            } else {
                FileHandle.standardError.write(Data("popover: none\n".utf8))
            }
        case "dividerdrag", "dividerdouble":
            // "dividerdrag:-200": drags the strip between the sides that far (points); "dividerdouble" double-clicks it.
            // Handed to the canvas directly, as the strip's own mouse handling gets them, so no focus is needed.
            guard let window = store.window, let canvas = store.viewer.container?.canvas, let strip = canvas.dividerRect else {
                FileHandle.standardError.write(Data("\(parts[0]): no strip\n".utf8))
                break
            }
            let dx = Double(argument) ?? 0
            let double = parts[0] == "dividerdouble"
            func event(_ type: NSEvent.EventType, _ x: Double) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: canvas.convert(NSPoint(x: x, y: 100), to: nil), modifierFlags: [],
                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                   eventNumber: 0, clickCount: double ? 2 : 1, pressure: 1)
            }
            let x0 = Double(strip.midX)
            if let down = event(.leftMouseDown, x0) { canvas.handleMouseDown(down) }
            if !double {
                for step in 1...6 { if let drag = event(.leftMouseDragged, x0 + dx * Double(step) / 6) { canvas.handleMouseDragged(drag) } }
            }
            if let up = event(.leftMouseUp, x0 + (double ? 0 : dx)) { canvas.handleMouseUp(up) }
        case "dividerstate":
            let canvas = store.viewer.container?.canvas
            FileHandle.standardError.write(Data("divider: strip=\(canvas?.dividerRect.map { "\($0.minX)" } ?? "none") titles=\(store.viewer.dividerX.map { "\($0)" } ?? "nil") split=\(store.settings.diffSplit.map { "\($0)" } ?? "nil") canvasWidth=\(canvas?.bounds.width ?? -1)\n".utf8))
        case "dropgrants": UserDefaults.standard.removeObject(forKey: "folderBookmarks") // the next launch starts without them
        case "gitident":
            // Who git thinks is committing, as the sandbox lets it see the user's settings.
            if let project = store.currentProject {
                Task {
                    // Where git found user.name, not the name itself.
                    let scope = argument == "global" ? ["--global"] : []
                    let output = (try? await Git.run(["config"] + scope + ["--show-origin", "--get", "user.name"], in: project.url, okStatuses: [0, 1]))
                        .map { String(decoding: $0, as: UTF8.self) } ?? "?"
                    let origin = output.split(separator: "\t").first.map(String.init) ?? "none"
                    FileHandle.standardError.write(Data("gitident: \(origin.isEmpty ? "none" : origin)\n".utf8))
                }
            }
        case "uifont":
            store.settings.uiFontSize = Double(argument) ?? 13
        case "termfont":
            store.changeTerminalFontSize(by: (Double(argument) ?? 12) - store.settings.terminalFontSize)
        case "codefamily":
            // A family as picked in Settings; "default" puts back the default face.
            store.chooseCodeFont(argument == "default" ? nil : argument)
        case "termfamily":
            store.chooseTerminalFont(argument == "default" ? nil : argument)
        case "regfont":
            // Makes a font file usable by this process only: nothing is installed on the system.
            var error: Unmanaged<CFError>?
            let ok = CTFontManagerRegisterFontsForURL(URL(fileURLWithPath: argument) as CFURL, .process, &error)
            FileHandle.standardError.write(Data("regfont: \(ok) \(error.map { "\($0.takeRetainedValue())" } ?? "")\n".utf8))
        case "fontstate":
            let terminals = store.terminals.sessions.map { "\($0.view.font.fontName)@\($0.view.font.pointSize)" }
            let installed = MonospaceFonts.installed()
            FileHandle.standardError.write(Data("""
                fontstate: code=\(store.settings.codeFontFamily ?? "default") canvas=\(store.viewer.container?.canvas.codeFont.font.fontName ?? "-") \
                terminal=\(store.settings.terminalFontFamily ?? "default") sessions=\(terminals) default=\(MonospaceFonts.defaultName) \
                installed(\(installed.count))=\(installed.joined(separator: ","))

                """.utf8))
        case "memory":
            FileHandle.standardError.write(Data(String(format: "memory: %.1f MB\n", AppStore.footprintMB()).utf8))
        case "toolpath":
            // The PATH git and its hooks get (#25): the login shell's, once read.
            let shell = ShellPath.value(waitingUpTo: 5)
            FileHandle.standardError.write(Data("toolpath: shell=\(shell ?? "-") git=\(AppEnvironment.toolEnvironment()["PATH"] ?? "-")\n".utf8))
        case "relief":
            // Hands memory malloc holds but no longer uses back to the system, and reports what that saved.
            let before = AppStore.footprintMB()
            malloc_zone_pressure_relief(nil, 0)
            FileHandle.standardError.write(Data(String(format: "relief: %.1f → %.1f MB\n", before, AppStore.footprintMB()).utf8))
        case "commit":
            if let project = store.currentProject, let index = Int(argument), index < project.commits.count {
                // As a click on the commit's row would.
                project.selectedCommitID = project.commits[index].id
                store.pickedInLog(project, commitChanged: true)
                store.commitSelectionChanged(project)
            }
        case "goto": store.present(.goToLine)
        case "outline": store.present(.outline)
        case "marks": store.present(.marks)
        case "markline": if let line = Int(argument) { store.toggleLineMark(line - 1) }
        case "key": postKey(argument, window: store.window)
        case "shift2":
            // Two quick taps of Shift, as the hardware would report them.
            let now = ProcessInfo.processInfo.systemUptime
            for (index, down) in [true, false, true, false].enumerated() {
                if let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: down ? .shift : [],
                                                timestamp: now + Double(index) * 0.06, windowNumber: store.window?.windowNumber ?? 0,
                                                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 56) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
        case "wheel":
            // Pixel-precise scroll events, delivered to the scroll view the way a trackpad's would be.
            guard let scrollView = store.viewer.container?.scrollView else { break }
            for _ in 0..<12 {
                if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                    wheel1: Int32(-(Double(argument) ?? 40)), wheel2: 0, wheel3: 0),
                   let event = NSEvent(cgEvent: cg) {
                    scrollView.scrollWheel(with: event)
                }
            }
        case "hitinfo":
            // "hitinfo:x,y" in window points from the top-left: the views under that point, from the one a click would
            // reach out to the content view, and whether each lets a press there move the window (a title bar row).
            guard let window = store.window, let frame = window.contentView?.superview else { break }
            let xy = argument.split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2, let height = window.contentView?.bounds.height else { break }
            var view = frame.hitTest(frame.convert(NSPoint(x: xy[0], y: height - xy[1]), from: nil))
            var chain: [String] = []
            while let current = view {
                chain.append("\(String(describing: type(of: current)).prefix(40)) move=\(current.mouseDownCanMoveWindow)")
                view = current.superview
            }
            FileHandle.standardError.write(Data("hitinfo \(chain.joined(separator: " < "))\n".utf8))
        case "hovermove":
            // "hovermove:x,y" in window points from the top-left: a pointer move handed to the owners of the tracking
            // areas under it, the way AppKit hands a real one (SwiftUI's hover sits behind a tracking area).
            let lines = hover(argument, store: store)
            FileHandle.standardError.write(Data("hovermove \(lines.joined(separator: " ; "))\n".utf8))
        case "tipdelay":
            // How long a tooltip waits (#60): AppKit's tooltip manager, and the one behind SwiftUI's `.help` (which
            // follows the real pointer, so tests cannot make a tooltip show).
            FileHandle.standardError.write(Data("tipdelay \(tooltipDelays(in: store.window?.contentView))\n".utf8))
        case "cardhover":
            // "cardhover:<i>" the pointer rests on the Log's i-th commit (what its row's hover does); "cardhover:-1" leaves.
            guard let project = store.currentProject else { break }
            let index = Int(argument) ?? 0
            if index < 0 {
                CommitHoverCard.shared.hide()
            } else if index < project.commits.count {
                CommitHoverCard.shared.hover(project.commits[index], in: project.url, inside: true)
            }
        case "authormenu":
            // The Log's author menu (#58), its items with ✓ on the picked one.
            guard let project = store.currentProject else { break }
            let items = LogAuthorMenu.menu(for: project).items.map { $0.isSeparatorItem ? "—" : ($0.state == .on ? "✓" : "") + $0.title }
            FileHandle.standardError.write(Data("authormenu \(items.joined(separator: " | "))\n".utf8))
        case "author":
            // "author:all", "author:me" or "author:<i>" (the i-th of the menu's authors): what the menu's item does.
            guard let project = store.currentProject else { break }
            switch argument {
            case "all": project.filterLog(by: nil)
            case "me": project.filterLog(by: project.me)
            default: if let i = Int(argument), i < project.logAuthors.count { project.filterLog(by: project.logAuthors[i]) }
            }
        case "comparedby":
            // "comparedby:all", "comparedby:<i>" (the i-th of the comparison's authors), or "comparedby:menu" to print its menu (#213).
            guard let project = store.currentProject else { break }
            if argument == "menu" {
                let items = LogAuthorMenu.menu(comparedIn: project) { _ in }.items.map { $0.isSeparatorItem ? "—" : ($0.state == .on ? "✓" : "") + $0.title }
                FileHandle.standardError.write(Data("comparedby \(items.joined(separator: " | "))\n".utf8))
            } else {
                let authors = project.comparedAuthors
                store.showCompared(by: Int(argument).flatMap { $0 < authors.count ? authors[$0] : nil }, in: project)
            }
        case "filterfiles":
            // What is typed over the list of files, and over the tree; "filterpattern" clicks ".*".
            store.currentProject?.filter = argument
            store.currentProject?.treeFilter = argument
            store.currentProject?.updateTreeFilter()
        case "filterpattern":
            store.togglePatternFilter()
        case "cardstate":
            let card = CommitHoverCard.shared
            FileHandle.standardError.write(Data("cardstate shown=\(card.isShown) current=\(card.current.map { String($0.prefix(7)) } ?? "-") size=\(card.shownSize)\n".utf8))
        case "cardsnap":
            if let data = CommitHoverCard.shared.snapshotPNG() { try? data.write(to: URL(fileURLWithPath: argument)) }
        case "hwheel":
            // "hwheel:<points>" a trackpad's sideways scroll on the diff, right positive; then where it stands.
            guard let scrollView = store.viewer.container?.scrollView else { break }
            if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                wheel1: 0, wheel2: Int32(-(Double(argument) ?? 40)), wheel3: 0),
               let event = NSEvent(cgEvent: cg) {
                scrollView.scrollWheel(with: event)
            }
            FileHandle.standardError.write(Data("hwheel x=\(scrollView.contentView.bounds.origin.x)\n".utf8))
        case "viewerorigin":
            if let scrollView = store.viewer.container?.scrollView {
                FileHandle.standardError.write(Data("viewerorigin \(scrollView.contentView.bounds.origin)\n".utf8))
            }
        case "drag":
            // "drag:x1,y1,x2,y2" in points from the top-left of the diff canvas.
            let v = argument.split(separator: ",").compactMap { Double($0) }
            guard v.count == 4, let window = store.window, let canvas = store.viewer.container?.canvas else { break }
            func point(_ x: Double, _ y: Double) -> NSPoint { canvas.convert(NSPoint(x: x, y: y), to: nil) }
            let steps: [(NSEvent.EventType, NSPoint)] = [
                (.leftMouseDown, point(v[0], v[1])),
                (.leftMouseDragged, point((v[0] + v[2]) / 2, (v[1] + v[3]) / 2)),
                (.leftMouseDragged, point(v[2], v[3])),
                (.leftMouseUp, point(v[2], v[3])),
            ]
            for (type, location) in steps {
                if let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
        case "layoutwindrag":
            // layoutwindrag:x1,y1,x2,y2[,hold] goes through the window, including the system title bar.
            let v = argument.split(separator: ",").compactMap { Double($0) }
            guard (4...5).contains(v.count), let window = store.window as? LayoutWindow,
                  let height = window.contentView?.bounds.height else { break }
            let modifier: NSEvent.ModifierFlags = store.settings.layoutLibrary.modifier == .option ? .option : .shift
            let flags: NSEvent.ModifierFlags = store.layoutFlow.modifierHeld ? modifier : []
            let start = NSPoint(x: v[0], y: height - v[1])
            let accepted = window.canStartHeaderDrag(at: start, flags: flags)
            FileHandle.standardError.write(Data("layoutwindrag: captured=\(accepted)\n".utf8))
            guard accepted else { break } // Never move the test window on a miss.
            let hold = v.count == 5 ? min(3, max(0, v[4])) : 0
            for step in 0...7 {
                let t = min(1, Double(step) / 6)
                let point = NSPoint(x: v[0] + (v[2] - v[0]) * t, y: height - v[1] - (v[3] - v[1]) * t)
                let type: NSEvent.EventType = step == 0 ? .leftMouseDown : step == 7 ? .leftMouseUp : .leftMouseDragged
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 * Double(step) + (step == 7 ? hold : 0)) { [weak window] in
                    let frameFlags: NSEvent.ModifierFlags = store.layoutFlow.modifierHeld ? modifier : []
                    guard let window, let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: frameFlags,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: step == 7 ? 0 : 1) else { return }
                    window.sendEvent(event)
                }
            }
        case "windrag":
            // "windrag:x1,y1,x2,y2" in points from the top-left of the window's content: for dividers and resize handles.
            let v = argument.split(separator: ",").compactMap { Double($0) }
            guard v.count == 4, let window = store.window, let height = window.contentView?.bounds.height else { break }
            func point(_ x: Double, _ y: Double) -> NSPoint { NSPoint(x: x, y: Double(height) - y) }
            var steps: [(NSEvent.EventType, NSPoint)] = [(.leftMouseDown, point(v[0], v[1]))]
            for step in 1...6 {
                let t = Double(step) / 6
                steps.append((.leftMouseDragged, point(v[0] + (v[2] - v[0]) * t, v[1] + (v[3] - v[1]) * t)))
            }
            steps.append((.leftMouseUp, point(v[2], v[3])))
            // Handed straight to the view under the pointer: a window that is not key swallows a posted
            // mouse-down as the click that activates it, and these runs never take focus from the user.
            let target = window.contentView?.superview?.hitTest(steps[0].1) ?? window.contentView
            FileHandle.standardError.write(Data("windrag hits \(target.map { String(describing: type(of: $0)) } ?? "nothing")\n".utf8))
            for (type, location) in steps {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                switch type {
                case .leftMouseDown: target?.mouseDown(with: event)
                case .leftMouseDragged: target?.mouseDragged(with: event)
                default: target?.mouseUp(with: event)
                }
            }
        case "selection":
            // Reports state without touching the user's clipboard.
            let canvas = store.viewer.container?.canvas
            let text = canvas?.selectedText() ?? "<none>"
            FileHandle.standardError.write(Data("selection: \(text.debugDescription) scrollY=\(store.viewer.container?.scrollY ?? -1) popup=\(String(describing: store.popup)) sidebar=\(Int(store.settings.sidebarWidth)) list=\(Int(store.settings.listWidth)) term=\(Int(store.settings.terminalHeight)) tab=\(store.currentProject?.tab.rawValue ?? "-") browsed=\(store.currentProject?.browsedPath ?? "-") change=\(store.currentProject?.selectedChangeID ?? "-") focus=\((store.window?.firstResponder as? NSView)?.identifier?.rawValue ?? store.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") tree=\(store.currentProject?.treeSelectedID ?? "-") unified=\(store.settings.unified) changes=\(store.currentProject?.status.changes.count ?? -1) hunk=\(String(describing: store.viewer.focusedHunk)) file=\(store.viewer.request?.path ?? "-") hunks=\(store.viewer.hunkCount) multi=\(store.currentProject?.selectedChangeIDs.count ?? 0) undo=\(store.undoStack.count) toast=\(store.toast ?? "-") dialog=\(store.dialog?.title ?? "-") included=\(store.currentProject?.includedChanges.count ?? -1) message=\(store.currentProject?.commitMessage.debugDescription ?? "-") lastCommit=\(store.currentProject?.lastCommit?.shortHash ?? "-") termVisible=\(store.terminals.isVisible)\n".utf8))
        case "autoscroll":
            // "autoscroll:5" or "autoscroll:5:100" — scrolls for that many seconds at 12 (or the given)
            // points per 120 Hz tick, driven by the run loop like a real scroll.
            let pieces = argument.split(separator: ":").compactMap { Double($0) }
            let until = CACurrentMediaTime() + (pieces.first ?? 3)
            let step = CGFloat(pieces.count > 1 ? pieces[1] : 12)
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { timer in
                MainActor.assumeIsolated { store.viewer.container?.scrollBy(dx: 0, dy: step) }
                if CACurrentMediaTime() > until { timer.invalidate() }
            }
            RunLoop.main.add(timer, forMode: .common)
        case "hidelist": store.toggleMaximizeViewer()
        case "layout":
            // "layout:terminalRight": lays the window out by that floor plan (#43).
            if let preset = WindowLayout.Preset(rawValue: argument) { store.setLayout(preset) }
        case "switch", "alone":
            // "switch:viewer" clicks that part's switch; "alone:terminal" ⌥-clicks it.
            if let region = WindowLayout.Region(rawValue: argument) { store.clickSwitch(region, alone: parts[0] == "alone") }
        case "layoutstate":
            let shape = store.layoutShape
            let parts = shape.rects.map { region, _ in region.rawValue }.joined(separator: ",")
            let focus = store.keyboardRegion?.rawValue ?? "-"
            FileHandle.standardError.write(Data("layout: \(store.settings.layout.rawValue) shown=\(parts) host=\(shape.switchesHost?.rawValue ?? "-") topLeft=\(shape.topLeft?.rawValue ?? "-") focus=\(focus) toast=\(store.toast ?? "-")\n".utf8))
            let flow = store.layoutFlow
            let active = store.activeCustomLayout
            let editor = flow.editor
            let hidden = (editor?.draft.hidden ?? store.currentHiddenSet).map(\.rawValue).sorted().joined(separator: ",")
            let planLine = store.layoutDisplayPlan?.treeLine ?? "-"
            let dragLine: String
            if let drag = flow.drag {
                dragLine = "\(drag.region.rawValue)/\(drag.mode == .edit ? "edit" : "quick") lifted=\(drag.lifted) target=\(drag.target?.rawValue ?? "-") side=\(drag.side?.rawValue ?? "-") valid=\(drag.valid)"
            } else {
                dragLine = "-"
            }
            let dividerLine: String
            if let divider = flow.dividerDrag {
                dividerLine = "\(divider.divider.identity) edit=\(divider.isEdit) changed=\(divider.changed)"
            } else {
                dividerLine = "-"
            }
            let deletedNames = flow.deleted.map(\.removed.layout.name).joined(separator: ",")
            let toolbar = flow.toolbarOrigin.map { "\(Int($0.x)),\(Int($0.y))" } ?? "default"
            let toolbarFrame = flow.toolbarFrame == .zero ? "-" : "\(Int(flow.toolbarFrame.minX)),\(Int(flow.toolbarFrame.minY)),\(Int(flow.toolbarFrame.width)),\(Int(flow.toolbarFrame.height))"
            let detail = "  custom: active=\(active?.id ?? "-") name=\(active?.name ?? "-") editing=\(editor != nil) new=\(editor?.isNew ?? false) editingName=\(editor?.draft.name ?? "-") hidden=[\(hidden)] folded=\(editor?.draft.graphFolded ?? store.graphFolded) presetFolded=\(store.settings.presetGraphFolded) undo=\(editor?.undoStack.count ?? 0) redo=\(editor?.redoStack.count ?? 0) drag=[\(dragLine)] divider=[\(dividerLine)] modifier=\(store.settings.layoutLibrary.modifier.rawValue) modifierHeld=\(flow.modifierHeld) quickHover=\(flow.quickHover?.rawValue ?? "-") editHover=\(flow.editHover?.rawValue ?? "-") toolbar=\(toolbar) toolbarFrame=\(toolbarFrame) deleted=[\(deletedNames)] plan=\(planLine)\n"
            FileHandle.standardError.write(Data(detail.utf8))
            // Where the dividers are in this window (points from the top-left), and which window has the keyboard.
            if let bounds = store.window?.contentView?.bounds {
                let workspace = StoreLayoutDebug.bounds(store)
                let solved: WindowLayout.Solution
                if store.layoutDisplayPlan != nil {
                    solved = store.layoutSolution(in: workspace, header: store.titlebarHeight + 1)
                } else {
                    solved = WindowLayout.solve(store.settings.layout, shown: store.shownRegions, in: CGRect(origin: .zero, size: bounds.size),
                                                sizes: store.settings.layoutSizes, header: store.titlebarHeight + 1)
                }
                let lines = solved.dividers.map { "\($0.identity)@\(Int($0.line.midX)),\(Int($0.line.midY))=\(Int($0.length))" }.joined(separator: " ")
                let key = NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "none"
                FileHandle.standardError.write(Data("  dividers: \(lines) key=\(key)\n".utf8))
                let rects = solved.rects.map { region, rect in
                    "\(region.rawValue)=\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
                }.joined(separator: " ")
                FileHandle.standardError.write(Data("  rects: \(rects) bounds=\(Int(workspace.width))x\(Int(workspace.height)) anchor=\(store.viewer.container?.pendingReadingAnchor.map { "\($0.row):\(String(format: "%.2f", $0.fraction)):\($0.edge.rawValue)" } ?? "-") scrollY=\(Int(store.viewer.container?.scrollY ?? -1))\n".utf8))
            }
        case "newlayout": _ = store.startNewCustomLayout()
        case "editlayout": _ = store.startEditingCustomLayout()
        case "cancellayout":
            if store.layoutFlow.drag != nil || store.layoutFlow.dividerDrag != nil {
                store.cancelLayoutGesture()
            } else {
                store.cancelLayoutEdit()
            }
        case "donelayout": _ = store.finishLayoutEdit()
        case "editname": store.setLayoutEditName(argument)
        case "layoutundo": _ = store.undoLayoutEdit()
        case "layoutredo": _ = store.redoLayoutEdit()
        case "editvisibility":
            if let region = WindowLayout.Region(rawValue: argument) { store.editToggleRegion(region) }
        case "selectlayout":
            if store.settings.layoutLibrary.layout(argument) != nil {
                store.selectCustomLayout(argument)
            } else if let preset = WindowLayout.Preset(rawValue: argument) {
                store.selectPresetLayout(preset)
            }
        case "renamecustom":
            let halves = argument.split(separator: ":", maxSplits: 1).map(String.init)
            if halves.count == 2 { _ = store.renameCustomLayout(halves[0], to: halves[1]) }
        case "copycustom":
            let halves = argument.split(separator: ":", maxSplits: 1).map(String.init)
            if halves.count == 2 { _ = store.copyCustomLayout(halves[0], named: halves[1]) }
        case "deletecustom": store.deleteCustomLayout(argument)
        case "undodelete": store.undoDeleteCustomLayout()
        case "dismissdelete": store.dismissDeletionNotice()
        case "layoutmodifier":
            switch argument {
            case "option": store.layoutModifierFlagsChanged(.option)
            case "shift": store.layoutModifierFlagsChanged(.shift)
            case "none": store.layoutModifierFlagsChanged([])
            case "setoption": store.setLayoutModifier(.option)
            case "setshift": store.setLayoutModifier(.shift)
            default: break
            }
        case "quickundo": store.undoQuickLayoutMove()
        case "layoutdrag", "quickcancel":
            // "layoutdrag:terminal:viewer:left" drags a panel in the active custom layout (quick) or the draft (edit)
            // from its header/centre onto that side of a target panel, through the same handlers the window uses.
            let pieces = argument.split(separator: ":").map(String.init)
            let bounds = StoreLayoutDebug.bounds(store)
            guard pieces.count >= 1, let region = WindowLayout.Region(rawValue: pieces[0]) else { break }
            let editing = store.isEditingLayout
            let quick = !editing && store.activeCustomLayout != nil
            if quick {
                let flags: NSEvent.ModifierFlags = store.settings.layoutLibrary.modifier == .option ? .option : .shift
                store.layoutModifierFlagsChanged(flags)
            }
            guard let before = store.currentLayoutSolution(),
                  let panel = before.rect(region) else {
                FileHandle.standardError.write(Data("layoutdrag: no panel \(region.rawValue) in layout\n".utf8))
                break
            }
            let start: CGPoint
            if editing {
                start = CGPoint(x: panel.midX, y: panel.midY)
            } else if let header = store.layoutHeaderRect(for: region, in: before) {
                start = CGPoint(x: header.midX, y: header.midY)
            } else {
                start = CGPoint(x: panel.midX, y: panel.midY)
            }
            store.layoutMouseMoved(to: start)
            store.layoutMouseDown(at: start)
            let nudge = CGPoint(x: min(bounds.maxX - 2, start.x + 9), y: min(bounds.maxY - 2, start.y + 9))
            store.layoutMouseDragged(to: nudge)
            if parts[0] == "quickcancel" {
                store.layoutModifierFlagsChanged([])
                store.layoutMouseUp(at: nudge)
                break
            }
            guard pieces.count >= 3, let target = WindowLayout.Region(rawValue: pieces[1]),
                  let side = WindowLayout.DockSide(rawValue: pieces[2]),
                  let live = store.layoutFlow.drag?.livePlan else {
                store.layoutMouseUp(at: nudge)
                if quick { store.layoutModifierFlagsChanged([]) }
                break
            }
            let liveSolution = WindowLayout.solve(live, shown: store.shownRegions, in: bounds, header: store.titlebarHeight + 1)
            guard let targetRect = liveSolution.rect(target) else {
                FileHandle.standardError.write(Data("layoutdrag: no target \(target.rawValue) after lifting\n".utf8))
                store.layoutMouseUp(at: nudge)
                if quick { store.layoutModifierFlagsChanged([]) }
                break
            }
            let goal = WindowLayout.sidePoint(in: targetRect, side: side)
            store.layoutMouseDragged(to: goal)
            store.layoutMouseUp(at: goal)
            if quick { store.layoutModifierFlagsChanged([]) }
        case "layoutdividerdrag":
            // "layoutdividerdrag:<index in the current solution>:<points moved>"
            let pieces = argument.split(separator: ":").compactMap { Int($0) }
            guard pieces.count == 2, let solution = store.currentLayoutSolution(),
                  solution.dividers.indices.contains(pieces[0]) else { break }
            let divider = solution.dividers[pieces[0]]
            store.layoutDividerDragged(divider, translation: 0)
            store.layoutDividerDragged(divider, translation: CGFloat(pieces[1]))
            store.layoutDividerDragged(divider, translation: nil)
        case "layouttoolbar":
            // "layouttoolbar:x,y" moves the editor toolbar to that origin in layout points.
            let xy = argument.split(separator: ",").compactMap { Double($0) }
            if xy.count == 2, store.isEditingLayout {
                store.layoutFlow.toolbarOrigin = CGPoint(x: xy[0], y: xy[1])
            }
        case "layouttoolbarmove":
            // "layouttoolbarmove:dx,dy" nudges the toolbar from where it is.
            let d = argument.split(separator: ",").compactMap { Double($0) }
            if d.count == 2, store.isEditingLayout {
                let bounds = StoreLayoutDebug.bounds(store)
                let current = store.layoutToolbarOrigin(size: store.layoutFlow.toolbarFrame.size, in: bounds)
                store.layoutFlow.toolbarOrigin = store.clampedLayoutToolbarOrigin(CGPoint(x: current.x + d[0], y: current.y + d[1]),
                                                                                 size: store.layoutFlow.toolbarFrame.size, in: bounds)
            }
        case "layoutdeletenotice":
            FileHandle.standardError.write(Data("layoutnotice: shown=\(store.layoutFlow.hasDeletedNotice) paused=\(store.layoutFlow.deletionPaused) names=\(store.layoutFlow.deleted.map(\.removed.layout.name).joined(separator: ","))\n".utf8))
        case "layoutpause":
            if argument == "pause" { store.pauseDeletionNotice() } else { store.resumeDeletionNotice() }
        case "minimap": if store.settings.showMinimap != (argument != "off") { store.viewer.toggleMinimap() } // "minimap:on|off" (#126)
        case "codecursor": if let cursor = CodeCursor(rawValue: argument) { store.viewer.setCodeCursor(cursor) } // "codecursor:block|bar|underline" (#128)
        case "wrap": if store.settings.wrapLines != (argument != "off") { store.viewer.toggleWrap() }
        case "foldlines": if store.settings.foldUnchanged != (argument != "off") { store.viewer.toggleFolding() } // "foldlines:on|off" (#22)
        case "foldcontext":
            // "foldcontext:5": the lines kept around changes.
            store.viewer.changeFoldContext(by: (Int(argument) ?? 3) - store.settings.foldContext)
        case "foldstate":
            let canvas = store.viewer.container?.canvas
            let folds = canvas?.folds.map { "\($0.lines.lowerBound + 1)-\($0.lines.upperBound)" }.joined(separator: " ") ?? "-"
            let bars = (0..<(canvas?.folds.count ?? 0)).compactMap { i in canvas?.foldBarRect(i).map { "\(i)@\(Int($0.minY))" } }
            FileHandle.standardError.write(Data("folds: on=\(store.settings.foldUnchanged) context=\(store.settings.foldContext) [\(folds)] bars=\(bars) height=\(Int(canvas?.documentSize(viewport: .zero).height ?? -1)) caret=\(canvas?.editSelection.map { "\($0.head.row + 1)" } ?? "-")\n".utf8))
        case "foldclick":
            // "foldclick:1": clicks the bar of fold 1 (counting from 0), as the canvas's mouse handling gets it.
            guard let window = store.window, let canvas = store.viewer.container?.canvas,
                  let rect = canvas.foldBarRect(Int(argument) ?? 0, side: .right) else {
                FileHandle.standardError.write(Data("foldclick: no bar in view\n".utf8))
                break
            }
            let location = canvas.convert(NSPoint(x: rect.minX + 60, y: rect.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    type == .leftMouseDown ? canvas.handleMouseDown(event) : canvas.handleMouseUp(event)
                }
            }
        case "blockclick", "blockhover":
            // "blockclick:12" clicks the arrow of the block that starts on line 12 (1-based) of the right side, as the
            // canvas's mouse handling gets it; "blockclick:12:left" on the left; "blockhover:…" moves the pointer there (#114).
            let halves = argument.split(separator: ":")
            let side: Side = halves.count > 1 && halves[1] == "left" ? .left : .right
            guard let window = store.window, let canvas = store.viewer.container?.canvas, let line = halves.first.flatMap({ Int($0) }),
                  let point = canvas.arrowPoint(line: line - 1, side: side) else {
                FileHandle.standardError.write(Data("\(parts[0]): no arrow in view\n".utf8))
                break
            }
            let location = canvas.convert(point, to: nil)
            let types: [NSEvent.EventType] = parts[0] == "blockclick" ? [.leftMouseDown, .leftMouseUp] : [.mouseMoved]
            for type in types {
                if let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
                                                  pressure: type == .mouseMoved ? 0 : 1) {
                    switch type {
                    case .leftMouseDown: canvas.handleMouseDown(event)
                    case .leftMouseUp: canvas.handleMouseUp(event)
                    default: canvas.handleMouseMoved(event)
                    }
                }
            }
        case "blockstate":
            let canvas = store.viewer.container?.canvas
            let folds = canvas?.folds.map { "\($0.lines.lowerBound + 1)-\($0.lines.upperBound)\($0.change.map { ":\($0)" } ?? "")" }.joined(separator: " ") ?? "-"
            let blocks = canvas?.foldedBlocks.sorted { ($0.side.rawValue, $0.header) < ($1.side.rawValue, $1.header) }
                .map { "\($0.side == .left ? "L" : "R")\($0.header + 1)" }.joined(separator: " ") ?? "-"
            let bars = (0..<(canvas?.folds.count ?? 0)).compactMap { i in canvas?.foldBarRect(i).map { "\(i)@\(Int($0.minY))" } }
            FileHandle.standardError.write(Data("blocks: folded=[\(blocks)] folds=[\(folds)] bars=\(bars) caret=\(canvas?.editSelection.map { "\($0.head.row + 1):\($0.head.column)" } ?? "-")\n".utf8))
        // Git graph
        case "graph": store.toggleGitGraph()
        case "graphpin": if argument.isEmpty || store.graphVisible != (argument == "on") { store.toggleGraph() } // "graphpin:on|off" (#165)
        case "graphfold": store.setGraphFolded(argument != "off") // "graphfold:on|off"
        case "treetab": store.setTreeInList(argument != "off") // "treetab:on|off" (#167)
        case "graphshow": if store.popup != .gitGraph { store.toggleGitGraph() } // opens it unless it is open already
        case "graphmax":
            // "graphmax:on" / "graphmax:off", as the dropdown's Maximize / Restore button; "graphmax" toggles.
            if argument.isEmpty || store.settings.gitGraphMaximized != (argument == "on") { store.toggleGitGraphMaximized() }
        case "graphbranches":
            // "graphbranches:320" sets the branch list's width as a drag would; "graphbranches:reset" as a double-click.
            store.settings.gitGraphBranchesWidth = Double(argument)
            store.settings.save()
        case "graphfavorites":
            let names = store.gitGraph.refs.filter { store.gitGraph.isFavorite($0) }.map(\.name).sorted()
            FileHandle.standardError.write(Data("graphfavorites: \(names.joined(separator: " "))\n".utf8))
        case "graphbranchfocus": store.gitGraph.focusBranches()
        case "graphfavorite":
            if let ref = store.gitGraph.refs.first(where: { $0.name == argument }) { store.gitGraph.toggleFavorite(ref) }
        case "graphbranchfilter":
            store.gitGraph.branchFilter = argument
        case "graphgroup":
            // "graphgroup:local:feature/team" toggles a path exactly as a group-row click.
            if let row = store.gitGraph.branchRows.first(where: { $0.id == "group:" + argument || $0.id == "section:" + argument }) {
                store.gitGraph.pick(row)
            }
        case "graphbranchrows":
            let rows = store.gitGraph.branchRows.map { "\($0.depth):\($0.id)" }
            FileHandle.standardError.write(Data("graphbranchrows: \(rows.joined(separator: " "))\n".utf8))
        case "graphscope":
            // "graphscope:all", or a full ref name: as a click on that row of the branch list.
            let id = argument == "all" ? "scope:all" : (argument == "head" ? "scope:head" : "ref:" + argument)
            if let row = store.gitGraph.branchRows.first(where: { $0.id == id }) { store.gitGraph.pick(row) }
        case "graphscopes":
            // "graphscopes:refs/heads/a,refs/heads/b": as ⌘-clicks on those rows of the branch list (#73).
            let model = store.gitGraph
            let ids = Set(argument.split(separator: ",").map { "ref:" + $0 })
            if let first = model.branchRows.first(where: { ids.contains($0.id) }) { model.pick(first) }
            model.pick(rows: ids, in: model.branchRows)
            FileHandle.standardError.write(Data("graphscopes: \(model.scopeTitle)\n".utf8))
        case "logref":
            // "logref:refs/heads/x": ticks or unticks that branch in the Log's branch menu (#73).
            store.currentProject?.toggleLogRef(argument)
        case "branchmenulog":
            // Prints the Log's branch menu (#73), ticked items with ✓.
            guard let project = store.currentProject else { break }
            Task { @MainActor in
                let refs = (try? await Git.refs(in: project.url)) ?? []
                let items = LogBranchMenu.menu(for: project, refs: refs).items.map { $0.isSeparatorItem ? "—" : ($0.state == .on ? "✓" : "") + $0.title }
                FileHandle.standardError.write(Data("branchmenulog: \(items)\n".utf8))
            }
        case "graphquery":
            // "graphquery:fix": types that into the Git graph's search box (#78); "graphquery:" empties it.
            store.gitGraph.search(argument)
        case "graphauthor":
            // "graphauthor:ada@example.com" (or a name without an address) as picked in the author menu; "graphauthor:" is All Authors.
            store.gitGraph.filter(by: argument.isEmpty ? nil : argument.contains("@") ? LogAuthor(name: "", email: argument) : LogAuthor(name: argument, email: ""))
        case "graphrows":
            // Prints what the graph lists: each commit, the lane of its dot, and the commits its lines lead to.
            let model = store.gitGraph
            let rows = model.rows.prefix(20).map { row in
                let leads = (model.linkedParents(of: row.id) ?? row.commit.parents).map { String($0.prefix(7)) }.joined(separator: "+")
                return "\(row.commit.subject)@\(row.column)→[\(leads)]"
            }
            FileHandle.standardError.write(Data("graphrows: filtering=\(model.isFiltering) loading=\(model.isLoading) capped=\(model.isCapped) part=\(model.searchedPart) \(rows.joined(separator: " "))\n".utf8))
        case "graphdetails":
            // Prints the commit details on the graph's right (#77); "graphdetails:on" / "graphdetails:off" shows or hides them.
            if argument == "on" || argument == "off" {
                store.settings.gitGraphDetails = argument == "on"
                store.settings.save()
                break
            }
            let model = store.gitGraph
            let details = model.details.map { "\($0.hash.prefix(7)) message=\($0.message.replacingOccurrences(of: "\n", with: "⏎")) files=\($0.files.map(\.path))" } ?? "none"
            FileHandle.standardError.write(Data("graphdetails: shown=\(store.settings.gitGraphDetails) selected=\(model.selectedCommitID?.prefix(7) ?? "-") \(details)\n".utf8))
        case "graphfile":
            // "graphfile:<path>": a click on that file in the graph's commit details, which opens its diff in the Log (#77).
            let model = store.gitGraph
            if let id = model.selectedCommitID, let file = model.details?.files.first(where: { $0.path == argument }) {
                store.showCommitInLog(id, file: file)
            } else {
                FileHandle.standardError.write(Data("graphfile: no file \(argument)\n".utf8))
            }
        case "graphpick":
            // "graphpick:3": a click on that row of the graph. Docked, the commit shows below it (#179).
            if let index = Int(argument), store.gitGraph.rows.indices.contains(index) {
                store.gitGraph.pick(store.gitGraph.rows[index].id)
                store.graphCommitPicked()
            }
        case "loglist": store.toggleLogListWithGraph() // the commits in the Log too, below a docked graph (#179), or no more
        case "graphopen":
            if let id = store.gitGraph.selectedCommitID { store.showCommitInLog(id) }
        case "graphmenuitem":
            // "graphmenuitem:<title prefix>": runs that item of the selected row's right-click menu in the Git graph.
            let model = store.gitGraph
            guard let id = model.selectedCommitID, let row = model.rows.first(where: { $0.id == id }) else {
                FileHandle.standardError.write(Data("graphmenuitem: no row picked\n".utf8))
                break
            }
            let menu = model.contextMenu(for: row)
            if let item = menu.items.first(where: { $0.title.hasPrefix(argument) }), item.isEnabled, let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            } else {
                let titles = menu.items.map { $0.isSeparatorItem ? "—" : ($0.isEnabled ? $0.title : "(\($0.title))") }
                FileHandle.standardError.write(Data("graphmenuitem: no enabled item \(argument) in \(titles)\n".utf8))
            }
        case "chipclick", "chiprightclick":
            // "chipclick:feature/cart" double-clicks that label in the Git graph; "chiprightclick:feature/cart" right-clicks it.
            guard let content = store.window?.contentView, let point = chipPoint(argument, in: content) else {
                FileHandle.standardError.write(Data("\(parts[0]): no label \(argument)\n".utf8))
                break
            }
            perform("\(parts[0] == "chipclick" ? "doubleclick" : "rightclick"):\(point.x),\(point.y)", store: store)
        case "cursorstate":
            let cursor = NSCursor.current
            let name = cursor === NSCursor.arrow ? "arrow" : cursor === NSCursor.iBeam ? "iBeam" : cursor === NSCursor.pointingHand ? "hand" : "other"
            FileHandle.standardError.write(Data("cursor: \(name)\n".utf8))
        case "coveredstate":
            FileHandle.standardError.write(Data("covered: \(store.viewer.container.map { "\($0.canvas.isCovered)" } ?? "no viewer")\n".utf8))
        case "graphstate":
            let model = store.gitGraph
            let lanes = model.rows.prefix(12).map { "\($0.commit.shortHash)@\($0.column)" }.joined(separator: " ")
            FileHandle.standardError.write(Data("graph: scope=\(model.scopeTitle) rows=\(model.rows.count) lanes=\(model.laneCount) refs=\(model.refs.count) selected=\(model.selectedCommitID?.prefix(7) ?? "-") branch=\(model.selectedBranchID ?? "-") [\(lanes)]\n".utf8))
            let width = store.settings.gitGraphBranchesWidth.map { "\(Int($0))" } ?? "usual"
            FileHandle.standardError.write(Data("graph: maximized=\(store.settings.gitGraphMaximized) branchesWidth=\(width) checkedOut=\(model.checkedOut.sorted())\n".utf8))
        // Commit
        case "include", "exclude":
            if let project = store.currentProject {
                project.setIncluded(parts[0] == "include", project.changes.filter { $0.path == argument })
            }
        case "commitmsg":
            // "\n" in the argument becomes a line break.
            store.currentProject?.commitMessage = argument.replacingOccurrences(of: "\\n", with: "\n")
        case "focuscommit": store.focusCommitMessage()
        case "docommit": store.commitCurrent()
        case "amend":
            // "amend:on", "amend:off"
            store.setAmend(argument != "off")
        case "amendstate":
            if let project = store.currentProject {
                FileHandle.standardError.write(Data("amend: on=\(project.amend) pushed=\(project.amendPushedTo) message=\(project.commitMessage.debugDescription) lastCommit=\(project.lastCommit?.shortHash ?? "-") amended=\(project.lastCommit?.amended?.prefix(7) ?? "-") toast=\(store.toast ?? "-")\n".utf8))
            }
        case "undocommit": store.undoLastCommit()
        case "logstate":
            if let project = store.currentProject {
                let history = project.history.map { "\($0.label)@\($0.rev.prefix(7))" } ?? "-"
                let subjects = project.commits.prefix(8).map(\.subject)
                FileHandle.standardError.write(Data("log: tab=\(project.tab.rawValue) commits=\(project.commits.count) selected=\(project.selectedCommitID?.prefix(7) ?? "-") ref=\(project.logRefs.isEmpty ? "-" : project.logRefs.joined(separator: ",")) all=\(project.logAllBranches) author=\(project.logAuthor?.label ?? "-") files=\(project.commitFiles.count) paths=\(project.commitFiles.map(\.path)) file=\(project.selectedCommitFileID ?? "-") history=\(history) subjects=\(subjects) viewer=\(describeViewer(store))\n".utf8))
            }
        // History, Annotate, comparing
        case "annotate": store.viewer.toggleAnnotate()
        case "annostate":
            let viewer = store.viewer
            let annotations = viewer.container?.canvas.annotations
            var labels: [String] = []
            if let annotations {
                for line in annotations.lines.indices where labels.count < 8 && annotations.isRunStart(line) {
                    if let entry = annotations.entry(atLine: line) { labels.append("\(line + 1):\(entry.label)") }
                }
            }
            FileHandle.standardError.write(Data("annotate: on=\(viewer.annotating) busy=\(viewer.isBlaming) entries=\(annotations?.entries.count ?? -1) lines=\(annotations?.lines.count ?? -1) committed=\(annotations?.lines.filter { $0 >= 0 }.count ?? -1) columns=\(annotations?.columns ?? -1) ms=\(Int(viewer.blameMilliseconds)) hover=\(viewer.annotationHover.map { "\($0.entry.shortHash)@\(Int($0.anchor.x)),\(Int($0.anchor.y))" } ?? "-") labels=\(labels) focus=\(viewer.container?.canvas.focusLine.map { "\($0.line + 1)" } ?? "-") top=\(viewer.container.map { $0.canvas.topLinePosition().line + 1 } ?? -1) revisionView=\(store.currentProject?.revisionView != nil) editable=\(viewer.editor != nil) viewer=\(describeViewer(store))\n".utf8))
        case "annoclick", "annohover":
            // "annoclick:12": a real click on line 12's label in the Annotate column ("annohover:12": the pointer moves there).
            guard let canvas = store.viewer.container?.canvas, let window = store.window,
                  let point = canvas.annotationPoint(line: (Int(argument) ?? 1) - 1) else {
                FileHandle.standardError.write(Data("annoclick: no label there\n".utf8))
                break
            }
            let location = canvas.convert(point, to: nil)
            CodeCanvasView.keepsHoverOnExit = true
            // The first move into a tracking area only enters it; a second one is what reports the position.
            let types: [NSEvent.EventType] = parts[0] == "annohover" ? [.mouseMoved, .mouseMoved] : [.leftMouseDown, .leftMouseUp]
            for (index, type) in types.enumerated() {
                let location = NSPoint(x: location.x + (index == 0 && type == .mouseMoved ? -1 : 0), y: location.y)
                if let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                  clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .mouseMoved ? 0 : 1) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
        case "history": if let project = store.currentProject { store.showHistory(path: argument, in: project) }
        case "folderhistory": if let project = store.currentProject { store.showFolderHistory(path: argument, in: project) }
        case "historyfile": store.showHistoryForCurrentFile()
        case "historysel": store.showHistoryForSelection()
        case "endhistory": store.endHistory()
        case "selectleft":
            // "selectleft:3-5" selects whole rows in the left pane.
            let bounds = argument.split(separator: "-").compactMap { Int($0) }
            if bounds.count == 2, let canvas = store.viewer.container?.canvas {
                canvas.selection = TextSelection(pane: .left, anchor: TextPosition(row: bounds[0], column: 0),
                                                 head: TextPosition(row: bounds[1], column: 1))
            }
        case "compare":
            // "compare:refs/heads/main|main|fork" — fork: from where HEAD and it forked.
            let bits = argument.split(separator: "|").map(String.init)
            if let target = bits.first {
                store.compare(with: target, title: bits.count > 1 ? bits[1] : target, forkPoint: bits.count > 2 && bits[2] == "fork")
            }
        case "compare2":
            // "compare2:HEAD~3|HEAD": two commits compared with each other, the first on the left.
            let bits = argument.split(separator: "|").map(String.init)
            guard bits.count == 2, let project = store.currentProject else { break }
            Task { @MainActor in
                guard let older = await Git.commit(bits[0], in: project.url), let newer = await Git.commit(bits[1], in: project.url) else {
                    FileHandle.standardError.write(Data("compare2: no such commits\n".utf8))
                    return
                }
                store.compareCommits(older, newer, in: project)
            }
        case "logpick":
            // "logpick:0,3": ⌘-click rows of the Log, then print the first one's right-click menu.
            guard let project = store.currentProject else { break }
            let picked = argument.split(separator: ",").compactMap { Int($0) }.filter(project.commits.indices.contains)
            guard let first = picked.first else { break }
            project.selectedCommitID = project.commits[first].hash
            project.selectedCommitIDs = Set(picked.map { project.commits[$0].hash })
            let titles = store.logCommitMenu(project.commits[first], in: project).items.map { $0.isSeparatorItem ? "—" : ($0.isEnabled ? $0.title : "(\($0.title))") }
            FileHandle.standardError.write(Data("logmenu: \(titles)\n".utf8))
        case "logmenuitem":
            // "logmenuitem:<title prefix>": runs that item of the first picked commit's menu.
            guard let project = store.currentProject, let id = project.selectedCommitID,
                  let commit = project.commits.first(where: { $0.hash == id }) else { break }
            let menu = store.logCommitMenu(commit, in: project)
            if let item = menu.items.first(where: { $0.title.hasPrefix(argument) }), item.isEnabled, let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            } else {
                FileHandle.standardError.write(Data("logmenuitem: no enabled item \(argument)\n".utf8))
            }
        case "graphmulti":
            // "graphmulti:0,2": ⌘-click rows of the open Git graph, then print the first one's right-click menu.
            let model = store.gitGraph
            let picked = argument.split(separator: ",").compactMap { Int($0) }.filter(model.rows.indices.contains)
            guard let first = picked.first else { break }
            model.selectedCommitID = model.rows[first].id
            model.selectedCommitIDs = Set(picked.map { model.rows[$0].id })
            let titles = model.contextMenu(for: model.rows[first]).items.map { $0.isSeparatorItem ? "—" : ($0.isEnabled ? $0.title : "(\($0.title))") }
            FileHandle.standardError.write(Data("graphmenu: \(titles)\n".utf8))
        case "listdrag", "listdraghold":
            // "listdrag:x1,y1,x2,y2" in window points from the top-left: press, drag and release, queued as real events.
            // "listdraghold:…" does not let go, to see what a drag shows on its way.
            guard let window = store.window, let content = window.contentView else { break }
            let v = argument.split(separator: ",").compactMap { Double($0) }
            guard v.count == 4 else { break }
            func point(_ x: Double, _ y: Double) -> NSPoint { NSPoint(x: x, y: content.bounds.height - y) }
            let steps: [(NSEvent.EventType, NSPoint)] = [
                (.leftMouseDown, point(v[0], v[1])),
                (.leftMouseDragged, point(v[0] + 3, v[1] + 2)),
                (.leftMouseDragged, point((v[0] + v[2]) / 2, (v[1] + v[3]) / 2)),
                (.leftMouseDragged, point(v[2], v[3])),
                (.leftMouseUp, point(v[2], v[3])),
            ].dropLast(parts[0] == "listdraghold" ? 1 : 0)
            for (type, location) in steps {
                if let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
        case "clone":
            // "clone:https://…|/folder" clones a repository (#196), "clone:https://…" opens the dialog with it, "clone"
            // alone empty; "clone:42" shows the first one being cloned 42% downloaded, "clone:stop" stops it.
            let parts = argument.split(separator: "|").map(String.init)
            if argument == "stop" {
                store.clones.first?.stop()
            } else if let percent = Int(argument) {
                store.clones.first?.progress = .init(phase: .receiving, percent: percent, amount: "18.40 MiB, 3.20 MiB/s")
            } else if parts.count == 2 {
                store.clone(parts[0], into: URL(fileURLWithPath: parts[1]))
            } else {
                store.presentClone(argument)
            }
        case "addssh":
            // "addssh:me@server:/srv/app" adds a repository over SSH (#13), as the dialog does; "addssh" alone opens it.
            if argument.isEmpty { store.presentAddSSHProject() } else { store.addSSHProject(argument) }
        case "sshstate":
            let lines = store.projects.map { project in
                "\(project.key) remote=\(project.isRemote) loaded=\(project.hasLoaded) error=\(project.errorMessage ?? "-") branch=\(project.status.branch ?? "-") changes=\(project.changes.map { "\($0.kind.letter) \($0.path)\($0.additions.map { " +\($0)" } ?? "")" })"
            }
            FileHandle.standardError.write(Data(("ssh: selected=\(store.currentProject?.key ?? "-") viewer=\(describeViewer(store)) readOnly=\(store.viewer.document?.editing?.readOnlyReason ?? "-")\n" + lines.joined(separator: "\n") + "\n").utf8))
        case "insight":
            // The window counts as in front though others cover it: the repositories over SSH are looked at as often as
            // they are then.
            store.countsAsInFront = true
            store.visibilityChanged()
        case "comparepick":
            // "comparepick" for the working tree, "comparepick:main" as from the menu of the branch main.
            store.showComparePicker(for: argument.isEmpty ? nil : .init(name: "refs/heads/" + argument, title: argument, isBranch: true))
        case "endcompare": store.endComparison()
        case "comparecommits":
            // "comparecommits:newer|older" lists that side's commits in the Log, as a click on its count does (#37);
            // "comparecommits:end" goes back to HEAD's history.
            guard let project = store.currentProject else { break }
            if argument == "end" { store.endComparisonCommits(in: project) } else { store.showComparisonCommits(newerSide: argument != "older", in: project) }
        case "comparecommitsstate":
            if let project = store.currentProject {
                let counts = project.compareCounts.map { "newer=\($0.newer) older=\($0.older)" } ?? "-"
                let range = project.logRange.map { "\($0.include)^\($0.exclude) newer=\($0.newerSide)" } ?? "-"
                FileHandle.standardError.write(Data("comparecommits: counts=\(counts) range=\(range) tab=\(project.tab.rawValue) commits=\(project.commits.map(\.subject)) files=\(project.commitFiles.map(\.path))\n".utf8))
            }
        case "comparestate":
            if let project = store.currentProject {
                let comparison = project.comparison
                let files = project.compareChanges.map { "\($0.kind.letter) \($0.path)\($0.additions.map { " +\($0)" } ?? "")\($0.deletions.map { " -\($0)" } ?? "")" }
                FileHandle.standardError.write(Data("compare: target=\(comparison?.target ?? "-") title=\(comparison?.title ?? "-") base=\(comparison?.base.prefix(7) ?? "-") head=\(comparison?.head?.prefix(7) ?? "worktree") fork=\(comparison?.forkPoint ?? false) loading=\(project.isLoadingCompare) error=\(project.compareError ?? "-") files=\(files) selected=\(project.compareSelectedID ?? "-") viewer=\(describeViewer(store)) revert=\(store.viewer.canRevertHunks)\n".utf8))
            }
        case "quickstate":
            FileHandle.standardError.write(Data("quick: scope=\(store.quickOpen.scope) query=\(store.quickOpen.query.debugDescription) items=\(store.quickOpen.items.prefix(12).map(\.id)) selected=\(store.quickOpen.selected) merge=\(store.quickOpen.mergeOptions.arguments)\n".utf8))
        case "quicktype": store.quickOpen.query = argument
        case "quickpick": store.quickOpen.activate(Int(argument))
        case "mergeoptions":
            // "mergeoptions:squash,nocommit,noff": Git ▸ Merge…'s boxes (#133); "mergeoptions:" clears them.
            let names = Set(argument.split(separator: ",").map(String.init))
            store.quickOpen.mergeOptions = Git.MergeOptions(noFastForward: names.contains("noff"), squash: names.contains("squash"),
                                                            noCommit: names.contains("nocommit"))
        // Dialogs
        case "newworktree":
            // New Worktree… from the selected repository's menu (#104).
            if let project = store.currentProject { store.newWorktree(from: project) }
        case "removeworktree":
            // "removeworktree:<folder name>": Remove Worktree from that worktree's menu (#104).
            if let project = store.projects.first(where: { $0.url.lastPathComponent == argument }) { store.removeWorktree(project) }
        case "dialogok": store.answerDialog(confirmed: true)
        case "dialogcancel": store.answerDialog(confirmed: false)
        case "dialogsubmit": store.answerDialog(confirmed: true, text: argument)
        case "dialogsubmit2":
            // "dialogsubmit2:<first line>|<second line>": both lines of a dialog that asks for two (a remote's name and URL).
            let bits = argument.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            store.answerDialog(confirmed: true, text: bits.first ?? "", secondText: bits.count > 1 ? bits[1] : "")
        case "dialogitem":
            // "dialogitem:<item>:<button>": clicks one of an item's buttons (0-based).
            let v = argument.split(separator: ":").compactMap { Int($0) }
            store.answerDialogItemAction(item: v.first ?? 0, action: v.count > 1 ? v[1] : 0)
        case "remotes": store.manageRemotes()
        case "dialogalt": store.answerDialogAlternate()
        // The branch a push goes to or a pull comes from (#143): its button, and the pull's dialog.
        case "dialogtarget": store.changeDialogTarget()
        case "pulldialog": store.askToPull()
        case "dialogchoice": store.pickDialogChoice(Int(argument) ?? 0)
        case "dialogtoggle": store.toggleDialogOption()
        case "dialogstate":
            if let dialog = store.dialog {
                let problem = dialog.input.map { $0.problem(argument) ?? "ok" } ?? "-"
                FileHandle.standardError.write(Data("dialog: title=\(dialog.title.debugDescription) message=\(dialog.message.debugDescription) items=\(dialog.items.map(\.title)) confirm=\(dialog.confirmTitle) alternate=\(dialog.alternateTitle ?? "-") input=\(dialog.input != nil) problem(\(argument))=\(problem) choices=\(dialog.choices.map(\.title)) choice=\(dialog.choice) option=\(dialog.option.map { "\($0.title)=\($0.isOn)" } ?? "-") output=\((dialog.output ?? "-").prefix(300).debugDescription)\n".utf8))
                // Lines with buttons (the remotes), and the second line to type.
                if dialog.items.contains(where: { !$0.actions.isEmpty }) || dialog.secondInput != nil {
                    let lines = dialog.items.map { "\($0.isHeader ? "#" : "")\($0.title)=\($0.detail)[\($0.actions.map(\.symbol).joined(separator: ","))]" }
                    FileHandle.standardError.write(Data("dialog lines: \(lines) first=\((dialog.input?.text ?? "-").debugDescription) second=\((dialog.secondInput?.text ?? "-").debugDescription) secondProblem(\(argument))=\(dialog.secondInput.map { $0.problem(argument) ?? "ok" } ?? "-") tag=\(dialog.tag ?? "-")\n".utf8))
                }
            } else {
                FileHandle.standardError.write(Data("dialog: none\n".utf8))
            }
        // External editor (F4)
        case "editorlist":
            for editor in EditorDetection.installed() {
                FileHandle.standardError.write(Data("editor: \(editor.name) | \(editor.command)\n".utf8))
            }
        case "seteditor":
            // "seteditor:<command>" with {file}, {line}, {column}; empty forgets the editor.
            store.setEditor(argument.isEmpty ? nil : ExternalEditor(name: EditorCommand.name(of: argument), command: argument))
        case "addeditor":
            store.settings.editors.add(ExternalEditor(name: EditorCommand.name(of: argument), command: argument))
            store.settings.save()
        case "manageeditors": store.manageEditors()
        case "openeditor": store.openInEditor()
        case "chooseeditor": store.chooseEditor()
        case "editorcommand": store.editEditorCommand()
        case "editorstate":
            let canvas = store.viewer.container?.canvas
            let place = canvas.map { "\($0.editorLocation().line):\($0.editorLocation().column)" } ?? "-"
            let context = canvas?.contextEditorLocation.map { "\($0.line):\($0.column)" } ?? "-"
            FileHandle.standardError.write(Data("""
                editorstate: editor=\(store.settings.editors.first.map { "\($0.name) | \($0.command)" } ?? "-") \
                location=\(place) context=\(context) title=\(store.openInEditorTitle.debugDescription)

                """.utf8))
        // Branches and remotes
        case "fetch": store.fetch()
        case "pull":
            store.pull(mode: argument == "merge" ? .merge : argument == "rebase" ? .rebase : .configured)
        case "push": store.push()
        case "newbranch": store.newBranch(from: argument.isEmpty ? nil : argument, startTitle: argument.isEmpty ? nil : argument)
        case "checkout":
            // "checkout:refs/heads/feature", "checkout:refs/remotes/origin/x", "checkout:refs/tags/v1"
            guard let project = store.currentProject else { break }
            Task { @MainActor in
                guard let ref = ((try? await Git.refs(in: project.url)) ?? []).first(where: { $0.name == argument }) else {
                    FileHandle.standardError.write(Data("checkout: no ref \(argument)\n".utf8))
                    return
                }
                store.checkout(ref, in: project)
            }
        case "checkoutrev": store.checkoutRevision(argument, title: String(argument.prefix(7)))
        case "continueop": store.continueOperation()
        case "abortop": store.abortOperation()
        case "skipop": store.skipOperation()
        // Stash
        case "stash": store.stashChanges()
        case "stashes": store.showStashes()
        case "stashapply", "stashpop", "stashdrop":
            // Acts on the stash the list shows.
            guard let project = store.currentProject, let entry = project.comparison?.stash else {
                FileHandle.standardError.write(Data("stash: none shown\n".utf8))
                break
            }
            switch parts[0] {
            case "stashdrop": store.dropStash(entry, in: project)
            default: store.applyStash(entry, drop: parts[0] == "stashpop", in: project)
            }
        case "stashstate":
            guard let project = store.currentProject else { break }
            Task { @MainActor in
                let list = await Git.stashes(in: project.url)
                FileHandle.standardError.write(Data("stash: list=\(list.map { "\($0.name)=\($0.title)\($0.untracked != nil ? "+u" : "")" }) shown=\(project.comparison?.stash?.name ?? "-") files=\(project.compareChanges.map { "\($0.kind.letter) \($0.path)" }) changes=\(project.changes.map { "\($0.kind.letter) \($0.path)" }) toast=\(store.toast ?? "-")\n".utf8))
            }
        case "toastaction":
            // The toast's button ("Undo"), as if clicked.
            if let action = store.toastAction {
                store.dismissToast()
                action.handler()
            } else {
                FileHandle.standardError.write(Data("toastaction: none\n".utf8))
            }
        case "ignoremenu", "ignoremenuitem":
            // "ignoremenu:d:unversioned:.wiscode" prints what a Changes row's right-click offers to ignore, from the
            // same targets and items as the menu; "ignoremenuitem:<row id>|<title prefix>" runs one of them.
            let bits = argument.split(separator: "|", maxSplits: 1).map(String.init)
            guard let project = store.currentProject, let rowID = bits.first else { break }
            let row = ChangeRow(id: rowID, depth: 0, kind: .directory(name: "", count: 0))
            let menu = NSMenu()
            store.addIgnoreItems(store.ignoreTargets(for: row, in: project), in: project, to: menu)
            if bits.count == 2 {
                if let item = menu.items.first(where: { $0.title.hasPrefix(bits[1]) }), let action = item.action {
                    NSApp.sendAction(action, to: item.target, from: item)
                } else {
                    FileHandle.standardError.write(Data("ignoremenu: no item \(bits[1])\n".utf8))
                }
            } else {
                FileHandle.standardError.write(Data("ignoremenu: \(menu.items.map(\.title))\n".utf8))
            }
        case "branchpick":
            // "branchpick:refs/heads/x,refs/heads/y": what the list does on a click on the first and a ⌘-click on each
            // of the others, which reach a window only while it is key.
            let model = store.gitGraph
            let rows = model.branchRows
            let ids = argument.split(separator: ",").compactMap { name in rows.first { $0.id.hasSuffix("ref:" + name) }?.id }
            for (index, id) in ids.enumerated() {
                model.pick(rows: index == 0 ? [id] : model.selectedBranchIDs.union([id]), in: rows)
                model.pick(main: id, in: rows)
            }
        case "swapsides": if let project = store.currentProject { store.swapComparison(in: project) }
        case "branchmenu", "branchmenuitem":
            // "branchmenu:refs/heads/x" prints a branch's right-click menu in the Git graph;
            // "branchmenuitem:refs/heads/x|<title prefix>" runs one of its items.
            let bits = argument.split(separator: "|", maxSplits: 1).map(String.init)
            guard let project = store.currentProject, let name = bits.first else { break }
            Task { @MainActor in
                let refs = (try? await Git.refs(in: project.url)) ?? []
                guard let ref = refs.first(where: { $0.name == name }) else {
                    FileHandle.standardError.write(Data("branchmenu: no ref \(name)\n".utf8))
                    return
                }
                let model = store.gitGraph
                if model.projectID != project.id { model.prepare(for: project) }
                let row = model.branchRows.first { $0.id.hasSuffix("ref:" + ref.name) } ?? .init(id: "ref:" + ref.name, kind: .ref(ref))
                guard let menu = model.branchMenu(for: row) else { return }
                if bits.count == 2 {
                    if let item = menu.items.first(where: { $0.title.hasPrefix(bits[1]) }), item.isEnabled, let action = item.action {
                        NSApp.sendAction(action, to: item.target, from: item)
                    } else {
                        FileHandle.standardError.write(Data("branchmenu: no enabled item \(bits[1])\n".utf8))
                    }
                } else {
                    let titles = menu.items.map { $0.isSeparatorItem ? "—" : ($0.isEnabled ? $0.title : "(\($0.title))") }
                    FileHandle.standardError.write(Data("branchmenu: \(titles)\n".utf8))
                }
            }
        case "resolve":
            // "resolve:a.txt|ours", "|theirs", "|mark"
            let bits = argument.split(separator: "|").map(String.init)
            guard bits.count == 2, let project = store.currentProject else { break }
            switch bits[1] {
            case "ours": store.takeSide(.ours, path: bits[0], in: project)
            case "theirs": store.takeSide(.theirs, path: bits[0], in: project)
            default: store.markResolved(bits[0], in: project)
            }
        case "onlyconflicts":
            if let project = store.currentProject { store.showOnlyConflicts(argument != "off", in: project) }
        case "conflictpick":
            // "conflictpick:0|theirs": a conflict's button, as if clicked.
            let bits = argument.split(separator: "|").map(String.init)
            guard bits.count == 2, let index = Int(bits[0]) else { break }
            store.viewer.resolveConflict(index, choice: bits[1] == "ours" ? .ours : bits[1] == "both" ? .both : .theirs)
        case "threepanes": store.showThreePanes(argument != "off")
        case "answer":
            // "answer:0|ours|take", "answer:0|theirs|drop", "answer:all|theirs": the buttons of three panes, as if clicked.
            let bits = argument.split(separator: "|").map(String.init)
            guard bits.count > 1 else { break }
            let side: ConflictSide = bits[1] == "ours" ? .ours : .theirs
            if let index = Int(bits[0]) { store.viewer.answerConflict(index, side, take: bits.last != "drop") } else { store.viewer.answerOpenConflicts(side) }
        case "f7": store.viewer.stepDifference(argument == "back" ? -1 : 1)
        case "mergestate":
            guard let threeWay = store.viewer.threeWay else {
                FileHandle.standardError.write(Data("merge: none panes=\(store.viewer.container?.incoming == nil ? 2 : 3) count=\(store.viewer.conflictCount)\n".utf8))
                break
            }
            let conflicts = threeWay.merge.conflicts.map { "\($0.rows) \($0.isOpen ? "open" : "done") \($0.answer(.ours))/\($0.answer(.theirs))" }
            let bands = threeWay.bands.map { "\($0.rows) \($0.look)" }
            let caret = store.viewer.container?.canvas.editSelection?.head
            FileHandle.standardError.write(Data(("merge: open=\(threeWay.merge.openCount) conflicts=\(conflicts) bands=\(bands) caret=\(caret.map { "\($0.row):\($0.column)" } ?? "-") "
                + "dirty=\(store.viewer.isDirty) panes=\(store.viewer.container?.incoming == nil ? 2 : 3) toast=\(store.toast ?? "-")\n").utf8))
        case "conflictbase":
            guard let project = store.currentProject, let base = ConflictBase(rawValue: argument) else { break }
            project.conflictBase = base
            store.syncViewer()
        case "conflictstate":
            let viewer = store.viewer
            let blocks = ConflictBlock.find(in: viewer.document?.right.lines ?? [])
            FileHandle.standardError.write(Data("conflict: shows=\(viewer.showsConflicts) staged=\(viewer.showsStagedConflicts) reverts=\(viewer.canRevertHunks) count=\(viewer.conflictCount) blocks=\(blocks.map { "\($0.start)-\($0.end)" }) left=\(viewer.document?.leftTitle ?? "-") right=\(viewer.document?.rightTitle ?? "-") viewer=\(describeViewer(store)) dirty=\(viewer.isDirty)\n".utf8))
        case "autofetchnow": store.autoFetcher.runDue(force: true)
        case "refreshnow": store.currentProject?.refresh() // as a visible window does on a file event
        case "autofetchstate":
            FileHandle.standardError.write(Data(("autofetch: minutes=\(store.settings.autoFetchMinutes) running=\(store.autoFetcher.isRunning) "
                + "visible=\(store.isWindowVisible) fetching=\(AutoFetcher.fetchingCount)\n").utf8))
        case "opstate":
            if let project = store.currentProject {
                let s = project.status
                let conflicted = s.changes.filter { $0.kind == .conflicted }.map(\.path)
                FileHandle.standardError.write(Data("op: branch=\(s.branch ?? "detached") head=\(s.shortHead) upstream=\(s.upstream ?? "-") ahead=\(s.ahead) behind=\(s.behind) operation=\(s.operation?.rawValue ?? "-") conflicts=\(conflicted) activity=\(project.activity ?? "-") changes=\(s.changes.map { "\($0.kind.letter) \($0.path)" }) message=\(project.commitMessage.prefix(60).debugDescription) toast=\(store.toast ?? "-")\n".utf8))
            }
        case "closeterm":
            if let session = store.terminals.shown(in: store.currentProject) { store.terminals.close(session) }
        case "aboutsnap":
            // "aboutsnap:/out.png|/path/DiffCode.app": opens the About panel, with the licenses of that built app, and
            // saves a picture of it (it is a window of its own, which the window snapshot does not show).
            let bits = argument.split(separator: "|", maxSplits: 1).map(String.init)
            guard let out = bits.first else { break }
            let bundle = bits.count > 1 ? Bundle(url: URL(fileURLWithPath: bits[1])) ?? .main : .main
            NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "DiffCode", .credits: Acknowledgements.credits(in: bundle)])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let panel = NSApp.windows.first(where: { $0.isVisible && $0 !== store.window && $0 is NSPanel }),
                      let view = panel.contentView?.superview ?? panel.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    FileHandle.standardError.write(Data("aboutsnap: no panel\n".utf8))
                    return
                }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                FileHandle.standardError.write(Data("aboutsnap: \(Int(view.bounds.width))x\(Int(view.bounds.height))\n".utf8))
            }
        case "quit": NSApp.terminate(nil)
        case "backdrop":
            // "backdrop:FFFFFF": a plain window of that colour right behind the main one, standing in for a bright
            // wallpaper or window, to see what the translucent parts of the window pick up.
            guard let window = store.window, let hex = UInt32(argument, radix: 16) else { break }
            let backdrop = NSWindow(contentRect: window.frame.insetBy(dx: -40, dy: -40), styleMask: .borderless, backing: .buffered, defer: false)
            backdrop.backgroundColor = NSColor(hex: hex)
            backdrop.isReleasedWhenClosed = false
            backdrop.order(.below, relativeTo: window.windowNumber)
        case "click", "doubleclick", "altclick", "cmdclick", "shiftclick", "popclick":
            // "click:x,y" in window points from the top-left: a real left click, queued as the mouse would queue it.
            // Only reaches a window that is key, which a launched test run is. "doubleclick:x,y" clicks twice;
            // "altclick:x,y" holds ⌥ (a layout switch then shows its part alone, #43), "cmdclick" ⌘ and "shiftclick" ⇧;
            // "popclick:x,y" clicks in the popover that is open, from its top-left.
            let target = parts[0] == "popclick" ? NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)).contains("Popover") } : store.window
            guard let window = target, let content = window.contentView else {
                FileHandle.standardError.write(Data("\(parts[0]): no window\n".utf8))
                break
            }
            let xy = argument.split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2 else { break }
            // A popover's points count from the top of its whole window, arrow included, as `popshot` draws it.
            let height = parts[0] == "popclick" ? window.frame.height : content.bounds.height
            let location = NSPoint(x: xy[0], y: height - xy[1])
            let held: [String: NSEvent.ModifierFlags] = ["altclick": .option, "cmdclick": .command, "shiftclick": .shift]
            let flags = held[String(parts[0])] ?? []
            for count in parts[0] == "doubleclick" ? [1, 2] : [1] {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
            }
        case "move":
            // "move:x,y" in window points from the top-left: the pointer moves there, for hover effects.
            guard let window = store.window, let content = window.contentView else { break }
            let xy = argument.split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2 else { break }
            let location = NSPoint(x: xy[0], y: content.bounds.height - xy[1])
            if let event = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
                NSApp.postEvent(event, atStart: false)
            }
        case "rightclick":
            // "rightclick:x,y" in window points from the top-left: a real right-click, queued as the mouse would
            // queue it. The menu it opens is listed on stderr and closed again; "rightclick:x,y|<title prefix>" then
            // runs that item, as picking it would.
            guard let window = store.window, let content = window.contentView else { break }
            let bits = argument.split(separator: "|", maxSplits: 1).map(String.init)
            let pick = bits.count == 2 ? bits[1] : nil
            let xy = (bits.first ?? "").split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2 else { break }
            let location = NSPoint(x: xy[0], y: content.bounds.height - xy[1])
            let observer = MenuObserver()
            observer.token = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
                // Menus begin tracking on the main thread, and the timer below fires there too.
                nonisolated(unsafe) let menu = note.object as? NSMenu
                MainActor.assumeIsolated {
                    guard let menu else { return }
                    if let token = observer.token { NotificationCenter.default.removeObserver(token) }
                    menu.update()
                    let titles = menu.items.map { $0.isSeparatorItem ? "—" : $0.title + ($0.isEnabled ? "" : " (off)") }
                    FileHandle.standardError.write(Data("menu: \(titles)\n".utf8))
                    for item in menu.items {
                        guard let submenu = item.submenu else { continue }
                        submenu.delegate?.menuNeedsUpdate?(submenu)
                        FileHandle.standardError.write(Data("menu ▸ \(item.title): \(submenu.items.map { $0.isSeparatorItem ? "—" : $0.title })\n".utf8))
                    }
                    // The menu runs its own event loop; a delayed perform in the common modes still fires inside it.
                    menu.perform(#selector(NSMenu.cancelTrackingWithoutAnimation), with: nil, afterDelay: 0.2, inModes: [.common])
                    guard let pick else { return }
                    guard let item = menu.items.first(where: { !$0.isSeparatorItem && $0.isEnabled && $0.title.hasPrefix(pick) }),
                          let action = item.action else {
                        FileHandle.standardError.write(Data("rightclick: no item \(pick)\n".utf8))
                        return
                    }
                    // Once the menu has gone, as a picked item runs.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSApp.sendAction(action, to: item.target, from: item) }
                }
            }
            if let event = NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                NSApp.postEvent(event, atStart: false)
            }
        // Editing
        case "savedelay": ViewerModel.saveDelay = Double(argument) ?? 1
        case "assumekey":
            CodeCanvasView.assumeKeyWindow = true
            store.viewer.container?.canvas.needsDisplay = true
        case "firstresponder":
            // Who has the keyboard, and whether the Edit menu's Copy reaches it.
            let window = NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible }
            let responder = window?.firstResponder
            let copy = responder?.responds(to: #selector(NSText.copy(_:))) ?? false
            let selectAll = responder?.responds(to: #selector(NSText.selectAll(_:))) ?? false
            let target = NSApp.target(forAction: #selector(NSText.copy(_:)), to: nil, from: nil)
            FileHandle.standardError.write(Data("first responder: \(responder.map { String(describing: type(of: $0)) } ?? "-") copy=\(copy) selectAll=\(selectAll) target=\(target.map { String(describing: type(of: $0)) } ?? "-")\n".utf8))
        case "command":
            // "command:git.flow.init": runs a command as its menu item would.
            store.commands.first { $0.id == argument }?.action()
        case "submenu":
            // "submenu:Git Flow": the items of a menu bar submenu, as validation leaves them.
            for top in NSApp.mainMenu?.items ?? [] {
                for holder in top.submenu?.items ?? [] where holder.title == argument {
                    guard let menu = holder.submenu else { continue }
                    menu.update()
                    let items = menu.items.map { $0.isSeparatorItem ? "—" : $0.title + ($0.isEnabled ? "" : " (off)") }
                    FileHandle.standardError.write(Data("submenu \(top.title) › \(argument): \(items)\n".utf8))
                }
            }
        case "toaststate":
            FileHandle.standardError.write(Data("toast: \(store.toast ?? "-") action=\(store.toastAction?.title ?? "-")\n".utf8))
        case "menustate":
            // "menustate:Redo": the menu item with that title (in either language), as validation leaves it.
            for top in NSApp.mainMenu?.items ?? [] {
                guard let menu = top.submenu else { continue }
                menu.update()
                for item in menu.items where item.title == argument || item.title.hasPrefix(argument) {
                    FileHandle.standardError.write(Data("menuitem: \(item.title) enabled=\(item.isEnabled) key=\(item.keyEquivalent.debugDescription) mask=\(item.keyEquivalentModifierMask.rawValue) action=\(item.action.map(NSStringFromSelector) ?? "-")\n".utf8))
                }
            }
        case "sendaction":
            // "sendaction:redo:" down the responder chain, as a menu item with no target would.
            let handled = NSApp.sendAction(NSSelectorFromString(argument), to: nil, from: nil)
            FileHandle.standardError.write(Data("sendaction \(argument): \(handled)\n".utf8))
        case "caret":
            // "caret:12:4": the caret on line 12 (1-based), column 4 (0-based, UTF-16).
            let v = argument.split(separator: ":").compactMap { Int($0) }
            if let canvas = store.viewer.container?.canvas, let line = v.first {
                canvas.placeCaret(line: line - 1, column: v.count > 1 ? v[1] : 0)
            }
        case "typetext":
            // Typed through the text input client, one character at a time; "\n" is Return, "\t" is Tab.
            // Each character is redrawn before the next, as typing would be; prints the mean and the slowest.
            guard let canvas = store.viewer.container?.canvas else { break }
            canvas.flush()
            var total = 0.0, slowest = 0.0, count = 0, slowestAt = 0
            for character in unescape(argument) {
                let started = CACurrentMediaTime()
                switch character {
                case "\n": canvas.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                case "\t": canvas.doCommand(by: #selector(NSResponder.insertTab(_:)))
                default: canvas.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                }
                canvas.flush()
                let elapsed = (CACurrentMediaTime() - started) * 1000
                total += elapsed
                if elapsed > slowest { slowest = elapsed; slowestAt = count + 1 }
                count += 1
            }
            FileHandle.standardError.write(Data(String(format: "typed %d chars: %.2f ms each, slowest %.2f ms (#%d) (each redrawn)\n", count, total / Double(max(1, count)), slowest, slowestAt).utf8))
        case "keytext":
            // Real key events carrying these characters, through the event queue and the input system.
            for character in unescape(argument) { postCharacter(character, window: store.window) }
        case "cmd":
            // "cmd:deleteWordBackward:" sends a standard text command to the diff.
            store.viewer.container?.canvas.doCommand(by: NSSelectorFromString(argument))
        case "marked":
            // An input method's composition, e.g. "marked:ni" then "marked:你".
            let text = unescape(argument)
            store.viewer.container?.canvas.setMarkedText(text, selectedRange: NSRange(location: (text as NSString).length, length: 0),
                                                         replacementRange: NSRange(location: NSNotFound, length: 0))
        case "termmarked":
            // The same in the terminal: "termmarked:ni hao"; empty drops it, as Escape does.
            let text = unescape(argument)
            store.terminals.shown(in: store.currentProject)?.view
                .setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        case "termcommit":
            store.terminals.shown(in: store.currentProject)?.view.insertText(unescape(argument), replacementRange: NSRange(location: NSNotFound, length: 0))
        case "commitmarked":
            // The input method commits its composition as `argument`.
            store.viewer.container?.canvas.insertText(unescape(argument), replacementRange: NSRange(location: NSNotFound, length: 0))
        case "unmark": store.viewer.container?.canvas.unmarkText()
        case "fieldmarked":
            // An input method's composition in the text field that has the keyboard (its field editor).
            let text = unescape(argument)
            guard let editor = store.window?.firstResponder as? NSTextView else { FileHandle.standardError.write(Data("fieldmarked: no field editor\n".utf8)); break }
            editor.setMarkedText(text, selectedRange: NSRange(location: (text as NSString).length, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
        case "fieldtype":
            // "fieldtype:你|hao": the input method commits the first part, and straight away starts composing the
            // second, as typing 你 then h, a, o does.
            guard let editor = store.window?.firstResponder as? NSTextView else { break }
            let pieces = unescape(argument).split(separator: "|", maxSplits: 1).map(String.init)
            editor.insertText(pieces[0], replacementRange: NSRange(location: NSNotFound, length: 0))
            if pieces.count > 1 {
                editor.setMarkedText(pieces[1], selectedRange: NSRange(location: (pieces[1] as NSString).length, length: 0),
                                     replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        case "fieldcommit":
            guard let editor = store.window?.firstResponder as? NSTextView else { break }
            editor.insertText(unescape(argument), replacementRange: NSRange(location: NSNotFound, length: 0))
        case "fieldstate":
            let editor = store.window?.firstResponder as? NSTextView
            FileHandle.standardError.write(Data(("fieldstate text=\(editor?.string ?? "-") marked=\(editor?.hasMarkedText() ?? false) " +
                "range=\(editor.map { NSStringFromRange($0.markedRange()) } ?? "-") field=\((editor?.delegate as? NSTextField)?.stringValue ?? "-") hits=\(store.finder.hits.count) finder=\(store.finder.query) responder=\(store.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") popup=\(String(describing: store.popup))\n").utf8))
        case "save": store.viewer.saveNow()
        case "editundo": store.viewer.container?.canvas.undoTyping()
        case "editredo": store.viewer.container?.canvas.redoTyping()
        case "privateclipboard":
            // Cut, copy and paste go to a pasteboard of the tests' own, never the user's clipboard.
            let board = NSPasteboard(name: NSPasteboard.Name("app.dif.tests"))
            board.clearContents()
            if !argument.isEmpty { board.setString(unescape(argument), forType: .string) }
            store.viewer.container?.canvas.pasteboard = board
        case "clipboard":
            let text = store.viewer.container?.canvas.pasteboard.string(forType: .string)
            FileHandle.standardError.write(Data("clipboard: \(text?.debugDescription ?? "nil") private=\(store.viewer.container?.canvas.pasteboard != NSPasteboard.general)\n".utf8))
        case "markdown":
            // "markdown:rendered|split|source" (#42), as the header's buttons pick it.
            if let mode = MarkdownMode(rawValue: argument) { store.viewer.setMarkdownMode(mode) }
        case "mdfocus":
            if let text = store.viewer.markdownView?.textView { store.window?.makeFirstResponder(text) }
        // "mdlink:../README.md": a ⌘-click on a link that says so.
        case "mdlink": store.viewer.markdownView?.textView.onOpenLink?(argument)
        case "mdcaret":
            // "mdcaret:some text": the caret after the first place the text is found; "mdcaret:#120" at an offset.
            guard let text = store.viewer.markdownView?.textView else { break }
            if argument.hasPrefix("#"), let offset = Int(argument.dropFirst()) {
                text.setSelectedRange(NSRange(location: min(offset, (text.source as NSString).length), length: 0))
            } else {
                let found = (text.source as NSString).range(of: unescape(argument))
                if found.location != NSNotFound { text.setSelectedRange(NSRange(location: NSMaxRange(found), length: 0)) }
            }
            text.scrollRangeToVisible(text.selectedRange())
        case "mdselect":
            // "mdselect:some text": selects the first place the text is found.
            guard let text = store.viewer.markdownView?.textView else { break }
            let found = (text.source as NSString).range(of: unescape(argument))
            if found.location != NSNotFound { text.setSelectedRange(found) }
        case "mdtype":
            // Typed into the rendered view through the text input client; "\n" is Return, "\t" is Tab.
            guard let text = store.viewer.markdownView?.textView else { break }
            var total = 0.0, slowest = 0.0, count = 0
            for character in unescape(argument) {
                let started = CACurrentMediaTime()
                switch character {
                case "\n": text.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                case "\t": text.doCommand(by: #selector(NSResponder.insertTab(_:)))
                default: text.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                }
                text.displayIfNeeded()
                CATransaction.flush()
                let taken = (CACurrentMediaTime() - started) * 1000
                total += taken
                slowest = max(slowest, taken)
                count += 1
            }
            FileHandle.standardError.write(Data(String(format: "mdtype: %d keys, mean %.2f ms, slowest %.2f ms\n", count, count > 0 ? total / Double(count) : 0, slowest).utf8))
        case "mdcmd":
            // "mdcmd:deleteBackward:" sends a standard text command to the rendered view.
            store.viewer.markdownView?.textView.doCommand(by: NSSelectorFromString(argument))
        case "mdcell":
            // "mdcell:0,2,1": the cell of the first table in its third row and second column opened for typing.
            let at = argument.split(separator: ",").compactMap { Int($0) }
            if at.count == 3 { store.viewer.markdownView?.textView.editCell(table: at[0], row: at[1], column: at[2], at: .end) }
        case "mdacross":
            // "mdacross:0,300": the first table scrolled 300 points to the right.
            let at = argument.split(separator: ",").compactMap { Int($0) }
            if at.count == 2 { store.viewer.markdownView?.textView.scrollTable(at[0], to: CGFloat(at[1])) }
        case "mdscroll":
            if let view = store.viewer.markdownView {
                view.scrollView.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(Double(argument) ?? 0)))
                view.scrollView.reflectScrolledClipView(view.scrollView.contentView)
            }
        case "mdstate":
            let viewer = store.viewer
            let text = viewer.markdownView?.textView
            var caret = "-"
            if #available(macOS 14.0, *), let text {
                caret = text.subviews.compactMap { $0 as? NSTextInsertionIndicator }.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))x\(Int($0.frame.height))" }
                    .joined(separator: " ")
            }
            let selection = text?.selectedRange() ?? NSRange(location: 0, length: 0)
            FileHandle.standardError.write(Data("markdown: mode=\(viewer.markdownMode?.rawValue ?? "-") view=\(text != nil) length=\((text?.source as NSString?)?.length ?? -1) lines=\(text?.document.lines.count ?? -1) selection=\(selection.location)+\(selection.length) editable=\(text?.isEditable ?? false) focus=\(text != nil && store.window?.firstResponder === text) caretView=\(caret.isEmpty ? "none" : caret) changes=\(text?.changes.count ?? 0) scroll=\(Int(viewer.markdownView?.scrollView.contentView.bounds.minY ?? 0)) height=\(Int(text?.frame.height ?? 0)) dirty=\(viewer.isDirty) across=\((text?.tablesAcross ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key):\(Int($0.value))" })\n".utf8))
            if let view = viewer.markdownView, let window = view.window {
                let scroll = view.scrollView
                let inWindow = scroll.convert(scroll.bounds, to: nil)
                let top = window.contentLayoutRect
                FileHandle.standardError.write(Data("markdown frame: top=\(Int(window.frame.height - inWindow.maxY)) height=\(Int(inWindow.height)) insets=\(Int(scroll.contentInsets.top)) auto=\(scroll.automaticallyAdjustsContentInsets) clip=\(Int(scroll.contentView.frame.minY)),\(Int(scroll.contentView.bounds.minY)) layoutTop=\(Int(window.frame.height - top.maxY)) window=\(Int(window.frame.height))\n".utf8))
            }
        case "editstate":
            let viewer = store.viewer
            let canvas = viewer.container?.canvas
            let caret = canvas?.editSelection.map { "\($0.anchor.row + 1):\($0.anchor.column)-\($0.head.row + 1):\($0.head.column)" } ?? "-"
            let editor = viewer.editor
            FileHandle.standardError.write(Data("edit: editable=\(editor != nil) dirty=\(viewer.isDirty) version=\(editor?.version ?? -1) hasEdits=\(editor?.hasEdits ?? false) undo=\(editor?.canUndo ?? false) redo=\(editor?.canRedo ?? false) marked=\(editor?.marked.map { "\($0.row + 1):\($0.range)" } ?? "-") caret=\(caret) hunks=\(viewer.document?.hunks.map { "\($0.leftStart),\($0.leftCount)>\($0.rightStart),\($0.rightCount)" }.joined(separator: " ") ?? "-") lines=\(viewer.document?.right.lines.count ?? -1) readOnly=\(viewer.readOnlyReason ?? "-") note=\(viewer.document?.note ?? "-") focus=\(store.window?.firstResponder === canvas) key=\(store.window?.isKeyWindow ?? false) caretShown=\(canvas?.isCaretShown ?? false) caretRect=\(canvas.map { $0.caretRect.isNull ? "-" : "\(Int($0.caretRect.minX)),\(Int($0.caretRect.minY))" } ?? "-") file=\(viewer.request?.path ?? "-") kind=\(viewer.request?.kind.map { "\($0)" } ?? "-") toast=\(store.toast ?? "-")\n".utf8))
        case "linetext":
            let lines = store.viewer.document?.right.lines ?? []
            let index = (Int(argument) ?? 1) - 1
            FileHandle.standardError.write(Data("line \(index + 1): \(lines.indices.contains(index) ? lines[index].debugDescription : "<none>")\n".utf8))
        case "writefile":
            // "writefile:path|content": another program writes the file, in the project or anywhere ("/path").
            let pieces = argument.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if pieces.count == 2, let url = pieces[0].hasPrefix("/") ? URL(fileURLWithPath: pieces[0]) : store.currentProject?.url.appendingPathComponent(pieces[0]) {
                try? Data(unescape(pieces[1]).utf8).write(to: url)
            }
        case "chmod":
            // "chmod:path|444": the file's permissions change, e.g. so that writing it fails.
            let pieces = argument.split(separator: "|").map(String.init)
            if let project = store.currentProject, pieces.count == 2, let mode = Int(pieces[1], radix: 8) {
                try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: project.url.appendingPathComponent(pieces[0]).path)
            }
        case "filehex":
            if let project = store.currentProject {
                let url = project.url.appendingPathComponent(argument)
                let data = (try? Data(contentsOf: url)) ?? Data()
                let mode = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int).map { String($0, radix: 8) } ?? "-"
                FileHandle.standardError.write(Data("hex \(argument): \(data.count) bytes mode=\(mode) \(data.prefix(200).map { String(format: "%02x", $0) }.joined())\n".utf8))
            }
        case "filestate":
            if let project = store.currentProject {
                let data = (try? Data(contentsOf: project.url.appendingPathComponent(argument))) ?? Data()
                FileHandle.standardError.write(Data("file \(argument): \(data.count) bytes \(String(decoding: data.prefix(400), as: UTF8.self).debugDescription)\n".utf8))
            }
        default: FileHandle.standardError.write(Data("unknown action \(action)\n".utf8))
        }
    }

    /// A row of the Changes list by path, "+path" for the staged one (#35).
    private static func stagingRowID(_ argument: String, in project: Project) -> String {
        guard argument.hasPrefix("+") else { return ChangeRow.fileID(argument) }
        let path = String(argument.dropFirst())
        return project.changes.first { $0.path == path && $0.stage == .staged }.map { ChangeRow.fileID($0) } ?? ChangeRow.fileID(path)
    }

    /// "\n", "\t" and "\\" written out in an action's argument.
    /// "g.txt worktree(HEAD) HEAD→Working Tree hunks=2" — what the viewer shows.
    private static func describeViewer(_ store: AppStore) -> String {
        guard let request = store.viewer.request else { return "-" }
        let source: String
        switch request.source {
        case .file: source = "file"
        case .worktree(let base): source = "worktree(\(base.prefix(7)))"
        case .commit(let hash, let parent): source = "commit(\(hash.prefix(7))<-\(parent?.prefix(7) ?? "root"))"
        case .staged(let base): source = "staged(\(base.prefix(7)))"
        case .revision(let hash): source = "revision(\(hash.prefix(7)))"
        case .folders(let left): source = "folders(\(left.lastPathComponent))"
        case .turn(let turn): source = "turn(\(turn.id))"
        }
        let doc = store.viewer.document
        return "\(request.path) \(source) \(doc?.leftTitle ?? "")→\(doc?.rightTitle ?? "") hunks=\(store.viewer.hunkCount)"
    }

    private static func unescape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\r", with: "\r").replacingOccurrences(of: "\\s", with: ";")
    }

    /// A key press that types `character`, as a physical key on any layout would.
    private static func postCharacter(_ character: Character, window: NSWindow?) {
        let special: [Character: UInt16] = ["\n": 36, "\t": 48, " ": 49]
        guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: special[character] ?? 0, keyDown: true) else { return }
        if special[character] == nil {
            let units = Array(String(character).utf16)
            cg.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        if let event = NSEvent(cgEvent: cg) { NSApp.postEvent(event, atStart: false) }
    }

    /// Posts a key press into the event queue, e.g. "F7", "shift+cmd+]", "alt+cmd+v".
    private static func postKey(_ spec: String, window: NSWindow?) {
        // name -> (key code, characters ignoring modifiers, shifted form)
        let keys: [String: (UInt16, String, String)] = [
            "f": (3, "f", "F"), "o": (31, "o", "O"), "a": (0, "a", "A"), "e": (14, "e", "E"), "l": (37, "l", "L"),
            "v": (9, "v", "V"), "w": (13, "w", "W"), "d": (2, "d", "D"), "c": (8, "c", "C"), "r": (15, "r", "R"),
            "g": (5, "g", "G"), "0": (29, "0", ")"), "9": (25, "9", "("), "1": (18, "1", "!"),
            "2": (19, "2", "@"), "3": (20, "3", "#"), "'": (39, "'", "\""),
            "]": (30, "]", "}"), "[": (33, "[", "{"), "/": (44, "/", "?"), ".": (47, ".", ">"), ",": (43, ",", "<"),
            "f7": (98, "\u{F70A}", "\u{F70A}"), "f4": (118, "\u{F707}", "\u{F707}"), "f12": (111, "\u{F70F}", "\u{F70F}"),
            "esc": (53, "\u{1B}", "\u{1B}"), "down": (125, "\u{F701}", "\u{F701}"), "return": (36, "\r", "\r"),
            "up": (126, "\u{F700}", "\u{F700}"), "left": (123, "\u{F702}", "\u{F702}"), "right": (124, "\u{F703}", "\u{F703}"),
            "f1": (122, "\u{F704}", "\u{F704}"), "t": (17, "t", "T"), "k": (40, "k", "K"), "s": (1, "s", "S"),
            "m": (46, "m", "M"), "n": (45, "n", "N"), "i": (34, "i", "I"),
            "z": (6, "z", "Z"), "b": (11, "b", "B"), "space": (49, " ", " "), "tab": (48, "\t", "\t"),
            "home": (115, "\u{F729}", "\u{F729}"), "end": (119, "\u{F72B}", "\u{F72B}"),
            "pageup": (116, "\u{F72C}", "\u{F72C}"), "pagedown": (121, "\u{F72D}", "\u{F72D}"),
            "delete": (51, "\u{7F}", "\u{7F}"), "fwddelete": (117, "\u{F728}", "\u{F728}"),
            "h": (4, "h", "H"), "j": (38, "j", "J"), "p": (35, "p", "P"), "q": (12, "q", "Q"), "u": (32, "u", "U"),
            "x": (7, "x", "X"), "y": (16, "y", "Y"), "-": (27, "-", "_"), "=": (24, "=", "+"),
        ]
        var flags: NSEvent.ModifierFlags = []
        var name = ""
        for part in spec.lowercased().split(separator: "+") {
            switch part {
            case "shift": flags.insert(.shift)
            case "cmd": flags.insert(.command)
            case "alt": flags.insert(.option)
            case "ctrl": flags.insert(.control)
            default: name = String(part)
            }
        }
        guard let key = keys[name] else {
            FileHandle.standardError.write(Data("unknown key \(spec)\n".utf8))
            return
        }
        // Built from a CGEvent so the characters come from the real keyboard layout, exactly as
        // they would for a physical key press; hand-written characters do not match reliably.
        var cgFlags: CGEventFlags = []
        if flags.contains(.shift) { cgFlags.insert(.maskShift) }
        if flags.contains(.command) { cgFlags.insert(.maskCommand) }
        if flags.contains(.option) { cgFlags.insert(.maskAlternate) }
        if flags.contains(.control) { cgFlags.insert(.maskControl) }
        if name.hasPrefix("f") && name.count > 1 || ["down", "up", "left", "right", "home", "end", "pageup", "pagedown"].contains(name) { cgFlags.insert(.maskSecondaryFn) }
        // A real arrow key comes with the keypad flag as well.
        if ["down", "up", "left", "right"].contains(name) { cgFlags.insert(.maskNumericPad) }
        guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: key.0, keyDown: true) else { return }
        cg.flags = cgFlags
        if let event = NSEvent(cgEvent: cg) {
            FileHandle.standardError.write(Data("key \(spec): chars=\(event.characters?.debugDescription ?? "nil") unmod=\(event.charactersIgnoringModifiers?.debugDescription ?? "nil")\n".utf8))
            NSApp.postEvent(event, atStart: false)
        }
    }

    /// Renders the window's layer tree. The canvas is made of layers, which `cacheDisplay` cannot see.
    private static func write(window: NSWindow, to path: String) {
        window.displayIfNeeded()
        CATransaction.flush()
        if ProcessInfo.processInfo.environment["DIF_SNAPSHOT_SCREEN"] != nil, let image = captureScreen(window) {
            save(image, to: path)
            return
        }
        guard let view = window.contentView?.superview ?? window.contentView, let layer = view.layer else { return }
        let scale = window.backingScaleFactor
        let width = Int(view.bounds.width * scale), height = Int(view.bounds.height * scale)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        if let image = ctx.makeImage() { save(image, to: path) }
    }

    private static func save(_ image: CGImage, to path: String) {
        let rep = NSBitmapImageRep(cgImage: image)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    /// The window as the window server composited it. Only works where the system lets a
    /// process read back its own window without the Screen Recording permission.
    private static func captureScreen(_ window: NSWindow) -> CGImage? {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let capture = unsafeBitCast(symbol, to: Capture.self)
        // optionIncludingWindow = 8; boundsIgnoreFraming | bestResolution = 9
        return capture(.null, 8, UInt32(window.windowNumber), 9)?.takeRetainedValue()
    }

    /// Measures what a scroll step costs: first as page-sized jumps across the whole document
    /// (every step rasterises a fresh viewport), then as a smooth 30 pt-per-frame scroll.
    private static func benchmark(store: AppStore) {
        guard let container = store.viewer.container, let doc = store.viewer.document else {
            print("bench: no document")
            return
        }
        let canvas = container.canvas
        let total = CGFloat(canvas.rowCount) * canvas.codeFont.lineHeight
        print(String(format: "bench: lines L=%d R=%d hunks=%d load=%.1fms view=%dx%d",
                     doc.left.lines.count, doc.right.lines.count, doc.hunks.count, doc.loadMilliseconds,
                     Int(canvas.bounds.width), Int(canvas.bounds.height)))

        func run(_ label: String, steps: Int, offset: (Int) -> CGFloat) {
            var samples: [Double] = []
            let before = canvas.tilesRasterised
            for step in 0..<steps {
                // One "frame": a pool and a commit, as a turn of the run loop would give us.
                autoreleasepool {
                    container.scroll(toY: offset(step), animated: false)
                    canvas.flush()
                    samples.append(canvas.lastUpdateMilliseconds)
                    CATransaction.flush()
                }
            }
            samples.sort()
            let mean = samples.reduce(0, +) / Double(samples.count)
            print(String(format: "bench %@: mean=%.2fms p50=%.2fms p95=%.2fms max=%.2fms tiles=%d mem=%.0fMB",
                         label, mean, samples[samples.count / 2], samples[Int(Double(samples.count) * 0.95)],
                         samples.last ?? 0, canvas.tilesRasterised - before, AppStore.footprintMB()))
        }
        run("jump", steps: 400) { total * CGFloat($0) / 400 }
        run("smooth", steps: 600) { CGFloat($0) * 30 }

        // Reading both versions, diffing, highlighting and word-diffing, from scratch each time.
        if let request = store.viewer.request {
            Task {
                var times: [String] = []
                for _ in 0..<5 {
                    let started = CACurrentMediaTime()
                    _ = await DiffLoader.load(request)
                    times.append(String(format: "%.1f", (CACurrentMediaTime() - started) * 1000))
                }
                print("bench load: \(times.joined(separator: " ")) ms")
            }
        }
    }
}
#endif
