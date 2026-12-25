import SwiftUI

// Align the folder icon and disclosure with the session title and date.
private let headingInset = 3 * SidebarLayoutMetrics.edgeInset

// AppKit builds the drag from a single component for the hosted SwiftUI content.
private final class SidebarCell: NSTableCellView {
    let host: NSHostingView<AnyView>

    init(content: AnyView) {
        host = NSHostingView(rootView: content)
        super.init(frame: .zero)
        host.sizingOptions = []
        autoresizesSubviews = false
        addSubview(host)
    }

    var indent: CGFloat = 0 {
        didSet { if indent != oldValue { needsLayout = true } }
    }

    override func layout() {
        super.layout()
        // AppKit animates the cell frame during a move. Apply the indentation
        // to its content instead so each sample is used without a second tween.
        var frame = bounds
        frame.origin.x += indent
        frame.size.width = max(0, frame.width - indent)
        if host.frame != frame { host.frame = frame }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var draggingImageComponents: [NSDraggingImageComponent] {
        // The highlight and disclosure belong to the row, not the hosted label.
        let source: NSView
        let rect: NSRect
        if let row = superview as? SidebarRowView, row.showsSelection {
            source = row
            rect = row.sessionRect
        } else {
            source = host
            rect = host.bounds
        }
        guard let bitmap = source.bitmapImageRepForCachingDisplay(in: rect) else { return [] }
        source.cacheDisplay(in: rect, to: bitmap)
        let image = NSImage(size: rect.size)
        image.addRepresentation(bitmap)
        let component = NSDraggingImageComponent(key: .label)
        component.contents = image
        component.frame = convert(rect, from: source)
        return [component]
    }
}

private final class SidebarRowView: NSTableRowView {
    // A collapsing row loses its outline index before its animation finishes.
    // Keep its layout on the row, including while AppKit lays it out off-list.
    enum Kind: Equatable {
        case heading, standalone, nested

        var indent: CGFloat {
            self == .nested ? SidebarLayoutMetrics.folderIndent : 0
        }

        func contentRect(in bounds: NSRect) -> NSRect {
            let edge = SidebarLayoutMetrics.edgeInset
            let right = self == .heading ? headingInset + 2 * edge : edge
            let left = self == .heading ? headingInset : edge + indent
            return NSRect(x: left, y: 0, width: bounds.width - left - right, height: bounds.height)
                .insetBy(dx: 0, dy: SidebarLayoutMetrics.rowGap / 2)
        }
    }

    private(set) var kind = Kind.standalone

    // Keep the trailing edge fixed while AppKit moves the same row vertically.
    var reflow: SessionReflow?
    var onHeightChange: (() -> Void)?
    @objc dynamic var nesting: CGFloat = 0 {
        didSet {
            needsLayout = true
            needsDisplay = true
            guard let reflow else { return }
            let previous = reflow.height
            reflow.nesting = nesting
            if previous != reflow.height || nesting == targetNesting { onHeightChange?() }
        }
    }

    private var targetNesting: CGFloat { kind.indent > 0 ? 1 : 0 }

    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        if key == #keyPath(nesting) { return CABasicAnimation() }
        return super.defaultAnimation(forKey: key)
    }

    func setKind(_ next: Kind, animated: Bool) {
        guard kind != next else { return }
        kind = next
        let progress = targetNesting
        if animated {
            needsLayout = true
            animator().nesting = progress
        } else {
            nesting = progress
        }
    }

    var sessionRect: NSRect {
        // The native row bounds may already describe the destination during a
        // move. Draw the highlight and lay out the host from the same sample.
        var area = bounds
        if let reflow { area.size.height = reflow.height }
        return Kind.standalone.contentRect(in: area)
    }

    var cellRect: NSRect {
        kind == .heading ? kind.contentRect(in: bounds) : sessionRect
    }

    var showsSelection = false {
        didSet {
            guard showsSelection != oldValue else { return }
            needsDisplay = true
            if kind == .heading { needsLayout = true }
        }
    }

    // Only the content indents; every highlight shares the toolbar gutter.
    private var highlight: NSBezierPath {
        NSBezierPath(roundedRect: sessionRect, xRadius: 8, yRadius: 8)
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        // The highlight stays saturated even when the window resigns key.
        if kind == .heading && showsSelection { return .emphasized }
        return isTargetForDropOperation ? .emphasized : super.interiorBackgroundStyle
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard showsSelection else { return }
        NSColor.selectedContentBackgroundColor.setFill()
        highlight.fill()
    }

    override func drawDraggingDestinationFeedback(in dirtyRect: NSRect) {
        NSColor.controlAccentColor.setFill()
        highlight.fill()
    }

    override func layout() {
        super.layout()
        guard let cell = view(atColumn: 0) as? NSView else { return }
        // Keep the disclosure in its gutter even after moving rows.
        if kind == .heading, let button = subviews.first(where: { $0 is NSButton }) as? NSButton {
            // AppKit refreshes these on focus changes, but our selection is app-owned.
            let style = interiorBackgroundStyle
            if let cell = cell as? NSTableCellView, cell.backgroundStyle != style { cell.backgroundStyle = style }
            if button.cell?.backgroundStyle != style { button.cell?.backgroundStyle = style }
            let x = bounds.maxX - headingInset - button.frame.width
            if button.frame.minX != x { button.frame.origin.x = x }
        }
        let frame = cellRect
        if !frame.isEmpty, cell.frame != frame { cell.frame = frame }
        (cell as? SidebarCell)?.indent = nesting * SidebarLayoutMetrics.folderIndent
    }
}

private final class FolderOutline: NSOutlineView {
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

    // AppKit uses this frame to start a native drag. Report the same geometry
    // that the row uses to lay out its cell, including custom folder insets.
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let frame = super.frameOfCell(atColumn: column, row: row)
        guard column == 0, !frame.isEmpty,
              let view = rowView(atRow: row, makeIfNecessary: false) as? SidebarRowView else { return frame }
        return convert(view.cellRect, from: view)
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        var frame = super.frameOfOutlineCell(atRow: row)
        guard !frame.isEmpty else { return frame }
        frame.origin.x = bounds.maxX - headingInset - frame.width
        return frame
    }
}

struct NativeOutline: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tree: OutlineTree
    let organizer: Organizer
    let store: ChatLibrary
    let selected: UUID?
    let content: (UUID) -> AnyView

    // A collapsed heading represents the hidden selection without navigating
    // away from the conversation. Expanded subagents draw their own selection.
    func showsSelection(for id: UUID) -> Bool {
        guard let selected else { return false }
        if id == selected { return true }
        guard let folder = tree.folders[id], !folder.expanded else { return false }
        return folder.groups.contains { group in
            group.id == selected || group.children.contains { $0.id == selected }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let outline = FolderOutline(frame: scroll.bounds)
        outline.style = .sourceList
        outline.headerView = nil
        outline.backgroundColor = .clear
        // Keep distinct drop positions inside and after an expanded folder.
        outline.indentationPerLevel = SidebarLayoutMetrics.edgeInset
        outline.usesAutomaticRowHeights = false
        outline.rowHeight = 54
        outline.focusRingType = .none
        outline.verticalMotionCanBeginDrag = true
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
        private var reflows: [UUID: SessionReflow] = [:]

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
            var changedHeights = IndexSet()
            let animate = loaded && !next.reduceMotion
            NSAnimationContext.runAnimationGroup { context in
                context.duration = animate ? 0.25 : 0
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                if !loaded {
                    outline.reloadData()
                } else if previous.roots != next.tree.roots || previous.children != next.tree.children {
                    updateRows(in: outline, from: previous, to: next.tree, animate: animate)
                }
                for (id, folder) in next.tree.folders {
                    let item = object(id)
                    guard outline.isItemExpanded(item) != folder.expanded else { continue }
                    let target = animate ? outline.animator() : outline
                    if folder.expanded { target.expandItem(item) } else { target.collapseItem(item) }
                }
                loaded = true
                outline.enumerateAvailableRowViews { rowView, row in
                    guard row >= 0, let id = outline.item(atRow: row) as? UUID,
                          let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCell else { return }
                    // A move into or out of a folder can retain the same row view.
                    if let rowView = rowView as? SidebarRowView {
                        let kind = self.kind(for: id)
                        let old = previous.sessions[id], new = next.tree.sessions[id]
                        if self.reflows[id] == nil && (rowView.kind != kind || old?.session.title != new?.session.title
                            || old?.children.count != new?.children.count) {
                            changedHeights.insert(row)
                        }
                        rowView.setKind(kind, animated: animate)
                        rowView.showsSelection = next.showsSelection(for: id)
                    }
                    cell.host.rootView = self.hostedContent(for: id)
                }
            }
            if !changedHeights.isEmpty { outline.noteHeightOfRows(withIndexesChanged: changedHeights) }
            if reveal, let id = next.selected {
                let row = outline.row(forItem: object(id))
                if row >= 0 { outline.scrollRowToVisible(row) }
            }
        }

        // A visible move keeps the native row alive. For collapsed parents only
        // the visible end of the move is inserted/removed; hidden rows aren't loaded.
        private func updateRows(in outline: NSOutlineView, from old: OutlineTree, to new: OutlineTree, animate: Bool) {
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
            if removed.count == 1, inserted.count == 1, removed[0].id == inserted[0].id {
                let from = removed[0], to = inserted[0]
                if animate, (from.parent == nil) != (to.parent == nil), new.sessions[from.id] != nil {
                    prepareReflow(from.id, previous: old, in: outline)
                }
                outline.beginUpdates()
                outline.moveItem(at: from.index, inParent: from.parent, to: to.index, inParent: to.parent)
            } else {
                outline.beginUpdates()
                // CollectionDifference supplies descending removals, then ascending insertions.
                for entry in removed { outline.removeItems(at: [entry.index], inParent: entry.parent, withAnimation: .effectFade) }
                for entry in inserted { outline.insertItems(at: [entry.index], inParent: entry.parent, withAnimation: .effectFade) }
            }
            outline.endUpdates()
        }

        // A move asks for the destination height before the cell changes width.
        // Supply the in-flight height instead, using the same clock as its inset.
        private func prepareReflow(_ id: UUID, previous: OutlineTree, in outline: NSOutlineView) {
            let item = object(id)
            let index = outline.row(forItem: item)
            guard index >= 0, let row = outline.rowView(atRow: index, makeIfNecessary: false) as? SidebarRowView else { return }
            let next = kind(for: id)
            guard next.indent != row.kind.indent else { return }
            // AppKit may have queried (or applied) the destination height while
            // tracking the drop. Never infer the source layout from live bounds.
            let root = measuredHeight(id, in: outline, kind: .standalone)
            let nested = measuredHeight(id, in: outline, kind: .nested)
            let topLevel = next == .standalone ? owner.tree : previous
            let shortcut = topLevel.shortcuts.first { $0.session.id == id }?.number
            guard root != nested || shortcut != nil || row.reflow != nil else { return }
            let reflow = row.reflow ?? SessionReflow(root: root, nested: nested, nesting: row.nesting)
            reflow.shortcut = shortcut
            row.reflow = reflow
            reflows[id] = reflow
            row.onHeightChange = { [weak self, weak outline, weak row] in
                guard let self, let outline, let row, self.reflows[id] === reflow else { return }
                if reflow.nesting == (next == .standalone ? 0 : 1) {
                    self.reflows[id] = nil
                    row.reflow = nil
                    row.onHeightChange = nil
                }
                let index = outline.row(forItem: item)
                guard index >= 0 else { return }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    outline.noteHeightOfRows(withIndexesChanged: IndexSet(integer: index))
                }
            }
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
            // Use the same immutable snapshot as the outline data source. The
            // organizer already holds the new membership before updateNSView.
            return owner.tree.nestedIDs.contains(id) ? .nested : .standalone
        }

        // Automatic height corrections during expansion cancel the child slide.
        // Measure the real session (including wrapped titles and subagents)
        // at its final width before AppKit starts the native animation.
        func outlineView(_ view: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let id = item as? UUID else { return -1 }
            return reflows[id]?.height ?? measuredHeight(id, in: view, kind: kind(for: id))
        }

        private func measuredHeight(_ id: UUID, in view: NSOutlineView, kind: SidebarRowView.Kind) -> CGFloat {
            let width = kind.contentRect(in: view.bounds).width
            guard width > 0 else { return -1 }
            let cell = NSHostingView(rootView: owner.content(id).frame(width: width))
            return cell.fittingSize.height + SidebarLayoutMetrics.rowGap
        }

        func outlineView(_ view: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            guard let id = item as? UUID else { return nil }
            let row = SidebarRowView()
            row.setKind(kind(for: id), animated: false)
            row.showsSelection = owner.showsSelection(for: id)
            return row
        }

        func outlineView(_ view: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) {
            // AppKit sets the source-list style when attaching the row. Its narrower
            // selection overlay would cover the middle of our folder drop highlight.
            if (rowView as? SidebarRowView)?.kind == .heading {
                rowView.selectionHighlightStyle = .none
            }
        }

        func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
            guard let id = item as? UUID else { return nil }
            return SidebarCell(content: hostedContent(for: id))
        }

        private func hostedContent(for id: UUID) -> AnyView {
            let view = owner.content(id).environment(\.sessionReflow, reflows[id])
            // A collapsed heading can represent selection without AppKit selecting its cell.
            if owner.tree.folders[id] != nil, owner.showsSelection(for: id) {
                return AnyView(view.environment(\.backgroundProminence, .increased))
            }
            return AnyView(view)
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

        func outlineViewItemWillCollapse(_ notification: Notification) {
            // At the bottom, scroll anchoring can cancel the last child's slide.
            // Fade only that outgoing row, leaving AppKit in charge of the collapse.
            guard !owner.reduceMotion, let outline = notification.object as? NSOutlineView,
                  let folder = notification.userInfo?["NSObject"] as? UUID,
                  let children = owner.tree.children[folder], children.count == 1,
                  owner.tree.roots.last == folder else { return }
            let index = outline.row(forItem: object(children[0]))
            guard index >= 0, let row = outline.rowView(atRow: index, makeIfNecessary: false) else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.25
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            row.layer?.add(fade, forKey: "lastChildCollapse")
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
            guard let source = source(info, in: view) else { return [] }
            let tree = owner.tree
            func rootLine(_ slot: Int) -> NSDragOperation {
                guard (0...tree.roots.count).contains(slot) else { return [] }
                // The slots on either side of the source produce the same order.
                if let from = tree.roots.firstIndex(of: source), slot == from || slot == from + 1 { return [] }
                if item != nil { view.setDropItem(nil, dropChildIndex: slot) }
                return .move
            }
            guard let target = item as? UUID else { return rootLine(index) }

            let parent = view.parent(forItem: item) as? UUID
            let root = parent ?? target
            let header = object(root)
            let row = view.row(forItem: header)
            guard row >= 0, let position = tree.roots.firstIndex(of: root) else { return [] }
            let rect = view.rect(ofRow: row)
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
                return .move
            }

            // Incoming sessions still drop on the heading and land first.
            let after = index == count
            if tree.sessions[source] != nil, tree.folders[root] != nil, !after {
                guard tree.children[root]?.first != source else { return [] }
                if parent != nil || index != NSOutlineViewDropOnItemIndex {
                    view.setDropItem(header, dropChildIndex: NSOutlineViewDropOnItemIndex)
                }
                return .move
            }
            return rootLine(position + (point.y >= rect.midY || parent != nil || after ? 1 : 0))
        }

        func outlineView(_ view: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
            guard let source = source(info, in: view) else { return false }
            return owner.organizer.move(source, to: item as? UUID, at: index == NSOutlineViewDropOnItemIndex ? nil : index)
        }
    }
}
