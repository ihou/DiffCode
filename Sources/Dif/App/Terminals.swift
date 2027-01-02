import AppKit
import Darwin
import Observation
import SwiftTerm
import SwiftUI

// MARK: - Shell helpers

enum Shell {
    /// The user's login shell, as the account database has it (a GUI app's `$SHELL` can be missing or stale).
    static let path: String = {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let candidate = String(cString: shell)
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        if let shell = ProcessInfo.processInfo.environment["SHELL"], FileManager.default.isExecutableFile(atPath: shell) { return shell }
        return "/bin/zsh"
    }()

    static var name: String { (path as NSString).lastPathComponent }

    /// What a terminal runs: the command chosen in Settings (#92), or with none the login shell.
    struct Launch: Equatable {
        var executable: String
        /// What follows the program's name, as written.
        var arguments: [String]
        /// Started as a login shell, a dash before its name, as the login shell is: a program written alone.
        var login: Bool
        var name: String { (executable as NSString).lastPathComponent }

        /// The words `PTYProcess` starts it with, its name first.
        var argv: [String] { [login ? "-" + name : name] + arguments }
        /// The words `exec` takes it back with after a command, as `sh` would read them (`-l` for a login shell).
        var execWords: [String] { [executable] + (login ? ["-l"] : arguments) }
    }

    /// The shell `command` runs (#92): its program, looked for on the PATH when it has no folder, and its arguments as
    /// written; a program alone starts as a login shell. Nothing chosen, or a quote left open: the login shell.
    static func launch(_ command: String?) -> Launch {
        guard let words = command.flatMap(EditorCommand.split), let program = words.first else {
            return Launch(executable: path, arguments: [], login: true)
        }
        let found = EditorLauncher.locate(program) ?? (program as NSString).expandingTildeInPath
        return Launch(executable: found, arguments: Array(words.dropFirst()), login: words.count == 1)
    }

    /// The shells `/etc/shells` (its text) lists that `exists` finds, each once: what Settings offers (#92).
    static func listed(_ text: String, exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
        where line.hasPrefix("/") && exists(line) {
            let real = (line as NSString).resolvingSymlinksInPath
            if seen.insert(real).inserted { out.append(line) }
        }
        return out
    }

    /// The shells installed here, from `/etc/shells`.
    static var installed: [String] { listed((try? String(contentsOfFile: "/etc/shells", encoding: .utf8)) ?? "") }

    /// Quotes `text` so a POSIX shell reads it back as one word. Plain paths are left as they are.
    static func quote(_ text: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./-+@:,%=")
        if !text.isEmpty, text.unicodeScalars.allSatisfy(safe.contains) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The environment a terminal starts with: the app's own, described as an xterm, with UTF-8 guaranteed.
    static func environment(directory: String) -> [String] {
        var env = AppEnvironment.childEnvironment
        for key in env.keys where key.hasPrefix("DIF_") || key == "TERM_SESSION_ID" || key == "OLDPWD" { env[key] = nil }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = appName
        env["TERM_PROGRAM_VERSION"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        env["SHELL"] = path
        env["PWD"] = directory
        // Launched from Finder there is no locale at all, and without one CJK text turns into question marks.
        if env["LANG"] == nil, env["LC_ALL"] == nil, env["LC_CTYPE"] == nil {
            env["LANG"] = defaultLocale()
        }
        return env.map { "\($0.key)=\($0.value)" }
    }

    private static func defaultLocale() -> String {
        let locale = Locale.current
        if let language = locale.language.languageCode?.identifier, let region = locale.region?.identifier {
            let candidate = "\(language)_\(region).UTF-8"
            if FileManager.default.fileExists(atPath: "/usr/share/locale/\(candidate)") { return candidate }
        }
        return "en_US.UTF-8"
    }
}

// MARK: - Theme

struct TerminalTheme {
    let background: UInt32
    let foreground: UInt32
    let cursor: UInt32
    let selection: NSColor
    /// The 16 ANSI colours: black, red, green, yellow, blue, magenta, cyan, white, then their bright versions.
    let ansi: [UInt32]

    /// One side of a scheme. The terminal's own colours are opaque; only the selection keeps its alpha.
    init(_ colors: ThemeColors) {
        background = colors[.terminalBackground] >> 8
        foreground = colors[.terminalForeground] >> 8
        cursor = colors[.terminalCursor] >> 8
        selection = NSColor(rgba: colors[.terminalSelection])
        ansi = ThemeSlot.ansi.map { colors[$0] >> 8 }
    }

    @MainActor
    static func current(for appearance: NSAppearance) -> TerminalTheme {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return TerminalTheme(ThemeLibrary.shared.spec.side(dark: dark))
    }
}

// MARK: - Cursor

/// The cursor's shape in terminals (Settings › Fonts, #121), unless the program in one chooses its own.
enum TerminalCursor: String, CaseIterable {
    case block, bar, underline

    var title: String {
        switch self {
        case .block: return L("Block", "方块")
        case .bar: return L("Bar", "竖线")
        case .underline: return L("Underline", "下划线")
        }
    }

    /// It blinks, as the terminal's cursor always did here.
    var style: CursorStyle {
        switch self {
        case .block: return .blinkBlock
        case .bar: return .blinkBar
        case .underline: return .blinkUnderline
        }
    }
}

/// Follows what a program does to the cursor's shape: `ESC [ n SP q` chooses one, `ESC [ 0 SP q` and a full reset
/// (`ESC c`) give it back. SwiftTerm takes the first of those for a blinking block and leaves the shape alone on the
/// second, so what a program gives back is put here to the shape chosen in Settings.
struct TerminalCursorWatch {
    /// The program chose the shape, and has not given it back.
    private(set) var isChosen = false
    private var state = State.text

    private enum State: Equatable {
        case text, escape
        /// In `ESC [`: the first number so far, and whether it is over (a second one began).
        case control(number: Int, over: Bool)
        /// After the space that comes before the `q`.
        case space(number: Int)
    }

    /// Reads a piece of output, which may begin or end in the middle of a sequence. Returns the places in it right after
    /// each sequence that gives the shape back.
    mutating func read(_ bytes: ArraySlice<UInt8>) -> [Int] {
        var resets: [Int] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if state == .text {
                guard let escape = bytes[index...].firstIndex(of: 0x1B) else { break }
                state = .escape
                index = escape + 1
                continue
            }
            let byte = bytes[index]
            index += 1
            switch (state, byte) {
            case (_, 0x1B):
                state = .escape
            case (.escape, UInt8(ascii: "[")):
                state = .control(number: 0, over: false)
            case (.escape, UInt8(ascii: "c")):
                state = .text
                isChosen = false
                resets.append(index)
            case (.control(let number, let over), UInt8(ascii: "0")...UInt8(ascii: "9")):
                if !over { state = .control(number: min(number * 10 + Int(byte - UInt8(ascii: "0")), 999), over: false) }
            case (.control(let number, _), UInt8(ascii: ";")):
                state = .control(number: number, over: true)
            case (.control(let number, _), UInt8(ascii: " ")):
                state = .space(number: number)
            case (.space(let number), UInt8(ascii: "q")):
                state = .text
                if number == 0 {
                    isChosen = false
                    resets.append(index)
                } else if number <= 6 {
                    isChosen = true
                }
            default:
                state = .text
            }
        }
        return resets
    }
}

// MARK: - View

/// SwiftTerm's terminal view, plus what Dif adds: a silent bell that flags the pane, and dropped files
/// typed in as quoted paths. The program it shows is run by `PTYProcess`, not by SwiftTerm.
final class DifTerminalView: TerminalView, @preconcurrency TerminalViewDelegate {
    var onBell: (() -> Void)?
    /// Keystrokes and pasted text, and the terminal's own replies, on their way to the program.
    var onInput: ((ArraySlice<UInt8>, _ isReply: Bool) -> Void)?
    private var isReplying = false
    var onResize: (() -> Void)?
    var onTitle: ((String) -> Void)?
    /// ⌘1–⌘9 and ⌃Tab / ⌃⇧Tab, as in Terminal: they pick tabs while this terminal has the keyboard.
    var onSwitchTab: ((TabSwitch) -> Void)?
    /// A key pressed while this terminal has the keyboard, for the commands that count only then (the panes', #121). True
    /// when it ran one.
    var onShortcut: ((NSEvent) -> Bool)?
    /// The right-click menu.
    var onMenu: (() -> NSMenu?)?

    enum TabSwitch: Equatable {
        case number(Int)
        case step(Int)
    }

    /// The digit row's keys, 1 to 9, wherever the keyboard layout puts the digits themselves.
    private static let digitKeys: [UInt16: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9]

    static func tabSwitch(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> TabSwitch? {
        let flags = flags.intersection([.command, .shift, .option, .control])
        if flags == .command, let number = digitKeys[keyCode] { return .number(number) }
        if keyCode == 48, flags == .control || flags == [.control, .shift] { return .step(flags.contains(.shift) ? -1 : 1) }
        return nil
    }

    /// A picture of what the terminal shows now, for the panel's move to fill the window.
    func still() -> NSImage? {
        guard bounds.width > 1, bounds.height > 1, let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        return image
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, window?.firstResponder === self, let onSwitchTab,
           let step = Self.tabSwitch(keyCode: event.keyCode, flags: event.modifierFlags) {
            onSwitchTab(step)
            return true
        }
        if event.type == .keyDown, window?.firstResponder === self, onShortcut?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// The terminal right-clicked takes the keyboard: what the menu does, it does there.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let onMenu else { return super.menu(for: event) }
        window?.makeFirstResponder(self)
        return onMenu()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        terminalDelegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        terminalDelegate = self
    }

    override func bell(source: Terminal) {
        onBell?()
    }

    /// The size the program is told its terminal has.
    var windowSize: winsize {
        let terminal = getTerminal()
        func clamp(_ value: CGFloat) -> UInt16 { UInt16(max(0, min(value.rounded(), CGFloat(UInt16.max)))) }
        return winsize(ws_row: clamp(CGFloat(terminal.rows)), ws_col: clamp(CGFloat(terminal.cols)),
                       ws_xpixel: clamp(frame.width), ws_ypixel: clamp(frame.height))
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        onInput?(data, isReplying)
    }

    /// What the terminal answers a program by itself, which nobody typed.
    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        isReplying = true
        super.send(source: source, data: data)
        isReplying = false
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        onResize?()
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        onTitle?(title)
    }

    /// A program asked to put text on the clipboard (OSC 52), which is how a coding agent's "copy" works.
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    /// A plain layer instead of AppKit's own backing layer. On current macOS the stock one answers the
    /// first `draw(_:)` with a pool of 4 MB graphics tiles (over 100 MB for a few seconds, 15 MB for good);
    /// through a plain layer the same drawing costs only the pixels it covers.
    override func makeBackingLayer() -> CALayer {
        let layer = CALayer()
        layer.contentsFormat = .RGBA8Uint
        layer.needsDisplayOnBoundsChange = true
        layer.masksToBounds = true
        return layer
    }

    // Nor does it keep a layer of our own at the screen's pixel density: left at 1x, the text was drawn at half
    // the resolution of a Retina screen and scaled up, soft at the edges.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        matchBackingScale()
    }

    private func matchBackingScale() {
        guard let layer, let scale = window?.backingScaleFactor, layer.contentsScale != scale else { return }
        layer.contentsScale = scale
        layer.setNeedsDisplay()
    }

    // With a layer of our own, AppKit no longer turns view invalidation into layer invalidation; do it here.
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        // What the program printed may have moved the cursor, and the composition with it.
        if hasMarkedText() { placeComposition() }
        guard let layer else { return }
        let dirty = invalidRect.insetBy(dx: -1, dy: -1).intersection(bounds)
        // SwiftTerm sometimes passes its frame (superview coordinates) to mean "everything".
        if invalidRect == frame || dirty.isEmpty || (dirty.width >= bounds.width - 2 && dirty.height >= bounds.height - 2) {
            layer.setNeedsDisplay()
        } else {
            layer.setNeedsDisplay(dirty)
        }
    }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            super.needsDisplay = newValue
            if newValue { layer?.setNeedsDisplay() }
        }
    }

    private var pointerInside = false

    /// The scrollbar only shows while the pointer is over the terminal.
    func setScrollerVisible(_ visible: Bool) {
        pointerInside = visible
        refreshScroller()
    }

    /// …and only when there is something to scroll: an empty track down the side is just noise.
    func refreshScroller() {
        for case let scroller as NSScroller in subviews {
            let alpha: CGFloat = pointerInside && scroller.isEnabled ? 1 : 0
            if scroller.alphaValue != alpha { scroller.animator().alphaValue = alpha }
        }
    }

    // MARK: Wheel

    /// What a trackpad has moved that does not yet add up to a whole line.
    private var wheelRemainder: CGFloat = 0
    private var wheelMonitor: Any?
    private var keyMonitor: Any?
    private var linkMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        matchBackingScale()
        // SwiftTerm's own `scrollWheel` and `keyDown` cannot be overridden from outside it, so the wheel and the
        // keys it gets wrong are taken before it.
        if window != nil, wheelMonitor == nil {
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.wheel(event) else { return event }
                return nil
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window, self.window?.firstResponder === self else { return event }
                if self.composes(with: event) {
                    self.interpretKeyEvents([event])
                    return nil
                }
                guard let bytes = Self.modifiedKey(event.charactersIgnoringModifiers, flags: event.modifierFlags,
                                                   optionAsMeta: self.optionAsMetaKey) else { return event }
                self.send(bytes)
                return nil
            }
            linkMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .flagsChanged, .leftMouseDown,
                                                                      .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                self?.linkEvent(event) ?? event
            }
        } else if window == nil {
            for monitor in [wheelMonitor, keyMonitor, linkMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(monitor) }
            wheelMonitor = nil
            keyMonitor = nil
            linkMonitor = nil
            showLink(nil)
            endComposition()
        }
    }

    // MARK: Composing (PR #226)

    /// What an input method is composing, shown at the cursor until it is typed or dropped. SwiftTerm leaves this part of
    /// `NSTextInputClient` empty: the letters of a pinyin were nowhere to be seen.
    private var composed = ""
    private var composedSelection = NSRange(location: 0, length: 0)
    private var compositionView: TerminalCompositionView?

    override func hasMarkedText() -> Bool { !composed.isEmpty }

    override func markedRange() -> NSRange {
        composed.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: composed.utf16.count)
    }

    override func selectedRange() -> NSRange {
        composed.isEmpty ? super.selectedRange() : composedSelection
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composed = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let length = composed.utf16.count
        let start = selectedRange.location == NSNotFound ? length : min(max(0, selectedRange.location), length)
        composedSelection = NSRange(location: start, length: min(max(0, selectedRange.length), length - start))
        // Typing goes to the cursor's line, which shows again as it does for any key.
        if !composed.isEmpty, isScrolledBack { scroll(toPosition: 1) }
        placeComposition()
    }

    /// The input method is done with what it composed, which counts as typed.
    override func unmarkText() {
        let text = composed
        endComposition()
        if !text.isEmpty { super.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        endComposition()
        super.insertText(string, replacementRange: replacementRange)
    }

    /// Ends the composition here and in the input method, typing nothing: the keyboard went elsewhere.
    func dropComposition() {
        guard hasMarkedText() else { return }
        endComposition()
        inputContext?.discardMarkedText()
    }

    /// Whether a key is the input method's: every one while it composes (its candidates, Escape), but the app's own with ⌘.
    /// SwiftTerm would send ⌃ and ⌥ with a letter to the program, and `modifiedKey` ⇧ with an arrow.
    func composes(with event: NSEvent) -> Bool {
        hasMarkedText() && !event.modifierFlags.contains(.command)
    }

    private func endComposition() {
        composed = ""
        placeComposition()
    }

    /// Scrolled up from the cursor's screen. The alternate screen has nothing to scroll.
    private var isScrolledBack: Bool { canScroll && scrollPosition < 1 }

    /// Puts the composition at the cursor, over what the program shows there, also while the program hides the cursor
    /// (coding agents draw one of their own); what would run past the right edge starts further left.
    private func placeComposition() {
        guard !composed.isEmpty else {
            compositionView?.removeFromSuperview()
            compositionView = nil
            return
        }
        let view = compositionView ?? TerminalCompositionView(frame: .zero)
        compositionView = view
        // On top: SwiftTerm puts its cursor there again whenever the program shows it.
        if subviews.last !== view { addSubview(view) }
        view.show(composed, font: font, color: nativeForegroundColor, background: nativeBackgroundColor)
        let caret = caretFrame
        let width = max(caret.width, view.textWidth)
        view.frame = NSRect(x: max(0, min(caret.minX, bounds.width - width)), y: caret.minY, width: width, height: caret.height)
        view.isHidden = isScrolledBack
    }

    // MARK: Links (#106)

    /// The web address under the pointer while ⌘ is held, underlined.
    private var linkOverlay: TerminalLinkOverlay?
    /// A ⌘-click opened a link: the rest of that click is no click.
    private var swallowsClick = false

    /// ⌘ over a web address written out in the terminal underlines it, ⌘-click opens it. One a program marked as a
    /// link (OSC 8) is SwiftTerm's own, which does the same.
    private func linkEvent(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window else { return event }
        switch event.type {
        case .leftMouseUp where swallowsClick:
            swallowsClick = false
            return nil
        case .leftMouseDragged where swallowsClick:
            return nil
        case .leftMouseDown:
            guard event.modifierFlags.contains(.command), let link = link(at: event.locationInWindow) else {
                showLink(nil)
                return event
            }
            showLink(nil)
            if let url = URL(string: link.url) { NSWorkspace.shared.open(url) }
            swallowsClick = true
            return nil
        case .mouseMoved, .flagsChanged:
            let held = event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
            showLink(held ? link(at: window.mouseLocationOutsideOfEventStream) : nil)
            return event
        default:
            return event
        }
    }

    #if DEBUG || DIF_HOOKS
    /// What ⌘ held at a point of the window shows, for the test hooks; the address found there.
    func debugShowLink(at windowPoint: NSPoint) -> String? {
        let found = link(at: windowPoint)
        showLink(found)
        return found?.url
    }
    #endif

    /// The size of a cell, as SwiftTerm works it out from the font.
    private var cellSize: CGSize {
        let ct = font as CTFont
        let height = ceil(CTFontGetAscent(ct) + CTFontGetDescent(ct) + CTFontGetLeading(ct))
        return CGSize(width: font.advancement(forGlyph: font.glyph(withName: "W")).width, height: height)
    }

    /// The web address at a point of the window, if this terminal is what shows there.
    private func link(at windowPoint: NSPoint) -> TerminalLinks.Link? {
        guard !isHiddenOrHasHiddenAncestor, let hit = window?.contentView?.hitTest(windowPoint),
              hit === self || hit.isDescendant(of: self) else { return nil }
        let point = convert(windowPoint, from: nil)
        let cell = cellSize
        let terminal = getTerminal()
        guard cell.width > 0, cell.height > 0, point.x >= 0, point.y <= bounds.height else { return nil }
        let column = Int(point.x / cell.width), row = Int((bounds.height - point.y) / cell.height)
        guard column < terminal.cols, row >= 0, row < terminal.rows,
              terminal.getCharData(col: column, row: row)?.hasPayload != true else { return nil }
        return TerminalLinks.url(atRow: row, column: column, in: screenRows())
    }

    /// The rows on screen as `TerminalLinks` reads them.
    private func screenRows() -> [TerminalLinks.Row] {
        let terminal = getTerminal()
        let top = terminal.buffer.yDisp
        return (0..<terminal.rows).map { row in
            var cells: [Character] = []
            if let line = terminal.getLine(row: row) {
                for column in 0..<min(terminal.cols, line.count) {
                    let data = line[column]
                    if data.width == 0 {
                        cells.append("\0")
                    } else {
                        let character = terminal.getCharacter(for: data)
                        cells.append(character == "\0" ? " " : character)
                    }
                }
            }
            while cells.count < terminal.cols { cells.append(" ") }
            // A row that reaches the right edge runs on when SwiftTerm joins it to the next without a line break,
            // as it does the rows of one line it wrapped.
            var wraps = false
            if row + 1 < terminal.rows, let last = cells.last, last != " " {
                let joined = terminal.getText(start: Position(col: terminal.cols - 1, row: top + row),
                                              end: Position(col: 1, row: top + row + 1))
                wraps = !joined.contains("\n")
            }
            return TerminalLinks.Row(cells: cells, wraps: wraps)
        }
    }

    private func showLink(_ link: TerminalLinks.Link?) {
        guard let link else {
            if let overlay = linkOverlay {
                overlay.removeFromSuperview()
                linkOverlay = nil
                NSCursor.iBeam.set()
            }
            return
        }
        let cell = cellSize
        let rects = link.spans.map { span in
            NSRect(x: CGFloat(span.column) * cell.width, y: bounds.height - CGFloat(span.row + 1) * cell.height,
                   width: CGFloat(span.count) * cell.width, height: cell.height)
        }
        let overlay = linkOverlay ?? TerminalLinkOverlay(frame: bounds)
        if linkOverlay == nil {
            overlay.autoresizingMask = [.width, .height]
            addSubview(overlay)
            linkOverlay = overlay
        }
        overlay.frame = bounds
        overlay.color = nativeForegroundColor
        overlay.rects = rects
        NSCursor.pointingHand.set()
    }

    /// An arrow key, Home or End with ⇧, ⌥ or ⌃, as xterm sends it (`ESC [1;<modifiers><key>`): how a program tells
    /// ⇧← from ← (Codex answers its questions with ⇧←). SwiftTerm sent nothing for ⇧ with these keys, nothing for
    /// ⌃↑ and ⌃↓, and a stray character for ⌥↑ and ⌥↓. ⌥← and ⌥→ stay with SwiftTerm, which moves by word
    /// (`ESC b`, `ESC f`) as Terminal does; with ⌘ the keys are the app's. nil: not such a key.
    static func modifiedKey(_ characters: String?, flags: NSEvent.ModifierFlags, optionAsMeta: Bool) -> [UInt8]? {
        let flags = flags.intersection([.command, .shift, .option, .control])
        guard !flags.isEmpty, !flags.contains(.command), let scalars = characters?.unicodeScalars,
              scalars.count == 1, let scalar = scalars.first else { return nil }
        let key: String
        switch Int(scalar.value) {
        case NSUpArrowFunctionKey: key = "A"
        case NSDownArrowFunctionKey: key = "B"
        case NSRightArrowFunctionKey: key = "C"
        case NSLeftArrowFunctionKey: key = "D"
        case NSHomeFunctionKey: key = "H"
        case NSEndFunctionKey: key = "F"
        default: return nil
        }
        if flags == .option, optionAsMeta, key == "C" || key == "D" { return nil }
        let modifiers = 1 + (flags.contains(.shift) ? 1 : 0) + (flags.contains(.option) ? 2 : 0) + (flags.contains(.control) ? 4 : 0)
        return Array("\u{1b}[1;\(modifiers)\(key)".utf8)
    }

    /// Scrolling, as other Mac terminals do it. A program that asked for the mouse gets the wheel as its buttons
    /// 4 and 5. A program on the alternate screen, where there is no scrollback to move (coding agents such as
    /// Codex, `less`, `man`), gets it as arrow keys: what such programs ask for with mode 1007, and what Terminal
    /// and iTerm2 do there anyway. SwiftTerm itself only ever moves the scrollback, so in those the wheel did
    /// nothing. Anywhere else the event goes on to SwiftTerm, which moves the scrollback; `true` means it was used.
    func wheel(_ event: NSEvent) -> Bool {
        let terminal = getTerminal()
        let reporting = allowMouseReporting && terminal.mouseMode != .off
        guard reporting || terminal.isCurrentBufferAlternate else {
            wheelRemainder = 0
            return false
        }
        // Only over this terminal or its margin, and not over something lying on it (a popup, a dialog).
        // `hitTest` takes a point in the coordinates of the view's superview.
        guard event.window === window, let content = window?.contentView, let frame = content.superview,
              let hit = content.hitTest(frame.convert(event.locationInWindow, from: nil)), hit.isDescendant(of: superview ?? self) else { return false }
        let rows = max(1, terminal.rows), cols = max(1, terminal.cols)
        let lines = wheelLines(for: event, rows: rows)
        guard lines != 0 else { return true }
        if reporting {
            let point = convert(event.locationInWindow, from: nil)
            let col = min(cols - 1, max(0, Int(point.x / (bounds.width / CGFloat(cols)))))
            let row = min(rows - 1, max(0, Int((bounds.height - point.y) / (bounds.height / CGFloat(rows)))))
            let flags = event.modifierFlags
            let button = terminal.encodeButton(button: lines > 0 ? 4 : 5, release: false, shift: flags.contains(.shift),
                                               meta: flags.contains(.option), control: flags.contains(.control))
            for _ in 0..<abs(lines) { terminal.sendEvent(buttonFlags: button, x: col, y: row) }
        } else {
            let application = terminal.applicationCursor
            let key = lines > 0 ? (application ? "\u{1b}OA" : "\u{1b}[A") : (application ? "\u{1b}OB" : "\u{1b}[B")
            send(txt: String(repeating: key, count: abs(lines)))
        }
        return true
    }

    /// Whole lines, upwards positive, at most a screenful. A wheel's notches are lines already, one at least each;
    /// a trackpad's points add up until they make a line, so a slow swipe still moves.
    private func wheelLines(for event: NSEvent, rows: Int) -> Int {
        let delta = event.scrollingDeltaY
        guard event.hasPreciseScrollingDeltas else {
            wheelRemainder = 0
            guard delta != 0 else { return 0 }
            return (delta > 0 ? 1 : -1) * min(rows, max(1, Int(abs(delta).rounded())))
        }
        // A new swipe, or a turn the other way, starts from nothing.
        if event.phase == .began || (delta != 0 && wheelRemainder != 0 && (delta > 0) != (wheelRemainder > 0)) {
            wheelRemainder = 0
        }
        wheelRemainder += delta
        let lineHeight = max(1, bounds.height / CGFloat(rows))
        let lines = Int(wheelRemainder / lineHeight)
        wheelRemainder -= CGFloat(lines) * lineHeight
        return max(-rows, min(rows, lines))
    }

    /// The cursor is a hollow box that stays still while the keyboard is elsewhere. SwiftTerm starts its blinking again
    /// whenever the shape or the size changes.
    func settleCursor() {
        guard window?.firstResponder !== self else { return }
        for caret in subviews where String(describing: type(of: caret)) == "CaretView" {
            caret.layer?.removeAllAnimations()
            caret.layer?.opacity = 1
        }
    }

    func enableFileDrops() {
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        send(txt: urls.map { Shell.quote($0.path) }.joined(separator: " ") + " ")
        window?.makeFirstResponder(self)
        return true
    }

    /// The scroller SwiftTerm installs is the classic always-visible one; the overlay style suits the rest of the app.
    func useOverlayScroller() {
        for case let scroller as NSScroller in subviews {
            scroller.scrollerStyle = .overlay
            scroller.alphaValue = 0
        }
    }
}

// MARK: - Session

/// A command a terminal runs first, before the user's shell takes over in the same pane (an AI review, #35; a project's
/// script, #121; what `diffcode terminal` was given, #226).
struct TerminalStart {
    /// Run by `/bin/sh -c`; it ends by starting the user's shell in its place, unless the tab is to close then.
    var line: String
    /// Shown dimmed at the top, saying what is going on.
    var banner: String
    /// What the tab goes by, whatever runs in it: the script's name.
    var name: String?
    /// Which script it is: run again, it takes the tab of a run that is over (#153).
    var script: String?
}

/// Whether a program is at work, told from what it prints: an agent waiting for its next task keeps running, but goes
/// quiet.
struct TerminalActivity {
    /// Quiet this long, a program is waiting rather than at work.
    static let quiet: TimeInterval = 2.5
    /// Output this soon after a key, a resize or a focus report is the program answering it (an echo, a redraw).
    static let echo: TimeInterval = 1
    private var lastPoke = -TimeInterval.infinity
    private var lastPrinted = -TimeInterval.infinity

    /// Something was sent to the program, or its screen changed size.
    mutating func poke(at time: TimeInterval) { lastPoke = time }

    /// The program printed something. True when that counts as work.
    @discardableResult
    mutating func printed(at time: TimeInterval) -> Bool {
        guard time - lastPoke >= Self.echo else { return false }
        lastPrinted = time
        return true
    }

    func isRecent(at time: TimeInterval) -> Bool { time - lastPrinted < Self.quiet }
}

/// One terminal, a pane of a tab: a shell running in a project directory (or, for a tab of no project, the home folder),
/// and the view that shows it. The view lives here, not in SwiftUI, so switching tabs or projects, or hiding the panel,
/// never restarts a shell.
@MainActor
@Observable
final class TerminalSession: Identifiable {
    let id = UUID()
    /// The project the tab belongs to; nil for a tab opened in the home folder.
    let projectID: UUID?
    let directory: URL

    /// Set by the running program (OSC 0/2); empty until one does.
    var title = ""
    /// The program in the foreground: the shell itself, or whatever it is running.
    var processName: String
    /// Something other than the shell is in the foreground.
    var isBusy = false
    /// What runs in the foreground printed something of its own lately: at work, not waiting for you.
    var isWorking = false
    /// The terminal rang its bell while it was not being looked at.
    var needsAttention = false

    @ObservationIgnored let view: DifTerminalView
    @ObservationIgnored weak var manager: TerminalManager?
    @ObservationIgnored private(set) var isStarted = false
    @ObservationIgnored private(set) var hasEnded = false
    /// Take keyboard focus as soon as the view is in a window.
    @ObservationIgnored var wantsFocus = false
    @ObservationIgnored private var exitSource: DispatchSourceProcess?
    @ObservationIgnored private var pty: PTYProcess?
    @ObservationIgnored private var startedAt = Date.distantPast
    /// What the notification of a finished command goes by (#134).
    @ObservationIgnored var watch = CommandWatch()
    /// What the notification of a program that calls for the user goes by (#190).
    @ObservationIgnored var calls = CallWatch()
    @ObservationIgnored private var messages = TerminalMessages()
    /// A notification was about this terminal, and it was not looked at since.
    @ObservationIgnored var hasNote = false
    @ObservationIgnored private var launchedAt: TimeInterval = 0
    @ObservationIgnored private var activity = TerminalActivity()
    @ObservationIgnored private var cursor: TerminalCursor
    @ObservationIgnored private var cursorWatch = TerminalCursorWatch()
    @ObservationIgnored fileprivate let start: TerminalStart?
    /// The script the tab was opened for is over: what ran it says so.
    @ObservationIgnored private var scriptIsOver = false
    /// Something was typed since then.
    @ObservationIgnored private var isUsedSince = false
    /// The shell it runs on this Mac (#92).
    @ObservationIgnored let launch: Shell.Launch

    init(projectID: UUID?, directory: URL, fontSize: Double, fontFamily: String?, start: TerminalStart? = nil, shell: String? = nil,
         cursor: TerminalCursor = .block) {
        self.projectID = projectID
        self.cursor = cursor
        self.directory = directory
        self.start = start
        launch = Shell.launch(shell)
        processName = directory.isSSH ? Shell.name : launch.name
        view = DifTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 260))
        view.font = Self.font(size: fontSize, family: fontFamily)
        view.enableFileDrops()
        view.useOverlayScroller()
        view.onBell = { [weak self] in self?.rang() }
        view.onInput = { [weak self] bytes, isReply in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if !isReply {
                if self.scriptIsOver { self.isUsedSince = true }
                self.calls.saw(at: now)
            }
            self.activity.poke(at: now)
            self.pty?.write(bytes)
        }
        view.onResize = { [weak self] in
            guard let self, let pty = self.pty else { return }
            self.activity.poke(at: ProcessInfo.processInfo.systemUptime)
            pty.resize(self.view.windowSize)
            self.view.settleCursor()
        }
        view.onTitle = { [weak self] title in
            guard let self, self.title != title else { return }
            if start != nil, title == ScriptCommand.overTitle {
                self.scriptIsOver = true
                self.title = ""
                return
            }
            self.title = title
        }
        view.onSwitchTab = { [weak self] step in
            guard let manager = self?.manager else { return }
            switch step {
            case .number(let number): manager.select(number: number)
            case .step(let delta): _ = manager.cycle(delta)
            }
        }
        view.onShortcut = { [weak self] event in self?.manager?.runShortcut(event) ?? false }
        view.onMenu = { [weak self] in
            guard let self else { return nil }
            return self.manager?.menu(for: self)
        }
        applyTheme(TerminalTheme.current(for: NSApp.effectiveAppearance))
        view.getTerminal().setCursorStyle(cursor.style)
    }

    /// The shape chosen in Settings (#121); a program that chose its own keeps it until it gives it back.
    func applyCursor(_ cursor: TerminalCursor) {
        self.cursor = cursor
        guard !cursorWatch.isChosen else { return }
        view.getTerminal().setCursorStyle(cursor.style)
        view.settleCursor()
    }

    /// Output from the program, on its way to the screen.
    private func show(_ bytes: ArraySlice<UInt8>) {
        for message in messages.read(bytes) { rang(saying: message) }
        var from = bytes.startIndex
        for end in cursorWatch.read(bytes) {
            view.feed(byteArray: bytes[from..<end])
            view.getTerminal().setCursorStyle(cursor.style)
            from = end
        }
        if from < bytes.endIndex { view.feed(byteArray: bytes[from...]) }
    }

    #if DEBUG || DIF_HOOKS
    /// Output as if the program had printed it, for tests.
    func receive(_ text: String) { show(Array(text.utf8)[...]) }
    #endif

    /// `family`: a family picked in Settings (a Nerd Font, say, for the icons in a shell prompt), or nil for the
    /// default face.
    static func font(size: Double, family: String?) -> NSFont {
        MonospaceFonts.font(family: family, size: size)
    }

    var displayTitle: String { start?.name ?? (title.isEmpty ? processName : title) }

    /// What the tab was opened for (a script's name), or what the program says it is doing, when that adds something to
    /// its name.
    var subtitle: String { start?.name ?? (title == processName ? "" : title) }

    /// Launches the shell. Called once the view has its real size, so the first prompt is laid out for it.
    func startIfNeeded() {
        guard !isStarted else { return }
        isStarted = true
        // SwiftTerm allocates every scrollback line up front, at the current width. Sizing the history
        // only now, when the width is final, avoids re-flowing thousands of empty lines on first layout.
        view.getTerminal().changeHistorySize(TerminalManager.scrollbackLines)
        var isDirectory: ObjCBool = false
        let exists = !directory.isSSH && FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue
        let start = exists ? directory.path : NSHomeDirectory()
        let spawned: PTYProcess?
        if self.start == nil, let target = directory.sshTarget {
            // A repository on another computer (#13): a login shell there, in its folder. ssh asks for anything it
            // needs (a password, a new host's key) right here.
            let remote = SSH.terminalCommand(in: directory.remotePath, on: target)
            spawned = PTYProcess.spawn(executable: "/usr/bin/ssh", arguments: ["ssh"] + SSH.configArguments + ["-t"] + target.arguments + [remote],
                                       environment: Shell.environment(directory: start), directory: start, size: view.windowSize)
        } else if let first = self.start {
            view.feed(text: "\u{1B}[2m" + first.banner + "\u{1B}[0m\r\n\r\n")
            // The command finds its tools on the login shell's PATH, as git hooks do; the shell after it sets up its own.
            var environment = Shell.environment(directory: start)
            if let path = AppEnvironment.toolEnvironment(waitingUpTo: 5)["PATH"] {
                environment = environment.filter { !$0.hasPrefix("PATH=") } + ["PATH=" + path]
            }
            spawned = PTYProcess.spawn(executable: "/bin/sh", arguments: ["sh", "-c", first.line],
                                       environment: environment, directory: start, size: view.windowSize)
        } else {
            // A leading dash in argv[0] is how a shell is told it is a login shell, which is what loads the user's PATH.
            // The shell chosen in Settings (#92), else the login shell.
            spawned = PTYProcess.spawn(executable: launch.executable, arguments: launch.argv,
                                       environment: Shell.environment(directory: start),
                                       directory: start, size: view.windowSize)
        }
        guard let pty = spawned else {
            couldNotStart()
            return
        }
        pty.onData = { [weak self] bytes in
            self?.show(bytes)
            self?.printed()
        }
        self.pty = pty
        startedAt = Date()
        launchedAt = ProcessInfo.processInfo.systemUptime
        // The pane closes when the shell exits, whatever it leaves running on the terminal behind it.
        let pid = pty.pid
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in self?.shellExited(pid) }
        source.activate()
        exitSource = source
    }

    private func couldNotStart() {
        hasEnded = true
        view.feed(text: L("Could not start \(launch.executable).", "无法启动 \(launch.executable)。") + "\r\n")
    }

    private func shellExited(_ pid: pid_t) {
        exitSource?.cancel()
        exitSource = nil
        guard !hasEnded else { return }
        hasEnded = true
        var status: Int32 = 0
        let reaped = waitpid(pid, &status, WNOHANG) == pid
        pty?.close()
        pty = nil
        // Status 127 straight away is the child saying it could not run the shell at all.
        // Leave the pane up with the reason, instead of having it blink out of existence.
        let exitCode = (status >> 8) & 0xFF
        if reaped, status & 0x7F == 0, exitCode == 127, Date().timeIntervalSince(startedAt) < 2 {
            hasEnded = false
            couldNotStart()
            return
        }
        manager?.shellEnded(in: self)
        manager?.sessionEnded(self)
    }

    /// Something goes on here whose end is waited for.
    var isWatched: Bool { watch.isOpen || calls.isOpen }

    /// What a program that calls for the user goes by: the name on the tab, which an agent gives its task.
    var callName: String {
        let name = TerminalMessages.clean(displayTitle) ?? processName
        return name.count > 60 ? name.prefix(59) + "…" : name
    }

    /// The name of a command that finished here: the script's, for the first thing a tab opened for one ran.
    func name(of command: CommandWatch.Finished) -> String {
        start?.name.flatMap { command.startedAt - launchedAt < 5 ? $0 : nil } ?? command.name
    }

    func applyTheme(_ theme: TerminalTheme) {
        func color(_ hex: UInt32) -> SwiftTerm.Color {
            SwiftTerm.Color(red: UInt16((hex >> 16) & 0xFF) * 257, green: UInt16((hex >> 8) & 0xFF) * 257, blue: UInt16(hex & 0xFF) * 257)
        }
        view.installColors(theme.ansi.map(color))
        view.nativeBackgroundColor = NSColor(hex: theme.background)
        view.nativeForegroundColor = NSColor(hex: theme.foreground)
        view.caretColor = NSColor(hex: theme.cursor)
        view.selectedTextBackgroundColor = theme.selection
        view.layer?.backgroundColor = NSColor(hex: theme.background).cgColor
        view.needsDisplay = true
    }

    /// Output arrived, on the main thread.
    private func printed() {
        let now = ProcessInfo.processInfo.systemUptime
        guard activity.printed(at: now), hasProgram else { return }
        let isFirst = !calls.isOpen
        calls.printed(at: now)
        if isFirst { manager?.updatePolling() }
        if isBusy, !isWorking { isWorking = true }
    }

    /// Something runs in it that may call for the user. What an ssh runs on the other computer is out of sight: there, its
    /// shell counts too.
    var hasProgram: Bool { isBusy || directory.isSSH }

    /// The program takes text that is typed or pasted, as agents do and shells at their prompt. A build does not.
    var takesText: Bool { view.getTerminal().bracketedPasteMode }

    /// Refreshes `processName`, `isBusy` and `isWorking` from the terminal's foreground process group and its output.
    func pollForeground() {
        view.refreshScroller()
        guard !hasEnded, let pty, let foreground = pty.foregroundGroup else { return }
        let busy = foreground != pty.pid
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(foreground, &buffer, UInt32(buffer.count))
        var name = length > 0 ? String(cString: buffer) : launch.name
        if name.hasPrefix("-") { name.removeFirst() }
        if busy != isBusy { isBusy = busy }
        let working = busy && activity.isRecent(at: ProcessInfo.processInfo.systemUptime)
        if working != isWorking { isWorking = working }
        if name != processName { processName = name }
    }

    /// True when closing would kill something the user started.
    var hasForegroundJob: Bool {
        guard !hasEnded, let pty, let foreground = pty.foregroundGroup else { return false }
        return foreground != pty.pid
    }

    /// Whether `script` may run here again (#153): its last run is over, and nothing else goes on in the terminal. Over
    /// SSH, where that is out of sight, only one nothing was typed in since will do.
    func canRunAgain(_ script: String) -> Bool {
        guard start?.script == script else { return false }
        return hasEnded || (scriptIsOver && (directory.isSSH ? !isUsedSince : !hasForegroundJob))
    }

    /// The program asks for the user, with a bell or in words.
    private func rang(saying text: String? = nil) {
        let isActive = NSApp?.isActive ?? false
        let focused = view.window?.firstResponder === view && isActive
        if !focused {
            needsAttention = true
            // A bell is how a coding agent says "your turn". Nudge the Dock icon if Dif is in the background.
            if !isActive { _ = NSApp?.requestUserAttention(.informationalRequest) }
        }
        manager?.called(in: self, saying: text)
    }

    /// Ends the shell and everything it started.
    func terminate() {
        guard !hasEnded else { return }
        hasEnded = true
        exitSource?.cancel()
        exitSource = nil
        guard let pty else { return }
        self.pty = nil
        let pid = pty.pid
        // Hang up first, as closing a terminal window does; an interactive shell ignores a plain SIGTERM.
        kill(pid, SIGHUP)
        // Giving up the terminal makes the kernel hang up on whatever is still in the foreground.
        pty.close()
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            waitpid(pid, &status, 0) // reap it, so no zombie lingers until Dif quits
        }
    }
}

// MARK: - Tab

/// A terminal tab: one terminal, or several panes sharing its room (#121).
struct TerminalTab: Identifiable, Equatable {
    let id = UUID()
    /// The project the tab belongs to; nil for a tab opened in the home folder.
    let projectID: UUID?
    var panes: PaneTree<TerminalSession.ID>
    /// The pane used last: what the tab goes by in the list, and where commands go while the keyboard is elsewhere.
    var active: TerminalSession.ID
}

// MARK: - Manager

/// Every open terminal tab, and the panel that shows one of them beside the list of them all.
@MainActor
@Observable
final class TerminalManager {
    /// Lines of history per terminal. Each costs about 26 bytes per column whether used or not
    /// (≈ 8 MB for a full-width terminal), so this is a budget, not a free number.
    static let scrollbackLines = 2000
    /// How long the panel takes to fill the window, and to go back.
    static let maximizeDuration = 0.28

    /// Every terminal there is: each the only pane of its tab, or one of several (#121).
    private(set) var sessions: [TerminalSession] = []
    /// The tabs, in the order they were opened.
    private(set) var openTabs: [TerminalTab] = []
    var isVisible = false {
        didSet {
            guard isVisible != oldValue else { return }
            updatePolling()
            // A project whose terminal shows gets its tabs from last time (#88).
            if isVisible, let project = store?.currentProject { restoreTabs(for: project) }
            // Remembered, so the terminals come back when DiffCode starts again (#40).
            if let settings = store?.settings, settings.terminalVisible != isVisible {
                settings.terminalVisible = isVisible
                // While an edit round or a layout switch is being applied, the draft must not be written as a
                // preference; Done, Cancel or the switch's own save writes the fields that belong to the saved layout.
                if store?.applyingLayout != true { settings.save() }
            }
            store?.layoutVisibilityChanged()
        }
    }
    /// The panel fills the window, over everything else; back, it is where and as big as it was.
    private(set) var isMaximized = false
    /// The terminal that has keyboard focus, if one does.
    var focusedID: UUID?
    /// The tab picked last, in the list or by typing in it.
    private(set) var selectedID: TerminalTab.ID?
    /// The project that was current when a tab of no project was picked: outside the maximized panel, that tab shows
    /// while this project is current.
    private var homeTabProjectID: UUID?
    /// While the panel grows to fill the window or shrinks back, a picture of it does the moving (#?): the real panel
    /// is already where it ends up, out of sight, so its terminal is resized once and nothing it shows lags behind.
    private(set) var still: Still?

    struct Still {
        /// What the terminals that show looked like when the move began, and where each was.
        var panes: [Pane]
        /// The dividers between them.
        var lines: [CGRect]
        /// The panel is laid out maximized, as it ends up when growing.
        var maximized: Bool
        /// Where it is: the whole window, or its place in the plan.
        var grown: Bool

        struct Pane {
            var image: NSImage
            var origin: CGPoint
            var dimmed: Bool
        }
    }
    /// How big the room is that the panes of the tab on screen share.
    @ObservationIgnored var paneArea = CGSize(width: 900, height: 600)

    @ObservationIgnored weak var store: AppStore?
    @ObservationIgnored private var lastActive: [UUID: TerminalTab.ID] = [:]
    /// Tabs open when DiffCode last quit (#88), each opened again the first time its project's terminal shows, so
    /// projects not looked at start no shell.
    @ObservationIgnored var pendingTabs: [SavedTerminalTab] = []
    /// The main window keeps its tabs for next time; a folder's window doesn't.
    @ObservationIgnored private var savesTabs = false
    @ObservationIgnored private var quitting = false
    @ObservationIgnored private var focusObservation: NSKeyValueObservation?
    @ObservationIgnored private var pollTimer: Timer?
    /// When DiffCode went to the background.
    @ObservationIgnored private var leftFrontAt = -TimeInterval.infinity
    /// Keeps the timer running in the background while a command does (#134): the system slows down a hidden app's.
    @ObservationIgnored private var awake: NSObjectProtocol?

    func sessions(for project: Project) -> [TerminalSession] {
        sessions.filter { $0.projectID == project.id }
    }

    func hasSessions(_ project: Project) -> Bool { sessions.contains { $0.projectID == project.id } }

    func needsAttention(_ project: Project) -> Bool { sessions.contains { $0.projectID == project.id && $0.needsAttention } }

    var focused: TerminalSession? { focusedID.flatMap(session) }

    func session(_ id: UUID) -> TerminalSession? { sessions.first { $0.id == id } }

    func tab(_ id: TerminalTab.ID) -> TerminalTab? { openTabs.first { $0.id == id } }

    /// The tab a terminal is in.
    func tab(of session: TerminalSession) -> TerminalTab? { openTabs.first { $0.panes.contains(session.id) } }

    /// A tab's terminals, from the left and the top.
    func panes(of tab: TerminalTab) -> [TerminalSession] { tab.panes.panes.compactMap(session) }

    /// Every tab, in the order the sidebar lists their projects, those of no project last; a project's own in the order
    /// they were opened.
    var tabs: [TerminalTab] {
        let order = Dictionary((store?.projectsAsListed ?? []).enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return openTabs.enumerated().sorted { a, b in
            let first = a.element.projectID.flatMap { order[$0] } ?? Int.max
            let second = b.element.projectID.flatMap { order[$0] } ?? Int.max
            return first != second ? first < second : a.offset < b.offset
        }.map(\.element)
    }

    /// The tab the panel shows. Maximized, the one picked last, whatever it belongs to. Otherwise the one picked last
    /// while it belongs to the current project (a tab of no project: while the project it was picked in is current),
    /// else the current project's own.
    func shownTab(in project: Project?) -> TerminalTab? {
        let picked = selectedID.flatMap(tab)
        if isMaximized { return picked ?? tabs.first }
        if let picked, let owner = picked.projectID ?? homeTabProjectID, owner == project?.id { return picked }
        return project.flatMap { activeTab(for: $0) }
    }

    /// The terminal of the tab that shows; of several panes, the one used last.
    func shown(in project: Project?) -> TerminalSession? {
        shownTab(in: project).flatMap { session($0.active) }
    }

    /// The tabs the panel lists, and the keys go by: of the project on screen, with those of no project; of every project
    /// where the list is the way to the others, maximized or with the sidebar hidden (#212).
    var listedTabs: [TerminalTab] {
        guard !listsEveryTab else { return tabs }
        let current = store?.currentProject?.id
        return tabs.filter { $0.projectID == nil || $0.projectID == current }
    }

    private var listsEveryTab: Bool { isMaximized || store?.sidebarVisible == false }

    /// Whether the panel lists its tabs (#76): with a second terminal in the project on screen. A home folder's tab doesn't
    /// bring the list: people seldom work there. One that `diffcode terminal` opened in a folder of no project does (#226),
    /// as the list is the only way to it. Maximized or with the sidebar hidden it always shows: there it is the way to the
    /// other tabs.
    var listShown: Bool {
        guard !openTabs.isEmpty else { return false }
        if listsEveryTab { return true }
        guard let project = store?.currentProject else { return false }
        let elsewhere = openTabs.filter(isInFolderOfNoProject)
        if openTabs.count(where: { $0.projectID == project.id }) + elsewhere.count > 1 { return true }
        return !elsewhere.isEmpty && shownTab(in: project)?.id != elsewhere[0].id
    }

    /// A tab of no project that is no home folder's: opened by `diffcode terminal`, now or before the last quit.
    private func isInFolderOfNoProject(_ tab: TerminalTab) -> Bool {
        tab.projectID == nil && panes(of: tab).contains { $0.start != nil || $0.directory.path != NSHomeDirectory() }
    }

    /// The terminal that commands act on in a project: the focused one, else the one last used there.
    func active(for project: Project) -> TerminalSession? {
        activeTab(for: project).flatMap { session($0.active) }
    }

    private func activeTab(for project: Project) -> TerminalTab? {
        if let focused, focused.projectID == project.id, let tab = tab(of: focused) { return tab }
        let own = openTabs.filter { $0.projectID == project.id }
        if let id = lastActive[project.id], let tab = own.first(where: { $0.id == id }) { return tab }
        return own.last
    }

    // MARK: Window

    /// Follows keyboard focus, so the panel knows which terminal is live: the tab typed in is the one picked.
    func attach(to window: NSWindow) {
        focusObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
            // The first responder only ever changes on the main thread, and KVO reports it there.
            MainActor.assumeIsolated {
                guard let self else { return }
                let responder = window.firstResponder
                let session = self.sessions.first { $0.view === responder }
                for other in self.sessions where other.view !== responder { other.view.dropComposition() }
                if self.focusedID != session?.id { self.focusedID = session?.id }
                if let session {
                    self.picked(session)
                    if session.needsAttention { session.needsAttention = false }
                }
            }
        }
        updatePolling()
    }

    /// Remembers the terminal's tab as the one picked, and as its project's last used, and the terminal as the pane last
    /// used in it.
    private func picked(_ session: TerminalSession) {
        guard let index = openTabs.firstIndex(where: { $0.panes.contains(session.id) }) else { return }
        if openTabs[index].active != session.id { openTabs[index].active = session.id }
        if selectedID != openTabs[index].id { selectedID = openTabs[index].id }
        if let project = session.projectID {
            lastActive[project] = openTabs[index].id
        } else if !isMaximized, homeTabProjectID != store?.currentProject?.id {
            homeTabProjectID = store?.currentProject?.id
        }
    }

    /// Tests run without an application.
    private var isInFront: Bool { NSApp?.isActive ?? false }

    /// What every tab is running is polled only while the panel is on screen; with no terminal, a hidden panel or a
    /// covered window there is nothing to look at and no timer, unless commands are watched for their end (#134).
    func updatePolling() {
        let interval = pollInterval(at: ProcessInfo.processInfo.systemUptime, inFront: isInFront)
        let keepAwake = interval != nil && !isInFront && sessions.contains(where: \.isWatched)
        if keepAwake, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "A command runs in a terminal")
        } else if !keepAwake, let token = awake {
            ProcessInfo.processInfo.endActivity(token)
            awake = nil
        }
        guard interval != pollTimer?.timeInterval else { return }
        pollTimer?.invalidate()
        pollTimer = nil
        guard let interval else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
        timer.tolerance = interval / 3
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        poll()
    }

    /// How often the terminals are asked what they run; nil when nobody wants to know. With the panel out of sight only
    /// the notifications do: in front always, in the background until the last command there has finished.
    func pollInterval(at time: TimeInterval, inFront: Bool) -> TimeInterval? {
        guard !openTabs.isEmpty, let store else { return nil }
        if isVisible, store.isWindowVisible { return 1.5 }
        guard store.settings.notifyCommandEnd else { return nil }
        return inFront || time - leftFrontAt < 5 || sessions.contains(where: \.isWatched) ? 3 : nil
    }

    private func poll() {
        for session in sessions { session.pollForeground() }
        readCommands(inFront: isInFront, at: ProcessInfo.processInfo.systemUptime)
        updatePolling()
    }

    // MARK: Commands that finish (#134), programs that call (#190)

    /// The terminal is on screen in its window: with DiffCode in front, the user sees what goes on there.
    func isInView(_ session: TerminalSession) -> Bool {
        guard isVisible, let store, store.isWindowVisible, store.shownRegions.contains(.terminal) else { return false }
        return shownTab(in: store.currentProject)?.panes.contains(session.id) == true
    }

    /// DiffCode goes to the background: a command that has finished by now did so in front of the user.
    func leftFront() {
        guard store?.settings.notifyCommandEnd == true, !sessions.isEmpty else { return }
        leftFrontAt = ProcessInfo.processInfo.systemUptime
        for session in sessions { session.pollForeground() }
        readCommands(inFront: true, at: leftFrontAt)
    }

    /// The switch in Settings › Tools.
    func setNotifyCommandEnd(_ on: Bool) {
        guard let store, store.settings.notifyCommandEnd != on else { return }
        store.settings.notifyCommandEnd = on
        store.settings.save()
        if on { CommandNotifier.shared.ask() } else { readCommands(inFront: true, at: 0) }
        updatePolling()
    }

    /// Takes a reading of every terminal, and tells of the commands that have finished.
    func readCommands(inFront: Bool, at time: TimeInterval) {
        guard store?.settings.notifyCommandEnd == true else {
            for session in sessions where session.isWatched { (session.watch, session.calls) = (CommandWatch(), CallWatch()) }
            return
        }
        for session in sessions {
            let isSeen = inFront && isInView(session)
            if isSeen { looked(at: session, time) }
            if let done = session.watch.read(running: session.isBusy ? session.processName : nil, inFront: isSeen, at: time) {
                tell(done, in: session)
            }
            guard session.hasProgram else {
                session.calls.forget()
                continue
            }
            if let seconds = session.calls.hasStopped(waits: session.takesText, at: time) {
                session.needsAttention = true
                let name = session.callName, time = CommandWatch.duration(seconds)
                tell(L("\(name) worked for \(time) and is waiting for you", "\(name) 忙了 \(time)，停下来等你了"), in: session)
            }
        }
    }

    /// A program asks for the user, with a bell or in words of its own.
    func called(in session: TerminalSession, saying text: String?) {
        guard store?.settings.notifyCommandEnd == true else { return }
        if isInFront, isInView(session) { return looked(at: session, ProcessInfo.processInfo.systemUptime) }
        guard session.calls.called() else { return }
        tell(text ?? L("\(session.callName) rang the bell", "\(session.callName) 响铃了"), in: session)
    }

    private func looked(at session: TerminalSession, _ time: TimeInterval) {
        session.calls.saw(at: time)
        if session.hasNote {
            session.hasNote = false
            CommandNotifier.shared.clear(session.id)
        }
    }

    /// The shell exited by itself, with what it ran.
    func shellEnded(in session: TerminalSession) {
        guard store?.settings.notifyCommandEnd == true,
              let done = session.watch.ended(inFront: isInFront && isInView(session), at: ProcessInfo.processInfo.systemUptime) else { return }
        tell(done, in: session)
    }

    private func tell(_ done: CommandWatch.Finished, in session: TerminalSession) {
        let name = session.name(of: done), time = CommandWatch.duration(done.seconds)
        tell(L("\(name) finished after \(time)", "\(name) 运行结束，用时 \(time)"), in: session)
    }

    private func tell(_ text: String, in session: TerminalSession) {
        session.hasNote = true
        CommandNotifier.shared.post(.init(title: session.projectID.flatMap { store?.project($0) }?.name ?? L("Home", "主目录"), body: text,
                                          session: session.id, project: session.projectID))
    }

    /// Shows the terminal a notification was about, in its project; the project alone once the terminal has gone. False
    /// when neither is this window's.
    func reveal(session id: UUID, project: UUID?) -> Bool {
        if let session = session(id), let tab = tab(of: session) {
            isVisible = true
            picked(session)
            if let tab = self.tab(tab.id) { select(tab) }
            return true
        }
        guard let store, let project = project.flatMap(store.project) else { return false }
        store.select(project)
        return true
    }

    // MARK: Actions

    /// ⌥F12, as in the IDE: show and focus the terminal, or hide it when it already has focus.
    func toggle() {
        guard AppEnvironment.hasTerminal, let store, let project = store.currentProject else { return }
        restoreTabs(for: project)
        let shown = shown(in: project)
        if isVisible, let shown, focusedID == shown.id {
            // The last part on screen stays (#43).
            store.hideTerminals()
        } else {
            isVisible = true
            if let shown { focus(shown) } else { open(in: project) }
        }
    }

    func hide() {
        guard isVisible else { return }
        let hadFocus = focusedID != nil
        if isMaximized { restore(animated: false) }
        isVisible = false
        if hadFocus { store?.focusAfterHiding() }
    }

    /// The terminals were on screen when DiffCode quit (#40): they come back, as ⌥F12 would bring them; the keyboard
    /// stays where it is. The main window's tabs from then open again, each project's the first time its terminal
    /// shows (#88); without them (saved by an older version), a shell in the current project.
    func restoreAtLaunch() {
        guard AppEnvironment.hasTerminal, let store else { return }
        savesTabs = store.isMainWindow
        let ready = store.settings.terminalVisible && store.currentProject.map { !$0.needsAccess } == true
        if savesTabs, let saved = store.settings.terminalTabs {
            pendingTabs = saved
            if ready { isVisible = true }
            return
        }
        guard ready, let project = store.currentProject else { return }
        open(in: project, takeFocus: false)
    }

    /// Another project became the current one: its tabs from last time open if the terminals show (#88).
    func projectChanged() {
        if isVisible, let project = store?.currentProject { restoreTabs(for: project) }
    }

    /// Opens again the project's tabs that were open when DiffCode last quit (#88), each in its folder, the one used
    /// last there picked; tabs of the home folder come along with the first. The keyboard stays where it is. True when
    /// any opened.
    @discardableResult
    func restoreTabs(for project: Project) -> Bool {
        guard !pendingTabs.isEmpty, !project.needsAccess else { return false }
        var mine: [SavedTerminalTab] = [], home: [SavedTerminalTab] = []
        pendingTabs.removeAll { tab in
            if tab.project == project.key {
                mine.append(tab)
                return true
            }
            if tab.project.isEmpty {
                home.append(tab)
                return true
            }
            return false
        }
        guard !mine.isEmpty || !home.isEmpty else { return false }
        let before = selectedID
        var active: TerminalTab?, last: TerminalTab?
        for saved in mine {
            guard let tab = reopen(saved, projectID: project.id, fallback: project.url) else { continue }
            last = tab
            if saved.active { active = tab }
        }
        for saved in home { _ = reopen(saved, projectID: nil, fallback: URL(fileURLWithPath: NSHomeDirectory())) }
        if let shown = active ?? last {
            lastActive[project.id] = shown.id
            selectedID = shown.id
        } else {
            selectedID = before
        }
        tabsChanged()
        return true
    }

    /// One tab from last time, with its panes as they were (#121); a pane whose folder is gone opens in `fallback`.
    private func reopen(_ saved: SavedTerminalTab, projectID: UUID?, fallback: URL) -> TerminalTab? {
        guard AppEnvironment.hasTerminal else { return nil }
        let panes = (saved.panes ?? .pane(saved.directory)).map { folder in
            makeSession(projectID: projectID, directory: Self.isFolder(folder) ? URL(fileURLWithPath: folder) : fallback, start: nil).id
        }
        let ids = panes.panes
        let tab = TerminalTab(projectID: projectID, panes: panes, active: ids.indices.contains(saved.activePane) ? ids[saved.activePane] : ids[0])
        openTabs.append(tab)
        isVisible = true
        if let session = session(tab.active) { picked(session) }
        return tab
    }

    private static func isFolder(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Keeps the tabs for next time (#88).
    func saveTabs() {
        guard savesTabs, !quitting, let store else { return }
        let saved = tabsToSave()
        guard store.settings.terminalTabs != saved else { return }
        store.settings.terminalTabs = saved
        store.settings.save()
    }

    /// Every tab open, in the list's order, with its panes, and those not opened again yet.
    func tabsToSave() -> [SavedTerminalTab] {
        guard let store else { return pendingTabs }
        return tabs.compactMap { tab in
            let folders = tab.panes.map { session($0)?.directory.path ?? "" }
            let pane = tab.panes.panes.firstIndex(of: tab.active) ?? 0
            var out = SavedTerminalTab(project: "", directory: folders.panes[pane], active: selectedID == tab.id)
            if folders.isSplit {
                out.panes = folders
                out.activePane = pane
            }
            if let id = tab.projectID {
                guard let project = store.project(id) else { return nil }
                out.project = project.key
                out.active = lastActive[id] == tab.id
            }
            return out
        } + pendingTabs
    }

    /// Opens a new tab in the project and gives it the keyboard (unless `takeFocus` is false).
    @discardableResult
    func open(in project: Project, directory: URL? = nil, start: TerminalStart? = nil, takeFocus: Bool = true) -> TerminalSession? {
        add(projectID: project.id, directory: directory ?? project.url, start: start, takeFocus: takeFocus)
    }

    /// Runs a script: once its last run in the project is over, in that one's tab, afresh and with the old output gone
    /// (#153); else in a tab of its own.
    func run(_ start: TerminalStart, in project: Project) {
        let free = sessions(for: project).filter { session in start.script.map(session.canRunAgain) == true }
        let shown = shownTab(in: project)
        guard let old = free.last(where: { shown?.panes.contains($0.id) == true }) ?? free.last,
              let index = openTabs.firstIndex(where: { $0.panes.contains(old.id) }) else {
            open(in: project, start: start)
            return
        }
        let new = makeSession(projectID: project.id, directory: project.url, start: start)
        openTabs[index].panes = openTabs[index].panes.map { $0 == old.id ? new.id : $0 }
        openTabs[index].active = new.id
        old.terminate()
        sessions.removeAll { $0.id == old.id }
        isVisible = true
        focus(new)
        tabsChanged()
    }

    /// Opens a tab of no project, in the home folder.
    @discardableResult
    func openHome(takeFocus: Bool = true) -> TerminalSession? {
        add(projectID: nil, directory: URL(fileURLWithPath: NSHomeDirectory()), start: nil, takeFocus: takeFocus)
    }

    /// Opens a tab for `diffcode terminal` (#226), in the project or, with none, as a tab of no project. In the background
    /// nothing on screen changes: not the tab that shows, nor the panel, nor what has the keyboard.
    @discardableResult
    func open(_ start: TerminalStart, in project: Project?, directory: URL, background: Bool, takeFocus: Bool = true) -> TerminalSession? {
        guard background else { return add(projectID: project?.id, directory: directory, start: start, takeFocus: takeFocus) }
        let before = (isVisible, selectedID, homeTabProjectID)
        // The project's tabs from last time come first (#88): the one used last there stays that.
        if let project { restoreTabs(for: project) }
        let lastUsed = lastActive
        guard let session = add(projectID: project?.id, directory: directory, start: start, takeFocus: false) else { return nil }
        (isVisible, selectedID, homeTabProjectID) = before
        lastActive = lastUsed
        tabsChanged()
        // Out of sight nothing lays it out, which is when the others start. As large as one that was, so that what it
        // prints until it is looked at has its lines where they will be.
        if let size = sessions.last(where: { $0.isStarted && $0.projectID == session.projectID })?.view.frame.size ?? sessions.last(where: \.isStarted)?.view.frame.size {
            session.view.setFrameSize(size)
        }
        session.startIfNeeded()
        return session
    }

    @discardableResult
    private func add(projectID: UUID?, directory: URL, start: TerminalStart?, takeFocus: Bool) -> TerminalSession? {
        guard AppEnvironment.hasTerminal else { return nil }
        // The project's tabs from last time come first, as they were (#88).
        if let projectID, let project = store?.project(projectID) { restoreTabs(for: project) }
        let session = makeSession(projectID: projectID, directory: directory, start: start)
        openTabs.append(TerminalTab(projectID: projectID, panes: .pane(session.id), active: session.id))
        isVisible = true
        picked(session)
        tabsChanged()
        if takeFocus { focus(session) }
        return session
    }

    /// A terminal, not yet in a tab.
    private func makeSession(projectID: UUID?, directory: URL, start: TerminalStart?) -> TerminalSession {
        let session = TerminalSession(projectID: projectID, directory: directory,
                                      fontSize: store?.settings.terminalFontSize ?? 12,
                                      fontFamily: store?.settings.terminalFontFamily, start: start,
                                      shell: store?.settings.terminalShell, cursor: store?.settings.terminalCursor ?? .block)
        session.manager = self
        sessions.append(session)
        return session
    }

    /// A tab or a pane came, went or was divided anew.
    private func tabsChanged() {
        updatePolling()
        saveTabs()
    }

    /// ⌘T or ＋: a new tab in the current project; maximized, in the project of the tab that shows (a tab of no project
    /// gets a sibling in the home folder), as a terminal opens a new tab where the current one is.
    func newTab() {
        guard let store else { return }
        if isMaximized, let shown = shown(in: store.currentProject) {
            if let id = shown.projectID, let project = store.project(id) { open(in: project) } else { openHome() }
        } else if let project = store.currentProject {
            open(in: project)
        }
    }

    func openInCurrentProject() { newTab() }

    func focus(_ session: TerminalSession) {
        picked(session)
        if let window = session.view.window {
            window.makeFirstResponder(session.view)
        } else {
            session.wantsFocus = true // its container takes focus when SwiftUI mounts it
        }
    }

    func focusActive() {
        guard let project = store?.currentProject, let session = shown(in: project) else { return }
        if !isVisible { isVisible = true }
        focus(session)
    }

    /// A tab was picked in the list, by its number or by stepping. Outside the maximized panel, a tab of another project
    /// shows that project, as picking it in the sidebar would; maximized, that waits until the panel goes back.
    func select(_ tab: TerminalTab) {
        guard let session = session(tab.active) else { return }
        if !isMaximized, let id = session.projectID, id != store?.currentProject?.id, let project = store?.project(id) {
            store?.select(project)
        }
        if session.projectID == nil, !isMaximized { homeTabProjectID = store?.currentProject?.id }
        focus(session)
    }

    /// ⌘1 to ⌘9 in a terminal: the tab at that place in the list.
    func select(number: Int) {
        let list = listedTabs
        guard number >= 1, number <= list.count else { return NSSound.beep() }
        select(list[number - 1])
    }

    /// Moves to the neighbouring tab in the list. Returns false when no terminal has focus.
    func cycle(_ delta: Int) -> Bool {
        guard let focused else { return false }
        let list = listedTabs, current = tab(of: focused)?.id
        guard list.count > 1, let index = list.firstIndex(where: { $0.id == current }) else { return true }
        select(list[(index + delta + list.count) % list.count])
        return true
    }

    /// ⇧⌘' or the panel's button: the terminals fill the window, and go back. Back, the project of the tab picked
    /// meanwhile becomes the current one.
    func toggleMaximized() {
        guard AppEnvironment.hasTerminal, still == nil, let store, let project = store.currentProject, !project.needsAccess else { return }
        if isMaximized {
            restore(animated: true)
            return
        }
        restoreTabs(for: project)
        let wasVisible = isVisible
        if shown(in: project) == nil { open(in: project, takeFocus: false) }
        if let shown = shownTab(in: project) { selectedID = shown.id }
        if wasVisible {
            move(maximizing: true)
        } else {
            isVisible = true
            isMaximized = true
        }
        if let shown = shown(in: project) { focus(shown) }
    }

    /// Back at once, for something else in the window to show.
    func leaveMaximized() { restore(animated: false) }

    private func restore(animated: Bool) {
        guard isMaximized, let store else { return }
        let picked = selectedID.flatMap(tab).flatMap { session($0.active) }
        if let id = picked?.projectID, id != store.currentProject?.id, let project = store.project(id) {
            store.select(project)
        } else if let picked, picked.projectID == nil {
            homeTabProjectID = store.currentProject?.id
        }
        if animated { move(maximizing: false) } else { isMaximized = false }
        if animated, let picked, focusedID == picked.id || focusedID == nil { focus(picked) }
    }

    /// Puts the panel where it ends up at once, out of sight, and moves a picture of it there from where it was.
    private func move(maximizing: Bool) {
        guard still == nil else { return }
        still = picture(maximizing: maximizing)
        isMaximized = maximizing
        // The picture is drawn where it starts before it moves.
        DispatchQueue.main.async { [weak self] in
            withAnimation(.snappy(duration: Self.maximizeDuration)) {
                self?.still?.grown = maximizing
            } completion: {
                self?.still = nil
            }
        }
    }

    /// What the panel's move shows: the terminals on screen, each where it is.
    private func picture(maximizing: Bool) -> Still {
        var out = Still(panes: [], lines: [], maximized: maximizing, grown: !maximizing)
        guard let tab = shownTab(in: store?.currentProject) else { return out }
        let layout = PaneLayout(tab.panes, in: CGRect(origin: .zero, size: paneArea))
        let inset = TerminalContainerView.inset
        out.lines = layout.dividers.map(\.line)
        out.panes = layout.panes.compactMap { pane in
            guard let image = session(pane.id)?.view.still() else { return nil }
            return .init(image: image, origin: CGPoint(x: pane.frame.minX + inset.left, y: pane.frame.minY + inset.top),
                         dimmed: tab.panes.isSplit && pane.id != tab.active)
        }
        return out
    }

    // MARK: Panes (#121)

    /// ⌘D and ⇧⌘D, or the right-click menu: divides the terminal that has the keyboard (else the one used last) in two
    /// halves, side by side or one above the other. The new one starts in the same folder and takes the keyboard.
    @discardableResult
    func split(_ axis: PaneAxis) -> TerminalSession? {
        guard AppEnvironment.hasTerminal, still == nil, let session = focused ?? shown(in: store?.currentProject),
              let index = openTabs.firstIndex(where: { $0.panes.contains(session.id) }) else { return nil }
        if let container = session.view.superview, container.window != nil, !PaneLayout<UUID>.canSplit(container.bounds.size, axis) {
            store?.showToast(L("There is no room for another pane here", "这里放不下更多分屏了"))
            return nil
        }
        let new = makeSession(projectID: session.projectID, directory: session.directory, start: nil)
        openTabs[index].panes = openTabs[index].panes.splitting(session.id, axis, with: new.id)
        isVisible = true
        focus(new)
        tabsChanged()
        return new
    }

    /// Whether the tab that has the keyboard has panes to move between.
    var canMoveBetweenPanes: Bool { focused.flatMap { tab(of: $0) }?.panes.isSplit == true }

    /// The keyboard goes to the pane on that side of the one that has it, if there is one.
    func moveFocus(_ direction: PaneDirection) {
        guard let session = focused ?? shown(in: store?.currentProject), let tab = tab(of: session) else { return }
        let layout = PaneLayout(tab.panes, in: CGRect(origin: .zero, size: paneArea))
        if let next = layout.neighbor(of: session.id, direction).flatMap(self.session) { focus(next) }
    }

    /// The keyboard goes to the tab's next pane, or the one before, around the ends.
    func stepPane(_ delta: Int) {
        guard let session = focused ?? shown(in: store?.currentProject), let tab = tab(of: session),
              let next = tab.panes.pane(after: session.id, by: delta).flatMap(self.session) else { return }
        focus(next)
    }

    /// A divider between two panes was dragged.
    func setPaneRatio(_ ratio: Double, at path: [Bool], in id: TerminalTab.ID) {
        guard let index = openTabs.firstIndex(where: { $0.id == id }) else { return }
        openTabs[index].panes = openTabs[index].panes.settingRatio(ratio, at: path[...])
    }

    /// Runs the command a key stands for while a terminal has the keyboard. These come before the menus', so ⌘D divides a
    /// terminal, and shows the diff anywhere else.
    func runShortcut(_ event: NSEvent) -> Bool {
        guard let store, let key = KeyLabel.key(of: event) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard !modifiers.isEmpty || key.unicodeScalars.first.map({ $0.value >= 0xF700 }) == true,
              let command = store.commands.first(where: { $0.inTerminal && $0.matches(key: key, modifiers: modifiers) }),
              command.isEnabled?() != false else { return false }
        command.action()
        return true
    }

    /// The menu of a right click in a terminal.
    func menu(for session: TerminalSession) -> NSMenu? {
        guard let store else { return nil }
        let commands = store.commands
        let menu = NSMenu()
        func add(_ title: String, _ id: String? = nil, key: String = "", modifiers: NSEvent.ModifierFlags = [], _ action: @escaping () -> Void) {
            let command = id.flatMap { id in commands.first { $0.id == id } }
            menu.addItem(ClosureMenuItem(title, key: command?.key ?? key, modifiers: command?.modifiers ?? modifiers, handler: action))
        }
        // The Edit menu's own actions: the terminal says whether it can do them.
        for (title, action, key) in [(L("Copy", "复制"), #selector(NSText.copy(_:)), "c"), (L("Paste", "粘贴"), #selector(NSText.paste(_:)), "v")] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = session.view
        }
        menu.addItem(.separator())
        add(L("Split Right", "向右分屏"), "term.splitRight") { [weak self] in self?.split(.row) }
        add(L("Split Down", "向下分屏"), "term.splitDown") { [weak self] in self?.split(.column) }
        menu.addItem(.separator())
        add(L("New Terminal Tab", "新建终端标签"), "term.new") { [weak self] in self?.newTab() }
        add(L("Clear", "清屏"), key: "k", modifiers: .command) { [weak self] in self?.clearFocused() }
        menu.addItem(.separator())
        let tab = tab(of: session), several = tab?.panes.isSplit == true
        if several { add(L("Close This Pane", "关闭这个分屏"), key: "w", modifiers: .command) { [weak self] in self?.close(session) } }
        add(L("Close Terminal Tab", "关闭终端标签"), key: several ? "" : "w", modifiers: .command) { [weak self] in
            if let tab { self?.close(tab) }
        }
        return menu
    }

    // MARK: Closing

    /// Closes a terminal, and its tab if it was the only one there, asking first when that would kill a running program.
    func close(_ session: TerminalSession) {
        close([session]) { [weak self] in self?.remove(session) }
    }

    /// Closes a tab with every pane in it, asking first when programs are running there.
    func close(_ tab: TerminalTab) {
        close(panes(of: tab)) { [weak self] in
            guard let self, let tab = self.tab(tab.id) else { return }
            self.panes(of: tab).forEach { $0.terminate() }
            self.drop(tab)
        }
    }

    private func close(_ closing: [TerminalSession], _ remove: @escaping () -> Void) {
        let busy = closing.filter(\.hasForegroundJob)
        guard !busy.isEmpty, let store else { return remove() }
        busy.forEach { $0.pollForeground() }
        let one = busy.count == 1
        store.ask(DialogRequest(style: .caution, symbol: "terminal",
                                title: closing.count == 1 ? L("Close this terminal?", "关闭这个终端？")
                                                          : L("Close this tab with its \(closing.count) panes?", "关闭这个标签和里面的 \(closing.count) 个分屏？"),
                                message: one ? L("This program is still running and will be terminated.", "这个程序仍在运行，关闭终端会终止它。")
                                             : L("These programs are still running and will be terminated.", "这些程序仍在运行，关闭终端会终止它们。"),
                                items: busy.map { .init(title: $0.processName, detail: $0.directory.path, symbol: "terminal") },
                                confirmTitle: L("Close Terminal", "关闭终端"),
                                onConfirm: remove))
    }

    /// ⌘W: closes the focused terminal, one pane of its tab or the whole of it. Returns false when no terminal has focus.
    func closeFocused() -> Bool {
        guard let focused else { return false }
        close(focused)
        return true
    }

    /// ⌘K: wipes the screen and scrollback, then asks the program to draw itself again.
    func clearFocused() {
        guard let session = focused ?? shown(in: store?.currentProject) else { return }
        session.view.feed(text: "\u{1B}[H\u{1B}[2J\u{1B}[3J")
        session.view.send(txt: "\u{0C}")
    }

    /// Types `text` into the project's active terminal without running it.
    func type(_ text: String, in project: Project) {
        restoreTabs(for: project)
        guard let session = active(for: project) ?? open(in: project) else { return }
        isVisible = true
        // A terminal that has not started yet has nothing to read the text; wait for its shell.
        let delay: TimeInterval = session.isStarted ? 0 : 0.6
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            session.view.send(txt: text)
            self?.focus(session)
        }
    }

    func insert(path: String, in project: Project) {
        insert(paths: [path], in: project)
    }

    func insert(paths: [String], in project: Project) {
        type(paths.map { Shell.quote($0) + " " }.joined(), in: project)
    }

    private func remove(_ session: TerminalSession) {
        session.terminate()
        sessionEnded(session)
    }

    /// The shell exited, or the terminal was closed: its pane goes, the one beside it gets the room and the keyboard; with
    /// the last pane, the tab goes.
    func sessionEnded(_ session: TerminalSession) {
        guard let index = openTabs.firstIndex(where: { $0.panes.contains(session.id) }) else { return }
        guard let rest = openTabs[index].panes.removing(session.id) else { return drop(openTabs[index]) }
        let wasFocused = focusedID == session.id
        openTabs[index].panes = rest.tree
        if openTabs[index].active == session.id { openTabs[index].active = rest.next }
        let next = self.session(openTabs[index].active)
        sessions.removeAll { $0.id == session.id }
        tabsChanged()
        if wasFocused, let next { focus(next) }
    }

    /// Drops a tab whose terminals have ended and passes focus on. Maximized, to the tab below it in the list (above, for
    /// the last); otherwise to the project's next tab. With none the panel stays, empty for this project, while other
    /// projects have tabs (#75), and goes with the last one.
    private func drop(_ tab: TerminalTab) {
        let before = tabs
        let current = store?.currentProject
        let wasShown = shownTab(in: current)?.id == tab.id
        let wasFocused = focusedID.map(tab.panes.contains) ?? false
        openTabs.removeAll { $0.id == tab.id }
        sessions.removeAll { tab.panes.contains($0.id) }
        if let project = tab.projectID, lastActive[project] == tab.id { lastActive[project] = nil }
        if selectedID == tab.id { selectedID = nil }
        tabsChanged()
        guard let store else { return }
        if isMaximized {
            guard !openTabs.isEmpty else {
                isMaximized = false
                isVisible = false
                store.ensureSomethingShows()
                if wasFocused { store.focusAfterHiding() }
                return
            }
            guard wasShown else { return }
            let after = tabs
            let place = before.firstIndex { $0.id == tab.id } ?? 0
            let next = after[min(place, after.count - 1)]
            selectedID = next.id
            if wasFocused, let session = session(next.active) { focus(session) }
            return
        }
        guard wasShown else { return }
        if let current, let next = activeTab(for: current) {
            selectedID = next.id
            if wasFocused, let session = session(next.active) { focus(session) }
        } else if !openTabs.isEmpty {
            // Only the tab closed goes: other projects keep theirs, and the panel offers a new one here.
            if wasFocused { store.focusAfterHiding() }
        } else {
            isVisible = false
            // The terminals may have been all that showed (#43): then the viewer comes back.
            store.ensureSomethingShows()
            if wasFocused { store.focusAfterHiding() }
        }
    }

    func removeAll(for project: Project) {
        pendingTabs.removeAll { $0.project == project.key }
        sessions(for: project).forEach { $0.terminate() }
        openTabs.removeAll { $0.projectID == project.id }
        sessions.removeAll { $0.projectID == project.id }
        if let id = selectedID, tab(id) == nil { selectedID = nil }
        lastActive[project.id] = nil
        tabsChanged()
        if isMaximized, openTabs.isEmpty {
            isMaximized = false
            isVisible = false
        }
    }

    /// Terminals with a program running in them, for the quit confirmation.
    var busySessions: [TerminalSession] { sessions.filter(\.hasForegroundJob) }

    func terminateAll() {
        // What is open now is what opens next time (#88); the shells ending after this don't change it.
        saveTabs()
        quitting = true
        sessions.forEach { $0.terminate() }
    }

    func applyFont(size: Double, family: String?) {
        let font = TerminalSession.font(size: size, family: family)
        for session in sessions { session.view.font = font }
    }

    func applyCursor(_ cursor: TerminalCursor) {
        for session in sessions { session.applyCursor(cursor) }
    }
}

/// An input method's composition in the terminal: its letters on the terminal's background, underlined. Clicks go through
/// to the terminal.
final class TerminalCompositionView: NSView {
    private(set) var text = ""
    private var font: NSFont?
    private var background = NSColor.textBackgroundColor
    private var color = NSColor.textColor
    private var line: CTLine?

    /// How wide the letters are, in whole points.
    var textWidth: CGFloat { line.map { ceil(CTLineGetTypographicBounds($0, nil, nil, nil)) } ?? 0 }

    func show(_ text: String, font: NSFont, color: NSColor, background: NSColor) {
        guard text != self.text || font != self.font || color != self.color || background != self.background else { return }
        (self.text, self.font, self.color, self.background) = (text, font, color, background)
        line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let line, let font, let context = NSGraphicsContext.current?.cgContext else { return }
        background.setFill()
        bounds.fill()
        // On the line SwiftTerm draws the text around it on.
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: 0, y: ceil(CTFontGetDescent(font) + CTFontGetLeading(font)))
        CTLineDraw(line, context)
        color.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }
}

/// The line under a web address in the terminal while ⌘ is held over it (#106), and the pointing hand there. Clicks
/// go through to the terminal.
final class TerminalLinkOverlay: NSView {
    var color: NSColor = .textColor
    var rects: [NSRect] = [] {
        didSet {
            guard rects != oldValue else { return }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        for rect in rects { NSRect(x: rect.minX, y: rect.minY + 1, width: rect.width, height: 1).fill() }
    }

    override func resetCursorRects() {
        for rect in rects { addCursorRect(rect, cursor: .pointingHand) }
    }
}
