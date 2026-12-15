import SwiftUI

extension PreviewDemo {
    func checkFolders() async throws {
        let groups = SidebarSessionGroup.snapshot(store)
        guard groups.count == 11, store.currentSessionID == first,
              let child = groups.first?.children.first, store.current.messages.count == 2 else {
            throw ExecError("Missing sample sessions, subagent or transcript")
        }
        guard Folder.Tint.allCases.first == .auto, organizer.folders.allSatisfy({ $0.tint == .auto }) else {
            throw ExecError("Expected Auto as the default folder color")
        }
        let target = organizer.folders[1].id
        organizer.move(first, to: target)
        for layout in Organizer.Layout.allCases {
            organizer.layout = layout
            organizer.focus = layout == .browse ? nil : target
            let visible = organizer.sections(groups).flatMap(\.visible)
            let sections = organizer.sections(groups)
            guard sections.flatMap(\.groups).contains(where: { $0.id == first && $0.children == [child] }),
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
            let focus = organizer.focus
            let expected = [original[1], original[2], original[0]]
            if layout == .outline {
                let outline = OutlineRows(sections)
                guard outline.rows.count == list.numberOfRows else { throw ExecError("Unexpected Outline row count") }
                for (index, row) in outline.rows.enumerated() where row.group != nil || row.section.folder != nil {
                    try checkDragWriter(list, row: index)
                }
                let unfiled = outline.rows.firstIndex { $0.section.folder == nil }!
                outline.move([0], to: unfiled, organizer: organizer, store: store)
                guard organizer.folders.last?.expanded == true else { throw ExecError("Lost expansion on move") }
            } else {
                organizer.beginDrag(original[0])
                organizer.hoverFolder(original[1])
                organizer.hoverFolder(original[2])
                host.layoutSubtreeIfNeeded()
                let projected = layout == .filters ? organizer.displayedFolders.map(\.id) : organizer.sections(groups).compactMap(\.id)
                guard projected == expected, organizer.folders.map(\.id) == original else {
                    throw ExecError("Folder gap did not move before drop: \(layout)")
                }
                organizer.finishDrag(original[0], commit: false)
                guard organizer.draggedFolder == nil, organizer.displayedFolders.map(\.id) == original else {
                    throw ExecError("Cancelled drag did not restore order: \(layout)")
                }
                organizer.beginDrag(original[0])
                organizer.hoverFolder(original[2])
                organizer.finishDrag(original[0], commit: true)
            }
            guard organizer.folders.map(\.id) == expected,
                  organizer.membership == members, organizer.focus == focus else {
                throw ExecError("Moving a folder changed its contents or focus: \(layout)")
            }
            organizer.moveFolder(original[0], to: 0)
            guard organizer.folders.map(\.id) == original else { throw ExecError("Reverse folder move failed") }
            guard let menu = find(SessionContextMenu.MenuView.self, in: list),
                  case let .action("New Folder…", true, create)? = menu.items.first else {
                throw ExecError("Missing New Folder on a session: \(layout)")
            }
            create()
            guard var draft = organizer.editing, draft.name.isEmpty, draft.tint == .auto else {
                throw ExecError("Expected a new folder with automatic color")
            }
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

    // Exercise the real table data source without moving the mouse or touching
    // the user's pasteboard. Both folder and session rows must vend native drags.
    private func checkDragWriter(_ list: NSTableView, row: Int) throws {
        let writer: NSPasteboardWriting?
        if let outline = list as? NSOutlineView, let item = outline.item(atRow: row) {
            writer = outline.dataSource?.outlineView?(outline, pasteboardWriterForItem: item)
        } else {
            writer = list.dataSource?.tableView?(list, pasteboardWriterForRow: row)
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        guard let writer, board.writeObjects([writer]), let item = board.pasteboardItems?.first,
              item.types.contains(where: { item.data(forType: $0)?.isEmpty == false }) else {
            throw ExecError("Missing native drag payload at Outline row \(row)")
        }
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let result = find(type, in: child) { return result } }
        return nil
    }
}
