import SwiftUI

struct FolderRows<Row: View>: View {
    @Environment(\.self) private var environment
    @Environment(Organizer.self) private var organizer
    @Environment(SessionWindows.self) private var windows
    let tree: OutlineTree
    let store: ChatLibrary
    @ViewBuilder let session: (SidebarSessionGroup) -> Row

    var body: some View {
        // Resolve before AppKit draws the drag image offscreen, as for session titles.
        let titleColor = Color(Color.primary.resolve(in: environment))
        NativeOutline(tree: tree, organizer: organizer, store: store, selected: store.sidebarSelectionID) { id in
            if let folder = tree.folders[id] {
                return AnyView(FolderHeading(section: folder, titleColor: titleColor)
                    .environment(organizer).environment(windows))
            }
            guard let group = tree.sessions[id] else { return AnyView(EmptyView()) }
            return AnyView(session(group).environment(organizer)
                // Supply the native List cell insets around the shared session content.
                .padding(.horizontal, SidebarLayoutMetrics.edgeInset)
                .padding(.vertical, 4))
        }
        // Match List: AppKit insets the rows below the toolbar, but the scroll
        // view extends behind it so the first insertion ring isn't clipped.
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// The same parent and child indices are used by AppKit for drawing the
/// insertion line, validating a drop, and committing it. No synthetic rows.
struct OutlineTree {
    let roots: [UUID]
    let folders: [UUID: FolderSection]
    let sessions: [UUID: SidebarSessionGroup]
    let children: [UUID: [UUID]]
    let nestedIDs: Set<UUID>

    init(_ groups: [SidebarSessionGroup], folders values: [Folder], order: [UUID]) {
        let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        sessions = byID
        folders = Dictionary(uniqueKeysWithValues: values.map { folder in
            (folder.id, FolderSection(folder: folder, groups: folder.sessions.compactMap { byID[$0] }))
        })
        children = folders.mapValues { $0.groups.map(\.id) }
        nestedIDs = Set(children.values.joined())
        roots = order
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
}
