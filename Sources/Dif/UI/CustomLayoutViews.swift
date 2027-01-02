import AppKit
import SwiftUI

// MARK: - AppKit event overlay

/// Covers the workspace but only takes a click where a panel may be picked up: anywhere on a panel while editing, or
/// on the hovered panel's header while the quick-adjust modifier is down. Once a drag starts, AppKit keeps sending
/// the drag and mouse-up here even after the panel's header has left the layout.
struct LayoutInteractionOverlay: NSViewRepresentable {
    let store: AppStore

    func makeNSView(context: Context) -> LayoutHitView {
        let view = LayoutHitView()
        view.store = store
        return view
    }

    func updateNSView(_ view: LayoutHitView, context: Context) {
        view.store = store
        // On entry even a text view belongs to the workspace. Later, leave the name field's editor alone.
        if store.isEditingLayout, let window = store.window, window.firstResponder !== view,
           !view.wasEditing || !(window.firstResponder is NSTextView) {
            window.makeFirstResponder(view)
        }
        view.wasEditing = store.isEditingLayout
        view.refreshCursor()
    }
}

@MainActor
final class LayoutHitView: NSView {
    weak var store: AppStore?
    var wasEditing = false
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let store else { return nil }
        let local: CGPoint
        if let superview {
            local = convert(point, from: superview)
        } else {
            local = point
        }
        return store.layoutInteractionHitTest(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let store else { return }
        if store.isEditingLayout {
            window?.makeFirstResponder(self)
        }
        if let point = store.layoutPoint(fromWindow: event.locationInWindow) {
            store.layoutMouseDown(at: point)
        }
        refreshCursor()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let store else { return }
        if let point = store.layoutPoint(fromWindow: event.locationInWindow) {
            store.layoutMouseDragged(to: point)
        }
        refreshCursor()
    }

    override func mouseUp(with event: NSEvent) {
        guard let store else { return }
        if let point = store.layoutPoint(fromWindow: event.locationInWindow) {
            store.layoutMouseUp(at: point)
        }
        refreshCursor()
    }

    override func mouseMoved(with event: NSEvent) {
        guard let store else { return }
        if let point = store.layoutPoint(fromWindow: event.locationInWindow) {
            store.layoutMouseMoved(to: point)
        }
        refreshCursor()
    }

    override func mouseExited(with event: NSEvent) {
        store?.layoutMouseExited()
        refreshCursor()
    }

    override func keyDown(with event: NSEvent) {
        // Esc, ⌘Z and ⌘⇧Z reach the local event monitor first; other keys do nothing while a mask has the keyboard.
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    /// Asks AppKit for new pointer shapes after a hover, drag or mode change.
    func refreshCursor() {
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let store else { return }
        if store.layoutFlow.drag != nil {
            addCursorRect(bounds, cursor: .closedHand)
            return
        }
        if store.isEditingLayout {
            if let solution = store.currentLayoutSolution() {
                for (_, rect) in solution.rects {
                    for piece in store.layoutRectWithoutDividers(rect, in: solution) {
                        addCursorRect(piece, cursor: .openHand)
                    }
                }
            }
            return
        }
        if store.layoutFlow.modifierHeld,
           let region = store.layoutFlow.quickHover,
           let solution = store.currentLayoutSolution(),
           let header = store.layoutHeaderRect(for: region, in: solution) {
            addCursorRect(header, cursor: .openHand)
        }
    }
}

// MARK: - On-panel feedback

/// Draws everything that floats over the panels: edit masks, the drop half-zone with its centred plus, the panel card
/// following the pointer, the quick-adjust header light and the small key hints. Never takes clicks.
struct LayoutFeedbackLayer: View {
    let bounds: CGRect
    let header: Double
    @Environment(AppStore.self) private var store

    var body: some View {
        let flow = store.layoutFlow
        let editing = store.isEditingLayout
        let solution = store.currentLayoutSolution()
        ZStack(alignment: .topLeading) {
            if let solution {
                if editing {
                    let dragging = flow.drag?.lifted == true
                    ForEach(WindowLayout.Region.allCases, id: \.self) { region in
                        if let rect = solution.rect(region) {
                            EditPanelMask(region: region, rect: rect,
                                          hovered: !dragging && flow.editHover == region,
                                          liftedDrag: dragging)
                        }
                    }
                } else if flow.drag == nil,
                          let hover = flow.quickHover,
                          let headerRect = store.layoutHeaderRect(for: hover, in: solution) {
                    QuickHeaderHighlight(region: hover, rect: headerRect)
                }
                if let drag = flow.drag, drag.lifted {
                    if let target = drag.target, let side = drag.side, let targetRect = solution.rect(target) {
                        let zoneRect = WindowLayout.dockZone(targetRect, side: side)
                        DockZoneView(rect: zoneRect, side: side, mode: drag.mode, refused: !drag.valid)
                    }
                    DragGhostCard(region: drag.region, pointer: drag.pointer,
                                  refused: drag.target != nil && !drag.valid, bounds: bounds)
                }
                if !editing, flow.modifierHeld, flow.drag == nil {
                    BottomPill(
                        symbol: "hand.open",
                        text: L("Drag a panel header to move · release \(store.settings.layoutLibrary.modifier.title) to cancel",
                                "拖动面板标题栏移动 · 松开 \(store.settings.layoutLibrary.modifier.title) 取消"))
                } else if let drag = flow.drag, drag.lifted {
                    let modifier = store.settings.layoutLibrary.modifier.title
                    if drag.mode == .quick {
                        BottomPill(symbol: "hand.raised",
                                   text: L("Release the mouse to drop · release \(modifier) to cancel",
                                           "松开鼠标放置 · 松开 \(modifier) 取消"))
                    } else {
                        BottomPill(symbol: "hand.raised",
                                   text: L("Release the mouse to drop · Esc to cancel", "松开鼠标放置 · Esc 取消"))
                    }
                }
            }
        }
        .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .clipped()
    }
}

private struct EditPanelMask: View {
    let region: WindowLayout.Region
    let rect: CGRect
    let hovered: Bool
    let liftedDrag: Bool
    @Environment(AppStore.self) private var store

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.black.opacity(hovered ? 0.16 : (liftedDrag ? 0.18 : 0.27)))
            Rectangle()
                .strokeBorder(hovered ? Color.difAccent.opacity(0.9) : Color.white.opacity(0.08),
                              lineWidth: hovered ? 1.5 : 1)
            if hovered, rect.width > 150, rect.height > 100 {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                        .font(.system(size: 12, weight: .bold))
                    Text(store.layoutRegionTitle(region))
                        .font(.ui(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(Capsule().fill(Color.difAccent.opacity(0.92)))
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            }
        }
        .frame(width: max(0, rect.width), height: max(0, rect.height))
        .offset(x: rect.minX, y: rect.minY)
    }
}

private struct QuickHeaderHighlight: View {
    let region: WindowLayout.Region
    let rect: CGRect
    @Environment(AppStore.self) private var store

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.difAccent.opacity(0.20))
            Rectangle()
                .strokeBorder(Color.difAccent.opacity(0.85), lineWidth: 1.5)
            HStack(spacing: 5) {
                Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                    .font(.system(size: 11, weight: .bold))
                Text(store.layoutRegionTitle(region))
                    .font(.ui(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(Color.difAccent.opacity(0.95)))
            .shadow(color: .black.opacity(0.2), radius: 4, y: 1)
            .padding(.horizontal, 6)
        }
        .frame(width: max(0, rect.width), height: max(0, rect.height))
        .offset(x: rect.minX, y: rect.minY)
    }
}

private struct DockZoneView: View {
    let rect: CGRect
    let side: WindowLayout.DockSide
    let mode: LayoutDragState.Mode
    let refused: Bool
    @Environment(AppStore.self) private var store

    var body: some View {
        let reduceMotion = store.layoutReduceMotion
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(refused ? Color.red.opacity(0.24) : Color.difAccent.opacity(0.24))
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(refused ? Color.red.opacity(0.95) : Color.difAccent.opacity(0.95), lineWidth: 1.5)
            if refused {
                VStack(spacing: 6) {
                    Image(systemName: "nosign")
                        .font(.system(size: min(34, max(20, rect.height * 0.26)), weight: .semibold))
                    Text(L("Won't fit here", "这里放不下"))
                        .font(.ui(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(Color.red)
                .padding(.horizontal, 8)
                .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
            } else if mode == .edit || reduceMotion {
                PlusGlyph()
            } else {
                QuickPlusGlyph()
            }
        }
        .frame(width: max(0, rect.width), height: max(0, rect.height))
        .offset(x: rect.minX, y: rect.minY)
    }
}

private struct PlusGlyph: View {
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: "plus")
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(Color.white)
            .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
            .frame(width: size + 8, height: size + 8)
    }
}

/// The quick mode's plus: the half-zone shows at once, the plus fades in a beat later and then stays with the zone,
/// moving along when the side or the target changes.
private struct QuickPlusGlyph: View {
    @State private var shown = false

    var body: some View {
        PlusGlyph()
            .opacity(shown ? 1 : 0)
            .task {
                // The hidden first frame has to be on screen before the fade starts, or it is skipped.
                do {
                    try await Task.sleep(nanoseconds: 60_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.25)) { shown = true }
            }
    }
}

private struct DragGhostCard: View {
    let region: WindowLayout.Region
    let pointer: CGPoint
    let refused: Bool
    let bounds: CGRect
    @Environment(AppStore.self) private var store

    var body: some View {
        // A card comfortably wide for every panel title; flip it to the other side of the pointer near an edge.
        let estimatedWidth: CGFloat = 150
        let x = pointer.x + 14 + estimatedWidth > bounds.width ? max(4, pointer.x - estimatedWidth - 8) : pointer.x + 14
        let y = pointer.y + 16 + 34 > bounds.height ? max(4, pointer.y - 42) : pointer.y + 16
        HStack(spacing: 6) {
            Image(systemName: store.layoutRegionSymbol(region))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(refused ? Color.red : Color.difAccent)
            Text(store.layoutRegionTitle(region))
                .font(.ui(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.difText)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.difElevated)
                .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(refused ? Color.red.opacity(0.9) : Color.difAccent.opacity(0.85), lineWidth: 1.3)
        )
        .fixedSize()
        .offset(x: x, y: y)
    }
}

private struct BottomPill: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                Text(text)
                    .font(.ui(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.difText)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Capsule().fill(Color.difElevated.opacity(0.96)).shadow(color: .black.opacity(0.22), radius: 8, y: 2))
            .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 1))
            .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Editor toolbar

private struct ToolbarFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.size != .zero { value = next }
    }
}

/// The floating bar of the full editor: name, undo and redo, the panel list, Cancel and Done. The grip moves it around
/// the workspace; while a panel is carried it fades back and yields the pointer so it never hides a target.
struct LayoutEditorToolbar: View {
    let bounds: CGRect
    @Environment(AppStore.self) private var store
    @State private var toolbarSize = CGSize.zero
    @State private var dragStartOrigin: CGPoint?
    @State private var showPanels = false

    var body: some View {
        let flow = store.layoutFlow
        let editor = flow.editor
        let pointer = flow.drag?.pointer
        let nearToolbar = flow.drag?.lifted == true && pointer != nil && flow.toolbarFrame != .zero
            && flow.toolbarFrame.insetBy(dx: -24, dy: -24).contains(pointer!)
        let yielding = nearToolbar
        let origin = store.layoutToolbarOrigin(size: toolbarSize, in: bounds)
        VStack(spacing: 6) {
            if let notice = flow.editNotice {
                Text(notice)
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .frame(height: 24)
                    .background(Capsule().fill(Color.red.opacity(0.9)))
                    .shadow(color: .black.opacity(0.2), radius: 5, y: 2)
            }
            toolbarBody(editor: editor)
        }
        .fixedSize()
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: ToolbarFrameKey.self, value: proxy.frame(in: .named("layoutSpace")))
            }
        )
        .onPreferenceChange(ToolbarFrameKey.self) { frame in
            store.setLayoutToolbarFrame(frame)
            if abs(frame.width - toolbarSize.width) > 0.5 || abs(frame.height - toolbarSize.height) > 0.5 {
                toolbarSize = frame.size
            }
        }
        .opacity(toolbarSize == .zero ? 0 : (yielding ? 0.12 : 1))
        .allowsHitTesting(!yielding && toolbarSize != .zero)
        .offset(x: origin.x, y: origin.y)
        .animation(.easeOut(duration: 0.12), value: yielding)
    }

    @ViewBuilder
    private func toolbarBody(editor: WindowLayout.LayoutEditSession?) -> some View {
        HStack(spacing: 5) {
            grip
            TextField(L("Layout name", "布局名称"), text: nameBinding)
                .textFieldStyle(.plain)
                .font(.ui(size: 12.5, weight: .medium))
                .foregroundStyle(Color.difText)
                .padding(.horizontal, 7)
                .frame(width: UI.s(Localization.isChinese ? 132 : 154), height: 26)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difWindow.opacity(0.85)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 1))
                .onSubmit { _ = store.finishLayoutEdit() }
            separator
            IconButton(symbol: "arrow.uturn.backward", help: L("Undo (⌘Z)", "撤销 (⌘Z)"),
                       size: 12, isEnabled: editor?.canUndo == true) {
                _ = store.undoLayoutEdit()
            }
            IconButton(symbol: "arrow.uturn.forward", help: L("Redo (⌘⇧Z)", "重做 (⌘⇧Z)"),
                       size: 12, isEnabled: editor?.canRedo == true) {
                _ = store.redoLayoutEdit()
            }
            separator
            Button { showPanels.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "rectangle.3.group")
                        .font(.ui(size: 11.5, weight: .medium))
                    Text(L("Panels", "面板"))
                        .font(.ui(size: 12, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                }
                .foregroundStyle(Color.difText2)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(showPanels ? Color.difHover : Color.clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Show or hide panels", "显示或隐藏面板"))
            .popover(isPresented: $showPanels, arrowEdge: .top) {
                LayoutPanelsPopover()
                    .environment(store)
            }
            separator
            Button {
                store.cancelLayoutEdit()
            } label: {
                Text(L("Cancel", "取消"))
                    .font(.ui(size: 12, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Discard this edit round", "放弃本轮编辑"))
            Button {
                _ = store.finishLayoutEdit()
            } label: {
                Text(L("Done", "完成"))
                    .font(.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difAccent))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Save this layout", "保存这份布局"))
        }
        .padding(.horizontal, 8)
        .frame(height: 38)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.difElevated)
                .shadow(color: .black.opacity(0.28), radius: 14, y: 5)
        )
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 1))
    }

    private var grip: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.difText3)
            .frame(width: 22, height: 26)
            .contentShape(Rectangle())
            .help(L("Drag to move the toolbar", "拖动移动工具栏"))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("layoutSpace"))
                    .onChanged { value in
                        let current = store.layoutToolbarOrigin(size: toolbarSize, in: bounds)
                        if dragStartOrigin == nil { dragStartOrigin = current }
                        let base = dragStartOrigin ?? current
                        let proposed = CGPoint(x: base.x + value.translation.width,
                                               y: base.y + value.translation.height)
                        store.layoutFlow.toolbarOrigin = store.clampedLayoutToolbarOrigin(proposed, size: toolbarSize, in: bounds)
                    }
                    .onEnded { _ in dragStartOrigin = nil }
            )
    }

    private var separator: some View {
        Rectangle().fill(Color.difHairline).frame(width: 1, height: 18)
    }

    private var nameBinding: Binding<String> {
        Binding(get: { store.layoutFlow.editor?.draft.name ?? "" },
                set: { store.setLayoutEditName($0) })
    }
}

private struct LayoutPanelsPopover: View {
    @Environment(AppStore.self) private var store
    private let order: [WindowLayout.Region] = [.sidebar, .list, .graph, .terminal, .viewer]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Panels", "面板"))
                .font(.ui(size: 13, weight: .semibold))
                .foregroundStyle(Color.difText)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(order, id: \.self) { region in
                    row(region)
                }
            }
            Text(L("At least one usable panel always stays.", "窗口里至少要留一块可用面板。"))
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: UI.s(Localization.isChinese ? 254 : 286), alignment: .leading)
    }

    @ViewBuilder
    private func row(_ region: WindowLayout.Region) -> some View {
        let availability = store.editRegionAvailability(region)
        let hidden = store.layoutFlow.editor?.draft.hidden.contains(region) ?? false
        let shown = !hidden
        let enabled = availability.available && (hidden || store.canHideRegionInEdit(region))
        HStack(spacing: 8) {
            Image(systemName: store.layoutRegionSymbol(region))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(availability.available ? Color.difText2 : Color.difText3)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.layoutRegionTitle(region))
                    .font(.ui(size: 12.5, weight: .medium))
                    .foregroundStyle(availability.available ? Color.difText : Color.difText3)
                if let reason = availability.reason {
                    Text(reason)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if availability.available {
                Button {
                    store.editToggleRegion(region)
                } label: {
                    Image(systemName: shown ? "checkmark.square.fill" : "square")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(enabled ? (shown ? Color.difAccent : Color.difText2) : Color.difText3.opacity(0.5))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .help(shown ? L("Hide this panel", "隐藏这块面板") : L("Show this panel", "显示这块面板"))
            } else {
                Text(L("Unavailable", "不可用"))
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difText3)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(Capsule().fill(Color.difHover))
            }
        }
        .frame(minHeight: 30)
        .opacity(availability.available ? 1 : 0.7)
    }
}

// MARK: - Deleted layout notice

/// The bottom notice after a deletion: eight seconds to take it back, paused while the pointer rests on it or the
/// keyboard's focus is inside it. Deleting again stacks another card to restore, latest first.
struct LayoutDeletionNotice: View {
    @Environment(AppStore.self) private var store
    @State private var hovering = false
    @FocusState private var undoFocused: Bool

    var body: some View {
        if let record = store.layoutFlow.deleted.last {
            let name = record.removed.layout.name
            HStack(spacing: 10) {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.difText2)
                Text(L("Deleted “\(name)”", "已删除“\(name)”"))
                    .font(.ui(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                Button {
                    store.undoDeleteCustomLayout()
                } label: {
                    Text(L("Undo", "撤销"))
                        .font(.ui(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 4)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($undoFocused)
                .help(L("Restore “\(name)”", "恢复“\(name)”"))
                Button {
                    store.dismissDeletionNotice()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Dismiss", "关闭提示"))
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .background(
                Capsule()
                    .fill(Color.difElevated)
                    .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
            )
            .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 1))
            .onHover { inside in
                hovering = inside
                updatePause()
            }
            .onChange(of: undoFocused) { _, _ in updatePause() }
            .onChange(of: store.layoutFlow.deleted.count) { _, _ in
                if hovering || undoFocused {
                    store.pauseDeletionNotice()
                }
            }
            .padding(.bottom, 68)
        }
    }

    private func updatePause() {
        if hovering || undoFocused {
            store.pauseDeletionNotice()
        } else {
            store.resumeDeletionNotice()
        }
    }
}
