import SwiftUI
import UniformTypeIdentifiers

// Add an in-process session type to the native List writer. Folder drags
// don't advertise it, so they keep only the system insertion indicator.
struct OutlineSessionDrag: Codable, Transferable {
    let id: UUID
    static let type = UTType(exportedAs: "local.exec.folder-preview.session", conformingTo: .data)
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type).visibility(.ownProcess)
    }

    func provider() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.register(self)
        return provider
    }
}

private struct SessionDropTarget: ViewModifier {
    @Environment(Organizer.self) var organizer
    @State private var targeted = false
    let section: FolderSection
    let store: ChatLibrary

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor.opacity(targeted ? 0.18 : 0))
            }
            .dropDestination(for: OutlineSessionDrag.self) { items, _ in
                let ids = items.map(\.id).filter { organizer.membership[$0] != section.id }
                organizer.place(ids, in: section, at: section.groups.count, store: store)
            }
            .dropConfiguration { _ in DropConfiguration(operation: .move) }
            .onDropSessionUpdated { session in
                targeted = session.phase == .entering || session.phase == .active
            }
    }
}

/// Outline presents one native List row per heading or session family. A single
/// onMove gives both kinds of rows the same drag image and insertion indicator.
struct PreviewRows<Row: View>: View {
    @Environment(Organizer.self) private var organizer
    let sections: [FolderSection]
    let store: ChatLibrary
    @ViewBuilder let session: (SidebarSessionGroup) -> Row

    var body: some View {
        if organizer.layout == .outline {
            let outline = OutlineRows(sections)
            ForEach(outline.rows) { row in
                if let group = row.group {
                    session(group)
                        .itemProvider { OutlineSessionDrag(id: group.id).provider() }
                } else {
                    FolderHeading(section: row.section)
                        .modifier(SessionDropTarget(section: row.section, store: store))
                }
            }
            .onMove { offsets, destination in
                outline.move(offsets, to: destination, organizer: organizer, store: store)
            }
        } else {
            ForEach(sections) { section in
                FolderHeading(section: section)
                ForEach(section.visible, content: session)
                    .onMove { offsets, destination in
                        section.reorder(store, offsets, destination)
                    }
            }
        }
    }
}

struct OutlineRows {
    struct Row: Identifiable {
        let section: FolderSection
        let group: SidebarSessionGroup?
        private static let unfiled = UUID()
        var id: UUID { group?.id ?? section.id ?? Self.unfiled }
    }

    let rows: [Row]

    init(_ sections: [FolderSection]) {
        rows = sections.flatMap { section in
            [Row(section: section, group: nil)] + section.visible.map { Row(section: section, group: $0) }
        }
    }

    @MainActor func move(_ offsets: IndexSet, to destination: Int, organizer: Organizer, store: ChatLibrary) {
        guard let source = offsets.first, rows.indices.contains(source), (0...rows.count).contains(destination) else { return }
        let row = rows[source]
        if row.group == nil {
            // Count only headings before the insertion line. Expanded sessions
            // travel with their folder and Unfiled always remains last.
            let headings = rows.indices.filter { rows[$0].group == nil && rows[$0].section.folder != nil }
            guard offsets.count == 1, let folder = row.section.folder,
                  headings.map({ rows[$0].id }) == organizer.folders.map(\.id) else { return }
            let slot = headings.prefix { $0 < destination }.count
            organizer.moveFolder(folder.id, to: slot - (source < destination ? 1 : 0))
        } else {
            // Native offsets describe the insertion line before the move. The
            // closest preceding header owns the line, even across sections.
            guard let header = rows[..<destination].lastIndex(where: { $0.group == nil }),
                  offsets.allSatisfy({ rows.indices.contains($0) && rows[$0].group != nil }) else { return }
            let target = rows[header].section
            let slot = target.expanded ? destination - header - 1 : target.groups.count
            organizer.place(offsets.map { rows[$0].id }, in: target, at: slot, store: store)
        }
    }
}
