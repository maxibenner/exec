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
                    try checkDragWriter(list, row: index, session: row.group != nil)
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
                  case let .action("Create Folder with Session…", true, create)? = menu.items.first else {
                throw ExecError("Missing folder creation on a session: \(layout)")
            }
            create()
            guard var draft = organizer.editing, let root = draft.session, visible.contains(where: { $0.id == root }),
                  draft.folder.name.isEmpty, draft.folder.tint == .auto, organizer.membership == members else {
                throw ExecError("Opening the editor must capture the clicked root without moving it")
            }
            organizer.editing = nil
            organizer.newFolder()
            guard organizer.editing?.session == nil, organizer.membership == members else {
                throw ExecError("Background creation inherited a cancelled session")
            }
            organizer.editing = nil
            draft.folder.name = "Test"
            organizer.save(draft.folder, including: draft.session)
            guard organizer.folders.last?.id == draft.id, organizer.membership[root] == draft.id,
                  store.currentSessionID == first else { throw ExecError("Failed to file the clicked session") }
            organizer.remove(draft.id)
            organizer.move(root, to: members[root])
            window.contentView = nil
        }
        try await checkCrossFolderDrops()
        store.openSession(child.id)
        await store.waitForNavigation()
        guard store.currentSessionID == child.id else { throw ExecError("Unable to select child") }
        organizer.remove(target)
        guard organizer.membership[first] == nil, store.sessionList.count == 12 else { throw ExecError("Folder deletion lost sessions") }
    }

    private func checkCrossFolderDrops() async throws {
        organizer.layout = .outline
        func sections() -> [FolderSection] { organizer.sections(SidebarSessionGroup.snapshot(store)) }
        let before = sections()
        let source = before.last!.groups[0].id
        let outline = OutlineRows(before)
        // Drop the first unfiled root between two sessions in the first folder.
        let from = outline.rows.firstIndex { $0.id == source }!
        outline.move([from], to: 2, organizer: organizer, store: store)
        await store.waitForNavigation()
        var expected = before[0].groups.map(\.id)
        expected.insert(source, at: 1)
        guard sections()[0].visible.map(\.id) == expected, organizer.membership[source] == before[0].id else {
            throw ExecError("Unfiled session missed its insertion line")
        }
        let empty = Folder(name: "Empty")
        organizer.save(empty)
        let target = sections().first { $0.id == empty.id }!
        organizer.place([source], in: target, at: 0, store: store)
        guard sections().first(where: { $0.id == empty.id })?.visible.first?.id == source else {
            throw ExecError("Dropping on an empty folder didn't reveal the session")
        }
        let filed = OutlineRows(sections())
        let index = filed.rows.firstIndex { $0.id == source }!
        filed.move([index], to: filed.rows.count, organizer: organizer, store: store)
        await store.waitForNavigation()
        guard organizer.membership[source] == nil, sections().last?.visible.last?.id == source else {
            throw ExecError("Failed to move session back to Unfiled")
        }
        organizer.remove(empty.id)
    }

    // Exercise the real table data source without moving the mouse or touching
    // the user's pasteboard. Both folder and session rows must vend native drags.
    private func checkDragWriter(_ list: NSTableView, row: Int, session: Bool) throws {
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
        let sessionType = NSPasteboard.PasteboardType(OutlineSessionDrag.type.identifier)
        guard item.types.contains(sessionType) == session else {
            throw ExecError("Incorrect session drag type on row \(row): \(item.types)")
        }
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let result = find(type, in: child) { return result } }
        return nil
    }
}
