import SwiftUI

/// Standard macOS account list. Removing and adding a provider is the only
/// credential replacement flow; credential entry stays in a transient sheet.
struct ProviderSettingsView: View {
    let store: ChatLibrary
    @State private var selection: String?
    @State private var adding: ProviderConnection?

    private var connected: [ProviderConnection] { store.connections.filter { $0.account != nil } }
    private var available: [ProviderConnection] { store.connections.filter { $0.account == nil } }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if connected.isEmpty {
                    Text("No providers connected").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(12)
                } else {
                    providerList
                }
            }
            .background(.background.secondary, in: shape)
            .clipShape(shape)
            providerControls
                .padding(.horizontal, 12)
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(.background)
        .onChange(of: connected.map(\.id)) { _, ids in
            if !ids.contains(selection ?? "") { selection = ids.first }
        }
        .sheet(item: $adding) { connection in
            ProviderConnectionSheet(providerName: connection.name, authentication: connection.authentication,
                                    canConnect: !store.accountBusy && store.canNavigate) { key in
                store.connect(providerID: connection.id, credential: key)
            }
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
        // This short account list sizes itself from its rows, including padding.
        // There is no scroll container or separate height to keep in sync.
        VStack(spacing: 0) {
            ForEach(connected) { connection in
                Button { selection = connection.id } label: {
                    HStack(spacing: 10) {
                        Image(systemName: connection.authentication == .apiKey ? "key" : "person.crop.circle")
                            .frame(width: 24)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(connection.name)
                            if connection.authentication == .browser, let account = connection.account, !account.isEmpty {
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
        .accessibilityLabel("Connected providers")
    }

    private var addProviderLabel: some View {
        Image(systemName: "plus").frame(width: 16, height: 18)
    }

    private var providerControls: some View {
        HStack {
            Spacer(minLength: 0)
            ControlGroup {
                Button {
                    guard let selection else { return }
                    store.disconnect(providerID: selection)
                } label: { Image(systemName: "minus").frame(width: 16, height: 18) }
                .disabled(!store.canDisconnectProvider || !connected.contains { $0.id == selection })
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
                                Button(connection.name) {
                                    if connection.authentication == .apiKey { adding = connection }
                                    else { store.connect(providerID: connection.id) }
                                }
                            }
                        } label: { addProviderLabel }
                        .menuIndicator(.hidden)
                    }
                }
                .disabled(store.accountBusy || !store.canNavigate)
                .help("Add Provider")
                .accessibilityLabel("Add Provider")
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
    var authentication: ProviderConnection.Authentication = .apiKey
    var canConnect = true
    let connect: (String?) -> Void
    @State private var key = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Connect \(providerName)").font(.headline)
            if authentication == .apiKey {
                SecureField("API key", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .autocorrectionDisabled()
                    .accessibilityLabel("API key")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { key = ""; dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(authentication == .apiKey ? "Connect" : "Continue") {
                    guard canConnect else { return }
                    let credential = authentication == .apiKey ? key : nil
                    key = ""
                    dismiss()
                    connect(credential)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canConnect || (authentication == .apiKey && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(24)
        .frame(width: 360)
        .onAppear { focused = authentication == .apiKey }
        .onDisappear { key = "" }
    }
}
