import SwiftUI

struct ThemesPage: View {
    let store: AppStore
    @Environment(\.colorScheme) private var appearance
    private let library = ThemeLibrary.shared
    @State private var lightScroll = ThemeScroll()
    @State private var darkScroll = ThemeScroll()

    var body: some View {
        VStack(alignment: .leading, spacing: UI.s(16)) {
            group(dark: false, selection: store.settings.lightScheme)
            group(dark: true, selection: store.settings.darkScheme)
            VStack(spacing: UI.s(7)) {
                action(L("Import Theme…", "导入主题…"), "square.and.arrow.down", store.presentImportTheme)
                Divider()
                action(L("Export Current Theme…", "导出当前主题…"), "square.and.arrow.up", store.presentExportTheme)
                Divider()
                action(L("Show Themes Folder", "打开主题文件夹"), "folder", store.showThemesFolder)
            }
            .padding(UI.s(12))
            .background(Color.difSidebar, in: RoundedRectangle(cornerRadius: 10))
        }
        .padding(UI.s(18))
    }

    private func action(_ title: String, _ icon: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(Color.difText3)
            }
            .font(.ui(size: 12.5)).foregroundStyle(Color.difText).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func group(dark: Bool, selection: String) -> some View {
        let scroll = dark ? darkScroll : lightScroll
        let custom = library.customThemes.map(\.key)
        let keys = BuiltinThemes.keys + custom + (BuiltinThemes.keys.contains(selection) || custom.contains(selection) ? [] : [selection])
        return VStack(alignment: .leading, spacing: UI.s(6)) {
            HStack {
                Text(dark ? L("Dark Mode", "深色模式") : L("Light Mode", "浅色模式"))
                    .font(.ui(size: 13, weight: .semibold)).foregroundStyle(Color.difText)
                if dark == (appearance == .dark) {
                    Text(L("— Active", "— 使用中")).font(.ui(size: 12)).foregroundStyle(Color.difText2)
                }
            }
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: UI.s(4)) {
                        ForEach(keys, id: \.self) { key in
                            let spec = library.preview(key)
                            let builtIn = BuiltinThemes.keys.contains(key)
                            let category = key == "default" ? L("Default", "默认") :
                                key == BuiltinThemes.keys.dropFirst().first ? L("Built-in", "内置") :
                                key == keys.dropFirst(BuiltinThemes.keys.count).first ? L("Custom", "自定义") : ""
                            VStack(alignment: .leading, spacing: UI.s(6)) {
                                Text(category).font(.ui(size: 10.5, weight: .medium)).foregroundStyle(Color.difText3)
                                    .frame(height: UI.s(13))
                                ThemeCard(title: key == "default" ? "DiffCode" : builtIn ? BuiltinThemes.title(key) : spec.name,
                                          colors: spec.side(dark: dark), selected: selection == key) {
                                    store.settings.chooseScheme(key, dark: dark)
                                }
                            }
                            .padding(.horizontal, UI.s(4))
                            .id(key)
                        }
                    }.padding(.horizontal, UI.s(8)).padding(.vertical, UI.s(9))
                    .background(ThemeScrollProbe(scroll: scroll))
                }
                .onAppear { reader.scrollTo(selection) }
                .onChange(of: keys) { _, _ in reader.scrollTo(selection) }
                .onChange(of: selection) { _, key in reader.scrollTo(key) }
                .onMoveCommand { direction in
                    guard let index = keys.firstIndex(of: selection), direction == .left || direction == .right else { return }
                    let next = index + (direction == .left ? -1 : 1)
                    if keys.indices.contains(next) { store.settings.chooseScheme(keys[next], dark: dark) }
                }
            }
            .padding(.bottom, scroll.limit > 0 ? UI.s(8) : 0)
            .overlay(alignment: .bottom) {
                if scroll.limit > 0 {
                    ThemeScrollbar(scroll: scroll, prominent: store.settings.prominentScrollbars)
                        .padding(.horizontal, UI.s(10))
                }
            }
            .background(Color.difSidebar, in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

/// The two strips each track their own native scroll position, including trackpad gestures.
@MainActor @Observable
private final class ThemeScroll {
    private(set) var limit: CGFloat = 0
    private(set) var fraction: CGFloat = 1
    private(set) var offset: CGFloat = 0
    @ObservationIgnored weak var view: NSScrollView?

    func refresh() {
        guard let view, let document = view.documentView else { return }
        let bounds = view.contentView.bounds
        let width = document.frame.width
        limit = width > bounds.width + 0.5 ? width - bounds.width : 0
        fraction = width > 0 ? min(1, bounds.width / width) : 1
        offset = min(limit, max(0, bounds.minX))
    }

    @discardableResult
    func move(to target: CGFloat) -> Bool {
        guard let view, limit > 0 else { return false }
        let clip = view.contentView
        let x = min(limit, max(0, target))
        guard abs(x - clip.bounds.minX) > 0.5 else { return false }
        clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
        view.reflectScrolledClipView(clip)
        refresh()
        return true
    }

    func wheel(_ ticks: CGFloat) -> Bool {
        move(to: offset - ticks * (UI.s(108) + 3 * UI.s(4)))
    }
}

private struct ThemeScrollbar: View {
    let scroll: ThemeScroll
    let prominent: Bool
    @State private var grab: CGFloat?
    @State private var hovering = false

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let thumb = min(width, max(UI.s(24), width * scroll.fraction))
            let travel = width - thumb
            let left = travel * scroll.offset / max(1, scroll.limit)
            let active = hovering || grab != nil
            Capsule().fill(Color.difText.opacity(active ? 0.55 : prominent ? 0.42 : 0.26))
                .frame(width: thumb, height: UI.s(prominent || active ? 7 : 5))
                .offset(x: left)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    guard travel > 0 else { return }
                    let start = event.startLocation.x - left
                    let anchor = grab ?? ((0...thumb).contains(start) ? start : thumb / 2)
                    grab = anchor
                    scroll.move(to: (event.location.x - anchor) / travel * scroll.limit)
                }.onEnded { _ in grab = nil })
        }
        .frame(height: UI.s(13))
    }
}

private struct ThemeScrollProbe: NSViewRepresentable {
    let scroll: ThemeScroll

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.scroll = scroll
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.enabled = context.environment.isEnabled
        view.updateBounds()
    }

    final class Probe: NSView {
        weak var scroll: ThemeScroll?
        var enabled = false
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil, let view = enclosingScrollView else { return }
            scroll?.view = view
            let clip = view.contentView
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(updateBounds), name: NSView.boundsDidChangeNotification, object: clip)
            postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(updateBounds), name: NSView.frameDidChangeNotification, object: self)
            updateBounds()
            // Only translate discrete vertical mouse ticks inside this strip. Leave native gestures alone.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, enabled, event.window === window, !event.hasPreciseScrollingDeltas,
                      event.scrollingDeltaX == 0, event.scrollingDeltaY != 0, !event.modifierFlags.contains(.command),
                      visibleRect.contains(convert(event.locationInWindow, from: nil)),
                      scroll?.wheel(event.scrollingDeltaY) == true else { return event }
                return nil
            }
        }

        @objc func updateBounds() {
            DispatchQueue.main.async { [weak self] in self?.scroll?.refresh() }
        }
    }
}

private struct ThemeCard: View {
    let title: String
    let colors: ThemeColors
    let selected: Bool
    let select: () -> Void
    @State private var hovered = false

    private func color(_ slot: ThemeSlot) -> Color { Color(NSColor(rgba: colors[slot])) }

    var body: some View {
        Button(action: select) {
            VStack(spacing: UI.s(6)) {
                VStack(spacing: UI.s(8)) {
                    HStack(spacing: UI.s(8)) {
                        Text("Aa").font(.ui(size: 19, weight: .semibold)).foregroundStyle(color(.text))
                        Text("~/").font(.system(size: UI.s(13), weight: .bold, design: .monospaced))
                            .foregroundStyle(color(.terminalForeground)).padding(UI.s(4))
                            .background(color(.terminalBackground), in: RoundedRectangle(cornerRadius: 4))
                        RoundedRectangle(cornerRadius: 4).fill(color(.accent)).frame(width: UI.s(12), height: UI.s(22))
                    }
                    HStack(spacing: UI.s(-1)) {
                        ForEach([ThemeSlot.editorText, .gitRemoved, .string, .number, .function, .keyword, .constant, .comment], id: \.self) { slot in
                            Circle().fill(color(slot)).frame(width: UI.s(12), height: UI.s(12))
                        }
                    }
                }
                .frame(width: UI.s(108), height: UI.s(64))
                .background(color(.window), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.difBorder, lineWidth: 1))
                .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.difAccent.opacity(selected ? 1 : hovered ? 0.5 : 0), lineWidth: 2).padding(-3))
                Text(title).font(.ui(size: 11.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.difText : Color.difText2).lineLimit(1).frame(width: UI.s(108))
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }.help(title)
        .accessibilityLabel(title).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
