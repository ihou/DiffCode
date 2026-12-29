import Foundation

// The file lists as they are drawn, kept from one drawing to the next. A repository can have tens of thousands of new
// files (#121): sorting them into folders again each time the list is drawn would hold the window up for seconds.

/// Numbers that no two values share. A value takes a new one at each write, so what was worked out from it can be kept
/// for as long as the number stays the same.
@MainActor
enum ListVersion {
    private static var last = 0
    static func next() -> Int {
        last += 1
        return last
    }
}

/// What a list was made from: while all of it is the same, so are the rows.
struct ListingKey: Equatable {
    /// One repository's files in the list.
    struct Part: Equatable {
        var project: UUID
        /// Of the value the files are in.
        var version: Int
        var isStaging = false
        var title = ""
        var collapsed: Set<String>
        /// The folder the rows start at, "" for the repository's top.
        var from = ""
        var onlyConflicts = false
        /// The tests and the images are under headers of their own.
        var filesApart = false
    }

    var parts: [Part]
    var flat: Bool
    /// Folders, one row each, or the repository's modules.
    var grouping: ChangeTree.Grouping
    var filter: FileFilter = ""
    /// The headers of repositories folded in a group's list (#32).
    var folded: Set<String> = []
}

/// A list's rows, and which files are under each.
struct ChangeListing {
    var rows: [ChangeRow]
    /// In the order of the key's parts.
    var files: [FilesByPlace] = []
}

/// Keeps what a view made last, for as long as it would come out the same. Held in the view's state, so it goes with
/// the view.
@MainActor
final class Kept<Key: Equatable, Value> {
    private var last: (key: Key, value: Value)?

    func value(for key: Key, make: () -> Value) -> Value {
        if let last, last.key == key { return last.value }
        let value = make()
        last = (key, value)
        return value
    }
}

/// The files a list shows, by group and then by path, so that those under a folder are next to each other and found
/// without going through all of them.
struct FilesByPlace {
    /// The list of changes this was made from, which the places are in. Never the repository's own of the moment: SwiftUI
    /// draws a row once more as its list goes away, when a commit has already taken the files out of that one (#159).
    private let changes: [FileChange]
    private let order: [Int32]
    /// The rank of each change's group.
    private let ranks: [UInt8]

    /// - Parameter split: the list has its files under group headers, as `ChangeTree.rows` takes it, `from` and
    ///   `filesApart` too.
    init(changes: [FileChange], filter: FileFilter, split: Bool, from: String = "", filesApart: Bool = false) {
        let finder = filter.finder
        let ranks = changes.map { change in
            let kind = filesApart ? ApartKind.of(change) : nil
            if kind != nil, change.stage == nil { return Self.rank(ofList: nil, kind) }
            return Self.rank(ofList: split ? ChangeTree.group(of: change) : "c", kind)
        }
        var order = (0..<Int32(changes.count)).filter { finder.keeps(ChangeTree.path(changes[Int($0)].path, from: from)) }
        order.sort { a, b in
            let (first, second) = (ranks[Int(a)], ranks[Int(b)])
            return first == second ? Self.compare(changes[Int(a)].path, changes[Int(b)].path) < 0 : first < second
        }
        self.changes = changes
        self.order = order
        self.ranks = ranks
    }

    /// What is set apart at the end of a list of the staging-area mode comes right after its other files.
    /// nil for what is set apart from the whole list.
    private static func rank(ofList list: String?, _ kind: ApartKind?) -> UInt8 {
        let first: UInt8 = switch list {
        case "staged", "c": 0
        case "changes": 1
        case "unversioned": 2
        default: 3
        }
        return first * ranksOfList + UInt8(kind.flatMap(ApartKind.allCases.firstIndex(of:)).map { $0 + 1 } ?? 0)
    }

    private static func rank(ofGroup group: String) -> UInt8 {
        let kind = ChangeTree.apartKind(ofGroup: group), dot = group.firstIndex(of: ".")
        return rank(ofList: dot.map { String(group[..<$0]) } ?? (kind == nil ? group : nil), kind)
    }

    /// A list has its files, and then those of each kind set apart.
    private static let ranksOfList = UInt8(ApartKind.allCases.count + 1)

    /// Byte by byte, so that every path under a folder comes right after the last one: the order of the language does
    /// not keep that promise.
    private static func compare(_ a: String, _ b: String) -> Int32 {
        let compared = a.utf8.withContiguousStorageIfAvailable { a in
            b.utf8.withContiguousStorageIfAvailable { b in
                let order = memcmp(a.baseAddress!, b.baseAddress!, min(a.count, b.count))
                return order == 0 ? Int32(clamping: a.count - b.count) : order
            }
        }
        if let compared = compared ?? nil { return compared }
        return a.utf8.elementsEqual(b.utf8) ? 0 : (a.utf8.lexicographicallyPrecedes(b.utf8) ? -1 : 1)
    }

    /// The first place in `range` where `isBefore` no longer holds.
    private func firstPlace(in range: Range<Int>, where isBefore: (Int) -> Bool) -> Int {
        var (low, high) = (range.lowerBound, range.upperBound)
        while low < high {
            let middle = (low + high) / 2
            if isBefore(Int(order[middle])) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The files under a folder's or a group's row, or all of them for nil (a repository's header).
    func files(under row: String?) -> some Collection<FileChange> {
        places(under: row).lazy.map { changes[Int($0)] }
    }

    private func places(under row: String?) -> ArraySlice<Int32> {
        guard let row else { return order[...] }
        func within(_ group: String, andApart: Bool) -> Range<Int> {
            let rank = Self.rank(ofGroup: group)
            let last = andApart && rank % Self.ranksOfList == 0 ? rank + Self.ranksOfList - 1 : rank
            let start = firstPlace(in: order.indices) { ranks[$0] < rank }
            return start..<firstPlace(in: start..<order.endIndex) { ranks[$0] <= last }
        }
        if row.hasPrefix("g:") { return order[within(String(row.dropFirst(2)), andApart: true)] }
        guard let (group, folder) = ChangeTree.directory(ofID: row) else { return [] }
        let range = within(group, andApart: false)
        let prefix = folder + "/"
        let start = firstPlace(in: range) { Self.compare(changes[$0].path, prefix) < 0 }
        return order[start..<firstPlace(in: start..<range.upperBound) { changes[$0].path.utf8.starts(with: prefix.utf8) }]
    }

    /// A folder's or a group's tick: whether all, some or none of the files under it go in.
    func inclusion(of row: String?, file: (FileChange) -> Inclusion) -> Inclusion {
        let files = files(under: row)
        guard let first = files.first.map(file) else { return .off }
        return files.allSatisfy { file($0) == first } ? first : .mixed
    }
}
