import SwiftUI

/// Account selection is keyed by routing ID; credentials stay in a transient sheet.
struct ProviderSettingsView: View {
    let store: ChatLibrary
    @State private var selection: String?
    @State private var connectionRequest: ConnectionRequest?
    @State private var renaming: ProviderConnection?
    @State private var displayName = ""

    private struct ConnectionRequest: Identifiable {
        let connection: ProviderConnection
        var suggestedName: String? = nil
        var reconnect = false
        var id: String { connection.id }
    }

    private var accounts: [ProviderConnection] {
        store.connections.filter { $0.account != nil || $0.needsReconnect || ($0.kind != nil && $0.kind?.rawValue != $0.id) }
    }
    private var available: [ProviderConnection] { store.addableProviders }
    private var selectedAccount: ProviderConnection? { accounts.first { $0.id == selection } }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if accounts.isEmpty {
                    Text("No providers connected").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(12)
                } else {
                    ScrollView { providerList }
                        .scrollBounceBehavior(.basedOnSize)
                }
            }
            .background(.background.secondary, in: shape)
            .clipShape(shape)
            providerControls
                .padding(.horizontal, 12)
        }
        .padding(20)
        .background(.background)
        .onChange(of: accounts.map(\.id), initial: true) { _, ids in
            if !ids.contains(selection ?? "") { selection = ids.first }
        }
        .sheet(item: $connectionRequest) { request in
            let connection = request.connection
            let canConnect = request.reconnect
                ? store.canManageProviders && store.connections.contains { $0.id == connection.id && $0.manageable }
                : (request.suggestedName == nil ? store.connectableProviders : available).contains { $0.id == connection.id }
            ProviderConnectionSheet(providerName: request.reconnect ? connection.name : (connection.kind?.name ?? connection.name),
                                    authentication: connection.authentication, suggestedName: request.suggestedName,
                                    canConnect: canConnect) { key, name in
                if request.reconnect { store.reconnectProvider(connection.id, credential: key) }
                else { store.connect(providerID: connection.id, credential: key, displayName: name) }
            }
        }
        .alert("Rename Provider", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } }
        ), presenting: renaming) { connection in
            TextField("Name", text: $displayName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { store.renameProvider(connection.id, displayName: displayName) }
                .disabled(ProviderConnection.validDisplayName(displayName) == nil)
        }
        .confirmationDialog("Remove \(store.pendingProviderRemoval?.name ?? "Provider")?", isPresented: Binding(
            get: { store.pendingProviderRemoval != nil },
            set: { if !$0 { store.cancelProviderRemoval() } }
        ), titleVisibility: .visible, presenting: store.pendingProviderRemoval) { removal in
            Button("Stop Sessions and Remove Provider", role: .destructive) { store.confirmProviderRemoval(providerID: removal.id) }
            Button("Cancel", role: .cancel) { store.cancelProviderRemoval() }
        } message: { _ in
            Text("This stops ALL running sessions using this provider, including sessions in other windows or devices. Sessions using other providers continue. Conversation history is kept, and you can choose another provider’s model later.")
        }
        .alert("Provider Connection", isPresented: Binding(
            get: { store.connectionError != nil },
            set: { if !$0 { store.connectionError = nil } }
        )) {
            Button("OK", role: .cancel) { store.connectionError = nil }
        } message: {
            Text(store.connectionError ?? "")
        }
    }

    private var providerList: some View {
        VStack(spacing: 0) {
            ForEach(accounts) { connection in
                Button { selection = connection.id } label: {
                    HStack(spacing: 10) {
                        Image(systemName: connection.authentication == .apiKey ? "key" : "person.crop.circle")
                            .frame(width: 24)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(connection.name)
                            if connection.account == nil {
                                Text("Disconnected").font(.caption).foregroundStyle(.secondary)
                            } else if connection.authentication == .browser, let account = connection.account, !account.isEmpty {
                                Text(verbatim: account).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ProviderRowButtonStyle())
                .background(selection == connection.id ? Color.primary.opacity(0.08) : Color.clear)
                .accessibilityAddTraits(selection == connection.id ? [.isSelected] : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Provider accounts")
    }

    private var addProviderLabel: some View {
        Image(systemName: "plus").frame(width: 16, height: 18)
    }

    private var moreProviderLabel: some View {
        Image(systemName: "ellipsis").frame(width: 16, height: 18)
    }

    private var providerControls: some View {
        HStack {
            Spacer(minLength: 0)
            ControlGroup {
                Button {
                    guard let selection else { return }
                    store.disconnect(providerID: selection)
                } label: { Image(systemName: "minus").frame(width: 16, height: 18) }
                .disabled(!store.canManageProviders || selectedAccount?.manageable != true)
                .help("Remove Provider")
                .accessibilityLabel("Remove Provider")
                Group {
                    if available.isEmpty {
                        // A disabled Menu in a ControlGroup keeps its enabled appearance.
                        // Use the same native button state as the remove segment instead.
                        Button {} label: { addProviderLabel }
                            .disabled(true)
                    } else {
                        Menu {
                            ForEach(available) { connection in
                                Button(connection.kind?.name ?? connection.name) {
                                    let suggestion = store.suggestedProviderName(for: connection)
                                    if suggestion != nil || connection.authentication == .apiKey {
                                        connectionRequest = ConnectionRequest(connection: connection, suggestedName: suggestion)
                                    } else { store.connect(providerID: connection.id) }
                                }
                            }
                        } label: { addProviderLabel }
                        .menuIndicator(.hidden)
                    }
                }
                .help("Add Provider")
                .accessibilityLabel("Add Provider")
                Group {
                    if store.canManageProviders, let account = selectedAccount {
                        Menu {
                            Button("Rename…") { displayName = account.name; renaming = account }
                            if account.manageable, account.kind != nil {
                                Button("Reconnect") {
                                    if account.authentication == .apiKey {
                                        connectionRequest = ConnectionRequest(connection: account, reconnect: true)
                                    } else { store.reconnectProvider(account.id) }
                                }
                            }
                        } label: { moreProviderLabel }
                        .menuIndicator(.hidden)
                    } else {
                        Button {} label: { moreProviderLabel }.disabled(true)
                    }
                }
                .help("Provider Actions")
                .accessibilityLabel("Provider Actions")
            }
            .fixedSize()
        }
        .controlSize(.small)
    }

}

/// Keep row selection separate from transient button press feedback.
private struct ProviderRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

struct ProviderConnectionSheet: View {
    let providerName: String
    let authentication: ProviderConnection.Authentication
    let suggestedName: String?
    let canConnect: Bool
    let connect: (String?, String?) -> Void
    @State private var key = ""
    @State private var name = ""
    private enum Field { case name, key }
    @FocusState private var focus: Field?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Connect \(providerName)").font(.headline)
            if suggestedName != nil {
                LabeledContent("Name") {
                    TextField("Name", text: $name)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .focused($focus, equals: .name)
                }
            }
            if authentication == .apiKey {
                SecureField("API key", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .key)
                    .autocorrectionDisabled()
                    .accessibilityLabel("API key")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { key = ""; dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(authentication == .apiKey ? "Connect" : "Continue") {
                    guard canConnect else { return }
                    let displayName = suggestedName == nil ? nil : ProviderConnection.validDisplayName(name)
                    guard suggestedName == nil || displayName != nil else { return }
                    let credential = authentication == .apiKey ? key : nil
                    key = ""
                    dismiss()
                    connect(credential, displayName)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canConnect || (suggestedName != nil && ProviderConnection.validDisplayName(name) == nil) ||
                          (authentication == .apiKey && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(24)
        .frame(width: 360)
        .onAppear {
            name = suggestedName ?? ""
            focus = authentication == .apiKey ? .key : .name
        }
        .onDisappear { key = "" }
    }
}
