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
        let plan = store.layoutDisplayPlan
        HStack(spacing: 2) {
            PlanButton(preset: store.settings.layout, plan: plan,
                       shown: plan.map { store.layoutPlanRegions($0) },
                       solid: store.shownRegions, drawn: store.drawnRegions,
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
        let plan = store.layoutDisplayPlan
        SwitchChip(preset: preset, plan: plan, shown: plan.map { store.layoutPlanRegions($0) },
                   solid: on ? [region] : [], drawn: drawn, focus: region, title: title, help: help(on), isOn: on) {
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
    var plan: WindowLayout.Plan? = nil
    var shown: Set<WindowLayout.Region>? = nil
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
                FloorPlanIcon(preset: preset, plan: plan, shown: shown, solid: solid, drawn: drawn, focus: focus)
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
    var plan: WindowLayout.Plan? = nil
    var shown: Set<WindowLayout.Region>? = nil
    var solid: Set<WindowLayout.Region>
    var drawn: Set<WindowLayout.Region>
    var help: String
    var isActive: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            FloorPlanIcon(preset: preset, plan: plan, shown: shown, solid: solid, drawn: drawn)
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
    var preset: WindowLayout.Preset? = nil
    var plan: WindowLayout.Plan? = nil
    var shown: Set<WindowLayout.Region>? = nil
    var solid: Set<WindowLayout.Region> = []
    var drawn: Set<WindowLayout.Region> = WindowLayout.Region.usual
    var focus: WindowLayout.Region? = nil

    var body: some View {
        Canvas { context, size in
            let rects: [(WindowLayout.Region, CGRect)]
            if let plan {
                rects = FloorPlan.rects(plan: plan, shown: shown ?? drawn, in: size, gap: 1.5)
            } else {
                rects = FloorPlan.rects(preset ?? .standard, drawn: drawn, in: size, gap: 1.5)
            }
            for (region, rect) in rects {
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
        return scaled(solution.rects, big: big, in: size, gap: gap)
    }

    /// A saved custom plan drawn as a picture: every leaf it holds, hidden or shown.
    static func rects(plan: WindowLayout.Plan, shown: Set<WindowLayout.Region>, in size: CGSize, gap: CGFloat)
        -> [(WindowLayout.Region, CGRect)] {
        let big = CGRect(x: 0, y: 0, width: 1500, height: 940)
        let solution = WindowLayout.solve(plan, shown: shown, in: big)
        return scaled(solution.rects, big: big, in: size, gap: gap)
    }

    private static func scaled(_ rects: [(WindowLayout.Region, CGRect)], big: CGRect, in size: CGSize, gap: CGFloat)
        -> [(WindowLayout.Region, CGRect)] {
        let sx = size.width / big.width, sy = size.height / big.height
        return rects.map { region, r in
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

/// One grid for presets and saved layouts: their pictures share a top and their names one baseline at the bottom.
/// A saved layout has its two controls between them; a preset's picture grows into that room instead of stretching.
@MainActor
private enum LayoutCardSize {
    static let gap: CGFloat = 8
    static var width: CGFloat { max(146, UI.s(152)) }
    static var inset: CGFloat { UI.s(6) }
    /// The saved layout's picture, and the row its two controls take.
    static var picture: CGFloat { UI.s(56) }
    static var control: CGFloat { UI.s(24) }
    static var caption: CGFloat { UI.s(18) }
    static var spacing: CGFloat { UI.s(3) }
    /// The … menu's round button at the card's top right.
    static var menu: CGFloat { UI.s(20) }
    /// Picture, controls, name: the height every card in the grid has.
    static var height: CGFloat { 2 * inset + picture + spacing + control + spacing + caption }
    /// A preset keeps its picture at the original height and proportion; the controls' room is left blank under it,
    /// so its name lands on the same line as a saved layout's.
    static var presetPicture: CGFloat { UI.s(76) }
    static var presetGap: CGFloat { height - 2 * inset - presetPicture - spacing - caption }
}

/// The panel switches and the layouts available in this window.
struct LayoutPicker: View {
    var done: () -> Void
    @Environment(AppStore.self) private var store

    var body: some View {
        let preset = store.settings.layout
        let library = store.settings.layoutLibrary
        let activeCustomID = store.activeCustomLayout?.id
        let columns = 3
        let gap = LayoutCardSize.gap
        let count = WindowLayout.Preset.allCases.count + library.layouts.count + 1
        let rows = (count + columns - 1) / columns
        let pitch = LayoutCardSize.height + gap
        // Only the grid scrolls. The panel switches and file-tree control stay in reach.
        let screenHeight = store.window?.screen?.visibleFrame.height ?? NSScreen.main?.visibleFrame.height ?? 800
        let visibleRows = max(1, min(4, Int((screenHeight - UI.s(248)) / pitch)))
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L("Layout", "布局"))
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer(minLength: 8)
                SwitchChip(preset: preset, plan: store.layoutDisplayPlan,
                           shown: store.layoutDisplayPlan.map { store.layoutPlanRegions($0) },
                           solid: [.viewer], drawn: [.viewer], title: L("Diff Only", "只看 diff"),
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
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(LayoutCardSize.width), spacing: gap), count: columns), spacing: gap) {
                        ForEach(WindowLayout.Preset.allCases, id: \.self) { plan in
                            PlanCard(preset: plan, drawn: store.drawnRegions, graphPinned: store.graphVisible,
                                     isSelected: activeCustomID == nil && preset == plan) {
                                store.setLayout(plan)
                                done()
                            }
                        }
                        ForEach(library.layouts) { item in
                            CustomLayoutCard(item: item, isActive: item.id == activeCustomID, done: done)
                        }
                        NewLayoutCard {
                            done()
                            _ = store.startNewCustomLayout()
                        }
                    }
                }
                .frame(height: CGFloat(min(rows, visibleRows)) * pitch - gap)
                .scrollBounceBehavior(.basedOnSize)
                .onAppear {
                    if rows > visibleRows, let activeCustomID { proxy.scrollTo(activeCustomID) }
                }
            }
            if !store.graphVisible {
                Text(L("Once the Git graph is pinned, it shows left of Changes", "固定 Git 树后，它会显示在变更左侧"))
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
            Text(library.layouts.isEmpty
                 ? L("New layouts start from the current arrangement. Click Done to save.",
                     "新建布局沿用当前排列，点「完成」后保存。")
                 : L("Hold \(library.modifier.title) and drag a header, or click Edit. Use … to manage layouts.",
                     "按住 \(library.modifier.title) 拖动标题栏，或点「编辑」。点「…」管理布局。"))
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("⌥-click a part to show it alone; ⌥-click it again to put the rest back.",
                   "⌥ 单击一块区域，只显示那一块；再 ⌥ 单击，其余的回来。"))
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: LayoutCardSize.width * CGFloat(columns) + gap * CGFloat(columns - 1) + 28)
    }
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
    /// Whether the Git graph is pinned: the horizontal card always draws its column, faint while it is not (`#233`).
    var graphPinned = true
    var isSelected: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        let cardDrawn = preset == .horizontal ? drawn.union([.graph]) : drawn
        Button(action: action) {
            VStack(alignment: .leading, spacing: LayoutCardSize.spacing) {
                FloorPlanPicture(preset: preset, drawn: cardDrawn, faintGraph: preset == .horizontal && !graphPinned)
                    .frame(height: LayoutCardSize.presetPicture)
                Spacer(minLength: LayoutCardSize.presetGap)
                Text(preset.title)
                    .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.difText : Color.difText2)
                    .lineLimit(1)
                    .frame(height: LayoutCardSize.caption)
            }
            .padding(LayoutCardSize.inset)
            .frame(width: LayoutCardSize.width, height: LayoutCardSize.height, alignment: .topLeading)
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
        return preset.title + " · " + L("Once the Git graph is pinned, it shows left of Changes", "固定 Git 树后，它会显示在变更左侧")
    }
}

/// One saved custom layout: its thumbnail and name switch to it; the little controls under them belong to the card
/// in use, and the … menu manages any card without switching to it first.
private struct CustomLayoutCard: View {
    let item: WindowLayout.CustomLayout
    let isActive: Bool
    let done: () -> Void
    @Environment(AppStore.self) private var store
    @State private var hovering = false

    var body: some View {
        let active = isActive && !store.isEditingLayout
        VStack(spacing: LayoutCardSize.spacing) {
            Button {
                store.selectCustomLayout(item.id)
                done()
            } label: {
                CustomPlanPicture(item: item)
                    .frame(height: LayoutCardSize.picture)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.name)
            HStack(spacing: UI.s(6)) {
                Menu {
                    ForEach(WindowLayout.QuickModifier.allCases, id: \.self) { modifier in
                        Toggle(modifier.title, isOn: Binding(
                            get: { store.settings.layoutLibrary.modifier == modifier },
                            set: { on in if on { store.setLayoutModifier(modifier) } }))
                    }
                } label: {
                    HStack(spacing: UI.s(4)) {
                        Text(store.settings.layoutLibrary.modifier.title)
                        Image(systemName: "chevron.down")
                            .font(.ui(size: 8, weight: .semibold))
                    }
                    .fixedSize()
                    .frame(maxWidth: .infinity)
                    .frame(height: LayoutCardSize.control)
                    .background(controlBackground(active))
                    .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .disabled(!active)
                .help(active ? L("Quick-adjust key for the selected layout", "当前布局的快速调整按键")
                             : L("Switch to this layout to change the quick-adjust key", "切换到这份布局后可选择快速调整按键"))
                Button {
                    done()
                    _ = store.startEditingCustomLayout()
                } label: {
                    Text(L("Edit", "编辑"))
                        .fixedSize()
                        .frame(width: UI.s(46), height: LayoutCardSize.control)
                        .background(controlBackground(active))
                        .contentShape(Rectangle())
                }
                .disabled(!active)
                .help(active ? L("Edit this layout", "编辑这份布局")
                             : L("Switch to this layout to edit it", "切换到这份布局后可编辑"))
            }
            .buttonStyle(.plain)
            .font(.ui(size: 11.5, weight: .medium))
            .foregroundStyle(active ? Color.difText : Color.difText2)
            .frame(height: LayoutCardSize.control)
            // The name sits at the bottom of every card, under a preset's taller picture as under these controls.
            Button {
                store.selectCustomLayout(item.id)
                done()
            } label: {
                Text(item.name)
                    .font(.ui(size: 12, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? Color.difText : Color.difText2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(height: LayoutCardSize.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.name)
        }
        .padding(LayoutCardSize.inset)
        .frame(width: LayoutCardSize.width, height: LayoutCardSize.height)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(active ? Color.difSelection : (hovering ? Color.difHover : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(active ? Color.difAccent : Color.clear, lineWidth: 1.5)
        )
        .overlay(alignment: .topTrailing) {
            // A Menu with the borderless style drops its label's background, so the disc is a sibling behind a
            // transparent, equally sized menu label. It sits a little in from the thumbnail's top-right corner so
            // that its edge doesn't run along the thumbnail's: the theme's raised surface, translucent so the
            // thumbnail shows through, and more solid while the card is hovered.
            ZStack {
                Circle()
                    .fill(Color.difElevated.opacity(hovering ? 0.8 : 0.6))
                Menu {
                    Button(item.name) {}
                        .disabled(true)
                    Divider()
                    Button(L("Rename…", "重命名…")) {
                        done()
                        store.askRenameCustomLayout(item.id)
                    }
                    Button(L("Duplicate…", "复制…")) {
                        done()
                        store.askCopyCustomLayout(item.id)
                    }
                    Divider()
                    Button(role: .destructive) {
                        store.deleteCustomLayout(item.id)
                    } label: {
                        Text(L("Delete", "删除"))
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.ui(size: 12, weight: .bold))
                        .foregroundStyle(active ? Color.difText : Color.difText2)
                        .frame(width: LayoutCardSize.menu, height: LayoutCardSize.menu)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L("Rename, copy or delete this layout", "重命名、复制或删除这份布局"))
            }
            .frame(width: LayoutCardSize.menu, height: LayoutCardSize.menu)
            // The card's inset is where the thumbnail starts; the rest keeps the disc's edge off the thumbnail's.
            .padding(LayoutCardSize.inset + UI.s(4))
        }
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { hovering = $0 }
    }

    private func controlBackground(_ active: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(active ? Color.difHover : Color.difText.opacity(0.05))
    }
}

/// The card at the end of the custom ones: starts a draft from what is on screen and opens the editor.
private struct NewLayoutCard: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.difText2)
                Text(L("New Layout", "新建布局"))
                    .font(.ui(size: 12, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(1)
            }
            .frame(width: LayoutCardSize.width, height: LayoutCardSize.height)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(hovering ? Color.difHover : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.difHairline, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L("Start a new layout from the current arrangement", "以当前排列为起点新建布局"))
    }
}

/// A saved custom layout drawn as a floor plan: its visible parts shaded, its hidden parts a faint dashed outline.
struct CustomPlanPicture: View {
    let item: WindowLayout.CustomLayout

    var body: some View {
        let all = Set(WindowLayout.regions(in: item.plan.root))
        Canvas { context, size in
            for (region, rect) in FloorPlan.rects(plan: item.plan, shown: all, in: size, gap: 2) {
                let path = Path(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 2.5)
                if item.hidden.contains(region) {
                    context.fill(path, with: .color(.difText.opacity(0.06)))
                    context.stroke(path, with: .color(.difText.opacity(0.3)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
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
                let selected = store.activeCustomLayout == nil && store.settings.layout == preset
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
