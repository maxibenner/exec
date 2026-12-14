import Foundation

struct Folder: Identifiable {
    enum Tint: String, CaseIterable { case blue, purple, orange, green, pink }
    let id = UUID()
    var name: String
    var tint: Tint
    var expanded = false
}

struct Session: Identifiable {
    let id = UUID()
    var title: String
    var folder: UUID?
    var workspace = ""
    var day = "Today"
    var child: String?
    var unread = false
    var question = ""
    var reply = ""
}

struct Library {
    var folders: [Folder]
    var sessions: [Session]
    var selection: UUID

    init() {
        let design = Folder(name: "Design", tint: .blue, expanded: true)
        let platform = Folder(name: "Platform", tint: .purple)
        let launch = Folder(name: "Launch", tint: .orange)
        folders = [design, platform, launch]
        sessions = [
            Session(title: "Sidebar layouts", folder: design.id, workspace: "exec", day: "Jun 18", child: "Review spacing",
                    question: "How could folders fit into the existing sidebar?",
                    reply: "Keep folders in the session list. Each folder opens independently, so Design and Platform can stay visible together.\n\nKeep the workspace and date below each title. A sub-agent stays with its parent when you move a session."),
            Session(title: "Fix sync on wake", folder: platform.id, workspace: "runtime", day: "Jun 18",
                    question: "When should sync resume?", reply: "Refresh once the connection is available. Keep the last snapshot visible during the refresh."),
            Session(title: "App icon studies", folder: design.id, workspace: "exec", day: "Jun 17", unread: true,
                    question: "Which icon reads better in the Dock?", reply: "The simpler silhouette. At small sizes, the narrow gap between the two layers disappears."),
            Session(title: "Release notes", folder: launch.id, workspace: "docs", day: "Jun 17",
                    question: "Draft a short release note.", reply: "Organize conversations into folders and keep related sessions side by side."),
            Session(title: "Color tokens", folder: design.id, workspace: "exec", day: "Jun 16",
                    question: "How should selection look in dark mode?", reply: "Use a subtle neutral fill. Reserve the accent color for items that need attention."),
            Session(title: "Plan the week", workspace: "", day: "Jun 16",
                    question: "What should we test first?", reply: "Start with a short session list, then try a narrow window with several open folders."),
            Session(title: "Cache invalidation", folder: platform.id, workspace: "runtime", day: "Jun 15",
                    question: "Which updates invalidate the cache?", reply: "Refresh the affected session after edits. A folder rename only changes the sidebar label."),
            Session(title: "Keyboard shortcuts", folder: design.id, workspace: "exec", day: "Jun 14",
                    question: "Should collapsing a folder change the shortcuts?", reply: "Keep the shortcuts stable. Selecting a hidden session can open its folder automatically."),
            Session(title: "Update landing page", folder: launch.id, workspace: "web", day: "Jun 13",
                    question: "What should the first screenshot show?", reply: "Show two open folders and one unfiled conversation so the organization is clear."),
            Session(title: "Test streaming", folder: platform.id, workspace: "runtime", day: "Jun 12",
                    question: "What makes a useful test case?", reply: "Switch conversations while a reply is arriving, then return to the original conversation."),
            Session(title: "Reading list", day: "Jun 11", question: "What should I read next?",
                    reply: "Start with the macOS design guidelines for sidebars and drag and drop.")
        ]
        selection = sessions[0].id
    }

    var current: Session { sessions.first { $0.id == selection }! }

    mutating func select(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        selection = id
        sessions[index].unread = false
        if let folder = folders.firstIndex(where: { $0.id == sessions[index].folder }) {
            folders[folder].expanded = true
        }
    }

    mutating func move(_ id: UUID, to folder: UUID?) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].folder = folder
        select(id)
    }

    mutating func removeFolder(_ id: UUID) {
        for index in sessions.indices where sessions[index].folder == id {
            sessions[index].folder = nil
        }
        folders.removeAll { $0.id == id }
    }

    mutating func createSession(_ name: String, in folder: UUID?) {
        let session = Session(title: name, folder: folder)
        sessions.append(session)
        select(session.id)
    }
}
