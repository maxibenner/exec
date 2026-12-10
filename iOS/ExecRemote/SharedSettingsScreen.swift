import ExecRemote
import SwiftUI

enum SettingsHostAction { case connect, select(UUID), forget(UUID) }

struct SharedSettingsScreen: View {
    private enum Page: String, Hashable, CaseIterable {
        case general = "General", hosts = "Remote Hosts", model = "Default Model", prompt = "System Prompt", about = "About"

        var symbol: String? {
            switch self {
            case .general: "gearshape"
            case .hosts: "globe"
            case .model: "cpu"
            case .prompt: "text.bubble"
            case .about: nil
            }
        }
        // A light top plane and a deeper lower edge give each tile its own material.
        var enamel: [Color] {
            switch self {
            case .general: [Color(red: 0.79, green: 0.81, blue: 0.83), Color(red: 0.49, green: 0.52, blue: 0.56)]
            case .hosts: [Color(red: 0.88, green: 0.40, blue: 1), Color(red: 0.58, green: 0.05, blue: 0.94)]
            case .model: [.cyan, .blue]
            case .prompt: [Color(red: 0.15, green: 0.73, blue: 0.45), Color(red: 0.03, green: 0.51, blue: 0.35)]
            case .about: []
            }
        }
        func matches(_ search: String) -> Bool {
            let terms = switch self {
            case .hosts: "Remote Hosts Mac Connect Pair Rename Forget Switch"
            case .general: "General Automatic session titles Auto mode for new chats"
            case .model: "Default Model Automatic"
            case .prompt: "System Prompt Instructions"
            case .about: AboutAppInfo.current.searchTerms
            }
            return search.isEmpty || terms.localizedCaseInsensitiveContains(search)
        }
    }

    @Bindable var store: RemoteStore
    let workspace: HostWorkspace
    let hostAction: (SettingsHostAction) -> Void
    @State private var path: [Page]
    @State private var search = ""
    @FocusState private var editingPrompt: Bool

    init(store: RemoteStore, workspace: HostWorkspace, hostAction: @escaping (SettingsHostAction) -> Void) {
        self.store = store
        self.workspace = workspace
        self.hostAction = hostAction
        // A rejected background save reopens the editor, not just its settings index.
        _path = State(initialValue: store.settings.hasUnsavedChanges ? [.prompt] : [])
    }

    private var modelID: String { store.library["defaultModel"].string ?? "" }
    private var modelName: String {
        modelID.isEmpty ? "Automatic" : (store.models.first { $0.id == modelID }?["name"].string ?? modelID)
    }

    var body: some View {
        NavigationStack(path: $path) {
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            List {
                if Page.general.matches(query) || Page.hosts.matches(query) {
                    Section {
                        if Page.general.matches(query) { row(.general) }
                        if Page.hosts.matches(query) { row(.hosts, value: workspace.savedHosts.first { $0.id == workspace.selectedHostID }?.name) }
                    }
                }
                if Page.model.matches(query) || Page.prompt.matches(query) {
                    Section {
                        if Page.model.matches(query) { row(.model, value: store.hasLoadedLibrary ? modelName : nil) }
                        if Page.prompt.matches(query) { row(.prompt, value: store.settings.hasUnsavedChanges ? "Edited" : nil) }
                    }
                }
                if Page.about.matches(query) {
                    Section { row(.about, value: AboutAppInfo.current.version) }
                }
                if !Page.allCases.contains(where: { $0.matches(query) }) {
                    ContentUnavailableView.search(text: query).listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .accessibilityIdentifier("settings-form")
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Search Settings")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { finishButton } }
            .navigationDestination(for: Page.self) { page in
                detail(page)
                    .navigationTitle(page.rawValue)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if store.settings.hasUnsavedChanges {
                            ToolbarItem(placement: .confirmationAction) { finishButton }
                        }
                    }
            }
        }
        .overlay(alignment: .bottom) {
            SessionNotice(message: Binding(get: { store.settings.error ?? store.visibleError }, set: {
                if store.settings.error != nil { store.settings.error = $0 }
                else { store.error = $0 }
            }))
        }
        .onAppear { store.refreshSettings() }
        .onChange(of: store.hasLoadedLibrary) { _, _ in store.refreshSettings(editing: editingPrompt) }
        .onChange(of: store.library["settings"]["systemPrompt"]) { _, _ in store.refreshSettings(editing: editingPrompt) }
        .interactiveDismissDisabled(store.settings.hasUnsavedChanges)
    }

    private var finishButton: some View {
        Button {
            editingPrompt = false
            store.finishSettings()
        } label: {
            if store.settings.hasUnsavedChanges { Text("Apply") }
            else { Label("Close Settings", systemImage: "xmark").labelStyle(.iconOnly) }
        }
        .accessibilityIdentifier("settings-done")
        .disabled(store.settings.hasUnsavedChanges && !store.canEditSharedSettings)
    }

    private func row(_ page: Page, value: String? = nil) -> some View {
        NavigationLink(value: page) {
            LabeledContent {
                if let value { Text(value).lineLimit(1) }
            } label: {
                Label {
                    Text(page.rawValue)
                } icon: {
                    if let symbol = page.symbol {
                        SettingsTile(symbol: symbol, enamel: page.enamel)
                    } else {
                        AboutAppIcon(size: 27)
                    }
                }
            }
            .frame(minHeight: 34)
        }
        .accessibilityIdentifier("settings-link-\(page.rawValue)")
    }

    @ViewBuilder private func detail(_ page: Page) -> some View {
        Form {
            switch page {
            case .about:
                Section {
                    VStack(spacing: 12) {
                        AboutAppIcon(size: 76)
                        Text(AboutAppInfo.current.name).font(.title2.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .listRowBackground(Color.clear)
                }
                Section {
                    LabeledContent("Version", value: AboutAppInfo.current.version)
                    LabeledContent("Build", value: AboutAppInfo.current.build)
                }
            case .hosts:
                RemoteHostSettings(workspace: workspace, hostAction: hostAction)
            case .general:
                Section(header: Text("Sessions").foregroundStyle(Color(uiColor: .label))) {
                    Toggle("Automatic session titles", isOn: Binding(get: { store.library["automaticTitles"].bool }, set: {
                        patch(["automaticTitles": .bool($0)])
                    }))
                    Toggle("Auto mode for new chats", isOn: Binding(get: { store.library["settings"]["autoApprove"].bool }, set: {
                        patch(["settings": .object(["autoApprove": .bool($0)])])
                    }))
                }
            case .model:
                Section {
                    Picker("Default model", selection: Binding(get: { modelID }, set: {
                        patch(["defaultModel": $0.isEmpty ? .null : .string($0)])
                    })) {
                        Text("Automatic").tag("")
                        ForEach(store.models, id: \.id) { model in Text(model["name"].string ?? model.id).tag(model.id) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            case .prompt:
                Section(header: Text("Instructions").foregroundStyle(Color(uiColor: .label))) {
                    TextEditor(text: $store.settings.prompt)
                        .frame(minHeight: 180)
                        .focused($editingPrompt)
                        .accessibilityLabel("System prompt")
                        .accessibilityIdentifier("settings-system-prompt")
                }
            }
        }
        .disabled(detailIsDisabled(page))
    }

    private func detailIsDisabled(_ page: Page) -> Bool {
        switch page {
        case .about: false
        case .hosts: !workspace.canChangeHost || store.settings.hasUnsavedChanges
        case .general, .model, .prompt: !store.canEditSharedSettings
        }
    }

    private func patch(_ value: [String: RemoteJSON]) {
        Task { await store.mutate("PATCH", "/v1/library", .object(value)) }
    }
}

private struct AboutAppIcon: View {
    @ScaledMetric var size: CGFloat

    private static let image = AboutAppInfo.current.iconURL.flatMap { UIImage(contentsOfFile: $0.path) }

    var body: some View {
        if let image = Self.image {
            Image(uiImage: image)
                .renderingMode(.original)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

/// The same centered glyph is used on the home button and inside Settings tiles.
struct SettingsGlyph: View {
    let symbol: String
    @ScaledMetric(relativeTo: .body) private var edge = 17.0

    var body: some View {
        Image(systemName: symbol)
            .resizable()
            .scaledToFit()
            .fontWeight(.regular)
            .frame(width: edge, height: edge)
    }
}

/// In-app artwork with an enamel face and a fine rim.
private struct SettingsTile: View {
    let symbol: String
    let enamel: [Color]
    @ScaledMetric(relativeTo: .body) private var size = 27.0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        shape
            .fill(LinearGradient(colors: enamel, startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                shape.inset(by: 0.6).strokeBorder(LinearGradient(colors: [.white.opacity(0.52), .clear, .black.opacity(0.12)],
                                                                 startPoint: .top, endPoint: .bottom), lineWidth: 0.8)
            }
            .overlay {
                SettingsGlyph(symbol: symbol)
                    .foregroundStyle(LinearGradient(colors: [.white, .white.opacity(0.90)], startPoint: .top, endPoint: .bottom))
            }
            .overlay { shape.strokeBorder(.black.opacity(0.14), lineWidth: 0.5) }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct RemoteHostSettings: View {
    let workspace: HostWorkspace
    let hostAction: (SettingsHostAction) -> Void
    @State private var name = ""
    @State private var renaming = false
    @State private var forgetting = false
    private var current: SavedHost? { workspace.savedHosts.first { $0.id == workspace.selectedHostID } }

    var body: some View {
        Section(header: Text("Saved Hosts").foregroundStyle(Color(uiColor: .label))) {
            ForEach(workspace.savedHosts) { host in
                Button {
                    if host.id != workspace.selectedHostID { hostAction(.select(host.id)) }
                } label: {
                    HStack {
                        Text(host.name).foregroundStyle(.primary)
                        Spacer()
                        if host.id == workspace.selectedHostID { Image(systemName: "checkmark") }
                    }
                }
                .accessibilityAddTraits(host.id == workspace.selectedHostID ? .isSelected : [])
            }
            Button("Connect Host", systemImage: "qrcode.viewfinder") { hostAction(.connect) }
        }
        if let current {
            Section {
                Button("Rename Host") { name = current.name; renaming = true }
                Button("Forget Host", role: .destructive) { forgetting = true }
            } header: { Text(current.name).textCase(nil).foregroundStyle(Color(uiColor: .label)) }
            .alert("Rename Host", isPresented: $renaming) {
                TextField("Host Name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Save") { workspace.renameHost(to: name) }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .alert("Forget \(current.name)?", isPresented: $forgetting) {
                Button("Forget Host", role: .destructive) { hostAction(.forget(current.id)) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("You’ll need to pair this Mac again to access its sessions from this device.") }
        }
    }
}
