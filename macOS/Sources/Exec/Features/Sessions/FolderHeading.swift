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
    @Environment(\.backgroundProminence) private var prominence
    @State private var pressedID: UUID?
    let section: FolderSection

    var body: some View {
        outline(section.folder).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func outline(_ folder: Folder) -> some View {
        HStack(spacing: SidebarLayoutMetrics.edgeInset) {
            Image(systemName: "folder.fill").frame(width: 16)
                .foregroundStyle(prominence == .increased ? AnyShapeStyle(.white) : AnyShapeStyle(folder.tint.color.gradient))
            Text(folder.name).fontWeight(.semibold).lineLimit(1)
            Spacer(minLength: 4)
        }
        // Match a session title without its metadata line.
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .modifier(SidebarPressFeedback(id: folder.id, enabled: true, pressedID: $pressedID))
        .onTapGesture { toggle(folder) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(section.expanded ? "Expanded" : "Collapsed")
        .accessibilityAction { toggle(folder) }
        .contextMenu { FolderActions(folder: folder) }
    }

    private func toggle(_ folder: Folder) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            organizer.setExpanded(!folder.expanded, for: folder.id)
        }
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
                set: { organizer.setColor($0, for: folder.id) }
            ))
        }
        Divider()
        if folder.sessions.isEmpty {
            Button("Delete Folder", role: .destructive) { organizer.remove(folder.id) }
                .disabled(!windows.library.canReorderSessions)
        } else {
            Button("Remove Folder and Keep Sessions") { organizer.remove(folder.id) }
                .disabled(!windows.library.canReorderSessions)
            Button("Delete Folder and All Sessions…", role: .destructive) {
                Task { await organizer.deleteFolderAndSessions(folder.id, windows: windows) }
            }
            .disabled(organizer.confirmingDeletion || !windows.library.canReorderSessions)
        }
    }
}

struct FolderEditor: View {
    @Environment(Organizer.self) var organizer
    @Environment(\.dismiss) var dismiss
    @State var folder: Folder
    let session: UUID?

    private var validatedFolder: Folder? {
        var draft = folder
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.name.isEmpty, draft.name.utf8.count <= 512,
              draft.name.rangeOfCharacter(from: .controlCharacters) == nil,
              organizer.library?.canReorderSessions == true else { return nil }
        return draft
    }

    private func save() {
        // Return can invoke the default action registered when Save first became enabled.
        guard let draft = validatedFolder else { return }
        organizer.save(draft, including: session)
        dismiss()
    }

    var body: some View {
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
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(validatedFolder == nil)
            }
        }.padding(22).frame(width: 340)
    }
}

struct FolderDestinationPicker: View {
    @Environment(Organizer.self) private var organizer
    @Environment(\.dismiss) private var dismiss
    let root: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Move to Folder").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(organizer.folders) { folder in
                        destination(folder.name, id: folder.id, icon: "folder")
                    }
                    destination("Top Level", id: nil, icon: "tray")
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).frame(maxHeight: 180)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 300)
    }

    private func destination(_ name: String, id: UUID?, icon: String) -> some View {
        let selected = organizer.membership[root] == id
        return Button(name, systemImage: selected ? "checkmark" : icon) {
            if !selected { organizer.move(root, to: id) }
            dismiss()
        }
    }
}
