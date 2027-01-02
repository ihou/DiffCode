import AppKit
import CoreText
import QuartzCore

struct TextPosition: Comparable {
    var row: Int
    var column: Int // UTF-16 offset within the row's text

    static func < (a: TextPosition, b: TextPosition) -> Bool {
        a.row != b.row ? a.row < b.row : a.column < b.column
    }
}

struct TextSelection: Equatable {
    var pane: Side
    var anchor: TextPosition
    var head: TextPosition

    var lower: TextPosition { min(anchor, head) }
    var upper: TextPosition { max(anchor, head) }
    var isEmpty: Bool { anchor == head }
}

struct SearchMatch: Equatable {
    var side: Side
    var line: Int
    var range: Range<Int>
}

/// What of a local change goes into the next commit, for the ticks on its changes.
struct CommitTicks: Equatable {
    /// The file is ticked in the Changes list.
    var included: Bool
    /// Lines of HEAD's side, and of the working tree's, that stay out of the commit.
    var removed: Set<Int> = []
    var added: Set<Int> = []

    func isExcluded(_ side: Side, _ line: Int) -> Bool {
        !included || (side == .left ? removed : added).contains(line)
    }
}

@MainActor
protocol CodeCanvasDelegate: AnyObject {
    func canvasDidRequestExit(_ canvas: CodeCanvasView)
    func canvasContextMenu(_ canvas: CodeCanvasView) -> NSMenu?
    func canvasDidMagnify(_ canvas: CodeCanvasView, by delta: CGFloat)
    /// The button on change `index` was clicked: put it back the way the left side has it.
    func canvas(_ canvas: CodeCanvasView, revertHunk index: Int)
    /// A conflict's button was clicked: keep HEAD's lines, the incoming ones, or both.
    func canvas(_ canvas: CodeCanvasView, resolveConflict index: Int, choice: ConflictChoice)
    /// A button of a file in three panes (#178) was clicked: `side`'s lines of conflict `index` go into the result, or stay
    /// out of it.
    func canvas(_ canvas: CodeCanvasView, answerConflict index: Int, side: ConflictSide, take: Bool)
    /// The commit tick of change `index` was clicked.
    func canvas(_ canvas: CodeCanvasView, toggleCommitHunk index: Int)
    /// The text was changed here: typed, pasted, undone… (not while an input method is still composing).
    func canvasDidEdit(_ canvas: CodeCanvasView)
    /// What an input method was composing was given up: the text is as it was before.
    func canvasDidDropComposition(_ canvas: CodeCanvasView)
    /// The pointer moved onto (or off, with nil) the Annotate label of a line; `anchor` is where the line's label
    /// ends, in the canvas's coordinates.
    func canvas(_ canvas: CodeCanvasView, hoverAnnotation entry: LineAnnotations.Entry?, anchor: CGPoint)
    /// The Annotate label of a line was clicked.
    func canvas(_ canvas: CodeCanvasView, openAnnotation entry: LineAnnotations.Entry)
    /// The line between the two sides was dragged to `fraction` (of the room both have), or double-clicked back
    /// to the middle (nil).
    func canvas(_ canvas: CodeCanvasView, didMoveDividerTo fraction: CGFloat?)
    /// ▶ beside the first line of a script was clicked (#121).
    func canvasDidRequestRun(_ canvas: CodeCanvasView)
}

/// What a canvas shows of a file in conflict in three panes (#178): HEAD's version and the result beside each other, or
/// right of them the incoming version alone. The left text of that one is the same result, which is not drawn twice.
struct MergePart {
    let text: ThreeWayText
    /// The version this canvas shows.
    let side: ConflictSide

    /// The pane the result is in; the other one has the version.
    var resultPane: Side { side == .ours ? .right : .left }
}

// MARK: - Layers

/// A layer that never animates implicitly: everything on the canvas is positioned by hand.
private class StillLayer: CALayer {
    override func action(forKey event: String) -> CAAction? { nil }
}

private final class StillShapeLayer: CAShapeLayer {
    override func action(forKey event: String) -> CAAction? { nil }
}

/// A strip of rasterised glyphs. It is drawn exactly once; after that the compositor only moves it.
private final class TileLayer: CALayer {
    enum Kind { case gutter, text }

    weak var canvas: CodeCanvasView?
    var kind = Kind.text
    var pane = Side.right
    var index = 0
    var column = 0

    override init() { super.init() }

    override init(layer: Any) {
        super.init(layer: layer)
        guard let other = layer as? TileLayer else { return }
        canvas = other.canvas
        kind = other.kind
        pane = other.pane
        index = other.index
        column = other.column
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func action(forKey event: String) -> CAAction? { nil }
    override func draw(in ctx: CGContext) {
        // Tiles draw synchronously (no drawsAsynchronously) when the main thread commits the layer tree.
        nonisolated(unsafe) let tile = self, context = ctx
        MainActor.assumeIsolated { tile.canvas?.drawTile(tile, in: context) }
    }
}

/// The character under a block caret (#128), drawn again in the background's colour on the caret, as the tiles draw
/// it in the line.
private final class CaretGlyphLayer: CALayer {
    var line: CTLine?
    /// Where the character's baseline starts, in the layer.
    var origin = CGPoint.zero

    override init() { super.init() }
    override init(layer: Any) {
        super.init(layer: layer)
        guard let other = layer as? CaretGlyphLayer else { return }
        line = other.line
        origin = other.origin
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func action(forKey event: String) -> CAAction? { nil }
    override func draw(in ctx: CGContext) {
        guard let line else { return }
        if !contentsAreFlipped() {
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
    }
}

private struct TileKey: Hashable {
    var index: Int
    var column: Int
}

/// A reusable set of solid rectangles (change bands, word highlights, selection…).
/// Plain colour layers cost the compositor nothing to keep around and nothing to scroll.
private final class RectGroup {
    private let host: CALayer
    private let z: CGFloat
    private var layers: [CALayer] = []

    init(host: CALayer, z: CGFloat) {
        self.host = host
        self.z = z
    }

    func set(_ rects: [CGRect], color: CGColor, radius: CGFloat = 0) {
        for (i, rect) in rects.enumerated() {
            let layer: CALayer
            if i < layers.count {
                layer = layers[i]
            } else {
                layer = StillLayer()
                layer.zPosition = z
                host.addSublayer(layer)
                layers.append(layer)
            }
            layer.frame = rect
            layer.backgroundColor = color
            layer.cornerRadius = radius > 0 ? min(radius, rect.width / 2) : 0
        }
        if layers.count > rects.count {
            for layer in layers[rects.count...] { layer.removeFromSuperlayer() }
            layers.removeSubrange(rects.count...)
        }
    }

    func clear() {
        guard !layers.isEmpty else { return }
        layers.forEach { $0.removeFromSuperlayer() }
        layers.removeAll()
    }
}

/// The layers of one pane. `band` spans the pane including its gutter and scrolls vertically;
/// `text` covers only the text area and scrolls both ways.
private final class Pane {
    let side: Side
    let band = StillLayer()
    let text = StillLayer()
    let focus = StillLayer()
    let lines: [RectGroup]
    /// Pales the bands of lines that stay out of the commit.
    let excluded: RectGroup
    let marks: [RectGroup]
    let bars: [RectGroup]
    let words: [RectGroup]
    let hits: RectGroup
    let currentHit: RectGroup
    let selection: RectGroup
    /// The bars standing in for folded unchanged code, and the one under the pointer.
    let foldBars: RectGroup
    let hoveredFoldBar: RectGroup
    /// The bars of folded blocks of code that hide changes, in the colours of those changes (#114).
    let changeBars: [RectGroup]
    /// The arrows beside the line numbers that fold blocks of code (#114): open blocks', folded blocks', and the one
    /// under the pointer.
    let openArrows = CAShapeLayer()
    let shutArrows = CAShapeLayer()
    let hotArrow = CAShapeLayer()
    /// Behind the numbers of marked lines (#221).
    let lineMarks: RectGroup
    /// ▶ beside a script's first line (#121), over the square that lights up under the pointer.
    let runLight = StillShapeLayer()
    let runMark = StillShapeLayer()

    var gutterTiles: [Int: TileLayer] = [:]
    var textTiles: [TileKey: TileLayer] = [:]
    /// Width of the widest line in each row of tiles, so a tile is only as wide as its text.
    var contentWidths: [Int: CGFloat] = [:]
    /// Rows the rectangle groups currently describe.
    var decorRows: Range<Int> = 0..<0

    init(side: Side) {
        self.side = side
        let band = self.band, text = self.text
        let looks = ThreeWayText.Look.allCases
        lines = looks.map { _ in RectGroup(host: band, z: 0) }
        excluded = RectGroup(host: band, z: 0.5)
        foldBars = RectGroup(host: band, z: 0.25)
        hoveredFoldBar = RectGroup(host: band, z: 0.3)
        changeBars = (0..<3).map { _ in RectGroup(host: band, z: 0.25) }
        marks = looks.map { _ in RectGroup(host: band, z: 1) }
        lineMarks = RectGroup(host: band, z: 1.5)
        bars = (0..<2).map { _ in RectGroup(host: band, z: 6) }
        words = looks.map { _ in RectGroup(host: text, z: 0) }
        hits = RectGroup(host: text, z: 1)
        currentHit = RectGroup(host: text, z: 2)
        selection = RectGroup(host: text, z: 3)
        for layer in [band, text] {
            layer.anchorPoint = .zero
            layer.masksToBounds = true
        }
        focus.zPosition = 2
        focus.isHidden = true
        band.addSublayer(focus)
        for arrows in [openArrows, shutArrows, hotArrow] {
            arrows.zPosition = 5.5
            arrows.fillColor = nil
            arrows.lineWidth = 1.5
            arrows.lineCap = .round
            arrows.lineJoin = .round
            arrows.actions = ["path": NSNull(), "strokeColor": NSNull(), "contentsScale": NSNull()]
            band.addSublayer(arrows)
        }
        for layer in [runLight, runMark] {
            layer.zPosition = 5.5
            band.addSublayer(layer)
        }
    }

    func dropTextTiles() {
        textTiles.values.forEach { $0.removeFromSuperlayer() }
        textTiles.removeAll()
    }

    func dropGutterTiles() {
        gutterTiles.values.forEach { $0.removeFromSuperlayer() }
        gutterTiles.removeAll()
    }

    func dropTiles() {
        dropTextTiles()
        dropGutterTiles()
        contentWidths.removeAll()
        decorRows = 0..<0
    }

    func clearDecor() {
        (lines + marks + bars + words + changeBars + [excluded, hits, currentHit, selection, foldBars, hoveredFoldBar, lineMarks]).forEach { $0.clear() }
        [openArrows, shutArrows, hotArrow, runLight, runMark].forEach { $0.path = nil }
        focus.isHidden = true
        decorRows = 0..<0
    }
}

// MARK: - Canvas

/// Shows a diff (side-by-side or unified) or a plain file.
///
/// Nothing here redraws while scrolling. Text is rasterised once into small tiles (eight rows
/// each, only as wide as their longest line) and the GPU compositor moves them; change bands,
/// word highlights, search hits and the selection are plain colour layers underneath the
/// glyphs, and the connectors are shape layers. A scroll step therefore costs a few layer
/// moves plus rasterising whatever rows just came into view, and memory stays proportional to
/// the viewport rather than to how often it is repainted.
///
/// Scrolling physics come from a transparent NSScrollView on top (see `CodeScrollContainer`);
/// this view only reads the offset. In side-by-side mode the panes are not padded to equal
/// height — each pane's offset is derived from one virtual scroll position, which is what
/// makes the IntelliJ-style curved connectors possible.
final class CodeCanvasView: NSView {
    enum Mode { case sideBySide, unified, single }

    private struct Dirty: OptionSet {
        let rawValue: Int
        static let scroll = Dirty(rawValue: 1)
        static let selection = Dirty(rawValue: 2)
        /// Bands, word highlights, search hits, focus markers.
        static let decor = Dirty(rawValue: 4)
        static let geometry = Dirty(rawValue: 8)
        /// Rasterised text is stale (document, font, theme or display scale changed).
        static let tiles = Dirty(rawValue: 16)
        static let everything: Dirty = [.scroll, .selection, .decor, .geometry, .tiles]
    }

    private(set) var document: DiffDocument?
    private var requestedMode: Mode = .sideBySide
    weak var delegate: CodeCanvasDelegate? {
        didSet { partner?.delegate = delegate }
    }
    weak var container: CodeScrollContainer?
    /// What this canvas shows of a file in three panes (#178); nil for anything else.
    private(set) var merge: MergePart?
    /// In three panes, the canvas with the incoming version, right of this one: it looks as this one does.
    weak var partner: CodeCanvasView? {
        didSet {
            guard let partner else { return }
            partner.container = container
            partner.delegate = delegate
            partner.codeFont = codeFont
            partner.prominentScrollbar = prominentScrollbar
            partner.isCovered = isCovered
        }
    }
    /// In three panes, how wide HEAD's version is: the container shares the room out.
    var mergePaneWidth: CGFloat = 0 {
        didSet { if mergePaneWidth != oldValue { invalidate([.geometry, .scroll]) } }
    }
    /// A popup (the Git Graph, a dialog, Settings…) lies over the canvas: the pointer is the popup's, not a text cursor
    /// (#36). AppKit keeps a view's cursor rectangles active under views drawn over it, so they go while it is covered.
    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            partner?.isCovered = isCovered
            container?.invalidateCanvasCursorRects()
            handleMouseMoved(nil)
        }
    }

    var codeFont = CodeFont(size: 12) {
        didSet {
            guard codeFont != oldValue else { return }
            partner?.codeFont = codeFont
            invalidateTextCaches()
            wrapStore.reset()
            wrapStale = true
            container?.updateDocumentSize()
            invalidate(.everything)
        }
    }

    private(set) var theme: CanvasTheme = .placeholder

    /// Long lines break into as many rows as they need to fit the pane, and nothing scrolls sideways. Not in three panes
    /// (#178), which have no folds and no minimap either, whatever is set.
    var wrapsLines: Bool {
        get { wantsWrapping && merge == nil }
        set { wantsWrapping = newValue }
    }
    private var wantsWrapping = false {
        didSet {
            guard wantsWrapping != oldValue, merge == nil else { return }
            wrapStore.reset()
            wrapStale = true
            panes.forEach { $0.dropTiles() }
            container?.updateDocumentSize()
            invalidate(.everything)
        }
    }
    /// The file in miniature beside the ruler (#126).
    var showsMinimap: Bool {
        get { wantsMinimap && merge == nil }
        set { wantsMinimap = newValue }
    }
    private var wantsMinimap = false {
        didSet {
            guard wantsMinimap != oldValue, merge == nil else { return }
            wrapStale = true
            invalidate(.everything)
            container?.updateDocumentSize()
            container?.dividerMoved()
        }
    }
    private let wrapStore = WrapLayout()
    /// Something the wrapping depends on may have changed (size, mode, document, hunks…): check before use.
    private var wrapStale = true

    /// Unchanged code more than `foldContext` lines from a change is folded away behind a bar that unfolds it.
    var foldsUnchanged: Bool {
        get { wantsFolds && merge == nil }
        set { wantsFolds = newValue }
    }
    private var wantsFolds = false {
        didSet {
            guard wantsFolds != oldValue, merge == nil else { return }
            foldExpansions = []
            foldsChanged()
        }
    }
    /// The block on the ruler that shows what is in view, drawn over its whole width and over the change marks, strong
    /// enough to find at a glance, as VS Code draws its scroll bar (Settings → Scroll bars → Prominent).
    var prominentScrollbar = Settings.shared.prominentScrollbars {
        didSet {
            guard prominentScrollbar != oldValue else { return }
            partner?.prominentScrollbar = prominentScrollbar
            invalidate(.scroll)
        }
    }
    /// How many unchanged lines stay in view on each side of a change when unchanged code is folded.
    var foldContext = 3 {
        didSet { if foldContext != oldValue, foldsUnchanged { foldsChanged() } }
    }
    /// Lines of the right side unfolded by hand; they stay unfolded while the file is shown.
    private(set) var foldExpansions: [Range<Int>] = []
    /// The fold whose bar is under the pointer.
    private var hoveredFold: Int? {
        didSet { if hoveredFold != oldValue { invalidate(.decor) } }
    }
    private var foldLabels: [Int: CTLine] = [:]
    /// Blocks of code folded by hand (#114); they stay folded while the file is shown.
    private(set) var foldedBlocks: Set<CodeBlock.Key> = []
    /// Each side's blocks of code, found when first wanted.
    private var blockCache: [[CodeBlock]?] = [nil, nil]
    /// The pane whose gutter the pointer is over, where every block shows its arrow.
    private var gutterHover: Side? {
        didSet { if gutterHover != oldValue { invalidate(.decor) } }
    }
    /// The arrow under the pointer: its pane and row.
    private var hoveredArrow: ArrowSpot? {
        didSet { if hoveredArrow != oldValue { invalidate(.decor) } }
    }
    /// The file of the working tree on the right side, when it may be run from here (#121).
    var runnablePath: String? {
        didSet { if runnablePath != oldValue { updateRunMark() } }
    }
    /// ▶ shows beside the first line: the file is a script, by its name or by its `#!` line as it reads now.
    private(set) var showsRun = false
    private var hoveredRun = false {
        didSet { if hoveredRun != oldValue { invalidate(.decor) } }
    }
    private var pressedRun = false
    private struct ArrowSpot: Equatable {
        var pane: Side
        var row: Int
    }

    private func foldsChanged() {
        hoveredFold = nil
        wrapStore.needsLayout = true
        wrapStale = true
        panes.forEach { $0.dropTiles() }
        container?.updateDocumentSize()
        invalidate(.everything)
    }

    /// The folds now in effect, in the order they come.
    var folds: [Fold] { wrap?.folds ?? [] }

    /// Unfolds a fold, for as long as the file is shown: all of it but blocks folded inside what it holds.
    func unfold(_ index: Int) {
        guard let folds = wrap?.folds, folds.indices.contains(index) else { return }
        open(folds[index].parts.isEmpty ? nil : folds[index].outerParts, of: folds[index])
        foldsChanged()
    }

    /// Unfolds whatever fold holds a line of a side, so that it can be shown; true if there was one.
    @discardableResult
    func unfold(line: Int, side: Side) -> Bool {
        guard let wrap, !wrap.folds.isEmpty, let doc = document else { return false }
        let pane: Side, row: Int
        switch mode {
        case .sideBySide: (pane, row) = (side, line)
        case .unified: (pane, row) = (.right, doc.unifiedRow(ofLine: line, side: side))
        case .single: (pane, row) = (.right, line)
        }
        guard wrap.fold(pane, row: row) != nil else { return false }
        reveal(row: row, pane: pane)
        return true
    }

    /// Unfolds what hides the start of a change, to go to it (F7): a block of code folded around it.
    func unfold(hunk index: Int) {
        guard let wrap, !wrap.folds.isEmpty, let doc = document, doc.hunks.indices.contains(index) else { return }
        let hunk = doc.hunks[index]
        switch mode {
        case .sideBySide:
            if hunk.leftCount > 0, wrap.isFolded(.left, row: hunk.leftStart) { reveal(row: hunk.leftStart, pane: .left) }
            if hunk.rightCount > 0, self.wrap?.isFolded(.right, row: hunk.rightStart) == true { reveal(row: hunk.rightStart, pane: .right) }
        case .unified:
            if wrap.isFolded(.right, row: hunkRow(index)) { reveal(row: hunkRow(index), pane: .right) }
        case .single:
            break
        }
    }

    /// Opens what folds a row away: the parts of its fold that hold it, so blocks folded around it open and the
    /// rest stays folded.
    private func reveal(row: Int, pane: Side) {
        guard let doc = document else { return }
        let p = mode == .sideBySide ? pane.rawValue : 1
        var folds = wrap?.folds ?? []
        // Joined folds can leave the row in a gap between their parts on one side: then the whole fold opens.
        while let fold = folds.first(where: { $0.rows[p].contains(row) }) {
            let holding = fold.parts.filter { $0.rows[p].contains(row) }
            open(fold.parts.isEmpty ? nil : holding.isEmpty ? fold.parts : holding, of: fold)
            folds = wantedFolds(doc)
        }
        foldsChanged()
    }

    /// Opens parts of a fold: blocks unfold, unchanged code joins what was unfolded by hand. Nil: the fold, which is
    /// unchanged code alone.
    private func open(_ parts: [Fold.Part]?, of fold: Fold) {
        guard let parts else {
            foldExpansions.append(fold.lines)
            return
        }
        for part in parts {
            if let block = part.block { foldedBlocks.remove(block) } else { foldExpansions.append(part.lines) }
        }
    }

    /// The folds wanted now: unchanged code (#22) and blocks folded by hand (#114), joined where they overlap.
    private func wantedFolds(_ doc: DiffDocument) -> [Fold] {
        let unchanged = foldsUnchanged ? Fold.folds(doc, mode: mode, context: foldContext, expanded: foldExpansions) : []
        guard !foldedBlocks.isEmpty else { return unchanged }
        let blocks = Fold.blockParts(doc, mode: mode, folded: foldedBlocks) { [unowned self] in codeBlocks($0) }
        return Fold.merged(unchanged, blocks, doc: doc, mode: mode)
    }

    var scrollOrigin: CGPoint = .zero {
        didSet {
            guard scrollOrigin != oldValue else { return }
            invalidate(.scroll)
            // A line's details describe the line that was under the pointer, which has just moved away.
            if hoveredAnnotationLine != nil { setHoveredAnnotation(nil) }
        }
    }

    var selection: TextSelection? {
        didSet {
            guard selection != oldValue else { return }
            invalidate(.selection)
            // A fold never hides where the selection ends (the caret, a line jumped to, a search hit).
            if foldsUnchanged || !foldedBlocks.isEmpty, let sel = selection, wrap?.fold(sel.pane, row: sel.head.row) != nil {
                reveal(row: sel.head.row, pane: sel.pane)
            }
        }
    }

    var focusedHunk: Int? {
        didSet { if focusedHunk != oldValue { invalidate(.decor) } }
    }

    /// A line to tint, e.g. the target of "go to line" or a search hit.
    var focusLine: (side: Side, line: Int)? {
        didSet { invalidate(.decor) }
    }

    /// The file's marked lines (#221) where they are on the right side, nil for one that is not in this version. They go along
    /// with what is typed.
    var lineMarks: [LineMark?] = [] {
        didSet {
            guard lineMarks != oldValue else { return }
            let lines = Set(lineMarks.compactMap { $0?.line })
            // Their numbers are drawn stronger.
            if lines != markedLines { panes[1].dropGutterTiles() }
            markedLines = lines
            invalidate([.decor, .scroll])
        }
    }
    private var markedLines: Set<Int> = []
    /// The line of the right side a context menu was opened on, that of an unchanged line on the left too (0-based).
    private(set) var contextMarkLine: Int?

    /// Gives every change a small button that puts it back the way the left side has it.
    var showsRevertButtons = false {
        didSet {
            guard showsRevertButtons != oldValue else { return }
            wrapStale = true
            invalidate(.decor)
        }
    }
    /// The change that was under the pointer when the context menu was last asked for.
    private(set) var contextHunk: Int?
    /// Where the pointer was when the context menu opened, for opening the file there in another editor.
    private(set) var contextEditorLocation: (line: Int, column: Int)?
    /// The context menu was asked for over the Annotate column (#119), and the line of the right side it was at (nil
    /// below the last line): the column has a menu of its own.
    private(set) var contextInAnnotations = false
    private(set) var contextAnnotationLine: Int?

    /// Gives every change a tick for the next commit, and pales the lines that stay out of it.
    var commitTicks: CommitTicks? {
        didSet {
            guard commitTicks != oldValue else { return }
            if (commitTicks == nil) != (oldValue == nil) { wrapStale = true }
            tickStateCache = nil
            invalidate(.decor)
        }
    }
    private var tickLayers: [StillLayer] = []
    private var tickHits: [(rect: CGRect, hunk: Int)] = []
    private var tickGlyphs: [String: CGImage] = [:]
    private var tickStateCache: [Inclusion]?
    private var hoveredTick: Int? {
        didSet { if hoveredTick != oldValue { invalidate(.scroll) } }
    }
    private var pressedTick: Int?

    /// Conflicts git left in the right side's text (a file being merged), each given buttons that resolve it.
    var conflicts: [ConflictBlock] = [] {
        didSet {
            guard conflicts != oldValue else { return }
            if conflicts.isEmpty != oldValue.isEmpty { wrapStale = true }
            invalidate(.decor)
        }
    }
    private var conflictLayers: [StillLayer] = []
    private var conflictHits: [(rect: CGRect, block: Int, choice: ConflictChoice)] = []
    private var conflictGlyphs: [String: CGImage] = [:]
    private var hoveredConflict: (block: Int, choice: ConflictChoice)? {
        didSet { if hoveredConflict?.block != oldValue?.block || hoveredConflict?.choice != oldValue?.choice { invalidate(.scroll) } }
    }
    private var pressedConflict: (block: Int, choice: ConflictChoice)?

    /// The buttons of three panes (#178): on a conflict's ribbon, one takes the side's lines and one leaves them out.
    private struct MergeButton: Equatable {
        var conflict: Int
        var takes: Bool
    }
    private var mergeLayers: [StillLayer] = []
    private var mergeHits: [(rect: CGRect, button: MergeButton)] = [] {
        didSet { if mergeHits.count != oldValue.count || zip(mergeHits, oldValue).contains(where: { $0 != $1 }) { container?.buttonsMoved() } }
    }
    private var hoveredMerge: MergeButton? {
        didSet { if hoveredMerge != oldValue { invalidate(.scroll) } }
    }
    private var pressedMerge: MergeButton?

    /// Who last changed each line of the right side, in a column before its line numbers (Annotate).
    var annotations: LineAnnotations? {
        didSet {
            guard annotations != oldValue else { return }
            annotationLabels.removeAll()
            if hoveredAnnotationLine != nil { setHoveredAnnotation(nil) }
            // Only the right pane's gutter shows them; the text moves over when the column's width changes.
            panes[1].dropGutterTiles()
            if annotations?.columns != oldValue?.columns {
                wrapStale = true
                container?.updateDocumentSize()
                invalidate([.geometry, .scroll, .decor, .selection])
            } else {
                invalidate(.scroll)
            }
        }
    }
    private var annotationLabels: [Int32: CTLine] = [:]
    private var hoveredAnnotationLine: Int?
    /// Counts edits of the right side, so that work started before one can tell it is out of date.
    private(set) var editCount = 0

    private(set) var matches: [SearchMatch] = []
    private(set) var currentMatch = -1
    private var matchesByLine: [[Int: [Range<Int>]]] = [[:], [:]]

    /// Cost of the most recent layer update, including any tiles it had to rasterise.
    private(set) var lastUpdateMilliseconds: Double = 0
    /// Tiles rasterised since launch; lets the benchmark tell moves from repaints.
    private(set) var tilesRasterised = 0

    // Layout constants.
    let rulerWidth: CGFloat = 12
    let connectorWidth: CGFloat = 44
    let textInset: CGFloat = 10
    var bottomPadding: CGFloat { codeFont.lineHeight * 3 }
    /// What is kept at the right edge, beside the code: the ruler, and the minimap when it shows.
    private var edgeWidth: CGFloat { hasRuler ? rulerWidth + minimapWidth : 0 }
    /// In three panes the ruler is at the right of the last of them.
    private var hasRuler: Bool { merge?.side != .ours }
    private var minimapWidth: CGFloat {
        guard showsMinimap, bounds.width >= Minimap.leastCanvas, let document, case .text = document.content else { return 0 }
        return Minimap.width
    }

    private static let tileRows = 8
    /// Rows beyond the viewport that overlays are prepared for, so they are rebuilt only now and then.
    private static let overscan = 24
    private static let kinds: [Hunk.Kind] = [.modified, .added, .deleted]

    private var lineCacheNew: [Int: CTLine] = [:]
    private var lineCacheOld: [Int: CTLine] = [:]
    private var lineCacheCost = 0
    private var numberCache: [Int: CTLine] = [:]
    private var signLines: [CTLine] = []
    /// Virtual row at which each hunk starts, in the current mode.
    private var hunkRows: [Int] = []
    private var draggingRuler = false
    /// While the minimap's block is dragged: where the pointer took it, and how far the code was scrolled then.
    private var draggingMinimap: (y: CGFloat, scroll: CGFloat)?
    /// The pointer over the minimap, whose block then shows stronger.
    private var minimapHot = false {
        didSet { if minimapHot != oldValue { invalidate(.scroll) } }
    }
    /// While the sideways thumb is dragged: how far into it the pointer took it.
    private var draggingSideways: CGFloat?
    /// The pointer near the sideways thumb, which then shows stronger.
    private var sidewaysHot = false {
        didSet { if sidewaysHot != oldValue { invalidate(.scroll) } }
    }
    private var dragSelecting = false
    /// While the line between the sides is dragged: how far right of where the left side ends the pointer took it.
    private var draggingDivider: CGFloat?

    /// How much of the room the two sides share the left one takes, side by side (the user drags the strip with
    /// the connectors between them). Each side keeps room for its line numbers and a few characters.
    var splitFraction: CGFloat = 0.5 {
        didSet {
            guard splitFraction != oldValue else { return }
            wrapStale = true
            invalidate([.geometry, .scroll])
            container?.updateDocumentSize()
            container?.dividerMoved()
        }
    }

    private let root = StillLayer()
    private let panes = [Pane(side: .left), Pane(side: .right)]
    private let connector = StillLayer()
    private var ribbons: [StillShapeLayer] = []
    private let ribbonOutline = StillShapeLayer()
    private let ruler = StillLayer()
    private let rulerThumb = StillLayer()
    private let minimap = StillLayer()
    private let minimapBlock = StillLayer()
    /// What the minimap's picture was made of.
    private var minimapContent: Minimap.Content?
    /// The sideways scroll bar's thumb, drawn by the canvas so it shows whenever lines run past the side (#56): the
    /// system's overlay scroller came only while scrolling.
    private let sidewaysThumb = StillLayer()
    private var rulerMarks: [StillShapeLayer] = []
    /// Where the marked lines are (#221), beside the changes.
    private let rulerLineMarks = StillShapeLayer()
    private var revertLayers: [StillLayer] = []
    /// Where the visible revert buttons are, for clicks and hovering.
    private var revertHits: [(rect: CGRect, hunk: Int)] = []
    private var revertGlyphs: [String: CGImage] = [:]
    private var hoveredRevert: Int? {
        didSet { if hoveredRevert != oldValue { invalidate(.scroll) } }
    }
    private var pressedRevert: Int?
    private var tileWidth: CGFloat = 512
    private var dirty: Dirty = .everything

    /// Set while the right side can be edited: the canvas then has a caret there and takes typing. Of two texts
    /// compared with each other (#135), the session of the side with the caret.
    var editor: EditorSession? {
        didSet {
            goalX = nil
            invalidate(.selection)
        }
    }
    /// The other side's session, when both can be typed into; and where the caret or the selection was there.
    private var otherEditor: EditorSession?
    private var otherSelection: EditorSession.Selection = (TextPosition(row: 0, column: 0), TextPosition(row: 0, column: 0))
    /// The side typing goes into: the right one, but for two texts.
    var editSide: Side { editor?.side ?? .right }
    /// Said in a side of two texts while there is nothing in it.
    var placeholder: String? {
        didSet { if placeholder != oldValue { invalidate(.selection) } }
    }
    /// Where vertical caret moves try to stay, so passing a short line does not pull the caret left for good.
    var goalX: CGFloat?
    /// The last whole line copied with no selection, so pasting it can go in as a line, as in the IDE.
    var lineClipboard: String?
    /// Where cut, copy and paste go: the clipboard (tests swap in a pasteboard of their own).
    var pasteboard = NSPasteboard.general
    private let caretLayer = StillLayer()
    /// One in each pane: the caret and what is composed are in the side being edited.
    private var compositionUnderlines: [RectGroup] = []
    private let placeholders = [CaretGlyphLayer(), CaretGlyphLayer()]
    private var placeholderKey: String?
    private var caretFrame: CGRect = .null
    private let caretGlyph = CaretGlyphLayer()
    /// What the block caret's character layer shows: the character, where in the layer, and in what face and colour.
    private var caretGlyphKey: String?
    private var caretGlyphText: String?
    /// The editing caret's shape (#128).
    var caretStyle = CodeCursor.bar {
        didSet {
            guard caretStyle != oldValue else { return }
            caretFrame = .null
            updateCaret()
        }
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        root.anchorPoint = .zero
        root.isOpaque = true
        root.masksToBounds = true
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        for pane in panes { root.addSublayer(pane.band) }
        for pane in panes { root.addSublayer(pane.text) }

        connector.anchorPoint = .zero
        connector.masksToBounds = true
        for _ in ThreeWayText.Look.allCases {
            let ribbon = StillShapeLayer()
            ribbon.strokeColor = nil
            connector.addSublayer(ribbon)
            ribbons.append(ribbon)
        }
        ribbonOutline.fillColor = nil
        ribbonOutline.lineWidth = 1
        connector.addSublayer(ribbonOutline)
        root.addSublayer(connector)

        ruler.anchorPoint = .zero
        rulerThumb.cornerRadius = 3
        ruler.addSublayer(rulerThumb)
        for _ in ThreeWayText.Look.allCases {
            let mark = StillShapeLayer()
            mark.strokeColor = nil
            ruler.addSublayer(mark)
            rulerMarks.append(mark)
        }
        rulerLineMarks.strokeColor = nil
        ruler.addSublayer(rulerLineMarks)
        root.addSublayer(ruler)
        minimap.anchorPoint = .zero
        minimap.contentsGravity = .topLeft
        minimap.magnificationFilter = .nearest
        minimap.minificationFilter = .nearest
        minimap.isOpaque = true
        minimap.isHidden = true
        minimapBlock.anchorPoint = .zero
        minimap.addSublayer(minimapBlock)
        root.addSublayer(minimap)
        sidewaysThumb.anchorPoint = .zero
        sidewaysThumb.zPosition = 8
        root.addSublayer(sidewaysThumb)

        // Above the glyphs (z 5), so it shows on top of the text it sits in.
        caretLayer.zPosition = 6
        caretLayer.isHidden = true
        caretGlyph.anchorPoint = .zero
        caretGlyph.contentsFormat = .RGBA8Uint
        caretGlyph.isHidden = true
        caretLayer.addSublayer(caretGlyph)
        panes[1].text.addSublayer(caretLayer)
        compositionUnderlines = panes.map { RectGroup(host: $0.text, z: 7) }
        for (pane, layer) in zip(panes, placeholders) {
            layer.anchorPoint = .zero
            layer.zPosition = 5
            layer.isHidden = true
            pane.text.addSublayer(layer)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func updateLayer() { apply() }

    private func invalidate(_ what: Dirty) {
        dirty.formUnion(what)
        needsDisplay = true
    }

    /// Brings the layers up to date immediately instead of at the next display pass.
    func flush() { apply() }

    // MARK: Configuration

    var mode: Mode {
        guard let doc = document else { return .single }
        if merge != nil { return .sideBySide }
        return doc.isPlainFile ? .single : requestedMode
    }

    /// - Parameter keepFolds: the same file again: what was unfolded by hand stays unfolded.
    /// - Parameter threeWay: the file in three panes whose incoming version this canvas shows, `doc` being the two texts it
    ///   shows of it.
    func setDocument(_ doc: DiffDocument?, mode: Mode, keepFolds: Bool = false, incomingOf threeWay: ThreeWayText? = nil) {
        if !keepFolds {
            foldExpansions = []
            foldedBlocks = []
        }
        blockCache = [nil, nil]
        hoveredArrow = nil
        document = doc
        merge = threeWay.map { MergePart(text: $0, side: .theirs) } ?? doc?.threeWay.map { MergePart(text: $0, side: .ours) }
        lineMarks = []
        hoveredMerge = nil
        hoveredRun = false
        updateRunMark()
        editor = nil
        otherEditor = nil
        annotations = nil
        requestedMode = mode
        selection = nil
        focusedHunk = nil
        focusLine = nil
        matches = []
        matchesByLine = [[:], [:]]
        currentMatch = -1
        invalidateTextCaches()
        // A reload keeps what was laid out for wrapping the lines it still has, and only those.
        let laidOut = wrapStore.laidOut
        wrapStore.reset()
        if let doc, !laidOut.isEmpty {
            for side in [Side.left, .right] {
                for line in doc.buffer(side).lines {
                    let text = Self.displayText(line)
                    guard wrapStore.laidOut[text] == nil, let offsets = laidOut[text] else { continue }
                    wrapStore.laidOut[text] = offsets
                    wrapStore.laidOutCount += offsets.count
                }
            }
        }
        wrapStale = true
        rebuildHunkRows()
        invalidate(.everything)
        container?.dividerMoved()
    }

    func setMode(_ mode: Mode) {
        guard mode != requestedMode else { return }
        // The caret stays on its line; rows mean different things in the two layouts.
        let caret = editSelection
        requestedMode = mode
        selection = nil
        container?.dividerMoved()
        wrapStore.needsLayout = true
        wrapStale = true
        rebuildHunkRows()
        if let caret { selection = TextSelection(pane: .right, anchor: rowPosition(caret.anchor), head: rowPosition(caret.head)) }
        invalidate(.everything)
    }

    func setCurrentMatch(_ index: Int) {
        currentMatch = index
        invalidate(.decor)
    }

    /// All occurrences on a side, including ones that are not navigation stops.
    func setHighlightedRanges(_ bySide: [[Int: [Range<Int>]]], navigation: [SearchMatch], current: Int) {
        matches = navigation
        currentMatch = current
        matchesByLine = bySide
        invalidate(.decor)
    }

    private func invalidateTextCaches() {
        lineCacheNew.removeAll()
        lineCacheOld.removeAll()
        lineCacheCost = 0
        numberCache.removeAll()
        signLines.removeAll()
        annotationLabels.removeAll()
        foldLabels.removeAll()
        cachedParagraphStyle = nil
    }

    private func rebuildHunkRows() {
        tickStateCache = nil
        guard let doc = document else { hunkRows = []; return }
        switch mode {
        case .sideBySide:
            if let merge {
                // Changes of the two sides that share rows of the result scroll in one step, which is on no single change.
                let pane = merge.resultPane
                hunkRows = doc.hunks.map { hunk in
                    Int(doc.virtualStart(ofRows: pane == .left ? hunk.leftStart..<hunk.leftEnd : hunk.rightStart..<hunk.rightEnd, side: pane))
                }
                return
            }
            var rows = [Int](repeating: 0, count: doc.hunks.count)
            for s in doc.segments where s.hunk >= 0 { rows[s.hunk] = s.virtualStart }
            hunkRows = rows
        case .unified:
            var rows = [Int](repeating: 0, count: doc.hunks.count)
            var seen = -1
            for (index, row) in doc.unifiedRows.enumerated() where row.hunk > Int32(seen) {
                seen = Int(row.hunk)
                rows[seen] = index
            }
            hunkRows = rows
        case .single:
            hunkRows = []
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let library = ThemeLibrary.shared
        guard dark != theme.isDark || library.revision != theme.revision else { return }
        theme = library.canvasTheme(dark: dark)
        // The gutter's ticks and buttons are drawn in the scheme's colours, and kept by light or dark only.
        tickGlyphs.removeAll()
        conflictGlyphs.removeAll()
        revertGlyphs.removeAll()
        invalidateTextCaches()
        invalidate(.everything)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        viewDidChangeEffectiveAppearance()
        invalidate(.everything)
        // The caret shows only while the window has the keyboard.
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: .difSchemeChanged, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(keyWindowChanged), name: NSWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(keyWindowChanged), name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(schemeChanged), name: .difSchemeChanged, object: nil)
        }
    }

    @objc private func schemeChanged() { viewDidChangeEffectiveAppearance() }

    @objc private func keyWindowChanged() { invalidate(.selection) }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidate(.everything)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed {
            wrapStale = true
            invalidate([.geometry, .scroll])
            container?.dividerMoved()
        }
    }

    // MARK: Geometry

    var rowCount: Int {
        guard let doc = document, case .text = doc.content else { return 0 }
        switch mode {
        case .sideBySide: return doc.virtualLineCount
        case .unified: return doc.unifiedRows.count
        case .single: return doc.right.lines.count
        }
    }

    func hunkRow(_ index: Int) -> Int {
        index >= 0 && index < hunkRows.count ? hunkRows[index] : 0
    }

    /// Row (in the current mode's scroll space) that shows `line` of `side`.
    func row(forLine line: Int, side: Side) -> Int {
        guard let doc = document else { return 0 }
        switch mode {
        case .sideBySide: return Int(doc.virtualPosition(of: line, side: side))
        case .unified: return doc.unifiedRow(ofLine: line, side: side)
        case .single: return line
        }
    }

    // MARK: Wrapping

    /// The wrapping and folding, brought up to date; nil when lines do not wrap and nothing is folded, and every
    /// row is then one line tall.
    private var wrap: WrapLayout? {
        guard wrapsLines || foldsUnchanged || !foldedBlocks.isEmpty, let doc = document, case .text = doc.content else { return nil }
        if wrapStale { refreshWrap(doc) }
        return wrapsLines || !wrapStore.folds.isEmpty ? wrapStore : nil
    }

    /// How far a side's text may run before it breaks, in the current mode.
    private func wrapWidth(_ side: Side) -> CGFloat {
        let pane: Side = mode == .sideBySide ? side : .right
        // Over the code, the buttons at the right edge would cover the ends of the rows.
        let buttons = mode != .sideBySide && (showsRevertButtons || commitTicks != nil || !conflicts.isEmpty)
            ? (conflicts.isEmpty ? revertSize + tickSize + 26 : 260) : 0
        return max(codeFont.charWidth * 8, textRect(pane).width - textInset - codeFont.charWidth - buttons)
    }

    private func refreshWrap(_ doc: DiffDocument) {
        wrapStale = false
        var changed = false
        for side in [Side.left, .right] where wrapsLines {
            let width = wrapWidth(side)
            let count = doc.buffer(side).lines.count
            guard width != wrapStore.widths[side.rawValue] || wrapStore.breaks[side.rawValue].count != count else { continue }
            wrapStore.widths[side.rawValue] = width
            let breaks = (0..<count).map { lineBreaks(side, $0, width: width) }
            // A pane resized by a point usually breaks no line differently.
            if breaks != wrapStore.breaks[side.rawValue] {
                wrapStore.breaks[side.rawValue] = breaks
                changed = true
            }
        }
        if changed || wrapStore.needsLayout {
            var folds = wantedFolds(doc)
            // Folding never hides where the selection ends: what folds it away stays open.
            if let sel = selection {
                let p = mode == .sideBySide ? sel.pane.rawValue : 1
                while let fold = folds.first(where: { $0.rows[p].contains(sel.head.row) }) {
                    let holding = fold.parts.filter { $0.rows[p].contains(sel.head.row) }
                    open(fold.parts.isEmpty ? nil : holding.isEmpty ? fold.parts : holding, of: fold)
                    folds = wantedFolds(doc)
                }
            }
            wrapStore.build(doc, mode: mode, folds: folds)
            // Rows moved, so what was drawn for them is in the wrong place, and the scroll space changed height
            // (outside of whatever asked, which may be in the middle of drawing).
            dirty.formUnion(.everything)
            needsDisplay = true
            DispatchQueue.main.async { [weak self] in self?.container?.updateDocumentSize() }
        }
    }

    /// Where a line of a side breaks at `width`; nil when it fits on one row.
    private func lineBreaks(_ side: Side, _ index: Int, width: CGFloat) -> [Int32]? {
        guard let doc = document else { return nil }
        let text = doc.buffer(side).lines[index]
        let cw = codeFont.charWidth, tab = cw * 4
        // Most lines plainly fit. Outside printable ASCII a character counts double (triple past the Basic
        // Multilingual Plane), which no fallback font's glyphs outgrow.
        var columns = 0, ascii = true
        for b in text.utf8 {
            if b == 9 { columns += 4 - columns % 4 } else if b >= 0x20, b < 0x7F { columns += 1 } else {
                ascii = false
                columns += b >= 0xF0 ? 3 : b >= 0xC0 ? 2 : b < 0x80 ? 1 : 0
            }
        }
        if CGFloat(columns) * cw <= (ascii ? width : width - cw * 2) { return nil }
        var display = Self.displayText(text)
        let indent = WrapLayout.indent(of: text, width: width, charWidth: cw)
        if ascii, display.utf8.count == text.utf8.count {
            // Printable ASCII and tabs: cells of a monospaced face, placed without laying the line out.
            return display.withUTF8 { bytes in
                WrapLayout.breaks(count: bytes.count, width: width, indent: indent, unit: { UInt16(bytes[$0]) },
                                  boundary: { _ in true },
                                  advance: { i, x in bytes[i] == 9 ? WrapLayout.tabAdvance(at: x, interval: tab) : cw })
            }
        }
        // Anything else is laid out, since CJK punctuation, the room left between CJK and Latin letters, marks and
        // joined emoji place glyphs in ways no sum of advances follows.
        let units = Array(display.utf16)
        let offsets = laidOutOffsets(display, count: units.count)
        return WrapLayout.breaks(count: units.count, width: width, indent: indent, unit: { units[$0] },
                                 boundary: { offsets[$0] >= 0 },
                                 advance: { i, _ in CGFloat(abs(offsets[i + 1]) - abs(offsets[i])) })
    }

    /// How visual row `sub` of a line is placed, from the start of the text: what to take off an offset in the
    /// line's layout to put it on the row, and where the row's text starts (its indent), which no caret or
    /// selection on the row goes left of.
    private func rowPlacement(_ side: Side, _ line: Int, _ layout: CTLine, _ span: Range<Int>, sub: Int)
        -> (origin: CGFloat, start: CGFloat) {
        guard sub > 0, let doc = document, line < doc.buffer(side).lines.count else { return (0, 0) }
        let indent = WrapLayout.indent(of: doc.buffer(side).lines[line], width: wrapStore.widths[side.rawValue],
                                       charWidth: codeFont.charWidth)
        return (glyphX(layout, at: span.lowerBound) - indent, indent)
    }

    /// Where the glyph of a character stands in a laid-out line. CoreText sets some glyphs apart from the one
    /// before (a Latin letter after CJK, CJK after a closing bracket) while the caret stays where that one ends;
    /// a row starts at the glyph, not in the room before it.
    private func glyphX(_ layout: CTLine, at index: Int) -> CGFloat {
        let caret = CTLineGetOffsetForStringIndex(layout, index, nil)
        for run in CTLineGetGlyphRuns(layout) as? [CTRun] ?? [] {
            let range = CTRunGetStringRange(run)
            guard index >= range.location, index < range.location + range.length else { continue }
            let count = CTRunGetGlyphCount(run)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
            guard let glyph = indices.firstIndex(of: index) else { break }
            var position = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: glyph, length: 1), &position)
            return max(caret, position.x)
        }
        return caret
    }

    /// Where each UTF-16 offset of a line lands once the line is laid out, from its start; negative inside a
    /// character (a mark, the second half of a surrogate pair, a joined emoji), where no row may begin. Laying out
    /// is what takes the time, so this is kept by text for the next width, and for the same line on the other side.
    private func laidOutOffsets(_ text: String, count: Int) -> [Float] {
        if let known = wrapStore.laidOut[text] { return known }
        var offsets = [Float](repeating: .nan, count: count + 1)
        // What CoreText leaves behind goes with each line, not after thousands of them.
        autoreleasepool {
            // Colours do not change where glyphs go, so a plain line measures the same as the one drawn.
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: codeFont.font, .paragraphStyle: paragraphStyle, .ligature: 0,
            ]))
            var pen: CGFloat = 0
            for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
                let glyphs = CTRunGetGlyphCount(run)
                var indices = [CFIndex](repeating: 0, count: glyphs)
                var positions = [CGPoint](repeating: .zero, count: glyphs)
                var advances = [CGSize](repeating: .zero, count: glyphs)
                CTRunGetStringIndices(run, CFRange(location: 0, length: glyphs), &indices)
                CTRunGetPositions(run, CFRange(location: 0, length: glyphs), &positions)
                CTRunGetAdvances(run, CFRange(location: 0, length: glyphs), &advances)
                for g in 0..<glyphs {
                    // The caret, and so a row drawn from there, stands where the glyph before left off, even where
                    // the glyph itself is moved: past the room CoreText leaves between CJK and Latin letters or
                    // beside CJK punctuation.
                    if indices[g] >= 0, indices[g] < count, offsets[indices[g]].isNaN { offsets[indices[g]] = Float(pen) }
                    pen = positions[g].x + advances[g].width
                }
            }
            offsets[count] = Float(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
        // Inside a character an offset is where the next character starts, so the whole width of a character is
        // there to see at its first offset, where a row may end before it.
        var starts: [Int] = []
        var start = 0
        for character in text where start < count {
            starts.append(start)
            start += character.utf16.count
        }
        var next = offsets[count]
        for (k, start) in starts.enumerated().reversed() {
            let end = k + 1 < starts.count ? starts[k + 1] : count
            for i in (start + 1)..<end { offsets[i] = -next }
            if !offsets[start].isNaN { next = min(offsets[start], next) }
            offsets[start] = next
        }
        // Past four million offsets (a file of long lines outside ASCII, or a long session of editing them) lines
        // are laid out each time instead of kept.
        if wrapStore.laidOutCount + offsets.count <= 4_000_000 {
            wrapStore.laidOut[text] = offsets
            wrapStore.laidOutCount += offsets.count
        }
        return offsets
    }

    /// Top of a pane's row, from the top of the pane's content.
    private func rowY(_ pane: Side, _ row: Int) -> CGFloat {
        guard let wrap else { return CGFloat(row) * codeFont.lineHeight }
        return CGFloat(wrap.top(pane, row)) * codeFont.lineHeight
    }

    /// The pane's row at a height in its content; like `floor(y / lineHeight)`, it may be past either end.
    private func rowAt(_ pane: Side, y: CGFloat) -> Int {
        let unit = Int(floor(y / codeFont.lineHeight))
        guard let wrap else { return unit }
        return wrap.row(pane, atUnit: unit)
    }

    /// Height of a pane's content, in line heights.
    private func paneUnits(_ pane: Side) -> Int { wrap?.paneTotal(pane) ?? paneRowCount(pane) }

    /// Height of the scroll space, in line heights.
    private var scrollUnits: Int { wrap?.total ?? rowCount }

    /// Where column `column` of a line is drawn: from the start of the text, and from the top of the line's row.
    private func wrappedPoint(_ side: Side, _ line: Int, column: Int) -> CGPoint {
        let layout = ctLine(side, line)
        let x = CTLineGetOffsetForStringIndex(layout, column, nil)
        guard let wrap, wrap.rows(side, line) > 1 else { return CGPoint(x: x, y: 0) }
        let sub = wrap.sub(side, line, column: column)
        let row = rowPlacement(side, line, layout, wrap.span(side, line, sub: sub), sub: sub)
        return CGPoint(x: max(row.start, x - row.origin), y: CGFloat(sub) * codeFont.lineHeight)
    }

    /// The column of a line under `x` (from the start of the text) on visual row `sub` of the line.
    private func column(_ side: Side, _ line: Int, sub: Int, x: CGFloat) -> Int {
        let layout = ctLine(side, line)
        guard let wrap, wrap.rows(side, line) > 1, let doc = document else {
            let index = CTLineGetStringIndexForPosition(layout, CGPoint(x: x, y: 0))
            return max(0, index == kCFNotFound ? 0 : index)
        }
        let row = min(max(0, sub), wrap.rows(side, line) - 1)
        let span = wrap.span(side, line, sub: row)
        let origin = rowPlacement(side, line, layout, span, sub: row).origin
        let index = CTLineGetStringIndexForPosition(layout, CGPoint(x: x + origin, y: 0))
        var column = max(span.lowerBound, index == kCFNotFound ? 0 : index)
        if span.upperBound != Int.max, column >= span.upperBound {
            // Past the end of a row that goes on below: the column at the break would show at the start of the next.
            let text = doc.buffer(side).lines[line] as NSString
            column = max(span.lowerBound, text.rangeOfComposedCharacterSequence(at: span.upperBound - 1).location)
        }
        return column
    }

    /// With wrapping, where a caret `delta` visual rows above or below `head` (a position in the side being edited) lands,
    /// keeping to `x` from the start of its row.
    func wrappedVerticalTarget(from head: TextPosition, delta: Int, x: CGFloat) -> TextPosition? {
        let side = editSide
        guard let wrap, let lines = document?.buffer(side).lines, !lines.isEmpty else { return nil }
        var line = head.row, sub = wrap.sub(side, head.row, column: head.column)
        let last = lines.count - 1
        var steps = delta
        while steps > 0 {
            let next = lineStepping(from: line, by: 1)
            if sub + 1 < wrap.rows(side, line) { sub += 1 } else if next == line { break } else if next <= last {
                line = next
                sub = 0
            } else {
                return TextPosition(row: last, column: lines[last].utf16.count)
            }
            steps -= 1
        }
        while steps < 0 {
            let next = lineStepping(from: line, by: -1)
            if sub > 0 { sub -= 1 } else if next == line { break } else if next >= 0 {
                line = next
                sub = wrap.rows(side, line) - 1
            } else {
                return TextPosition(row: 0, column: 0)
            }
            steps += 1
        }
        return TextPosition(row: line, column: min(column(side, line, sub: sub, x: x), lines[line].utf16.count))
    }

    /// With wrapping, how far a column of the side being edited is from the start of its visual row.
    func wrappedX(line: Int, column: Int) -> CGFloat { wrappedPoint(editSide, line, column: column).x }

    /// A row of the scroll space as it is without wrapping (see `row(forLine:side:)`, `hunkRow`), as a height in it.
    func scrollY(forRow row: Int) -> CGFloat {
        guard let wrap, let doc = document else { return CGFloat(row) * codeFont.lineHeight }
        return CGFloat(wrap.unit(forRow: Double(row), doc)) * codeFont.lineHeight
    }

    /// The other way: the row of the scroll space, as it is without wrapping, at a height in it.
    func row(atScrollY y: CGFloat) -> Int {
        guard let wrap, let doc = document else { return Int(y / codeFont.lineHeight) }
        return Int(wrap.row(forUnit: Double(max(0, y)) / Double(codeFont.lineHeight), doc))
    }

    private func digits(_ n: Int) -> Int { max(3, String(max(1, n)).count) }

    /// Whole points, so every layer below it lands on a pixel boundary. On the code's side of the line numbers is
    /// room for the arrows that fold blocks of code (#114).
    private var gutterWidth: CGFloat { numbersWidth + Self.arrowRoom }

    /// The part of a pane's gutter the line numbers take, with a margin on each side.
    private var numbersWidth: CGFloat {
        guard let doc = document else { return 40 }
        // The result's numbers are in the canvas beside it.
        let lines = merge?.side == .theirs ? doc.right.lines.count : max(doc.left.lines.count, doc.right.lines.count)
        return (CGFloat(digits(lines)) * codeFont.charWidth).rounded(.up) + 20
    }

    /// How much wider the gutter is for the fold arrows, beside the margin the numbers have anyway.
    static let arrowRoom: CGFloat = 10

    /// How much wider still the right side's gutter is for ▶, between its numbers and its fold arrows, in a script.
    static let runRoom: CGFloat = 12
    private var runRoom: CGFloat { showsRun ? Self.runRoom : 0 }

    /// Where a pane's fold arrows are centred across, in the canvas's coordinates: between its numbers and its code
    /// (the left side's code runs right up to its gutter, so its arrows keep further from it).
    private func arrowX(_ pane: Side) -> CGFloat {
        mode == .sideBySide && pane == .left ? textRect(.left).maxX + 8 : textRect(.right).minX - 7
    }

    /// No pane gets narrower than its line numbers and a few characters.
    var leastPaneWidth: CGFloat { gutterWidth + 80 }

    private var paneWidth: CGFloat {
        if let merge { return merge.side == .ours ? mergePaneWidth : 0 }
        let room = max(0, bounds.width - edgeWidth - connectorWidth)
        let least = min(floor(room / 2), leastPaneWidth)
        return floor(min(max(room * splitFraction, least), room - least))
    }

    /// The strip with the connectors between the sides, which drags the line between them; nil unless side by side.
    var dividerRect: CGRect? {
        guard mode == .sideBySide, document != nil else { return nil }
        return CGRect(x: paneWidth, y: 0, width: connectorWidth, height: bounds.height)
    }

    /// The share of the room that puts the line between the sides at `x` (where the left side ends).
    private func splitFraction(endingLeftAt x: CGFloat) -> CGFloat {
        let room = bounds.width - edgeWidth - connectorWidth
        guard room > 0 else { return 0.5 }
        return min(0.95, max(0.05, x / room))
    }

    private func textRect(_ pane: Side) -> CGRect {
        let h = bounds.height, g = gutterWidth, a = annotationWidth + runRoom
        switch mode {
        case .sideBySide:
            let half = paneWidth
            if pane == .left { return CGRect(x: 0, y: 0, width: max(0, half - g), height: h) }
            let x = half + connectorWidth + a + g
            return CGRect(x: x, y: 0, width: max(0, bounds.width - edgeWidth - x), height: h)
        case .unified:
            let x = a + unifiedGutterWidth
            return CGRect(x: x, y: 0, width: max(0, bounds.width - edgeWidth - x), height: h)
        case .single:
            return CGRect(x: a + g, y: 0, width: max(0, bounds.width - edgeWidth - a - g), height: h)
        }
    }

    private func bandRect(_ pane: Side) -> CGRect {
        let h = bounds.height
        guard mode == .sideBySide else { return CGRect(x: 0, y: 0, width: max(0, bounds.width - edgeWidth), height: h) }
        let half = paneWidth
        if pane == .left { return CGRect(x: 0, y: 0, width: half, height: h) }
        return CGRect(x: half + connectorWidth, y: 0, width: max(0, bounds.width - edgeWidth - half - connectorWidth), height: h)
    }

    /// Position and width of a pane's gutter, relative to its band.
    private func gutterSpan(_ pane: Side) -> (x: CGFloat, width: CGFloat) {
        switch mode {
        case .sideBySide: return pane == .left ? (paneWidth - gutterWidth, gutterWidth) : (0, annotationWidth + gutterWidth + runRoom)
        case .unified: return (0, annotationWidth + unifiedGutterWidth + runRoom)
        case .single: return (0, annotationWidth + gutterWidth + runRoom)
        }
    }

    /// Width of the Annotate column (date and author, in the code font) at the start of the right pane's gutter.
    private var annotationWidth: CGFloat {
        guard let annotations, document != nil else { return 0 }
        return (CGFloat(annotations.columns) * codeFont.charWidth).rounded(.up) + 16
    }

    /// Where the Annotate column starts, in the canvas's coordinates.
    private var annotationX: CGFloat { mode == .sideBySide ? paneWidth + connectorWidth : 0 }

    private var unifiedNumberWidth: CGFloat { numbersWidth - 6 }
    private var unifiedGutterWidth: CGFloat { unifiedNumberWidth * 2 + 18 + Self.arrowRoom + 2 }

    /// Size of the scrollable space for the current document.
    func documentSize(viewport: CGSize) -> CGSize {
        guard let doc = document, case .text = doc.content else { return viewport }
        let lh = codeFont.lineHeight
        let height = CGFloat(scrollUnits) * lh + bottomPadding
        // Wrapped lines fit the width: nothing to scroll sideways to.
        if wrapsLines { return CGSize(width: viewport.width, height: max(height, viewport.height)) }
        let columns: Int
        let available: CGFloat
        switch mode {
        case .sideBySide:
            // Three panes scroll sideways together.
            columns = max(doc.left.maxColumns, doc.right.maxColumns, partner?.document?.right.maxColumns ?? 0)
            available = min(textRect(.left).width, textRect(.right).width, partner?.textRect(.right).width ?? .infinity)
        case .unified:
            columns = max(doc.left.maxColumns, doc.right.maxColumns)
            available = textRect(.right).width
        case .single:
            columns = doc.right.maxColumns
            available = textRect(.right).width
        }
        let contentWidth = CGFloat(min(columns, 4000)) * codeFont.charWidth + textInset + 48
        return CGSize(width: viewport.width + max(0, contentWidth - available), height: max(height, viewport.height))
    }

    private struct Scroll {
        var left: CGFloat   // content y shown at the top of the left pane
        var right: CGFloat
        var x: CGFloat
        var y: CGFloat      // clamped virtual scroll offset
    }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private func pixelRound(_ v: CGFloat) -> CGFloat {
        let scale = backingScale
        return (v * scale).rounded() / scale
    }

    /// Resolves the scroll offset into per-pane offsets.
    ///
    /// Side-by-side: an anchor line slides from the top of the viewport (at the start of the
    /// file) to the bottom (at the end). Both panes are positioned so the lines corresponding to
    /// the anchor's virtual position sit at the anchor, which keeps unchanged code level across
    /// the divider while each pane still starts and ends flush.
    private func resolveScroll() -> Scroll {
        let h = bounds.height
        let lh = codeFont.lineHeight
        let pad = bottomPadding
        let maxScroll = max(0, CGFloat(scrollUnits) * lh + pad - h)
        let y = min(max(scrollOrigin.y, 0), maxScroll)
        let overscroll = pixelRound(scrollOrigin.y - y)
        let maxX = container?.sidewaysRoom ?? 0
        let x = pixelRound(min(max(scrollOrigin.x, 0), maxX))

        guard mode == .sideBySide, let doc = document else {
            let top = pixelRound(y) + overscroll
            return Scroll(left: top, right: top, x: x, y: y)
        }
        let k = maxScroll > 0 ? y / maxScroll : 0
        let anchor = k * max(0, h - pad)
        let virtual = Double((y + anchor) / lh)
        let positions = wrap.map { $0.panePositions(doc, forUnit: virtual) } ?? doc.panePositions(forVirtual: virtual)
        func top(_ position: Double, _ count: Int) -> CGFloat {
            let limit = max(0, CGFloat(count) * lh + pad - h)
            return pixelRound(min(max(CGFloat(position) * lh - anchor, 0), limit)) + overscroll
        }
        return Scroll(left: top(positions.left, paneUnits(.left)),
                      right: top(positions.right, paneUnits(.right)), x: x, y: y)
    }

    /// Maps a row in a pane to the buffer line it displays.
    private func source(pane: Side, row: Int) -> (side: Side, line: Int)? {
        guard let doc = document, row >= 0 else { return nil }
        switch mode {
        case .sideBySide:
            return row < doc.buffer(pane).lines.count ? (pane, row) : nil
        case .unified:
            guard row < doc.unifiedRows.count else { return nil }
            let r = doc.unifiedRows[row]
            return r.kind == .removed ? (.left, Int(r.left)) : (.right, Int(r.right))
        case .single:
            return row < doc.right.lines.count ? (.right, row) : nil
        }
    }

    private func paneRowCount(_ pane: Side) -> Int {
        guard let doc = document else { return 0 }
        switch mode {
        case .sideBySide: return doc.buffer(pane).lines.count
        case .unified: return doc.unifiedRows.count
        case .single: return doc.right.lines.count
        }
    }

    private func visibleRows(_ pane: Side, top: CGFloat, count: Int) -> ClosedRange<Int>? {
        guard count > 0 else { return nil }
        let first = min(count - 1, max(0, rowAt(pane, y: top)))
        let last = min(count - 1, max(first, rowAt(pane, y: top + bounds.height)))
        return first...last
    }

    /// Index of the first hunk that ends at or after `line` on `side`.
    private func firstHunk(_ doc: DiffDocument, side: Side, endingAtOrAfter line: Int) -> Int {
        var lo = 0, hi = doc.hunks.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let h = doc.hunks[mid]
            let end = side == .left ? h.leftStart + h.leftCount : h.rightStart + h.rightCount
            if end < line { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Which of the colours of changes a change has: by its kind, or in three panes by what became of it.
    private func lookIndex(_ index: Int, _ hunk: Hunk) -> Int {
        guard let merge else { return kindIndex(hunk.kind) }
        return merge.text.look(ofChange: index, on: merge.side, hunk).rawValue
    }

    private func kindIndex(_ kind: Hunk.Kind) -> Int {
        switch kind {
        case .modified: return 0
        case .added: return 1
        case .deleted: return 2
        }
    }

    // MARK: Text

    private static let maxDisplayBytes = 6000

    private func ctLine(_ side: Side, _ index: Int) -> CTLine {
        let key = index << 1 | side.rawValue
        if let line = lineCacheNew[key] { return line }
        if let line = lineCacheOld[key] {
            lineCacheNew[key] = line
            return line
        }
        let line = makeLine(side, index)
        // Two generations: when the young one fills, the old one is dropped. Lines still in use
        // get promoted on their next lookup. The budget is in characters as well as lines,
        // because a laid-out line costs memory in proportion to its length.
        let cost = CTLineGetStringRange(line).length + 16
        if lineCacheNew.count >= 320 || lineCacheCost + cost > 48_000 {
            lineCacheOld = lineCacheNew
            lineCacheNew.removeAll(keepingCapacity: true)
            lineCacheCost = 0
        }
        lineCacheNew[key] = line
        lineCacheCost += cost
        return line
    }

    private var cachedParagraphStyle: NSParagraphStyle?

    /// Tab stops every four columns; CoreText honours these when laying out a line.
    private var paragraphStyle: NSParagraphStyle {
        if let style = cachedParagraphStyle { return style }
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = codeFont.charWidth * 4
        cachedParagraphStyle = style
        return style
    }

    private static let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

    /// What is drawn of a line: all of it, unless it is too long to lay out quickly.
    private static func displayText(_ text: String) -> String {
        text.utf8.count > maxDisplayBytes ? String(text.prefix(maxDisplayBytes / 2)) + " …" : text
    }

    private func makeLine(_ side: Side, _ index: Int) -> CTLine {
        guard let doc = document, index >= 0, index < doc.buffer(side).lines.count else {
            return CTLineCreateWithAttributedString(NSAttributedString())
        }
        let buffer = doc.buffer(side)
        let text = Self.displayText(buffer.lines[index])
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: codeFont.font,
            Self.colorKey: theme.text,
            .paragraphStyle: paragraphStyle,
            .ligature: 0,
        ])
        let length = attributed.length
        for span in buffer.spans(at: index) where span.kind != .plain {
            let start = Int(span.start)
            let count = min(Int(span.length), length - start)
            guard start < length, count > 0 else { continue }
            attributed.addAttribute(Self.colorKey, value: theme.syntax[Int(span.kind.rawValue)],
                                    range: NSRange(location: start, length: count))
        }
        return CTLineCreateWithAttributedString(attributed)
    }

    private func numberLine(_ number: Int, isMarked: Bool) -> CTLine {
        let key = isMarked ? -number : number
        if let line = numberCache[key] { return line }
        if numberCache.count > 1500 { numberCache.removeAll(keepingCapacity: true) }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(number), attributes: [
            .font: codeFont.font, Self.colorKey: isMarked ? theme.text : theme.gutterText,
        ]))
        numberCache[key] = line
        return line
    }

    /// What a fold's bar says: how many lines it holds in a pane, unchanged ones, or any once it holds a block of
    /// code folded by hand (#114).
    private func foldLabel(_ fold: Fold, pane: Side) -> CTLine {
        let blocks = fold.holdsBlocks
        let count = blocks ? fold.rows[pane.rawValue].count : fold.lines.count
        let key = count * 2 + (blocks ? 1 : 0)
        if let line = foldLabels[key] { return line }
        let text = !blocks ? L("⋯  \(count) unchanged lines", "⋯  \(count) 行未变更")
            : count == 1 ? L("⋯  1 line", "⋯  1 行") : L("⋯  \(count) lines", "⋯  \(count) 行")
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text, attributes: [.font: codeFont.font, Self.colorKey: theme.gutterTextStrong, .ligature: 0]))
        foldLabels[key] = line
        return line
    }

    private func signLine(added: Bool) -> CTLine {
        if signLines.isEmpty {
            signLines = [
                CTLineCreateWithAttributedString(NSAttributedString(string: "+", attributes: [
                    .font: codeFont.font, Self.colorKey: theme.addedMark])),
                CTLineCreateWithAttributedString(NSAttributedString(string: "−", attributes: [
                    .font: codeFont.font, Self.colorKey: theme.removedMark])),
            ]
        }
        return signLines[added ? 0 : 1]
    }

    // MARK: Tiles

    /// Where a pane's line numbers end, in its gutter tiles: 10 points from the divider side by side on the left, 10
    /// points from the fold arrows' room otherwise.
    private func numberEdge(_ pane: Side, shift: CGFloat) -> CGFloat {
        mode == .sideBySide && pane == .left ? gutterWidth - 10 : shift + numbersWidth - 10
    }

    private func drawNumber(_ ctx: CGContext, _ number: Int, rightEdge: CGFloat, y: CGFloat, isMarked: Bool = false) {
        let line = numberLine(number, isMarked: isMarked)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        ctx.textPosition = CGPoint(x: rightEdge - width, y: y + codeFont.baseline)
        CTLineDraw(line, ctx)
    }

    /// Rasterises one tile. Only glyphs go in here; everything coloured behind them is a layer.
    fileprivate func drawTile(_ tile: TileLayer, in ctx: CGContext) {
        guard let doc = document else { return }
        tilesRasterised += 1
        if !tile.contentsAreFlipped() {
            ctx.translateBy(x: 0, y: tile.bounds.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        if let wrap {
            drawWrappedTile(tile, wrap, doc, in: ctx)
            return
        }
        let lh = codeFont.lineHeight
        let firstRow = tile.index * Self.tileRows
        let lastRow = min(paneRowCount(tile.pane), firstRow + Self.tileRows) - 1
        guard firstRow <= lastRow else { return }

        switch tile.kind {
        case .text:
            let x = textInset - CGFloat(tile.column) * tileWidth
            for row in firstRow...lastRow {
                guard let src = source(pane: tile.pane, row: row) else { continue }
                ctx.textPosition = CGPoint(x: x, y: CGFloat(row - firstRow) * lh + codeFont.baseline)
                CTLineDraw(ctLine(src.side, src.line), ctx)
            }
        case .gutter:
            // The Annotate column comes first in the right pane's gutter.
            let shift = tile.pane == .right ? annotationWidth : 0
            if shift > 0, let annotations { drawAnnotations(annotations, in: ctx, rows: firstRow...lastRow) }
            if mode == .unified {
                let numberWidth = unifiedNumberWidth
                for row in firstRow...lastRow {
                    let r = doc.unifiedRows[row]
                    let y = CGFloat(row - firstRow) * lh
                    if r.left >= 0, let number = doc.left.number(Int(r.left)) { drawNumber(ctx, number, rightEdge: shift + numberWidth - 4, y: y) }
                    if r.right >= 0, let number = doc.right.number(Int(r.right)) { drawNumber(ctx, number, rightEdge: shift + numberWidth * 2 - 4, y: y, isMarked: markedLines.contains(Int(r.right))) }
                    if r.kind != .context {
                        ctx.textPosition = CGPoint(x: shift + numberWidth * 2 + 4, y: y + codeFont.baseline)
                        CTLineDraw(signLine(added: r.kind == .added), ctx)
                    }
                }
            } else {
                // Line numbers hug the divider on both sides; the fold arrows go between them and the code.
                let rightEdge = numberEdge(tile.pane, shift: shift)
                for row in firstRow...lastRow {
                    guard let number = doc.buffer(mode == .single ? .right : tile.pane).number(row) else { continue }
                    drawNumber(ctx, number, rightEdge: rightEdge, y: CGFloat(row - firstRow) * lh, isMarked: tile.pane == .right && markedLines.contains(row))
                }
            }
        }
    }

    /// With wrapping a tile holds `tileRows` visual rows rather than lines: parts of the lines that reach into it.
    private func drawWrappedTile(_ tile: TileLayer, _ wrap: WrapLayout, _ doc: DiffDocument, in ctx: CGContext) {
        let lh = codeFont.lineHeight
        let pane = tile.pane
        let firstUnit = tile.index * Self.tileRows
        let endUnit = min(wrap.paneTotal(pane), firstUnit + Self.tileRows)
        let count = paneRowCount(pane)
        guard firstUnit < endUnit, count > 0 else { return }
        let firstRow = max(0, wrap.row(pane, atUnit: firstUnit))
        let lastRow = min(count - 1, wrap.row(pane, atUnit: endUnit - 1))
        guard firstRow <= lastRow else { return }

        // Folded without wrapping, text still scrolls sideways, through columns of tiles.
        let columnShift = wrapsLines ? 0 : CGFloat(tile.column) * tileWidth
        switch tile.kind {
        case .text:
            var row = firstRow
            while row <= lastRow {
                if let index = wrap.fold(pane, row: row) {
                    // A fold's bar says how much it holds; its lines are not drawn.
                    let fold = wrap.folds[index], rows = fold.rows[pane.rawValue]
                    let unit = wrap.top(pane, rows.lowerBound)
                    if row == rows.lowerBound, unit >= firstUnit, unit < endUnit {
                        ctx.textPosition = CGPoint(x: textInset - columnShift, y: CGFloat(unit - firstUnit) * lh + codeFont.baseline)
                        CTLineDraw(foldLabel(fold, pane: pane), ctx)
                    }
                    row = rows.upperBound
                    continue
                }
                defer { row += 1 }
                guard let src = source(pane: pane, row: row) else { continue }
                let line = ctLine(src.side, src.line)
                let top = wrap.top(pane, row)
                for sub in 0..<wrap.rows(src.side, src.line) {
                    let unit = top + sub
                    guard unit >= firstUnit, unit < endUnit else { continue }
                    let span = wrap.span(src.side, src.line, sub: sub)
                    let x0 = rowPlacement(src.side, src.line, line, span, sub: sub).origin
                    ctx.textPosition = CGPoint(x: textInset - x0 - columnShift, y: CGFloat(unit - firstUnit) * lh + codeFont.baseline)
                    if span == 0..<Int.max {
                        CTLineDraw(line, ctx)
                    } else {
                        drawGlyphs(of: line, in: span, ctx)
                    }
                }
            }
        case .gutter:
            let shift = pane == .right ? annotationWidth : 0
            let numberWidth = unifiedNumberWidth
            var row = firstRow
            while row <= lastRow {
                if let index = wrap.fold(pane, row: row) {
                    row = wrap.folds[index].rows[pane.rawValue].upperBound
                    continue
                }
                defer { row += 1 }
                let top = wrap.top(pane, row)
                let y = CGFloat(top - firstUnit) * lh
                let first = top >= firstUnit
                if shift > 0, let annotations {
                    drawAnnotation(annotations, row: row, y: y, height: CGFloat(wrap.top(pane, row + 1) - top) * lh, label: first, in: ctx)
                }
                // A line's number goes on its first visual row only.
                guard first else { continue }
                if mode == .unified {
                    let r = doc.unifiedRows[row]
                    if r.left >= 0, let number = doc.left.number(Int(r.left)) { drawNumber(ctx, number, rightEdge: shift + numberWidth - 4, y: y) }
                    if r.right >= 0, let number = doc.right.number(Int(r.right)) { drawNumber(ctx, number, rightEdge: shift + numberWidth * 2 - 4, y: y, isMarked: markedLines.contains(Int(r.right))) }
                    if r.kind != .context {
                        ctx.textPosition = CGPoint(x: shift + numberWidth * 2 + 4, y: y + codeFont.baseline)
                        CTLineDraw(signLine(added: r.kind == .added), ctx)
                    }
                } else if let number = doc.buffer(mode == .single ? .right : pane).number(row) {
                    drawNumber(ctx, number, rightEdge: numberEdge(pane, shift: shift), y: y, isMarked: pane == .right && markedLines.contains(row))
                }
            }
        }
    }

    /// Draws the glyphs of a line that stand for the characters in `range`, where the whole line would put them.
    private func drawGlyphs(of line: CTLine, in range: Range<Int>, _ ctx: CGContext) {
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return }
        for run in runs {
            let r = CTRunGetStringRange(run)
            guard r.location < range.upperBound, r.location + r.length > range.lowerBound else { continue }
            if r.location >= range.lowerBound, r.location + r.length <= range.upperBound {
                CTRunDraw(run, ctx, CFRange(location: 0, length: 0))
                continue
            }
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
            var first = -1, last = -1
            for g in 0..<count where range.contains(indices[g]) {
                if first < 0 { first = g }
                last = g
            }
            if first >= 0 { CTRunDraw(run, ctx, CFRange(location: first, length: last - first + 1)) }
        }
    }

    // MARK: Annotate

    /// The line of the right side that a row of the right pane shows, if it shows one.
    private func rightLine(row: Int) -> Int? {
        guard let doc = document, row >= 0 else { return nil }
        switch mode {
        case .sideBySide, .single:
            return row < doc.right.lines.count ? row : nil
        case .unified:
            guard row < doc.unifiedRows.count else { return nil }
            let line = doc.unifiedRows[row].right
            return line >= 0 ? Int(line) : nil
        }
    }

    /// A bar by every line that has a commit, darker the newer the commit, and the date and author on the first line
    /// of each run of lines from one commit.
    private func drawAnnotations(_ annotations: LineAnnotations, in ctx: CGContext, rows: ClosedRange<Int>) {
        let lh = codeFont.lineHeight
        for row in rows {
            drawAnnotation(annotations, row: row, y: CGFloat(row - rows.lowerBound) * lh, height: lh, label: true, in: ctx)
        }
    }

    /// One row's bar, `height` tall from `y`, and its label (when `label` allows) if it starts a run.
    private func drawAnnotation(_ annotations: LineAnnotations, row: Int, y: CGFloat, height: CGFloat, label: Bool, in ctx: CGContext) {
        guard let line = rightLine(row: row), let index = annotations.index(atLine: line) else { return }
        let entry = annotations.entries[Int(index)]
        let first = annotations.isRunStart(line)
        ctx.setFillColor(theme.accent.copy(alpha: 0.18 + 0.72 * CGFloat(entry.recency)) ?? theme.accent)
        // A hairline gap where one commit's lines end and the next one's begin.
        ctx.fill(CGRect(x: 4, y: y + (first ? 1 : 0), width: 3, height: height - (first ? 1 : 0)))
        if first, label {
            ctx.textPosition = CGPoint(x: 12, y: y + codeFont.baseline)
            CTLineDraw(annotationLabel(index, entry), ctx)
        }
    }

    private func annotationLabel(_ index: Int32, _ entry: LineAnnotations.Entry) -> CTLine {
        if let line = annotationLabels[index] { return line }
        let colour = entry.recency >= 0.75 ? theme.gutterTextStrong : theme.gutterText
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: entry.label, attributes: [
            .font: codeFont.font, Self.colorKey: colour, .ligature: 0,
        ]))
        annotationLabels[index] = line
        return line
    }

    #if DEBUG || DIF_HOOKS
    /// The middle of a line's Annotate label, in the canvas's coordinates (for the debug hooks).
    func annotationPoint(line: Int) -> CGPoint? {
        guard annotationWidth > 0, annotations?.index(atLine: line) != nil else { return nil }
        let row = mode == .unified ? editRow(forLine: line) : line
        let y = rowY(.right, row) + 0.5 * codeFont.lineHeight - resolveScroll().right
        guard y > 0, y < bounds.height else { return nil }
        return CGPoint(x: annotationX + annotationWidth / 2, y: y)
    }
    #endif

    /// The line whose Annotate label is under `point`, if there is one with a commit.
    private func annotatedLine(at point: CGPoint) -> Int? {
        let width = annotationWidth
        guard width > 0, let annotations, point.x >= annotationX, point.x < annotationX + width else { return nil }
        let row = rowAt(.right, y: point.y + resolveScroll().right)
        guard let line = rightLine(row: row), annotations.index(atLine: line) != nil else { return nil }
        return line
    }

    private func setHoveredAnnotation(_ line: Int?) {
        hoveredAnnotationLine = line
        guard let line, let entry = annotations?.entry(atLine: line) else {
            delegate?.canvas(self, hoverAnnotation: nil, anchor: .zero)
            return
        }
        let row = mode == .unified ? editRow(forLine: line) : line
        let anchor = CGPoint(x: annotationX + annotationWidth, y: rowY(.right, row) - resolveScroll().right)
        delegate?.canvas(self, hoverAnnotation: entry, anchor: anchor)
    }

    private func makeTile(_ kind: TileLayer.Kind, pane: Pane, index: Int, column: Int, frame: CGRect) -> TileLayer {
        let tile = TileLayer()
        tile.canvas = self
        tile.kind = kind
        tile.pane = pane.side
        tile.index = index
        tile.column = column
        tile.anchorPoint = .zero
        tile.position = frame.origin
        tile.bounds = CGRect(origin: .zero, size: frame.size)
        tile.contentsScale = backingScale
        tile.contentsFormat = .RGBA8Uint
        tile.zPosition = 5
        (kind == .gutter ? pane.band : pane.text).addSublayer(tile)
        tile.setNeedsDisplay()
        tile.displayIfNeeded()
        return tile
    }

    /// Width of the widest line in a row of tiles, text inset included; zero if the rows are blank.
    private func contentWidth(_ pane: Pane, tile index: Int, rows: Range<Int>) -> CGFloat {
        if let cached = pane.contentWidths[index] { return cached }
        var widest = 0.0
        let wrap = self.wrap
        var row = rows.lowerBound
        while row < rows.upperBound {
            if let wrap, let index = wrap.fold(pane.side, row: row) {
                let fold = wrap.folds[index], folded = fold.rows[pane.side.rawValue]
                if row == folded.lowerBound { widest = max(widest, CTLineGetTypographicBounds(foldLabel(fold, pane: pane.side), nil, nil, nil)) }
                row = folded.upperBound
                continue
            }
            defer { row += 1 }
            guard let src = source(pane: pane.side, row: row) else { continue }
            widest = max(widest, CTLineGetTypographicBounds(ctLine(src.side, src.line), nil, nil, nil))
        }
        let width = widest > 0 ? CGFloat(widest).rounded(.up) + textInset + 2 : 0
        pane.contentWidths[index] = width
        return width
    }

    /// Creates the tiles that just scrolled into view and releases the ones that left.
    private func updateTiles(_ pane: Pane, top: CGFloat, x: CGFloat) {
        // Rows of tiles hold `tileRows` lines each, or with wrapping or folding that many visual rows.
        let layout = wrap
        let count = paneUnits(pane.side)
        guard count > 0 else { pane.dropTiles(); return }
        let lh = codeFont.lineHeight
        let tileHeight = lh * CGFloat(Self.tileRows)
        let first = min((count - 1) / Self.tileRows, max(0, Int(floor(top / tileHeight))))
        let last = min((count - 1) / Self.tileRows, max(first, Int(floor((top + bounds.height - 0.01) / tileHeight))))
        let textWidth = pane.text.bounds.width
        let firstColumn = max(0, Int(floor(x / tileWidth)))
        let lastColumn = max(firstColumn, Int(floor((x + textWidth - 0.01) / tileWidth)))

        // One tile of slack vertically, so nudging back and forth does not thrash.
        for (key, tile) in pane.gutterTiles where key < first - 1 || key > last + 1 {
            tile.removeFromSuperlayer()
            pane.gutterTiles.removeValue(forKey: key)
        }
        for (key, tile) in pane.textTiles
        where key.index < first - 1 || key.index > last + 1 || key.column < firstColumn || key.column > lastColumn {
            tile.removeFromSuperlayer()
            pane.textTiles.removeValue(forKey: key)
        }

        let gutter = gutterSpan(pane.side)
        // The left pane's numbers sit against the divider, which moves whenever the viewer's width does
        // (a panel dragged or hidden, the window resized): the tiles that exist have to move with it.
        for tile in pane.gutterTiles.values where tile.position.x != gutter.x { tile.position.x = gutter.x }
        for index in first...last {
            let rows = (index * Self.tileRows)..<min(count, (index + 1) * Self.tileRows)
            let y = CGFloat(index) * tileHeight
            let height = CGFloat(rows.count) * lh
            if pane.gutterTiles[index] == nil {
                pane.gutterTiles[index] = makeTile(.gutter, pane: pane, index: index, column: 0,
                                                   frame: CGRect(x: gutter.x, y: y, width: gutter.width, height: height))
            }
            // Wrapped text keeps within the text area; folded, a tile's visual rows are some of the lines it reaches.
            let content: CGFloat
            if wrapsLines {
                content = pane.text.bounds.width
            } else if let layout {
                let lines = layout.row(pane.side, atUnit: rows.lowerBound)..<(layout.row(pane.side, atUnit: rows.upperBound - 1) + 1)
                content = contentWidth(pane, tile: index, rows: lines)
            } else {
                content = contentWidth(pane, tile: index, rows: rows)
            }
            for column in firstColumn...lastColumn {
                let key = TileKey(index: index, column: column)
                guard pane.textTiles[key] == nil else { continue }
                let remaining = content - CGFloat(column) * tileWidth
                guard remaining > 0 else { continue }
                let width = min(tileWidth, (remaining / 32).rounded(.up) * 32)
                pane.textTiles[key] = makeTile(.text, pane: pane, index: index, column: column,
                                               frame: CGRect(x: CGFloat(column) * tileWidth, y: y, width: width, height: height))
            }
        }
    }

    // MARK: Layer updates

    private func place(_ layer: CALayer, _ rect: CGRect) {
        layer.position = rect.origin
        layer.bounds.size = rect.size
    }

    private func apply() {
        let started = CACurrentMediaTime()
        // Bringing the wrapping up to date may find that every row moved.
        if wrapsLines { _ = wrap }
        let pending = dirty
        dirty = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            CATransaction.commit()
            lastUpdateMilliseconds = (CACurrentMediaTime() - started) * 1000
        }

        // The view's own backing layer stays empty; AppKit owns it, we own everything below `root`.
        if root.superlayer == nil { layer?.addSublayer(root) }
        place(root, bounds)
        root.backgroundColor = theme.background
        guard let doc = document, case .text = doc.content, bounds.width > 1, bounds.height > 1 else {
            for pane in panes {
                pane.band.isHidden = true
                pane.text.isHidden = true
                pane.dropTiles()
                pane.clearDecor()
            }
            connector.isHidden = true
            ruler.isHidden = true
            minimap.isHidden = true
            sidewaysThumb.isHidden = true
            revertHits.removeAll()
            revertLayers.forEach { $0.isHidden = true }
            tickHits.removeAll()
            tickLayers.forEach { $0.isHidden = true }
            conflictHits.removeAll()
            conflictLayers.forEach { $0.isHidden = true }
            mergeHits.removeAll()
            mergeLayers.forEach { $0.isHidden = true }
            updateCaret()
            return
        }

        let currentMode = mode
        if pending.contains(.tiles) { panes.forEach { $0.dropTiles() } }

        // Geometry.
        for pane in panes {
            place(pane.band, bandRect(pane.side))
            place(pane.text, textRect(pane.side))
        }
        connector.isHidden = currentMode != .sideBySide
        place(connector, CGRect(x: paneWidth, y: 0, width: connectorWidth, height: bounds.height))
        ruler.isHidden = !hasRuler
        place(ruler, CGRect(x: bounds.width - rulerWidth, y: 0, width: rulerWidth, height: bounds.height))
        let widest = currentMode == .sideBySide ? max(textRect(.left).width, textRect(.right).width) : textRect(.right).width
        let quantised = max(256, (widest / 64).rounded(.up) * 64)
        if quantised != tileWidth {
            tileWidth = quantised
            panes.forEach { $0.dropTextTiles() }
        }

        let scroll = resolveScroll()
        let redecorate = !pending.isDisjoint(with: [.decor, .geometry, .tiles])
        let reselect = redecorate || pending.contains(.selection)

        for pane in panes {
            let active = pane.side == .right || (currentMode == .sideBySide && merge?.side != .theirs)
            pane.band.isHidden = !active
            pane.text.isHidden = !active
            guard active else {
                pane.dropTiles()
                pane.clearDecor()
                continue
            }
            let top = pane.side == .left ? scroll.left : scroll.right
            pane.band.bounds.origin = CGPoint(x: 0, y: top)
            pane.text.bounds.origin = CGPoint(x: scroll.x, y: top)
            updateTiles(pane, top: top, x: scroll.x)

            let count = paneRowCount(pane.side)
            guard let visible = visibleRows(pane.side, top: top, count: count) else {
                pane.clearDecor()
                continue
            }
            let covered = pane.decorRows.contains(visible.lowerBound) && pane.decorRows.contains(visible.upperBound)
            if redecorate || !covered {
                pane.decorRows = max(0, visible.lowerBound - Self.overscan)..<min(count, visible.upperBound + Self.overscan + 1)
                rebuildDecor(pane, doc, rows: pane.decorRows)
                rebuildSelection(pane, rows: pane.decorRows)
            } else if reselect {
                rebuildSelection(pane, rows: pane.decorRows)
            }
        }

        if currentMode == .sideBySide { updateConnectors(doc, scroll) }
        updateRuler(doc, scroll, marks: redecorate)
        updateMinimap(doc, scroll)
        updateSidewaysThumb(scroll)
        updateRevertButtons(doc, scroll)
        updateConflictButtons(doc, scroll)
        updateMergeButtons(doc, scroll)
        updatePlaceholders(doc)
        updateCaret()
    }

    // MARK: Two texts (#135)

    /// Both sides of the document can be typed into, the left one first.
    func editBothSides(_ left: EditorSession, _ right: EditorSession) {
        editor = left
        otherEditor = right
        otherSelection = (TextPosition(row: 0, column: 0), TextPosition(row: 0, column: 0))
        setCaret(TextPosition(row: 0, column: 0))
    }

    var editsBothSides: Bool { otherEditor != nil }

    /// Typing goes into `side` from now on, with the caret where it was there.
    func takeSide(_ side: Side) {
        guard otherEditor != nil, side != editSide else { return }
        commitComposition()
        editor?.closeGroup()
        let here = editSelection ?? otherSelection
        swap(&editor, &otherEditor)
        let there = otherSelection
        otherSelection = here
        setSelection(there)
    }

    /// Exchanges the two texts; each keeps its history, and the caret goes with the text it is in.
    func swapSides() {
        guard let otherEditor, let editor, let doc = document else { return }
        commitComposition()
        let caret = editSelection
        doc.swapSides()
        editor.followSwap()
        otherEditor.followSwap()
        // What was drawn, folded, unfolded, found or measured was so by its side.
        foldExpansions = []
        foldedBlocks = []
        blockCache = [nil, nil]
        hoveredArrow = nil
        matches = []
        matchesByLine = [[:], [:]]
        currentMatch = -1
        focusLine = nil
        goalX = nil
        invalidateTextCaches()
        wrapStore.reset()
        wrapStale = true
        editCount += 1
        rebuildHunkRows()
        if let caret { setSelection(caret) }
        invalidate(.everything)
        container?.updateDocumentSize()
    }

    /// The text is drawn again, its colours having changed.
    func invalidateText() { invalidate(.everything) }

    /// The side of two texts under a point of the canvas, for a file dropped there.
    func textSide(at point: CGPoint) -> Side? { editsBothSides && bounds.contains(point) ? pane(at: point) : nil }

    /// Where a side's text and its line numbers are, in the canvas's coordinates.
    func sideRect(_ side: Side) -> CGRect { bandRect(side) }

    /// What an empty side of two texts is for, said on its first line.
    private func updatePlaceholders(_ doc: DiffDocument) {
        guard editsBothSides || placeholdersShown.contains(true) else { return }
        for (pane, layer) in zip(panes, placeholders) {
            layer.isHidden = placeholder == nil || !editsBothSides || !doc.buffer(pane.side).isBlank
            layer.frame = CGRect(x: textInset, y: 0, width: max(0, textRect(pane.side).width - textInset * 2), height: codeFont.lineHeight)
        }
        guard editsBothSides, let placeholder else { return }
        let key = "\(placeholder)|\(codeFont.font.fontName)|\(codeFont.size)|\(theme.revision)|\(theme.isDark)|\(backingScale)|\(placeholders.map(\.bounds.width))"
        guard key != placeholderKey else { return }
        placeholderKey = key
        let color = theme.text.copy(alpha: 0.42) ?? theme.text
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: placeholder, attributes: [
            .font: codeFont.font, Self.colorKey: color, .ligature: 0,
        ]))
        for layer in placeholders {
            layer.line = line
            layer.origin = CGPoint(x: 0, y: codeFont.baseline)
            layer.contentsScale = backingScale
            layer.setNeedsDisplay()
        }
    }

    /// Which sides say what they are for now, for tests.
    var placeholdersShown: [Bool] { placeholders.map { !$0.isHidden } }

    // MARK: Caret

    /// The caret: at the moving end of the selection in the side being edited, while the keyboard is here and
    /// the text can be edited. It blinks on the compositor, so a blinking caret costs the app nothing.
    private func updateCaret() {
        let side = editSide
        guard let editor, let doc = document, case .text = doc.content, let sel = selection,
              mode != .sideBySide || sel.pane == side, let src = source(pane: side, row: sel.head.row), src.side == side,
              let window, window.isKeyWindow || Self.assumeKeyWindow, window.firstResponder === self else {
            caretLayer.isHidden = true
            caretLayer.removeAllAnimations()
            caretFrame = .null
            compositionUnderlines.forEach { $0.clear() }
            return
        }
        let host = panes[side.rawValue].text
        if caretLayer.superlayer !== host {
            host.addSublayer(caretLayer)
            caretFrame = .null
        }
        let shape = caretShape(line: src.line, column: sel.head.column, top: rowY(side, sel.head.row))
        let frame = shape.rect
        showCaretGlyph(shape, line: src.line)
        if frame != caretFrame || caretLayer.isHidden {
            caretFrame = frame
            caretLayer.frame = frame
            caretLayer.isHidden = false
            // Solid while it moves, blinking once it rests.
            caretLayer.removeAllAnimations()
            let blink = CAKeyframeAnimation(keyPath: "opacity")
            blink.calculationMode = .discrete
            blink.values = [1, 0]
            blink.keyTimes = [0, 0.5]
            blink.duration = 1.06
            blink.repeatCount = .infinity
            blink.beginTime = CACurrentMediaTime() + 0.55
            blink.fillMode = .backwards
            caretLayer.add(blink, forKey: "blink")
        }
        caretLayer.backgroundColor = theme.text

        // What an input method is still composing is underlined in place.
        if let marked = editor.marked {
            let row = editRow(forLine: marked.row)
            var rects: [CGRect] = []
            appendRects([marked.range], side: side, line: marked.row, row: row, pane: side, to: &rects)
            compositionUnderlines[side.other.rawValue].clear()
            compositionUnderlines[side.rawValue].set(rects.map { CGRect(x: $0.minX, y: $0.maxY - 1.5, width: $0.width, height: 1.5) }, color: theme.text)
        } else {
            compositionUnderlines.forEach { $0.clear() }
        }
    }

    /// Where the caret at `column` of `line`, in the side being edited, is drawn (#128), in its pane's text, the line's
    /// first row starting at `top`. A bar 2 wide just before the character; a block over the character, as wide as it
    /// is laid out (a wide one takes two cells), or one cell where there is none (at the end of the line, and for a
    /// tab, whose room may be wide); an underline under that cell. For a block, the character (as a range of the line,
    /// in UTF-16) and where it starts, to show it inverted.
    func caretShape(line: Int, column: Int, top: CGFloat) -> (rect: CGRect, glyph: NSRange?, glyphX: CGFloat) {
        let lh = codeFont.lineHeight
        let side = editSide
        let point = wrappedPoint(side, line, column: column)
        let x = textInset + point.x
        let y = top + point.y
        guard caretStyle != .bar else {
            return (CGRect(x: pixelRound(x - 1), y: y, width: 2, height: lh), nil, x)
        }
        let lines = document?.buffer(side).lines ?? []
        let text = line < lines.count ? Self.displayText(lines[line]) as NSString : ""
        var glyph: NSRange?
        if column < text.length {
            let range = text.rangeOfComposedCharacterSequence(at: column)
            if text.character(at: range.location) != 9 { glyph = range }
        }
        // As far as the character goes in its row, as laid out: a wide character's two cells, the last of a wrapped
        // row's included.
        var end = point.x
        if let glyph {
            let layout = ctLine(side, line)
            end = CTLineGetOffsetForStringIndex(layout, glyph.upperBound, nil)
            if let wrap, wrap.rows(side, line) > 1 {
                let sub = wrap.sub(side, line, column: column)
                end -= rowPlacement(side, line, layout, wrap.span(side, line, sub: sub), sub: sub).origin
            }
        }
        let width = end > point.x ? end - point.x : codeFont.charWidth
        let left = pixelRound(x), right = pixelRound(x + width)
        let rect = caretStyle == .underline
            ? CGRect(x: left, y: y + lh - 2, width: right - left, height: 2)
            : CGRect(x: left, y: y, width: right - left, height: lh)
        return (rect, caretStyle == .block ? glyph : nil, x)
    }

    /// The character under a block caret, in the background's colour on it; nothing on another shape.
    private func showCaretGlyph(_ shape: (rect: CGRect, glyph: NSRange?, glyphX: CGFloat), line: Int) {
        guard let range = shape.glyph, let lines = document?.buffer(editSide).lines, line < lines.count else {
            caretGlyph.isHidden = true
            caretGlyph.line = nil
            caretGlyphKey = nil
            caretGlyphText = nil
            return
        }
        let character = (Self.displayText(lines[line]) as NSString).substring(with: range)
        let origin = CGPoint(x: shape.glyphX - shape.rect.minX, y: codeFont.baseline)
        let key = "\(character)|\(origin.x)|\(shape.rect.size)|\(codeFont.font.fontName)|\(codeFont.size)|\(theme.revision)|\(theme.isDark)|\(backingScale)"
        caretGlyph.isHidden = false
        guard key != caretGlyphKey else { return }
        caretGlyphKey = key
        caretGlyphText = character
        caretGlyph.line = CTLineCreateWithAttributedString(NSAttributedString(string: character, attributes: [
            .font: codeFont.font, Self.colorKey: theme.background, .ligature: 0,
        ]))
        caretGlyph.origin = origin
        caretGlyph.frame = CGRect(origin: .zero, size: shape.rect.size)
        caretGlyph.contentsScale = backingScale
        caretGlyph.setNeedsDisplay()
    }

    /// What the block caret shows of its character, for tests: the character, and where it starts in the caret.
    var caretCharacter: (text: String, x: CGFloat)? {
        guard !caretLayer.isHidden, !caretGlyph.isHidden, let text = caretGlyphText else { return nil }
        return (text, caretGlyph.origin.x)
    }

    /// Lets a test run that the system keeps in the background show its caret anyway. Set only by the debug hooks.
    static var assumeKeyWindow = false
    /// Keeps hover states when AppKit reports the (real, elsewhere) pointer leaving. Set only by the debug hooks.
    static var keepsHoverOnExit = false

    /// Whether the caret is showing (it blinks; this says nothing of the phase). For the debug hooks.
    var isCaretShown: Bool { !caretLayer.isHidden }
    var caretRect: CGRect { caretFrame }

    // MARK: Editing support

    /// The selection as lines of the side being edited, when it is somewhere that can be edited.
    var editSelection: EditorSession.Selection? {
        guard editor != nil, let sel = selection, mode != .sideBySide || sel.pane == editSide else { return nil }
        return (linePosition(sel.anchor), linePosition(sel.head))
    }

    /// A row of the pane being edited (the right one, but for two texts) as a line of its side. In the unified view a
    /// row of removed lines stands for the start of the next line that is still there.
    func linePosition(_ position: TextPosition) -> TextPosition {
        guard let doc = document, !doc.buffer(editSide).lines.isEmpty else { return TextPosition(row: 0, column: 0) }
        guard mode == .unified else { return TextEditing.clamp(position, in: doc.buffer(editSide).lines) }
        let rows = doc.unifiedRows
        guard !rows.isEmpty else { return TextPosition(row: 0, column: 0) }
        var row = min(max(0, position.row), rows.count - 1)
        if rows[row].right >= 0 { return TextEditing.clamp(TextPosition(row: Int(rows[row].right), column: position.column), in: doc.right.lines) }
        while row < rows.count, rows[row].right < 0 { row += 1 }
        if row < rows.count { return TextPosition(row: Int(rows[row].right), column: 0) }
        let last = doc.right.lines.count - 1
        return TextPosition(row: last, column: doc.right.lines[last].utf16.count)
    }

    /// A position in the side being edited as a row of its pane.
    func rowPosition(_ position: TextPosition) -> TextPosition {
        TextPosition(row: editRow(forLine: position.row), column: position.column)
    }

    func editRow(forLine line: Int) -> Int {
        guard let doc = document, mode == .unified else { return line }
        return doc.unifiedRow(ofLine: line, side: .right)
    }

    /// Distance of a column from the start of its line in the side being edited, as laid out.
    func xOffset(line: Int, column: Int) -> CGFloat {
        CTLineGetOffsetForStringIndex(ctLine(editSide, line), column, nil)
    }

    /// The column nearest to a distance from the start of a line of the side being edited.
    func column(line: Int, atX x: CGFloat) -> Int {
        let index = CTLineGetStringIndexForPosition(ctLine(editSide, line), CGPoint(x: x, y: 0))
        let lines = document?.buffer(editSide).lines ?? []
        let length = line < lines.count ? lines[line].utf16.count : 0
        return index == kCFNotFound ? 0 : min(max(0, index), length)
    }

    /// The position in the side being edited under a point of the canvas.
    func editPosition(at point: CGPoint) -> TextPosition? {
        position(at: point, pane: editSide).map(linePosition)
    }

    /// Where part of a line of the side being edited is on screen, in the canvas's coordinates.
    func viewRect(line: Int, from: Int, to: Int) -> CGRect {
        let lh = codeFont.lineHeight
        let scroll = resolveScroll()
        let text = textRect(editSide)
        let start = wrappedPoint(editSide, line, column: from)
        let x0 = start.x, x1 = max(x0, start.x + xOffset(line: line, column: to) - xOffset(line: line, column: from))
        return CGRect(x: text.minX + textInset + x0 - scroll.x, y: editLineY(line) + start.y,
                      width: max(1, x1 - x0), height: lh)
    }

    var visibleLineCount: Int { max(1, Int(bounds.height / codeFont.lineHeight)) }

    var gutterDigits: Int { document.map { digits(max($0.left.lastNumber, $0.right.lastNumber)) } ?? 3 }

    /// How far below the top of the view a line of the side being edited is.
    private func editLineY(_ line: Int) -> CGFloat {
        let scroll = resolveScroll()
        return rowY(editSide, editRow(forLine: line)) - (editSide == .left ? scroll.left : scroll.right)
    }

    /// Runs an edit of the side being edited and redraws what it touched. `anchorLine` (a line above the edit, or
    /// its first line) stays where it is on screen: in the side-by-side view the panes are lined up through
    /// the changes, and a change growing by a line must not make the text being typed jump.
    func performEdit(anchorLine: Int, _ edit: () -> [EditorSession.Outcome]) {
        let before = editLineY(anchorLine)
        let digitsBefore = gutterDigits
        let outcomes = edit()
        guard !outcomes.isEmpty else { return }
        textDidChange(outcomes, gutterDigitsBefore: digitsBefore)
        guard mode == .sideBySide, let count = document?.buffer(editSide).lines.count, anchorLine < count else { return }
        for _ in 0..<4 {
            let after = editLineY(anchorLine)
            guard abs(after - before) >= 0.5 else { break }
            container?.scrollBy(dx: 0, dy: after - before)
        }
    }

    /// Redraws what edits of the side being edited touched, and only that: the rewritten lines' tiles, the
    /// tiles below when lines came or went, and the overlays.
    private func textDidChange(_ outcomes: [EditorSession.Outcome], gutterDigitsBefore: Int) {
        guard let doc = document, !outcomes.isEmpty else { return }
        let side = editSide, edited = panes[side.rawValue]
        var firstShifted = Int.max
        var rows = IndexSet()
        for outcome in outcomes {
            let raw = outcome.raw
            if raw.removed != raw.inserted { firstShifted = min(firstShifted, raw.start) }
            rows.insert(integersIn: raw.start..<(raw.start + raw.inserted))
            rows.insert(integersIn: outcome.recoloured)
        }
        // Laid-out lines are cached by line number: those that changed, and every one below a shift, are stale.
        let stale: (Int) -> Bool = { line in line >= firstShifted || rows.contains(line) }
        for key in Array(lineCacheNew.keys) where key & 1 == side.rawValue && stale(key >> 1) { lineCacheNew.removeValue(forKey: key) }
        for key in Array(lineCacheOld.keys) where key & 1 == side.rawValue && stale(key >> 1) { lineCacheOld.removeValue(forKey: key) }

        if foldsUnchanged, side == .right {
            // What was unfolded by hand moves with the lines around it (it is known by the right side's).
            for outcome in outcomes { foldExpansions = foldExpansions.map { Self.shift($0, by: outcome.raw) } }
        }
        // Blocks of code are found again in the new text; those folded by hand move with the lines around them.
        blockCache[side.rawValue] = nil
        if !foldedBlocks.isEmpty {
            foldedBlocks = Set(foldedBlocks.compactMap { key in
                guard key.side == side else { return key }
                var line = key.header..<(key.header + 1)
                for outcome in outcomes { line = Self.shift(line, by: outcome.raw) }
                return line.isEmpty ? nil : CodeBlock.Key(side: side, header: line.lowerBound)
            })
        }
        updateRunMark()
        if wrapsLines {
            updateWrap(after: outcomes)
            // Rows below the edit move, and side by side the lines paired with the edited ones may change height.
            panes.forEach { $0.dropTiles() }
        } else if foldsUnchanged || !foldedBlocks.isEmpty {
            // The folds follow the changes as they grow and shrink.
            wrapStore.needsLayout = true
            wrapStale = true
            panes.forEach { $0.dropTiles() }
        } else if mode == .unified || gutterDigits != gutterDigitsBefore {
            // Rows of the unified view interleave both sides and move with every hunk; a wider gutter moves everything.
            edited.dropTiles()
            if gutterDigits != gutterDigitsBefore { panes[side.other.rawValue].dropTiles() }
        } else {
            let tileRows = Self.tileRows
            var tiles = Set(rows.map { $0 / tileRows })
            if firstShifted != Int.max {
                let from = firstShifted / tileRows
                tiles.formUnion(edited.textTiles.keys.map(\.index).filter { $0 >= from })
                for (index, tile) in edited.gutterTiles where index >= from {
                    tile.removeFromSuperlayer()
                    edited.gutterTiles.removeValue(forKey: index)
                }
                for index in edited.contentWidths.keys where index >= from { edited.contentWidths.removeValue(forKey: index) }
            }
            for (key, tile) in edited.textTiles where tiles.contains(key.index) {
                tile.removeFromSuperlayer()
                edited.textTiles.removeValue(forKey: key)
            }
            for index in tiles { edited.contentWidths.removeValue(forKey: index) }
        }
        // Search hits and a "go to line" tint describe the text as it was.
        if !matchesByLine[side.rawValue].isEmpty || !matches.isEmpty {
            matches = []
            matchesByLine = [[:], [:]]
            currentMatch = -1
        }
        if focusLine != nil { focusLine = nil }
        if let focused = focusedHunk, focused >= doc.hunks.count { focusedHunk = nil }
        if var mapped = annotations {
            // Changed lines are not committed any more; the rest keep their commit (the next save blames again).
            // A line break typed at the start of a line moves that line down without changing it.
            for outcome in outcomes { mapped.apply(outcome.change) }
            annotations = mapped
        }
        if side == .right, !lineMarks.isEmpty { lineMarks = LineMark.follow(lineMarks, outcomes.map(\.change), in: doc.right.lines) }
        editCount += 1
        rebuildHunkRows()
        invalidate([.decor, .selection, .scroll])
        partner?.mergeChanged()
        container?.updateDocumentSize()
    }

    /// The changes of a file in three panes, or what was decided about its conflicts, are others than before: the bands,
    /// the ribbons and the buttons follow.
    func mergeChanged() {
        rebuildHunkRows()
        invalidate([.decor, .selection, .scroll])
        partner?.mergeChanged()
    }

    /// A range of lines of a side, after an edit of them.
    static func shift(_ range: Range<Int>, by edit: LineEdit) -> Range<Int> {
        let end = edit.start + edit.removed
        func map(_ line: Int, upper: Bool) -> Int {
            if line <= edit.start { return line }
            if line >= end { return line + edit.delta }
            return upper ? edit.start + edit.inserted : edit.start
        }
        let lower = map(range.lowerBound, upper: false)
        return lower..<max(lower, map(range.upperBound, upper: true))
    }

    /// The line of the side being edited `delta` lines up or down from `line`, passing over folded lines; like
    /// `line + delta` (it may be past either end) when nothing is folded. A fold that runs to either end of the
    /// file stops it at the last line before.
    func lineStepping(from line: Int, by delta: Int) -> Int {
        guard let wrap, !wrap.folds.isEmpty, let doc = document else { return line + delta }
        var line = line, steps = delta
        let side = editSide
        let last = doc.buffer(side).lines.count - 1
        while steps != 0 {
            let step = steps > 0 ? 1 : -1
            var next = line + step
            // Side by side, where alone the left side can be edited, a pane's rows are its side's lines.
            let folded = side == .left ? wrap.fold(side, row: next).map { wrap.folds[$0].rows[side.rawValue] }
                                       : wrap.fold(rightLine: next).map { wrap.folds[$0].lines }
            if let folded {
                next = step > 0 ? folded.upperBound : folded.lowerBound - 1
                if next < 0 || next > last { return line }
            }
            line = next
            steps -= step
            if line < 0 || line > last { return line + steps }
        }
        return line
    }

    /// Finds again where the lines that edits rewrote break; the rest keep theirs.
    private func updateWrap(after outcomes: [EditorSession.Outcome]) {
        guard let doc = document else { return }
        let side = editSide
        let width = wrapStore.widths[side.rawValue]
        // Several edits at once each count lines as they were before the next: those are found again in full.
        if width > 0, outcomes.count == 1 {
            var breaks = wrapStore.breaks[side.rawValue]
            for outcome in outcomes {
                let raw = outcome.raw
                guard raw.start + raw.removed <= breaks.count, raw.start + raw.inserted <= doc.buffer(side).lines.count else {
                    breaks = []
                    break
                }
                breaks.replaceSubrange(raw.start..<(raw.start + raw.removed),
                                       with: (raw.start..<(raw.start + raw.inserted)).map { lineBreaks(side, $0, width: width) })
            }
            // Anything that does not add up is found again in full.
            wrapStore.breaks[side.rawValue] = breaks
        } else {
            wrapStore.breaks[side.rawValue] = []
        }
        wrapStore.needsLayout = true
        wrapStale = true
    }

    /// New hunks for the text on screen (the real diff, back from git): the line with the caret, or the
    /// top line, stays where it is on screen while the two sides line up again around it.
    func hunksDidChange(_ change: () -> Void) {
        guard let doc = document else { change(); return }
        let lh = codeFont.lineHeight
        let caret = editSelection
        let top = editSide == .left ? resolveScroll().left : resolveScroll().right
        let anchorLine = caret?.head.row ?? max(0, rowAt(editSide, y: top + lh / 2))
        let before = editLineY(anchorLine)
        change()
        if let focused = focusedHunk, focused >= doc.hunks.count { focusedHunk = nil }
        rebuildHunkRows()
        if mode == .unified { panes[1].dropTiles() }
        if wrapsLines || foldsUnchanged || !foldedBlocks.isEmpty {
            // Lines pair up differently around the new changes, and the rows move with them.
            wrapStore.needsLayout = true
            wrapStale = true
            panes.forEach { $0.dropTiles() }
        }
        if let caret { selection = TextSelection(pane: editSide, anchor: rowPosition(caret.anchor), head: rowPosition(caret.head)) }
        invalidate([.decor, .selection, .scroll])
        partner?.mergeChanged()
        container?.updateDocumentSize()
        for _ in 0..<4 {
            let after = editLineY(anchorLine)
            guard abs(after - before) >= 0.5 else { break }
            container?.scrollBy(dx: 0, dy: after - before)
        }
    }

    /// Scrolls just enough to bring the caret into view, with a little room around it.
    func revealCaret() {
        let side = editSide
        guard let container, let sel = selection, editor != nil, mode != .sideBySide || sel.pane == side else { return }
        let lh = codeFont.lineHeight
        let margin = codeFont.charWidth * 4
        let width = textRect(side).width
        for _ in 0..<4 {
            let scroll = resolveScroll()
            let line = linePosition(sel.head)
            let y = rowY(side, sel.head.row) + wrappedPoint(side, line.row, column: line.column).y - (side == .left ? scroll.left : scroll.right)
            var dy: CGFloat = 0
            if y < lh * 0.5 {
                dy = y - lh * 0.5
            } else if y + lh * 1.5 > bounds.height {
                dy = y + lh * 1.5 - bounds.height
            }
            var dx: CGFloat = 0
            let x = textInset + xOffset(line: line.row, column: line.column) - scroll.x
            if wrapsLines {
                // Nothing scrolls sideways.
            } else if x < margin, scroll.x > 0 {
                dx = max(-scroll.x, x - margin)
            } else if x > width - margin {
                dx = x - (width - margin)
            }
            guard abs(dy) >= 0.5 || abs(dx) >= 0.5 else { break }
            container.scrollBy(dx: dx, dy: dy)
        }
    }

    /// Rectangles covering `ranges` of a line, in the text layer's coordinates.
    private func appendRects(_ ranges: [Range<Int>], side: Side, line: Int, row: Int, pane: Side, to rects: inout [CGRect]) {
        guard !ranges.isEmpty else { return }
        let lh = codeFont.lineHeight
        let layout = ctLine(side, line)
        let top = rowY(pane, row)
        guard let wrap, wrap.rows(side, line) > 1 else {
            for r in ranges {
                let x0 = CTLineGetOffsetForStringIndex(layout, r.lowerBound, nil)
                let x1 = CTLineGetOffsetForStringIndex(layout, r.upperBound, nil)
                guard x1 > x0 else { continue }
                rects.append(CGRect(x: textInset + x0, y: top + 1, width: x1 - x0, height: lh - 2))
            }
            return
        }
        // A range across a break gets a rectangle on each visual row it reaches.
        for sub in 0..<wrap.rows(side, line) {
            let span = wrap.span(side, line, sub: sub)
            let row = rowPlacement(side, line, layout, span, sub: sub)
            for r in ranges {
                let a = max(r.lowerBound, span.lowerBound), b = min(r.upperBound, span.upperBound)
                guard a < b else { continue }
                let x0 = max(row.start, CTLineGetOffsetForStringIndex(layout, a, nil) - row.origin)
                let x1 = CTLineGetOffsetForStringIndex(layout, b, nil) - row.origin
                guard x1 > x0 else { continue }
                rects.append(CGRect(x: textInset + x0, y: top + CGFloat(sub) * lh + 1, width: x1 - x0, height: lh - 2))
            }
        }
    }

    /// Change bands, word-level highlights, search hits and focus markers for a window of rows.
    private func rebuildDecor(_ pane: Pane, _ doc: DiffDocument, rows: Range<Int>) {
        let lh = codeFont.lineHeight
        let bandWidth = pane.band.bounds.width
        // By `ThreeWayText.Look`, whose first three are the kinds of change any comparison has.
        let looks = ThreeWayText.Look.allCases
        var lines = [[CGRect]](repeating: [], count: looks.count)
        var marks = lines, words = lines
        var bars: [[CGRect]] = [[], []]
        var excluded: [CGRect] = []
        let ticks = commitTicks
        var lineColors = merge == nil ? Self.kinds.map { theme.line($0) } : looks.map { theme.line($0) }
        let markColors = merge == nil ? Self.kinds.map { theme.mark($0) } : looks.map { theme.mark($0) }
        var wordColors = merge == nil ? Self.kinds.map { theme.word($0) } : looks.map { theme.word($0) }
        var barColors = [theme.accent, theme.removedMark]

        // Folded rows show nothing of their own: a fold's bar stands in for them, in the colour of a change it hides.
        let layout = wrap
        switch mode {
        case .sideBySide:
            let side = pane.side
            if let merge, side == merge.resultPane {
                // The result shows the changes of both sides; which words changed, the sides' own texts do.
                for band in merge.text.bands where band.rows.upperBound >= rows.lowerBound && band.rows.lowerBound <= rows.upperBound {
                    let k = band.look.rawValue
                    if band.rows.isEmpty {
                        marks[k].append(CGRect(x: 0, y: rowY(side, band.rows.lowerBound) - 1, width: bandWidth, height: 2))
                        continue
                    }
                    let shown = band.rows.clamped(to: rows)
                    guard !shown.isEmpty else { continue }
                    let top = rowY(side, shown.lowerBound)
                    lines[k].append(CGRect(x: 0, y: top, width: bandWidth, height: rowY(side, shown.upperBound) - top))
                }
                break
            }
            var index = firstHunk(doc, side: side, endingAtOrAfter: rows.lowerBound)
            while index < doc.hunks.count {
                let hunk = doc.hunks[index]
                let start = side == .left ? hunk.leftStart : hunk.rightStart
                let n = side == .left ? hunk.leftCount : hunk.rightCount
                if start > rows.upperBound { break }
                let k = lookIndex(index, hunk)
                if n == 0 {
                    if !hidesBoundary(layout, side, start) {
                        marks[k].append(CGRect(x: 0, y: rowY(side, start) - 1, width: bandWidth, height: 2))
                    }
                } else {
                    // Clipped to the window so a huge hunk never makes a huge layer.
                    let a = max(start, rows.lowerBound), b = min(start + n, rows.upperBound)
                    if a < b {
                        let y = rowY(side, a), height = rowY(side, b) - y
                        for run in shownRuns(layout, side, a..<b) {
                            let top = rowY(side, run.lowerBound)
                            lines[k].append(CGRect(x: 0, y: top, width: bandWidth, height: rowY(side, run.upperBound) - top))
                            if let ticks {
                                appendExcluded(ticks, side: side, lines: run, row: run.lowerBound, pane: side, width: bandWidth, to: &excluded)
                            }
                        }
                        if focusedHunk == index {
                            bars[0].append(CGRect(x: side == .left ? bandWidth - 2.5 : 0, y: y, width: 2.5, height: height))
                            barColors[0] = theme.mark(hunk.kind)
                        }
                        let inline = side == .left ? hunk.leftInline : hunk.rightInline
                        // `inline` may be empty or shorter than the hunk.
                        var line = a
                        let inlineEnd = min(b, start + inline.count)
                        while line < inlineEnd {
                            // A line that stays out of the commit is pale, without the words that changed in it.
                            if ticks?.isExcluded(side, line) != true, layout?.isFolded(side, row: line) != true {
                                appendRects(inline[line - start], side: side, line: line, row: line, pane: side, to: &words[k])
                            }
                            line += 1
                        }
                    }
                }
                index += 1
            }

        case .unified:
            lineColors = [theme.added, theme.removedLine, theme.removedLine]
            wordColors = [theme.addedWord, theme.removedWord, theme.removedWord]
            barColors[0] = theme.addedMark
            let data = doc.unifiedRows
            let end = min(rows.upperBound, data.count)
            var row = rows.lowerBound
            while row < end {
                let first = data[row]
                guard first.kind != .context else { row += 1; continue }
                var next = row + 1
                while next < end, data[next].kind == first.kind, data[next].hunk == first.hunk { next += 1 }
                let group = first.kind == .added ? 0 : 1
                let rowTop = rowY(.right, row)
                let rect = CGRect(x: 0, y: rowTop, width: bandWidth, height: rowY(.right, next) - rowTop)
                for run in shownRuns(layout, .right, row..<next) {
                    let top = rowY(.right, run.lowerBound)
                    lines[group].append(CGRect(x: 0, y: top, width: bandWidth, height: rowY(.right, run.upperBound) - top))
                    if let ticks {
                        let side: Side = first.kind == .added ? .right : .left
                        let firstLine = Int(side == .left ? data[run.lowerBound].left : data[run.lowerBound].right)
                        appendExcluded(ticks, side: side, lines: firstLine..<(firstLine + run.count), row: run.lowerBound, pane: .right,
                                       width: bandWidth, to: &excluded)
                    }
                }
                if let focused = focusedHunk, Int(first.hunk) == focused {
                    bars[group].append(CGRect(x: 0, y: rect.minY, width: 2.5, height: rect.height))
                }
                if first.hunk >= 0, Int(first.hunk) < doc.hunks.count {
                    let hunk = doc.hunks[Int(first.hunk)]
                    for i in row..<next where layout?.isFolded(.right, row: i) != true {
                        if first.kind == .removed {
                            let line = Int(data[i].left), offset = line - hunk.leftStart
                            if offset >= 0, offset < hunk.leftInline.count, ticks?.isExcluded(.left, line) != true {
                                appendRects(hunk.leftInline[offset], side: .left, line: line, row: i, pane: .right, to: &words[1])
                            }
                        } else {
                            let line = Int(data[i].right), offset = line - hunk.rightStart
                            if offset >= 0, offset < hunk.rightInline.count, ticks?.isExcluded(.right, line) != true {
                                appendRects(hunk.rightInline[offset], side: .right, line: line, row: i, pane: .right, to: &words[0])
                            }
                        }
                    }
                }
                row = next
            }

        case .single:
            break
        }

        var foldBars: [CGRect] = [], hoveredBar: [CGRect] = []
        var changeBars = [[CGRect]](repeating: [], count: 3)
        if let layout {
            for (index, fold) in layout.folds.enumerated() {
                let folded = fold.rows[pane.side.rawValue]
                guard !folded.isEmpty, folded.lowerBound >= rows.lowerBound else { continue }
                guard folded.lowerBound < rows.upperBound else { break }
                let rect = CGRect(x: 0, y: rowY(pane.side, folded.lowerBound), width: bandWidth, height: lh)
                if let change = fold.change { changeBars[kindIndex(change)].append(rect) }
                if index == hoveredFold { hoveredBar.append(rect) } else if fold.change == nil { foldBars.append(rect) }
            }
        }

        var hits: [CGRect] = [], current: [CGRect] = []
        if !matchesByLine[0].isEmpty || !matchesByLine[1].isEmpty {
            let active = currentMatch >= 0 && currentMatch < matches.count ? matches[currentMatch] : nil
            for row in rows where hits.count < 2000 {
                guard layout?.isFolded(pane.side, row: row) != true, let src = source(pane: pane.side, row: row),
                      let ranges = matchesByLine[src.side.rawValue][src.line] else { continue }
                appendRects(ranges, side: src.side, line: src.line, row: row, pane: pane.side, to: &hits)
                if let active, active.side == src.side, active.line == src.line {
                    appendRects([active.range], side: src.side, line: src.line, row: row, pane: pane.side, to: &current)
                }
            }
        }

        var focusRow: Int?
        if let focus = focusLine {
            switch mode {
            case .sideBySide: if focus.side == pane.side { focusRow = focus.line }
            case .unified: focusRow = doc.unifiedRow(ofLine: focus.line, side: focus.side)
            case .single: if focus.side == .right { focusRow = focus.line }
            }
        }
        if let focusRow, layout?.isFolded(pane.side, row: focusRow) != true {
            let text = textRect(pane.side)
            pane.focus.isHidden = false
            pane.focus.backgroundColor = theme.focusLine
            let focusTop = rowY(pane.side, focusRow)
            pane.focus.frame = CGRect(x: text.minX - bandRect(pane.side).minX, y: focusTop, width: text.width,
                                      height: wrap == nil ? lh : rowY(pane.side, focusRow + 1) - focusTop)
        } else {
            pane.focus.isHidden = true
        }

        for k in looks.indices {
            guard k < lineColors.count else {
                [pane.lines[k], pane.marks[k], pane.words[k]].forEach { $0.clear() }
                continue
            }
            pane.lines[k].set(lines[k], color: lineColors[k])
            pane.marks[k].set(marks[k], color: markColors[k])
            pane.words[k].set(words[k], color: wordColors[k], radius: 2.5)
        }
        for k in 0..<2 { pane.bars[k].set(bars[k], color: barColors[k]) }
        pane.excluded.set(excluded, color: theme.background.copy(alpha: 0.62) ?? theme.background)
        pane.hits.set(hits, color: theme.searchMatch, radius: 2.5)
        pane.currentHit.set(current, color: theme.searchCurrent, radius: 2.5)
        pane.foldBars.set(foldBars, color: theme.text.copy(alpha: theme.isDark ? 0.07 : 0.05) ?? theme.separator)
        pane.hoveredFoldBar.set(hoveredBar, color: theme.text.copy(alpha: theme.isDark ? 0.14 : 0.1) ?? theme.separator)
        for k in 0..<3 { pane.changeBars[k].set(changeBars[k], color: theme.line(Self.kinds[k])) }
        updateArrows(pane, rows: rows, layout: layout)
        updateRunMark(pane, layout: layout)
        updateLineMarks(pane, rows: rows, layout: layout)
    }

    /// The numbers of marked lines stand on a patch in the marks' colour (#221).
    private func updateLineMarks(_ pane: Pane, rows: Range<Int>, layout: WrapLayout?) {
        guard pane.side == .right, !lineMarks.isEmpty else { return pane.lineMarks.clear() }
        let width = mode == .unified ? unifiedNumberWidth : numbersWidth - 8
        let x = annotationWidth + (mode == .unified ? unifiedNumberWidth + 1 : 2)
        let patches: [CGRect] = lineMarks.compactMap { mark in
            guard let mark else { return nil }
            let row = editRow(forLine: mark.line)
            guard rows.contains(row), layout?.isFolded(.right, row: row) != true else { return nil }
            return CGRect(x: x, y: rowY(.right, row) + 1, width: width, height: codeFont.lineHeight - 2)
        }
        pane.lineMarks.set(patches, color: theme.lineMark, radius: 3)
    }

    /// The runs of `rows` a pane shows lines of: all of them, less those folded away (bars and all).
    private func shownRuns(_ layout: WrapLayout?, _ pane: Side, _ rows: Range<Int>) -> [Range<Int>] {
        guard let layout, !layout.folds.isEmpty, !rows.isEmpty else { return [rows] }
        var runs: [Range<Int>] = []
        var row = rows.lowerBound
        while row < rows.upperBound {
            if let index = layout.fold(pane, row: row) {
                row = layout.folds[index].rows[mode == .sideBySide ? pane.rawValue : 1].upperBound
                continue
            }
            var end = row + 1
            while end < rows.upperBound, !layout.isFolded(pane, row: end) { end += 1 }
            runs.append(row..<end)
            row = end
        }
        return runs
    }

    /// Whether all of a change is folded away, on both sides of a comparison (inside a folded block of code, #114).
    private func isFoldedAway(_ index: Int, _ layout: WrapLayout?) -> Bool {
        guard let layout, !layout.folds.isEmpty, let doc = document, doc.hunks.indices.contains(index) else { return false }
        func hidden(_ pane: Side, _ start: Int, _ count: Int) -> Bool {
            guard count > 0 else { return hidesBoundary(layout, pane, start) }
            guard let fold = layout.fold(pane, row: start) else { return false }
            return layout.folds[fold].rows[mode == .sideBySide ? pane.rawValue : 1].contains(start + count - 1)
        }
        let hunk = doc.hunks[index]
        switch mode {
        case .sideBySide: return hidden(.left, hunk.leftStart, hunk.leftCount) && hidden(.right, hunk.rightStart, hunk.rightCount)
        case .unified: return hidden(.right, hunkRow(index), hunk.leftCount + hunk.rightCount)
        case .single: return false
        }
    }

    /// Whether the edge above a row is folded away: inside a fold, below its first row.
    private func hidesBoundary(_ layout: WrapLayout?, _ pane: Side, _ row: Int) -> Bool {
        guard let layout, let index = layout.fold(pane, row: row) else { return false }
        return layout.folds[index].rows[mode == .sideBySide ? pane.rawValue : 1].lowerBound < row
    }

    // MARK: Folding code (#114)

    /// A side's blocks of code, found once for its text as it is.
    private func codeBlocks(_ side: Side) -> [CodeBlock] {
        if let cached = blockCache[side.rawValue] { return cached }
        // Where only some of the lines are here (#206), a block's end may be among the others.
        guard let doc = document, case .text = doc.content, merge == nil, doc.buffer(side).numbers == nil else { return [] }
        let blocks = CodeBlock.find(doc.buffer(side).lines)
        blockCache[side.rawValue] = blocks
        return blocks
    }

    /// The blocks of code a row of a pane starts: the block of the line it shows, and in the unified view, for a line
    /// both sides have, the left side's too (folded side by side, say). The first is the one its arrow folds.
    private func blockKeys(pane: Side, row: Int) -> [CodeBlock.Key] {
        guard let doc = document, row >= 0 else { return [] }
        var keys: [CodeBlock.Key] = []
        func add(_ side: Side, _ line: Int) {
            guard line >= 0, CodeBlock.block(startingAt: line, in: codeBlocks(side)) != nil else { return }
            keys.append(CodeBlock.Key(side: side, header: line))
        }
        switch mode {
        case .sideBySide: add(pane, row)
        case .single: add(.right, row)
        case .unified:
            guard row < doc.unifiedRows.count else { return [] }
            let r = doc.unifiedRows[row]
            switch r.kind {
            case .removed: add(.left, Int(r.left))
            case .added: add(.right, Int(r.right))
            case .context:
                add(.right, Int(r.right))
                add(.left, Int(r.left))
            }
        }
        return keys
    }

    /// The arrows beside the line numbers: on the first line of every folded block, pointing at the bar, and on every
    /// block's while the pointer is over the pane's gutter.
    private func updateArrows(_ pane: Pane, rows: Range<Int>, layout: WrapLayout?) {
        let side = pane.side
        let showsOpen = gutterHover == side
        guard showsOpen || !foldedBlocks.isEmpty else {
            [pane.openArrows, pane.shutArrows, pane.hotArrow].forEach { $0.path = nil }
            return
        }
        let lh = codeFont.lineHeight, r: CGFloat = 3.5
        let x = pixelRound(arrowX(side) - bandRect(side).minX)
        let open = CGMutablePath(), shut = CGMutablePath(), hot = CGMutablePath()
        for row in shownRuns(layout, side, rows).joined() {
            let keys = blockKeys(pane: side, row: row)
            guard !keys.isEmpty else { continue }
            let folded = keys.contains(where: foldedBlocks.contains) || hiddenByBlocks(pane: side, row: row, layout: layout)
            guard folded || showsOpen else { continue }
            let y = rowY(side, row) + lh / 2
            let path = hoveredArrow == ArrowSpot(pane: side, row: row) ? hot : folded ? shut : open
            if folded {
                // ›: there is more, folded away below.
                path.move(to: CGPoint(x: x - r / 2, y: y - r))
                path.addLine(to: CGPoint(x: x + r / 2, y: y))
                path.addLine(to: CGPoint(x: x - r / 2, y: y + r))
            } else {
                path.move(to: CGPoint(x: x - r, y: y - r / 2))
                path.addLine(to: CGPoint(x: x, y: y + r / 2))
                path.addLine(to: CGPoint(x: x + r, y: y - r / 2))
            }
        }
        let scale = backingScale
        for (layer, path, color) in [(pane.openArrows, open, theme.gutterText), (pane.shutArrows, shut, theme.gutterTextStrong),
                                     (pane.hotArrow, hot, theme.text)] {
            layer.contentsScale = scale
            layer.strokeColor = color
            layer.path = path.isEmpty ? nil : path
        }
    }

    /// The fold arrow under a point, if there is one there.
    private func arrowHit(at point: CGPoint) -> ArrowSpot? {
        guard let doc = document, case .text = doc.content, point.y >= 0, point.y < bounds.height,
              point.x >= 0, point.x < bounds.width - edgeWidth else { return nil }
        let pane = pane(at: point)
        // The arrow's column, from the code to nearly the numbers.
        let x = arrowX(pane)
        let reach = mode == .sideBySide && pane == .left ? (x - 6)...(x + 8) : (x - 8)...(x + 6)
        guard reach.contains(point.x) else { return nil }
        let top = pane == .left ? resolveScroll().left : resolveScroll().right
        let row = rowAt(pane, y: point.y + top)
        guard row >= 0, row < paneRowCount(pane), wrap?.isFolded(pane, row: row) != true,
              point.y + top < rowY(pane, row) + codeFont.lineHeight, !blockKeys(pane: pane, row: row).isEmpty else { return nil }
        return ArrowSpot(pane: pane, row: row)
    }

    // MARK: Running a script (#121)

    /// Whether ▶ shows, asked again when the file or its first line changes. The text moves over to make room for it.
    private func updateRunMark() {
        var shows = false
        if let runnablePath, let doc = document, case .text = doc.content {
            shows = ScriptCommand.isScript(path: runnablePath, firstLine: doc.right.lines.first ?? "")
        }
        guard shows != showsRun else { return }
        showsRun = shows
        panes[1].dropGutterTiles()
        wrapStale = true
        container?.updateDocumentSize()
        invalidate(.everything)
    }

    /// Where ▶ is, in the canvas's coordinates: between the first line's number and where its fold arrow would be. Nil
    /// while that line is folded away or there is no ▶.
    var runRect: CGRect? {
        guard showsRun else { return nil }
        let row = editRow(forLine: 0), lh = codeFont.lineHeight
        guard wrap?.isFolded(.right, row: row) != true else { return nil }
        let y = rowY(.right, row) - resolveScroll().right
        return CGRect(x: textRect(.right).minX - 31, y: y, width: 16, height: lh)
    }

    private func runHit(at point: CGPoint) -> Bool {
        guard bounds.contains(point), let rect = runRect else { return false }
        return rect.contains(point)
    }

    private func updateRunMark(_ pane: Pane, layout: WrapLayout?) {
        guard showsRun, pane.side == .right, layout?.isFolded(.right, row: editRow(forLine: 0)) != true else {
            [pane.runLight, pane.runMark].forEach { $0.path = nil }
            return
        }
        let side = min(16, codeFont.lineHeight), r: CGFloat = 4
        let center = CGPoint(x: pixelRound(textRect(.right).minX - 23 - bandRect(.right).minX),
                             y: rowY(.right, editRow(forLine: 0)) + codeFont.lineHeight / 2)
        let mark = CGMutablePath()
        mark.move(to: CGPoint(x: center.x - r + 1, y: center.y - r - 0.5))
        mark.addLine(to: CGPoint(x: center.x + r, y: center.y))
        mark.addLine(to: CGPoint(x: center.x - r + 1, y: center.y + r + 0.5))
        mark.closeSubpath()
        pane.runMark.contentsScale = backingScale
        pane.runMark.fillColor = theme.addedMark
        pane.runMark.path = mark
        pane.runLight.contentsScale = backingScale
        pane.runLight.fillColor = theme.text.copy(alpha: 0.14)
        pane.runLight.path = hoveredRun ? CGPath(roundedRect: CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side),
                                                 cornerWidth: 4, cornerHeight: 4, transform: nil) : nil
    }

    /// The pane whose gutter (its numbers, the Annotate column, the fold arrows) is under a point.
    private func gutterPane(at point: CGPoint) -> Side? {
        guard let doc = document, case .text = doc.content, point.y >= 0, point.y < bounds.height else { return nil }
        let pane = pane(at: point)
        let span = gutterSpan(pane)
        let x = point.x - bandRect(pane).minX
        return x >= span.x && x < span.x + span.width ? pane : nil
    }

    /// Whether the code under a row folds away with a block folded beside it (side by side, the other side's) while
    /// the row's own block is open: its arrow shows it folded all the same, and opens what hides it.
    private func hiddenByBlocks(pane: Side, row: Int, layout: WrapLayout?) -> Bool {
        guard let layout, let index = layout.fold(pane, row: row + 1) else { return false }
        return layout.folds[index].holdsBlocks
    }

    /// Folds the block a row starts, or unfolds it when it is folded.
    func toggleBlock(at row: Int, pane: Side) {
        let keys = blockKeys(pane: pane, row: row)
        guard let first = keys.first else { return }
        if keys.contains(where: foldedBlocks.contains) {
            keys.forEach { foldedBlocks.remove($0) }
            foldsChanged()
        } else if hiddenByBlocks(pane: pane, row: row, layout: wrap) {
            reveal(row: row + 1, pane: pane)
        } else {
            fold([first])
        }
    }

    /// Folds blocks of code. A caret they would hide goes to the end of the line before the fold, as the IDE's does
    /// (first, or laying the folds out would open them again around it).
    private func fold(_ keys: Set<CodeBlock.Key>) {
        let added = keys.subtracting(foldedBlocks)
        guard !added.isEmpty, let doc = document else { return }
        // What is being typed goes in first: it may change the text, and with it the blocks.
        commitComposition()
        foldedBlocks.formUnion(added)
        if let sel = selection {
            let p = mode == .sideBySide ? sel.pane.rawValue : 1
            if let rows = wantedFolds(doc).first(where: { $0.rows[p].contains(sel.head.row) })?.rows[p] {
                editor?.closeGroup()
                goalX = nil
                if rows.lowerBound > 0 {
                    let row = rows.lowerBound - 1
                    let end = TextPosition(row: row, column: rowText(pane: sel.pane, row: row).length)
                    selection = TextSelection(pane: sel.pane, anchor: end, head: end)
                } else if rows.upperBound < paneRowCount(sel.pane) {
                    let start = TextPosition(row: rows.upperBound, column: 0)
                    selection = TextSelection(pane: sel.pane, anchor: start, head: start)
                } else {
                    selection = nil
                }
            }
        }
        foldsChanged()
    }

    /// Where the arrow is for the block that starts on a line of a side, in the canvas's coordinates, while that line
    /// is in view (for the debug hooks and tests).
    func arrowPoint(line: Int, side: Side) -> CGPoint? {
        guard let doc = document else { return nil }
        let pane: Side = mode == .sideBySide ? side : .right
        let row = mode == .unified ? doc.unifiedRow(ofLine: line, side: side) : line
        guard !blockKeys(pane: pane, row: row).isEmpty, wrap?.isFolded(pane, row: row) != true else { return nil }
        let top = pane == .left ? resolveScroll().left : resolveScroll().right
        let y = rowY(pane, row) - top + codeFont.lineHeight / 2
        return y >= 0 && y < bounds.height ? CGPoint(x: arrowX(pane), y: y) : nil
    }

    /// Whether blocks of code can fold here: the document is text.
    var canFoldCode: Bool {
        guard let doc = document, case .text = doc.content else { return false }
        return true
    }

    /// Folds the innermost block around the caret that is still open (⌘-); again, the one around that.
    func foldBlockAtCaret() {
        guard let sel = selection, let src = source(pane: sel.pane, row: sel.head.row) else { return }
        let folded = foldedBlocks
        guard let block = CodeBlock.innermost(at: src.line, in: codeBlocks(src.side), where: {
            !folded.contains(CodeBlock.Key(side: src.side, header: $0.header))
        }) else { return }
        fold([CodeBlock.Key(side: src.side, header: block.header)])
    }

    /// Unfolds the block that starts on the caret's line (⌘=), or else the fold right after that line.
    func unfoldBlockAtCaret() {
        guard let sel = selection else { return }
        let keys = blockKeys(pane: sel.pane, row: sel.head.row).filter(foldedBlocks.contains)
        if !keys.isEmpty {
            keys.forEach { foldedBlocks.remove($0) }
            foldsChanged()
        } else if let index = wrap?.foldBar(sel.pane, row: sel.head.row + 1) {
            unfold(index)
        }
    }

    /// Folds every block of code (⇧⌘-), on both sides of a comparison.
    func foldAllBlocks() {
        let sides: [Side] = mode == .single ? [.right] : [.left, .right]
        fold(Set(sides.flatMap { side in codeBlocks(side).map { CodeBlock.Key(side: side, header: $0.header) } }))
    }

    /// Unfolds every block of code folded by hand (⇧⌘=); unchanged code folded away stays folded.
    func unfoldAllBlocks() {
        guard !foldedBlocks.isEmpty else { return }
        foldedBlocks = []
        foldsChanged()
    }

    /// Rectangles over the lines of `lines` (shown from `row` on) that stay out of the commit, one per run of them.
    private func appendExcluded(_ ticks: CommitTicks, side: Side, lines: Range<Int>, row: Int, pane: Side, width: CGFloat,
                                to rects: inout [CGRect]) {
        func add(_ run: Range<Int>) {
            let top = rowY(pane, row + run.lowerBound - lines.lowerBound)
            rects.append(CGRect(x: 0, y: top, width: width, height: rowY(pane, row + run.upperBound - lines.lowerBound) - top))
        }
        guard ticks.included else { add(lines); return }
        let out = side == .left ? ticks.removed : ticks.added
        guard !out.isEmpty else { return }
        var start: Int?
        for line in lines {
            if out.contains(line) {
                if start == nil { start = line }
            } else if let first = start {
                add(first..<line)
                start = nil
            }
        }
        if let first = start { add(first..<lines.upperBound) }
    }

    private func rebuildSelection(_ pane: Pane, rows: Range<Int>) {
        var rects: [CGRect] = []
        if let sel = selection, !sel.isEmpty, mode != .sideBySide || sel.pane == pane.side, !rows.isEmpty {
            let lower = sel.lower, upper = sel.upper
            let lh = codeFont.lineHeight
            let first = max(rows.lowerBound, lower.row), last = min(rows.upperBound - 1, upper.row)
            if first <= last {
                let wrap = self.wrap
                for row in first...last {
                    guard wrap?.isFolded(pane.side, row: row) != true, let src = source(pane: pane.side, row: row) else { continue }
                    let layout = ctLine(src.side, src.line)
                    if let wrap, wrap.rows(src.side, src.line) > 1 {
                        appendWrappedSelection(wrap, src, row: row, pane: pane.side, from: row == lower.row ? lower.column : 0,
                                               to: row == upper.row ? upper.column : nil, to: &rects)
                        continue
                    }
                    let x0 = row == lower.row ? CTLineGetOffsetForStringIndex(layout, lower.column, nil) : 0
                    var x1: CGFloat
                    if row == upper.row {
                        x1 = CTLineGetOffsetForStringIndex(layout, upper.column, nil)
                    } else {
                        // Reaches one cell past the end, standing in for the line break.
                        x1 = CGFloat(CTLineGetTypographicBounds(layout, nil, nil, nil)) + codeFont.charWidth
                    }
                    x1 = max(x1, x0)
                    rects.append(CGRect(x: textInset + x0, y: rowY(pane.side, row), width: x1 - x0, height: lh))
                }
            }
        }
        pane.selection.set(rects, color: theme.selection)
    }

    /// The selected part of a wrapped line, from column `from` to `to` (nil: on through the line break), one
    /// rectangle per visual row it covers.
    private func appendWrappedSelection(_ wrap: WrapLayout, _ src: (side: Side, line: Int), row: Int, pane: Side,
                                        from: Int, to: Int?, to rects: inout [CGRect]) {
        let lh = codeFont.lineHeight
        let layout = ctLine(src.side, src.line)
        let top = rowY(pane, row)
        let count = wrap.rows(src.side, src.line)
        for sub in 0..<count {
            let span = wrap.span(src.side, src.line, sub: sub)
            let last = sub == count - 1
            let a = max(from, span.lowerBound)
            // Starts on a later row, or ended at the very start of this one.
            if !last, a >= span.upperBound { continue }
            if let to, sub > 0, to <= span.lowerBound { break }
            let row = rowPlacement(src.side, src.line, layout, span, sub: sub)
            let x0 = max(row.start, CTLineGetOffsetForStringIndex(layout, a, nil) - row.origin)
            var x1: CGFloat
            if let to, to <= span.upperBound {
                x1 = CTLineGetOffsetForStringIndex(layout, to, nil) - row.origin
            } else if last {
                // Reaches one cell past the end, standing in for the line break.
                x1 = CGFloat(CTLineGetTypographicBounds(layout, nil, nil, nil)) - row.origin + codeFont.charWidth
            } else {
                x1 = CTLineGetOffsetForStringIndex(layout, span.upperBound, nil) - row.origin
            }
            x1 = max(x1, x0)
            rects.append(CGRect(x: textInset + x0, y: top + CGFloat(sub) * lh, width: x1 - x0, height: lh))
        }
    }

    /// The curved ribbons joining each change across the divider.
    private func updateConnectors(_ doc: DiffDocument, _ scroll: Scroll) {
        let h = bounds.height
        let x1 = connectorWidth
        let bend = connectorWidth * 0.5
        let firstLeft = max(0, rowAt(.left, y: scroll.left)), firstRight = max(0, rowAt(.right, y: scroll.right))
        var index = min(firstHunk(doc, side: .left, endingAtOrAfter: firstLeft),
                        firstHunk(doc, side: .right, endingAtOrAfter: firstRight))
        let looks = ThreeWayText.Look.allCases
        let fills = looks.map { _ in CGMutablePath() }
        var outline: CGPath?
        var outlineColor: CGColor?
        let layout = wrap
        while index < doc.hunks.count {
            let hunk = doc.hunks[index]
            // A change folded away on both sides shows as the colour of its fold's bars, with nothing between them.
            if isFoldedAway(index, layout) {
                index += 1
                continue
            }
            var l0 = rowY(.left, hunk.leftStart) - scroll.left
            var l1 = rowY(.left, hunk.leftStart + hunk.leftCount) - scroll.left
            var r0 = rowY(.right, hunk.rightStart) - scroll.right
            var r1 = rowY(.right, hunk.rightStart + hunk.rightCount) - scroll.right
            if min(l0, r0) > h { break }
            if max(l1, r1) >= 0 {
                if hunk.leftCount == 0 { l0 -= 1; l1 += 1 }
                if hunk.rightCount == 0 { r0 -= 1; r1 += 1 }
                // Ends far outside the viewport are pulled in; the curve looks the same where it is visible.
                l0 = max(l0, -h); r0 = max(r0, -h); l1 = min(l1, 2 * h); r1 = min(r1, 2 * h)
                let path = CGMutablePath()
                path.move(to: CGPoint(x: 0, y: l0))
                path.addCurve(to: CGPoint(x: x1, y: r0), control1: CGPoint(x: bend, y: l0), control2: CGPoint(x: x1 - bend, y: r0))
                path.addLine(to: CGPoint(x: x1, y: r1))
                path.addCurve(to: CGPoint(x: 0, y: l1), control1: CGPoint(x: x1 - bend, y: r1), control2: CGPoint(x: bend, y: l1))
                path.closeSubpath()
                fills[lookIndex(index, hunk)].addPath(path)
                if focusedHunk == index {
                    // Only the two curved edges: a closed outline reads as a box on one-line changes.
                    let edges = CGMutablePath()
                    edges.move(to: CGPoint(x: 0, y: l0))
                    edges.addCurve(to: CGPoint(x: x1, y: r0), control1: CGPoint(x: bend, y: l0), control2: CGPoint(x: x1 - bend, y: r0))
                    edges.move(to: CGPoint(x: x1, y: r1))
                    edges.addCurve(to: CGPoint(x: 0, y: l1), control1: CGPoint(x: x1 - bend, y: r1), control2: CGPoint(x: bend, y: l1))
                    outline = edges
                    outlineColor = theme.mark(hunk.kind)
                }
            }
            index += 1
        }
        let scale = backingScale
        for k in looks.indices {
            ribbons[k].contentsScale = scale
            ribbons[k].fillColor = merge == nil && k < Self.kinds.count ? theme.line(Self.kinds[k]) : theme.line(looks[k])
            ribbons[k].path = fills[k].isEmpty ? nil : fills[k]
        }
        ribbonOutline.contentsScale = scale
        ribbonOutline.strokeColor = outlineColor
        ribbonOutline.path = outline
    }

    // MARK: Revert buttons

    /// Follows the code font, within reason.
    private var revertSize: CGFloat { min(18, max(13, (codeFont.lineHeight - 2).rounded())) }

    private var tickSize: CGFloat { min(15, max(12, (codeFont.lineHeight - 4).rounded())) }

    /// One button per visible change: in the ribbon between the panes, or at the right edge in the unified view.
    /// With commit ticks, each change has its tick too: at the left end of the ribbon, or before the button.
    private func updateRevertButtons(_ doc: DiffDocument, _ scroll: Scroll) {
        revertHits.removeAll(keepingCapacity: true)
        tickHits.removeAll(keepingCapacity: true)
        let sideBySide = mode == .sideBySide
        let reverts = showsRevertButtons, ticks = commitTicks != nil
        guard reverts || ticks, sideBySide || mode == .unified, !doc.hunks.isEmpty else {
            revertLayers.forEach { $0.isHidden = true }
            tickLayers.forEach { $0.isHidden = true }
            return
        }
        let lh = codeFont.lineHeight, h = bounds.height, size = revertSize, box = tickSize, scale = backingScale
        let x: CGFloat, tickX: CGFloat
        if sideBySide {
            x = pixelRound(reverts && ticks ? paneWidth + connectorWidth - size - 4 : paneWidth + (connectorWidth - size) / 2)
            tickX = pixelRound(reverts && ticks ? paneWidth + 4 : paneWidth + (connectorWidth - box) / 2)
        } else {
            x = pixelRound(bounds.width - edgeWidth - size - 10)
            tickX = pixelRound(reverts ? x - box - 6 : bounds.width - edgeWidth - box - 10)
        }
        let states = ticks ? tickStates(doc) : []
        var index = 0
        if sideBySide {
            index = min(firstHunk(doc, side: .left, endingAtOrAfter: max(0, rowAt(.left, y: scroll.left))),
                        firstHunk(doc, side: .right, endingAtOrAfter: max(0, rowAt(.right, y: scroll.right))))
        } else {
            // The first change that reaches down to the top of the viewport.
            let topRow = rowAt(.right, y: scroll.right)
            var lo = 0, hi = doc.hunks.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if hunkRow(mid) + doc.hunks[mid].leftCount + doc.hunks[mid].rightCount < topRow { lo = mid + 1 } else { hi = mid }
            }
            index = lo
        }
        var used = 0, usedTicks = 0
        let layout = wrap
        while index < doc.hunks.count {
            let hunk = doc.hunks[index]
            // A change folded away has no buttons until its fold opens.
            if isFoldedAway(index, layout) {
                index += 1
                continue
            }
            let bottom: CGFloat // where the change ends, in view coordinates
            let rest: CGFloat   // where its button sits while the change starts on screen
            if sideBySide {
                let l0 = rowY(.left, hunk.leftStart) - scroll.left, r0 = rowY(.right, hunk.rightStart) - scroll.right
                if min(l0, r0) > h { break }
                bottom = max(rowY(.left, hunk.leftStart + hunk.leftCount) - scroll.left,
                             rowY(.right, hunk.rightStart + hunk.rightCount) - scroll.right)
                // Midway along the top edge of the ribbon; a side with no lines is just a hairline there.
                let left = l0 + (hunk.leftCount > 0 ? lh / 2 : 0), right = r0 + (hunk.rightCount > 0 ? lh / 2 : 0)
                rest = (left + right) / 2 - size / 2
            } else {
                let top = rowY(.right, hunkRow(index)) - scroll.right
                if top > h { break }
                bottom = rowY(.right, hunkRow(index) + hunk.leftCount + hunk.rightCount) - scroll.right
                rest = top + (lh - size) / 2
            }
            // A change taller than the viewport keeps its buttons in sight for as long as any of it is.
            let y = pixelRound(max(rest, min(3, bottom - size - 3)))
            if bottom >= 0, ticks, index < states.count {
                let rect = CGRect(x: tickX, y: pixelRound(y + (size - box) / 2), width: box, height: box)
                if usedTicks == tickLayers.count {
                    let layer = StillLayer()
                    layer.anchorPoint = .zero
                    root.addSublayer(layer)
                    tickLayers.append(layer)
                }
                let layer = tickLayers[usedTicks]
                usedTicks += 1
                place(layer, rect)
                layer.contentsScale = scale
                layer.contents = tickGlyph(states[index], hot: hoveredTick == index)
                layer.isHidden = false
                tickHits.append((rect, index))
            }
            if bottom >= 0, reverts {
                let rect = CGRect(x: x, y: y, width: size, height: size)
                if used == revertLayers.count {
                    let layer = StillLayer()
                    layer.anchorPoint = .zero
                    layer.cornerRadius = 4
                    layer.contentsGravity = .center
                    root.addSublayer(layer)
                    revertLayers.append(layer)
                }
                let layer = revertLayers[used]
                used += 1
                let hot = hoveredRevert == index
                place(layer, rect)
                layer.contentsScale = scale
                layer.contents = revertGlyph(hot: hot)
                // Over code (unified view) the button needs a ground of its own; in the ribbon it does not.
                layer.backgroundColor = hot ? theme.accent : (sideBySide ? nil : theme.background)
                layer.borderWidth = sideBySide || hot ? 0 : 1
                layer.borderColor = theme.separator
                layer.isHidden = false
                revertHits.append((rect, index))
            }
            index += 1
        }
        for layer in revertLayers[used...] { layer.isHidden = true }
        for layer in tickLayers[usedTicks...] { layer.isHidden = true }
        if let hovered = hoveredRevert, !revertHits.contains(where: { $0.hunk == hovered }) { hoveredRevert = nil }
        if let hovered = hoveredTick, !tickHits.contains(where: { $0.hunk == hovered }) { hoveredTick = nil }
    }

    /// Each change's tick: on when all of it goes into the commit, off when none of it does.
    private func tickStates(_ doc: DiffDocument) -> [Inclusion] {
        if let cached = tickStateCache, cached.count == doc.hunks.count { return cached }
        guard let ticks = commitTicks else { return [] }
        func count(_ range: Range<Int>, in lines: Set<Int>) -> Int {
            range.count < lines.count ? range.filter(lines.contains).count : lines.filter(range.contains).count
        }
        let states = doc.hunks.map { hunk -> Inclusion in
            guard ticks.included else { return .off }
            let left = hunk.leftStart..<(hunk.leftStart + hunk.leftCount), right = hunk.rightStart..<(hunk.rightStart + hunk.rightCount)
            let out = count(left, in: ticks.removed) + count(right, in: ticks.added)
            return out == 0 ? .on : (out == left.count + right.count ? .off : .mixed)
        }
        tickStateCache = states
        return states
    }

    /// The tick, drawn like the ones in the Changes list.
    private func tickGlyph(_ state: Inclusion, hot: Bool) -> CGImage? {
        let scale = backingScale, size = tickSize
        let key = "\(state)|\(hot)|\(theme.isDark)|\(scale)|\(size)"
        if let cached = tickGlyphs[key] { return cached }
        guard let context = CGContext(data: nil, width: Int(ceil(size * scale)), height: Int(ceil(size * scale)),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        let box = CGPath(roundedRect: CGRect(x: 0.75, y: 0.75, width: size - 1.5, height: size - 1.5),
                         cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
        if state == .off {
            context.addPath(box)
            context.setFillColor(theme.background)
            context.fillPath()
            context.addPath(box)
            context.setStrokeColor(hot ? theme.accent : theme.gutterTextStrong)
            context.setLineWidth(1.3)
            context.strokePath()
        } else {
            context.addPath(box)
            context.setFillColor(hot ? (theme.accent.copy(alpha: 0.82) ?? theme.accent) : theme.accent)
            context.fillPath()
            context.setStrokeColor(theme.onAccent)
            context.setLineWidth(max(1.6, size * 0.13))
            context.setLineCap(.round)
            context.setLineJoin(.round)
            if state == .on {
                context.move(to: CGPoint(x: size * 0.28, y: size * 0.51))
                context.addLine(to: CGPoint(x: size * 0.44, y: size * 0.35))
                context.addLine(to: CGPoint(x: size * 0.73, y: size * 0.66))
            } else {
                context.move(to: CGPoint(x: size * 0.3, y: size * 0.5))
                context.addLine(to: CGPoint(x: size * 0.7, y: size * 0.5))
            }
            context.strokePath()
        }
        let image = context.makeImage()
        tickGlyphs[key] = image
        return image
    }

    private func tickHit(at point: CGPoint) -> Int? {
        tickHits.first { $0.rect.insetBy(dx: -3, dy: -3).contains(point) }?.hunk
    }

    // MARK: Conflict buttons

    private static let conflictChoices: [(ConflictChoice, String)] = [
        (.ours, L("Keep HEAD", "保留 HEAD")), (.theirs, L("Take Incoming", "采用传入")), (.both, L("Both", "两者都要")),
    ]

    /// Three buttons on each conflict's `<<<<<<<` line, at the right edge of the text that can be edited.
    private func updateConflictButtons(_ doc: DiffDocument, _ scroll: Scroll) {
        conflictHits.removeAll(keepingCapacity: true)
        guard !conflicts.isEmpty, mode != .single || doc.isPlainFile else {
            conflictLayers.forEach { $0.isHidden = true }
            return
        }
        let lh = codeFont.lineHeight, h = bounds.height, scale = backingScale
        let right = bounds.width - edgeWidth - 10
        var used = 0
        for (index, block) in conflicts.enumerated() {
            let row = mode == .unified ? doc.unifiedRow(ofLine: block.start, side: .right) : block.start
            let top = rowY(.right, row) - scroll.right
            guard top > -lh, top < h else { continue }
            var x = right
            for (choice, title) in Self.conflictChoices.reversed() {
                let hot = hoveredConflict?.block == index && hoveredConflict?.choice == choice
                guard let image = conflictGlyph(title, hot: hot, prominent: choice != .both) else { continue }
                let size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
                x -= size.width
                let rect = CGRect(x: pixelRound(x), y: pixelRound(top + (lh - size.height) / 2), width: size.width, height: size.height)
                x -= 6
                if used == conflictLayers.count {
                    let layer = StillLayer()
                    layer.anchorPoint = .zero
                    layer.zPosition = 8
                    root.addSublayer(layer)
                    conflictLayers.append(layer)
                }
                let layer = conflictLayers[used]
                used += 1
                place(layer, rect)
                layer.contentsScale = scale
                layer.contents = image
                layer.isHidden = false
                conflictHits.append((rect, index, choice))
            }
        }
        for layer in conflictLayers[used...] { layer.isHidden = true }
    }

    private func conflictGlyph(_ title: String, hot: Bool, prominent: Bool) -> CGImage? {
        let scale = backingScale
        let fontSize = max(10, min(13, codeFont.size - 1))
        let key = "\(title)|\(hot)|\(prominent)|\(theme.isDark)|\(scale)|\(fontSize)"
        if let cached = conflictGlyphs[key] { return cached }
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let ink: NSColor = hot ? NSColor(cgColor: theme.onAccent) ?? .white : (prominent ? NSColor(cgColor: theme.accent) ?? .systemBlue : NSColor(cgColor: theme.gutterTextStrong) ?? .gray)
        let text = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: ink])
        let textSize = text.size()
        let size = CGSize(width: ceil(textSize.width + 14), height: ceil(min(codeFont.lineHeight - 2, textSize.height + 4)))
        guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        let pill = CGPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5), cornerWidth: size.height / 2,
                          cornerHeight: size.height / 2, transform: nil)
        context.addPath(pill)
        context.setFillColor(hot ? theme.accent : theme.background)
        context.fillPath()
        if !hot {
            context.addPath(pill)
            context.setStrokeColor(prominent ? theme.accent.copy(alpha: 0.7) ?? theme.accent : theme.separator)
            context.setLineWidth(1)
            context.strokePath()
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        text.draw(at: CGPoint(x: 7, y: (size.height - textSize.height) / 2))
        NSGraphicsContext.restoreGraphicsState()
        let image = context.makeImage()
        conflictGlyphs[key] = image
        return image
    }

    private func conflictHit(at point: CGPoint) -> (block: Int, choice: ConflictChoice)? {
        conflictHits.first { $0.rect.insetBy(dx: -2, dy: -2).contains(point) }.map { ($0.block, $0.choice) }
    }

    // MARK: Buttons of three panes (#178)

    /// On the ribbon of every conflict a side has yet to be decided about: one button takes its lines into the result, beside
    /// the result, and one leaves them out, beside the side's own text.
    private func updateMergeButtons(_ doc: DiffDocument, _ scroll: Scroll) {
        guard let merge, editsMerge else {
            if !mergeHits.isEmpty { mergeHits = [] }
            mergeLayers.forEach { $0.isHidden = true }
            hoveredMerge = nil
            return
        }
        var hits: [(rect: CGRect, button: MergeButton)] = []
        let ours = merge.side == .ours
        let conflicts = merge.text.merge.conflicts
        let lh = codeFont.lineHeight, h = bounds.height, size = revertSize, scale = backingScale
        // From the side's text to the result: × and » left of it, « and × right of it.
        let near = pixelRound(paneWidth + 4), far = pixelRound(paneWidth + connectorWidth - size - 4)
        var used = 0
        for (index, conflict) in merge.text.conflicts(ofChangesOn: merge.side).sorted(by: { $0.key < $1.key }) {
            guard doc.hunks.indices.contains(index), conflicts.indices.contains(conflict), conflicts[conflict].answer(merge.side) == .open
            else { continue }
            let hunk = doc.hunks[index]
            let l0 = rowY(.left, hunk.leftStart) - scroll.left, r0 = rowY(.right, hunk.rightStart) - scroll.right
            let l1 = rowY(.left, hunk.leftEnd) - scroll.left, r1 = rowY(.right, hunk.rightEnd) - scroll.right
            guard min(l0, r0) <= h, max(l1, r1) >= 0 else { continue }
            let isOpen = conflicts[conflict].isOpen, below = conflicts[conflict].addsBelow(merge.side)
            for takes in [true, false] {
                let button = MergeButton(conflict: conflict, takes: takes)
                // In the first line of its end of the ribbon, and in sight for as long as any of that end is. How far down
                // or up the ribbon is there: its curve is an eighth of the way under the first of the two buttons.
                let way: CGFloat = takes == ours ? 0.87 : 0.13
                func along(_ left: CGFloat, _ right: CGFloat) -> CGFloat { left + (right - left) * way }
                let line = along(hunk.leftCount > 0 ? lh / 2 : 0, hunk.rightCount > 0 ? lh / 2 : 0)
                let y = pixelRound(max(along(l0, r0) + line - size / 2, min(3, along(l1, r1) - size - 3)))
                let rect = CGRect(x: takes == ours ? far : near, y: y, width: size, height: size)
                if used == mergeLayers.count {
                    let layer = StillLayer()
                    layer.anchorPoint = .zero
                    layer.cornerRadius = 4
                    layer.contentsGravity = .center
                    root.addSublayer(layer)
                    mergeLayers.append(layer)
                }
                let layer = mergeLayers[used]
                used += 1
                let hot = hoveredMerge == button
                let symbol = !takes ? "xmark" : below ? (ours ? "arrow.turn.right.down" : "arrow.turn.left.down")
                                                      : (ours ? "chevron.right.2" : "chevron.left.2")
                place(layer, rect)
                layer.contentsScale = scale
                layer.contents = buttonGlyph(symbol, ink: hot ? theme.onAccent : takes && isOpen ? theme.accent : theme.gutterTextStrong)
                layer.backgroundColor = hot ? theme.accent : nil
                layer.isHidden = false
                hits.append((rect, button))
            }
        }
        mergeHits = hits
        for layer in mergeLayers[used...] { layer.isHidden = true }
        if let hovered = hoveredMerge, !mergeHits.contains(where: { $0.button == hovered }) { hoveredMerge = nil }
    }

    /// The result can be typed in: the canvas that has it has the session.
    private var editsMerge: Bool { (merge?.side == .theirs ? container?.canvas.editor : editor) != nil }

    private func mergeHit(at point: CGPoint) -> MergeButton? {
        mergeHits.first { $0.rect.insetBy(dx: -3, dy: -3).contains(point) }?.button
    }

    /// The buttons in view, in the canvas's coordinates.
    var mergeButtonRects: [CGRect] { mergeHits.map(\.rect) }

    /// What the button under a point does; nil where there is none.
    func mergeHint(at point: CGPoint) -> String? {
        guard let merge, let button = mergeHit(at: point), merge.text.merge.conflicts.indices.contains(button.conflict) else { return nil }
        if !button.takes { return L("Leave these lines out", "不要这一侧的内容") }
        return merge.text.merge.conflicts[button.conflict].addsBelow(merge.side)
            ? L("Add these lines below the other side’s", "加到另一侧内容的下面") : L("Take these lines", "采用这一侧的内容")
    }

    /// Where the button that takes a side's lines, or leaves them out, is in view, in the canvas's coordinates.
    func mergeButtonRect(_ conflict: Int, takes: Bool) -> CGRect? {
        mergeHits.first { $0.button == MergeButton(conflict: conflict, takes: takes) }?.rect
    }

    private func revertGlyph(hot: Bool) -> CGImage? {
        buttonGlyph("arrow.uturn.backward", ink: hot ? theme.onAccent : theme.gutterTextStrong)
    }

    /// A symbol for a button between the sides.
    private func buttonGlyph(_ name: String, ink: CGColor) -> CGImage? {
        let scale = backingScale, size = revertSize
        let key = "\(name)|\(ink.components ?? [])|\(scale)|\(size)"
        if let cached = revertGlyphs[key] { return cached }
        let configuration = NSImage.SymbolConfiguration(pointSize: size * 0.62, weight: .bold)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return nil }
        let rect = CGRect(origin: .zero, size: symbol.size)
        guard let context = CGContext(data: nil, width: Int(ceil(rect.width * scale)), height: Int(ceil(rect.height * scale)),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        symbol.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        // Keep the symbol's shape, replace its colour.
        context.setBlendMode(.sourceIn)
        context.setFillColor(ink)
        context.fill(rect)
        let image = context.makeImage()
        revertGlyphs[key] = image
        return image
    }

    private func revertHit(at point: CGPoint) -> Int? {
        revertHits.first { $0.rect.insetBy(dx: -3, dy: -3).contains(point) }?.hunk
    }

    /// The change shown at `point`, if there is one there.
    func hunkIndex(at point: CGPoint) -> Int? {
        guard let doc = document, case .text = doc.content, point.x < bounds.width - edgeWidth else { return nil }
        if let hit = revertHit(at: point) ?? tickHit(at: point) { return hit }
        let side = pane(at: point)
        let scroll = resolveScroll()
        let row = rowAt(side, y: point.y + (side == .left ? scroll.left : scroll.right))
        guard row >= 0, row < paneRowCount(side) else { return nil }
        switch mode {
        case .unified:
            let hunk = Int(doc.unifiedRows[row].hunk)
            return hunk >= 0 ? hunk : nil
        case .sideBySide:
            let index = firstHunk(doc, side: side, endingAtOrAfter: row)
            guard index < doc.hunks.count else { return nil }
            let hunk = doc.hunks[index]
            let start = side == .left ? hunk.leftStart : hunk.rightStart
            let count = side == .left ? hunk.leftCount : hunk.rightCount
            return row >= start && row < start + count ? index : nil
        case .single:
            return nil
        }
    }

    /// The change the caret is in, if it is in one.
    func caretHunk() -> Int? {
        guard let doc = document, case .text = doc.content, let sel = selection, let src = source(pane: sel.pane, row: sel.head.row)
        else { return nil }
        return doc.hunks.firstIndex { hunk in
            let start = src.side == .left ? hunk.leftStart : hunk.rightStart
            let count = src.side == .left ? hunk.leftCount : hunk.rightCount
            return src.line >= start && src.line < start + count
        }
    }

    /// Remembers what the pointer is over, for the context menu that is about to be built.
    func noteContextMenu(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let side = textSide(at: point), side != editSide {
            // The menu's Paste goes to the text it was opened on.
            takeSide(side)
            if let at = position(at: point, pane: side) { setCaret(at) }
        }
        contextHunk = hunkIndex(at: point)
        contextEditorLocation = editorLocation(at: point)
        contextMarkLine = markLine(at: point)
        contextInAnnotations = annotationWidth > 0 && point.x >= annotationX && point.x < annotationX + annotationWidth
        contextAnnotationLine = contextInAnnotations ? rightLine(row: rowAt(.right, y: point.y + resolveScroll().right)) : nil
        // The menu takes the place of the commit's card.
        if contextInAnnotations { setHoveredAnnotation(nil) }
    }

    /// The change a context menu is for, set directly (the debug hooks build menus without a click).
    func noteContextHunk(_ index: Int?) {
        contextHunk = index
        contextEditorLocation = nil
        contextMarkLine = nil
        contextInAnnotations = false
        contextAnnotationLine = nil
    }

    /// A context menu for the Annotate column at `line` of the right side, set directly (for the debug hooks).
    func noteContextAnnotation(line: Int?) {
        contextHunk = nil
        contextEditorLocation = nil
        contextMarkLine = nil
        contextInAnnotations = true
        contextAnnotationLine = line
    }

    /// Where F4 would open the file for the place under `point` (see `editorLocation()`).
    private func editorLocation(at point: CGPoint) -> (line: Int, column: Int)? {
        guard let doc = document, case .text = doc.content, point.x < bounds.width - edgeWidth else { return nil }
        let side = pane(at: point)
        guard let position = position(at: point, pane: side), let src = source(pane: side, row: position.row) else { return nil }
        return fileLocation(src, column: position.column, doc)
    }

    /// The line of the right side under `point`, nil for one that only the left side has.
    func markLine(at point: CGPoint) -> Int? {
        guard let doc = document, case .text = doc.content, merge == nil, point.x < bounds.width - edgeWidth, foldHit(at: point) == nil else { return nil }
        let side = pane(at: point), row = rowAt(side, y: point.y + (side == .left ? resolveScroll().left : resolveScroll().right))
        guard row >= 0, row < paneRowCount(side), let src = source(pane: side, row: row) else { return nil }
        if src.side == .right { return src.line }
        guard !doc.hunks.contains(where: { src.line >= $0.leftStart && src.line < $0.leftStart + $0.leftCount }) else { return nil }
        return doc.rightLine(forLine: src.line, side: .left)
    }

    /// Where a line of either side is in the file, 1-based: one of the left side stands for its place on the right.
    private func fileLocation(_ src: (side: Side, line: Int), column: Int, _ doc: DiffDocument) -> (line: Int, column: Int) {
        guard let merge else {
            if src.side == .right { return (src.line + 1, column + 1) }
            return (doc.rightLine(forLine: src.line, side: .left) + 1, 1)
        }
        // In three panes (#178) the file has git's markers where the result still has a conflict.
        let isResult = src.side == merge.resultPane
        let row = isResult ? src.line : merge.side == .ours ? doc.rightLine(forLine: src.line, side: .left) : doc.leftLine(forLine: src.line)
        let isAsTyped = isResult && !merge.text.merge.conflicts.contains { $0.isOpen && $0.rows.contains(row) }
        return (merge.text.merge.fileLine(ofRow: row) + 1, isAsTyped ? column + 1 : 1)
    }

    /// What each visible commit tick shows, top to bottom, for the debug hooks: "0:on 1:mixed".
    var visibleTickStates: String {
        guard let doc = document else { return "" }
        let states = tickStates(doc)
        return tickHits.map { "\($0.hunk):\(states.indices.contains($0.hunk) ? "\(states[$0.hunk])" : "?")" }.joined(separator: " ")
    }

    func handleMouseMoved(_ event: NSEvent?) {
        let point = isCovered ? nil : event.map { convert($0.locationInWindow, from: nil) }
        let line = point.flatMap(annotatedLine(at:))
        if line != hoveredAnnotationLine { setHoveredAnnotation(line) }
        let hit = point.flatMap(revertHit(at:))
        if hit != hoveredRevert { hoveredRevert = hit }
        let tick = point.flatMap(tickHit(at:))
        if tick != hoveredTick { hoveredTick = tick }
        let conflict = point.flatMap(conflictHit(at:))
        if conflict?.block != hoveredConflict?.block || conflict?.choice != hoveredConflict?.choice { hoveredConflict = conflict }
        let answer = point.flatMap(mergeHit(at:))
        if answer != hoveredMerge { hoveredMerge = answer }
        let gutter = point.flatMap(gutterPane(at:))
        if gutter != gutterHover { gutterHover = gutter }
        let arrow = hit == nil && tick == nil && conflict == nil ? point.flatMap(arrowHit(at:)) : nil
        if arrow != hoveredArrow { hoveredArrow = arrow }
        let run = hit == nil && tick == nil && conflict == nil && point.map(runHit(at:)) == true
        if run != hoveredRun { hoveredRun = run }
        let fold = hit == nil && tick == nil && conflict == nil && arrow == nil ? point.flatMap(foldHit(at:)) : nil
        if fold != hoveredFold { hoveredFold = fold }
        let sideways = point.map { inSidewaysBar($0, reach: 2) } ?? false
        if sideways != sidewaysHot { sidewaysHot = sideways }
        let overMinimap = point.map { minimapRect?.contains($0) == true } ?? false
        minimapHot = overMinimap
        // The canvas is one big text cursor rectangle; over a button or a commit it should look clickable.
        guard let point, visibleRect.contains(point) else {
            // Left or covered: the pointers only the canvas sets go with it. Kept, the I-beam stayed on over the
            // buttons above the viewer, which set none of their own.
            if NSCursor.current === NSCursor.iBeam || NSCursor.current === NSCursor.pointingHand { NSCursor.arrow.set() }
            return
        }
        if hit != nil || tick != nil || conflict != nil || answer != nil || inSidewaysBar(point) || overMinimap {
            NSCursor.arrow.set()
        } else if fold != nil || arrow != nil || run {
            NSCursor.pointingHand.set()
        } else if let divider = dividerRect, divider.contains(point) {
            ResizeAxis.columns.cursor.set()
        } else if line != nil {
            NSCursor.pointingHand.set()
        } else if annotationWidth > 0, point.x >= annotationX, point.x < annotationX + annotationWidth {
            NSCursor.arrow.set()
        } else {
            NSCursor.iBeam.set()
        }
    }

    /// A prominent ruler thumb: the scheme's faint one made strong enough to see at a glance, whatever the scheme.
    static func strongThumb(_ base: CGColor) -> CGColor {
        base.copy(alpha: min(0.45, max(0.3, base.alpha * 3.5))) ?? base
    }

    /// Height of the strip along the bottom that the sideways thumb sits in: as thick as the ruler on the right,
    /// so both thumbs are the same size to look at and to grab (#89).
    static let sidewaysBarHeight: CGFloat = 12

    /// How far the lines can scroll sideways, and how wide the text they scroll in is.
    private var sidewaysRange: (max: CGFloat, view: CGFloat) {
        guard !wrapsLines, document != nil else { return (0, 0) }
        let size = documentSize(viewport: bounds.size)
        let max = Swift.max(0, size.width - bounds.width)
        let view: CGFloat = switch mode {
        case .sideBySide: min(textRect(.left).width, textRect(.right).width)
        case .unified, .single: textRect(.right).width
        }
        return (max, Swift.max(1, view))
    }

    /// The thumb and the track along the bottom it moves in, nil when nothing runs past the side.
    private func sidewaysThumbRect() -> (thumb: CGRect, track: CGRect)? {
        // Three panes have one bar, under the first two.
        guard merge?.side != .theirs else { return nil }
        let range = sidewaysRange
        guard range.max > 0.5 else { return nil }
        let h = Self.sidewaysBarHeight
        let track = CGRect(x: 0, y: bounds.height - h, width: max(0, bounds.width - edgeWidth), height: h)
        let width = min(track.width, max(24, track.width * range.view / (range.view + range.max)))
        let x = (track.width - width) * min(1, max(0, scrollOrigin.x / range.max))
        let inset: CGFloat = prominentScrollbar ? 0 : 1
        return (CGRect(x: x, y: track.minY + inset, width: width, height: h - inset * 2), track)
    }

    private func updateSidewaysThumb(_ scroll: Scroll) {
        guard let (thumb, _) = sidewaysThumbRect() else {
            sidewaysThumb.isHidden = true
            return
        }
        sidewaysThumb.isHidden = false
        let hot = sidewaysHot || draggingSideways != nil
        let strong = prominentScrollbar
        sidewaysThumb.backgroundColor = strong ? Self.strongThumb(theme.rulerThumb)
            : theme.rulerThumb.copy(alpha: min(1, theme.rulerThumb.alpha * (hot ? 2.2 : 1.4)))
        if strong, hot, let color = sidewaysThumb.backgroundColor {
            sidewaysThumb.backgroundColor = color.copy(alpha: min(1, color.alpha * 1.4))
        }
        sidewaysThumb.cornerRadius = strong ? 1 : 3
        place(sidewaysThumb, thumb)
    }

    /// Whether `point` is in the strip along the bottom the sideways thumb moves in.
    private func inSidewaysBar(_ point: CGPoint, reach: CGFloat = 1) -> Bool {
        guard let (_, track) = sidewaysThumbRect() else { return false }
        return point.x >= track.minX && point.x < track.maxX && point.y >= bounds.height - track.height * reach
            && point.y <= bounds.height
    }

    /// Scrolls sideways so the thumb's left edge is `grab` left of `x`.
    private func dragSideways(to x: CGFloat, grab: CGFloat) {
        guard let (thumb, track) = sidewaysThumbRect() else { return }
        let span = max(1, track.width - thumb.width)
        container?.scroll(toX: (x - grab) / span * sidewaysRange.max)
    }

    /// Overview of every change in the file, plus the viewport position.
    private func updateRuler(_ doc: DiffDocument, _ scroll: Scroll, marks: Bool) {
        ruler.isHidden = rowCount == 0 || !hasRuler
        guard rowCount > 0, hasRuler else { return }
        let total = scrollUnits
        let lh = codeFont.lineHeight
        let h = bounds.height
        let scale = rulerScale

        let scrollable = CGFloat(total) * lh + bottomPadding > h
        rulerThumb.isHidden = !scrollable
        if scrollable {
            let strong = prominentScrollbar
            rulerThumb.backgroundColor = strong ? Self.strongThumb(theme.rulerThumb) : theme.rulerThumb
            rulerThumb.cornerRadius = strong ? 1 : 3
            rulerThumb.zPosition = strong ? 1 : 0
            let inset: CGFloat = strong ? 0 : 1
            rulerThumb.frame = CGRect(x: inset, y: scroll.y / lh * scale, width: rulerWidth - inset * 2,
                                      height: max(strong ? 20 : 12, h / lh * scale))
        }
        guard marks else { return }
        let looks = ThreeWayText.Look.allCases
        let paths = looks.map { _ in CGMutablePath() }
        let wrap = self.wrap
        for band in merge?.text.bands ?? [] {
            let start = doc.virtualStart(ofRows: band.rows, side: .left)
            let end = band.rows.isEmpty ? start : doc.virtualPosition(of: band.rows.upperBound, side: .left)
            paths[band.look.rawValue].addRect(CGRect(x: 3, y: CGFloat(start) * scale, width: rulerWidth - 6,
                                                     height: max(2, CGFloat(end - start) * scale)))
        }
        for (index, hunk) in doc.hunks.enumerated() where merge == nil && index < hunkRows.count {
            var start = hunkRows[index]
            var span = mode == .unified ? hunk.leftCount + hunk.rightCount : max(hunk.leftCount, hunk.rightCount)
            if let wrap { (start, span) = wrap.hunkUnits(index, row: start, doc) }
            paths[kindIndex(hunk.kind)].addRect(CGRect(x: 3, y: CGFloat(start) * scale,
                                                       width: rulerWidth - 6, height: max(2, CGFloat(span) * scale)))
        }
        for k in looks.indices {
            rulerMarks[k].contentsScale = backingScale
            rulerMarks[k].fillColor = merge == nil && k < Self.kinds.count ? theme.mark(Self.kinds[k]) : theme.mark(looks[k])
            rulerMarks[k].path = paths[k].isEmpty ? nil : paths[k]
        }
        let marked = CGMutablePath()
        for mark in lineMarks {
            guard let mark else { continue }
            let row = Double(self.row(forLine: mark.line, side: .right))
            marked.addRect(CGRect(x: 0, y: CGFloat(wrap?.unit(forRow: row, doc) ?? row) * scale, width: rulerWidth, height: 2))
        }
        rulerLineMarks.contentsScale = backingScale
        rulerLineMarks.fillColor = theme.lineMarkStrong
        rulerLineMarks.path = marked.isEmpty ? nil : marked
    }

    // MARK: Minimap

    /// Where the minimap is; nil when it does not show.
    var minimapRect: CGRect? {
        let width = minimapWidth
        return width > 0 ? CGRect(x: bounds.width - rulerWidth - width, y: 0, width: width, height: bounds.height) : nil
    }

    /// Where things are in the minimap as the code is scrolled now.
    var minimapPlace: Minimap.Place { minimapPlace(resolveScroll()) }

    private func minimapPlace(_ scroll: Scroll) -> Minimap.Place {
        let lh = codeFont.lineHeight
        return Minimap.place(units: CGFloat(paneUnits(.right)) + bottomPadding / lh, lineHeight: lh, height: bounds.height,
                             top: scroll.right, scale: backingScale)
    }

    private func updateMinimap(_ doc: DiffDocument, _ scroll: Scroll) {
        guard let rect = minimapRect, rowCount > 0 else {
            minimap.isHidden = true
            minimap.contents = nil
            minimapContent = nil
            return
        }
        minimap.isHidden = false
        place(minimap, rect)
        let place = minimapPlace(scroll)
        let height = Int((rect.height * backingScale).rounded(.up))
        let content = Minimap.Content(rows: minimapRows(doc, place, height: height), place: place, width: Int(rect.width * backingScale),
                                      height: height, scale: backingScale, colors: Minimap.Colors(theme))
        if content != minimapContent {
            minimapContent = content
            minimap.contentsScale = backingScale
            minimap.contents = Minimap.image(content)
        }
        minimapBlock.isHidden = place.slider == nil
        if let block = place.slider {
            let hot = minimapHot || draggingMinimap != nil
            minimapBlock.backgroundColor = hot ? theme.rulerThumb.copy(alpha: min(1, theme.rulerThumb.alpha * 1.6)) : theme.rulerThumb
            self.place(minimapBlock, CGRect(x: 0, y: block.top, width: rect.width, height: block.height))
        }
    }

    /// The rows the miniature shows from `place.start` on, in `height` device pixels.
    private func minimapRows(_ doc: DiffDocument, _ place: Minimap.Place, height: Int) -> [Minimap.Row] {
        let first = place.start / place.pitch
        let last = min(paneUnits(.right), first + height / place.pitch + 2)
        guard first < last else { return [] }
        let wrap = self.wrap, unified = mode == .unified, columns = Int(Minimap.width * backingScale)
        // The changes by line of the new version; the unified rows know their own.
        let hunks = unified ? [] : doc.hunks
        var next: Int?
        var rows: [Minimap.Row] = []
        rows.reserveCapacity(last - first)
        for unit in first..<last {
            let row = wrap?.row(.right, atUnit: unit) ?? unit
            let sub = wrap.map { unit - $0.top(.right, row) } ?? 0
            guard let src = source(pane: .right, row: row) else { break }
            var made = Minimap.Row(fold: wrap?.foldBar(.right, row: row) != nil)
            if unified {
                switch doc.unifiedRows[row].kind {
                case .added: made.change = .added
                case .removed: made.change = .deleted
                case .context: break
                }
            } else {
                func isBefore(_ hunk: Hunk) -> Bool { hunk.rightStart + max(1, hunk.rightCount) <= src.line }
                var at = next ?? {
                    var lo = 0, hi = hunks.count
                    while lo < hi {
                        let mid = (lo + hi) / 2
                        if isBefore(hunks[mid]) { lo = mid + 1 } else { hi = mid }
                    }
                    return lo
                }()
                while at < hunks.count, isBefore(hunks[at]) { at += 1 }
                next = at
                if at < hunks.count, hunks[at].rightStart <= src.line {
                    if hunks[at].rightCount == 0 { made.cut = sub == 0 } else { made.change = hunks[at].kind }
                }
            }
            if !made.fold {
                let buffer = doc.buffer(src.side)
                let text = buffer.lines[src.line]
                made.spans = buffer.spans(at: src.line)
                if let wrap, wrap.rows(src.side, src.line) > 1 {
                    made.text = text
                    made.span = wrap.span(src.side, src.line, sub: sub)
                    if sub > 0 {
                        let indent = WrapLayout.indent(of: text, width: wrapStore.widths[src.side.rawValue], charWidth: codeFont.charWidth)
                        made.indent = Int((indent / codeFont.charWidth).rounded())
                    }
                } else {
                    // No more of a long line than fits.
                    made.text = text.utf8.count > columns * 4 ? String(text.prefix(columns)) : text
                }
            }
            rows.append(made)
        }
        return rows
    }

    /// The button went down in the minimap: on the block, it is taken as it is; elsewhere the code there comes to the
    /// middle first.
    private func pressMinimap(at y: CGFloat) {
        let place = minimapPlace(resolveScroll())
        let onBlock = place.slider.map { y >= $0.top && y < $0.top + $0.height } ?? false
        if !onBlock, paneRowCount(.right) > 0 {
            let unit = (y * backingScale + CGFloat(place.start)) / CGFloat(place.pitch)
            let row = min(max(0, rowAt(.right, y: unit * codeFont.lineHeight)), paneRowCount(.right) - 1)
            if let src = source(pane: .right, row: row) {
                container?.scroll(toRow: self.row(forLine: src.line, side: src.side), fraction: 0.5, animated: false)
            }
        }
        draggingMinimap = (y, scrollOrigin.y)
        invalidate(.scroll)
    }

    /// The block follows the pointer, over the whole file from one end of the minimap to the other.
    private func dragMinimap(to y: CGFloat) {
        guard let from = draggingMinimap else { return }
        let travel = minimapPlace(resolveScroll()).travel
        guard travel > 0 else { return }
        let furthest = max(0, CGFloat(scrollUnits) * codeFont.lineHeight + bottomPadding - bounds.height)
        container?.scroll(toY: from.scroll + (y - from.y) / travel * furthest, animated: false)
    }

    /// Points per row on the overview ruler.
    private var rulerScale: CGFloat {
        let total = CGFloat(scrollUnits) + bottomPadding / codeFont.lineHeight
        return min(codeFont.lineHeight, bounds.height / max(1, total))
    }

    // MARK: Hit testing and selection

    /// The fold whose bar is under a point, if one is.
    func foldHit(at point: CGPoint) -> Int? {
        guard let wrap, !wrap.folds.isEmpty, point.x >= 0, point.x < bounds.width - edgeWidth,
              dividerRect?.contains(point) != true else { return nil }
        let side = pane(at: point)
        let scroll = resolveScroll()
        return wrap.foldBar(side, row: rowAt(side, y: point.y + (side == .left ? scroll.left : scroll.right)))
    }

    /// Where a fold's bar is, in the canvas's coordinates, if it is in view (for the debug hooks).
    func foldBarRect(_ index: Int, side: Side = .right) -> CGRect? {
        guard let wrap, wrap.folds.indices.contains(index) else { return nil }
        let pane: Side = mode == .sideBySide ? side : .right
        let y = rowY(pane, wrap.folds[index].rows[pane.rawValue].lowerBound) - (pane == .left ? resolveScroll().left : resolveScroll().right)
        let band = bandRect(pane)
        let rect = CGRect(x: band.minX, y: y, width: band.width, height: codeFont.lineHeight)
        return rect.intersects(bounds) ? rect : nil
    }

    private func pane(at point: CGPoint) -> Side {
        guard mode == .sideBySide, merge?.side != .theirs else { return .right }
        return point.x < paneWidth + connectorWidth / 2 ? .left : .right
    }

    private func position(at point: CGPoint, pane: Side) -> TextPosition? {
        let count = paneRowCount(pane)
        guard count > 0 else { return nil }
        let scroll = resolveScroll()
        let top = pane == .left ? scroll.left : scroll.right
        let y = point.y + top
        let rawRow = rowAt(pane, y: y)
        if rawRow < 0 { return TextPosition(row: 0, column: 0) }
        let row = min(rawRow, count - 1)
        if let wrap, let index = wrap.foldBar(pane, row: row) {
            // On a fold's bar (a selection dragged across it): the start of the line after the fold, or the end of the
            // one before it, so that the selection takes in what is folded without unfolding it.
            let folded = wrap.folds[index].rows[pane.rawValue]
            if folded.upperBound < count { return TextPosition(row: folded.upperBound, column: 0) }
            guard folded.lowerBound > 0 else { return nil }
            return TextPosition(row: folded.lowerBound - 1, column: rowText(pane: pane, row: folded.lowerBound - 1).length)
        }
        guard let src = source(pane: pane, row: row) else { return nil }
        let line = ctLine(src.side, src.line)
        if rawRow >= count {
            return TextPosition(row: row, column: CTLineGetStringRange(line).length)
        }
        let x = point.x - (textRect(pane).minX + textInset - scroll.x)
        // Which of the line's visual rows the point is on.
        let sub = wrap.map { Int(floor(y / codeFont.lineHeight)) - $0.top(pane, row) } ?? 0
        return TextPosition(row: row, column: column(src.side, src.line, sub: sub, x: x))
    }

    private func rowText(pane: Side, row: Int) -> NSString {
        guard let doc = document, let src = source(pane: pane, row: row) else { return "" }
        return doc.buffer(src.side).lines[src.line] as NSString
    }

    private func wordRange(in text: NSString, at column: Int) -> Range<Int> {
        let length = text.length
        guard length > 0 else { return 0..<0 }
        func isWord(_ c: unichar) -> Bool {
            (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c >= 0x80
        }
        let pivot = min(max(0, column), length - 1)
        guard isWord(text.character(at: pivot)) else { return pivot..<(pivot + 1) }
        var start = pivot, end = pivot + 1
        while start > 0, isWord(text.character(at: start - 1)) { start -= 1 }
        while end < length, isWord(text.character(at: end)) { end += 1 }
        return start..<end
    }

    func handleMouseDown(_ event: NSEvent) {
        // The result is what is typed in: of three panes (#178) the incoming version has the keyboard only once its text is
        // clicked, and keeps it whatever else is pressed.
        let first = container?.canvas ?? self
        window?.makeFirstResponder(container?.activeCanvas ?? self)
        // A click ends whatever an input method was composing, the way it does in any text view.
        first.commitComposition()
        first.editor?.closeGroup()
        first.goalX = nil
        let point = convert(event.locationInWindow, from: nil)
        if inSidewaysBar(point), let (thumb, _) = sidewaysThumbRect() {
            // On the thumb it moves from where it was taken; beside it, it jumps there first.
            let grab = thumb.contains(CGPoint(x: point.x, y: thumb.midY)) ? point.x - thumb.minX : thumb.width / 2
            draggingSideways = grab
            dragSideways(to: point.x, grab: grab)
            return
        }
        if hasRuler, point.x >= bounds.width - rulerWidth {
            draggingRuler = true
            scrollRuler(to: point)
            return
        }
        if minimapRect?.contains(point) == true {
            pressMinimap(at: point.y)
            return
        }
        if let hunk = tickHit(at: point) {
            pressedTick = hunk
            return
        }
        if let hunk = revertHit(at: point) {
            pressedRevert = hunk
            return
        }
        if let hit = conflictHit(at: point) {
            pressedConflict = hit
            return
        }
        if let button = mergeHit(at: point) {
            pressedMerge = button
            return
        }
        if let divider = dividerRect, divider.contains(point) {
            // The strip between the sides moves the line between them; a double click puts it back in the middle.
            if !editsBothSides, merge == nil { selection = nil }
            if merge != nil, event.clickCount == 2 {
                container?.evenPanes()
            } else if event.clickCount == 2 {
                splitFraction = 0.5
                delegate?.canvas(self, didMoveDividerTo: nil)
            } else {
                draggingDivider = point.x - divider.minX
                ResizeAxis.columns.cursor.set()
            }
            return
        }
        if runHit(at: point) {
            pressedRun = true
            return
        }
        if let arrow = arrowHit(at: point) {
            // An arrow beside the line numbers folds its block of code, or unfolds it (#114).
            toggleBlock(at: arrow.row, pane: arrow.pane)
            return
        }
        if let fold = foldHit(at: point) {
            // A fold's bar unfolds it.
            unfold(fold)
            return
        }
        if annotationWidth > 0, point.x >= annotationX, point.x < annotationX + annotationWidth {
            // The Annotate column: a click on a line with a commit shows that commit; it never selects text.
            if let line = annotatedLine(at: point), let entry = annotations?.entry(atLine: line) {
                setHoveredAnnotation(nil)
                delegate?.canvas(self, openAnnotation: entry)
            }
            return
        }
        let side = pane(at: point)
        takeKeyboard()
        // Of two texts, the one clicked takes the typing.
        takeSide(side)
        guard let pos = position(at: point, pane: side) else { selection = nil; return }
        switch event.clickCount {
        case 2:
            let range = wordRange(in: rowText(pane: side, row: pos.row), at: pos.column)
            selection = TextSelection(pane: side, anchor: TextPosition(row: pos.row, column: range.lowerBound),
                                      head: TextPosition(row: pos.row, column: range.upperBound))
        case 3...:
            selection = TextSelection(pane: side, anchor: TextPosition(row: pos.row, column: 0),
                                      head: TextPosition(row: pos.row, column: rowText(pane: side, row: pos.row).length))
        default:
            if event.modifierFlags.contains(.shift), let current = selection, current.pane == side {
                selection = TextSelection(pane: side, anchor: current.anchor, head: pos)
            } else {
                selection = TextSelection(pane: side, anchor: pos, head: pos)
            }
            dragSelecting = true
        }
    }

    /// In three panes (#178), text of this canvas was clicked, or the caret moved in it: the keyboard is here, and nothing is
    /// selected in the others any more. The caret stays in the result.
    func takeKeyboard() {
        if let partner {
            partner.selection = nil
            if window?.firstResponder === partner { window?.makeFirstResponder(self) }
        } else if let first = container?.canvas, first.partner === self {
            window?.makeFirstResponder(self)
            if let there = first.selection {
                first.selection = there.pane == .left ? nil : TextSelection(pane: there.pane, anchor: there.head, head: there.head)
            }
        }
    }

    func handleMouseDragged(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let grab = draggingSideways {
            dragSideways(to: point.x, grab: grab)
            return
        }
        if draggingRuler {
            scrollRuler(to: point)
            return
        }
        if draggingMinimap != nil {
            dragMinimap(to: point.y)
            return
        }
        if let grab = draggingDivider {
            if merge != nil {
                container?.moveBorder(of: self, to: point.x - grab)
            } else {
                splitFraction = splitFraction(endingLeftAt: point.x - grab)
            }
            ResizeAxis.columns.cursor.set()
            return
        }
        guard pressedRevert == nil, pressedTick == nil, pressedConflict == nil, pressedMerge == nil, !pressedRun, dragSelecting,
              let current = selection else { return }
        if point.y < 0 {
            container?.scrollBy(dx: 0, dy: max(-60, point.y))
        } else if point.y > bounds.height {
            container?.scrollBy(dx: 0, dy: min(60, point.y - bounds.height))
        }
        if let pos = position(at: point, pane: current.pane) {
            selection = TextSelection(pane: current.pane, anchor: current.anchor, head: pos)
        }
    }

    func handleMouseUp(_ event: NSEvent) {
        draggingRuler = false
        if draggingMinimap != nil {
            draggingMinimap = nil
            invalidate(.scroll)
            return
        }
        if draggingSideways != nil {
            draggingSideways = nil
            invalidate(.scroll)
            return
        }
        dragSelecting = false
        if draggingDivider != nil {
            draggingDivider = nil
            // How three panes share the room is kept only as long as the window.
            if merge == nil { delegate?.canvas(self, didMoveDividerTo: splitFraction) }
            return
        }
        if let pressed = pressedTick {
            pressedTick = nil
            if tickHit(at: convert(event.locationInWindow, from: nil)) == pressed {
                delegate?.canvas(self, toggleCommitHunk: pressed)
            }
            return
        }
        if let pressed = pressedRevert {
            pressedRevert = nil
            // Like any button: it fires only if the pointer is still on it when released.
            if revertHit(at: convert(event.locationInWindow, from: nil)) == pressed {
                delegate?.canvas(self, revertHunk: pressed)
            }
            return
        }
        if pressedRun {
            pressedRun = false
            if runHit(at: convert(event.locationInWindow, from: nil)) { delegate?.canvasDidRequestRun(self) }
            return
        }
        if let pressed = pressedConflict {
            pressedConflict = nil
            if let hit = conflictHit(at: convert(event.locationInWindow, from: nil)), hit.block == pressed.block, hit.choice == pressed.choice {
                delegate?.canvas(self, resolveConflict: pressed.block, choice: pressed.choice)
            }
            return
        }
        if let pressed = pressedMerge {
            pressedMerge = nil
            if mergeHit(at: convert(event.locationInWindow, from: nil)) == pressed, let merge {
                delegate?.canvas(self, answerConflict: pressed.conflict, side: merge.side, take: pressed.takes)
            }
            return
        }
        guard let current = selection else { return }
        if editor != nil, mode != .sideBySide || current.pane == editSide {
            // In the text that can be edited an empty selection is the caret. In the unified view a click on a
            // removed line (which is not in the file any more) lands on the line that follows it.
            if mode == .unified, current.isEmpty {
                let caret = rowPosition(linePosition(current.head))
                selection = TextSelection(pane: .right, anchor: caret, head: caret)
            }
            return
        }
        if current.isEmpty { selection = nil }
    }

    private func scrollRuler(to point: CGPoint) {
        let row = point.y / max(0.0001, rulerScale)
        container?.scroll(toY: row * codeFont.lineHeight - bounds.height / 2, animated: false)
    }

    func selectedText() -> String? {
        guard let sel = selection, !sel.isEmpty else { return nil }
        let lower = sel.lower, upper = sel.upper
        var parts: [String] = []
        for row in lower.row...upper.row {
            let text = rowText(pane: sel.pane, row: row)
            let start = row == lower.row ? min(lower.column, text.length) : 0
            let end = row == upper.row ? min(upper.column, text.length) : text.length
            parts.append(text.substring(with: NSRange(location: start, length: max(0, end - start))))
        }
        return parts.joined(separator: "\n")
    }

    /// 1-based line number of the selection start (or the top visible line) on the new side.
    /// The line of the right side at the top of the view, and how far into it the top is (0 up to 1), for the
    /// rendered view beside this one to follow (#42). A row of removed lines stands for the next line still there.
    func topLinePosition() -> (line: Int, fraction: CGFloat) {
        guard let doc = document, !doc.right.lines.isEmpty else { return (0, 0) }
        let scroll = resolveScroll()
        let count = paneRowCount(.right)
        var row = min(max(0, rowAt(.right, y: scroll.right)), max(0, count - 1))
        let height = max(1, rowY(.right, row + 1) - rowY(.right, row))
        var fraction = (scroll.right - rowY(.right, row)) / height
        while row < count - 1, let found = source(pane: .right, row: row), found.side != .right {
            row += 1
            fraction = 0
        }
        guard let found = source(pane: .right, row: row), found.side == .right else { return (doc.right.lines.count - 1, 0) }
        return (found.line, min(max(fraction, 0), 0.999))
    }

    func currentLineNumber() -> Int {
        if let sel = selection, let src = source(pane: sel.pane, row: sel.lower.row) { return src.line + 1 }
        let scroll = resolveScroll()
        let row = max(0, rowAt(.right, y: scroll.right + bounds.height * 0.3))
        if let src = source(pane: .right, row: min(row, max(0, paneRowCount(.right) - 1))) { return src.line + 1 }
        return 1
    }

    /// The line of the right side the commands for marks (#221) start from, 0-based: the caret's, or the one gone to last in a
    /// file without a caret, else one in view.
    func lineForMarks() -> Int {
        if selection == nil, let focusLine, focusLine.side == .right { return focusLine.line }
        return editorLocation().line - 1
    }

    /// The same, as the file itself counts its lines: in three panes (#178) it has git's markers where the result still has
    /// a conflict.
    func currentFileLine() -> Int {
        merge == nil ? currentLineNumber() : editorLocation().line
    }

    /// Where F4 opens the file, 1-based: the caret's line and column on the right side; a line of the left side
    /// stands for its place on the right. Without a caret, the line in view, as for Copy Path with Line Number.
    func editorLocation() -> (line: Int, column: Int) {
        guard let doc = document, case .text = doc.content else { return (1, 1) }
        if let sel = selection, let src = source(pane: sel.pane, row: sel.head.row) {
            return fileLocation(src, column: sel.head.column, doc)
        }
        let scroll = resolveScroll()
        let row = max(0, rowAt(.right, y: scroll.right + bounds.height * 0.3))
        guard let src = source(pane: .right, row: min(row, max(0, paneRowCount(.right) - 1))) else { return (1, 1) }
        if merge != nil { return fileLocation(src, column: 0, doc) }
        return (doc.rightLine(forLine: src.line, side: src.side) + 1, 1)
    }

    /// The lines the selection covers on one side (0-based), or the caret's line when nothing is selected. In the
    /// unified view, the side that has lines in the selection, the right one when both do.
    func selectedLines() -> (side: Side, range: ClosedRange<Int>)? {
        guard let doc = document, case .text = doc.content, let sel = selection else { return nil }
        var upper = sel.upper.row
        // A selection that ends at the very start of a line does not take that line.
        if upper > sel.lower.row, sel.upper.column == 0 { upper -= 1 }
        switch mode {
        case .sideBySide, .single:
            let side: Side = mode == .single ? .right : sel.pane
            let count = doc.buffer(side).lines.count
            guard count > 0 else { return nil }
            return (side, min(sel.lower.row, count - 1)...min(upper, count - 1))
        case .unified:
            let rows = doc.unifiedRows
            guard !rows.isEmpty else { return nil }
            var right: ClosedRange<Int>?, left: ClosedRange<Int>?
            for row in min(sel.lower.row, rows.count - 1)...min(upper, rows.count - 1) {
                let r = rows[row]
                if r.right >= 0 {
                    let line = Int(r.right)
                    right = right.map { min($0.lowerBound, line)...max($0.upperBound, line) } ?? line...line
                } else if r.left >= 0 {
                    let line = Int(r.left)
                    left = left.map { min($0.lowerBound, line)...max($0.upperBound, line) } ?? line...line
                }
            }
            if let right { return (.right, right) }
            return left.map { (.left, $0) }
        }
    }

    /// Every line the selection covers, each with its side (the unified view has both), or the caret's line.
    func selectedSourceLines() -> [(side: Side, line: Int)] {
        guard let sel = selection else { return [] }
        var upper = sel.upper.row
        // A selection that ends at the very start of a line does not take that line.
        if upper > sel.lower.row, sel.upper.column == 0 { upper -= 1 }
        return (sel.lower.row...upper).compactMap { source(pane: sel.pane, row: $0) }
    }

    /// The 1-based line numbers the selection covers, when it touches real lines.
    func selectedLineRange() -> ClosedRange<Int>? {
        guard let sel = selection, !sel.isEmpty else { return nil }
        var first: Int?, last: Int?
        for row in sel.lower.row...sel.upper.row {
            guard let src = source(pane: sel.pane, row: row) else { continue }
            // The result's lines as the file has them, with git's markers for a conflict still open (#178).
            let line = merge.map { src.side == $0.resultPane ? $0.text.merge.fileLine(ofRow: src.line) : src.line } ?? src.line
            if first == nil { first = line + 1 }
            last = line + 1
        }
        guard let first, let last else { return nil }
        return first...last
    }

    @objc func copy(_ sender: Any?) {
        guard let text = selectedText() else {
            // As in the IDE: with nothing selected in the text being edited, ⌘C copies the whole line.
            if let line = caretLineText() {
                pasteboard.clearContents()
                pasteboard.setString(line, forType: .string)
                lineClipboard = line
            }
            return
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lineClipboard = nil
    }

    override func selectAll(_ sender: Any?) {
        if let doc = document, editor != nil, mode != .sideBySide || selection?.pane != editSide.other {
            commitComposition()
            let lines = doc.buffer(editSide).lines, last = lines.count - 1
            guard last >= 0 else { return }
            selection = TextSelection(pane: editSide, anchor: rowPosition(TextPosition(row: 0, column: 0)),
                                      head: rowPosition(TextPosition(row: last, column: lines[last].utf16.count)))
            return
        }
        let side = selection?.pane ?? .right
        let count = paneRowCount(side)
        guard count > 0 else { return }
        selection = TextSelection(pane: side, anchor: TextPosition(row: 0, column: 0),
                                  head: TextPosition(row: count - 1, column: rowText(pane: side, row: count - 1).length))
    }

    // MARK: Keyboard

    /// ⌃⇥ goes from one of two texts to the other (#135). Taken here: a window makes it a step to its next view before
    /// any view gets it as a key press.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard editsBothSides, event.type == .keyDown, event.keyCode == 48, flags.subtracting(.shift) == .control,
              window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        takeSide(editSide.other)
        revealCaret()
        return true
    }

    /// The keys that scroll a text that cannot be typed in: the arrows up and down, Page Up and Page Down, Space, Home and End.
    static let scrollKeys: Set<UInt16> = [125, 126, 121, 116, 49, 115, 119]

    override func keyDown(with event: NSEvent) {
        if editor != nil, handleEditingKey(event) { return }
        guard let container else { super.keyDown(with: event); return }
        if Self.scrollKeys.contains(event.keyCode) { container.onUserScroll?() }
        let lh = codeFont.lineHeight
        let page = max(lh, bounds.height - lh * 2)
        let command = event.modifierFlags.contains(.command)
        switch event.keyCode {
        case 125: // down
            if command { container.scroll(toY: .greatestFiniteMagnitude, animated: true) } else { container.scrollBy(dx: 0, dy: lh * 3) }
        case 126: // up
            if command { container.scroll(toY: 0, animated: true) } else { container.scrollBy(dx: 0, dy: -lh * 3) }
        case 123: container.scrollBy(dx: -codeFont.charWidth * 8, dy: 0)
        case 124: container.scrollBy(dx: codeFont.charWidth * 8, dy: 0)
        case 121: container.scroll(toY: container.scrollY + page, animated: true)
        case 116: container.scroll(toY: container.scrollY - page, animated: true)
        case 49:
            container.scroll(toY: container.scrollY + (event.modifierFlags.contains(.shift) ? -page : page), animated: true)
        case 115: container.scroll(toY: 0, animated: true)
        case 119: container.scroll(toY: .greatestFiniteMagnitude, animated: true)
        case 53: delegate?.canvasDidRequestExit(self)
        default: super.keyDown(with: event)
        }
    }

    /// Only text that can be edited takes part in input methods; a read-only view gets keys as keys.
    override var inputContext: NSTextInputContext? { editor == nil ? nil : super.inputContext }

    /// Key bindings (arrows, ⌫, ↩, ⌥←…) come back from the text input system as standard commands.
    override func doCommand(by selector: Selector) {
        guard editor != nil else { super.doCommand(by: selector); return }
        if !performEditingCommand(selector) { NSSound.beep() }
    }

    override func becomeFirstResponder() -> Bool {
        invalidate(.selection)
        return true
    }

    override func resignFirstResponder() -> Bool {
        // Whatever an input method was composing goes in as typed, rather than being lost.
        commitComposition()
        invalidate(.selection)
        return true
    }
}

// MARK: - Scroll container

/// The transparent scroll view's document. It has no content of its own; it only gives the
/// scroll view something to scroll and forwards mouse input to the canvas underneath: one of two, with three panes (#178).
private final class ForwardingDocumentView: NSView {
    weak var container: CodeScrollContainer?
    /// The canvas the button went down on: the drag and the release are its, too, wherever the pointer goes.
    private weak var pressed: CodeCanvasView?
    /// The canvas the pointer was last over.
    private weak var hovered: CodeCanvasView?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        pressed = container?.canvas(at: event.locationInWindow)
        pressed?.handleMouseDown(event)
    }
    override func mouseDragged(with event: NSEvent) { (pressed ?? container?.canvas)?.handleMouseDragged(event) }
    override func mouseUp(with event: NSEvent) { (pressed ?? container?.canvas)?.handleMouseUp(event) }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let container else { return nil }
        let canvas = container.canvas(at: event.locationInWindow)
        container.menuCanvas = canvas
        canvas.noteContextMenu(event)
        return canvas.delegate?.canvasContextMenu(canvas)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // One area that follows the visible rect by itself. Replacing it each time AppKit asks (whenever anything
        // in the window changes, such as a hover card appearing) would report the pointer leaving and lose the hover.
        guard trackingAreas.isEmpty else { return }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseMoved(with event: NSEvent) {
        let canvas = container?.canvas(at: event.locationInWindow)
        if canvas !== hovered { hovered?.handleMouseMoved(nil) }
        hovered = canvas
        canvas?.handleMouseMoved(event)
    }
    override func mouseExited(with event: NSEvent) {
        // AppKit reports leaving by where the real pointer is, which a test run's queued moves never take there.
        if CodeCanvasView.keepsHoverOnExit { return }
        (hovered ?? container?.canvas)?.handleMouseMoved(nil)
        hovered = nil
    }
    override func magnify(with event: NSEvent) {
        guard let canvas = container?.canvas else { return }
        canvas.delegate?.canvasDidMagnify(canvas, by: event.magnification)
    }
    override func resetCursorRects() {
        guard let container, !container.canvas.isCovered else { return }
        // Stops short of the edges: the dividers around the viewer reach a few points over it,
        // and there the resize pointer has to win over the I-beam.
        let text = visibleRect.insetBy(dx: DividerGrip.grabWidth / 2 + 1, dy: DividerGrip.grabWidth / 2 + 1)
        // Out of sight (the viewer hidden, #43) or too small, nothing of it can be pointed at.
        guard !text.isNull, !text.isEmpty else { return }
        // Side by side, a strip between the sides drags the line between them.
        var rest = text
        for strip in container.strips {
            let (left, after) = rest.divided(atDistance: max(0, visibleRect.minX + strip.minX - rest.minX), from: .minXEdge)
            let (middle, right) = after.divided(atDistance: strip.width, from: .minXEdge)
            addCursorRect(left, cursor: .iBeam)
            addCursorRect(middle, cursor: ResizeAxis.columns.cursor)
            rest = right
        }
        addCursorRect(rest, cursor: .iBeam)
    }
}

/// Where the diff was being read before a layout change: the content row at the middle of the viewport, how far into
/// that row it was, or that the view was resting at its top or its end. Restoring it after the viewport, wrapping or
/// folding changed keeps the same lines under the eye while panels move.
struct ViewerReadingAnchor: Equatable, Sendable {
    enum Edge: String, Sendable {
        case top, bottom, center
    }

    var row: Int
    /// How far down the row's visual span the viewport's middle sat, from 0 to 1.
    var fraction: Double
    var edge: Edge
}

/// Hosts the canvas and supplies native scrolling (momentum, rubber-banding, scrollers).
final class CodeScrollContainer: NSView {
    let canvas = CodeCanvasView()
    /// When set, every layout pass puts the view back at this reading position and it is kept, so a step in a layout
    /// change, a window squeeze or a wrapping change cannot let the reading drift; the store clears it when the round
    /// is over.
    var pendingReadingAnchor: ViewerReadingAnchor?
    /// The third pane of a file in conflict (#178), the incoming version: a canvas right of `canvas`, under the same scroll
    /// view. Nil for anything else.
    private(set) var incoming: CodeCanvasView?
    /// How much of the room HEAD's version and the incoming one take in three panes; the result has the rest.
    private var paneShares = CodeScrollContainer.evenShares
    private static let evenShares: (ours: CGFloat, theirs: CGFloat) = (1 / 3, 1 / 3)
    /// The canvas a context menu was last asked for on.
    fileprivate(set) weak var menuCanvas: CodeCanvasView?
    let scrollView = OverscrollScrollView()
    private let spacer = ForwardingDocumentView()
    private let overscrollBar = OverscrollBar()
    private var overscroll = OverscrollStep()
    private var overscrollHint: OverscrollStep.Hint?
    private var overscrollTicker: Timer?

    func invalidateCanvasCursorRects() { window?.invalidateCursorRects(for: spacer) }
    private var animationTimer: Timer?
    /// Called when the user scrolls by hand, so keyboard navigation can re-anchor to the viewport.
    var onUserScroll: (() -> Void)?
    /// Called whenever the view shows another part of the text, for a view beside it to follow.
    var onScrolled: (() -> Void)?
    /// Where the left side now ends (nil unless side by side), for the titles above the sides to follow.
    var onDividerPlaced: ((CGFloat?) -> Void)?
    /// Where the result now ends in three panes (nil otherwise), for the titles too.
    var onIncomingPlaced: ((CGFloat?) -> Void)?
    /// The path of the file Next (1) or Previous (-1) File would show; nil at that end of the list.
    var neighbourFile: ((Int) -> String?)?
    /// Held past an end long enough: moves to the file beyond it (1 next, -1 previous).
    /// Without it, pulling past an end only rubber-bands.
    var onOverscroll: ((Int) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        canvas.container = self
        addSubview(canvas)

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        // The canvas draws its own sideways thumb, there whenever lines run past the side (#56).
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none
        scrollView.usesPredominantAxisScrolling = true
        spacer.container = self
        scrollView.documentView = spacer
        scrollView.wheelHandler = { [weak self] event, forward in
            guard let self else { return forward() }
            self.overscrollWheel(event, forward: forward)
        }
        addSubview(scrollView)
        addSubview(overscrollBar)

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipBoundsChanged),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(liveScrollStarted),
                                               name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// What each button of three panes (#178) does, as its tooltip: put where the buttons are once they have stood still.
    private var hintTimer: Timer?

    fileprivate func buttonsMoved() {
        hintTimer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.placeHints() } }
        RunLoop.main.add(timer, forMode: .common)
        hintTimer = timer
    }

    func placeHints() {
        spacer.removeAllToolTips()
        let origin = scrollView.contentView.bounds.origin
        for canvas in [canvas, incoming].compactMap({ $0 }) {
            for rect in canvas.mergeButtonRects {
                spacer.addToolTip(rect.offsetBy(dx: canvas.frame.minX + origin.x, dy: origin.y), owner: self, userData: nil)
            }
        }
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        let place = view.convert(point, to: nil), canvas = canvas(at: place)
        return canvas.mergeHint(at: canvas.convert(place, from: nil)) ?? ""
    }

    private var laidOutActions: [() -> Void] = []

    /// Runs `action` once the view has a real size (immediately if it already does).
    /// Scroll positions computed before the first layout pass would be meaningless.
    func whenLaidOut(_ action: @escaping () -> Void) {
        if bounds.height > 1 { action() } else { laidOutActions.append(action) }
    }

    override func layout() {
        super.layout()
        placeCanvases()
        scrollView.frame = bounds
        updateDocumentSize()
        if bounds.height > 1, let anchor = pendingReadingAnchor {
            applyReadingAnchor(anchor)
        }
        placeOverscrollBar()
        if bounds.height > 1, !laidOutActions.isEmpty {
            let actions = laidOutActions
            laidOutActions = []
            actions.forEach { $0() }
        }
    }

    /// How far the text can scroll sideways.
    var sidewaysRoom: CGFloat { max(0, spacer.frame.width - bounds.width) }

    /// The line between the sides moved, or there is a document or mode with or without one: the pointer over it changes.
    func dividerMoved() {
        window?.invalidateCursorRects(for: spacer)
        onDividerPlaced?(canvas.dividerRect?.minX)
        onIncomingPlaced?(incoming?.frame.minX)
    }

    // MARK: Three panes (#178)

    /// The canvas under a point of the window.
    func canvas(at locationInWindow: CGPoint) -> CodeCanvasView {
        guard let incoming, convert(locationInWindow, from: nil).x >= incoming.frame.minX else { return canvas }
        return incoming
    }

    /// The canvas whose text was clicked last, or the caret moved in: with three panes the incoming version has its own.
    var activeCanvas: CodeCanvasView {
        if let incoming, incoming.selection != nil || window?.firstResponder === incoming { return incoming }
        return canvas
    }

    /// The strips between the panes, which drag the lines between them.
    var strips: [CGRect] {
        [canvas, incoming].compactMap { canvas in canvas?.dividerRect.map { $0.offsetBy(dx: canvas!.frame.minX, dy: 0) } }
    }

    /// Whether three panes have room for some code each. Not known before the view has a size: then they have.
    var fitsThreePanes: Bool {
        guard bounds.width > 1 else { return true }
        let width = canvas.codeFont.charWidth
        return bounds.width >= 3 * (4 * width + 30 + 24 * width) + canvas.connectorWidth * 2 + canvas.rulerWidth
    }

    /// Shows the incoming version beside the other two, or takes it away.
    private func showIncoming(_ threeWay: ThreeWayText?) {
        guard let threeWay else {
            guard let incoming else { return }
            let hadKeyboard = window?.firstResponder === incoming
            canvas.partner = nil
            self.incoming = nil
            incoming.removeFromSuperview()
            if hadKeyboard { window?.makeFirstResponder(canvas) }
            return
        }
        let incoming = self.incoming ?? {
            let made = CodeCanvasView()
            addSubview(made, positioned: .above, relativeTo: canvas)
            self.incoming = made
            canvas.partner = made
            return made
        }()
        incoming.setDocument(threeWay.incoming, mode: .sideBySide, incomingOf: threeWay)
    }

    /// The canvas has the whole view, or shares it with the incoming version: that one's canvas starts where the result
    /// ends, with the strip between them, and has the ruler at its right.
    private func placeCanvases() {
        guard let incoming else {
            if canvas.frame != bounds { canvas.frame = bounds }
            return
        }
        let room = paneRoom, least = leastPane
        let ours = min(max((room * paneShares.ours).rounded(), least), room - least * 2)
        let theirs = min(max((room * paneShares.theirs).rounded(), least), room - ours - least)
        let resultEnd = max(0, bounds.width - canvas.rulerWidth - canvas.connectorWidth - theirs)
        canvas.mergePaneWidth = ours
        let first = CGRect(x: 0, y: 0, width: resultEnd, height: bounds.height)
        let second = CGRect(x: resultEnd, y: 0, width: bounds.width - resultEnd, height: bounds.height)
        if canvas.frame != first { canvas.frame = first }
        if incoming.frame != second { incoming.frame = second }
    }

    /// What three panes share.
    private var paneRoom: CGFloat { max(0, bounds.width - canvas.rulerWidth - canvas.connectorWidth * 2) }
    private var leastPane: CGFloat { min(floor(paneRoom / 3), max(canvas.leastPaneWidth, incoming?.leastPaneWidth ?? 0)) }

    /// A strip was dragged: `x` is where the pane left of it ends, in the canvas the strip is in. The pane beyond the result
    /// keeps its width.
    fileprivate func moveBorder(of strip: CodeCanvasView, to x: CGFloat) {
        let room = paneRoom, least = leastPane
        guard let incoming, room > 0 else { return }
        if strip === canvas {
            let theirs = incoming.frame.width - canvas.rulerWidth - canvas.connectorWidth
            paneShares.ours = min(max(x, least), room - theirs - least) / room
        } else {
            let theirs = incoming.frame.width - canvas.rulerWidth - canvas.connectorWidth - x
            paneShares.theirs = min(max(theirs, least), room - canvas.mergePaneWidth - least) / room
        }
        updateDocumentSize()
        dividerMoved()
    }

    /// A double click on a strip: the three share the room evenly again.
    fileprivate func evenPanes() {
        paneShares = Self.evenShares
        updateDocumentSize()
        dividerMoved()
    }

    var scrollY: CGFloat { scrollView.contentView.bounds.origin.y }
    private var maxScrollY: CGFloat { max(0, spacer.frame.height - scrollView.contentView.bounds.height) }
    private var maxScrollX: CGFloat { max(0, spacer.frame.width - scrollView.contentView.bounds.width) }

    func updateDocumentSize() {
        // The font or the document may have changed how much room a side keeps for itself.
        placeCanvases()
        onDividerPlaced?(canvas.dividerRect?.minX)
        onIncomingPlaced?(incoming?.frame.minX)
        let size = canvas.documentSize(viewport: bounds.size)
        if spacer.frame.size != size {
            spacer.setFrameSize(size)
            // Shrinking the document can leave the clip view past the new end.
            let origin = scrollView.contentView.bounds.origin
            let clamped = CGPoint(x: min(origin.x, maxScrollX), y: min(origin.y, maxScrollY))
            if clamped != origin { setOrigin(clamped) }
        }
    }

    @objc private func clipBoundsChanged() {
        moveCanvases()
        placeOverscrollBar()
        onScrolled?()
    }

    @objc private func liveScrollStarted() {
        animationTimer?.invalidate()
        animationTimer = nil
        onUserScroll?()
    }

    private func setOrigin(_ point: CGPoint) {
        scrollView.contentView.scroll(to: point)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        moveCanvases()
    }

    private func moveCanvases() {
        canvas.scrollOrigin = scrollView.contentView.bounds.origin
        incoming?.scrollOrigin = canvas.scrollOrigin
    }

    /// Ends any hold at an end of the diff and takes the bar away.
    func stopOverscroll() {
        overscroll.resetHold()
        showOverscroll(nil)
    }

    /// Replaces the document. `preserveScroll` keeps the viewport where it was (used for live reloads).
    func show(_ doc: DiffDocument?, mode: CodeCanvasView.Mode, preserveScroll: Bool) {
        animationTimer?.invalidate()
        stopOverscroll()
        let origin = scrollView.contentView.bounds.origin
        showIncoming(doc?.threeWay)
        canvas.setDocument(doc, mode: mode, keepFolds: preserveScroll)
        updateDocumentSize()
        if preserveScroll {
            setOrigin(CGPoint(x: min(origin.x, maxScrollX), y: min(origin.y, maxScrollY)))
        } else {
            setOrigin(.zero)
        }
    }

    func setMode(_ mode: CodeCanvasView.Mode) {
        canvas.setMode(mode)
        updateDocumentSize()
    }

    /// Where the viewport is: kept by a tab when it is left, and put back when it comes back (#120).
    var scrollOrigin: CGPoint { scrollView.contentView.bounds.origin }

    func restore(origin: CGPoint) {
        animationTimer?.invalidate()
        setOrigin(CGPoint(x: min(max(0, origin.x), maxScrollX), y: min(max(0, origin.y), maxScrollY)))
    }

    /// Scrolls sideways to `x`, keeping the lines shown.
    func scroll(toX x: CGFloat) {
        animationTimer?.invalidate()
        let origin = scrollView.contentView.bounds.origin
        setOrigin(CGPoint(x: min(max(0, x), maxScrollX), y: origin.y))
    }

    func scrollBy(dx: CGFloat, dy: CGFloat) {
        animationTimer?.invalidate()
        let origin = scrollView.contentView.bounds.origin
        setOrigin(CGPoint(x: min(max(0, origin.x + dx), maxScrollX), y: min(max(0, origin.y + dy), maxScrollY)))
    }

    func scroll(toY target: CGFloat, animated: Bool) {
        animationTimer?.invalidate()
        animationTimer = nil
        let destination = min(max(0, target), maxScrollY)
        let start = scrollView.contentView.bounds.origin
        guard animated, abs(destination - start.y) > 1, window != nil else {
            setOrigin(CGPoint(x: start.x, y: destination))
            return
        }
        // A short ease-out; long jumps are capped so they still feel instant.
        let began = CACurrentMediaTime()
        let duration = 0.16
        let from = abs(destination - start.y) > 2400 ? destination - (destination > start.y ? 2400 : -2400) : start.y
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] timer in
            let t = min(1, (CACurrentMediaTime() - began) / duration)
            MainActor.assumeIsolated {
                guard let self else { return }
                let eased = 1 - pow(1 - t, 3)
                self.setOrigin(CGPoint(x: self.scrollView.contentView.bounds.origin.x, y: from + (destination - from) * eased))
                if t >= 1 { self.animationTimer = nil }
            }
            if t >= 1 || self == nil { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    /// Scrolls so `row` sits `fraction` of the way down the viewport.
    func scroll(toRow row: Int, fraction: CGFloat = 0.25, animated: Bool) {
        scroll(toY: canvas.scrollY(forRow: row) - bounds.height * fraction, animated: animated)
    }

    /// Row currently at the top of the viewport.
    var topRow: Int { canvas.row(atScrollY: scrollY) }
    var visibleRowCount: Int { Int(bounds.height / canvas.codeFont.lineHeight) }

    /// Whether `row` is in view with at least `above` line heights over it and `below` under it.
    func shows(row: Int, above: Int, below: Int) -> Bool {
        guard canvas.wrapsLines else { return row >= topRow + above && row <= topRow + visibleRowCount - below }
        let lh = canvas.codeFont.lineHeight
        let y = canvas.scrollY(forRow: row) - scrollY
        return y >= CGFloat(above) * lh && y <= bounds.height - CGFloat(below) * lh
    }

    // MARK: Remembering where the diff is being read

    /// The content row at the middle of the viewport (or the edge the view rests at). Taken before a layout change
    /// and put back with `applyReadingAnchor` after the new frame has been laid out.
    func captureReadingAnchor() -> ViewerReadingAnchor? {
        guard bounds.height > 1, canvas.rowCount > 0 else { return nil }
        let maxY = maxScrollY
        guard maxY > 1 else { return ViewerReadingAnchor(row: 0, fraction: 0, edge: .top) }
        let origin = scrollView.contentView.bounds.origin
        if origin.y <= 1 { return ViewerReadingAnchor(row: 0, fraction: 0, edge: .top) }
        if maxY - origin.y <= 1 { return ViewerReadingAnchor(row: canvas.rowCount, fraction: 1, edge: .bottom) }
        let center = origin.y + bounds.height / 2
        let row = min(max(0, canvas.row(atScrollY: center)), canvas.rowCount - 1)
        let start = canvas.scrollY(forRow: row)
        let end: CGFloat
        if row + 1 < canvas.rowCount {
            end = canvas.scrollY(forRow: row + 1)
        } else {
            end = start + canvas.codeFont.lineHeight
        }
        let span = end - start
        let fraction = span > 0.5 ? Double(min(max((center - start) / span, 0), 1)) : 0
        return ViewerReadingAnchor(row: row, fraction: fraction, edge: .center)
    }

    /// Puts the viewport back on the anchored content row (or its resting edge) in the geometry that is laid out now.
    func applyReadingAnchor(_ anchor: ViewerReadingAnchor) {
        guard bounds.height > 1 else { return }
        let x = min(max(0, scrollView.contentView.bounds.origin.x), maxScrollX)
        switch anchor.edge {
        case .top:
            setOrigin(CGPoint(x: x, y: 0))
        case .bottom:
            setOrigin(CGPoint(x: x, y: maxScrollY))
        case .center:
            let count = canvas.rowCount
            guard count > 0 else { return setOrigin(CGPoint(x: x, y: 0)) }
            let row = min(max(0, anchor.row), count - 1)
            let start = canvas.scrollY(forRow: row)
            let end: CGFloat
            if row + 1 < count {
                end = canvas.scrollY(forRow: row + 1)
            } else {
                end = start + canvas.codeFont.lineHeight
            }
            let middle = start + CGFloat(min(max(anchor.fraction, 0), 1)) * max(0, end - start)
            let y = min(max(0, middle - bounds.height / 2), maxScrollY)
            setOrigin(CGPoint(x: x, y: y))
        }
    }

    // MARK: Holding past an end

    /// Height of the bar once it is out: room for the file's name.
    private static let overscrollBarHeight: CGFloat = 34

    private var overscrollGeometry: OverscrollStep.Geometry {
        OverscrollStep.Geometry(offset: scrollView.contentView.bounds.origin.y, maxOffset: maxScrollY)
    }

    /// Every scroll event the person makes passes here; scrolls the program makes never do.
    private func overscrollWheel(_ event: NSEvent, forward: () -> Void) {
        guard onOverscroll != nil else { return forward() }
        let input = Self.overscrollEvent(event)
        let outcome = overscroll.handle(input, before: overscrollGeometry, scroll: {
            forward()
            return overscrollGeometry
        }, neighbour: { neighbourFile?($0.delta) })
        applyOverscroll(outcome)
    }

    private static func overscrollEvent(_ event: NSEvent) -> OverscrollStep.Event {
        let phase: OverscrollStep.Phase
        switch event.phase {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: phase = .ended
        case .cancelled: phase = .cancelled
        case .mayBegin: phase = .mayBegin
        case .stationary: phase = .stationary
        default: phase = .none
        }
        return OverscrollStep.Event(phase: phase, isMomentum: !event.momentumPhase.isEmpty, deltaX: event.scrollingDeltaX,
                                    deltaY: event.scrollingDeltaY, time: event.timestamp)
    }

    private func applyOverscroll(_ outcome: OverscrollStep.Outcome) {
        guard let edge = outcome.trigger else { return showOverscroll(outcome.hint) }
        showOverscroll(nil)
        // Back to rest first, so the next file does not come in stretched.
        scroll(toY: edge == .top ? 0 : maxScrollY, animated: false)
        onOverscroll?(edge.delta)
    }

    private func showOverscroll(_ hint: OverscrollStep.Hint?) {
        guard hint != overscrollHint else { return }
        overscrollHint = hint
        overscrollBar.isHidden = hint == nil
        guard let hint else {
            overscrollTicker?.invalidate()
            overscrollTicker = nil
            return
        }
        overscrollBar.show(hint)
        overscrollBar.alphaValue = hint.opacity
        placeOverscrollBar()
        startOverscrollTicker()
    }

    /// While an end is held the time moves the bar on: resting fingers and a stopped wheel send no events.
    private func startOverscrollTicker() {
        guard overscrollTicker == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return }
                let outcome = self.overscroll.tick(at: ProcessInfo.processInfo.systemUptime, geometry: self.overscrollGeometry)
                self.applyOverscroll(outcome)
            }
            if self == nil { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        overscrollTicker = timer
    }

    /// The bar comes out from the end, and fills whatever more the rubber band opens.
    private func placeOverscrollBar() {
        guard let hint = overscrollHint else { return }
        let stretch = overscrollGeometry.stretch(at: hint.edge)
        let height = min(max(hint.shown * Self.overscrollBarHeight, stretch), bounds.height)
        let y = hint.edge == .top ? 0 : bounds.height - height
        overscrollBar.frame = CGRect(x: 0, y: y, width: bounds.width, height: height)
    }
}

/// Hands each scroll event to its owner, which decides whether the scroll view gets it.
final class OverscrollScrollView: NSScrollView {
    /// Called with the event and a closure that gives it to the scroll view.
    var wheelHandler: ((NSEvent, () -> Void) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        guard let wheelHandler else { return super.scrollWheel(with: event) }
        wheelHandler(event) { super.scrollWheel(with: event) }
    }
}

/// The strip at an end of the diff that names the file a pull past it leads to. Only drawn: the pointer passes through.
private final class OverscrollBar: NSView {
    /// How much of the accent the bar has before it fills, and where it has filled.
    private static let restDepth: CGFloat = 0.25
    private static let fullDepth: CGFloat = 0.5
    private var hint: OverscrollStep.Hint?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ hint: OverscrollStep.Hint) {
        self.hint = hint
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let hint else { return }
        // The bar lies over the code: opaque under the tint, so the name reads.
        Palette.panel.setFill()
        bounds.fill()
        Palette.accent.withAlphaComponent(Self.restDepth).setFill()
        bounds.fill()
        // How long the end has been held fills the bar with the deeper colour, from the end of the view inwards.
        let filled = bounds.height * hint.progress
        let fill = CGRect(x: 0, y: hint.edge == .top ? 0 : bounds.maxY - filled, width: bounds.width, height: filled)
        // Over the lighter colour this much more makes up the deeper one.
        let more = (Self.fullDepth - Self.restDepth) / (1 - Self.restDepth)
        Palette.accent.withAlphaComponent(more).setFill()
        fill.fill(using: .sourceOver)
        let text = (hint.edge == .top ? "↑  " : "↓  ") + hint.neighbour
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingMiddle
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small), weight: .medium)
        let color = Palette.textPrimary.withAlphaComponent(hint.shown)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let line = CGRect(x: 16, y: (bounds.height - lineHeight) / 2, width: max(0, bounds.width - 32), height: lineHeight)
        (text as NSString).draw(with: line, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
}
