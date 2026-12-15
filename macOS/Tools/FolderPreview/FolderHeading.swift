import SwiftUI

private extension Folder.Tint {
    var color: Color {
        switch self {
        case .auto: .accentColor
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
        case .gray: .gray
        }
    }

    // Non-template images keep their color when macOS renders native menu items.
    var swatch: Image {
        let fill = NSColor(color)
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            fill.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2)).fill()
            return true
        }
        return Image(nsImage: image).renderingMode(.original)
    }
}

private struct FolderColors: View {
    @Binding var selection: Folder.Tint

    var body: some View {
        Picker("Choose Color", selection: $selection) {
            ForEach(Folder.Tint.allCases, id: \.self) { tint in
                Label { Text(tint.rawValue.capitalized) } icon: { tint.swatch }
                    .tag(tint)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

struct FolderHeading: View {
    @Environment(Organizer.self) private var organizer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let section: FolderSection

    var body: some View {
        if let folder = section.folder {
            outline(folder)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func outline(_ folder: Folder) -> some View {
        HStack(spacing: SidebarLayoutMetrics.edgeInset) {
            Image(systemName: "folder.fill").frame(width: 16).foregroundStyle(folder.tint.color.gradient)
            Text(folder.name).fontWeight(.semibold).lineLimit(1)
            Spacer(minLength: 4)
            Text("\(section.groups.count)").font(.caption2).monospacedDigit().foregroundStyle(.secondary).fixedSize()
        }
        // Match a session title without its metadata line.
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture { toggle(folder) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(section.expanded ? "Expanded" : "Collapsed")
        .accessibilityAction { toggle(folder) }
        .contextMenu { FolderActions(folder: folder) }
    }

    private func toggle(_ folder: Folder) {
        guard let index = organizer.folders.firstIndex(where: { $0.id == folder.id }) else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { organizer.folders[index].expanded.toggle() }
    }
}

private struct FolderActions: View {
    @Environment(Organizer.self) var organizer
    @Environment(SessionWindows.self) var windows
    let folder: Folder
    var body: some View {
        Button("Create Folder…") { organizer.newFolder() }
        Divider()
        Button("Rename Folder…") { organizer.editing = Organizer.FolderDraft(folder: folder) }
        Menu("Choose Color") {
            FolderColors(selection: Binding(
                get: { organizer.folders.first { $0.id == folder.id }?.tint ?? folder.tint },
                set: { tint in
                    guard let index = organizer.folders.firstIndex(where: { $0.id == folder.id }) else { return }
                    organizer.folders[index].tint = tint
                }
            ))
        }
        Divider()
        Button("Remove Folder and Keep Sessions", role: .destructive) { organizer.remove(folder.id) }
        Button("Delete Folder and All Sessions…", role: .destructive) {
            Task { await organizer.deleteFolderAndSessions(folder.id, windows: windows) }
        }
        .disabled(organizer.confirmingDeletion || !windows.library.canReorderSessions)
    }
}

struct FolderEditor: View {
    @Environment(Organizer.self) var organizer
    @Environment(\.dismiss) var dismiss
    @State var folder: Folder
    let session: UUID?
    var body: some View {
        let name = folder.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let creating = session == nil ? "Create Folder" : "Create Folder with Session"
        VStack(alignment: .leading, spacing: 16) {
            Text(organizer.folders.contains { $0.id == folder.id } ? "Rename Folder" : creating).font(.headline)
            TextField("Name", text: $folder.name).textFieldStyle(.roundedBorder)
            HStack {
                Menu {
                    FolderColors(selection: $folder.tint)
                } label: {
                    Label { Text(folder.tint.rawValue.capitalized) } icon: { folder.tint.swatch }
                }
                .frame(width: 114)
                .accessibilityLabel("Choose Color")
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { folder.name = name; organizer.save(folder, including: session); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(name.isEmpty || name.utf8.count > 512)
            }
        }.padding(22).frame(width: 340)
    }
}
