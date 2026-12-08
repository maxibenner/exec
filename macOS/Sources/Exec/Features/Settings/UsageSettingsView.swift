import SwiftUI

struct UsageSettingsView: View {
    let store: ChatLibrary
    private var connected: [ProviderConnection] { store.connectedProviders }

    var body: some View {
        Form {
            if connected.isEmpty {
                Section { Text("No providers connected").foregroundStyle(.secondary) }
            }
            ForEach(connected) { connection in
                Section(connection.name) {
                    if connection.balanceIdentity != nil {
                        AccountBalanceRow(store: store, providerID: connection.id)
                    } else if connection.kind == .openai {
                        let report = store.accountUsageReport(for: connection.id)
                        AccountUsageLabel(usage: report?.usage, fetchedAt: report?.fetchedAt)
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel("\(connection.name) remaining usage")
                            .task(id: store.settingsTab == .usage && !store.authenticating) {
                                guard store.settingsTab == .usage else { return }
                                await store.refreshAccountUsage(for: connection.id)
                            }
                    } else {
                        Text("Usage unavailable").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
