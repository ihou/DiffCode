import AppKit

/// Compare Text (#135): two texts of the user's own on the two sides, both of them edited as a file is, and the diff
/// following. No file, no repository: nothing here is saved.
///
/// Compare Files (#174) is the same with two files read in. What is typed over them stays in the window, which says so,
/// and a file written elsewhere meanwhile is read again on the way back. One can be replaced with the other (#201,
/// `Overwriting`); nothing else changes them.
extension ViewerModel {
    /// What the viewer knows of the two texts besides the text.
    @MainActor
    final class Texts {
        /// The session of each side; exchanged, a text keeps its own.
        let sessions: [EditorSession]
        fileprivate(set) var files: [ReadIn?] = [nil, nil]
        fileprivate(set) var ignoreWhitespace: Bool
        /// Two files were read in: once they are compared, their first difference is shown.
        fileprivate(set) var showsFirst = false
        /// Files read before the window had a canvas to put them in.
        fileprivate(set) var waiting: [(file: TextComparison.FileText, side: Side)] = []
        /// The computers files are being read from (#197).
        fileprivate(set) var computers: [String] = []

        fileprivate init(_ document: DiffDocument, ignoreWhitespace: Bool) {
            sessions = [Side.left, .right].map { EditorSession(looseText: $0, of: document) }
            self.ignoreWhitespace = ignoreWhitespace
        }

        func session(_ side: Side) -> EditorSession { sessions.first { $0.side == side } ?? sessions[0] }
    }

    /// The file a side was read from.
    struct ReadIn {
        let url: URL
        /// How many steps there were to undo once it was read. With fewer the reading was taken back, and the side goes
        /// by its usual title again; with more its text was changed here.
        let depth: Int
        let state: TextComparison.FileState?
        let file: SideFile
        let bytes: Int
        let isEmpty: Bool
    }

    /// What Clear took away: the texts it emptied, as they were left, and the files they were read from.
    struct ClearedTexts {
        fileprivate var texts: [(session: EditorSession, version: Int, file: ReadIn?)] = []
    }

    var comparesTexts: Bool { texts != nil }

    /// Shows two empty texts, compared with each other as they are filled.
    func compareTexts() {
        clear()
        let doc = TextComparison.document()
        texts = Texts(doc, ignoreWhitespace: settings.ignoreWhitespace)
        document = doc
        nameTexts()
        guard let container else { return }
        container.show(doc, mode: canvasMode, preserveScroll: false)
        editTexts(in: container.canvas)
    }

    /// Hands the canvas both texts to edit.
    func editTexts(in canvas: CodeCanvasView) {
        guard let texts else { return }
        canvas.placeholder = textPlaceholder
        canvas.editBothSides(texts.session(.left), texts.session(.right))
        let waiting = texts.waiting
        guard !waiting.isEmpty else { return }
        texts.waiting = []
        waiting.forEach { putText($0.file, on: $0.side) }
    }

    /// What an empty side says.
    private var textPlaceholder: String {
        let computers = texts?.computers ?? []
        if computers.isEmpty { return L("Paste or type, or drop a text file here", "在这里粘贴或输入，也可以拖入文本文件") }
        return L("Reading from \(computers.joined(separator: ", "))…", "正在从 \(computers.joined(separator: "、")) 读取…")
    }

    /// Files are being read from these computers, or, with none, they are there.
    func textsComeFrom(_ computers: [SSHTarget]) {
        var labels: [String] = []
        for label in computers.map(\.label) where !labels.contains(label) { labels.append(label) }
        texts?.computers = labels
        container?.canvas.placeholder = textPlaceholder
    }

    /// The files shown, whether or not their text was changed here.
    var comparedURLs: [URL] { filesShown.compactMap { $0?.file.url } }

    /// The files on both sides, when both are files, and whether the text of each was changed here since.
    var bothFiles: [(url: URL, isChanged: Bool)]? {
        let files = filesShown.compactMap { $0.map { ($0.file.url, $0.isChanged) } }
        return files.count == 2 ? files : nil
    }

    /// A side was typed into, or its text replaced.
    func textsEdited() {
        guard let texts, let doc = document else { return }
        for side in [Side.left, .right] {
            if let read = texts.files[side.rawValue], texts.session(side).undoDepth < read.depth { texts.files[side.rawValue] = nil }
        }
        nameTexts()
        if hunkCount != doc.hunks.count { hunkCount = doc.hunks.count }
        if let focused = focusedHunk, focused >= hunkCount { focusedHunk = nil }
        scheduleDiff()
    }

    /// The file each side shows, and whether its text was changed here since.
    private var filesShown: [(file: ReadIn, isChanged: Bool)?] {
        guard let texts, let doc = document else { return [nil, nil] }
        return [Side.left, .right].map { side in
            guard let file = texts.files[side.rawValue], file.isEmpty || !doc.buffer(side).isBlank else { return nil }
            return (file, texts.session(side).undoDepth > file.depth)
        }
    }

    /// Nothing is in either side yet.
    var hasBlankTexts: Bool { comparesTexts && !hasTexts && !comparesFiles }

    private func nameTexts() {
        guard let doc = document, texts != nil else { return }
        let shown = filesShown, names = TextComparison.titles(shown.map { $0?.file.url })
        let titles = [Side.left, .right].map { side -> String in
            guard let name = names[side.rawValue] else { return TextComparison.defaultTitle(side) }
            guard shown[side.rawValue]?.isChanged == true else { return name }
            return L("\(name) · changes here are not saved", "\(name) · 在这里的改动不会保存")
        }
        (doc.leftTitle, doc.rightTitle) = (titles[0], titles[1])
        (doc.leftFile, doc.rightFile) = (shown[0]?.file.file ?? SideFile(), shown[1]?.file.file ?? SideFile())
        let named = doc.titles { nil }
        if textTitles != [named.left, named.right] { textTitles = [named.left, named.right] }
        let files = names.compactMap { $0 }
        if comparedFiles != files { comparedFiles = files }
        let filled = !doc.left.isBlank || !doc.right.isBlank
        if hasTexts != filled { hasTexts = filled }
        // With nothing on one side there is nothing to say of the two.
        if doc.hasBlankSide, !comparesFiles, doc.note != nil {
            doc.note = nil
            diffRevision += 1
        }
    }

    /// Compares the texts as they are now, away from the main thread; typed into meanwhile, the answer is let go (the
    /// typing asked again).
    func rediffTexts() {
        diffTimer?.invalidate()
        diffTimer = nil
        guard let texts, let doc = document else { return }
        // Not what an input method is still composing.
        guard texts.sessions.allSatisfy({ $0.marked == nil }) else { return scheduleDiff() }
        let versions = texts.sessions.map(\.version)
        let left = doc.left.lines, right = doc.right.lines, ignoreWhitespace = texts.ignoreWhitespace
        let shown = filesShown, bothFiles = comparesFiles
        // The same lines in two files whose bytes are not the same.
        let otherBytes = bothFiles && shown.allSatisfy { $0?.isChanged == false } && shown[0]?.file.bytes != shown[1]?.file.bytes && left == right
        diffTask?.cancel()
        diffTask = Task { @MainActor [weak self] in
            let found = await TextComparison.compare(left: left, right: right, ignoreWhitespace: ignoreWhitespace, bothFiles: bothFiles)
            guard let self, !Task.isCancelled, let texts = self.texts, texts.sessions.map(\.version) == versions, let found else { return }
            self.container?.canvas.hunksDidChange { doc.setHunks(found.hunks) }
            doc.note = otherBytes ? DiffLoader.onlyBytesDiffer : found.note
            if self.hunkCount != doc.hunks.count { self.hunkCount = doc.hunks.count }
            if let focused = self.focusedHunk, focused >= doc.hunks.count {
                self.focusedHunk = nil
                self.container?.canvas.focusedHunk = nil
            }
            self.diffRevision += 1
            if self.findVisible, !self.findQuery.isEmpty { self.runFind(reveal: false) }
            let showsFirst = texts.showsFirst
            texts.showsFirst = false
            if showsFirst, !doc.hunks.isEmpty { self.focus(hunk: 0, animated: false) }
        }
    }

    func ignoreWhitespaceInTexts(_ ignore: Bool) {
        guard let texts, texts.ignoreWhitespace != ignore else { return }
        texts.ignoreWhitespace = ignore
        rediffTexts()
    }

    /// Puts a file's text on a side, coloured as what its name says it is. ⌘Z there takes it back.
    func putText(_ file: TextComparison.FileText, on side: Side) {
        guard let texts else { return }
        // The window is still being built.
        guard let canvas = container?.canvas else { return texts.waiting.append((file, side)) }
        canvas.replaceSide(side, with: file.text, language: file.language)
        readIn(file, on: side)
    }

    /// `side` has the text of `file` now.
    private func readIn(_ file: TextComparison.FileText, on side: Side) {
        guard let texts else { return }
        texts.files[side.rawValue] = ReadIn(url: file.url, depth: texts.session(side).undoDepth, state: file.state, file: file.file,
                                            bytes: file.bytes, isEmpty: file.text.isEmpty)
        textsEdited()
    }

    /// Once the two files just put in are compared, their first difference is shown.
    func showFirstDifferenceOfTexts() { texts?.showsFirst = true }

    /// The files on the sides whose text is still theirs, and how they were on disk when they were read: written since,
    /// they are read again.
    var textFilesToLookAt: [(side: Side, url: URL, state: TextComparison.FileState?)] {
        zip([Side.left, .right], filesShown).compactMap { side, shown in
            guard let shown, !shown.isChanged else { return nil }
            return (side, shown.file.url, shown.file.state)
        }
    }

    /// The file on `side` as it is now, unless that side went on to something else meanwhile, or has it already. What is
    /// in sight stays.
    func putTextAgain(_ file: TextComparison.FileText, on side: Side) {
        guard let container, textFilesToLookAt.contains(where: { $0.side == side && $0.url == file.url && $0.state != file.state }) else { return }
        let canvas = container.canvas, typed = canvas.editSide, origin = container.scrollOrigin
        canvas.takeSide(side)
        let caret = canvas.editSelection
        canvas.replaceSide(side, with: file.text, language: file.language)
        if let caret { canvas.setSelection(caret) }
        canvas.takeSide(typed)
        container.restore(origin: origin)
        readIn(file, on: side)
    }

    /// Exchanges the two sides; again puts them back.
    func swapTexts() {
        guard let texts, let canvas = container?.canvas else { return }
        canvas.commitComposition()
        texts.files.swapAt(0, 1)
        canvas.swapSides()
        nameTexts()
        rediffTexts()
        if findVisible { runFind(reveal: false) }
    }

    /// Empties both sides. Returns what `restoreTexts` needs to bring them back, unless there was nothing in them.
    func clearTexts() -> ClearedTexts? {
        guard let texts, let doc = document, let canvas = container?.canvas else { return nil }
        var cleared = ClearedTexts()
        for side in [Side.right, .left] where !doc.buffer(side).isBlank {
            let session = texts.session(side), file = texts.files[side.rawValue]
            canvas.replaceSide(side, with: "")
            texts.files[side.rawValue] = nil
            cleared.texts.append((session, session.version, file))
        }
        guard !cleared.texts.isEmpty else { return nil }
        canvas.takeSide(.left)
        textsEdited()
        return cleared
    }

    /// Brings back what `clearTexts` took away, in each text that was not typed into since.
    func restoreTexts(_ cleared: ClearedTexts) {
        guard let texts, let canvas = container?.canvas else { return }
        for (session, version, file) in cleared.texts where session.version == version {
            canvas.takeSide(session.side)
            canvas.undoTyping()
            texts.files[session.side.rawValue] = file
        }
        textsEdited()
    }

    /// F7 at the last difference: the first press says so, a second goes on from the first one.
    func stepRoundTexts(_ delta: Int) {
        guard hunkCount > 0 else {
            onToast?(document?.note ?? L("No differences", "没有差异"))
            return
        }
        if let armed, armed.delta == delta, Date().timeIntervalSince(armed.at) < 3 {
            self.armed = nil
            focus(hunk: delta > 0 ? 0 : hunkCount - 1)
        } else {
            armed = (delta, Date())
            onToast?(delta > 0
                ? L("Last difference · press F7 again to start over", "已是最后一处差异 · 再按 F7 回到第一处")
                : L("First difference · press ⇧F7 again for the last one", "已是第一处差异 · 再按 ⇧F7 跳到最后一处"))
        }
    }
}
