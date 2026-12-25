import SwiftUI

@MainActor struct SidebarNativeReorderTests {
    func selectedAndUnselectedRootsVendDragPayloads() async throws {
        _ = NSApplication.shared
        let fixture = try await SidebarCreationFixture(topLevelCount: 2)
        defer { fixture.close() }
        let library = fixture.library, roots = library.sidebarSessions.map(\.id)
        guard roots.count == 2, library.canReorderSessions,
              let selected = library.sidebarSelectionID, roots.contains(selected) else {
            throw CheckFailure(description: "Expected two reorderable roots with one selected")
        }

        var opened: [UUID] = []
        let host = NSHostingView(rootView: SessionSidebar(store: library, open: { opened.append($0) }, delete: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host // Never order front or start a pointer-driven dragging session.
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        guard let table = nativeTable(in: host), table.numberOfRows == roots.count else {
            throw CheckFailure(description: "Expected one native List row per root")
        }

        // The library owns selection. Ask the List's data source for each writer without
        // selecting its row, and materialize the payload without assuming a SwiftUI type ID.
        let nativeSelection = table.selectedRowIndexes
        for (row, id) in roots.enumerated() {
            let writer: NSPasteboardWriting?
            if let outline = table as? NSOutlineView, let item = outline.item(atRow: row) {
                writer = outline.dataSource?.outlineView?(outline, pasteboardWriterForItem: item)
            } else {
                writer = table.dataSource?.tableView?(table, pasteboardWriterForRow: row)
            }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            guard let writer, board.writeObjects([writer]), let item = board.pasteboardItems?.first,
                  item.types.contains(where: { item.data(forType: $0)?.isEmpty == false }) else {
                throw CheckFailure(description: "No native drag payload for \(id == selected ? "selected" : "unselected") root at row \(row)")
            }
            try expect(opened.isEmpty && library.sidebarSelectionID == selected && table.selectedRowIndexes == nativeSelection)
        }
    }

    func folderDragFeedback() async throws {
        _ = NSApplication.shared
        let fixture = try await SidebarCreationFixture(topLevelCount: 2)
        defer { fixture.close() }
        let library = fixture.library
        let folder = Folder(name: "Design")
        library.organizer.install([folder], order: library.sidebarTree.roots + [folder.id])
        let host = NSHostingView(rootView: SessionSidebar(store: library, open: { _ in }, delete: { _ in })
            .environment(fixture.windows))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        guard let outline = nativeTable(in: host) as? NSOutlineView, outline.numberOfRows == 3 else {
            throw CheckFailure(description: "Expected two session rows and a folder")
        }
        try expect(outline.draggingDestinationFeedbackStyle == .sourceList)
        for row in 0..<outline.numberOfRows {
            guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
                  let component = cell.draggingImageComponents.first, let image = component.contents as? NSImage,
                  let bitmap = image.representations.first as? NSBitmapImageRep else {
                throw CheckFailure(description: "Missing sidebar drag content at row \(row)")
            }
            // Only the selected row carries its highlight into the native drag.
            try expect(cell.frame.minY == SidebarLayoutMetrics.rowGap / 2)
            try expect(component.frame == cell.bounds && !component.frame.isEmpty)
            let selected = outline.item(atRow: row) as? UUID == library.sidebarSelectionID
            let alpha = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 1)?.alphaComponent
            try expect(alpha == (selected ? 1 : 0))
            try expect(outline.frameOfCell(atColumn: 0, row: row) == cell.convert(cell.bounds, to: outline))
            let hasContent = (0..<bitmap.pixelsHigh).contains { y in
                (0..<bitmap.pixelsWide).contains { x in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 }
            }
            try expect(hasContent)
        }
        guard let heading = outline.rowView(atRow: outline.row(forItem: folder.id as NSUUID), makeIfNecessary: true),
              let cell = heading.view(atColumn: 0) as? NSTableCellView else {
            throw CheckFailure(description: "Missing folder heading")
        }
        for targeted in [false, true, false] {
            heading.isTargetForDropOperation = targeted
            heading.layoutSubtreeIfNeeded()
            guard let image = cell.draggingImageComponents.first?.contents as? NSImage,
                  let bitmap = image.representations.first as? NSBitmapImageRep,
                  let icon = bitmap.colorAt(x: Int(8 * CGFloat(bitmap.pixelsWide) / cell.bounds.width),
                                            y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB) else {
                throw CheckFailure(description: "Missing folder icon")
            }
            try expect(icon.alphaComponent > 0.9)
            try expect((min(icon.redComponent, icon.greenComponent, icon.blueComponent) > 0.95) == targeted)
        }
    }

    func folderMovesAndSelection() async throws {
        _ = NSApplication.shared
        let fixture = try await SidebarCreationFixture(topLevelCount: 2)
        defer { fixture.close() }
        let library = fixture.library, organizer = library.organizer
        guard let selected = library.sidebarSelectionID else { throw CheckFailure(description: "Missing selection") }
        let folder = Folder(name: "Design", expanded: true)
        let order = library.sidebarTree.roots + [folder.id]
        organizer.install([folder], order: order)
        func sidebar() -> NativeOutline {
            NativeOutline(tree: library.sidebarTree, organizer: organizer, store: library, selected: library.sidebarSelectionID) { _ in
                AnyView(Text("Title").frame(maxWidth: .infinity, alignment: .leading))
            }
        }
        let host = NSHostingView(rootView: sidebar())
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 256, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        guard let outline = nativeTable(in: host) as? NSOutlineView else { throw CheckFailure(description: "Missing outline") }
        for nested in [true, false, true] {
            var updated = folder
            updated.sessions = nested ? [selected] : []
            organizer.install([updated], order: order)
            host.rootView = sidebar()
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(320))
            let row = outline.row(forItem: selected as NSUUID)
            try expect(row >= 0 && outline.level(forRow: row) == (nested ? 1 : 0))
            for index in 0..<outline.numberOfRows {
                guard let cell = outline.view(atColumn: 0, row: index, makeIfNecessary: true) as? NSTableCellView else {
                    throw CheckFailure(description: "Missing cell after folder move")
                }
                try expect(cell.draggingImageComponents.first?.frame == cell.bounds)
            }
        }
        for expanded in [false, true] {
            organizer.setExpanded(expanded, for: folder.id)
            host.rootView = sidebar()
            host.layoutSubtreeIfNeeded()
            try expect(library.currentSessionID == selected && library.sidebarSelectionID == selected)
            try expect(host.rootView.showsSelection(for: folder.id) == !expanded)
            try expect(host.rootView.showsSelection(for: selected))
        }
    }

    private func nativeTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = nativeTable(in: child) { return table }
        }
        return nil
    }
}
