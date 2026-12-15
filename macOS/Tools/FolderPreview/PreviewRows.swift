import SwiftUI

struct PreviewRows<Row: View>: View {
    @Environment(Organizer.self) private var organizer
    @Environment(SessionWindows.self) private var windows
    let sections: [FolderSection]
    let store: ChatLibrary
    @ViewBuilder let session: (SidebarSessionGroup) -> Row

    var body: some View {
        if organizer.layout == .outline {
            let tree = OutlineTree(sections, order: organizer.rootOrder)
            NativeOutline(tree: tree, organizer: organizer, store: store, selected: store.sidebarSelectionID) { id in
                if let folder = tree.folders[id] {
                    return AnyView(FolderHeading(section: folder).environment(organizer).environment(windows))
                }
                guard let group = tree.sessions[id] else { return AnyView(EmptyView()) }
                return AnyView(session(group).environment(organizer)
                    .background(Color.primary.opacity(store.sidebarSelectionID == id ? 0.08 : 0), in: .rect(cornerRadius: 8)))
            }
        } else if organizer.layout == .browse {
            ZStack {
                if organizer.focus == nil {
                    list.transition(.move(edge: .leading))
                } else {
                    list.transition(.move(edge: .trailing))
                }
            }
            .clipped()
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: organizer.focus)
        } else {
            list
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var list: some View {
        List {
            ForEach(sections) { section in
                if section.folder != nil || organizer.layout == .filters { FolderHeading(section: section) }
                ForEach(section.visible, content: session)
                    .onMove { offsets, destination in section.reorder(store, offsets, destination) }
            }
        }
        .listStyle(.sidebar)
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

    func items(in parent: UUID?) -> [UUID] {
        if let parent { return children[parent] ?? [] }
        return roots
    }

    @MainActor func move(_ source: UUID, into parent: UUID?, at index: Int, organizer: Organizer, store: ChatLibrary) -> Bool {
        guard store.canReorderSessions, organizer.layout == .outline else { return false }
        if let parent {
            guard let folder = folders[parent], sessions[source] != nil else { return false }
            let slot = index == NSOutlineViewDropOnItemIndex ? folder.groups.count : index
            return organizer.place([source], in: folder, at: slot, store: store)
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
