import CoreText
import Foundation

/// Soft wrapping for the code canvas: where long lines break into visual rows, and where every row of each pane
/// starts once rows can be more than one line tall.
///
/// Positions are counted in visual rows ("units"); a unit is one line height. Without wrapping a row is one unit,
/// and the canvas does not use this at all.
///
/// Side by side, a pair of lines in an unchanged run is as tall as the taller of the two, so unchanged code stays
/// level across the divider. A change keeps each side's own heights and spans the taller side, the way it spans
/// the side with more lines when nothing wraps.
final class WrapLayout {
    /// The width each side's breaks were found for; negative when they have to be found again.
    var widths: [CGFloat] = [-1, -1]
    /// Per side, per line: where each visual row after the first starts (UTF-16 offsets), or nil for one row.
    var breaks: [[[Int32]?]] = [[], []]

    /// The rows below are out of date (the breaks, the hunks or the mode changed).
    var needsLayout = true
    private(set) var sideBySide = false
    /// Per pane, the unit at which each row starts, plus the total at the end.
    private(set) var tops: [[Int]] = [[0], [0]]
    /// Side by side: the unit at which each segment starts, plus the total at the end.
    private(set) var segmentStarts: [Int] = [0]
    /// Side by side: the segment each hunk is.
    private var hunkSegments: [Int] = []
    /// Units in the whole scroll space.
    private(set) var total = 0

    func reset() {
        widths = [-1, -1]
        breaks = [[], []]
        needsLayout = true
    }

    /// Visual rows a line of a side takes.
    func rows(_ side: Side, _ line: Int) -> Int {
        let lines = breaks[side.rawValue]
        guard line >= 0, line < lines.count, let b = lines[line] else { return 1 }
        return b.count + 1
    }

    /// Where visual row `sub` of a line starts and ends (UTF-16 offsets; the last row ends at `Int.max`).
    func span(_ side: Side, _ line: Int, sub: Int) -> Range<Int> {
        let lines = breaks[side.rawValue]
        guard line >= 0, line < lines.count, let b = lines[line] else { return 0..<Int.max }
        let start = sub <= 0 ? 0 : Int(b[min(sub, b.count) - 1])
        let end = sub < b.count ? Int(b[max(0, sub)]) : Int.max
        return start..<end
    }

    /// The visual row of a line that `column` is on: a column at a break starts the next row.
    func sub(_ side: Side, _ line: Int, column: Int) -> Int {
        let lines = breaks[side.rawValue]
        guard line >= 0, line < lines.count, let b = lines[line] else { return 0 }
        var lo = 0, hi = b.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if Int(b[mid]) <= column { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // MARK: Rows

    private func paneIndex(_ pane: Side) -> Int { sideBySide ? pane.rawValue : 1 }

    func top(_ pane: Side, _ row: Int) -> Int {
        let t = tops[paneIndex(pane)]
        return t[min(max(0, row), t.count - 1)]
    }

    func paneTotal(_ pane: Side) -> Int { tops[paneIndex(pane)].last ?? 0 }

    /// The row a unit falls in. Past either end it counts on in single units, as rows would without wrapping.
    func row(_ pane: Side, atUnit unit: Int) -> Int {
        let t = tops[paneIndex(pane)]
        let count = t.count - 1
        if unit < 0 { return unit }
        if unit >= t[count] { return count + (unit - t[count]) }
        var lo = 0, hi = count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if t[mid] <= unit { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    // MARK: Building

    func build(_ doc: DiffDocument, mode: CodeCanvasView.Mode) {
        needsLayout = false
        sideBySide = mode == .sideBySide
        func prefix(_ heights: [Int]) -> [Int] {
            var result = [Int](repeating: 0, count: heights.count + 1)
            for (i, h) in heights.enumerated() { result[i + 1] = result[i] + h }
            return result
        }
        switch mode {
        case .single:
            tops = [[0], prefix((0..<doc.right.lines.count).map { rows(.right, $0) })]
            total = tops[1].last ?? 0
            segmentStarts = [0]
            hunkSegments = []
        case .unified:
            tops = [[0], prefix(doc.unifiedRows.map { $0.kind == .removed ? rows(.left, Int($0.left)) : rows(.right, Int($0.right)) })]
            total = tops[1].last ?? 0
            segmentStarts = [0]
            hunkSegments = []
        case .sideBySide:
            var left = (0..<doc.left.lines.count).map { rows(.left, $0) }
            var right = (0..<doc.right.lines.count).map { rows(.right, $0) }
            for s in doc.segments where s.hunk < 0 {
                for k in 0..<min(s.leftCount, s.rightCount) {
                    let l = s.leftStart + k, r = s.rightStart + k
                    guard l < left.count, r < right.count else { break }
                    let height = max(left[l], right[r])
                    left[l] = height
                    right[r] = height
                }
            }
            tops = [prefix(left), prefix(right)]
            var starts: [Int] = []
            starts.reserveCapacity(doc.segments.count + 1)
            hunkSegments = [Int](repeating: 0, count: doc.hunks.count)
            var v = 0
            for (index, s) in doc.segments.enumerated() {
                starts.append(v)
                if s.hunk >= 0, s.hunk < hunkSegments.count { hunkSegments[s.hunk] = index }
                v += max(top(.left, s.leftStart + s.leftCount) - top(.left, s.leftStart),
                         top(.right, s.rightStart + s.rightCount) - top(.right, s.rightStart))
            }
            starts.append(v)
            segmentStarts = starts
            total = v
        }
    }

    // MARK: Side-by-side scroll mapping

    private func segment(atUnit v: Double) -> Int {
        var lo = 0, hi = max(0, segmentStarts.count - 2)
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if Double(segmentStarts[mid]) <= v { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// Fractional unit positions in each pane for a unit of the scroll space (as `DiffDocument.panePositions`).
    func panePositions(_ doc: DiffDocument, forUnit v: Double) -> (left: Double, right: Double) {
        guard !doc.segments.isEmpty, segmentStarts.count == doc.segments.count + 1 else { return (0, 0) }
        let i = segment(atUnit: v)
        let s = doc.segments[i]
        let start = segmentStarts[i], span = segmentStarts[i + 1] - start
        let t = span > 0 ? min(1, max(0, (v - Double(start)) / Double(span))) : 0
        let l0 = top(.left, s.leftStart), l1 = top(.left, s.leftStart + s.leftCount)
        let r0 = top(.right, s.rightStart), r1 = top(.right, s.rightStart + s.rightCount)
        return (Double(l0) + t * Double(l1 - l0), Double(r0) + t * Double(r1 - r0))
    }

    /// The unit of the scroll space that a row of the scroll space without wrapping (a virtual line side by side,
    /// a row otherwise) has moved to.
    func unit(forRow row: Double, _ doc: DiffDocument) -> Double {
        guard sideBySide else {
            let r = Int(floor(row))
            return Double(top(.right, r)) + (row - Double(r)) * Double(top(.right, r + 1) - top(.right, r))
        }
        guard !doc.segments.isEmpty, segmentStarts.count == doc.segments.count + 1 else { return 0 }
        var lo = 0, hi = doc.segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if Double(doc.segments[mid].virtualStart) <= row { lo = mid } else { hi = mid - 1 }
        }
        let s = doc.segments[lo]
        let t = s.span > 0 ? min(1, max(0, (row - Double(s.virtualStart)) / Double(s.span))) : 0
        return Double(segmentStarts[lo]) + t * Double(segmentStarts[lo + 1] - segmentStarts[lo])
    }

    /// The other way: the row of the scroll space without wrapping at a unit.
    func row(forUnit v: Double, _ doc: DiffDocument) -> Double {
        guard sideBySide else { return Double(row(.right, atUnit: Int(floor(v)))) }
        guard !doc.segments.isEmpty, segmentStarts.count == doc.segments.count + 1 else { return 0 }
        let i = segment(atUnit: v)
        let s = doc.segments[i]
        let start = segmentStarts[i], span = segmentStarts[i + 1] - start
        let t = span > 0 ? min(1, max(0, (v - Double(start)) / Double(span))) : 0
        return Double(s.virtualStart) + t * Double(s.span)
    }

    /// Where a hunk starts in the scroll space and how many units it spans there.
    func hunkUnits(_ index: Int, row: Int, _ doc: DiffDocument) -> (start: Int, span: Int) {
        if sideBySide {
            guard index < hunkSegments.count, hunkSegments[index] + 1 < segmentStarts.count else { return (0, 0) }
            let s = hunkSegments[index]
            return (segmentStarts[s], segmentStarts[s + 1] - segmentStarts[s])
        }
        let hunk = doc.hunks[index]
        let start = top(.right, row)
        return (start, top(.right, row + hunk.leftCount + hunk.rightCount) - start)
    }

    // MARK: Breaking lines

    private static func isSpace(_ c: unichar) -> Bool { c == 32 || c == 9 }

    /// CJK characters and their punctuation, between which a line may break.
    private static func isIdeographic(_ c: unichar) -> Bool {
        (c >= 0x2E80 && c <= 0x9FFF) || (c >= 0xAC00 && c <= 0xD7AF) || (c >= 0xF900 && c <= 0xFAFF) || (c >= 0xFF00 && c <= 0xFFEF)
    }

    /// Where a laid-out line breaks to fit `width`: after a space when there is one on the row, else between two
    /// characters. Nil when it fits. Assumes left-to-right text, as code nearly always is.
    static func breaks(of line: CTLine, text: NSString, width: CGFloat) -> [Int32]? {
        let length = min(text.length, CTLineGetStringRange(line).length)
        let total = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        guard length > 1, total > width, width > 0 else { return nil }
        func offset(_ i: Int) -> CGFloat { CTLineGetOffsetForStringIndex(line, i, nil) }
        var result: [Int32] = []
        var start = 0, startX: CGFloat = 0
        while total - startX > width, result.count < 20_000 {
            // The furthest index whose text still fits on this row.
            var lo = start + 1, hi = length
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if offset(mid) - startX <= width { lo = mid } else { hi = mid - 1 }
            }
            var i = lo
            guard i < length else { break }
            // Whole characters only; a row takes at least one.
            let composed = text.rangeOfComposedCharacterSequence(at: i)
            i = composed.location > start ? composed.location : NSMaxRange(composed)
            guard i < length else { break }
            if isSpace(text.character(at: i)) {
                // Spaces at the break hang off the end of the row rather than start the next.
                while i < length, isSpace(text.character(at: i)) { i += 1 }
                guard i < length else { break }
            } else {
                // After a space, or on either side of a CJK character: those scripts break between characters.
                var j = i
                while j > start, !isSpace(text.character(at: j - 1)), !isIdeographic(text.character(at: j - 1)),
                      !isIdeographic(text.character(at: j)) { j -= 1 }
                if j > start { i = j }
            }
            result.append(Int32(i))
            start = i
            startX = offset(i)
        }
        return result.isEmpty ? nil : result
    }
}
