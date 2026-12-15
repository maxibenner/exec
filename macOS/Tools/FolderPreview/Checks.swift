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
            guard let list = table(in: host), list.numberOfRows > visible.count else {
                throw ExecError("Missing native sidebar or heading: \(layout)")
            }
            window.contentView = nil
        }
        store.openSession(child.id)
        await store.waitForNavigation()
        guard store.currentSessionID == child.id else { throw ExecError("Unable to select child") }
        organizer.remove(target)
        guard organizer.membership[first] == nil, store.sessionList.count == 12 else { throw ExecError("Folder deletion lost sessions") }
    }

    private func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews { if let result = table(in: child) { return result } }
        return nil
    }
}
