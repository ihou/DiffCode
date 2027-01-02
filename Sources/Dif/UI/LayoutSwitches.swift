import SwiftUI

/// The layout button, and behind it the switches that show and hide the parts of the window and the floor plans to lay
/// it out by (#43). It sits at the right end of the viewer's header, or with the viewer hidden, of the header in the
/// window's top right corner, so it can always be clicked.
///
/// The button draws the floor plan in use with the parts that show solid. Laying out the window is rare, so the header
/// keeps only this one button (the user's ruling): a click opens the switches and the plans.
struct LayoutSwitches: View {
    /// The terminal's button beside it, which the terminal's own header goes without: it has its own to hide them.
    var terminalButton = true
    @Environment(AppStore.self) private var store
    @State private var choosing = false

    var body: some View {
        HStack(spacing: 2) {
            PlanButton(preset: store.settings.layout, solid: store.shownRegions, drawn: store.drawnRegions,
                       help: L("Layout and the parts shown…", "布局与显示的区域…"), isActive: choosing) { choosing = true }
                .popover(isPresented: $choosing, arrowEdge: .bottom) {
                    LayoutPicker { choosing = false }
                        .onDisappear { Self.giveKeyboardBack(to: store.window) }
                }
            // Showing the terminal is done all the time, unlike changing the layout: it keeps a button of its own.
            if terminalButton, AppEnvironment.hasTerminal, let project = store.currentProject {
                TerminalToggle(project: project)
            }
        }
        .fixedSize()
    }

    /// The popover had the keyboard once clicked, and closing it leaves no window with it: the next click in the
    /// window would only make it key again, and typing would go nowhere. Give it back, unless another window took it.
    /// (The window is read while the view is still there: the header may have been rebuilt by then.)
    private static func giveKeyboardBack(to window: NSWindow?) {
        DispatchQueue.main.async { [weak window] in
            guard NSApp.isActive, let window, NSApp.keyWindow == nil || NSApp.keyWindow?.isVisible == false else { return }
            window.makeKey()
        }
    }
}

/// Shows and hides the terminals, as ⌥F12 does. Lights up while they are shown, and carries a dot when one rings while
/// they are hidden.
private struct TerminalToggle: View {
    let project: Project
    @Environment(AppStore.self) private var store

    var body: some View {
        let terminals = store.terminals
        IconButton(symbol: "terminal", help: terminals.isVisible ? store.tip(L("Hide Terminal", "隐藏终端"), "view.terminal") : store.tip(L("Show Terminal", "显示终端"), "view.terminal"),
                   isActive: terminals.isVisible, size: 12.5) {
            terminals.toggle()
        }
        .overlay(alignment: .topTrailing) {
            if !terminals.isVisible, terminals.needsAttention(project) {
                Circle().fill(Color.orange).frame(width: 6, height: 6).offset(x: -3, y: 3).allowsHitTesting(false)
            }
        }
    }
}

/// One part's switch in the popover, its floor plan and its name: lit while the part shows. ⌥-click shows that part
/// alone.
private struct RegionSwitch: View {
    let region: WindowLayout.Region
    let preset: WindowLayout.Preset
    @Environment(AppStore.self) private var store

    var body: some View {
        let on = store.isOn(region)
        // The graph's place shows on its own switch, and on all of them once it is docked (#165).
        let drawn = region == .graph ? WindowLayout.Region.usual.union([.graph]) : store.drawnRegions
        SwitchChip(preset: preset, solid: on ? [region] : [], drawn: drawn, focus: region, title: title, help: help(on), isOn: on) {
            store.clickSwitch(region)
        }
        .overlay(alignment: .topTrailing) {
            if region == .terminal, !on, let project = store.currentProject, store.terminals.needsAttention(project) {
                Circle().fill(Color.orange).frame(width: 6, height: 6).offset(x: -3, y: 3).allowsHitTesting(false)
            }
        }
    }

    private var title: String {
        switch region {
        case .sidebar: L("Sidebar", "侧边栏")
        case .list: listTitle
        case .viewer: L("Diff", "diff")
        case .terminal: L("Terminal", "终端")
        case .graph: L("Graph", "Git 树")
        }
    }

    private var listTitle: String {
        guard let project = store.currentProject else { return L("Changes", "变更") }
        if store.showsFilesTab(project) { return L("Files", "文件") }
        return project.tab == .log ? L("Log", "提交历史") : L("Changes", "变更")
    }

    private func help(_ on: Bool) -> String {
        let alone = L(" · ⌥-click: this alone", " · ⌥ 单击：只显示这一块")
        let tab = store.currentProject?.tab ?? .changes
        let what = switch (region, on) {
        case (.sidebar, true): store.tip(L("Hide Sidebar", "隐藏侧边栏"), "view.projects")
        case (.sidebar, false): store.tip(L("Show Sidebar", "显示侧边栏"), "view.projects")
        case (.list, true): tab == .log ? L("Hide Log", "隐藏提交历史") : L("Hide Changes", "隐藏变更列表")
        case (.list, false): tab == .log ? L("Show Log", "显示提交历史") : L("Show Changes", "显示变更列表")
        case (.viewer, true): L("Hide Diff", "隐藏 diff")
        case (.viewer, false): L("Show Diff", "显示 diff")
        case (.terminal, true): store.tip(L("Hide Terminal", "隐藏终端"), "view.terminal")
        case (.terminal, false): store.tip(L("Show Terminal", "显示终端"), "view.terminal")
        case (.graph, true): L("Unpin the Git graph: it drops down from a branch again", "取消固定 Git 树：重新从分支处弹出")
        case (.graph, false):
            store.settings.layout == .horizontal
                ? L("Pin the Git graph left of Changes", "把 Git 树固定在「变更」左侧")
                : L("Pin the Git graph above Changes and the diff", "把 Git 树固定在「变更」和 diff 上方")
        }
        return what + alone
    }
}

/// A switch with a little floor plan and a name.
private struct SwitchChip: View {
    var preset: WindowLayout.Preset
    var solid: Set<WindowLayout.Region>
    var drawn: Set<WindowLayout.Region>
    var focus: WindowLayout.Region? = nil
    var title: String
    var help: String
    var isOn: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                FloorPlanIcon(preset: preset, solid: solid, drawn: drawn, focus: focus)
                    .frame(width: UI.s(18), height: UI.s(13))
                    .foregroundStyle(isOn ? Color.difAccent : Color.difText2)
                Text(title)
                    .font(.ui(size: 12, weight: isOn ? .semibold : .medium))
                    .foregroundStyle(isOn ? Color.difText : Color.difText2)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 8)
            .frame(height: UI.s(26))
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isOn ? Color.difSelection : (hovering ? Color.difHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// A header button whose icon is a little floor plan.
private struct PlanButton: View {
    var preset: WindowLayout.Preset
    var solid: Set<WindowLayout.Region>
    var drawn: Set<WindowLayout.Region>
    var help: String
    var isActive: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            FloorPlanIcon(preset: preset, solid: solid, drawn: drawn)
                .frame(width: UI.s(18), height: UI.s(13))
                .foregroundStyle(isActive ? Color.difAccent : Color.difText2)
                .frame(width: UI.s(26), height: UI.s(24))
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isActive ? Color.difSelection : (hovering ? Color.difHover : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// A floor plan drawn small in the foreground colour: the parts in `drawn` as outlines, those in `solid` filled. With a
/// `focus`, the other parts are drawn faint, so the plan says which part the button is about.
struct FloorPlanIcon: View {
    var preset: WindowLayout.Preset
    var solid: Set<WindowLayout.Region> = []
    var drawn: Set<WindowLayout.Region> = WindowLayout.Region.usual
    var focus: WindowLayout.Region? = nil

    var body: some View {
        Canvas { context, size in
            for (region, rect) in FloorPlan.rects(preset, drawn: drawn, in: size, gap: 1.5) {
                let path = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 1.2)
                var layer = context
                if let focus, focus != region { layer.opacity = 0.4 }
                if solid.contains(region) {
                    layer.fill(path, with: .foreground)
                } else {
                    layer.stroke(path, with: .foreground, lineWidth: 1)
                }
            }
        }
    }
}

/// Where the parts of a plan lie when it is drawn `size` big: laid out at a size where everything fits, then scaled
/// down, so the drawing has the plan's proportions rather than the parts' least sizes.
enum FloorPlan {
    static func rects(_ preset: WindowLayout.Preset, drawn: Set<WindowLayout.Region>, in size: CGSize, gap: CGFloat)
        -> [(WindowLayout.Region, CGRect)] {
        let big = CGRect(x: 0, y: 0, width: 1500, height: 940)
        var sizes = WindowLayout.Sizes()
        // One more part over the others (#165): each a little lower, so that the viewer is still to be seen.
        if drawn.contains(.graph) {
            for key in [WindowLayout.SizeKey.graphHeight, .listHeight, .terminalHeight] { sizes[key] *= 0.75 }
        }
        let solution = WindowLayout.solve(preset, shown: drawn, in: big, sizes: sizes)
        let sx = size.width / big.width, sy = size.height / big.height
        return solution.rects.map { region, r in
            // Each part keeps clear of the next by `gap`, and the outer ones meet the drawing's edge.
            let x0 = r.minX * sx, y0 = r.minY * sy, x1 = r.maxX * sx, y1 = r.maxY * sy
            let left = r.minX > 0.5 ? x0 + gap / 2 : x0
            let top = r.minY > 0.5 ? y0 + gap / 2 : y0
            let right = r.maxX < big.width - 0.5 ? x1 - gap / 2 : x1
            let bottom = r.maxY < big.height - 0.5 ? y1 - gap / 2 : y1
            return (region, CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top)))
        }
    }
}

/// Behind the layout button: a switch for each part there is, "the diff alone", and the seven floor plans, to pick one by
/// clicking it.
struct LayoutPicker: View {
    var done: () -> Void
    @Environment(AppStore.self) private var store

    var body: some View {
        let preset = store.settings.layout
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L("Layout", "布局"))
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer(minLength: 8)
                SwitchChip(preset: preset, solid: [.viewer], drawn: [.viewer], title: L("Diff Only", "只看 diff"),
                           help: L("Diff Only (⇧⌘F12) · again to put the rest back", "只看 diff (⇧⌘F12) · 再按一次恢复"),
                           isOn: store.shownRegions == [.viewer]) {
                    store.toggleMaximizeViewer()
                }
            }
            HStack(spacing: 4) {
                let available = store.availableRegions
                ForEach(WindowLayout.Region.allCases.filter(available.contains), id: \.self) { region in
                    RegionSwitch(region: region, preset: preset)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.cardWidth), spacing: 10), count: 3), spacing: 10) {
                ForEach(WindowLayout.Preset.allCases, id: \.self) { plan in
                    PlanCard(preset: plan, drawn: store.drawnRegions, graphPinned: store.graphVisible, isSelected: preset == plan) {
                        store.setLayout(plan)
                        done()
                    }
                }
            }
            if preset == .horizontal, !store.graphVisible {
                Text(PlanCard.graphHint)
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Under the projects, or a tab beside Changes and Log (#167).
            HStack(spacing: 8) {
                Text(L("File tree", "文件树"))
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText)
                Spacer(minLength: 8)
                FileTreePlacePicker()
            }
            Text(L("⌥-click a part to show it alone; ⌥-click it again to put the rest back.",
                   "⌥ 单击一块区域，只显示那一块；再 ⌥ 单击，其余的回来。"))
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: Self.cardWidth * 3 + 20 + 28)
    }

    /// English names five parts longer than Chinese does.
    private static var cardWidth: CGFloat { UI.s(Localization.isChinese ? 132 : 140) }
}

/// Where the file tree shows (#167): in the sidebar, or as a tab beside Changes and Log.
struct FileTreePlacePicker: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Picker("", selection: Binding(get: { store.settings.treeInList }, set: { store.setTreeInList($0) })) {
            Text(L("Sidebar", "侧边栏")).tag(false)
            Text(L("Tab beside Changes", "变更旁的标签")).tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: UI.s(240), alignment: .trailing)
    }
}

/// A floor plan drawn as a picture of the window, with its name under it.
struct PlanCard: View {
    let preset: WindowLayout.Preset
    var drawn = WindowLayout.Region.usual
    /// Whether the Git graph is pinned: the horizontal card always draws its column, faint while it is not (#233).
    var graphPinned = true
    var isSelected: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        let cardDrawn = preset == .horizontal ? drawn.union([.graph]) : drawn
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                FloorPlanPicture(preset: preset, drawn: cardDrawn, faintGraph: preset == .horizontal && !graphPinned)
                    .frame(height: UI.s(76))
                Text(preset.title)
                    .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.difText : Color.difText2)
                    .lineLimit(1)
            }
            .padding(7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? Color.difSelection : (hovering ? Color.difHover : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isSelected ? Color.difAccent : Color.clear, lineWidth: 1.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }

    private var help: String {
        guard preset == .horizontal, !graphPinned else { return preset.title }
        return preset.title + " · " + Self.graphHint
    }

    /// Said of the horizontal plan while the Git graph is not pinned.
    static var graphHint: String {
        L("Once the Git graph is pinned, it shows left of Changes", "固定 Git 树后，它会显示在「变更」左侧")
    }
}

/// A floor plan in shades of the text colour, outlined: the viewer faintest, then the sidebar, the list, a docked graph,
/// and the terminals strongest. Shades of the text read on any background; the window's own colours all but vanished on a
/// dark one.
struct FloorPlanPicture: View {
    let preset: WindowLayout.Preset
    var drawn = WindowLayout.Region.usual
    /// Draws the Git graph column as a light dashed placeholder (#233), for an unpinned graph in the horizontal plan.
    var faintGraph = false

    var body: some View {
        Canvas { context, size in
            for (region, rect) in FloorPlan.rects(preset, drawn: drawn, in: size, gap: 2) {
                let path = Path(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 2.5)
                if region == .graph && faintGraph {
                    context.fill(path, with: .color(.difText.opacity(0.10)))
                    context.stroke(path, with: .color(.difText.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    continue
                }
                let strength: Double = switch region {
                case .viewer: 0.18
                case .sidebar: 0.32
                case .list: 0.48
                case .graph: 0.61
                case .terminal: 0.74
                }
                context.fill(path, with: .color(.difText.opacity(strength)))
            }
            context.stroke(Path(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5), cornerRadius: 5),
                           with: .color(.difText.opacity(0.55)), lineWidth: 1)
        }
    }
}

extension WindowLayout.Preset {
    /// Its name where it is picked.
    var title: String {
        switch self {
        case .standard: L("Standard", "标准")
        case .terminalBottom: L("Full-Width Terminal", "终端通栏")
        case .terminalRight: L("Terminal Right", "终端在右")
        case .listRight: L("Changes Right", "变更在右")
        case .listTop: L("Changes on Top", "变更在上")
        case .compact: L("Compact", "紧凑")
        case .horizontal: L("Single Row", "横排")
        }
    }
}

/// The seven floor plans in a row, small, for Settings: the one in use outlined.
struct LayoutChoices: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 4) {
            ForEach(WindowLayout.Preset.allCases, id: \.self) { preset in
                let selected = store.settings.layout == preset
                let drawn = preset == .horizontal ? WindowLayout.Region.usual.union([.graph]) : WindowLayout.Region.usual
                Button {
                    store.setLayout(preset)
                } label: {
                    FloorPlanPicture(preset: preset, drawn: drawn, faintGraph: preset == .horizontal && !store.graphVisible)
                        .frame(width: UI.s(30), height: UI.s(20))
                        .padding(3)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(selected ? Color.difAccent : Color.clear, lineWidth: 1.5)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(preset.title)
            }
        }
    }
}
