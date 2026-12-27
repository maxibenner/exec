import ExecRemote
import SwiftUI

enum SettingsHostAction { case pair(String), select(UUID), forget(UUID) }

struct SharedSettingsScreen: View {
    private enum Page: String, Hashable {
        case general = "General", hosts = "Remote Hosts", model = "Default Model", permissions = "Permissions", prompt = "System Prompt", about = "About"

        var symbol: String? {
            switch self {
            case .general: "gearshape"
            case .hosts: "globe"
            case .model: "cpu"
            case .permissions: "slider.horizontal.3"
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
            case .permissions: [.orange, .red]
            case .prompt: [Color(red: 0.15, green: 0.73, blue: 0.45), Color(red: 0.03, green: 0.51, blue: 0.35)]
            case .about: []
            }
        }
    }

    @Bindable var store: RemoteStore
    let workspace: HostWorkspace
    let hostAction: (SettingsHostAction) -> Void
    @State private var pairingMethod: PairingMethod?
    @State private var path: [Page]
    @FocusState private var editingPrompt: Bool

    init(store: RemoteStore, workspace: HostWorkspace, hostAction: @escaping (SettingsHostAction) -> Void) {
        self.store = store
        self.workspace = workspace
        self.hostAction = hostAction
        // A rejected background save reopens the editor, not just its settings index.
        _path = State(initialValue: store.settings.hasUnsavedChanges ? [.prompt] : [])
    }

    private var modelID: String { store.defaultModelID }
    private var modelName: String {
        modelID.isEmpty ? "Automatic" : (store.models.first { $0.id == modelID }?["name"].string ?? modelID)
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    row(.general)
                    row(.hosts, value: workspace.savedHosts.first { $0.id == workspace.selectedHostID }?.name)
                }
                Section {
                    row(.model, value: store.hasLoadedLibrary ? modelName : nil)
                    row(.permissions)
                    row(.prompt, value: store.settings.hasUnsavedChanges ? "Edited" : nil)
                }
                Section { row(.about, value: AboutAppInfo.current.version) }
            }
            .listStyle(.insetGrouped)
            .accessibilityIdentifier("settings-form")
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { finishButton } }
            .navigationDestination(for: Page.self) { page in
                Group {
                    if page == .permissions {
                        SessionPermissionsForm(permissions: Binding(get: {
                            RemoteSessionCreation.ToolSelection(library: store.library).defaults
                        }, set: { policy in
                            patch(["defaultDisabledTools": .array(policy.disabled.sorted().map(RemoteJSON.string)),
                                   "defaultAskTools": .array(policy.ask.sorted().map(RemoteJSON.string))])
                        }), availability: nil)
                            .disabled(!store.canEditSharedSettings)
                    } else { detail(page) }
                }
                    .modifier(PairingPresentation(method: $pairingMethod, canPair: !detailIsDisabled(.hosts)) {
                        hostAction(.pair($0))
                    })
                    .navigationTitle(page.rawValue)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if page == .hosts {
                            ToolbarItem(placement: .primaryAction) {
                                Menu {
                                    Button("Pair via QR Code", systemImage: "camera") { pairingMethod = .qr }
                                    Button("Set Up Manually", systemImage: "keyboard") { pairingMethod = .manual }
                                } label: { Label("Connect Host", systemImage: "plus") }
                                .disabled(detailIsDisabled(.hosts))
                            }
                        }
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
                Section(header: Text("Paired Hosts").foregroundStyle(Color(uiColor: .label))) {
                    ForEach(workspace.savedHosts) { host in
                        RemoteHostRow(host: host, isCurrent: host.id == workspace.selectedHostID,
                                      setType: { workspace.setHostTypeOverride($0, for: host.id) },
                                      select: { hostAction(.select(host.id)) },
                                      rename: { workspace.renameHost(host.id, to: $0) },
                                      forget: { hostAction(.forget(host.id)) })
                    }
                }
            case .permissions: EmptyView()
            case .general:
                ClientInfoSection()
                Section(header: Text("Sessions").foregroundStyle(Color(uiColor: .label))) {
                    Toggle("Automatic session titles", isOn: Binding(get: { store.library["automaticTitles"].bool }, set: {
                        patch(["automaticTitles": .bool($0)])
                    }))
                }
                .disabled(!store.canEditSharedSettings)
            case .model:
                Section {
                    modelRow("Automatic", id: "")
                    ForEach(store.models, id: \.id) { model in
                        modelRow(model["name"].string ?? model.id, id: model.id)
                    }
                }
                .buttonStyle(ModelSelectionButtonStyle())
                .disabled(!store.canEditSharedSettings)
            case .prompt:
                Section {
                    TextField("", text: $store.settings.prompt, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .focused($editingPrompt)
                        .accessibilityLabel("System prompt")
                        .accessibilityIdentifier("settings-system-prompt")
                }
            }
        }
        .disabled(detailIsDisabled(page))
    }

    private func modelRow(_ name: String, id: String) -> some View {
        let selected = id == modelID
        return Button {
            store.setDefaultModel(id)
        } label: {
            HStack {
                Text(name).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppColors.blue)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .opacity(store.canModifyHost && store.hasLoadedLibrary ? 1 : 0.5)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func detailIsDisabled(_ page: Page) -> Bool {
        switch page {
        case .about, .general, .model: false
        case .hosts: !workspace.canChangeHost
        case .permissions, .prompt: !store.canEditSharedSettings
        }
    }

    private func patch(_ value: [String: RemoteJSON]) {
        Task { await store.mutate("PATCH", "/v1/library", .object(value)) }
    }
}

// Only the checkmark changes on selection; locking an in-flight save never dims the row.
private struct ModelSelectionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

private struct ClientInfoSection: View {
    @AppStorage(ClientLabel.key) private var savedLabel = ""
    @State private var draft = ""
    @FocusState private var editing: Bool

    var body: some View {
        Section {
            LabeledContent("Label") {
                TextField(ClientLabel.fallback, text: $draft)
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($editing)
                    .onSubmit { editing = false }
                    .accessibilityLabel("Client label")
                    .accessibilityIdentifier("client-label")
            }
        } header: {
            Text("Client Info").foregroundStyle(Color(uiColor: .label))
        } footer: {
            Text("The name this device shares with each host when it connects.")
        }
        .onAppear { draft = savedLabel }
        .onChange(of: editing) { _, focused in if !focused { save() } }
        .onDisappear { save() }
    }

    private func save() {
        let label = ClientLabel.normalized(draft)
        draft = label == ClientLabel.fallback ? "" : label
        if savedLabel != draft { savedLabel = draft }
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
        let shape = RoundedRectangle(cornerRadius: size * 0.30, style: .continuous)
        shape
            .fill(LinearGradient(colors: enamel, startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.18), .black.opacity(0.12)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.65)
            }
            .overlay {
                SettingsGlyph(symbol: symbol)
                    .foregroundStyle(LinearGradient(colors: [.white, .white.opacity(0.90)], startPoint: .top, endPoint: .bottom))
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct RemoteHostRow: View {
    let host: SavedHost
    let isCurrent: Bool
    let setType: (RemoteHostType?) -> Void
    private var name: String { host.name }
    private var iconTint: Color { isCurrent ? .accentColor : Color(uiColor: .secondaryLabel) }
    private var appearance: (symbol: String, label: String) {
        switch host.effectiveHostType {
        case .mac: ("desktopcomputer", "Mac")
        case .server: ("server.rack", "Server")
        case nil: ("network", "Remote host")
        }
    }
    let select: () -> Void
    let rename: (String) -> Void
    let forget: () -> Void
    @State private var draftName = ""
    @State private var renaming = false
    @State private var forgetting = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                if !isCurrent { select() }
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: name)
                        if isCurrent {
                            Text("Current Host").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: appearance.symbol)
                        .foregroundStyle(iconTint)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(Text(appearance.label))
            .accessibilityAddTraits(isCurrent ? .isSelected : [])

            Menu {
                Button("Rename", systemImage: "pencil") { draftName = name; renaming = true }
                Picker("Host Type", selection: Binding(get: { host.hostTypeOverride }, set: setType)) {
                    Text("Automatic").tag(nil as RemoteHostType?)
                    Label("Mac", systemImage: "desktopcomputer").tag(RemoteHostType.mac as RemoteHostType?)
                    Label("Server", systemImage: "server.rack").tag(RemoteHostType.server as RemoteHostType?)
                }
                .pickerStyle(.menu)
                Button("Forget Host", systemImage: "trash", role: .destructive) { forgetting = true }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(iconTint)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Actions for \(name)")
        }
        .alert("Rename Host", isPresented: $renaming) {
            TextField("Host Name", text: $draftName)
            Button("Cancel", role: .cancel) {}
            Button("Save") { rename(draftName) }
                .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Forget \(name)?", isPresented: $forgetting) {
            Button("Forget Host", role: .destructive, action: forget)
            Button("Cancel", role: .cancel) {}
        } message: { Text("You’ll need to pair this host again to access its sessions from this device.") }
    }
}
