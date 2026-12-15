import SwiftUI

struct Folder: Identifiable, Equatable {
    enum Tint: String, CaseIterable, Codable { case auto, red, orange, yellow, green, blue, purple, pink, gray }
    var id = UUID()
    var name: String
    var tint: Tint = .auto
    var expanded = false
    var sessions: [UUID] = []

    var record: AgentSessionFolder { AgentSessionFolder(id: id, name: name, sessions: sessions) }
}

struct FolderSection: Identifiable {
    let folder: Folder
    let groups: [SidebarSessionGroup]
    var expanded: Bool { folder.expanded }
    var id: UUID { folder.id }
}

@MainActor @Observable final class Organizer {
    struct FolderDraft: Identifiable {
        var folder: Folder
        var session: UUID?
        var id: UUID { folder.id }
    }
    var editing: FolderDraft?
    var moving: UUID?
    @ObservationIgnored weak var library: ChatLibrary?
    private(set) var folders: [Folder] = []
    private(set) var membership: [UUID: UUID] = [:]
    private var slots: [UUID] = []

    // The service owns folder names, membership and both list orders. The Mac
    // remembers visual preferences and how the two ordered lists interleave.
    private struct Appearance: Codable {
        var slots: [UUID] = []
        var colors: [UUID: Folder.Tint] = [:]
        var expanded: Set<UUID> = []
    }
    private let preferences: UserDefaults
    private let key = "sessionSidebar.appearance"
    private var appearance: Appearance

    init(preferences: UserDefaults) {
        self.preferences = preferences
        appearance = preferences.data(forKey: key).flatMap { try? JSONDecoder().decode(Appearance.self, from: $0) } ?? Appearance()
        slots = appearance.slots
    }

    func restore(_ records: [AgentSessionFolder], reconcileOrder: Bool = false) {
        let values = records.map { item in
            Folder(id: item.id, name: item.name, tint: appearance.colors[item.id] ?? .auto,
                   expanded: appearance.expanded.contains(item.id), sessions: item.sessions)
        }
        if folders != values || reconcileOrder { install(values, order: appearance.slots) }
    }

    func install(_ values: [Folder], order: [UUID]) {
        folders = values
        membership = Dictionary(uniqueKeysWithValues: values.flatMap { folder in folder.sessions.map { ($0, folder.id) } })
        slots = order
    }

    func rememberLayout() {
        appearance.slots = folders.isEmpty ? [] : slots
        appearance.colors = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.tint) })
        appearance.expanded = Set(folders.filter(\.expanded).map(\.id))
        preferences.set(try? JSONEncoder().encode(appearance), forKey: key)
    }

    func setExpanded(_ expanded: Bool, for id: UUID) {
        guard let i = folders.firstIndex(where: { $0.id == id }), folders[i].expanded != expanded else { return }
        folders[i].expanded = expanded
        if expanded { appearance.expanded.insert(id) } else { appearance.expanded.remove(id) }
        preferences.set(try? JSONEncoder().encode(appearance), forKey: key)
    }

    func setColor(_ tint: Folder.Tint, for id: UUID) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].tint = tint
        appearance.colors[id] = tint
        preferences.set(try? JSONEncoder().encode(appearance), forKey: key)
    }

    func reveal(_ root: UUID) {
        if let id = membership[root] { setExpanded(true, for: id) }
    }

    func outline(_ groups: [SidebarSessionGroup]) -> OutlineTree {
        let loose = groups.map(\.id).filter { membership[$0] == nil }
        let sessionIDs = Set(loose), folderIDs = Set(folders.map(\.id))
        // Preserve the service order even if another client has added or moved
        // sessions. Unknown session slots go first, new folder slots go last.
        let known = Set(slots)
        let extra = loose.filter { !known.contains($0) }.count
        var sessions = loose.dropFirst(extra).makeIterator()
        var headings = folders.map(\.id).makeIterator()
        var order = Array(loose.prefix(extra))
        for id in slots {
            if sessionIDs.contains(id), let next = sessions.next() { order.append(next) }
            else if folderIDs.contains(id), let next = headings.next() { order.append(next) }
        }
        order.append(contentsOf: headings)
        return OutlineTree(groups, folders: folders, order: order)
    }

    func newFolder(with session: UUID? = nil) {
        editing = FolderDraft(folder: Folder(name: "", expanded: true), session: session)
    }

    func save(_ folder: Folder, including session: UUID? = nil) {
        guard let library else { return }
        var next = folders, order = library.sidebarTree.roots
        if let i = next.firstIndex(where: { $0.id == folder.id }) {
            next[i].name = folder.name
            next[i].tint = folder.tint
        } else {
            var created = folder
            created.sessions = []
            if let session {
                guard library.sidebarTree.sessions[session] != nil else { return }
                for i in next.indices { next[i].sessions.removeAll { $0 == session } }
                created.sessions = [session]
                order.removeAll { $0 == session }
            }
            next.append(created)
            order.append(created.id)
        }
        library.saveSidebar(next, order: order)
    }

    @discardableResult func move(_ source: UUID, to target: UUID?, at slot: Int? = nil) -> Bool {
        guard let library, library.canReorderSessions else { return false }
        let tree = library.sidebarTree
        var next = folders, order = tree.roots
        if let target {
            guard tree.sessions[source] != nil, let i = next.firstIndex(where: { $0.id == target }) else { return false }
            if let slot {
                guard membership[source] == target, let visible = tree.children[target], (0...visible.count).contains(slot),
                      let from = next[i].sessions.firstIndex(of: source) else { return false }
                let destination = slot == visible.count ? next[i].sessions.count : next[i].sessions.firstIndex(of: visible[slot])!
                next[i].sessions.move(fromOffsets: [from], toOffset: destination)
            } else {
                if let previous = membership[source], let j = next.firstIndex(where: { $0.id == previous }) {
                    next[j].sessions.removeAll { $0 == source }
                }
                next[i].sessions.insert(source, at: 0)
                order.removeAll { $0 == source }
            }
        } else {
            let index = slot ?? order.count
            guard (0...order.count).contains(index) else { return false }
            if let from = order.firstIndex(of: source) {
                order.move(fromOffsets: [from], toOffset: index)
            } else {
                guard tree.sessions[source] != nil else { return false }
                order.insert(source, at: index)
            }
            next = order.compactMap { tree.folders[$0]?.folder }
            if let previous = membership[source], let i = next.firstIndex(where: { $0.id == previous }) {
                next[i].sessions.removeAll { $0 == source }
            }
        }
        library.saveSidebar(next, order: order)
        return true
    }

    func remove(_ id: UUID) {
        guard let library, let folder = folders.first(where: { $0.id == id }) else { return }
        var order = library.sidebarTree.roots
        guard let i = order.firstIndex(of: id) else { return }
        order.replaceSubrange(i...i, with: folder.sessions)
        library.saveSidebar(folders.filter { $0.id != id }, order: order)
    }

    private(set) var confirmingDeletion = false

    func deleteFolderAndSessions(_ folder: UUID, windows: SessionWindows) async {
        guard !confirmingDeletion, folders.contains(where: { $0.id == folder }) else { return }
        confirmingDeletion = true
        defer { confirmingDeletion = false }
        let store = windows.library
        let selected = store.sessionList.first { $0.id == store.currentSessionID }
        let selectedRoot = selected?.parent?.sessionId ?? selected?.id
        // Delete the selected family last so focus moves only once.
        let roots = store.sessionList.map(\.id).filter { membership[$0] == folder }
            .sorted { $0 != selectedRoot && $1 == selectedRoot }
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
        }
        guard !store.sessionList.contains(where: { membership[$0.id] == folder }) else { return }
        remove(folder)
        await store.waitForNavigation()
    }
}
