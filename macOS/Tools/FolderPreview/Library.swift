import SwiftUI

struct Folder: Identifiable {
    enum Tint: String, CaseIterable { case auto, red, orange, yellow, green, blue, purple, pink, gray }
    let id = UUID()
    var name: String
    var tint: Tint = .auto
    var expanded = false
}

struct Session: Identifiable {
    let id = UUID()
    var title: String
    var folder: UUID?
    var workspace = ""
    var child: String?
    var question = ""
    var reply = ""
}

struct Samples {
    var folders: [Folder]
    var sessions: [Session]

    init() {
        let design = Folder(name: "Design", expanded: true)
        let platform = Folder(name: "Platform")
        let launch = Folder(name: "Launch")
        folders = [design, platform, launch]
        sessions = [
            Session(title: "Organize the session sidebar", folder: design.id, workspace: "exec", child: "Review spacing",
                    question: "How could folders fit into the existing sidebar?",
                    reply: "**Outline** keeps multiple folders open together. **Filters** narrows the existing list without adding rows. **Browse** opens a single folder and leaves the rest behind.\n\nTry moving this session to Platform. The sub-agent stays with its parent, and switching layouts keeps the same selection."),
            Session(title: "Fix sync on wake", folder: platform.id, workspace: "runtime",
                    question: "When should sync resume?", reply: "Refresh once the connection is available. Keep the last snapshot visible during the refresh."),
            Session(title: "App icon studies", folder: design.id, workspace: "exec",
                    question: "Which icon reads better in the Dock?", reply: "The simpler silhouette. At small sizes, the narrow gap between the two layers disappears."),
            Session(title: "Release notes", folder: launch.id, workspace: "docs",
                    question: "Draft a short release note.", reply: "Organize conversations into folders and keep related sessions side by side."),
            Session(title: "Color tokens", folder: design.id, workspace: "exec",
                    question: "How should selection look in dark mode?", reply: "Use a subtle neutral fill. Reserve the accent color for items that need attention."),
            Session(title: "Plan the week", workspace: "",
                    question: "What should we test first?", reply: "Start with a short session list, then try a narrow window with several open folders."),
            Session(title: "Cache invalidation", folder: platform.id, workspace: "runtime",
                    question: "Which updates invalidate the cache?", reply: "Refresh the affected session after edits. A folder rename only changes the sidebar label."),
            Session(title: "Keyboard shortcuts", folder: design.id, workspace: "exec",
                    question: "Should collapsing a folder change the shortcuts?", reply: "Keep the shortcuts stable. Selecting a hidden session can open its folder automatically."),
            Session(title: "Update landing page", folder: launch.id, workspace: "web",
                    question: "What should the first screenshot show?", reply: "Show two open folders and one unfiled conversation so the organization is clear."),
            Session(title: "Test streaming", folder: platform.id, workspace: "runtime",
                    question: "What makes a useful test case?", reply: "Switch conversations while a reply is arriving, then return to the original conversation."),
            Session(title: "Reading list", question: "What should I read next?",
                    reply: "Start with the macOS design guidelines for sidebars and drag and drop.")
        ]
    }

}

struct FolderSection: Identifiable {
    var folder: Folder?
    var groups: [SidebarSessionGroup]
    var expanded: Bool
    var id: UUID? { folder?.id }
    var visible: [SidebarSessionGroup] { expanded ? groups : [] }

    // List offsets are local to the displayed section. Translate back to the
    // native library's root indices so shortcuts, children and selection survive.
    @MainActor func reorder(_ store: ChatLibrary, _ offsets: IndexSet, _ destination: Int) {
        let ids = visible.map(\.id)
        guard offsets.allSatisfy(ids.indices.contains) else { return }
        _ = insert(offsets.map { ids[$0] }, at: destination, store: store)
    }

    // Resolve against the destination's roots, not the source section. A new
    // member of an empty folder needs no change to the global session order.
    @MainActor func insert(_ moving: [UUID], at slot: Int, store: ChatLibrary) -> Bool {
        let ids = groups.map(\.id)
        let roots = store.sidebarSessions.map(\.id)
        let members = Set(ids)
        let sources = IndexSet(roots.indices.filter { moving.contains(roots[$0]) })
        guard store.canReorderSessions, !moving.isEmpty, sources.count == moving.count,
              roots.filter(members.contains) == ids, (0...ids.count).contains(slot) else { return false }
        let positions = roots.indices.filter { members.contains(roots[$0]) }
        if let last = positions.last {
            let target = slot == positions.count ? last + 1 : positions[slot]
            store.moveSidebarSessions(from: sources, to: target)
        }
        return true
    }
}

@MainActor @Observable final class Organizer {
    enum Layout: String, CaseIterable { case outline = "Outline", filters = "Filters", browse = "Browse" }
    var layout = Layout.outline
    var folders: [Folder]
    var membership: [UUID: UUID]
    var focus: UUID?
    var moving: UUID?
    struct FolderDraft: Identifiable {
        var folder: Folder
        var session: UUID?
        var id: UUID { folder.id }
    }
    var editing: FolderDraft?
    // Independent of the catalog's global shortcut order. Only folders and
    // standalone sessions occupy top-level slots.
    private(set) var rootOrder: [UUID]
    private let initialOrder: [UUID]
    private var initial: [Folder]
    private var original: [UUID: UUID]

    init(_ samples: Samples) {
        let loose = samples.sessions.filter { $0.folder == nil }.map(\.id)
        let ids = samples.folders.map(\.id)
        initialOrder = ids.enumerated().flatMap { index, folder in
            [folder] + loose.dropFirst(index).prefix(1)
        } + loose.dropFirst(ids.count)
        rootOrder = initialOrder
        initial = samples.folders
        folders = samples.folders
        let mapping = Dictionary(uniqueKeysWithValues: samples.sessions.compactMap { session in
            session.folder.map { (session.id, $0) }
        })
        membership = mapping
        original = mapping
    }

    func reset() {
        drag = nil
        folders = initial
        rootOrder = initialOrder
        membership = original
        focus = nil
    }

    func sections(_ roots: [SidebarSessionGroup]) -> [FolderSection] {
        let grouped = Dictionary(grouping: roots) { membership[$0.id] }
        if layout == .filters {
            return [FolderSection(groups: focus == nil ? roots : grouped[focus, default: []], expanded: true)]
        }
        if layout == .browse, let folder = folders.first(where: { $0.id == focus }) {
            return [FolderSection(folder: folder, groups: grouped[focus, default: []], expanded: true)]
        }
        return displayedFolders.map {
            FolderSection(folder: $0, groups: grouped[$0.id, default: []], expanded: layout == .outline && $0.expanded)
        } + [FolderSection(groups: grouped[nil, default: []], expanded: true)]
    }

    func reveal(_ root: UUID) {
        let folder = membership[root]
        switch layout {
        case .outline:
            if let i = folders.firstIndex(where: { $0.id == folder }) { folders[i].expanded = true }
        case .filters:
            if focus != nil { focus = folder }
        case .browse: focus = folder
        }
    }

    func move(_ root: UUID, to folder: UUID?, revealDestination: Bool = true) {
        membership[root] = folder
        rootOrder.removeAll { $0 == root }
        if folder == nil { rootOrder.append(root) }
        moving = nil
        if revealDestination { reveal(root) }
    }

    func place(_ ids: [UUID], in target: FolderSection, at slot: Int, store: ChatLibrary) -> Bool {
        guard layout == .outline, folders.contains(where: { $0.id == target.id }),
              target.insert(ids, at: slot, store: store) else { return false }
        for id in ids { move(id, to: target.id, revealDestination: false) }
        return true
    }

    func setRootOrder(_ ids: [UUID]) {
        rootOrder = ids
        let byID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        folders = ids.compactMap { byID[$0] }
    }

    func newFolder(with session: UUID? = nil) {
        editing = FolderDraft(folder: Folder(name: "", expanded: true), session: session)
    }

    // Only the sidebar projects the gap. Menus and the saved order don't change
    // until the drop, so Escape never needs to undo an intermediate move.
    private var drag: (id: UUID, slot: Int)?
    var draggedFolder: UUID? { drag?.id }
    var displayedFolders: [Folder] {
        guard layout != .outline, let drag else { return folders }
        var result = folders
        Self.move(drag.id, to: drag.slot, in: &result)
        return result
    }

    func beginDrag(_ id: UUID) {
        guard drag?.id != id, let index = folders.firstIndex(where: { $0.id == id }) else { return }
        drag = (id, index)
    }

    func hoverFolder(_ target: UUID) {
        guard let drag, target != drag.id,
              let index = displayedFolders.firstIndex(where: { $0.id == target }) else { return }
        self.drag = (drag.id, index)
    }

    func finishDrag(_ id: UUID, commit: Bool) {
        guard let drag, drag.id == id else { return }
        if commit { moveFolder(id, to: drag.slot) }
        self.drag = nil
    }

    func moveFolder(_ id: UUID, to destination: Int) {
        Self.move(id, to: destination, in: &folders)
        let folderIDs = Set(folders.map(\.id))
        var next = folders.makeIterator()
        rootOrder = rootOrder.map { folderIDs.contains($0) ? next.next()?.id ?? $0 : $0 }
    }

    private static func move(_ id: UUID, to destination: Int, in folders: inout [Folder]) {
        guard folders.indices.contains(destination), let source = folders.firstIndex(where: { $0.id == id }),
              source != destination else { return }
        folders.move(fromOffsets: IndexSet(integer: source), toOffset: destination + (source < destination ? 1 : 0))
    }

    func save(_ folder: Folder, including session: UUID? = nil) {
        if let i = folders.firstIndex(where: { $0.id == folder.id }) { folders[i] = folder }
        else {
            folders.append(folder)
            rootOrder.append(folder.id)
            if let session { move(session, to: folder.id) }
            if layout != .outline { focus = folder.id }
        }
    }

    private(set) var confirmingDeletion = false

    func deleteFolderAndSessions(_ folder: UUID, windows: SessionWindows) async {
        guard !confirmingDeletion, folders.contains(where: { $0.id == folder }) else { return }
        confirmingDeletion = true
        defer { confirmingDeletion = false }
        let store = windows.library
        let roots = store.sessionList.map(\.id).filter { membership[$0] == folder }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete all sessions"
        alert.informativeText = "This will permanently stop and delete all sessions inside of this folder."
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        guard await windows.confirmSessionDeletion(alert, windows.mainWindow) == .alertFirstButtonReturn else { return }

        // The library serializes navigation and deletes subagents with each root.
        // Never delete a newly added member or remove the folder after a failed delete.
        for id in roots where membership[id] == folder {
            guard store.canDeleteSession(id) else { return }
            store.deleteSession(id)
            await store.waitForNavigation()
            guard !store.sessionList.contains(where: { $0.id == id }) else { return }
            membership[id] = nil
        }
        guard !store.sessionList.contains(where: { membership[$0.id] == folder }) else { return }
        remove(folder)
    }

    func remove(_ id: UUID) {
        if focus == id { focus = nil }
        let released = membership.compactMap { $0.value == id ? $0.key : nil }
        if let i = rootOrder.firstIndex(of: id) { rootOrder.replaceSubrange(i...i, with: released) }
        membership = membership.filter { $0.value != id }
        folders.removeAll { $0.id == id }
    }
}
