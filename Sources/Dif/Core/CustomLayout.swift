import Foundation

extension WindowLayout {
    /// The modifier held to move a panel by its header in a custom layout, before the drag starts.
    enum QuickModifier: String, CaseIterable, Sendable, Codable {
        case option, shift

        /// What the card's dropdown shows.
        var title: String {
            switch self {
            case .option: "⌥ Option"
            case .shift: "⇧ Shift"
            }
        }
    }

    /// One saved workspace: its name, tree, panel visibility and folded Git graph. Sizes live in the plan's fixed
    /// lengths, so each card is a complete snapshot.
    struct CustomLayout: Equatable, Sendable, Codable, Identifiable {
        var id: String
        var name: String
        var plan: Plan
        /// The parts the user hides in this layout, whether or not a part is temporarily unavailable.
        var hidden: Set<Region>
        var graphFolded: Bool

        var shown: Set<Region> { Set(Region.allCases).subtracting(hidden) }
    }

    /// The saved custom layouts, which one is in use, and the small state the cards share: creation serial, the
    /// quick-adjust modifier and the preset selected last. Kept as one value in the settings.
    struct LayoutLibrary: Equatable, Sendable, Codable {
        var layouts: [CustomLayout] = []
        var activeID: String?
        var serial: Int = 1
        var modifier: QuickModifier = .option
        /// The built-in plan chosen last, to return to when the layout in use is deleted.
        var lastPreset: Preset?

        var activeLayout: CustomLayout? {
            activeID.flatMap { id in layouts.first { $0.id == id } }
        }

        func layout(_ id: String) -> CustomLayout? {
            layouts.first { $0.id == id }
        }

        func nameIsAvailable(_ name: String, excluding id: String? = nil) -> Bool {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= LayoutLibrary.nameLimit else { return false }
            return !layouts.contains { $0.id != id && $0.name == trimmed }
        }

        static let nameLimit = 24

        /// "Custom Layout 1", "自定义布局 1", the first one not already taken.
        func suggestedName() -> String {
            let base = L("Custom Layout", "自定义布局")
            var n = max(1, serial)
            while layouts.contains(where: { $0.name == "\(base) \(n)" }) { n += 1 }
            return "\(base) \(n)"
        }

        /// A name free among the saved layouts, made unique by a suffix when the old one was taken meanwhile.
        func uniqueName(_ base: String) -> String {
            let trimmed = String(base.trimmingCharacters(in: .whitespacesAndNewlines).prefix(LayoutLibrary.nameLimit))
            if nameIsAvailable(trimmed) { return trimmed }
            var n = 1
            while true {
                let suffix = " (\(n))"
                let head = String(trimmed.prefix(max(1, LayoutLibrary.nameLimit - suffix.count)))
                let candidate = head + suffix
                if nameIsAvailable(candidate) { return candidate }
                n += 1
            }
        }

        /// Adds a new layout after the existing cards, or nil when the name is taken or empty.
        @discardableResult
        mutating func add(name: String, plan: Plan, hidden: Set<Region>, graphFolded: Bool) -> CustomLayout? {
            guard nameIsAvailable(name) else { return nil }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let layout = CustomLayout(id: "c\(serial)", name: trimmed, plan: plan, hidden: hidden, graphFolded: graphFolded)
            serial += 1
            layouts.append(layout)
            return layout
        }

        mutating func update(_ layout: CustomLayout) {
            guard let index = layouts.firstIndex(where: { $0.id == layout.id }) else { return }
            layouts[index] = layout
        }

        @discardableResult
        mutating func rename(_ id: String, to name: String) -> Bool {
            guard let index = layouts.firstIndex(where: { $0.id == id }) else { return false }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard nameIsAvailable(trimmed, excluding: id) else { return false }
            layouts[index].name = trimmed
            return true
        }

        /// A copy of `id` with a new identity at the end of the cards, or nil when its name is taken.
        @discardableResult
        mutating func copy(_ id: String, named name: String) -> CustomLayout? {
            guard let source = layout(id) else { return nil }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard nameIsAvailable(trimmed) else { return nil }
            var made = source
            made.id = "c\(serial)"
            made.name = trimmed
            serial += 1
            layouts.append(made)
            return made
        }

        /// Removes `id` and returns what is needed to put it back in its place.
        mutating func remove(_ id: String) -> RemovedLayout? {
            guard let index = layouts.firstIndex(where: { $0.id == id }) else { return nil }
            let layout = layouts.remove(at: index)
            let wasActive = activeID == id
            if wasActive { activeID = nil }
            return RemovedLayout(layout: layout, index: index, wasActive: wasActive)
        }

        /// Puts a removed layout back at its old place, with a free name if another card took it meanwhile.
        @discardableResult
        mutating func restore(_ removed: RemovedLayout) -> CustomLayout {
            var item = removed.layout
            item.name = uniqueName(item.name)
            let index = min(max(0, removed.index), layouts.count)
            layouts.insert(item, at: index)
            return item
        }

        mutating func selectPreset(_ preset: Preset) {
            lastPreset = preset
            activeID = nil
        }

        @discardableResult
        mutating func selectCustom(_ id: String) -> Bool {
            guard layouts.contains(where: { $0.id == id }) else { return false }
            activeID = id
            return true
        }
    }

    /// A layout taken away by the delete command, with where it sat and whether it was in use.
    struct RemovedLayout: Equatable, Sendable {
        var layout: CustomLayout
        var index: Int
        var wasActive: Bool
    }

    /// The layout-level state an undo or redo in the editor restores. The name is typed separately and is not part
    /// of the steps, so ⌘Z never takes back letters typed into the name field.
    struct LayoutEditSnapshot: Equatable, Sendable {
        var plan: Plan
        var hidden: Set<Region>
        var graphFolded: Bool
    }

    /// One round of full editing, on a copy of the layout so Cancel leaves the saved card as it was.
    struct LayoutEditSession: Equatable, Sendable {
        var draft: CustomLayout
        var isNew: Bool
        /// What Cancel puts back: the saved card when editing it, or the layout that was on screen for a new one.
        var original: CustomLayout
        var undoStack: [LayoutEditSnapshot] = []
        var redoStack: [LayoutEditSnapshot] = []

        var snapshot: LayoutEditSnapshot {
            LayoutEditSnapshot(plan: draft.plan, hidden: draft.hidden, graphFolded: draft.graphFolded)
        }
        var canUndo: Bool { !undoStack.isEmpty }
        var canRedo: Bool { !redoStack.isEmpty }

        private mutating func record() {
            undoStack.append(snapshot)
            redoStack.removeAll()
        }

        mutating func setPlan(_ plan: Plan) {
            guard plan != draft.plan else { return }
            record()
            draft.plan = plan
        }

        mutating func setHidden(_ hidden: Set<Region>) {
            guard hidden != draft.hidden else { return }
            record()
            draft.hidden = hidden
        }

        mutating func setGraphFolded(_ folded: Bool) {
            guard folded != draft.graphFolded else { return }
            record()
            draft.graphFolded = folded
        }

        /// Starts a continuous change (a divider drag) that becomes one undo step only when it ends.
        mutating func beginInteractiveChange() -> LayoutEditSnapshot { snapshot }

        mutating func updateInteractive(_ plan: Plan) {
            draft.plan = plan
        }

        /// Records the step before `before` if the interactive change altered anything. Returns whether it did.
        @discardableResult
        mutating func commitInteractive(before: LayoutEditSnapshot) -> Bool {
            guard snapshot != before else { return false }
            undoStack.append(before)
            redoStack.removeAll()
            return true
        }

        mutating func undo() -> Bool {
            guard let step = undoStack.popLast() else { return false }
            redoStack.append(snapshot)
            draft.plan = step.plan
            draft.hidden = step.hidden
            draft.graphFolded = step.graphFolded
            return true
        }

        mutating func redo() -> Bool {
            guard let step = redoStack.popLast() else { return false }
            undoStack.append(snapshot)
            draft.plan = step.plan
            draft.hidden = step.hidden
            draft.graphFolded = step.graphFolded
            return true
        }
    }
}
