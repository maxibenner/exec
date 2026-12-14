import SwiftUI

@main
struct FolderPreview: App {
    var body: some Scene {
        Window("Folder Preview", id: "preview") {
            PreviewWindow()
        }
        .defaultSize(width: 940, height: 660)
        .windowToolbarStyle(.unified)
    }
}

private extension Folder.Tint {
    var color: Color {
        switch self {
        case .blue: .blue
        case .purple: .purple
        case .orange: .orange
        case .green: .green
        case .pink: .pink
        }
    }
}

private struct PreviewWindow: View {
    @State private var library = Library()
    @State private var prompt: NamePrompt?
    @State private var destination: String?
    @State private var reveal: UUID?

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 340)
        } detail: {
            conversation(library.current)
                .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(library.current.title)
                .navigationSubtitle(library.folders.first { $0.id == library.current.folder }?.name ?? "Unfiled")
                .toolbar {
                    Menu {
                        destinations(for: library.current)
                    } label: { Label("Move to Folder", systemImage: "folder") }
                    .help("Move to Folder")
                    Button("Reset Preview", systemImage: "arrow.counterclockwise") {
                        library = Library()
                        reveal = library.folders.first?.id
                    }
                    .help("Reset Preview")
                }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 720, minHeight: 480)
        .sheet(item: $prompt) { NameEditor(prompt: $0) }
    }

    private var sidebar: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 3) {
                    ForEach(library.folders) { folder in
                        group(folder)
                            .id(folder.id)
                    }
                    group(nil).padding(.top, 8)
                }
                .padding(.horizontal, 8)
                .animation(.easeInOut(duration: 0.18), value: library.folders.map(\.expanded))
            }
            .onChange(of: reveal) { _, target in
                guard let target else { return }
                withAnimation { reader.scrollTo(target) }
                reveal = nil
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button("New Folder", systemImage: "folder.badge.plus", action: newFolder)
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .keyboardShortcut("n", modifiers: [.command, .shift])
                        .help("New Folder")
                    Spacer()
                    Button("New Session", systemImage: "plus") { newSession(in: library.current.folder) }
                        .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                        .keyboardShortcut("n").help("New Session")
                }
                .font(.system(size: 15)).labelStyle(.iconOnly)
                .padding(.leading, 17).padding(.trailing, 10).padding(.vertical, 9)
            }
        }
        .background {
            // Shortcuts stay active even for sessions in collapsed folders.
            ForEach(Array(library.sessions.prefix(9).enumerated()), id: \.element.id) { index, session in
                Button(session.title) {
                    library.select(session.id)
                    reveal = session.id
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
            .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func group(_ folder: Folder?) -> some View {
        let sessions = library.sessions.filter { $0.folder == folder?.id }
        let key = folder?.id.uuidString ?? "unfiled"
        return VStack(spacing: 1) {
            HStack(spacing: 7) {
                if let folder {
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(folder.expanded ? 90 : 0))
                    Image(systemName: "folder.fill").font(.system(size: 16))
                        .foregroundStyle(folder.tint.color.gradient)
                    Text(folder.name).fontWeight(.medium).lineLimit(1)
                    if !folder.expanded && sessions.contains(where: \.unread) {
                        Circle().fill(.blue).frame(width: 6, height: 6)
                    }
                } else {
                    Text("Unfiled").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text("\(sessions.count)").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9).frame(height: 32).contentShape(Rectangle())
            .onTapGesture {
                if let i = library.folders.firstIndex(where: { $0.id == folder?.id }) {
                    library.folders[i].expanded.toggle()
                }
            }
            .contextMenu {
                Button("New Session") { newSession(in: folder?.id) }
                if let folder { folderMenu(folder) }
            }
            if folder?.expanded != false {
                VStack(spacing: 2) {
                    ForEach(sessions) { session in
                        row(session).id(session.id)
                    }
                    if sessions.isEmpty {
                        Button("New Session", systemImage: "plus") { newSession(in: folder?.id) }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.leading, folder == nil ? 0 : 6)
                .overlay(alignment: .leading) {
                    if folder != nil { Rectangle().fill(.separator).frame(width: 1) }
                }
                .padding(.leading, folder == nil ? 0 : 13)
            }
        }
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(destination == key ? 0.14 : 0)))
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { items, _ in
            guard let item = items.first, let id = UUID(uuidString: item),
                  library.sessions.contains(where: { $0.id == id }) else { return false }
            move(id, to: folder?.id)
            return true
        } isTargeted: { hovering in
            if hovering { destination = key } else if destination == key { destination = nil }
        }
    }

    private func row(_ session: Session) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(session.title).lineLimit(2)
                Spacer(minLength: 2)
                if session.unread { Image(systemName: "exclamationmark.circle").foregroundStyle(.blue) }
            }
            if let child = session.child {
                Label(child, systemImage: "arrow.turn.down.right").lineLimit(1)
                    .font(.caption2).foregroundStyle(.secondary)
            }
            HStack {
                if let index = library.sessions.firstIndex(where: { $0.id == session.id }), index < 9 {
                    Text("⌘\(index + 1)").monospacedDigit()
                }
                Text(session.workspace).lineLimit(1)
                Spacer(minLength: 4)
                Text(session.day).fixedSize()
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.primary.opacity(library.selection == session.id ? 0.08 : 0), in: .rect(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { library.select(session.id) }
        .draggable(session.id.uuidString) {
            Label(session.title, systemImage: "bubble.left").padding(10).background(.regularMaterial, in: .rect(cornerRadius: 10))
        }
        .contextMenu {
            Menu("Move to Folder") { destinations(for: session) }
            Button("Rename Session…") {
                prompt = NamePrompt(title: "Rename Session", name: session.title) { name in
                    if let i = library.sessions.firstIndex(where: { $0.id == session.id }) { library.sessions[i].title = name }
                }
            }
        }
    }

    @ViewBuilder private func folderMenu(_ folder: Folder) -> some View {
        if let index = library.folders.firstIndex(where: { $0.id == folder.id }) {
            Button("Rename Folder…") {
                prompt = NamePrompt(title: "Rename Folder", name: folder.name) { library.folders[index].name = $0 }
            }
            Menu("Folder Color") {
                ForEach(Folder.Tint.allCases, id: \.self) { tint in
                    Button(tint.rawValue.capitalized, systemImage: tint == folder.tint ? "checkmark" : "folder.fill") {
                        library.folders[index].tint = tint
                    }
                }
            }
            Divider()
            Button("Remove Folder and Keep Sessions", role: .destructive) { library.removeFolder(folder.id) }
        }
    }

    @ViewBuilder private func destinations(for session: Session) -> some View {
        ForEach(library.folders) { folder in
            Button(folder.name, systemImage: session.folder == folder.id ? "checkmark" : "folder") {
                move(session.id, to: folder.id)
            }
        }
        Divider()
        Button("Unfiled", systemImage: session.folder == nil ? "checkmark" : "tray") { move(session.id, to: nil) }
    }

    private func move(_ id: UUID, to folder: UUID?) {
        library.move(id, to: folder)
        reveal = id
    }

    private func newFolder() {
        prompt = NamePrompt(title: "New Folder") { name in
            let colors = Folder.Tint.allCases
            let folder = Folder(name: name, tint: colors[library.folders.count % colors.count], expanded: true)
            library.folders.append(folder)
            reveal = folder.id
        }
    }

    private func newSession(in folder: UUID?) {
        prompt = NamePrompt(title: "New Session") { name in
            library.createSession(name, in: folder)
            reveal = library.selection
        }
    }

    private func conversation(_ session: Session) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if session.question.isEmpty {
                    ContentUnavailableView(session.title, systemImage: "bubble.left")
                } else {
                    Text(session.question)
                        .padding(.horizontal, 16).padding(.vertical, 11)
                        .background(.primary.opacity(0.06), in: .rect(cornerRadius: 18))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    Text(session.reply).lineSpacing(4).textSelection(.enabled)
                }
            }
            .font(.system(size: 15)).frame(maxWidth: 600)
            .padding(.horizontal, 32).padding(.vertical, 40)
        }
        .id(session.id)
    }
}

private struct NamePrompt: Identifiable {
    let id = UUID()
    let title: String
    var name = ""
    let save: (String) -> Void
}

private struct NameEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var prompt: NamePrompt
    private var name: String { prompt.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(prompt.title).font(.headline)
            TextField("Name", text: $prompt.name).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { prompt.save(name); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }
        .padding(22).frame(width: 320)
    }
}
