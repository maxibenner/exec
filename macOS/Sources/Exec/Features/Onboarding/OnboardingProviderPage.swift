import SwiftUI

/// Offer a first connection without exposing account removal or renaming in the welcome flow.
struct OnboardingProviderPage: View {
    let store: ChatLibrary
    @State private var keyRequest: ProviderConnection?

    var body: some View {
        VStack(spacing: 10) {
            GroupBox {
                VStack(spacing: 12) {
                    if store.connections.isEmpty {
                        Text("No providers available").foregroundStyle(.secondary)
                    }
                    // Usually one pair, but named accounts can add more rows.
                    let providers = store.connections
                    ForEach(Array(stride(from: 0, to: providers.count, by: 2)), id: \.self) { index in
                        if index > 0 { Divider() }
                        if index + 1 < providers.count {
                            OnboardingColumns { connection(providers[index]) } trailing: { connection(providers[index + 1]) }
                        } else {
                            connection(providers[index])
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            if store.authenticating { ProgressView().controlSize(.small).accessibilityLabel("Connecting provider") }
        }
        .sheet(item: $keyRequest) { provider in
            ProviderConnectionSheet(providerName: provider.name, authentication: provider.authentication,
                                    suggestedName: nil, canConnect: canConnect(provider)) { key, _ in
                store.connect(providerID: provider.id, credential: key)
            }
        }
        .alert("Provider Connection", isPresented: Binding(
            get: { store.connectionError != nil }, set: { if !$0 { store.connectionError = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(store.connectionError ?? "") }
    }

    private func connection(_ provider: ProviderConnection) -> some View {
        VStack(spacing: 8) {
            Image(systemName: provider.authentication == .apiKey ? "key.fill" : "person.crop.circle")
                .font(.title).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(provider.name).font(.headline).multilineTextAlignment(.center)
            Text(provider.authentication == .apiKey ? "API key" : "Browser sign-in")
                .font(.subheadline).foregroundStyle(.secondary)
            Group {
                if provider.account != nil {
                    Label("Connected", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else {
                    Button("Connect…") {
                        if provider.authentication == .apiKey { keyRequest = provider }
                        else { store.connect(providerID: provider.id) }
                    }
                    .disabled(!canConnect(provider))
                    .accessibilityLabel("Connect \(provider.name)")
                }
            }
            .padding(.top, 5)
        }
    }

    private func canConnect(_ provider: ProviderConnection) -> Bool {
        store.connectableProviders.contains { $0.id == provider.id }
    }
}
