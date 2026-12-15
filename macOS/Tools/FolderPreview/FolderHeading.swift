import SwiftUI
import UniformTypeIdentifiers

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
        VStack(alignment: .leading, spacing: 5) {
            if organizer.layout == .filters {
                filters
            } else if let folder = section.folder {
                if organizer.layout == .outline { outline(folder) }
                else { browse(folder) }
            } else {
                Text("Unfiled").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(height: 26).padding(.top, 6)
            }
            if section.expanded && section.groups.isEmpty {
                Text("No sessions").foregroundStyle(.tertiary).font(.callout).padding(.vertical, 6)
            }
        }
        .padding(.horizontal, SidebarLayoutMetrics.edgeInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .moveDisabled(organizer.layout != .outline || section.folder == nil)
    }

    private func outline(_ folder: Folder) -> some View {
        // A row-wide Button consumes the mouse tracking needed for List.onMove.
        HStack(spacing: 7) {
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                .rotationEffect(.degrees(section.expanded ? 90 : 0))
            Image(systemName: "folder.fill").foregroundStyle(folder.tint.color.gradient)
            Text(folder.name).fontWeight(.semibold).lineLimit(1)
            Spacer(minLength: 4)
            Text("\(section.groups.count)").font(.caption).foregroundStyle(.secondary)
        }
        .frame(height: 30).contentShape(Rectangle())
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

    private var filters: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 5) {
            filter(nil)
            ForEach(organizer.displayedFolders) { folder in
                filter(folder).modifier(FolderInteraction(folder: folder))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: organizer.displayedFolders.map(\.id))
        .padding(.vertical, 5)
    }

    private func filter(_ folder: Folder?) -> some View {
        let selected = organizer.focus == folder?.id
        let tint = folder?.tint.color ?? Color.accentColor
        return Button {
            organizer.focus = folder?.id
        } label: {
            HStack(spacing: 5) {
                Image(systemName: folder == nil ? "tray.full.fill" : "folder.fill").foregroundStyle(tint)
                Text(folder?.name ?? "All").lineLimit(1).fontWeight(selected ? .semibold : .regular)
            }
            .font(.callout).padding(.horizontal, 6).frame(maxWidth: .infinity, minHeight: 28)
            .background(selected ? tint.opacity(0.17) : Color.primary.opacity(0.05), in: Capsule())
            .contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func browse(_ folder: Folder) -> some View {
        let inside = organizer.focus != nil
        return Button {
            organizer.focus = inside ? nil : folder.id
        } label: {
            HStack(spacing: 9) {
                if inside { Image(systemName: "chevron.left").foregroundStyle(.secondary) }
                Image(systemName: "folder.fill").font(.title2).foregroundStyle(folder.tint.color.gradient)
                Text(folder.name).fontWeight(.medium).lineLimit(1)
                Spacer(minLength: 2)
                Text("\(section.groups.count)").font(.callout).foregroundStyle(.secondary)
                if !inside { Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary) }
            }.frame(height: 37).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(inside ? "Back to Folders" : folder.name)
        .modifier(FolderInteraction(folder: folder, canDrag: !inside))
    }
}

// Keep native session drags and drags from other apps out of folder reordering.
private struct FolderDrag: Codable, Transferable {
    let id: UUID
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "local.exec.folder-preview.folder", conformingTo: .data))
            .visibility(.ownProcess)
    }
}

private struct FolderInteraction: ViewModifier {
    @Environment(Organizer.self) private var organizer
    let folder: Folder
    var canDrag = true

    func body(content: Content) -> some View {
        let button = content.contextMenu { FolderActions(folder: folder) }
        if canDrag {
            let lifted = organizer.draggedFolder == folder.id
            button
                .opacity(lifted ? 0 : 1)
                .background(Color.primary.opacity(lifted ? 0.05 : 0), in: .rect(cornerRadius: 8))
                .contentShape(Rectangle())
                .draggable(FolderDrag(id: folder.id)) {
                    Label { Text(folder.name) } icon: { Image(systemName: "folder.fill").foregroundStyle(folder.tint.color) }
                        .lineLimit(1).padding(8)
                        .background(.regularMaterial, in: .rect(cornerRadius: 8))
                }
                .dragConfiguration(.init(operationsWithinApp: .init(allowCopy: false, allowMove: true),
                                         operationsOutsideApp: .init(allowCopy: false)))
                .onDragSessionUpdated { session in
                    switch session.phase {
                    case .initial, .active: organizer.beginDrag(folder.id)
                    case .ended(let operation): organizer.finishDrag(folder.id, commit: operation == .move)
                    default: break
                    }
                }
                .modifier(FolderDropTarget())
                .onDropSessionUpdated { session in
                    if session.phase == .entering { organizer.hoverFolder(folder.id) }
                }
        } else {
            button
        }
    }
}

// Filters and Browse also accept drops in the gaps between folder controls.
// Outline leaves the entire drag session to the native List.
struct FolderDropTarget: ViewModifier {
    @Environment(Organizer.self) private var organizer

    func body(content: Content) -> some View {
        if organizer.layout == .outline {
            content
        } else {
            content
                .dropDestination(for: FolderDrag.self) { items, _ in
                    if let source = items.first { organizer.finishDrag(source.id, commit: true) }
                }
                .dropConfiguration { _ in DropConfiguration(operation: .move) }
        }
    }
}

private struct FolderActions: View {
    @Environment(Organizer.self) var organizer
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
        if let index = organizer.folders.firstIndex(where: { $0.id == folder.id }) {
            Button("Move Up") { organizer.moveFolder(folder.id, to: index - 1) }.disabled(index == 0)
            Button("Move Down") { organizer.moveFolder(folder.id, to: index + 1) }.disabled(index + 1 == organizer.folders.count)
        }
        Divider()
        Button("Remove Folder and Keep Sessions", role: .destructive) { organizer.remove(folder.id) }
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
