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
                    ForEach(store.connections) { provider in
                        if provider.id != store.connections.first?.id { Divider() }
                        connection(provider)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(8)
            }
            if store.showsConnectionProgress { ProgressView().controlSize(.small).accessibilityLabel("Connecting provider") }
        }
        .sheet(item: $keyRequest) { provider in
            ProviderConnectionSheet(providerName: provider.name, authentication: provider.authentication,
                                    suggestedName: nil, canConnect: canConnect(provider)) { key, _ in
                store.connect(providerID: provider.id, credential: key)
            }
            .allowsQuitDuringOnboarding()
        }
        .alert("Provider Connection", isPresented: Binding(
            get: { store.connectionError != nil }, set: { if !$0 { store.connectionError = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(store.connectionError ?? "") }
    }

    private func connection(_ provider: ProviderConnection) -> some View {
        let connected = provider.account != nil
        return HStack(spacing: 12) {
            Image(systemName: provider.authentication == .apiKey ? "key.fill" : "person.crop.circle")
                .font(.title2).symbolRenderingMode(.hierarchical)
                .foregroundStyle(connected ? Color.accentColor : Color.secondary)
                .frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(provider.name).font(.headline)
                Text(provider.authentication == .apiKey ? "API key" : "Browser sign-in")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if connected {
                Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
            } else {
                Button("Connect…") {
                    if provider.authentication == .apiKey { keyRequest = provider }
                    else { store.connect(providerID: provider.id) }
                }
                .disabled(!canConnect(provider))
                .accessibilityLabel("Connect \(provider.name)")
            }
        }
    }

    private func canConnect(_ provider: ProviderConnection) -> Bool {
        store.connectableProviders.contains { $0.id == provider.id }
    }
}
