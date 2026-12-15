import SwiftUI

// Sessions have no disclosure button. Reclaim its gutter for the whole hosted
// row (including selection), leaving just a small indent for folder contents.
private final class SessionRowView: NSTableRowView {
    weak var outline: NSOutlineView?

    override func layout() {
        super.layout()
        guard let outline, let cell = view(atColumn: 0) as? NSView else { return }
        let row = outline.row(for: self)
        guard row >= 0 else { return }
        let frame = cell.frame
        let leading = bounds.maxX - frame.maxX + (outline.level(forRow: row) > 0 ? 6 : 0)
        guard leading != frame.minX, frame.maxX > leading else { return }
        cell.frame = NSRect(x: leading, y: frame.minY, width: frame.maxX - leading, height: frame.height)
    }
}

/// One AppKit drag destination handles both insertion lines and drop-on-folder
/// highlights. The cells still host the application's SwiftUI session families.
struct NativeOutline: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tree: OutlineTree
    let organizer: Organizer
    let store: ChatLibrary
    let selected: UUID?
    let content: (UUID) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let outline = NSOutlineView(frame: scroll.bounds)
        outline.style = .sourceList
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.indentationPerLevel = 14
        outline.usesAutomaticRowHeights = true
        outline.rowHeight = 42
        outline.focusRingType = .none
        outline.verticalMotionCanBeginDrag = true
        // Native insertion lines and drop-on highlights, without opening a gap
        // or shifting any rows until AppKit accepts the drop.
        outline.draggingDestinationFeedbackStyle = .regular
        outline.allowsEmptySelection = true
        let column = NSTableColumn(identifier: .init("session"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.autoresizingMask = [.width]
        outline.registerForDraggedTypes([Coordinator.type])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
        outline.delegate = context.coordinator
        outline.dataSource = context.coordinator
        scroll.documentView = outline
        scroll.contentInsets.bottom = 52
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let outline = scroll.documentView as? NSOutlineView else { return }
        context.coordinator.update(self, in: outline)
    }

    @MainActor final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        static let type = NSPasteboard.PasteboardType("local.exec.folder-preview.outline-item")
        private var owner: NativeOutline
        private var objects: [UUID: NSUUID] = [:]
        private var syncing = false
        private var loaded = false
        private var dragging = false

        init(_ owner: NativeOutline) { self.owner = owner }

        private func object(_ id: UUID) -> NSUUID {
            if let existing = objects[id] { return existing }
            let item = id as NSUUID
            objects[id] = item
            return item
        }

        func update(_ next: NativeOutline, in outline: NSOutlineView) {
            let previous = owner.tree
            let reveal = owner.selected != next.selected
            owner = next
            syncing = true
            defer { syncing = false }
            let animate = loaded && !next.reduceMotion
            NSAnimationContext.runAnimationGroup { context in
                context.duration = animate ? 0.25 : 0
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                if !loaded {
                    outline.reloadData()
                    loaded = true
                } else if previous.roots != next.tree.roots || previous.children != next.tree.children {
                    updateRows(in: outline, from: previous, to: next.tree)
                }
                for (id, folder) in next.tree.folders {
                    let item = object(id)
                    guard outline.isItemExpanded(item) != folder.expanded else { continue }
                    let target = animate ? outline.animator() : outline
                    if folder.expanded { target.expandItem(item) } else { target.collapseItem(item) }
                }
            }
            outline.enumerateAvailableRowViews { _, row in
                guard let id = outline.item(atRow: row) as? UUID,
                      let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSHostingView<AnyView> else { return }
                cell.rootView = next.content(id)
            }
            if reveal, let id = next.selected {
                let row = outline.row(forItem: object(id))
                if row >= 0 { outline.scrollRowToVisible(row) }
            }
        }

        // A visible move keeps the native row alive. For collapsed parents only
        // the visible end of the move is inserted/removed; hidden rows aren't loaded.
        private func updateRows(in outline: NSOutlineView, from old: OutlineTree, to new: OutlineTree) {
            typealias Change = (id: UUID, parent: NSUUID?, index: Int)
            var removed: [Change] = [], inserted: [Change] = []
            func diff(_ parent: UUID?) {
                let item = parent.map(object)
                for change in new.items(in: parent).difference(from: old.items(in: parent)) {
                    switch change {
                    case let .remove(index, id, _): removed.append((id, item, index))
                    case let .insert(index, id, _): inserted.append((id, item, index))
                    }
                }
            }
            diff(nil)
            for id in old.folders.keys where new.folders[id] != nil && outline.isItemExpanded(object(id)) {
                diff(id)
            }
            guard !removed.isEmpty || !inserted.isEmpty else { return }
            outline.beginUpdates()
            if removed.count == 1, inserted.count == 1, removed[0].id == inserted[0].id {
                let from = removed[0], to = inserted[0]
                outline.moveItem(at: from.index, inParent: from.parent, to: to.index, inParent: to.parent)
            } else {
                // CollectionDifference supplies descending removals, then ascending insertions.
                for entry in removed { outline.removeItems(at: [entry.index], inParent: entry.parent, withAnimation: .effectFade) }
                for entry in inserted { outline.insertItems(at: [entry.index], inParent: entry.parent, withAnimation: .effectFade) }
            }
            outline.endUpdates()
        }

        func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            owner.tree.items(in: item as? UUID).count
        }

        func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            object(owner.tree.items(in: item as? UUID)[index])
        }

        func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let id = item as? UUID else { return false }
            return owner.tree.folders[id] != nil
        }

        func outlineView(_ view: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            guard !view.isExpandable(item) else { return nil }
            let row = SessionRowView()
            row.outline = view
            return row
        }

        func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
            guard let id = item as? UUID else { return nil }
            return NSHostingView(rootView: owner.content(id))
        }

        func outlineView(_ view: NSOutlineView, selectionIndexesForProposedSelection proposedSelectionIndexes: IndexSet) -> IndexSet { [] }

        func outlineView(_ view: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItems items: [Any]) {
            dragging = true
        }

        func outlineView(_ view: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            dragging = false
        }

        func outlineView(_ view: NSOutlineView, shouldExpandItem item: Any) -> Bool {
            // Do not spring open a collapsed destination while hovering over it.
            !dragging
        }

        func outlineViewItemDidExpand(_ notification: Notification) { expanded(true, notification) }
        func outlineViewItemDidCollapse(_ notification: Notification) { expanded(false, notification) }
        private func expanded(_ expanded: Bool, _ notification: Notification) {
            guard !syncing, let id = notification.userInfo?["NSObject"] as? UUID,
                  let index = owner.organizer.folders.firstIndex(where: { $0.id == id }) else { return }
            owner.organizer.folders[index].expanded = expanded
        }

        func outlineView(_ view: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let id = item as? UUID, owner.store.canReorderSessions else { return nil }
            let writer = NSPasteboardItem()
            writer.setString(id.uuidString, forType: Self.type)
            return writer
        }

        private func source(_ info: NSDraggingInfo, in view: NSOutlineView) -> UUID? {
            guard info.draggingSource as? NSOutlineView === view, owner.store.canReorderSessions,
                  let value = info.draggingPasteboard.string(forType: Self.type) else { return nil }
            return UUID(uuidString: value)
        }

        func outlineView(_ view: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
            guard let source = source(info, in: view) else { return [] }
            let tree = owner.tree
            // Preserve AppKit's drop-on proposal for a session over a folder.
            // In particular, do not switch to gap feedback near its edges.
            guard let target = item as? UUID else { return index >= 0 ? .move : [] }
            if tree.folders[target] != nil && tree.sessions[source] != nil { return .move }

            // A folder cannot nest and a session cannot own another session.
            // Retarget those proposals to a line, not a row highlight.
            let point = view.convert(info.draggingLocation, from: nil)
            let row = view.row(forItem: item)
            guard row >= 0 else { return [] }
            let below = point.y >= view.rect(ofRow: row).midY
            let parent = view.parent(forItem: item) as? UUID
            if tree.folders[source] != nil {
                guard let position = tree.roots.firstIndex(of: parent ?? target) else { return [] }
                view.setDropItem(nil, dropChildIndex: position + (below || parent != nil || index >= 0 ? 1 : 0))
            } else {
                guard let position = tree.items(in: parent).firstIndex(of: target) else { return [] }
                view.setDropItem(parent.map(object), dropChildIndex: position + (below ? 1 : 0))
            }
            return .move
        }

        func outlineView(_ view: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
            guard let source = source(info, in: view) else { return false }
            return owner.tree.move(source, into: item as? UUID, at: index, organizer: owner.organizer, store: owner.store)
        }
    }
}
