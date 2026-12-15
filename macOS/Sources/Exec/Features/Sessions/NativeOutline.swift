import SwiftUI

// Align the folder icon and disclosure with the session title and date.
private let headingInset = 3 * SidebarLayoutMetrics.edgeInset
// The first row reserves a slot for the 8-point marker and a point on each side.
private let markerSpace: CGFloat = 10

private final class SidebarRowView: NSTableRowView {
    // A collapsing row loses its outline index before its animation finishes.
    // Keep its layout on the row, including while AppKit lays it out off-list.
    enum Kind {
        case heading, standalone, nested

        func contentRect(in bounds: NSRect) -> NSRect {
            let edge = SidebarLayoutMetrics.edgeInset
            let right = self == .heading ? headingInset + 2 * edge : edge
            let left: CGFloat = switch self {
            case .heading: headingInset
            case .standalone: edge
            case .nested: 2 * edge
            }
            return NSRect(x: left, y: 0, width: bounds.width - left - right, height: bounds.height)
                .insetBy(dx: 0, dy: SidebarLayoutMetrics.rowGap / 2)
        }
    }

    var kind = Kind.standalone {
        didSet { if kind != oldValue { needsLayout = true } }
    }

    var first = false {
        didSet { if first != oldValue { needsLayout = true } }
    }

    override func layout() {
        super.layout()
        guard let cell = view(atColumn: 0) as? NSView else { return }
        // Keep the disclosure in its gutter even after moving rows.
        if kind == .heading, let button = subviews.first(where: { $0 is NSButton }) {
            let x = bounds.maxX - headingInset - button.frame.width
            if button.frame.minX != x { button.frame.origin.x = x }
        }
        var frame = kind.contentRect(in: bounds)
        if first {
            frame.size.height -= markerSpace
            if isFlipped { frame.origin.y += markerSpace }
        }
        if !frame.isEmpty, cell.frame != frame { cell.frame = frame }
    }
}

// Use the same marker for every slot, including the first and last rows.
final class FolderOutline: NSOutlineView {
    enum Feedback: Equatable { case insertion(NSRect), folder(NSRect) }
    var dropTarget: FolderDropTarget?
    var feedback: Feedback? {
        didSet {
            guard feedback != oldValue else { return }
            if case .folder(let rect) = oldValue { setFolderHighlight(false, in: rect) }
            if case .folder(let rect) = feedback { setFolderHighlight(true, in: rect) }
            needsDisplay = true
        }
    }

    private func setFolderHighlight(_ highlighted: Bool, in rect: NSRect) {
        let row = row(at: NSPoint(x: rect.midX, y: rect.midY))
        if !highlighted { dropTarget?.id = nil }
        guard row >= 0 else { return }
        if highlighted { dropTarget?.id = item(atRow: row) as? UUID }
        let button = rowView(atRow: row, makeIfNecessary: false)?.subviews.first { $0 is NSButton } as? NSButton
        button?.contentTintColor = highlighted ? .white : nil
    }

    override func setFrameSize(_ size: NSSize) {
        let resized = size.width != frame.width
        super.setFrameSize(size)
        guard resized else { return }
        // AppKit can resize the outline while asking for row heights. Wait until
        // that pass completes and discard superseded widths during live resize.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.frame.width == size.width, self.numberOfRows > 0 else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                self.noteHeightOfRows(withIndexesChanged: IndexSet(0..<self.numberOfRows))
            }
        }
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        var frame = super.frameOfOutlineCell(atRow: row)
        guard !frame.isEmpty else { return frame }
        frame.origin.x = bounds.maxX - headingInset - frame.width
        if row == 0 {
            frame.origin.y += markerSpace
            frame.size.height -= markerSpace
        }
        return frame
    }

    func insertion(before row: Int, nested: Bool = false) -> Feedback {
        let edge = SidebarLayoutMetrics.edgeInset
        let left = nested ? 2 * edge : edge
        let y = row < numberOfRows ? rect(ofRow: row).minY : rect(ofRow: numberOfRows - 1).maxY
        let top = row == 0 ? y + (markerSpace - 8) / 2 : min(y - 4, bounds.maxY - 9)
        return .insertion(NSRect(x: left, y: top, width: bounds.width - left - edge, height: 8))
    }

    override func drawBackground(inClipRect clipRect: NSRect) {
        super.drawBackground(inClipRect: clipRect)
        let accent = NSColor.controlAccentColor
        switch feedback {
        case .insertion(let marker):
            let dot = NSRect(origin: marker.origin, size: NSSize(width: marker.height, height: marker.height))
            accent.setFill()
            NSBezierPath(ovalIn: dot).fill()
            NSRect(x: dot.midX, y: dot.midY - 1, width: marker.maxX - dot.midX, height: 2).fill()
        case .folder(let frame):
            accent.setFill()
            let highlight = frame.insetBy(dx: SidebarLayoutMetrics.edgeInset, dy: SidebarLayoutMetrics.rowGap / 2)
            NSBezierPath(roundedRect: highlight, xRadius: 8, yRadius: 8).fill()
        case nil: break
        }
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        feedback = nil
        super.draggingExited(sender)
    }
}

struct NativeOutline: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tree: OutlineTree
    let organizer: Organizer
    let store: ChatLibrary
    let selected: UUID?
    let dropTarget: FolderDropTarget
    let content: (UUID) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let outline = FolderOutline(frame: scroll.bounds)
        outline.dropTarget = dropTarget
        outline.style = .sourceList
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.indentationPerLevel = 14
        outline.usesAutomaticRowHeights = false
        outline.rowHeight = 54
        outline.focusRingType = .none
        outline.verticalMotionCanBeginDrag = true
        // Never shift rows until AppKit accepts the drop.
        outline.draggingDestinationFeedbackStyle = .none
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
        static let type = NSPasteboard.PasteboardType("local.exec.sidebar.outline-item")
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
            var changedHeights = IndexSet()
            if loaded, previous.roots.first != next.tree.roots.first {
                // AppKit caches heights by item, including offscreen rows.
                for id in [previous.roots.first, next.tree.roots.first].compactMap({ $0 }) {
                    let row = outline.row(forItem: object(id))
                    if row >= 0 { changedHeights.insert(row) }
                }
            }
            loaded = true
            outline.enumerateAvailableRowViews { rowView, row in
                guard row >= 0, let id = outline.item(atRow: row) as? UUID,
                      let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSHostingView<AnyView> else { return }
                // A move into or out of a folder can retain the same row view.
                if let rowView = rowView as? SidebarRowView {
                    let kind = self.kind(for: id)
                    let old = previous.sessions[id], new = next.tree.sessions[id]
                    if rowView.kind != kind || old?.session.title != new?.session.title || old?.children.count != new?.children.count {
                        changedHeights.insert(row)
                    }
                    rowView.kind = kind
                    rowView.first = row == 0
                }
                cell.rootView = next.content(id)
            }
            if !changedHeights.isEmpty { outline.noteHeightOfRows(withIndexesChanged: changedHeights) }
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
            return owner.tree.items(in: item as? UUID).count
        }

        func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            object(owner.tree.items(in: item as? UUID)[index])
        }

        func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let id = item as? UUID else { return false }
            return owner.tree.folders[id] != nil
        }

        private func kind(for id: UUID) -> SidebarRowView.Kind {
            if owner.tree.folders[id] != nil { return .heading }
            return owner.organizer.membership[id] == nil ? .standalone : .nested
        }

        // Automatic height corrections during expansion cancel the child slide.
        // Measure the real session (including wrapped titles and subagents)
        // at its final width before AppKit starts the native animation.
        func outlineView(_ view: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let id = item as? UUID else { return -1 }
            let width = kind(for: id).contentRect(in: view.bounds).width
            guard width > 0 else { return -1 }
            let cell = NSHostingView(rootView: owner.content(id).frame(width: width))
            let top = id == owner.tree.roots.first ? markerSpace : 0
            return cell.fittingSize.height + SidebarLayoutMetrics.rowGap + top
        }

        func outlineView(_ view: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            guard let id = item as? UUID else { return nil }
            let row = SidebarRowView()
            row.kind = kind(for: id)
            row.first = id == owner.tree.roots.first
            return row
        }

        func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
            guard let id = item as? UUID else { return nil }
            return NSHostingView(rootView: owner.content(id))
        }

        func outlineView(_ view: NSOutlineView, selectionIndexesForProposedSelection proposedSelectionIndexes: IndexSet) -> IndexSet { [] }

        func outlineView(_ view: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItems items: [Any]) {
            dragging = true
            // Use just the hosted cell, not a second, wider AppKit card behind it.
            guard let item = items.first, let id = item as? UUID, owner.tree.sessions[id] != nil else { return }
            let row = view.row(forItem: item)
            guard row >= 0, let cell = view.view(atColumn: 0, row: row, makeIfNecessary: false),
                  let bitmap = cell.bitmapImageRepForCachingDisplay(in: cell.bounds) else { return }
            cell.cacheDisplay(in: cell.bounds, to: bitmap)
            let content = NSImage(size: cell.bounds.size)
            content.addRepresentation(bitmap)
            let image = NSImage(size: content.size, flipped: false) { rect in
                NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).addClip()
                NSColor.controlBackgroundColor.setFill()
                rect.fill()
                content.draw(in: rect)
                return true
            }
            let frame = cell.convert(cell.bounds, to: view)
            session.enumerateDraggingItems(for: view, classes: [NSPasteboardItem.self]) { drag, _, _ in
                drag.setDraggingFrame(frame, contents: image)
            }
        }

        func outlineView(_ view: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            dragging = false
            (view as? FolderOutline)?.feedback = nil
        }

        func outlineView(_ view: NSOutlineView, shouldExpandItem item: Any) -> Bool {
            // Do not spring open a collapsed destination while hovering over it.
            !dragging
        }

        func outlineViewItemDidExpand(_ notification: Notification) { expanded(true, notification) }
        func outlineViewItemDidCollapse(_ notification: Notification) { expanded(false, notification) }
        private func expanded(_ expanded: Bool, _ notification: Notification) {
            guard !syncing, let id = notification.userInfo?["NSObject"] as? UUID else { return }
            owner.organizer.setExpanded(expanded, for: id)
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
            guard let outline = view as? FolderOutline else { return [] }
            var feedback: FolderOutline.Feedback?
            defer { outline.feedback = feedback }
            guard let source = source(info, in: view) else { return [] }
            let tree = owner.tree
            func rootLine(_ slot: Int) -> NSDragOperation {
                guard (0...tree.roots.count).contains(slot) else { return [] }
                // The slots on either side of the source produce the same order.
                if let from = tree.roots.firstIndex(of: source), slot == from || slot == from + 1 { return [] }
                let row = slot == tree.roots.count ? view.numberOfRows : view.row(forItem: object(tree.roots[slot]))
                guard row >= 0 else { return [] }
                if item != nil { view.setDropItem(nil, dropChildIndex: slot) }
                feedback = outline.insertion(before: row)
                return .move
            }
            guard let target = item as? UUID else { return rootLine(index) }

            let parent = view.parent(forItem: item) as? UUID
            let root = parent ?? target
            let header = object(root)
            let row = view.row(forItem: header)
            guard row >= 0, let position = tree.roots.firstIndex(of: root) else { return [] }
            var rect = view.rect(ofRow: row)
            if row == 0 { rect = rect.divided(atDistance: markerSpace, from: .minYEdge).remainder }
            let count = view.isItemExpanded(header) ? view.numberOfChildren(ofItem: header) : 0
            let point = view.convert(info.draggingLocation, from: nil)
            if row == 0, point.y < rect.minY { return rootLine(0) }

            // Only a member of this folder can insert between its sessions.
            // AppKit proposes either a gap or the session under the pointer.
            if let members = tree.children[root], let from = members.firstIndex(of: source), count > 0,
               parent != nil || index >= 0 {
                var slot = index
                if let child = members.firstIndex(of: target) {
                    let childRect = view.rect(ofRow: row + 1 + child)
                    slot = child + (point.y >= childRect.midY ? 1 : 0)
                }
                guard (0...count).contains(slot), slot != from, slot != from + 1 else { return [] }
                if parent != nil { view.setDropItem(header, dropChildIndex: slot) }
                feedback = outline.insertion(before: row + 1 + slot, nested: true)
                return .move
            }

            // Incoming sessions still drop on the heading and land first.
            let after = index == count
            if tree.sessions[source] != nil, tree.folders[root] != nil, !after {
                guard tree.children[root]?.first != source else { return [] }
                if parent != nil || index != NSOutlineViewDropOnItemIndex {
                    view.setDropItem(header, dropChildIndex: NSOutlineViewDropOnItemIndex)
                }
                feedback = .folder(rect)
                return .move
            }
            return rootLine(position + (point.y >= rect.midY || parent != nil || after ? 1 : 0))
        }

        func outlineView(_ view: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
            (view as? FolderOutline)?.feedback = nil
            guard let source = source(info, in: view) else { return false }
            return owner.organizer.move(source, to: item as? UUID, at: index == NSOutlineViewDropOnItemIndex ? nil : index)
        }
    }
}
