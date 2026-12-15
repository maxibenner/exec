import Foundation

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
                    reply: "Folders and standalone sessions share one list. Drag a session onto a folder to put it first, or drop it between top-level rows to keep it outside a folder. The sub-agent stays with its parent."),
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
