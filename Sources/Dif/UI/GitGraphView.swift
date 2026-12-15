import SwiftUI

/// Places the dropdown under the branch that opened it, inside the window, over everything else. A click outside closes it.
struct GitGraphLayer: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        GeometryReader { proxy in
            let anchor = store.gitGraphAnchor ?? CGPoint(x: store.sidebarVisible ? 12 : 78, y: store.tabsHeight + store.titlebarHeight + 4)
            let frame = Self.frame(in: proxy.size, anchor: anchor, maximized: store.settings.gitGraphMaximized,
                                   titlebar: store.tabsHeight + store.titlebarHeight, details: store.settings.gitGraphDetails)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.06)
                    .contentShape(Rectangle())
                    .onTapGesture { store.dismissPopup() }
                GitGraphDropdown(width: frame.width)
                    .frame(width: frame.width, height: frame.height)
                    .popupPanel(cornerRadius: 12)
                    .offset(x: frame.minX, y: frame.minY)
            }
        }
    }

    /// Where the dropdown sits in a `window` this big: under the branch that opened it (`anchor`), at most 940 × 580,
    /// and wider by the commit details when they show (`details`, #77); maximized, over the whole window below the
    /// title bar (`titlebar` tall), with a margin.
    static func frame(in window: CGSize, anchor: CGPoint, maximized: Bool, titlebar: CGFloat, details: Bool = false) -> CGRect {
        if maximized {
            let top = titlebar + 4
            return CGRect(x: 8, y: top, width: max(0, window.width - 16), height: max(0, window.height - top - 8))
        }
        // The usual width of the details, whatever they are dragged to: a drag moves the line, not the dropdown's edge.
        let extra = details ? CGFloat(GitGraphDropdown.usualDetails) + 1 : 0
        let width = min(UI.s(940) + extra, window.width - 16)
        let top = min(anchor.y, window.height * 0.4)
        let height = min(UI.s(580), window.height - top - 12)
        let left = min(max(8, anchor.x), window.width - width - 8)
        return CGRect(x: left, y: top, width: width, height: height)
    }
}

struct GitGraphDropdown: View {
    @Environment(AppStore.self) private var store
    /// How wide the dropdown is, which bounds the branch list.
    var width: CGFloat

    var body: some View {
        let model = store.gitGraph
        let details = Self.detailsWidth(shown: store.settings.gitGraphDetails, chosen: store.settings.gitGraphDetailsWidth, panel: width)
        // What the branches and the commits share.
        let rest = width - (details.map { CGFloat($0) + 1 } ?? 0)
        let branches = Self.branchesWidth(chosen: store.settings.gitGraphBranchesWidth, panel: rest)
        VStack(spacing: 0) {
            toolbar(model)
            Rectangle().fill(Color.difHairline).frame(height: 1)
            HStack(spacing: 0) {
                BranchList(model: model, width: CGFloat(branches))
                    .frame(width: branches)
                // Dragged, the list shows more of long branch names. The width is kept; a double-click puts back the
                // usual one.
                ResizeHandle(width: Binding(get: { branches }, set: { store.settings.gitGraphBranchesWidth = $0 }),
                             range: Self.leastBranches...Self.mostBranches(panel: rest),
                             onEnd: { store.settings.save() }, color: .difHairline,
                             onDoubleClick: {
                                 store.settings.gitGraphBranchesWidth = nil
                                 store.settings.save()
                             })
                VStack(spacing: 0) {
                    GraphSearchRow(model: model)
                    CommitGraphList(model: model, width: max(0, rest - 1 - CGFloat(branches)))
                }
                if let details {
                    // The details are on the right, so a drag to the left widens them.
                    ResizeHandle(width: Binding(get: { -details }, set: { store.settings.gitGraphDetailsWidth = -$0 }),
                                 range: -Self.mostDetails(panel: width)...(-Self.leastDetails),
                                 onEnd: { store.settings.save() }, color: .difHairline,
                                 onDoubleClick: {
                                     store.settings.gitGraphDetailsWidth = nil
                                     store.settings.save()
                                 })
                    CommitDetailsPane(model: model)
                        .frame(width: details)
                }
            }
        }
    }

    /// Along the top (#84), as in other Git apps: Maximize, then Fetch, Pull and Push (or what is running), what the
    /// graph shows, and on the right, while there is room, the keys that work in it.
    private func toolbar(_ model: GitGraphModel) -> some View {
        HStack(spacing: 4) {
            let maximized = store.settings.gitGraphMaximized
            IconButton(symbol: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       help: maximized ? L("Restore", "还原") : L("Maximize", "最大化"), size: 11) {
                store.toggleGitGraphMaximized()
            }
            Rectangle().fill(Color.difHairline).frame(width: 1, height: UI.s(16)).padding(.horizontal, 4)
            if let project = store.currentProject, project.id == model.projectID {
                // The buttons first: otherwise the row shares its width out evenly and cuts their titles short.
                RemoteButtons(project: project, model: model)
                    .layoutPriority(2)
            }
            Text(summary(model))
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText3)
                .lineLimit(1)
                .layoutPriority(1)
            if model.isLoading { ProgressView().controlSize(.small).scaleEffect(0.6) }
            Spacer(minLength: 16)
            // The keys only while the summary still fits beside them.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    hint("↑↓", L("Select", "选择"))
                    hint("↩", L("Show in Log", "在历史中查看"))
                    hint("⇥", L("Branches ⇄ commits", "分支 ⇄ 提交"))
                    hint("Esc", L("Close", "关闭"))
                }
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .frame(height: UI.s(34))
    }

    /// The branch list's width: the least it is dragged to, and what it has until it is.
    static var leastBranches: Double { Double(UI.s(140)) }
    static var usualBranches: Double { Double(UI.s(270)) }

    /// The most the branch list may take of a dropdown `panel` wide: what leaves the commit graph its room.
    static func mostBranches(panel: CGFloat) -> Double {
        max(Double(panel) - 1 - Double(UI.s(520)), leastBranches)
    }

    /// How wide the branch list is in a dropdown `panel` wide: as dragged, or the usual width, within what the panel
    /// allows.
    static func branchesWidth(chosen: Double?, panel: CGFloat) -> Double {
        min(max(chosen ?? usualBranches, leastBranches), mostBranches(panel: panel))
    }

    /// The commit details' width (#77): the least they are dragged to, and what they have until they are.
    static var leastDetails: Double { Double(UI.s(220)) }
    static var usualDetails: Double { Double(UI.s(300)) }
    /// The least the commits keep beside the details.
    private static var leastCommits: Double { Double(UI.s(400)) }

    /// The most the details may take of a dropdown `panel` wide: what leaves the branches and the commits their least.
    static func mostDetails(panel: CGFloat) -> Double {
        max(Double(panel) - 2 - leastBranches - leastCommits, leastDetails)
    }

    /// How wide the details are in a dropdown `panel` wide: nil when they are hidden (`shown` off) or there is no room
    /// for them; otherwise as dragged (`chosen`), or the usual width, within what the panel allows.
    static func detailsWidth(shown: Bool, chosen: Double?, panel: CGFloat) -> Double? {
        guard shown, Double(panel) - 2 - leastBranches - leastCommits >= leastDetails else { return nil }
        return min(max(chosen ?? usualDetails, leastDetails), mostDetails(panel: panel))
    }

    private func hint(_ keys: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            KeyCaps(shortcut: keys, size: 10)
            Text(text).font(.ui(size: 11)).foregroundStyle(Color.difText3)
        }
    }

    private func summary(_ model: GitGraphModel) -> String {
        if model.isFiltering {
            // What the search found (#78): among how many, and whose.
            var parts = [model.scopeTitle]
            if let author = model.author { parts.append(author.label) }
            parts.append(model.isCapped ? L("first \(model.rows.count) matches", "前 \(model.rows.count) 个匹配")
                                        : L("\(model.rows.count) matches", "\(model.rows.count) 个匹配"))
            if model.searchedPart {
                parts.append(L("in the latest \(GitGraphModel.searchLimit) commits", "在最近 \(GitGraphModel.searchLimit) 个提交中"))
            }
            return parts.joined(separator: " · ")
        }
        if model.isCapped {
            return L("\(model.scopeTitle) · latest \(model.rows.count) commits · older ones in the Log",
                     "\(model.scopeTitle) · 最近 \(model.rows.count) 个提交 · 更早的在「历史」里")
        }
        let count = model.hasMore ? "\(model.rows.count)+" : "\(model.rows.count)"
        return L("\(model.scopeTitle) · \(count) commits", "\(model.scopeTitle) · \(count) 个提交")
    }
}

/// Fetch, Pull and Push for the project whose graph is open; while one runs, what it is and a way to stop it. A local
/// branch picked in the list is the one Pull brings up to date, without a checkout (#84).
private struct RemoteButtons: View {
    let project: Project
    let model: GitGraphModel
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 4) {
            if let activity = project.activity {
                ProgressView().controlSize(.small).scaleEffect(0.6)
                Text(activity).font(.ui(size: 11.5)).foregroundStyle(Color.difText2).lineLimit(1)
                if project.activityCancellable {
                    FooterButton(symbol: "xmark", title: L("Stop", "停止"), help: L("Stop it", "停止")) { store.cancelActivity(in: project) }
                }
            } else {
                FooterButton(symbol: "arrow.triangle.2.circlepath", title: L("Fetch", "获取"),
                             help: L("Fetch every remote’s branches", "获取所有远程的分支")) { store.fetch(in: project) }
                if let target = model.pullTarget {
                    let name = target.shortName, upstream = target.upstream ?? ""
                    FooterButton(symbol: "arrow.down",
                                 title: target.behind > 0 ? L("Pull \(name) \(target.behind)", "拉取 \(name) \(target.behind)") : L("Pull \(name)", "拉取 \(name)"),
                                 help: L("Bring \(name) up to \(upstream), without checking it out", "把 \(name) 更新到 \(upstream)，不用检出")) {
                        store.updateBranch(target, in: project)
                    }
                } else {
                    FooterButton(symbol: "arrow.down", title: project.status.behind > 0 ? L("Pull \(project.status.behind)", "拉取 \(project.status.behind)") : L("Pull", "拉取"),
                                 help: L("Update the branch from its upstream", "从上游更新当前分支")) { store.pull(in: project) }
                }
                FooterButton(symbol: "arrow.up", title: project.status.ahead > 0 ? L("Push \(project.status.ahead)", "推送 \(project.status.ahead)") : L("Push", "推送"),
                             help: store.tip(L("Push the branch", "推送当前分支"), "git.push")) {
                    // The push's list of commits comes up over the graph, which stays (#84).
                    store.push(in: project)
                }
            }
            Rectangle().fill(Color.difHairline).frame(width: 1, height: UI.s(16)).padding(.horizontal, 4)
        }
    }
}

private struct FooterButton: View {
    var symbol: String
    var title: String
    var help: String
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.ui(size: 10, weight: .semibold))
                Text(title).font(.ui(size: 11.5, weight: .medium))
            }
            .foregroundStyle(hovering ? Color.difText : Color.difText2)
            .padding(.horizontal, 7)
            .frame(height: UI.s(22))
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(hovering ? Color.difHover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

// MARK: - Branches

private struct BranchList: View {
    @Bindable var model: GitGraphModel
    var width: CGFloat

    var body: some View {
        let rows = model.branchRows
        let showDate = width >= UI.s(210)
        VStack(spacing: 0) {
            FilterField(text: $model.branchFilter, placeholder: L("Filter branches", "筛选分支"))
            KeyboardList(rows: rows, selection: Binding(get: { model.selectedBranchID }, set: { id in
                             if let row = rows.first(where: { $0.id == id }) { model.pick(row) }
                         }),
                         // ⌘-click picks several branches, which the graph then shows together (#73).
                         multiSelection: Binding(get: { model.selectedBranchIDs }, set: { model.pick(rows: $0, in: rows) }),
                         focusToken: model.branchFocusToken, name: "branches", rowHeight: 26,
                         onKey: { event, _ in
                             switch event.keyCode {
                             case 49 where event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty: // Space toggles the favorite.
                                 if let row = rows.first(where: { $0.id == model.selectedBranchID }), case .ref(let ref) = row.kind {
                                     model.toggleFavorite(ref)
                                 }
                                 return true
                             case 48, 124: // ⇥ or →: over to the commits
                                 model.focusGraph()
                                 return true
                             default:
                                 return false
                             }
                         },
                         onClick: { row in if !row.isSelectable { model.pick(row) } },
                         onDoubleClick: { row in if case .ref(let ref) = row.kind { model.checkout(ref) } },
                         canSelect: { $0.isSelectable },
                         menu: { row in model.branchMenu(for: row) }) { row, _, _ in
                BranchRowView(row: row, neverPushed: model.isNeverPushed(row), favorite: model.isFavorite(row), showDate: showDate)
            }
        }
    }
}

private struct BranchRowView: View {
    var row: GitGraphModel.BranchRow
    /// A local branch with no upstream whose commits no remote has (#82).
    var neverPushed = false
    var favorite = false
    var showDate = true

    var body: some View {
        HStack(spacing: 6) {
            switch row.kind {
            case .section(_, let title, let count, let expanded):
                Image(systemName: "chevron.right")
                    .font(.ui(size: 8, weight: .bold))
                    .foregroundStyle(Color.difText3)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: UI.s(12))
                Text(title.uppercased())
                    .font(.ui(size: 10.5, weight: .semibold))
                    .kerning(0.5)
                    .foregroundStyle(Color.difText3)
                Text("\(count)").font(.ui(size: 10.5)).foregroundStyle(Color.difText3)
                Spacer(minLength: 0)
            case .group(_, let title, let count, let expanded):
                Image(systemName: "chevron.right")
                    .font(.ui(size: 8, weight: .bold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: UI.s(10))
                Image(systemName: expanded ? "folder.fill" : "folder")
                    .font(.ui(size: 10.5)).frame(width: UI.s(16))
                Text(title).font(.ui(size: 12.5)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(count)").font(.ui(size: 10.5))
            case .scope(_, let title, let symbol):
                Image(systemName: symbol)
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(16))
                Text(title).font(.ui(size: 12.5, weight: .medium)).foregroundStyle(Color.difText)
                Spacer(minLength: 0)
            case .ref(let ref):
                Spacer().frame(width: UI.s(10))
                Image(systemName: symbol(ref))
                    .font(.ui(size: 10.5, weight: ref.isHead ? .bold : .regular))
                    .foregroundStyle(ref.isHead ? Color.difAdded : Color.difText3)
                    .frame(width: UI.s(16))
                Text(displayName(ref))
                    .font(.ui(size: 12.5, weight: ref.isHead ? .semibold : .regular))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if favorite {
                    Image(systemName: "star.fill").font(.ui(size: 10.5)).foregroundStyle(Color.difText2)
                        .help(L("Favorite · Space or right-click to remove", "已收藏 · 按空格或右键取消"))
                }
                if ref.ahead > 0 { Text("↑\(ref.ahead)").font(.ui(size: 10.5, weight: .medium)).foregroundStyle(Color.difText2).fixedSize() }
                if ref.behind > 0 { Text("↓\(ref.behind)").font(.ui(size: 10.5, weight: .medium)).foregroundStyle(Color.difText2).fixedSize() }
                if ref.upstreamGone {
                    Image(systemName: "cloud.slash").font(.ui(size: 10)).foregroundStyle(Color.difText3)
                }
                if neverPushed { UnpushedMark() }
                if showDate {
                    let relative = BranchDateFormat.relative(ref.date)
                    if !relative.isEmpty {
                        Text(relative)
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difText3)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            }
        }
        .foregroundStyle(Color.difText3)
        .padding(.leading, UI.s(Double(row.depth) * 16))
        .padding(.horizontal, 12)
        .help(help)
    }

    private func displayName(_ ref: GitRef) -> String {
        if row.fullName {
            return ref.name.hasPrefix("refs/heads/") ? String(ref.name.dropFirst("refs/heads/".count)) : ref.shortName
        }
        return ref.shortName.split(separator: "/").last.map(String.init) ?? ref.shortName
    }

    private func symbol(_ ref: GitRef) -> String {
        if ref.isHead { return "checkmark" }
        switch ref.kind {
        case .local: return "arrow.triangle.branch"
        case .remote: return "cloud"
        case .tag: return "tag"
        }
    }

    private var help: String {
        guard case .ref(let ref) = row.kind else { return "" }
        var lines = [ref.shortName]
        let exact = BranchDateFormat.exact(ref.date)
        if !exact.isEmpty {
            let relative = BranchDateFormat.relative(ref.date)
            lines.append(relative.isEmpty ? L("Updated \(exact)", "更新于 \(exact)")
                                          : L("Updated \(exact) (\(relative))", "更新于 \(exact)（\(relative)）"))
        }
        lines.append(favorite ? L("Favorite · Space or right-click to remove", "已收藏 · 按空格或右键取消")
                              : L("Space or right-click to add to favorites", "按空格或右键添加到收藏"))
        if let upstream = ref.upstream {
            lines.append(ref.upstreamGone ? L("Upstream \(upstream) is gone", "上游 \(upstream) 已不存在") : L("Tracking \(upstream)", "跟踪 \(upstream)"))
        }
        if neverPushed { lines.append(L("Not pushed: no remote has it yet", "未推送：还没有推送到任何远程")) }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Search (#78)

/// Over the commits: the search box, the author menu, and the button that shows or hides the commit details (#77).
private struct GraphSearchRow: View {
    let model: GitGraphModel
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(spacing: 4) {
            FilterField(text: Binding(get: { model.query }, set: { model.search($0) }),
                        placeholder: L("Search message, author or hash", "搜索提交信息、作者或哈希"), trailingPadding: 0)
            IconButton(symbol: model.author == nil ? "person" : "person.fill", help: L("Filter by author", "按作者筛选"),
                       isActive: model.author != nil, size: 11.5) {
                Task { @MainActor in
                    await model.loadAuthors()
                    popUpAtPointer(LogAuthorMenu.menu(authors: model.authors, me: model.me, picked: model.author) { model.filter(by: $0) })
                }
            }
            .padding(.top, 6)
            let shown = store.settings.gitGraphDetails
            IconButton(symbol: "sidebar.right", help: shown ? L("Hide commit details", "隐藏提交详情") : L("Show commit details", "显示提交详情"),
                       isActive: shown, size: 11.5) {
                store.settings.gitGraphDetails.toggle()
                store.settings.save()
            }
            .padding(.top, 6)
            .padding(.trailing, 8)
        }
    }
}

// MARK: - Details (#77)

/// On the right of the commits: the selected commit's whole message, who wrote it and when, its hash, and the files
/// it changed. A click on a file shows its diff in the Log.
private struct CommitDetailsPane: View {
    let model: GitGraphModel
    @Environment(AppStore.self) private var store

    var body: some View {
        let commit = model.selectedCommitID.flatMap { id in model.rows.first { $0.id == id }?.commit }
        Group {
            if let commit {
                let details = model.details?.hash == commit.hash ? model.details : nil
                GeometryReader { proxy in
                    VStack(spacing: 0) {
                        let info = info(commit, message: details?.message ?? commit.subject)
                        ViewThatFits(in: .vertical) {
                            info
                            ScrollView { info }
                        }
                        // As tall as it needs, up to a little over half: the files have the rest.
                        .frame(maxHeight: proxy.size.height * 0.55)
                        .fixedSize(horizontal: false, vertical: true)
                        Rectangle().fill(Color.difHairline).frame(height: 1)
                        files(commit, details: details)
                    }
                }
            } else {
                EmptyListState(symbol: "text.alignleft", title: L("No commit selected", "未选中提交"), detail: "")
            }
        }
        .onAppear { model.loadDetails() }
        .onChange(of: model.selectedCommitID) { model.loadDetails() }
    }

    private func info(_ commit: Commit, message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(message)
                .font(.ui(size: 12.5))
                .foregroundStyle(Color.difText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if model.avatars != .off {
                        AuthorAvatar(name: commit.author, email: commit.email, github: model.avatars == .github && model.onGitHub, size: 16)
                    }
                    Text(commit.email.isEmpty ? commit.author : "\(commit.author) <\(commit.email)>")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Text(commit.date.formatted(date: .abbreviated, time: .shortened))
                HStack(spacing: 4) {
                    Text(String(commit.hash.prefix(12))).font(.code(11)).textSelection(.enabled)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(commit.hash, forType: .string)
                        store.showToast(L("Copied \(commit.shortHash)", "已复制 \(commit.shortHash)"))
                    } label: {
                        Image(systemName: "doc.on.doc").font(.ui(size: 9.5))
                    }
                    .buttonStyle(.plain)
                    .help(L("Copy full hash", "复制完整哈希"))
                }
                if commit.isMerge {
                    Text(L("Merge of \(commit.parents.map { String($0.prefix(7)) }.joined(separator: ", "))",
                           "合并自 \(commit.parents.map { String($0.prefix(7)) }.joined(separator: "、"))"))
                }
                CommitBranchesLine(branches: model.details?.hash == commit.hash ? model.details?.branches : nil,
                                   unpushed: model.unpushed.contains(commit.hash))
            }
            .font(.ui(size: 11))
            .foregroundStyle(Color.difText3)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func files(_ commit: Commit, details: GitGraphModel.Details?) -> some View {
        HStack(spacing: 6) {
            Text(L("Changed files", "改动的文件"))
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.difText3)
            if let details { Text("\(details.files.count)").font(.ui(size: 10.5)).foregroundStyle(Color.difText3) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: UI.s(26))
        if let details {
            let rows = ChangeTree.rows(changes: details.files, flat: true, collapsed: [], filter: "", splitUnversioned: false)
            KeyboardList(rows: rows,
                         selection: Binding(get: { nil }, set: { id in
                             guard let file = rows.first(where: { $0.id == id })?.file else { return }
                             store.showCommitInLog(commit.hash, file: file)
                         }),
                         focusToken: 4_000_000, name: "graphfiles") { row, _, _ in
                ChangeRowView(row: row, showDirectory: true) {}
                    .help(L("Show the diff in the Log", "在「历史」中查看差异"))
            }
        } else {
            ProgressView().controlSize(.small).scaleEffect(0.6).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Commit graph

private struct CommitGraphList: View {
    let model: GitGraphModel
    /// How wide the list is, which bounds the graph column.
    let width: CGFloat
    @Environment(AppStore.self) private var store

    var body: some View {
        if model.rows.isEmpty {
            if model.isLoading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.isFiltering, model.errorText == nil {
                EmptyListState(symbol: "magnifyingglass", title: L("No matching commits", "没有匹配的提交"),
                               detail: model.searchedPart
                                   ? L("Only the latest \(GitGraphModel.searchLimit) commits were searched; search older ones in the Log.",
                                       "只搜索了最近 \(GitGraphModel.searchLimit) 个提交，更早的请在「历史」里搜索。")
                                   : "")
            } else {
                EmptyListState(symbol: "point.3.connected.trianglepath.dotted",
                               title: model.errorText == nil ? L("No commits yet", "还没有提交") : L("Could not read the history", "无法读取提交历史"),
                               detail: model.errorText ?? "")
            }
        } else {
            let lanes = GraphLanes.shownLanes(needed: model.laneCount, width: width)
            @Bindable var model = model
            KeyboardList(rows: model.rows, selection: Binding(get: { model.selectedCommitID }, set: { model.selectedCommitID = $0 }),
                         multiSelection: $model.selectedCommitIDs,
                         focusToken: model.graphFocusToken, name: "graph", rowHeight: 26,
                         onKey: { event, row in
                             switch event.keyCode {
                             case 36, 76:
                                 if let row { store.showCommitInLog(row.id) }
                                 return true
                             case 48, 123: // ⇥ or ←: over to the branches
                                 model.focusBranches()
                                 return true
                             default:
                                 return false
                             }
                         },
                         // On a label, the branch is checked out (#36); elsewhere the commit shows in the Log.
                         onDoubleClick: { row in
                             if let label = GraphLanes.label(under: NSApp.currentEvent) {
                                 model.checkout(label)
                             } else {
                                 store.showCommitInLog(row.id)
                             }
                         },
                         onLastRowAppear: { if model.hasMore { model.load(reset: false) } }) { row, _, _ in
                GraphRowView(row: row, lanes: lanes, model: model)
            }
        }
    }
}

private struct GraphRowView: View {
    let row: GraphRow
    let lanes: Int
    let model: GitGraphModel

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var body: some View {
        let commit = row.commit
        HStack(spacing: 8) {
            Color.clear.frame(width: GraphLanes.width(lanes: lanes)) // the lanes are drawn by the overlay
            HStack(spacing: 6) {
                LabelsAndSubject(spacing: 8) {
                    if !commit.refs.isEmpty { RefLabels(refs: commit.refs, spacing: 8) }
                    Text(commit.subject)
                        .font(.ui(size: 12.5))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                }
                if model.unpushed.contains(commit.hash) { UnpushedMark() }
            }
            .padding(.trailing, 16) // with the spacing, 24 points to the author
            HStack(spacing: 5) {
                if model.avatars != .off {
                    AuthorAvatar(name: commit.author, email: commit.email, github: model.avatars == .github && model.onGitHub, size: 14)
                }
                Text(commit.author)
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)
            }
            .frame(width: UI.s(model.avatars == .off ? 104 : 120), alignment: .leading)
            Text(Self.relative.localizedString(for: commit.date, relativeTo: Date()))
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText3)
                .lineLimit(1)
                .frame(width: UI.s(70), alignment: .trailing)
            Text(commit.shortHash)
                .font(.code(11))
                .foregroundStyle(Color.difText3)
                .frame(width: UI.s(58), alignment: .trailing)
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .overlayPreferenceValue(RefChipFrames.self) { chips in
            // Only a row with labels measures where they are.
            if chips.isEmpty {
                GraphLanes(row: row, lanes: lanes, inset: 8, model: model)
            } else {
                GeometryReader { proxy in
                    GraphLanes(row: row, lanes: lanes, inset: 8, model: model,
                               chips: chips.map { .init(labels: $0.labels, frame: proxy[$0.bounds]) })
                }
            }
        }
        // The whole message, who and when, on a card (#55).
        .onHover { CommitHoverCard.shared.hover(commit, in: model.repositoryURL, inside: $0, avatars: model.avatars, onGitHub: model.onGitHub) }
    }
}

/// One row's slice of the graph. Rows are drawn independently; their lines meet at the row edges.
/// Lies over a whole row of the graph: draws the lanes at its leading edge, and gives the row its right-click menu.
///
/// Built to stay small, since every row that has been shown stays alive in the lazy list. The lanes are vector
/// layers, one per colour (a SwiftUI `Canvas` cost about 145 MB for a second or two each time the dropdown opened
/// or closed, as its first use starts up GPU rendering). The menu is an AppKit one built on the click: SwiftUI's
/// `.contextMenu` kept some 20 KB per row, most of the dropdown's memory once a few thousand rows had been seen.
struct GraphLanes: NSViewRepresentable {
    let row: GraphRow
    /// How many lanes the graph column shows; lines in the lanes beyond are cut off at its edge.
    let lanes: Int
    /// Where the first lane starts.
    var inset: CGFloat = 0
    weak var model: GitGraphModel?
    /// The row's labels and where they are in it.
    var chips: [Chip] = []

    struct Chip: Equatable {
        var labels: [RefLabel]
        var frame: CGRect
    }

    static var laneWidth: CGFloat { UI.s(14) }

    /// The label `event` happened on, if any. The rows take their clicks in SwiftUI, which a view lying over them cannot
    /// take from it, so a double-click on a label reaches the row's handler, which asks here (#36).
    @MainActor static func label(under event: NSEvent?) -> RefLabel? {
        guard let event, let content = event.window?.contentView else { return nil }
        LanesView.probing = true
        defer { LanesView.probing = false }
        // `hitTest` takes a point in the coordinates of the view's superview.
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        guard let lanes = content.hitTest(point) as? LanesView,
              let chip = lanes.chip(at: lanes.convert(event.locationInWindow, from: nil)), chip.labels.count == 1 else { return nil }
        return chip.labels.first
    }
    static func width(lanes: Int) -> CGFloat { CGFloat(lanes) * laneWidth + 6 }

    /// Of the `needed` lanes, how many the graph column shows beside commits `width` wide: all of them that fit
    /// in a third of the width, and never fewer than 12, so a wider (or maximized) graph shows more.
    static func shownLanes(needed: Int, width: CGFloat) -> Int {
        let fit = Int(((width / 3 - 6) / laneWidth).rounded(.down))
        return max(1, min(needed, max(12, fit)))
    }

    @MainActor static func color(_ index: Int) -> NSColor {
        let lanes = Palette.current.lanes
        return lanes[index % lanes.count]
    }

    final class LanesView: NSView {
        var row: GraphRow? {
            didSet { if row != oldValue { needsDisplay = true } }
        }
        var inset: CGFloat = 0 {
            didSet { if inset != oldValue { needsDisplay = true } }
        }
        var lanes = 1 {
            didSet { if lanes != oldValue { needsDisplay = true } }
        }
        weak var model: GitGraphModel?
        var chips: [Chip] = []
        private var drawnSize: CGSize = .zero

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override var isFlipped: Bool { true }
        override var wantsUpdateLayer: Bool { true }

        /// Only a right-click (or ⌃-click) stops here; every other click goes through to the row underneath. While
        /// `label(under:)` asks, a point on a label stops here too.
        override func hitTest(_ point: NSPoint) -> NSView? {
            if Self.probing { return chip(at: convert(point, from: superview)) != nil ? super.hitTest(point) : nil }
            guard let event = NSApp.currentEvent else { return nil }
            let wantsMenu = event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            return wantsMenu ? super.hitTest(point) : nil
        }

        /// A label's menu is the branch's or tag's own (#36); elsewhere the row's is the commit's.
        override func menu(for event: NSEvent) -> NSMenu? {
            guard let row, let model else { return nil }
            if let chip = chip(at: convert(event.locationInWindow, from: nil)), let menu = model.labelMenu(chip.labels) {
                return menu
            }
            return model.contextMenu(for: row)
        }

        fileprivate static var probing = false

        fileprivate func chip(at point: NSPoint) -> Chip? {
            chips.first { $0.frame.insetBy(dx: -2, dy: -3).contains(point) }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: .difSchemeChanged, object: nil)
            if window != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(schemeChanged), name: .difSchemeChanged, object: nil)
            }
        }

        @objc private func schemeChanged() { needsDisplay = true }

        override func layout() {
            super.layout()
            if bounds.size != drawnSize { needsDisplay = true }
        }

        override func updateLayer() {
            guard let layer else { return }
            drawnSize = bounds.size
            effectiveAppearance.performAsCurrentDrawingAppearance { self.rebuild(in: layer) }
        }

        private func rebuild(in layer: CALayer) {
            layer.sublayers = nil
            guard let row, bounds.height > 0 else { return }
            let lane = GraphLanes.laneWidth
            func x(_ index: Int) -> CGFloat { inset + 3 + lane * (CGFloat(index) + 0.5) }
            let height = bounds.height
            let mid = (height / 2).rounded()
            // The layer's own coordinates run bottom-up whatever the view's do; draw top-down and flip once.
            func y(_ value: CGFloat) -> CGFloat { layer.isGeometryFlipped ? value : height - value }
            // Everything goes in the graph column, which cuts off the lanes it has no room for: the view lies over
            // the whole row, and they would run over the labels and the subject.
            let column = CALayer()
            column.frame = CGRect(x: 0, y: 0, width: min(bounds.width, inset + GraphLanes.width(lanes: lanes)), height: height)
            column.masksToBounds = true
            layer.addSublayer(column)

            var lines: [Int: CGMutablePath] = [:]
            for segment in row.segments {
                let start: CGPoint, end: CGPoint
                switch segment.span {
                case .through:
                    start = CGPoint(x: x(segment.from), y: 0)
                    end = CGPoint(x: x(segment.from), y: height)
                case .intoNode:
                    start = CGPoint(x: x(segment.from), y: 0)
                    end = CGPoint(x: x(segment.to), y: mid)
                case .outOfNode:
                    start = CGPoint(x: x(segment.from), y: mid)
                    end = CGPoint(x: x(segment.to), y: height)
                }
                let path = lines[segment.color] ?? CGMutablePath()
                path.move(to: CGPoint(x: start.x, y: y(start.y)))
                if start.x == end.x {
                    path.addLine(to: CGPoint(x: end.x, y: y(end.y)))
                } else {
                    // An S-bend that leaves and arrives vertically, so lanes flow into each other.
                    let bend = (end.y - start.y) * 0.6
                    path.addCurve(to: CGPoint(x: end.x, y: y(end.y)),
                                  control1: CGPoint(x: start.x, y: y(start.y + bend)),
                                  control2: CGPoint(x: end.x, y: y(end.y - bend)))
                }
                lines[segment.color] = path
            }
            for (color, path) in lines.sorted(by: { $0.key < $1.key }) {
                let shape = CAShapeLayer()
                shape.path = path
                shape.fillColor = nil
                shape.strokeColor = GraphLanes.color(color).cgColor
                shape.lineWidth = 1.6
                shape.lineCap = .round
                column.addSublayer(shape)
            }

            let center = CGPoint(x: x(row.column), y: y(mid))
            let color = GraphLanes.color(row.color).cgColor
            func circle(_ radius: CGFloat) -> CGPath {
                CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2), transform: nil)
            }
            func dot(_ path: CGPath, fill: CGColor?, stroke: CGColor? = nil, width: CGFloat = 0) {
                let shape = CAShapeLayer()
                shape.path = path
                shape.fillColor = fill
                shape.strokeColor = stroke
                shape.lineWidth = width
                column.addSublayer(shape)
            }
            let background = Palette.window.cgColor
            if row.commit.refs.contains(where: { $0 == "HEAD" || $0.hasPrefix("HEAD -> ") }) {
                // The checked-out commit: a ring around the dot.
                dot(circle(5.5), fill: background, stroke: color, width: 2)
                dot(circle(2.5), fill: color)
            } else if row.commit.isMerge {
                dot(circle(3.5), fill: background, stroke: color, width: 1.6)
            } else {
                dot(circle(4), fill: color)
            }
        }
    }

    func makeNSView(context: Context) -> LanesView {
        let view = LanesView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: LanesView, context: Context) {
        view.row = row
        view.inset = inset
        view.lanes = lanes
        view.model = model
        view.chips = chips
    }
}
