import SwiftUI
import UniformTypeIdentifiers

/// The window that compares two texts (#135): a header with what differs and what to do with it, over the two sides as
/// the viewer draws a comparison.
struct TextComparisonView: View {
    @Environment(AppStore.self) private var store
    /// The side files being dragged over the window would go to.
    @State private var dropSide: Side?

    var body: some View {
        let viewer = store.viewer
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                TextComparisonHeader()
                Rectangle().fill(Color.difHairline).frame(height: 1)
                if store.gitMissing {
                    // What differs is worked out by git.
                    GitMissingView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    if viewer.findVisible { FindBar() }
                    PaneTitles(left: viewer.textTitles[0], right: viewer.textTitles[1], unified: false, dividerX: viewer.dividerX)
                    ZStack(alignment: .topLeading) {
                        CanvasHost { viewer.attach($0) }
                        let _ = viewer.diffRevision
                        if let note = viewer.document?.note { DocumentNote(text: note).frame(maxWidth: .infinity) }
                        if let side = dropSide, let rect = viewer.container?.canvas.sideRect(side) {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.difAccent, lineWidth: 2)
                                .background(Color.difAccent.opacity(0.08))
                                .frame(width: max(0, rect.width - 8), height: max(0, rect.height - 8))
                                .offset(x: rect.minX + 4, y: rect.minY + 4)
                                .allowsHitTesting(false)
                        }
                    }
                    .onDrop(of: [UTType.fileURL], delegate: FileDropDelegate(side: $dropSide, sideAt: { point in
                        viewer.container?.canvas.textSide(at: point)
                    }) { urls, side in store.dropTexts(urls, on: side) })
                }
            }
            WindowOverlays()
        }
        .background(Color.difWindow)
        .ignoresSafeArea()
        // The Window menu and Mission Control tell one comparison from another by its files.
        .onChange(of: viewer.comparedFiles) { _, files in
            store.window?.title = files.count == 2 ? files.joined(separator: " ↔ ") : L("Compare Text", "比较文本")
        }
    }
}

private struct TextComparisonHeader: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let viewer = store.viewer
        ViewThatFits(in: .horizontal) {
            row(viewer, counts: true)
            row(viewer, counts: false)
        }
        .padding(.leading, store.isFullScreen ? 14 : 84)
        .padding(.trailing, 10)
        .frame(height: store.titlebarHeight)
        .frame(maxWidth: .infinity)
        .background(WindowDragArea())
        .background(Color.difWindow)
    }

    private func row(_ viewer: ViewerModel, counts: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.left.arrow.right").font(.ui(size: 12, weight: .medium)).foregroundStyle(Color.difText2)
            Text(viewer.comparesFiles ? L("Compare Files", "比较文件") : L("Compare Text", "比较文本"))
                .font(.ui(size: 13, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
                .fixedSize()
            // The diff of the texts changes in place; this follows it.
            let _ = viewer.diffRevision
            if counts, let doc = viewer.document, viewer.hunkCount > 0 {
                StatBadge(additions: doc.additions, deletions: doc.deletions)
                Text(differenceLabel(viewer))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 8)
            let differences = viewer.hunkCount > 0
            IconButton(symbol: "arrow.up", help: store.tip(L("Previous Difference", "上一处差异"), "nav.prevDiff"), isEnabled: differences) {
                viewer.stepDifference(-1)
            }
            IconButton(symbol: "arrow.down", help: store.tip(L("Next Difference", "下一处差异"), "nav.nextDiff"), isEnabled: differences) {
                viewer.stepDifference(1)
            }
            Divider().frame(height: 14)
            IconButton(symbol: "space", help: store.tip(L("Ignore Whitespace", "忽略空白差异"), "view.whitespace"), isActive: store.settings.ignoreWhitespace) {
                viewer.toggleWhitespace()
            }
            IconButton(symbol: "arrow.down.and.line.horizontal.and.arrow.up", help: L("Collapse Unchanged Lines", "折叠未变更的行"),
                       isActive: store.settings.foldUnchanged, size: 12.5) { viewer.toggleFolding() }
            IconButton(symbol: "arrow.turn.down.left", help: L("Soft-Wrap Lines", "自动换行"), isActive: store.settings.wrapLines, size: 12.5) {
                viewer.toggleWrap()
            }
            Divider().frame(height: 14)
            if viewer.comparesFiles, store.canOverwriteFiles {
                // Always the one to the left first, as the sides are.
                ForEach([Side.left, .right], id: \.self) { to in
                    IconButton(symbol: to == .left ? "arrow.left.to.line" : "arrow.right.to.line", help: AppStore.overwriteTitle(to, replaced: 1, added: 0),
                               size: 12.5, isEnabled: store.canOverwriteFile(to)) { store.askToOverwriteFile(to) }
                }
                Divider().frame(height: 14)
            }
            IconButton(symbol: "arrow.left.arrow.right", help: L("Swap Sides", "交换两侧"), size: 12.5, isEnabled: viewer.hasTexts) { store.swapTexts() }
            IconButton(symbol: "trash", help: L("Clear Both Sides", "清空两侧"), size: 12.5, isEnabled: viewer.hasTexts) { store.clearTexts() }
            Divider().frame(height: 14)
            IconButton(symbol: "magnifyingglass", help: L("Find (⌘F)", "查找 (⌘F)"), isActive: viewer.findVisible) {
                if viewer.findVisible { viewer.hideFind() } else { viewer.showFind() }
            }
        }
    }
}

/// Files dropped on a side of a comparison; the side lights up under them.
struct FileDropDelegate: DropDelegate {
    @Binding var side: Side?
    var sideAt: (CGPoint) -> Side?
    var drop: ([URL], Side?) -> Void

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [UTType.fileURL]) }

    func dropEntered(info: DropInfo) { side = sideAt(info.location) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let under = sideAt(info.location)
        if side != under { side = under }
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) { side = nil }

    func performDrop(info: DropInfo) -> Bool {
        let on = sideAt(info.location)
        side = nil
        let providers = info.itemProviders(for: [UTType.fileURL])
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await RootView.fileURL(from: provider) { urls.append(url) }
            }
            drop(urls, on)
        }
        return true
    }
}
