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
        try checkSessionShortcuts(groups)
        try await checkExpansionMotion()
        let target = organizer.folders[1].id
        organizer.move(first, to: target)
        let visible = organizer.sections(groups).flatMap(\.visible)
        let sections = organizer.sections(groups)
        guard sections.flatMap(\.groups).contains(where: { $0.id == first && $0.children == [child] }),
              Set(visible.map(\.id)).count == visible.count else { throw ExecError("Broken grouping") }
        let sidebar = SessionSidebar(store: store, open: windows.openSession, delete: { _ in })
            .environment(organizer).environment(windows)
        let host = NSHostingView(rootView: sidebar)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let list = find(NSTableView.self, in: host), list.numberOfRows > visible.count else {
            throw ExecError("Missing native sidebar or heading")
        }
        let original = organizer.folders.map(\.id)
        let members = organizer.membership
        let expected = [original[1], original[2], original[0]]
        let tree = OutlineTree(sections, order: organizer.rootOrder)
        guard let outline = list as? NSOutlineView,
              outline.numberOfRows == visible.count + original.count,
              tree.folders[tree.roots[1]] == nil else { throw ExecError("Missing mixed root rows") }
        for index in 0..<outline.numberOfRows { try checkDragWriter(outline, row: index) }
        let edge = SidebarLayoutMetrics.edgeInset
        for (id, left, right) in [(tree.roots[1], edge, edge), (visible[0].id, 2 * edge, edge),
                                  (original[0], 3 * edge, 3 * edge)] {
            let row = outline.row(forItem: id)
            guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) else {
                throw ExecError("Missing session cell")
            }
            outline.layoutSubtreeIfNeeded()
            let frame = cell.convert(cell.bounds, to: outline)
            guard frame.minX == left, frame.maxX == outline.bounds.maxX - right,
                  outline.frameOfOutlineCell(atRow: row).maxX <= left else {
                throw ExecError("Unexpected sidebar inset: \(frame) in \(outline.bounds)")
            }
        }
        for id in original {
            let row = outline.row(forItem: id)
            guard let button = outline.rowView(atRow: row, makeIfNecessary: true)?.subviews.first(where: { $0 is NSButton }),
                  button.frame.minX == edge, button.frame.maxX < 3 * edge else {
                throw ExecError("Folder disclosure is outside its gutter")
            }
        }
        guard tree.move(original[0], into: nil, at: tree.roots.count, organizer: organizer, store: store),
              organizer.folders.last?.expanded == true else { throw ExecError("Lost expansion on move") }
        guard organizer.folders.map(\.id) == expected,
              organizer.membership == members else {
            throw ExecError("Moving a folder changed its contents")
        }
        organizer.setRootOrder(tree.roots)
        guard organizer.folders.map(\.id) == original else { throw ExecError("Reverse folder move failed") }
        guard let menu = find(SessionContextMenu.MenuView.self, in: list),
              case let .action("Create Folder with Session…", true, create)? = menu.items.first else {
            throw ExecError("Missing folder creation on a session")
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

        // The row is still drawn while collapsing even after it loses its index.
        guard let outgoing = outline.rowView(atRow: outline.row(forItem: first), makeIfNecessary: true),
              let cell = outgoing.view(atColumn: 0) as? NSView else { throw ExecError("Missing nested session") }
        let before = cell.frame
        outline.animator().collapseItem(target)
        outgoing.needsLayout = true
        outgoing.layoutSubtreeIfNeeded()
        guard outline.row(forItem: first) == -1, cell.frame.minX == before.minX, cell.frame.width == before.width else {
            throw ExecError("Collapsing a folder shifted the outgoing session: \(before) to \(cell.frame)")
        }
        outline.animator().expandItem(target)
        let restored = outline.row(forItem: target) + 1
        let ids = tree.items(in: target)
        guard outline.numberOfRows == visible.count + original.count,
              ids.indices.allSatisfy({ outline.item(atRow: restored + $0) as? UUID == ids[$0] }) else {
            throw ExecError("Reopening a folder failed to restore its sessions in order")
        }
        window.contentView = nil
        try await checkCrossFolderDrops()
        store.openSession(child.id)
        await store.waitForNavigation()
        guard store.currentSessionID == child.id else { throw ExecError("Unable to select child") }
        organizer.remove(target)
        guard organizer.membership[first] == nil, store.sessionList.count == 12 else { throw ExecError("Folder deletion lost sessions") }
        try await checkFolderDeletion(child: child.id)
        try await checkDeletionFocus()
    }

    // The following root can slide even if the children pop into place. Sample
    // the hosted session itself in an invisible, composited preview window.
    private func checkExpansionMotion() async throws {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        organizer.folders[0].expanded = false
        let host = NSHostingView(rootView: SessionSidebar(store: store, open: windows.openSession, delete: { _ in })
            .environment(organizer).environment(windows))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; organizer.reset() }
        host.layoutSubtreeIfNeeded()
        guard let list = find(FolderOutline.self, in: host) else { throw ExecError("Missing outline") }
        let folder = organizer.folders[0].id
        let header = list.row(forItem: folder)
        let last = header + organizer.membership.values.filter { $0 == folder }.count
        // Let the window finish its initial layout before animating a disclosure.
        try await Task.sleep(for: .milliseconds(380))
        withAnimation(.easeInOut(duration: 0.25)) { organizer.folders[0].expanded = true }
        var previous: CGFloat?
        for _ in 0..<18 {
            try await Task.sleep(for: .milliseconds(16))
            guard list.isItemExpanded(folder),
                  let cell = list.rowView(atRow: last, makeIfNecessary: false)?.view(atColumn: 0) as? NSView,
                  let layer = cell.layer?.presentation(), let outline = list.layer?.presentation() else { continue }
            let y = layer.convert(layer.bounds, to: outline).minY
            guard y >= list.rect(ofRow: header).maxY, y < list.rect(ofRow: last).minY, layer.opacity == 1 else { continue }
            if let previous, y > previous { return }
            previous = y
        }
        throw ExecError("Expanded sessions did not slide down beneath the heading")
    }

    private func checkSessionShortcuts(_ groups: [SidebarSessionGroup]) throws {
        defer { organizer.reset() }
        func tree() -> OutlineTree { organizer.outline(groups) }
        func check(_ ids: [UUID]) throws {
            let shortcuts = tree().shortcuts
            guard shortcuts.map({ $0.session.id }) == ids,
                  shortcuts.map(\.number) == ids.indices.map({ $0 + 1 }) else {
                throw ExecError("Shortcut order does not match standalone sessions")
            }
        }
        let loose = organizer.rootOrder.filter { tree().sessions[$0] != nil }
        guard loose.count == 2, tree().move(loose[1], into: nil, at: 0, organizer: organizer, store: store) else {
            throw ExecError("Missing standalone sessions for reorder")
        }
        try check([loose[1], loose[0]])
        organizer.move(loose[1], to: organizer.folders[0].id)
        try check([loose[0]])
        guard tree().move(first, into: nil, at: 0, organizer: organizer, store: store) else {
            throw ExecError("Cannot move session out of folder")
        }
        try check([first, loose[0]])
        for group in groups { organizer.move(group.id, to: nil) }
        try check(groups.prefix(9).map(\.id))
    }

    private func checkFolderDeletion(child: UUID) async throws {
        let folder = organizer.folders[0].id
        organizer.move(first, to: folder)
        let before = Set(store.sessionList.map(\.id))
        let members = Set(before.filter { organizer.membership[$0] == folder })
        let confirm = windows.confirmSessionDeletion
        defer { windows.confirmSessionDeletion = confirm }
        var warning: NSAlert?
        windows.confirmSessionDeletion = { alert, _ in warning = alert; return .alertSecondButtonReturn }
        await organizer.deleteFolderAndSessions(folder, windows: windows)
        guard let warning, warning.messageText == "Delete all sessions",
              warning.informativeText == "This will permanently stop and delete all sessions inside of this folder.",
              warning.buttons.map(\.title) == ["Delete", "Cancel"], warning.buttons[0].hasDestructiveAction,
              warning.buttons[1].keyEquivalent == "\r", Set(store.sessionList.map(\.id)) == before,
              organizer.membership[first] == folder else { throw ExecError("Invalid deletion warning or cancellation") }
        windows.confirmSessionDeletion = { _, _ in .alertFirstButtonReturn }
        await organizer.deleteFolderAndSessions(folder, windows: windows)
        guard !organizer.folders.contains(where: { $0.id == folder }),
              Set(store.sessionList.map(\.id)) == before.subtracting(members.union([child])) else {
            throw ExecError("Folder deletion did not remove exactly its session families")
        }
    }

    private func checkDeletionFocus() async throws {
        let tree = organizer.outline(SidebarSessionGroup.snapshot(store))
        let loose = tree.roots.filter { tree.sessions[$0] != nil }
        guard let folder = organizer.folders.first, !folder.expanded,
              let members = tree.children[folder.id], members.count >= 2, loose.count >= 3 else {
            throw ExecError("Missing deletion navigation fixture")
        }
        let empty = Folder(name: "Empty")
        organizer.save(empty)
        organizer.setRootOrder([loose[1], folder.id, empty.id, loose[0]] + loose.dropFirst(2))
        func delete(_ id: UUID, expecting next: UUID) async throws {
            store.deleteSession(id)
            await store.waitForNavigation()
            guard store.currentSessionID == next, !store.sessionList.contains(where: { $0.id == id }) else {
                throw ExecError("Deletion did not preserve sidebar focus order")
            }
        }
        store.openSession(loose[0])
        await store.waitForNavigation()
        try await delete(loose[2], expecting: loose[0]) // Unselected row.
        try await delete(loose[0], expecting: members[1]) // Skip the empty folder above.
        try await delete(members[1], expecting: members[0])
        store.openSession(loose[1])
        await store.waitForNavigation()
        try await delete(loose[1], expecting: members[0]) // No previous row.
    }

    private func checkCrossFolderDrops() async throws {
        func tree() -> OutlineTree {
            organizer.outline(SidebarSessionGroup.snapshot(store))
        }
        let before = tree()
        let source = before.roots.first { before.sessions[$0] != nil }!
        let folder = organizer.folders[0].id
        var expected = before.children[folder]!
        let drop = NSOutlineViewDropOnItemIndex
        expected.insert(source, at: 0)
        guard !before.move(source, into: folder, at: 1, organizer: organizer, store: store),
              tree().children == before.children,
              before.move(source, into: folder, at: drop, organizer: organizer, store: store) else {
            throw ExecError("Only drop-on should file a session")
        }
        await store.waitForNavigation()
        guard tree().children[folder] == expected, !tree().roots.contains(source) else {
            throw ExecError("Session did not land first in the folder")
        }
        let initial = tree()
        guard initial.move(source, into: folder, at: expected.count, organizer: organizer, store: store) else {
            throw ExecError("Unable to move to the end of a folder")
        }
        await store.waitForNavigation()
        guard tree().children[folder] == Array(expected.dropFirst()) + [source],
              tree().roots == initial.roots,
              tree().move(source, into: folder, at: 1, organizer: organizer, store: store) else {
            throw ExecError("Incorrect order after moving down in a folder")
        }
        await store.waitForNavigation()
        expected.swapAt(0, 1)
        guard tree().children[folder] == expected, tree().roots == initial.roots else {
            throw ExecError("Incorrect order after moving up in a folder")
        }
        let empty = Folder(name: "Empty")
        organizer.save(empty)
        // Drive the actual data-source callbacks with an isolated pasteboard.
        let sidebar = SessionSidebar(store: store, open: windows.openSession, delete: { _ in })
            .environment(organizer).environment(windows)
        let host = NSHostingView(rootView: sidebar)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        guard let list = find(FolderOutline.self, in: host),
              let data = list.dataSource as? NativeOutline.Coordinator else { throw ExecError("Missing native outline") }
        let drag = TestDrag(list)
        defer { drag.draggingPasteboard.releaseGlobally() }
        let prior = tree()
        let header = list.row(forItem: folder)
        let heading = list.rect(ofRow: header)
        guard let writer = data.outlineView(list, pasteboardWriterForItem: source),
              drag.draggingPasteboard.writeObjects([writer]),
              data.outlineView(list, validateDrop: drag, proposedItem: folder, proposedChildIndex: drop) == .move,
              list.feedback == .folder(heading),
              data.outlineView(list, validateDrop: drag, proposedItem: expected.last, proposedChildIndex: drop) == .move,
              case .insertion = list.feedback,
              data.outlineView(list, validateDrop: drag, proposedItem: folder, proposedChildIndex: 1) == .move,
              case .insertion(let inner) = list.feedback,
              inner.midY == list.rect(ofRow: header + 2).minY,
              data.outlineView(list, validateDrop: drag, proposedItem: folder, proposedChildIndex: expected.count) == .move,
              case .insertion(let last) = list.feedback, last.width == inner.width,
              data.outlineView(list, validateDrop: drag, proposedItem: nil, proposedChildIndex: 0) == .move,
              case .insertion(let top) = list.feedback, list.visibleRect.contains(top), list.bounds.contains(top),
              data.outlineView(list, validateDrop: drag, proposedItem: nil, proposedChildIndex: 1) == .move,
              case .insertion(let middle) = list.feedback, middle.minX == top.minX, middle.width == top.width,
              inner.minX > middle.minX, inner.maxX == middle.maxX,
              data.outlineView(list, validateDrop: drag, proposedItem: empty.id, proposedChildIndex: drop) == .move,
              list.feedback == .folder(list.rect(ofRow: list.row(forItem: empty.id))),
              tree().roots == prior.roots, tree().children == prior.children else {
            throw ExecError("Incorrect insertion geometry or premature row movement")
        }
        guard data.outlineView(list, acceptDrop: drag, item: empty.id, childIndex: drop),
              list.feedback == nil, tree().children[empty.id] == [source], tree().folders[empty.id]?.expanded == false else {
            throw ExecError("Failed to file session in empty folder")
        }
        host.layoutSubtreeIfNeeded()
        guard !list.isItemExpanded(empty.id), list.row(forItem: source) == -1 else {
            throw ExecError("A drop opened a collapsed folder")
        }
        guard tree().move(source, into: nil, at: 1, organizer: organizer, store: store),
              tree().roots[1] == source, organizer.membership[source] == nil,
              !tree().move(folder, into: empty.id, at: 0, organizer: organizer, store: store) else {
            throw ExecError("Invalid root order or nested folder")
        }
        organizer.remove(empty.id)
    }

    private func checkDragWriter(_ list: NSOutlineView, row: Int) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let rect = list.rect(ofRow: row)
        guard rect.height > 20, list.canDragRows(with: [row], at: NSPoint(x: rect.midX, y: rect.midY)),
              let item = list.item(atRow: row) as? UUID,
              let writer = list.dataSource?.outlineView?(list, pasteboardWriterForItem: item),
              board.writeObjects([writer]), board.string(forType: NativeOutline.Coordinator.type) == item.uuidString else {
            throw ExecError("Missing native drag payload at Outline row \(row)")
        }
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let result = find(type, in: child) { return result } }
        return nil
    }
}

@MainActor private final class TestDrag: NSObject, NSDraggingInfo {
    let source: NSOutlineView
    init(_ view: NSOutlineView) { source = view }
    var draggingSource: Any? { source }
    var draggingDestinationWindow: NSWindow? { source.window }
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint = .zero
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    let draggingSequenceNumber = 1
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey : Any] = [:], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
