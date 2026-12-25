import SwiftUI

/// Dims the window and floats the active popup near the top, Spotlight-style.
struct PopupLayer: View {
    var popup: Popup
    @Environment(AppStore.self) private var store

    var body: some View {
        switch popup {
        case .gitGraph:
            GitGraphLayer()
        case .dialog:
            if let request = store.dialog {
                ZStack {
                    // Asked from the Git graph, the question floats over it (#84); the graph only shows.
                    if store.graphUnderDialog {
                        GitGraphLayer().allowsHitTesting(false)
                    }
                    Color.black.opacity(0.28)
                        .contentShape(Rectangle())
                        .onTapGesture { store.answerDialog(confirmed: false) }
                    DialogView(request: request)
                        .frame(width: UI.s(request.width ?? 440))
                        .popupPanel()
                        .padding(24)
                }
            }
        default:
            ZStack(alignment: .top) {
                Color.black.opacity(0.22)
                    .contentShape(Rectangle())
                    .onTapGesture { store.dismissPopup() }
                Group {
                    switch popup {
                    case .quickOpen: QuickOpenView().frame(width: UI.s(660))
                    case .findInPath: FindInPathView().frame(width: UI.s(900), height: 640)
                    case .goToLine: GoToLineView().frame(width: UI.s(320))
                    case .goToPath: GoToPathView().frame(width: UI.s(620))
                    case .outline: OutlineView().frame(width: UI.s(480))
                    case .keymap: KeymapView().frame(width: UI.s(720))
                    case .settings: SettingsView().frame(width: UI.s(660))
                    case .gitGraph, .dialog: EmptyView()
                    }
                }
                .popupPanel()
                .padding(.top, popup == .findInPath ? 56 : 90)
                .padding(.horizontal, 24)
                .padding(.bottom, 24) // so a tall popup shrinks (and scrolls) in a short window
            }
        }
    }
}

// MARK: - Quick open

struct QuickOpenView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var model = store.quickOpen
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.ui(size: 15, weight: .medium)).foregroundStyle(Color.difText2)
                SearchField(text: $model.query, placeholder: placeholder(model.scope), font: .systemFont(ofSize: 16 * UI.scale),
                            focusToken: model.focusToken,
                            onMove: { model.move($0) },
                            onSubmit: { model.activate() },
                            onCancel: { store.dismissPopup() },
                            onTab: { model.cycleScope($0 ? -1 : 1) })
                    .frame(height: UI.s(24))
                if model.isIndexing { ProgressView().controlSize(.small).scaleEffect(0.7) }
                if model.scope == .merge {
                    Text(L("Merge into \(model.mergeTarget)", "合并到 \(model.mergeTarget)"))
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if model.scope == .remoteBranches, case .push(let local) = model.remoteUse {
                    Text(L("Push \(local) to", "推送 \(local) 到"))
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if model.scope != .recent, model.scope != .branches, model.scope != .stashes, model.scope != .merge, model.scope != .remoteBranches {
                    HStack(spacing: 2) {
                        ScopeTab(title: L("All", "全部"), isSelected: model.scope == .all) { model.setScope(.all) }
                        ScopeTab(title: L("Files", "文件"), isSelected: model.scope == .files) { model.setScope(.files) }
                        ScopeTab(title: L("Actions", "操作"), isSelected: model.scope == .actions) { model.setScope(.actions) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .frame(height: UI.s(52))

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if model.items.isEmpty {
                Text(emptyText(model))
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText3)
                    .frame(maxWidth: .infinity)
                    .frame(height: UI.s(76))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                                // Known by its item alone: with its place in the list as another identity (`.id(index)`),
                                // macOS 27 kept showing the row that was there before the query changed.
                                QuickOpenRow(item: item, isSelected: index == model.selected)
                                    .contentShape(Rectangle())
                                    .onTapGesture { model.activate(index) }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(maxHeight: 440)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: model.selected) { _, index in
                        if model.items.indices.contains(index) { proxy.scrollTo(model.items[index].id) }
                    }
                }
            }

            if model.scope == .merge {
                Rectangle().fill(Color.difHairline).frame(height: 1)
                MergeOptionsRow(options: $model.mergeOptions)
            }
            Rectangle().fill(Color.difHairline).frame(height: 1)
            HStack(spacing: 14) {
                Hint(keys: "↑↓", text: L("Navigate", "选择"))
                if model.scope == .merge {
                    Hint(keys: "↩", text: L("Merge", "合并"))
                    Spacer()
                    Text(L("Or type a tag or a commit", "也可输入标签或提交哈希"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                } else if model.scope == .branches {
                    Hint(keys: "↩", text: L("Compare", "比较"))
                    Spacer()
                    Text(L("Branches compare from where they forked from HEAD · or type a commit", "分支从与 HEAD 的分叉点开始比较 · 也可输入提交哈希"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                } else if model.scope == .remoteBranches {
                    Hint(keys: "↩", text: L("Choose", "确定"))
                    Spacer()
                    Text(model.remoteUse == .pull ? L("Branches as of the last fetch", "以上次获取到的分支为准") : L("Or type a new branch’s name", "也可输入新分支的名字"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                } else if model.scope == .stashes {
                    Hint(keys: "↩", text: L("View", "查看"))
                    Spacer()
                    Text(L("Apply, pop or drop it from the bar over the list", "在列表上方的横条里应用、弹出或删除"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                } else {
                    Hint(keys: "↩", text: L("Open", "打开"))
                    Hint(keys: "⇥", text: L("Switch tab", "切换标签"))
                    Spacer()
                    Text(L("Tip: add :42 to jump to a line", "提示：末尾加 :42 可直接跳到该行"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(30))
        }
        .onChange(of: model.query) { _, _ in model.update() }
    }

    private func placeholder(_ scope: QuickOpenModel.Scope) -> String {
        switch scope {
        case .all: return L("Search files and actions", "搜索文件和操作")
        case .files: return L("Go to file — try abbreviations like \"mavm\"", "查找文件 — 支持缩写，例如 mavm")
        case .actions: return L("Find an action", "查找操作")
        case .recent: return L("Recent files", "最近的文件")
        case .branches: return L("Compare the working tree with a branch, tag or commit", "将工作区与分支、标签或提交比较")
        case .stashes: return L("Stashes", "Stash 列表")
        case .merge: return L("Pick a branch to merge", "选择要合并的分支")
        case .remoteBranches:
            return store.quickOpen.remoteUse == .pull ? L("Pick the remote branch to pull", "选择要拉取的远程分支") : L("Pick a remote branch", "选择远程分支")
        }
    }

    private func emptyText(_ model: QuickOpenModel) -> String {
        if model.scope == .branches || model.scope == .merge {
            return model.isIndexing ? L("Reading branches…", "正在读取分支…") : L("No branches · type a commit hash", "没有分支 · 可输入提交哈希")
        }
        if model.scope == .remoteBranches {
            if model.isIndexing { return L("Reading branches…", "正在读取分支…") }
            return model.remoteUse == .pull ? L("No such remote branch · one made just now shows after a fetch", "没有这个远程分支 · 刚新建的要先获取一次")
                                            : L("Not a valid branch name", "不是有效的分支名")
        }
        if model.scope == .stashes {
            if model.isIndexing { return L("Reading stashes…", "正在读取 stash…") }
            return model.query.isEmpty ? L("No stashes", "没有 stash") : L("Nothing found", "没有找到")
        }
        if model.isIndexing { return L("Indexing files…", "正在索引文件…") }
        return model.query.isEmpty ? L("Type to search", "输入以搜索") : L("Nothing found", "没有找到")
    }
}

/// Git ▸ Merge…'s boxes (#133), as git's own options. The ones another decides are ticked or not, and dimmed.
private struct MergeOptionsRow: View {
    @Binding var options: Git.MergeOptions

    var body: some View {
        HStack(spacing: 18) {
            Box(title: L("No fast-forward", "不快进"), flag: "--no-ff", isOn: options.showsNoFastForward,
                isEnabled: options.noFastForwardApplies) { options.noFastForward.toggle() }
            Box(title: L("Squash", "压缩"), flag: "--squash", isOn: options.squash, isEnabled: true) { options.squash.toggle() }
            Box(title: L("Don't commit", "不自动提交"), flag: "--no-commit", isOn: options.showsNoCommit,
                isEnabled: options.noCommitApplies) { options.noCommit.toggle() }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(height: UI.s(34))
    }

    private struct Box: View {
        var title: String
        var flag: String
        var isOn: Bool
        var isEnabled: Bool
        var action: () -> Void

        var body: some View {
            Button(action: action) {
                HStack(spacing: 6) {
                    Image(systemName: isOn ? "checkmark.square.fill" : "square")
                        .font(.ui(size: 13))
                        .foregroundStyle(isOn ? Color.difAccent : Color.difText3)
                    Text(title).font(.ui(size: 12)).foregroundStyle(Color.difText)
                    Text(flag).font(.code(10.5)).foregroundStyle(Color.difText3)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1 : 0.45)
        }
    }
}

private struct ScopeTab: View {
    var title: String
    var isSelected: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.ui(size: 11.5, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.difText : Color.difText2)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(isSelected ? Color.difChip : Color.clear))
        }
        .buttonStyle(.plain)
    }
}

private struct Hint: View {
    var keys: String
    var text: String

    var body: some View {
        HStack(spacing: 4) {
            KeyCaps(shortcut: keys, size: 10)
            Text(text).font(.ui(size: 11)).foregroundStyle(Color.difText3)
        }
    }
}

private struct QuickOpenRow: View {
    var item: QuickOpenModel.Item
    var isSelected: Bool
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 9) {
            switch item {
            case .file(let projectID, let path, let positions, let kind):
                let name = (path as NSString).lastPathComponent
                let directory = (path as NSString).deletingLastPathComponent
                FileIcon(path: path, size: 13)
                Text(FuzzyHighlight.text(name, positions: positions, offset: path.utf8.count - name.utf8.count, base: Color.status(kind)))
                    .font(.ui(size: 13))
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(FuzzyHighlight.text(directory, positions: positions, offset: 0, base: Color.difText3, size: 11.5))
                    .font(.ui(size: 11.5))
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 6)
                if projectID != store.selectedProjectID, let owner = store.project(projectID) {
                    Text(owner.name).font(.ui(size: 10.5)).foregroundStyle(Color.difText3)
                }
                if let kind {
                    Text(kind.letter).font(.ui(size: 10.5, weight: .bold, design: .rounded)).foregroundStyle(Color.status(kind))
                }
            case .action(let command, let english):
                Image(systemName: command.symbol)
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(18))
                Text(command.title).font(.ui(size: 13)).foregroundStyle(Color.difText).lineLimit(1).layoutPriority(1)
                if let english {
                    Text(english.replacingOccurrences(of: "…", with: ""))
                        .font(.ui(size: 11.5)).foregroundStyle(Color.difText3).lineLimit(1)
                }
                Spacer(minLength: 6)
                KeyCaps(shortcut: command.shortcut)
            case .ref(let ref, let positions):
                Image(systemName: ref.kind == .tag ? "tag" : (ref.kind == .remote ? "cloud" : "arrow.triangle.branch"))
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(18))
                Text(FuzzyHighlight.text(ref.shortName, positions: positions, offset: 0, base: Color.difText))
                    .font(.ui(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if ref.isHead {
                    Text(L("current", "当前")).font(.ui(size: 10.5, weight: .semibold)).foregroundStyle(Color.difAdded)
                }
                Spacer(minLength: 6)
                Text(ref.date.formatted(.relative(presentation: .named)))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
            case .revision(let text):
                Image(systemName: "number")
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(18))
                Text(store.quickOpen.scope == .merge ? L("Merge “\(text)”", "合并“\(text)”") : L("Compare with commit “\(text)”", "与提交“\(text)”比较"))
                    .font(.ui(size: 13)).foregroundStyle(Color.difText).lineLimit(1)
                Spacer(minLength: 6)
            case .newRemoteBranch(let target):
                Image(systemName: "plus")
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difAccent)
                    .frame(width: UI.s(18))
                Text(target.name).font(.ui(size: 13)).foregroundStyle(Color.difText).lineLimit(1).truncationMode(.middle)
                Text(L("new branch", "新分支")).font(.ui(size: 10.5, weight: .semibold)).foregroundStyle(Color.difAccent)
                Spacer(minLength: 6)
            case .stash(let entry, let positions):
                Image(systemName: "tray.full")
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(18))
                Text(FuzzyHighlight.text(entry.title, positions: positions, offset: 0, base: Color.difText))
                    .font(.ui(size: 13))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Text([entry.branch.map { L("on \($0)", "在 \($0)") }, entry.untracked != nil ? L("with new files", "含新文件") : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(entry.date.formatted(.relative(presentation: .named)))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
            case .stashChanges(let count):
                Image(systemName: "tray.and.arrow.down")
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difAccent)
                    .frame(width: UI.s(18))
                Text(L("Stash Local Changes…", "Stash 本地改动…")).font(.ui(size: 13)).foregroundStyle(Color.difText).lineLimit(1)
                Text(count == 1 ? L("1 file", "1 个文件") : L("\(count) files", "\(count) 个文件"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                Spacer(minLength: 6)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: UI.s(30))
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
                .padding(.horizontal, 6)
        )
    }
}

/// Text styling goes through the attribute keys (`text[Attr.Foreground.self] = …`): the shorthand
/// `text.foregroundColor = …` forms key paths that SwiftUI has not marked Sendable, which the race checker flags.
enum Attr {
    typealias Foreground = AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute
    typealias Background = AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute
    typealias Font = AttributeScopes.SwiftUIAttributes.FontAttribute
}

@MainActor
enum FuzzyHighlight {
    /// Emphasises the characters the fuzzy matcher landed on. `positions` are byte offsets into the full path.
    static func text(_ text: String, positions: [Int], offset: Int, base: Color, size: CGFloat = 13) -> AttributedString {
        var result = AttributedString(text)
        result[Attr.Foreground.self] = base
        guard !positions.isEmpty else { return result }
        let utf8 = text.utf8
        for position in positions {
            let local = position - offset
            guard local >= 0, local < utf8.count else { continue }
            let start = utf8.index(utf8.startIndex, offsetBy: local)
            guard let lower = start.samePosition(in: text), lower < text.endIndex else { continue }
            let upper = text.index(after: lower)
            if let range = Range(lower..<upper, in: result) {
                result[range][Attr.Foreground.self] = Color.difAccent
                result[range][Attr.Font.self] = .ui(size: size, weight: .bold)
            }
        }
        return result
    }
}

// MARK: - Find in Files

/// Hosts the read-only preview canvas inside the Find in Files popup.
private struct PreviewHost: NSViewRepresentable {
    var attach: (CodeScrollContainer) -> Void

    func makeNSView(context: Context) -> CodeScrollContainer {
        let container = CodeScrollContainer(frame: .zero)
        attach(container)
        return container
    }

    func updateNSView(_ view: CodeScrollContainer, context: Context) {}
}

struct FindInPathView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var model = store.finder
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "text.magnifyingglass").font(.ui(size: 15, weight: .medium)).foregroundStyle(Color.difText2)
                SearchField(text: $model.query, placeholder: L("Find in files", "在文件中查找"), font: .systemFont(ofSize: 16 * UI.scale),
                            focusToken: model.focusToken,
                            onMove: { model.move($0) },
                            onSubmit: { model.activate() },
                            onCancel: { store.dismissPopup() })
                    .frame(height: UI.s(24))
                OptionToggle(label: "Aa", help: L("Match case", "区分大小写"), isOn: model.options.caseSensitive) {
                    model.options.caseSensitive.toggle()
                    model.search()
                }
                OptionToggle(label: "W", help: L("Whole words", "全词匹配"), isOn: model.options.wholeWord) {
                    model.options.wholeWord.toggle()
                    model.search()
                }
                OptionToggle(label: ".*", help: L("Regular expression", "正则表达式"), isOn: model.options.regex) {
                    model.options.regex.toggle()
                    model.search()
                }
            }
            .padding(.horizontal, 16)
            .frame(height: UI.s(52))

            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "doc").font(.ui(size: 10.5)).foregroundStyle(Color.difText3)
                    TextField(L("File mask, e.g. *.kt", "文件过滤，例如 *.kt"), text: $model.options.fileMask)
                        .textFieldStyle(.plain)
                        .font(.ui(size: 12))
                        .frame(width: UI.s(170))
                        .onSubmit { model.search() }
                }
                .padding(.horizontal, 8)
                .frame(height: UI.s(24))
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                if store.projects.count > 1 {
                    HStack(spacing: 2) {
                        ScopeTab(title: L("This Project", "当前项目"), isSelected: !model.allProjects) {
                            model.allProjects = false
                            model.search()
                        }
                        ScopeTab(title: L("All Projects", "所有项目"), isSelected: model.allProjects) {
                            model.allProjects = true
                            model.search()
                        }
                    }
                }
                Spacer()
                if model.isSearching { ProgressView().controlSize(.small).scaleEffect(0.65) }
                Text(summary(model))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(model.errorText == nil ? Color.difText3 : Color.difRemoved)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.hits) { hit in
                            FindHitRow(hit: hit, isSelected: hit.id == model.selected,
                                       projectName: model.allProjects ? store.project(hit.projectID)?.name : nil)
                                .id(hit.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    model.select(hit.id)
                                    if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { model.activate() }
                                }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(height: 236)
                .onChange(of: model.selected) { _, index in proxy.scrollTo(index) }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)
            HStack(spacing: 6) {
                if !model.previewPath.isEmpty {
                    FileIcon(path: model.previewPath, size: 11)
                    Text(model.previewPath).font(.ui(size: 11.5)).foregroundStyle(Color.difText2).lineLimit(1).truncationMode(.head)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(height: UI.s(26))
            .background(Color.difPanel.opacity(0.6))

            ZStack {
                PreviewHost { model.attachPreview($0) }
                if model.previewDocument == nil {
                    Color.difWindow
                    Text(model.query.count < 2 ? L("Type at least two characters", "至少输入两个字符") : (model.isSearching ? "" : L("No matches", "没有匹配项")))
                        .font(.ui(size: 12.5))
                        .foregroundStyle(Color.difText3)
                }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)
            HStack(spacing: 14) {
                Hint(keys: "↑↓", text: L("Navigate", "选择"))
                Hint(keys: "↩", text: L("Open in viewer", "在查看器中打开"))
                Hint(keys: "Esc", text: L("Close", "关闭"))
                Spacer()
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(30))
        }
        .onChange(of: model.query) { _, _ in model.queryChanged() }
    }

    private func summary(_ model: FindInPathModel) -> String {
        if let error = model.errorText { return error }
        guard !model.hits.isEmpty else { return "" }
        let count = model.truncated ? "\(model.hits.count)+" : "\(model.hits.count)"
        return L("\(count) matches in \(model.fileCount) files", "\(model.fileCount) 个文件中有 \(count) 处匹配")
    }
}

private struct OptionToggle: View {
    var label: String
    var help: String
    var isOn: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.ui(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(isOn ? Color.difAccent : Color.difText2)
                .frame(width: UI.s(28), height: UI.s(24))
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isOn ? Color.difSelection : Color.difChip))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct FindHitRow: View {
    var hit: FindInPathModel.Hit
    var isSelected: Bool
    var projectName: String?

    var body: some View {
        HStack(spacing: 10) {
            Text(snippet)
                .font(.code(12))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if let projectName {
                Text(projectName).font(.ui(size: 10.5)).foregroundStyle(Color.difText3).lineLimit(1)
            }
            Text((hit.path as NSString).lastPathComponent)
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText2)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 240, alignment: .trailing)
            Text("\(hit.line)")
                .font(.ui(size: 11, design: .monospaced))
                .foregroundStyle(Color.difText3)
                .frame(minWidth: 34, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: UI.s(24))
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
                .padding(.horizontal, 6)
        )
        .help(hit.path)
    }

    private var snippet: AttributedString {
        let ns = hit.text as NSString
        guard let match = hit.match, match.upperBound <= ns.length else {
            var plain = AttributedString(String(hit.text.prefix(240)))
            plain[Attr.Foreground.self] = Color.difText
            return plain
        }
        var before = AttributedString(ns.substring(to: match.lowerBound))
        before[Attr.Foreground.self] = Color.difText2
        var middle = AttributedString(ns.substring(with: NSRange(location: match.lowerBound, length: match.count)))
        middle[Attr.Foreground.self] = Color.difText
        middle[Attr.Background.self] = Color(NSColor(hex: 0xE8B339, alpha: 0.38))
        let tailEnd = min(ns.length, match.upperBound + 200)
        var after = AttributedString(ns.substring(with: NSRange(location: match.upperBound, length: tailEnd - match.upperBound)))
        after[Attr.Foreground.self] = Color.difText2
        return before + middle + after
    }
}

// MARK: - Go to line

struct GoToLineView: View {
    @Environment(AppStore.self) private var store
    @State private var text = ""

    var body: some View {
        let side = store.viewer.container?.canvas.editSide ?? .right
        let total = store.viewer.document?.buffer(side).lines.count ?? 0
        HStack(spacing: 10) {
            Image(systemName: "arrow.right.to.line").font(.ui(size: 14, weight: .medium)).foregroundStyle(Color.difText2)
            SearchField(text: $text, placeholder: L("Line number (1–\(total))", "行号 (1–\(total))"), font: .systemFont(ofSize: 15 * UI.scale),
                        focusToken: 1,
                        onSubmit: {
                            let digits = text.split(separator: ":").first.map(String.init) ?? text
                            store.dismissPopup(restoreFocus: false)
                            if let line = Int(digits.trimmingCharacters(in: .whitespaces)) { store.viewer.reveal(line: line, asShown: true) }
                            store.viewer.focusCanvas()
                        },
                        onCancel: { store.dismissPopup() })
                .frame(height: UI.s(22))
        }
        .padding(.horizontal, 16)
        .frame(height: UI.s(48))
    }
}


// MARK: - Go to path

/// Finder's ⌘⇧G for the project on screen: a path typed in, Tab stepping through the folders below it, Return taking
/// the folder into the tree or the file into the viewer. `~` is the home folder, and a relative path starts at the
/// project's own folder; anything outside the project is refused, since that is the scope this was asked for.
struct GoToPathView: View {
    @Environment(AppStore.self) private var store
    @State private var text = ""
    @State private var picked = 0

    var body: some View {
        let matches = completions
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.turn.down.right").font(.ui(size: 14, weight: .medium)).foregroundStyle(Color.difText2)
                SearchField(text: $text, placeholder: L("Path in this project", "当前项目里的路径"),
                            font: .systemFont(ofSize: 15 * UI.scale),
                            focusToken: 1,
                            onMove: { move($0, in: matches.count) },
                            onSubmit: { submit(matches) },
                            onCancel: { store.dismissPopup() },
                            onTab: { backwards in complete(matches, backwards: backwards) })
                    .onAppear { if let root = project?.url { entries = scan(root) } }
                    .onChange(of: text) { _, _ in picked = 0 }
            }
            .padding(.horizontal, 16)
            .frame(height: UI.s(44))
            if !matches.isEmpty {
                Divider().overlay(Color.difHairline)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(matches.prefix(8).enumerated()), id: \.offset) { index, match in
                        HStack(spacing: 8) {
                            Image(systemName: match.hasSuffix("/") ? "folder" : "doc.text")
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                            Text(match)
                                .font(.ui(size: 12))
                                .foregroundStyle(index == picked ? Color.difText : Color.difText2)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .frame(height: UI.s(22))
                        .background(index == picked ? Color.difAccent.opacity(0.16) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { store.dismissPopup(restoreFocus: false); store.goToPath(match) }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: What the project holds

    private var project: Project? { store.currentProject }

    /// Every path in the project, read once as the field opens: a keystroke filters this, it does not walk the disk.
    @State private var entries: [String] = []

    /// What the typed text matches, anywhere in the project — not only in the folder it names: `target` finds
    /// `linksight-ws-dao/target/` as well as `target/`.
    private var completions: [String] {
        if entries.isEmpty { return [] }
        let typed = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !typed.isEmpty else { return Array(entries.prefix(200)) }
        var prefix: [String] = []
        var elsewhere: [String] = []
        for entry in entries {
            let lower = entry.lowercased()
            let name = lower.hasSuffix("/") ? String(lower.dropLast()).split(separator: "/").last.map(String.init) ?? "" : lower.split(separator: "/").last.map(String.init) ?? ""
            if lower.hasPrefix(typed) || name.hasPrefix(typed) {
                prefix.append(entry)
            } else if lower.contains(typed) {
                elsewhere.append(entry)
            }
        }
        // Shallow first: `target/` before `a/b/c/target/`.
        let byDepth = { (a: String, b: String) in
            let da = a.filter { $0 == "/" }.count, db = b.filter { $0 == "/" }.count
            return da == db ? a.lowercased() < b.lowercased() : da < db
        }
        prefix.sort(by: byDepth)
        elsewhere.sort(by: byDepth)
        return Array((prefix + elsewhere).prefix(200))
    }

    /// Reads the project once: every file and folder below it, folders ending with `/`.
    private func scan(_ root: URL) -> [String] {
        var out: [String] = []
        let limit = 20_000
        let rootPath = root.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                             options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return out }
        for case let url as URL in enumerator {
            if out.count >= limit { break }
            if url.lastPathComponent == ".git" { enumerator.skipDescendants(); continue }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            let relative = String(url.standardizedFileURL.path.dropFirst(rootPath.count + 1))
            out.append(relative + (isDirectory ? "/" : ""))
        }
        return out
    }

    private func move(_ delta: Int, in count: Int) {
        guard count > 0 else { return }
        picked = min(max(picked + delta, 0), count - 1)
    }

    /// Tab: the longest beginning all the matches share, then into it if it is a folder.
    private func complete(_ matches: [String], backwards: Bool) {
        guard !matches.isEmpty else { return }
        let common = matches.reduce(matches[0]) { shared, next in String(shared.commonPrefix(with: next)) }
        if matches.count == 1, common.hasSuffix("/") {
            text = matches[0]
        } else if !common.isEmpty {
            text = common
        }
        picked = 0
    }

    private func submit(_ matches: [String]) {
        let typed = text.trimmingCharacters(in: .whitespaces)
        let target = matches.indices.contains(picked) && picked > 0 ? matches[picked] : typed
        store.dismissPopup(restoreFocus: false)
        store.goToPath(target)
    }
}

// MARK: - Outline

/// The headings of the Markdown file on screen, indented by level: typing narrows the list, Return goes to the one
/// picked (#42). It opens on the heading the reader is in.
struct OutlineView: View {
    @Environment(AppStore.self) private var store
    @State private var query = ""
    @State private var entries: [ViewerModel.OutlineEntry] = []
    @State private var selected = 0

    var body: some View {
        let shown = filtered
        let top = entries.map(\.level).min() ?? 1
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "list.bullet.indent").font(.ui(size: 14, weight: .medium)).foregroundStyle(Color.difText2)
                SearchField(text: $query, placeholder: L("Go to heading", "跳到标题"), font: .systemFont(ofSize: 15 * UI.scale),
                            focusToken: 1,
                            onMove: { move($0, in: shown.count) },
                            onSubmit: { if shown.indices.contains(selected) { go(shown[selected]) } },
                            onCancel: { store.dismissPopup() })
                    .frame(height: UI.s(22))
            }
            .padding(.horizontal, 16)
            .frame(height: UI.s(48))

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if shown.isEmpty {
                Text(entries.isEmpty ? L("No headings in this file", "这个文件里没有标题") : L("No heading matches", "没有匹配的标题"))
                    .font(.ui(size: 12.5))
                    .foregroundStyle(Color.difText3)
                    .frame(maxWidth: .infinity)
                    .frame(height: UI.s(64))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(shown.enumerated()), id: \.element.line) { index, entry in
                                OutlineRow(entry: entry, indent: query.isEmpty ? entry.level - top : 0, isSelected: index == selected)
                                    .contentShape(Rectangle())
                                    .onTapGesture { go(entry) }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(maxHeight: 440)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: selected) { _, index in
                        if shown.indices.contains(index) { proxy.scrollTo(shown[index].line) }
                    }
                    .onAppear { if shown.indices.contains(selected) { proxy.scrollTo(shown[selected].line, anchor: .center) } }
                }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)
            HStack(spacing: 14) {
                Hint(keys: "↑↓", text: L("Navigate", "选择"))
                Hint(keys: "↩", text: L("Go to", "跳转"))
                Spacer()
                Text(entries.count == 1 ? L("1 heading", "1 个标题") : L("\(entries.count) headings", "\(entries.count) 个标题"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 14)
            .frame(height: UI.s(30))
        }
        .onAppear {
            let outline = store.viewer.markdownOutline()
            entries = outline.entries
            selected = outline.current ?? 0
        }
        .onChange(of: query) { _, _ in selected = 0 }
    }

    /// The headings that hold every word typed, in any case.
    private var filtered: [ViewerModel.OutlineEntry] {
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return entries }
        return entries.filter { entry in
            let title = entry.title.lowercased()
            return words.allSatisfy { title.contains($0) }
        }
    }

    private func move(_ delta: Int, in count: Int) {
        guard count > 0 else { return }
        selected = max(0, min(count - 1, selected + delta))
    }

    private func go(_ entry: ViewerModel.OutlineEntry) {
        store.dismissPopup(restoreFocus: false)
        store.viewer.goToHeading(line: entry.line)
        store.viewer.focusCanvas()
    }
}

private struct OutlineRow: View {
    var entry: ViewerModel.OutlineEntry
    var indent: Int
    var isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text("H\(entry.level)")
                .font(.ui(size: 9.5, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.difText3)
                .frame(width: UI.s(20), alignment: .leading)
            Text(entry.title.isEmpty ? L("(untitled)", "（无标题）") : entry.title)
                .font(.ui(size: 13, weight: entry.level <= 2 ? .medium : .regular))
                .foregroundStyle(entry.title.isEmpty ? Color.difText3 : (entry.level <= 2 ? Color.difText : Color.difText2))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
        }
        .padding(.leading, 12 + UI.s(16) * CGFloat(min(indent, 5)))
        .padding(.trailing, 12)
        .frame(height: UI.s(28))
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.difSelection : Color.clear)
                .padding(.horizontal, 6)
        )
    }
}

// MARK: - Keymap

struct KeymapView: View {
    @Environment(AppStore.self) private var store
    /// Waits for the keys of the line clicked (#74).
    private var recorder: ShortcutRecorder { store.shortcutRecorder }

    var body: some View {
        let commands = store.commands
        let changed = store.settings.shortcuts.count
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Keymap", "快捷键")).font(.ui(size: 15, weight: .semibold)).foregroundStyle(Color.difText)
                Text(L("Click a line to change its keys", "点一行修改它的快捷键"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                Spacer()
                EscButton { store.dismissPopup() }
            }
            .padding(.horizontal, 20)
            .frame(height: UI.s(48))
            Rectangle().fill(Color.difHairline).frame(height: 1)
            ScrollView {
                HStack(alignment: .top, spacing: 28) {
                    column(commands, groups: AppEnvironment.hasTerminal ? [.navigate, .terminal] : [.navigate])
                    VStack(alignment: .leading, spacing: 18) {
                        column(commands, groups: [.view])
                        column(commands, groups: [.git, .file])
                        extras
                    }
                }
                .padding(20)
            }
            .frame(maxHeight: 560)
            Rectangle().fill(Color.difHairline).frame(height: 1)
            // Import, export and every default back; while keys are awaited, what they do.
            HStack(spacing: 8) {
                Group {
                    if recorder.commandID != nil {
                        Text(L("Press the new keys · Esc keeps the old ones · ⌫ removes them", "按下新的快捷键 · Esc 取消 · ⌫ 移除"))
                            .foregroundStyle(Color.difAccent)
                    } else if changed > 0 {
                        Text(L("\(changed) changed · the rest follow the IDE's macOS keymap", "已改 \(changed) 个 · 其余与 IDE 的 macOS 键位一致"))
                            .foregroundStyle(Color.difText3)
                    } else {
                        Text(L("Aligned with the IDE's macOS keymap", "与 IDE 的 macOS 键位保持一致")).foregroundStyle(Color.difText3)
                    }
                }
                .font(.ui(size: 11.5))
                .lineLimit(1)
                Spacer()
                BannerButton(title: L("Import…", "导入…"), prominent: false) { store.presentImportShortcuts() }
                BannerButton(title: L("Export…", "导出…"), prominent: false) { store.presentExportShortcuts() }
                    .disabled(changed == 0)
                    .opacity(changed == 0 ? 0.5 : 1)
                BannerButton(title: L("Reset All", "全部恢复默认"), prominent: false) { store.resetAllShortcuts() }
                    .disabled(changed == 0)
                    .opacity(changed == 0 ? 0.5 : 1)
            }
            .padding(.horizontal, 20)
            .frame(height: UI.s(44))
        }
        .onDisappear { recorder.stop() }
    }

    private func column(_ commands: [AppCommand], groups: [AppCommand.Group]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(groups, id: \.self) { group in
                VStack(alignment: .leading, spacing: 1) {
                    SectionLabel(text: group.title).padding(.bottom, 6)
                    ForEach(commands.filter { $0.group == group }) { command in
                        KeymapRow(title: command.title.replacingOccurrences(of: "…", with: ""), keys: command.shortcut,
                                  editable: !command.isFixed, changed: store.shortcutChanged(command.id),
                                  recording: recorder.commandID == command.id,
                                  onTap: {
                                      if recorder.commandID == command.id { recorder.stop() } else { recorder.start(command.id, in: store) }
                                  },
                                  onReset: { store.resetShortcut(command.id) })
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var extras: some View {
        VStack(alignment: .leading, spacing: 1) {
            SectionLabel(text: L("In the viewer", "查看器内")).padding(.bottom, 6)
            fixed(L("Next / Previous Change", "下一处 / 上一处变更"), "⌃⌥⇧↓ / ⌃⌥⇧↑")
            fixed(L("Find in File", "在文件中查找"), "⌘F")
            fixed(L("Next / Previous Occurrence", "下一个 / 上一个匹配"), "⌘G / ⇧⌘G")
            fixed(L("Top / Bottom of File", "文件开头 / 末尾"), "⌘↑ / ⌘↓")
            fixed(L("Back to the File List", "回到文件列表"), "Esc")
            fixed(L("Zoom Text", "缩放文字"), L("Pinch", "双指捏合"))
            if AppEnvironment.hasTerminal {
                fixed(L("Close Terminal (when focused)", "关闭终端（聚焦时）"), "⌘W")
                fixed(L("Next / Previous Terminal (when focused)", "下一个 / 上一个终端（聚焦时）"), "⇧⌘] / ⇧⌘[")
            }
        }
    }

    private func fixed(_ title: String, _ keys: String) -> some View {
        KeymapRow(title: title, keys: keys, editable: false, changed: false, recording: false, onTap: {}, onReset: {})
    }
}

/// A line of the keymap: a command and its keys, which a click lets the user change (#74) unless they are fixed.
private struct KeymapRow: View {
    var title: String
    var keys: String
    var editable: Bool
    var changed: Bool
    var recording: Bool
    var onTap: () -> Void
    var onReset: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.ui(size: 12.5, weight: changed ? .medium : .regular))
                .foregroundStyle(changed ? Color.difText : Color.difText2)
                .lineLimit(1)
            Spacer(minLength: 12)
            if changed && !recording {
                IconButton(symbol: "arrow.uturn.backward", help: L("Back to the default", "恢复默认"), size: 10.5, action: onReset)
            }
            if recording {
                Text(L("Press keys…", "按下快捷键…"))
                    .font(.ui(size: 11, weight: .medium))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(Color.difAccent, lineWidth: 1))
            } else if !keys.isEmpty {
                KeyCaps(shortcut: keys)
            } else if hovering && editable {
                Text(L("Click to set", "点击设置")).font(.ui(size: 11.5)).foregroundStyle(Color.difText3)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: UI.s(24))
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(recording ? Color.difSelection : (hovering && editable ? Color.difText.opacity(0.07) : .clear)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if editable { onTap() } }
        .padding(.horizontal, -6)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    /// Installed monospace families for the font pickers, cached across Settings openings and refreshed off the main thread.
    @MainActor private static var cachedFamilies: [String] = []
    @MainActor private static var cachedEditors: [ExternalEditor] = []
    @MainActor private static var cachedAITools: [String] = []
    @State private var families: [String] = SettingsView.cachedFamilies
    /// Editors found on this Mac for the editor picker.
    @State private var editors: [ExternalEditor] = SettingsView.cachedEditors
    /// AI tools found on the login shell's PATH, for the AI command picker (#35).
    @State private var aiTools: [String] = SettingsView.cachedAITools
    /// The `diffcode` command leads to this app (#27).
    @State private var commandInstalled = CommandLineTool.isInstalled

    /// The groups Settings is in, listed down its left side.
    enum Section: String, CaseIterable {
        case general, themes, fonts, viewer, git

        var title: String {
            switch self {
            case .general: L("General", "通用")
            case .themes: L("Themes", "主题")
            case .fonts: L("Fonts", "字体")
            case .viewer: L("Code View", "代码视图")
            case .git: L("Git & Tools", "Git 与工具")
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .themes: "paintpalette"
            case .fonts: "textformat.size"
            case .viewer: "doc.text.magnifyingglass"
            case .git: "arrow.triangle.branch"
            }
        }
    }

    /// The group looked at last, shown again the next time Settings opens.
    @MainActor static var lastSection = Section.general
    @State private var section = SettingsView.lastSection
    /// Pages created on first visit and kept alive afterwards so opening Settings only builds the active page,
    /// while switching between visited pages never tears down AppKit controls.
    @State private var visited: Set<Section> = [SettingsView.lastSection]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Settings", "设置")).font(.ui(size: 15, weight: .semibold)).foregroundStyle(Color.difText)
                Spacer()
                EscButton { store.dismissPopup() }
            }
            .padding(.horizontal, 20)
            .frame(height: UI.s(48))
            Rectangle().fill(Color.difHairline).frame(height: 1)
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Section.allCases, id: \.self) { item in
                        SettingsSectionRow(section: item, isSelected: item == section) {
                            visited.insert(item)
                            section = item
                            Self.lastSection = item
                        }
                    }
                }
                .padding(10)
                .frame(width: UI.s(Self.sidebarWidth), alignment: .topLeading)
                ScrollView {
                    pages
                }
                .scrollBounceBehavior(.basedOnSize)
                // No least height: in a short window the panel gets shorter and the rows scroll, rather than run off
                // the bottom.
                .frame(idealHeight: UI.s(496), maxHeight: UI.s(496))
                .overlay(alignment: .leading) { Rectangle().fill(Color.difHairline).frame(width: 1) }
            }
            .background(alignment: .leading) { Color.difSidebar.opacity(0.6).frame(width: UI.s(Self.sidebarWidth)) }
        }
        .onAppear { store.settings.reloadLanguage() }
        .task {
            let canRunAI = AppEnvironment.canRunAI
            async let loadedFamilies = Task.detached(priority: .userInitiated) { MonospaceFonts.installed() }.value
            async let loadedEditors = Task.detached(priority: .userInitiated) { EditorDetection.installed() }.value
            async let loadedAITools = Task.detached(priority: .userInitiated) {
                canRunAI ? AICommand.installed(searching: AppEnvironment.toolEnvironment(waitingUpTo: 5)["PATH"] ?? "") : []
            }.value
            let (newFamilies, newEditors, newAITools) = await (loadedFamilies, loadedEditors, loadedAITools)
            if newFamilies != families {
                Self.cachedFamilies = newFamilies
                families = newFamilies
            }
            if newEditors != editors {
                Self.cachedEditors = newEditors
                editors = newEditors
            }
            if newAITools != aiTools {
                Self.cachedAITools = newAITools
                aiTools = newAITools
            }
        }
        .onChange(of: store.settings.appearance) { _, _ in
            store.settings.save()
            store.settings.applyAppearance()
        }
        .onChange(of: store.settings.unified) { _, _ in
            store.settings.save()
            store.viewer.container?.setMode(store.viewer.canvasMode)
        }
    }

    private static let sidebarWidth: CGFloat = 150

    /// The group picked, over the others laid out unseen: the panel keeps the height of the tallest, whichever shows.
    /// Keep each page's identity stable across section switches so AppKit pickers are not torn down and rebuilt.
    private var pages: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Section.allCases, id: \.self) { item in
                if visited.contains(item) {
                    let selected = item == section
                    page(item)
                        .opacity(selected ? 1 : 0)
                        .allowsHitTesting(selected)
                        .disabled(!selected)
                        .accessibilityHidden(!selected)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func page(_ section: Section) -> some View {
        switch section {
        case .general: generalPage
        case .themes: ThemesPage(store: store)
        case .fonts: fontsPage
        case .viewer: viewerPage
        case .git: gitPage
        }
    }

    private var generalPage: some View {
        @Bindable var settings = store.settings
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .trailing, spacing: 8) {
                row(L("Language", "语言")) {
                    Picker("", selection: Binding(get: { settings.language }, set: { settings.chooseLanguage($0) })) {
                        ForEach(Settings.Language.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
                if settings.languageNeedsRestart {
                    HStack(spacing: 8) {
                        Text(L("Shows after \(appName) restarts", "重启 \(appName) 后生效"))
                            .font(.ui(size: 11.5))
                            .foregroundStyle(Color.difText3)
                        BannerButton(title: L("Restart Now", "立即重启"), prominent: true) { store.restart() }
                    }
                }
            }
            row(L("Layout", "布局")) {
                LayoutChoices()
            }
            row(L("Show the file tree in", "文件树显示在")) { FileTreePlacePicker() }
            // A list in the sidebar, tabs along the top of the window (#64), or pictures at its left edge (#148).
            row(L("Show projects as", "项目显示在")) {
                Picker("", selection: Binding(get: { settings.projectPlace }, set: { store.setProjectPlace($0) })) {
                    Text(L("List", "左侧列表")).tag(ProjectPlace.list)
                    Text(L("Top Tabs", "顶部标签")).tag(ProjectPlace.tabs)
                    Text(L("Icons", "左侧图标栏")).tag(ProjectPlace.rail)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: UI.s(240), alignment: .trailing)
            }
            // As dragged, or the one changed last first, which is read again on coming back to DiffCode (#142).
            VStack(alignment: .trailing, spacing: 6) {
                row(L("Order projects by", "项目排序")) {
                    Picker("", selection: Binding(get: { settings.projectOrder }, set: { store.setProjectOrder($0) })) {
                        Text(L("My Order", "手动")).tag(ProjectOrder.manual)
                        Text(L("Last Change", "最近修改")).tag(ProjectOrder.recent)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
                if settings.projectOrder == .recent {
                    Text(L("Counts edits not committed yet · sorted again when you come back to DiffCode",
                           "包括还没提交的修改 · 切回 DiffCode 时重新排序"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                }
            }
            // How far down an added folder that is not a repository is searched for repositories (D#101).
            VStack(alignment: .trailing, spacing: 6) {
                row(L("Search added folders", "添加文件夹时往下找")) {
                    Picker("", selection: Binding(get: { settings.scanDepth }, set: { settings.scanDepth = $0; settings.save() })) {
                        ForEach(Array(Settings.scanDepths), id: \.self) { levels in
                            Text(levels == 1 ? L("1 level", "1 级") : L("\(levels) levels", "\(levels) 级")).tag(levels)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
                Text(L("How deep a folder that is not a repository is searched for repositories",
                       "添加的文件夹本身不是 Git 仓库时，往里面找几级文件夹里的仓库"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Any command's keys, changed in the keymap (#74).
            row(L("Keymap", "快捷键")) {
                HStack(spacing: 10) {
                    if !settings.shortcuts.isEmpty {
                        Text(L("\(settings.shortcuts.count) changed", "已改 \(settings.shortcuts.count) 个"))
                            .font(.ui(size: 11.5))
                            .foregroundStyle(Color.difText3)
                    }
                    BannerButton(title: L("Customize…", "自定义…"), prominent: false) { store.present(.keymap) }
                }
            }
        }
        .padding(20)
    }

    private var fontsPage: some View {
        @Bindable var settings = store.settings
        return VStack(alignment: .leading, spacing: 16) {
            row(L("Code font", "代码字体")) {
                fontPicker(settings.codeFontFamily) { store.chooseCodeFont($0) }
            }
            row(L("Code font size", "代码字号")) {
                stepper(settings.fontSize, down: "⌃⇧,", up: "⌃⇧.") { store.viewer.changeFontSize(by: $0) }
            }
            row(L("Interface font size", "界面字号")) {
                stepper(settings.uiFontSize, down: L("Smaller", "减小"), up: L("Larger", "增大")) { store.changeInterfaceFontSize(by: $0) }
            }
            if AppEnvironment.hasTerminal {
                row(L("Terminal font", "终端字体")) {
                    fontPicker(settings.terminalFontFamily) { store.chooseTerminalFont($0) }
                }
                row(L("Terminal font size", "终端字号")) {
                    stepper(settings.terminalFontSize, down: L("Smaller", "减小"), up: L("Larger", "增大")) { store.changeTerminalFontSize(by: $0) }
                }
                row(L("Terminal cursor", "终端光标")) {
                    Picker("", selection: Binding(get: { settings.terminalCursor }, set: { store.setTerminalCursor($0) })) {
                        ForEach(TerminalCursor.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
            }
            // Right under the terminal's, so the two line up (#128).
            row(L("Code cursor", "代码光标")) {
                Picker("", selection: Binding(get: { settings.codeCursor }, set: { store.viewer.setCodeCursor($0) })) {
                    ForEach(CodeCursor.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: UI.s(240), alignment: .trailing)
            }
        }
        .padding(20)
    }

    private var viewerPage: some View {
        @Bindable var settings = store.settings
        return VStack(alignment: .leading, spacing: 16) {
            row(L("Default view", "默认视图")) {
                Picker("", selection: $settings.unified) {
                    Text(L("Side-by-side", "并排")).tag(false)
                    Text(L("Unified", "合并")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: UI.s(240), alignment: .trailing)
            }
            row(L("Lines kept around changes when collapsed", "折叠时变更前后保留的行数")) {
                HStack(spacing: 8) {
                    IconButton(symbol: "minus", help: L("Fewer", "减少")) { store.viewer.changeFoldContext(by: -1) }
                    Text("\(settings.foldContext)").font(.ui(size: 12.5, design: .rounded)).frame(width: UI.s(44))
                    IconButton(symbol: "plus", help: L("More", "增加")) { store.viewer.changeFoldContext(by: 1) }
                }
            }
            row(L("Scroll bars", "滚动条")) {
                Picker("", selection: Binding(get: { settings.prominentScrollbars }, set: { store.viewer.setProminentScrollbars($0) })) {
                    Text(L("Standard", "标准")).tag(false)
                    Text(L("Prominent", "醒目")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: UI.s(240), alignment: .trailing)
            }
            row(L("Minimap", "代码缩略图")) {
                Picker("", selection: Binding(get: { settings.showMinimap }, set: { if $0 != settings.showMinimap { store.viewer.toggleMinimap() } })) {
                    Text(L("Off", "关")).tag(false)
                    Text(L("On", "开")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: UI.s(240), alignment: .trailing)
            }
            row(L("Scroll into the next file", "滚到底时打开下一个文件")) {
                Picker("", selection: Binding(get: { settings.scrollIntoNextFile }, set: { store.viewer.setScrollIntoNextFile($0) })) {
                    Text(L("Off", "关")).tag(false)
                    Text(L("On", "开")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: UI.s(240), alignment: .trailing)
            }
            VStack(alignment: .trailing, spacing: 6) {
                row(L("Web pictures in Markdown", "Markdown 里的网络图片")) {
                    Picker("", selection: Binding(get: { settings.markdownWebPictures }, set: { store.viewer.setWebPictures($0) })) {
                        Text(L("Names only", "只显示名称")).tag(false)
                        Text(L("Load", "加载")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
                Text(L("Loading a picture tells the server it is on that the file was opened",
                       "加载图片时，图片所在的服务器会知道这个文件被打开了"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
    }

    /// Under the author pictures' choice (#82): what each does, and what leaves the computer.
    static func authorAvatarsNote(_ choice: Settings.AuthorAvatars) -> String {
        switch choice {
        case .off: return L("The Log and the Git graph show authors by name alone", "「历史」和 Git 树里只显示作者的名字")
        case .letters: return L("A letter in a circle before each author's name", "作者名字前显示首字母圆形头像")
        case .github: return L("For repositories on github.com, GitHub's picture of the commit email, no sign-in needed; others get initials",
                               "托管在 github.com 的仓库按提交邮箱向 GitHub 取头像，不需要登录；其他仓库显示首字母")
        }
    }

    /// Under the branch double-click's choice (#131).
    static func branchDoubleClickNote(_ choice: Settings.BranchDoubleClick) -> String {
        switch choice {
        case .checkout: return L("Checks it out; one checked out in another work tree opens that one",
                                 "在 Git 树里双击检出分支；已在别的 worktree 里检出的，切换到那个 worktree")
        case .compare: return L("Lists what the current branch changed since it forked from that one",
                                "在 Git 树里双击列出当前分支自与它分叉以来的变更，检出在右键菜单里")
        }
    }

    private var gitPage: some View {
        @Bindable var settings = store.settings
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .trailing, spacing: 6) {
                row(L("Commit takes", "提交的内容")) {
                    Picker("", selection: Binding(get: { settings.useStagingArea }, set: { store.setStagingArea($0) })) {
                        Text(L("Ticked files", "勾选的文件")).tag(false)
                        Text(L("Staging area", "暂存区")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
                Text(settings.useStagingArea
                     ? L("Staged and unstaged changes are listed apart; a tick stages, as git add does",
                         "已暂存和未暂存的改动分开列出；勾选即暂存，和 git add 一样")
                     : L("Ticks pick what to commit; git's staging area is left alone",
                         "勾选决定提交哪些内容，不动 git 的暂存区"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .trailing, spacing: 6) {
                row(L("Commit and Push", "提交并推送")) {
                    Picker("", selection: Binding(get: { settings.confirmCommitPush }, set: { settings.confirmCommitPush = $0; settings.save() })) {
                        Text(L("Confirm the push", "先确认推送")).tag(true)
                        Text(L("Push at once", "直接推送")).tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
                Text(settings.confirmCommitPush
                     ? L("The commits to push are listed first, also for the Push button above the changes",
                         "先列出要推送的提交，确认后再推送；变更列表上方的「推送」按钮也一样")
                     : L("Pushes at once, as does the Push button above the changes; a new branch still asks",
                         "直接推送到上游分支，变更列表上方的「推送」按钮也一样；新分支仍会先问你"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .trailing, spacing: 6) {
                row(L("Fetch automatically", "自动获取")) {
                    Picker("", selection: Binding(get: { settings.autoFetchMinutes }, set: { store.setAutoFetch($0) })) {
                        ForEach(Settings.autoFetchChoices, id: \.self) { minutes in
                            Text(Self.autoFetchTitle(minutes)).tag(minutes)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
                Text(L("Fetches all projects so ↓ shows what to pull; never asks for a password",
                       "定时获取各项目的远程分支，有待拉取的提交时显示 ↓，不会弹出密码框"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .trailing, spacing: 6) {
                row(L("Author pictures", "作者头像")) {
                    Picker("", selection: Binding(get: { settings.authorAvatars }, set: { settings.authorAvatars = $0; settings.save() })) {
                        ForEach(Settings.AuthorAvatars.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
                Text(Self.authorAvatarsNote(settings.authorAvatars))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .trailing, spacing: 6) {
                row(L("Double-click a branch", "双击分支")) {
                    Picker("", selection: Binding(get: { settings.branchDoubleClick }, set: { settings.branchDoubleClick = $0; settings.save() })) {
                        ForEach(Settings.BranchDoubleClick.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: UI.s(240), alignment: .trailing)
                }
                Text(Self.branchDoubleClickNote(settings.branchDoubleClick))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .trailing, spacing: 6) {
                row(L("Network proxy", "网络代理")) { proxyPicker(settings.networkProxy) }
                Text(L("Fetch, pull and push of HTTPS and SSH remotes go through it",
                       "HTTPS 和 SSH 远程的获取、拉取、推送都走这个代理"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if AppEnvironment.canOpenEditors {
                row({ let keys = store.shortcutLabel("file.openInEditor"); return keys.isEmpty ? L("External editor", "外部编辑器") : L("External editor (\(keys))", "外部编辑器（\(keys)）") }()) { editorPicker(settings.editor) }
                // What a double-click on a file of the file tree does (#104): shown here unless an app is chosen.
                row(L("Double-click in file tree", "双击文件树里的文件")) { treeOpenPicker(settings.treeOpenApp) }
            }
            if AppEnvironment.canRunAI {
                VStack(alignment: .trailing, spacing: 6) {
                    row("AI") { aiPicker }
                    Text(Self.aiNote(settings.aiTool, hasKey: settings.aiHasKey))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .trailing, spacing: 6) {
                    row(L("Commit message format", "提交信息格式")) { messageStylePicker }
                    Text(Self.messageStyleNote(settings.messageStyle, requirements: settings.messageRequirements))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
            }
            if AppEnvironment.hasTerminal {
                VStack(alignment: .trailing, spacing: 6) {
                    row(L("Terminal shell", "终端 shell")) { shellPicker(settings.terminalShell) }
                    Text(L("New terminals run it; repositories on another computer use the shell there",
                           "新开的终端用它；其他电脑上的仓库用那边的 shell"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .trailing, spacing: 6) {
                    row(L("Terminal notifications", "终端通知")) {
                        Picker("", selection: Binding(get: { settings.notifyCommandEnd }, set: { store.terminals.setNotifyCommandEnd($0) })) {
                            Text(L("Off", "关")).tag(false)
                            Text(L("On", "开")).tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: UI.s(240), alignment: .trailing)
                    }
                    if settings.notifyCommandEnd, CommandNotifier.shared.isRefused {
                        HStack(spacing: 8) {
                            Text(L("macOS does not let DiffCode send notifications", "macOS 没有允许 DiffCode 发通知"))
                                .font(.ui(size: 11.5))
                                .foregroundStyle(Color.difWarning)
                            BannerButton(title: L("Open System Settings…", "打开系统设置…"), prominent: false) { CommandNotifier.openSystemSettings() }
                        }
                    } else {
                        Text(L("When out of sight: a command over 10 s ends, a bell rings, an agent waits for you",
                               "终端不在眼前时：10 秒以上的命令结束、程序响铃、agent 停下来等你"))
                            .font(.ui(size: 11.5))
                            .foregroundStyle(Color.difText3)
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if CommandLineTool.script != nil {
                VStack(alignment: .trailing, spacing: 6) {
                    row(L("Command line", "命令行")) { commandLineControl }
                    Text(L("diffcode [folder] in a terminal opens the folder's repositories in a window of their own",
                           "在终端中输入 diffcode [文件夹]，在单独的窗口中打开其中的仓库"))
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText3)
                }
            }
        }
        .padding(20)
    }

    /// Installs the `diffcode` command, with an administrator's password; says so once it is there.
    @ViewBuilder private var commandLineControl: some View {
        if commandInstalled {
            Text(L("diffcode is installed", "已安装 diffcode 命令"))
                .font(.ui(size: 13))
                .foregroundStyle(Color.difText2)
        } else {
            BannerButton(title: L("Install diffcode Command…", "安装 diffcode 命令…"), prominent: false) {
                CommandLineTool.install { installed in
                    commandInstalled = installed
                    if installed { store.showToast(L("Installed: type diffcode in a terminal", "已安装：在终端中输入 diffcode")) }
                }
            }
        }
    }

    /// A title and its control. Pickers get 240 points, right-aligned: in the Liquid Glass design (macOS 26 and later)
    /// a picker is only as wide as its choices, and its right edge then lines up with the steppers'.
    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title).font(.ui(size: 13)).foregroundStyle(Color.difText2)
            Spacer()
            content()
        }
    }

    /// "Default" and the installed monospace families. A picked family that has since been uninstalled stays in the
    /// list, marked, so the picker never shows a blank; the code falls back to the default face meanwhile.
    private func fontPicker(_ selection: String?, choose: @escaping (String?) -> Void) -> some View {
        let missing = selection.flatMap { families.isEmpty || families.contains($0) ? nil : $0 }
        let choices = families.isEmpty ? selection.map { [$0] } ?? [] : families + (missing.map { [$0] } ?? [])
        return Picker("", selection: Binding(get: { selection }, set: { choose($0) })) {
            Text(L("Default (\(MonospaceFonts.defaultName))", "默认（\(MonospaceFonts.defaultName)）")).tag(String?.none)
            Divider()
            ForEach(choices, id: \.self) { family in
                Text(family == missing ? family + L(" (not installed)", "（未安装）") : family).tag(String?.some(family))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: UI.s(240), alignment: .trailing)
    }

    /// Shown here, or opened in the app chosen, with a way to choose another.
    private func treeOpenPicker(_ current: String?) -> some View {
        let choose = "\u{0}choose"
        return Picker("", selection: Binding(get: { current }, set: { value in
            if value == choose {
                store.chooseTreeOpenApp()
            } else {
                store.settings.treeOpenApp = value
                store.settings.save()
            }
        })) {
            Text(L("Show in DiffCode", "在 DiffCode 里查看")).tag(String?.none)
            if let current {
                Divider()
                Text(L("Open in \(AppStore.openAppName(current))", "用 \(AppStore.openAppName(current)) 打开")).tag(String?.some(current))
            }
            Divider()
            Text(L("Choose App…", "选择应用…")).tag(String?.some(choose))
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: UI.s(240), alignment: .trailing)
    }

    /// The editors found here, the command in use when it is none of them, and a way to type a command.
    private func editorPicker(_ current: ExternalEditor?) -> some View {
        let custom = "\u{0}custom"
        let typed = current.flatMap { editor in editors.contains { $0.command == editor.command } ? nil : editor }
        return Picker("", selection: Binding(get: { current?.command }, set: { command in
            if command == custom {
                store.editEditorCommand()
            } else {
                store.setEditor(command.flatMap { c in editors.first { $0.command == c } ?? typed })
            }
        })) {
            Text(L("Not set", "未设置")).tag(String?.none)
            if !editors.isEmpty || typed != nil { Divider() }
            ForEach(editors, id: \.command) { Text($0.name).tag(String?.some($0.command)) }
            if let typed { Text(typed.name).tag(String?.some(typed.command)) }
            Divider()
            Text(L("Custom Command…", "自定义命令…")).tag(String?.some(custom))
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: UI.s(240), alignment: .trailing)
    }

    /// The AI tools found here, the command in use when it is none of them, and a way to type a command.
    static func autoFetchTitle(_ minutes: Int) -> String {
        switch minutes {
        case 0: L("Off", "关闭")
        case 60: L("Every hour", "每小时")
        default: L("Every \(minutes) minutes", "每 \(minutes) 分钟")
        }
    }

    /// What the AI picker offers: nothing, a command, the service set up, and the dialogs for either.
    private enum AIChoice: Hashable {
        case none, command(String), customCommand, endpoint, editEndpoint
    }

    private var aiPicker: some View {
        let settings = store.settings
        let typed = settings.aiCommand.flatMap { aiTools.contains($0) ? nil : $0 }
        let current: AIChoice = switch settings.aiTool {
        case .command(let command)?: .command(command)
        case .endpoint?: .endpoint
        case nil: .none
        }
        return Picker("", selection: Binding(get: { current }, set: { choice in
            switch choice {
            case .none: store.setAICommand(nil)
            case .command(let command): store.setAICommand(command)
            case .customCommand: store.editAICommand()
            case .endpoint: store.useAIEndpoint()
            case .editEndpoint: store.editAIEndpoint()
            }
        })) {
            Text(L("Not set", "未设置")).tag(AIChoice.none)
            Divider()
            ForEach(aiTools, id: \.self) { Text($0).tag(AIChoice.command($0)) }
            if let typed { Text(typed).tag(AIChoice.command(typed)) }
            Text(L("Custom Command…", "自定义命令…")).tag(AIChoice.customCommand)
            Divider()
            if let endpoint = settings.aiEndpoint {
                Text(L("\(endpoint.model) (\(endpoint.host))", "\(endpoint.model)（\(endpoint.host)）")).tag(AIChoice.endpoint)
            }
            Text(L("OpenAI-Compatible API…", "OpenAI 兼容接口…")).tag(AIChoice.editEndpoint)
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: UI.s(240), alignment: .trailing)
    }

    /// What the AI does, under the choice: for a service, what is sent where and when, and where the key is.
    static func aiNote(_ tool: AITool?, hasKey: Bool) -> String {
        guard case .endpoint(let endpoint)? = tool else {
            return L("Writes commit messages (✨ by Commit) and reviews commits (a commit's menu), with a command on this Mac or an API",
                     "生成提交说明（提交按钮旁的 ✨）、审查提交（提交的右键菜单），用本机的命令或 API")
        }
        let host = endpoint.host
        return hasKey ? L("Changes go to \(host) only when you click ✨; the key is in your Keychain", "只在点 ✨ 时把改动发给 \(host)；密钥存在钥匙串里")
                      : L("Changes go to \(host) only when you click ✨; no key is set", "只在点 ✨ 时把改动发给 \(host)；没有设置密钥")
    }

    /// How generated commit messages are written, and a way to write requirements of one's own (#123).
    private var messageStylePicker: some View {
        let edit = "edit"
        let own = store.settings.messageRequirements
        return Picker("", selection: Binding(get: { store.settings.messageStyle.rawValue }, set: { choice in
            if choice == edit {
                store.editMessageRequirements()
            } else {
                store.setMessageStyle(Settings.MessageStyle(rawValue: choice) ?? .recent)
            }
        })) {
            Text(Self.messageStyleTitle(.recent)).tag(Settings.MessageStyle.recent.rawValue)
            Text(Self.messageStyleTitle(.conventional)).tag(Settings.MessageStyle.conventional.rawValue)
            if !own.isEmpty { Text(Self.messageStyleTitle(.custom)).tag(Settings.MessageStyle.custom.rawValue) }
            Divider()
            Text(own.isEmpty ? L("Custom…", "自定义…") : L("Edit Requirements…", "修改要求…")).tag(edit)
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: UI.s(240), alignment: .trailing)
    }

    static func messageStyleTitle(_ style: Settings.MessageStyle) -> String {
        switch style {
        case .recent: L("Like recent commits", "跟随仓库最近的提交")
        case .conventional: "Conventional Commits"
        case .custom: L("Custom", "自定义")
        }
    }

    /// What generated messages look like, under the choice: for requirements of one's own, those.
    static func messageStyleNote(_ style: Settings.MessageStyle, requirements: String) -> String {
        switch style {
        case .recent: L("AI writes in the language and style of the repository's recent commits", "AI 照仓库最近几条提交的语言和写法来写")
        case .conventional: L("Such as feat(login): remember the last account", "例如 feat(login): 记住上次登录的账号")
        case .custom: requirements
        }
    }

    /// The shells `/etc/shells` lists, read once.
    private static let installedShells = Shell.installed

    /// The login shell, the shells installed and the command in use, and a way to type one (#92).
    private func shellPicker(_ current: String?) -> some View {
        let custom = "\u{0}custom"
        let shells = Self.installedShells
        let typed = current.flatMap { shells.contains($0) ? nil : $0 }
        return Picker("", selection: Binding(get: { current }, set: { choice in
            if choice == custom {
                store.editTerminalShell()
            } else {
                store.setTerminalShell(choice)
            }
        })) {
            Text(L("Automatic (\(Shell.name))", "自动（\(Shell.name)）")).tag(String?.none)
            if !shells.isEmpty || typed != nil { Divider() }
            ForEach(shells, id: \.self) { Text($0).tag(String?.some($0)) }
            if let typed { Text(typed).tag(String?.some(typed)) }
            Divider()
            Text(L("Custom Command…", "自定义命令…")).tag(String?.some(custom))
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: UI.s(240), alignment: .trailing)
    }

    /// The proxy set (or none), and a way to type one (#66).
    private func proxyPicker(_ current: String?) -> some View {
        let edit = "\u{0}edit"
        return Picker("", selection: Binding(get: { current }, set: { choice in
            if choice == edit {
                store.editNetworkProxy()
            } else {
                store.setNetworkProxy(choice)
            }
        })) {
            Text(L("Not set", "未设置")).tag(String?.none)
            if let current { Text(current).tag(String?.some(current)) }
            Divider()
            Text(current == nil ? L("Set Proxy…", "设置代理…") : L("Change Proxy…", "修改代理…")).tag(String?.some(edit))
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: UI.s(240), alignment: .trailing)
    }

    private func stepper(_ value: Double, down: String, up: String, change: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 8) {
            IconButton(symbol: "minus", help: down) { change(-1) }
            Text("\(Int(value)) pt").font(.ui(size: 12.5, design: .rounded)).frame(width: UI.s(44))
            IconButton(symbol: "plus", help: up) { change(1) }
        }
    }
}

/// One group in Settings' list: its symbol and name, filled while it is the one shown.
private struct SettingsSectionRow: View {
    let section: SettingsView.Section
    var isSelected: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: section.symbol)
                    .font(.system(size: UI.s(13), weight: .medium))
                    .foregroundStyle(isSelected ? Color.difAccent : Color.difText2)
                    .frame(width: UI.s(18))
                Text(section.title)
                    .font(.ui(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.difText : Color.difText2)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: UI.s(30))
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Color.difSelection : (hovering ? Color.difHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
