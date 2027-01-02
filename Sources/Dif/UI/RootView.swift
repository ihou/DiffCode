import SwiftUI
import UniformTypeIdentifiers

/// The widths a horizontal drag is showing, and the layout they were chosen in. Changing the plan, the parts shown
/// or the workspace drops them, so an old preview cannot override a layout made since (#233).
struct DragPreview: Equatable {
    var preset: WindowLayout.Preset
    var shown: Set<WindowLayout.Region>
    var size: CGSize
    var header: Double
    var sizes: WindowLayout.Sizes

    func matches(preset: WindowLayout.Preset, shown: Set<WindowLayout.Region>, bounds: CGRect, header: Double) -> Bool {
        self.preset == preset && self.shown == shown && size == bounds.size && self.header == header
    }
}

struct RootView: View {
    @Environment(AppStore.self) private var store

    /// Where the viewer was when it last showed. Hidden (#43), it stays that big out of sight, so its canvas keeps its
    /// lines laid out and its place in the file, and comes back as it went.
    @State private var viewerFrame = CGRect(x: 0, y: 0, width: 800, height: 600)
    /// The widths a horizontal drag is showing (#233): the columns move together from the widths they had when the
    /// drag began, while the preferences wait for mouse-up. At a squeezed window the result is kept after mouse-up
    /// until the plan, the parts shown or the workspace changes, so the columns do not jump back to a different
    /// squeeze of untouched preferences.
    @State private var dragPreview: DragPreview?
    /// Bumped whenever the layout changes so a divider that outlives the change drops its half-finished drag.
    @State private var previewReset = 0

    var body: some View {
        ZStack(alignment: .top) {
            GeometryReader { proxy in
                // The projects as tabs (#64): the title bar's row, over every part.
                // Or their pictures (#148): a column at the left edge, beside every part.
                let tabs = store.tabsHeight, rail = store.railWidth
                let bounds = CGRect(x: 0, y: 0, width: max(0, proxy.size.width - rail), height: max(0, proxy.size.height - tabs))
                let header = Double(store.titlebarHeight + 1)
                let preview = store.layoutDisplayPlan == nil ? dragPreview.flatMap {
                    $0.matches(preset: store.settings.layout, shown: store.shownRegions, bounds: bounds, header: header) ? $0.sizes : nil
                } : nil
                let customSolution = store.layoutDisplayPlan.map {
                    WindowLayout.solve($0, shown: store.shownRegions, in: bounds, header: header)
                }
                let layout = customSolution ?? WindowLayout.solve(store.settings.layout, shown: store.shownRegions, in: bounds,
                                                                  sizes: preview ?? store.settings.layoutSizes, header: header)
                ZStack(alignment: .topLeading) {
                    parts(layout, bounds: bounds, header: header)
                        .onChange(of: layout.rect(.viewer)) { _, rect in
                            if let rect { viewerFrame = rect }
                        }
                        .offset(x: rail, y: tabs)
                    // Over the parts, not above them in a stack: what they hold can reach past their top, and would
                    // take the tabs' clicks.
                    if tabs > 0 {
                        ProjectTabRow().frame(height: store.titlebarHeight)
                    }
                    if rail > 0 {
                        ProjectRailColumn().frame(width: rail)
                    }
                }
                .onChange(of: store.settings.layout) { _, _ in cancelPreview() }
                .onChange(of: store.activeCustomLayout?.id) { _, _ in cancelPreview() }
                .onChange(of: store.isEditingLayout) { _, _ in cancelPreview() }
                .onChange(of: store.shownRegions) { _, _ in cancelPreview() }
                .onChange(of: bounds) { _, newBounds in
                    store.setLayoutBounds(newBounds)
                    cancelPreview()
                }
                .onAppear { store.setLayoutBounds(bounds) }
                .onChange(of: store.titlebarHeight) { _, _ in cancelPreview() }
            }
            .pointsOutFeatures()

            WindowOverlays()
        }
        .takesDrops(store)
    }

    /// Every part where the floor plan puts it (#43), all in one layer: a part that moves or comes and goes changes
    /// its frame and nothing else, so the viewer's canvas and the terminals are never built again for it.
    private func parts(_ layout: WindowLayout.Solution, bounds: CGRect, header: Double) -> some View {
        ZStack(alignment: .topLeading) {
            if let rect = layout.rect(.sidebar) {
                SidebarView().placed(in: rect)
            }
            let viewerRect = layout.rect(.viewer) ?? bounds
            if store.gitMissing {
                GitMissingView().placed(in: viewerRect)
            } else if let project = store.currentProject {
                if project.needsAccess {
                    AccessNeededView(project: project).placed(in: viewerRect)
                } else {
                    if let rect = layout.rect(.list) {
                        Group {
                            if let folder = store.groupInView {
                                GroupPanel(folder: folder)
                            } else {
                                ProjectPanel(project: project)
                            }
                        }
                        .placed(in: rect)
                    }
                    // Docked over the list and the viewer (#165).
                    if let rect = layout.rect(.graph) {
                        DockedGitGraph(project: project).placed(in: rect)
                    }
                    // Hidden, out of sight to the right of the window, the size it was.
                    let shown = layout.rect(.viewer) != nil
                    ViewerPanel(project: project)
                        .placed(in: shown ? viewerRect : viewerFrame.offsetBy(dx: bounds.width - viewerFrame.minX + 100, dy: 0))
                        .allowsHitTesting(shown)
                        .accessibilityHidden(!shown)
                    // Maximized, the terminals cover the whole window; back, they are where the plan puts them. While
                    // they move, a picture of the panel does the moving and the panel waits, out of sight, where it ends.
                    let maximized = store.terminals.isMaximized
                    let still = store.terminals.still
                    if let rect = maximized ? bounds : layout.rect(.terminal) {
                        TerminalPanel(project: project, column: store.layoutTerminalColumn,
                                      atTop: layout.atTop(.terminal), maximized: maximized)
                            .placed(in: rect)
                            .opacity(still == nil ? 1 : 0)
                            .allowsHitTesting(still == nil)
                            .zIndex(maximized ? 5 : 0)
                    }
                    if let still, let docked = layout.rect(.terminal) {
                        TerminalPanel(project: project, column: store.layoutTerminalColumn,
                                      atTop: layout.atTop(.terminal), maximized: still.maximized,
                                      still: still)
                            .placed(in: still.grown ? bounds : docked)
                            .allowsHitTesting(false)
                            .zIndex(6)
                    }
                }
            } else if store.hasStarted {
                WelcomeView().placed(in: viewerRect)
            }
            if store.isEditingLayout {
                LayoutFeedbackLayer(bounds: bounds, header: header)
            }
            if !store.terminals.isMaximized {
                ForEach(layout.dividers, id: \.identity) { divider in
                    LayoutDivider(divider: divider, layout: layout, preset: store.settings.layout,
                                  shown: store.shownRegions, bounds: bounds, header: header, previewReset: previewReset,
                                  preview: $dragPreview)
                }
            }
            if store.isEditingLayout {
                LayoutInteractionOverlay(store: store)
                    .frame(width: max(0, bounds.width), height: max(0, bounds.height))
                LayoutEditorToolbar(bounds: bounds)
            }
        }
        .coordinateSpace(name: "layoutSpace")
        .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
        .clipped()
    }

    private func cancelPreview() {
        dragPreview = nil
        previewReset += 1
    }
}

/// The window of one file: the viewer, and nothing beside it.
struct SingleFileView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        ZStack(alignment: .top) {
            ViewerPanel(project: nil)
            WindowOverlays()
        }
        .takesDrops(store)
    }
}

/// Round a window over which files or folders are held that it takes.
private struct DropFrame: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.difAccent, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
            .background(Color.difAccent.opacity(0.08))
            .padding(10)
            .allowsHitTesting(false)
    }
}

/// What floats over a window of any kind: the popup that is open, and the toast.
struct WindowOverlays: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if let popup = store.popup {
            PopupLayer(popup: popup)
                .transition(.opacity.animation(.easeOut(duration: 0.1)))
                .zIndex(10)
        }

        if let toast = store.toast {
            VStack {
                Spacer()
                HStack(spacing: 12) {
                    Text(toast)
                        .font(.ui(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.difText)
                    if let action = store.toastAction {
                        Button {
                            store.dismissToast()
                            action.handler()
                        } label: {
                            Text(action.title)
                                .font(.ui(size: 12.5, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.difElevated).shadow(color: .black.opacity(0.3), radius: 12, y: 4))
                .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 1))
                .padding(.bottom, 28)
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
            // Only a toast with a button takes clicks; a plain one never gets in the way of what is under it.
            .allowsHitTesting(store.toastAction != nil)
            .zIndex(20)
        }

        if store.layoutFlow.hasDeletedNotice {
            VStack {
                Spacer()
                LayoutDeletionNotice()
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .zIndex(19)
        }
    }
}

/// The line between two parts of the window, which resizes the part on its far side from the viewer (#43).
private struct LayoutDivider: View {
    let divider: WindowLayout.Divider
    let layout: WindowLayout.Solution
    let preset: WindowLayout.Preset
    let shown: Set<WindowLayout.Region>
    let bounds: CGRect
    let header: Double
    let previewReset: Int
    @Binding var preview: DragPreview?
    @Environment(AppStore.self) private var store
    @State private var start: Double?
    @State private var horizontalStart: WindowLayout.Sizes?
    @State private var horizontalResult: WindowLayout.Sizes?

    var body: some View {
        let settings = store.settings
        let upright = divider.axis == .row
        let custom = store.layoutDisplayPlan != nil
        DividerGrip(axis: upright ? .columns : .rows, color: upright ? .difBorder : .difHairline) { translation in
            if custom {
                store.layoutDividerDragged(divider, translation: translation)
                return
            }
            if preset == .horizontal {
                dragHorizontal(translation, settings: settings)
                return
            }
            guard let translation else {
                if start != nil { settings.save() }
                start = nil
                return
            }
            let base = start ?? divider.length
            if start == nil { start = base }
            let length = divider.dragged(from: base, by: Double(translation)).rounded()
            if divider.key == .graphHeight { store.dragGraph(to: length, from: base) } else { settings[size: divider.key] = length }
        }
        .frame(width: upright ? 1 : divider.line.width, height: upright ? divider.line.height : 1)
        .offset(x: divider.line.minX, y: divider.line.minY)
        .onChange(of: previewReset) { _, _ in
            start = nil
            horizontalStart = nil
            horizontalResult = nil
        }
    }

    /// In the horizontal plan (#233) the drag moves the two columns next to the line first and passes the rest on in
    /// turn, always from the widths showing when it began. The preview follows the pointer; only the columns the drag
    /// changed are written on mouse-up, so a temporary squeeze of the others never becomes a preference. The preview
    /// stays after mouse-up so a squeezed window keeps exactly the widths it shows; RootView drops it when the plan,
    /// visibility or workspace changes. Pulling back to the start (or into a side with no room) restores the start
    /// without writing anything.
    private func dragHorizontal(_ translation: CGFloat?, settings: Settings) {
        guard let translation else {
            if let snapshot = horizontalStart, let result = horizontalResult {
                let changed = WindowLayout.horizontalChanges(from: snapshot, to: result)
                if !changed.isEmpty {
                    for key in changed { settings[size: key] = result[key] }
                    settings.save()
                }
                preview = DragPreview(preset: preset, shown: shown, size: bounds.size, header: header, sizes: result)
            }
            horizontalStart = nil
            horizontalResult = nil
            return
        }
        let moved = Double(translation).rounded()
        if horizontalStart == nil, moved == 0 { return }
        let snapshot = horizontalStart ?? WindowLayout.horizontalSnapshot(layout, base: settings.layoutSizes)
        guard let result = WindowLayout.horizontalDrag(divider.key, by: moved, shown: shown, in: bounds, from: snapshot) else {
            return
        }
        if horizontalStart == nil { horizontalStart = snapshot }
        horizontalResult = result
        preview = DragPreview(preset: preset, shown: shown, size: bounds.size, header: header, sizes: result)
    }
}

extension View {
    /// All of a window that opens what is dropped on it.
    fileprivate func takesDrops(_ store: AppStore) -> some View {
        overlay { if store.isDropTargeted { DropFrame() } }
            .background(Color.difWindow)
            .ignoresSafeArea()
            .onDrop(of: [UTType.fileURL], delegate: GivenDropDelegate(targeted: Bindable(store).isDropTargeted) { urls in store.takeDropped(urls) })
    }

    /// Sized and placed at `rect`, in a top-left aligned stack.
    fileprivate func placed(in rect: CGRect) -> some View {
        frame(width: max(0, rect.width), height: max(0, rect.height)).offset(x: rect.minX, y: rect.minY)
    }
}

extension RootView {
    /// The file a dropped item stands for.
    @MainActor
    static func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

/// Folders dropped on the window open as projects, and files in windows of their own. Rows dragged out of one of the window's
/// own lists (the file tree's, #81) are none to open, wherever they are let go.
private struct GivenDropDelegate: DropDelegate {
    @Binding var targeted: Bool
    var open: ([URL]) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        RowDrag.current == nil && info.hasItemsConforming(to: [UTType.fileURL])
    }

    func dropEntered(info: DropInfo) { targeted = true }

    func dropExited(info: DropInfo) { targeted = false }

    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        let providers = info.itemProviders(for: [UTType.fileURL])
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await RootView.fileURL(from: provider) { urls.append(url) }
            }
            open(urls)
        }
        return true
    }
}
