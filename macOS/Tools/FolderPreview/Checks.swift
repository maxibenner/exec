import SwiftUI

struct FolderFooterProbe: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}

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
        try await checkExpansionMotion()
        try await checkIndentMotion(width: 264, wraps: true)
        try await checkIndentMotion(width: 320, wraps: false)
        let target = organizer.folders[1].id
        organizer.move(first, to: target)
        await store.waitForNavigation()
        organizer.reveal(first)
        let tree = store.sidebarTree
        let visible = tree.sessions.values.filter { group in
            guard let id = organizer.membership[group.id] else { return true }
            return tree.folders[id]?.expanded == true
        }
        guard tree.sessions[first]?.children == [child], tree.children[target]?.first == first else {
            throw ExecError("Broken grouping")
        }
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
        guard let outline = list as? NSOutlineView,
              outline.numberOfRows == visible.count + original.count,
              tree.folders[tree.roots[1]] == nil else { throw ExecError("Missing mixed root rows") }
        for index in 0..<outline.numberOfRows { try checkDragWriter(outline, row: index) }
        let edge = SidebarLayoutMetrics.edgeInset
        for (id, left, right) in [(tree.roots[1], edge, edge), (first, 4 * edge, edge),
                                  (original[0], 3 * edge, 5 * edge)] {
            let row = outline.row(forItem: id)
            guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) else {
                throw ExecError("Missing session cell")
            }
            outline.layoutSubtreeIfNeeded()
            guard let content = find(NSHostingView<AnyView>.self, in: cell) else { throw ExecError("Missing hosted row") }
            #if BLUE_SELECTION_PREVIEW
            guard outline.frameOfCell(atColumn: 0, row: row) == cell.convert(cell.bounds, to: outline) else {
                throw ExecError("Native drag frame differs from the displayed cell")
            }
            #endif
            let frame = content.convert(content.bounds, to: outline)
            guard frame.minX == left, frame.maxX == outline.bounds.maxX - right else {
                throw ExecError("Unexpected sidebar inset: \(frame) in \(outline.bounds)")
            }
        }
        for id in original {
            let row = outline.row(forItem: id)
            guard let button = outline.rowView(atRow: row, makeIfNecessary: true)?.subviews.first(where: { $0 is NSButton }),
                  button.frame.minX >= outline.bounds.maxX - 5 * edge,
                  button.frame.maxX == outline.bounds.maxX - 3 * edge,
                  outline.frameOfOutlineCell(atRow: row).minX == button.frame.minX else {
                throw ExecError("Folder disclosure is outside its gutter")
            }
        }
        guard let menu = find(SessionContextMenu.MenuView.self, in: list),
              case let .action("Create Folder with Session…", true, create)? = menu.items.first else {
            throw ExecError("Missing folder creation on a session")
        }
        create()
        guard let draft = organizer.editing, let root = draft.session, visible.contains(where: { $0.id == root }),
              draft.folder.name.isEmpty, draft.folder.tint == .auto, organizer.membership == members else {
            throw ExecError("Opening the editor must capture the clicked root without moving it")
        }
        organizer.editing = nil
        organizer.newFolder()
        guard organizer.editing?.session == nil, organizer.membership == members else {
            throw ExecError("Background creation inherited a cancelled session")
        }
        organizer.editing = nil
        // The row is still drawn while collapsing even after it loses its index.
        guard let outgoing = outline.rowView(atRow: outline.row(forItem: first), makeIfNecessary: true),
              let container = outgoing.view(atColumn: 0) as? NSView,
              let cell = find(NSHostingView<AnyView>.self, in: container) else { throw ExecError("Missing nested session") }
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
        await store.waitForNavigation()
        guard organizer.membership[first] == nil, store.sessionList.count == 12 else { throw ExecError("Folder deletion lost sessions") }
        try await checkFolderDeletion(child: child.id)

    }

    // The following root can slide even if the children pop into place. Sample
    // the hosted session itself in an invisible, composited preview window.
    private func checkExpansionMotion() async throws {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        organizer.setExpanded(false, for: organizer.folders[0].id)
        let host = NSHostingView(rootView: SessionSidebar(store: store, open: windows.openSession, delete: { _ in })
            .environment(organizer).environment(windows))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        guard let list = find(NSOutlineView.self, in: host) else { throw ExecError("Missing outline") }
        let folder = organizer.folders[0].id
        let header = list.row(forItem: folder)
        let last = header + organizer.membership.values.filter { $0 == folder }.count
        // Let the window finish its initial layout before animating a disclosure.
        try await Task.sleep(for: .milliseconds(380))
        withAnimation(.easeInOut(duration: 0.25)) { organizer.setExpanded(true, for: folder) }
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

    private func checkIndentMotion(width: CGFloat, wraps: Bool) async throws {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let host = NSHostingView(rootView: SessionSidebar(store: store, open: windows.openSession, delete: { _ in })
            .environment(organizer).environment(windows))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        guard let list = find(NSOutlineView.self, in: host) else { throw ExecError("Missing outline") }
        let folder = organizer.folders[0].id
        let session = first
        try await Task.sleep(for: .milliseconds(350))
        // Both widths exercise the shortcut; only the narrow layout also wraps.
        let sourceRow = list.row(forItem: session)
        let tall = list.rect(ofRow: sourceRow).height
        guard let source = list.view(atColumn: 0, row: sourceRow, makeIfNecessary: false),
              let marker = find(FolderFooterProbe.Marker.self, in: source) else {
            throw ExecError("Missing initial workspace position")
        }
        let expectedX = marker.convert(marker.bounds, to: list).minX
        var short: CGFloat = 0
        for nested in [false, true] {
            let sourceHeight = list.rect(ofRow: list.row(forItem: session)).height
            guard organizer.move(session, to: nested ? folder : nil, at: nested ? nil : 0) else {
                throw ExecError("Could not change session depth")
            }
            // Drag tracking can request another measurement after the drop
            // changes membership but before the outline consumes the new tree.
            let measured = list.delegate?.outlineView?(list, heightOfRowByItem: session as NSUUID)
            guard measured == sourceHeight else { throw ExecError("Premature height change during drop") }
            var samples: [CGFloat] = []
            var heights: [CGFloat] = []
            var positions: [CGFloat] = []
            for _ in 0..<24 {
                try await Task.sleep(for: .milliseconds(16))
                let row = list.row(forItem: session)
                guard row >= 0, let cell = list.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
                if let layer = cell.layer?.presentation(), let outline = list.layer?.presentation() {
                    positions.append(layer.convert(layer.bounds, to: outline).minY)
                }
                guard let footer = find(FolderFooterProbe.Marker.self, in: cell),
                      let layer = footer.layer?.presentation(), let host = cell.layer?.presentation() else {
                    throw ExecError("Missing metadata during folder move")
                }
                let rect = layer.convert(layer.bounds, to: host)
                let gap = cell.isFlipped ? host.bounds.maxY - rect.maxY : rect.minY
                // Measure the workspace itself, inside the 5 pt footer padding.
                guard let outline = list.layer?.presentation() else { throw ExecError("Missing outline layer") }
                let workspaceX = layer.convert(layer.bounds, to: outline).minX
                guard let content = find(NSHostingView<AnyView>.self, in: cell)?.layer?.presentation() else {
                    throw ExecError("Missing hosted row during move")
                }
                let contentFrame = content.convert(content.bounds, to: outline)
                guard abs(workspaceX - expectedX) <= 1 else {
                    throw ExecError("Shortcut shifted workspace: \(workspaceX), expected \(expectedX), width \(width), nested \(nested), frame \(contentFrame)")
                }
                guard abs(gap - (4 + 5)) <= 1 else {
                    throw ExecError("Metadata gap during folder move: \(gap), cell \(cell.frame), footer \(rect)")
                }
                samples.append(contentFrame.minX)
                heights.append(contentFrame.height + SidebarLayoutMetrics.rowGap)
            }
            if !nested { short = heights.last ?? tall }
            let intermediate = Set(heights.filter { $0 > short && $0 < tall })
            let validHeight = wraps ? short < tall && intermediate.count >= 2 : short == tall
            guard validHeight, heights.last == (nested ? tall : short),
                  Set(positions.map { $0.rounded() }).count >= 4 else {
                throw ExecError("Expected height and vertical motion during title reflow: \(heights), \(positions)")
            }
            guard samples.last == (nested ? 32 : 8), samples.filter({ $0 > 8 && $0 < 32 }).count >= 2 else {
                throw ExecError("Expected animated indentation, got \(samples)")
            }
            for (x, height) in zip(samples, heights) {
                let expected = short + (tall - short) * (x - SidebarLayoutMetrics.edgeInset) / SidebarLayoutMetrics.folderIndent
                guard abs(height - expected) <= 1 else {
                    throw ExecError("Height out of sync with indentation: \(x), \(height), expected \(expected)")
                }
            }
            await store.waitForNavigation()
        }
    }

    private func checkFolderDeletion(child: UUID) async throws {
        let folder = organizer.folders[0].id
        organizer.move(first, to: folder)
        await store.waitForNavigation()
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
        guard !organizer.move(source, to: folder, at: 1),
              tree().children == before.children,
              organizer.move(source, to: folder, at: nil) else {
            throw ExecError("Only drop-on should file a session")
        }
        await store.waitForNavigation()
        guard tree().children[folder] == expected, !tree().roots.contains(source) else {
            throw ExecError("Session did not land first in the folder")
        }
        let initial = tree()
        guard organizer.move(source, to: folder, at: expected.count) else {
            throw ExecError("Unable to move to the end of a folder")
        }
        await store.waitForNavigation()
        guard tree().children[folder] == Array(expected.dropFirst()) + [source],
              tree().roots == initial.roots,
              organizer.move(source, to: folder, at: 1) else {
            throw ExecError("Incorrect order after moving down in a folder")
        }
        await store.waitForNavigation()
        expected.swapAt(0, 1)
        guard tree().children[folder] == expected, tree().roots == initial.roots else {
            throw ExecError("Incorrect order after moving up in a folder")
        }
        let empty = Folder(name: "Empty")
        organizer.save(empty)
        await store.waitForNavigation()
        // Drive the actual data-source callbacks with an isolated pasteboard.
        let sidebar = SessionSidebar(store: store, open: windows.openSession, delete: { _ in })
            .environment(organizer).environment(windows)
        let host = NSHostingView(rootView: sidebar)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        guard let list = find(NSOutlineView.self, in: host),
              let data = list.dataSource as? NativeOutline.Coordinator else { throw ExecError("Missing native outline") }
        let drag = TestDrag(list)
        defer { drag.draggingPasteboard.releaseGlobally() }
        let prior = tree()
        let header = list.row(forItem: folder)
        // AppKit draws insertion feedback. Verify the proposed operations and model instead.
        let rect = list.rect(ofRow: header)
        drag.draggingLocation = list.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        guard let rootWriter = data.outlineView(list, pasteboardWriterForItem: folder),
              drag.draggingPasteboard.writeObjects([rootWriter]),
              data.outlineView(list, validateDrop: drag, proposedItem: nil, proposedChildIndex: header) == [],
              data.outlineView(list, validateDrop: drag, proposedItem: nil, proposedChildIndex: header + 1) == [] else { throw ExecError("Unchanged root order showed an insertion line") }
        drag.draggingPasteboard.clearContents()
        guard let writer = data.outlineView(list, pasteboardWriterForItem: source),
              drag.draggingPasteboard.writeObjects([writer]),
              data.outlineView(list, validateDrop: drag, proposedItem: folder, proposedChildIndex: drop) == .move,
              data.outlineView(list, validateDrop: drag, proposedItem: expected.last, proposedChildIndex: drop) == .move,
              data.outlineView(list, validateDrop: drag, proposedItem: folder, proposedChildIndex: 1) == [],
              data.outlineView(list, validateDrop: drag, proposedItem: folder, proposedChildIndex: 2) == [],
              data.outlineView(list, validateDrop: drag, proposedItem: folder, proposedChildIndex: 0) == .move,
              data.outlineView(list, validateDrop: drag, proposedItem: folder, proposedChildIndex: expected.count) == .move,
              data.outlineView(list, validateDrop: drag, proposedItem: nil, proposedChildIndex: 0) == .move,
              data.outlineView(list, validateDrop: drag, proposedItem: nil, proposedChildIndex: 1) == .move,
              data.outlineView(list, validateDrop: drag, proposedItem: empty.id, proposedChildIndex: drop) == .move,
              tree().roots == prior.roots, tree().children == prior.children else {
            throw ExecError("Incorrect drop validation or premature row movement")
        }
        guard data.outlineView(list, acceptDrop: drag, item: empty.id, childIndex: drop),
              tree().children[empty.id] == [source], tree().folders[empty.id]?.expanded == false else {
            throw ExecError("Failed to file session in empty folder")
        }
        await store.waitForNavigation()
        host.layoutSubtreeIfNeeded()
        guard !list.isItemExpanded(empty.id), list.row(forItem: source) == -1 else {
            throw ExecError("A drop opened a collapsed folder")
        }
        guard organizer.move(source, to: nil, at: 1),
              tree().roots[1] == source, organizer.membership[source] == nil,
              !organizer.move(folder, to: empty.id, at: 0) else {
            throw ExecError("Invalid root order or nested folder")
        }
        await store.waitForNavigation()
        organizer.remove(empty.id)
        await store.waitForNavigation()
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
