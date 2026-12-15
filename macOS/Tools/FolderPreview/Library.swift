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
                    reply: "Folders and standalone sessions share one list. Drag a session onto a folder to file it, or drop it between rows to choose its position. The sub-agent stays with its parent."),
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
    var folders: [Folder]
    var membership: [UUID: UUID]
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
        folders = initial
        rootOrder = initialOrder
        membership = original
    }

    func sections(_ roots: [SidebarSessionGroup]) -> [FolderSection] {
        let grouped = Dictionary(grouping: roots) { membership[$0.id] }
        return folders.map {
            FolderSection(folder: $0, groups: grouped[$0.id, default: []], expanded: $0.expanded)
        } + [FolderSection(groups: grouped[nil, default: []], expanded: true)]
    }

    func reveal(_ root: UUID) {
        guard let id = membership[root], let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].expanded = true
    }

    func move(_ root: UUID, to folder: UUID?, revealDestination: Bool = true) {
        membership[root] = folder
        rootOrder.removeAll { $0 == root }
        if folder == nil { rootOrder.append(root) }
        moving = nil
        if revealDestination { reveal(root) }
    }

    func place(_ ids: [UUID], in target: FolderSection, at slot: Int, store: ChatLibrary) -> Bool {
        guard folders.contains(where: { $0.id == target.id }),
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

    func save(_ folder: Folder, including session: UUID? = nil) {
        if let i = folders.firstIndex(where: { $0.id == folder.id }) { folders[i] = folder }
        else {
            folders.append(folder)
            rootOrder.append(folder.id)
            if let session { move(session, to: folder.id) }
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
        let released = membership.compactMap { $0.value == id ? $0.key : nil }
        if let i = rootOrder.firstIndex(of: id) { rootOrder.replaceSubrange(i...i, with: released) }
        membership = membership.filter { $0.value != id }
        folders.removeAll { $0.id == id }
    }
}
