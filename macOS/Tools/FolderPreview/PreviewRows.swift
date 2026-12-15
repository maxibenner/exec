import SwiftUI

struct PreviewRows<Row: View>: View {
    @Environment(Organizer.self) private var organizer
    @Environment(SessionWindows.self) private var windows
    let tree: OutlineTree
    let store: ChatLibrary
    @ViewBuilder let session: (SidebarSessionGroup) -> Row

    var body: some View {
        NativeOutline(tree: tree, organizer: organizer, store: store, selected: store.sidebarSelectionID) { id in
            if let folder = tree.folders[id] {
                return AnyView(FolderHeading(section: folder).environment(organizer).environment(windows))
            }
            guard let group = tree.sessions[id] else { return AnyView(EmptyView()) }
            return AnyView(session(group).environment(organizer)
                // Supply the native List cell insets around the shared session content.
                .padding(.horizontal, SidebarLayoutMetrics.edgeInset)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(store.sidebarSelectionID == id ? 0.08 : 0), in: .rect(cornerRadius: 8)))
        }
    }
}

/// The same parent and child indices are used by AppKit for drawing the
/// insertion line, validating a drop, and committing it. No synthetic rows.
struct OutlineTree {
    let roots: [UUID]
    let folders: [UUID: FolderSection]
    let sessions: [UUID: SidebarSessionGroup]
    let children: [UUID: [UUID]]

    init(_ sections: [FolderSection], order: [UUID]) {
        folders = Dictionary(uniqueKeysWithValues: sections.compactMap { section in section.id.map { ($0, section) } })
        sessions = Dictionary(uniqueKeysWithValues: sections.flatMap(\.groups).map { ($0.id, $0) })
        children = folders.mapValues { $0.groups.map(\.id) }
        let current = sections.flatMap { section in section.id.map { [$0] } ?? section.groups.map(\.id) }
        let valid = Set(current), known = Set(order)
        roots = current.filter { !known.contains($0) } + order.filter(valid.contains)
    }

    // The sidebar and Sessions menu share the visible top-level session order.
    var shortcuts: [(number: Int, session: SessionSummary)] {
        roots.compactMap { sessions[$0]?.session }.prefix(9).enumerated().map { ($0.offset + 1, $0.element) }
    }

    // Treat a collapsed folder like an expanded one for deletion navigation.
    // Empty folders contribute no destinations, and subagents stay with their root.
    func selectionAfterDeleting(_ id: UUID) -> UUID? {
        let order = roots.flatMap { children[$0] ?? [$0] }
        guard let index = order.firstIndex(of: id) else { return nil }
        return order[..<index].last ?? order.dropFirst(index + 1).first
    }

    func items(in parent: UUID?) -> [UUID] {
        if let parent { return children[parent] ?? [] }
        return roots
    }

    @MainActor func move(_ source: UUID, into parent: UUID?, at index: Int, organizer: Organizer, store: ChatLibrary) -> Bool {
        guard store.canReorderSessions else { return false }
        if let parent {
            guard let folder = folders[parent], sessions[source] != nil else { return false }
            let dropOn = index == NSOutlineViewDropOnItemIndex
            guard dropOn || organizer.membership[source] == parent else { return false }
            return organizer.place(source, in: folder, at: dropOn ? 0 : index, store: store)
        }
        guard (0...roots.count).contains(index), folders[source] != nil || sessions[source] != nil else { return false }
        var order = roots
        if let old = order.firstIndex(of: source) {
            order.move(fromOffsets: [old], toOffset: index)
        } else {
            organizer.move(source, to: nil)
            order.insert(source, at: index)
        }
        organizer.setRootOrder(order)
        return true
    }
}
