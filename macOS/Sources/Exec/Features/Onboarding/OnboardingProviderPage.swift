import SwiftUI

/// Offer a first connection without exposing account removal or renaming in the welcome flow.
struct OnboardingProviderPage: View {
    let store: ChatLibrary
    @State private var keyRequest: ProviderConnection?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(store.connections) { provider in
                    GroupBox {
                        HStack(spacing: 12) {
                            Image(systemName: provider.authentication == .apiKey ? "key" : "person.crop.circle")
                                .font(.title2).foregroundStyle(.secondary).frame(width: 30)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(provider.name).font(.headline)
                                Text(provider.authentication == .apiKey ? "API key" : "Browser sign-in")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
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
                        .padding(8)
                    }
                }
                if store.connections.isEmpty { Text("No providers available").foregroundStyle(.secondary) }
                if store.authenticating { ProgressView().controlSize(.small).accessibilityLabel("Connecting provider") }
            }
            .padding(24)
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

    private func canConnect(_ provider: ProviderConnection) -> Bool {
        store.connectableProviders.contains { $0.id == provider.id }
    }
}
