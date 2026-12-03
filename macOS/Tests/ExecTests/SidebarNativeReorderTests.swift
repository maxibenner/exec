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

    private func nativeTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = nativeTable(in: child) { return table }
        }
        return nil
    }
}
