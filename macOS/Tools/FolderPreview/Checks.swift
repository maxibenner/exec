import SwiftUI

extension PreviewDemo {
    func checkFolders() async throws {
        let groups = SidebarSessionGroup.snapshot(store)
        guard groups.count == 11, store.currentSessionID == first,
              let child = groups.first?.children.first, store.current.messages.count == 2 else {
            throw ExecError("Missing sample sessions, subagent or transcript")
        }
        let target = organizer.folders[1].id
        organizer.move(first, to: target)
        for layout in Organizer.Layout.allCases {
            organizer.layout = layout
            organizer.focus = target
            let visible = organizer.sections(groups).flatMap(\.visible)
            guard visible.contains(where: { $0.id == first && $0.children == [child] }),
                  Set(visible.map(\.id)).count == visible.count else { throw ExecError("Broken grouping: \(layout)") }
            let sidebar = SessionSidebar(store: store, open: windows.openSession, delete: { _ in })
                .environment(organizer).environment(windows)
            let host = NSHostingView(rootView: sidebar)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            guard let list = find(NSTableView.self, in: host), list.numberOfRows > visible.count else {
                throw ExecError("Missing native sidebar or heading: \(layout)")
            }
            let original = organizer.folders.map(\.id)
            let members = organizer.membership
            organizer.moveFolder(original[0], to: 2)
            guard organizer.folders.map(\.id) == [original[1], original[2], original[0]],
                  organizer.membership == members, organizer.focus == target else {
                throw ExecError("Moving a folder changed its contents or focus: \(layout)")
            }
            organizer.moveFolder(original[0], to: 0)
            guard organizer.folders.map(\.id) == original else { throw ExecError("Reverse folder move failed") }
            guard let menu = find(SessionContextMenu.MenuView.self, in: list),
                  case let .action("New Folder…", true, create)? = menu.items.first else {
                throw ExecError("Missing New Folder on a session: \(layout)")
            }
            create()
            guard var draft = organizer.editing, draft.name.isEmpty else { throw ExecError("Expected a new folder editor") }
            draft.name = "Test"
            organizer.save(draft)
            organizer.editing = nil
            guard organizer.folders.last?.id == draft.id else { throw ExecError("Missing new folder") }
            organizer.remove(draft.id)
            window.contentView = nil
        }
        store.openSession(child.id)
        await store.waitForNavigation()
        guard store.currentSessionID == child.id else { throw ExecError("Unable to select child") }
        organizer.remove(target)
        guard organizer.membership[first] == nil, store.sessionList.count == 12 else { throw ExecError("Folder deletion lost sessions") }
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let result = find(type, in: child) { return result } }
        return nil
    }
}
