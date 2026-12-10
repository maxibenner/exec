import ExecRemote
import SwiftUI

enum SettingsHostAction { case connect, select(UUID), forget(UUID) }

struct SharedSettingsScreen: View {
    private enum Page: String, Hashable {
        case general = "General", hosts = "Remote Hosts", model = "Default Model", prompt = "System Prompt"

        var icon: String {
            switch self {
            case .general: "gearshape.fill"
            case .hosts: "globe"
            case .model: "cpu"
            case .prompt: "text.alignleft"
            }
        }
        var tint: Color {
            switch self {
            case .general: .gray
            case .hosts: .purple
            case .model: .indigo
            case .prompt: .teal
            }
        }
        func matches(_ search: String) -> Bool {
            let terms = switch self {
            case .hosts: "Remote Hosts Mac Connect Pair Rename Forget Switch"
            case .general: "General Automatic session titles Auto mode for new chats"
            case .model: "Default Model Automatic"
            case .prompt: "System Prompt Instructions"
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
                if ![Page.general, .hosts, .model, .prompt].contains(where: { $0.matches(query) }) {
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
                    Image(systemName: page.icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(page.tint.gradient, in: RoundedRectangle(cornerRadius: 7))
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 34)
        }
        .accessibilityIdentifier("settings-link-\(page.rawValue)")
    }

    @ViewBuilder private func detail(_ page: Page) -> some View {
        Form {
            switch page {
            case .hosts:
                RemoteHostSettings(workspace: workspace, hostAction: hostAction)
            case .general:
                Section("Sessions") {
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
                Section("Instructions") {
                    TextEditor(text: $store.settings.prompt)
                        .frame(minHeight: 180)
                        .focused($editingPrompt)
                        .accessibilityLabel("System prompt")
                        .accessibilityIdentifier("settings-system-prompt")
                }
            }
        }
        .disabled(page == .hosts ? (!workspace.canChangeHost || store.settings.hasUnsavedChanges) : !store.canEditSharedSettings)
    }

    private func patch(_ value: [String: RemoteJSON]) {
        Task { await store.mutate("PATCH", "/v1/library", .object(value)) }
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
        Section("Saved Hosts") {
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
            } header: { Text(current.name).textCase(nil) }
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
