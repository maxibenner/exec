import SwiftUI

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
                } else {
                    FolderHeading(section: row.section)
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
            // Session reordering stays within its section, as in the other layouts.
            guard let header = rows[..<source].lastIndex(where: { $0.group == nil }) else { return }
            let start = header + 1
            let end = start + row.section.visible.count
            guard offsets.allSatisfy((start..<end).contains), (start...end).contains(destination) else { return }
            row.section.reorder(store, IndexSet(offsets.map { $0 - start }), destination - start)
        }
    }
}
