import SwiftUI

struct ModelsAndToolsSettingsView: View {
    let store: ChatLibrary
    private var connected: [ProviderConnection] { store.connectedProviders }

    var body: some View {
        @Bindable var settings = store
        Form {
            Section("Generated Titles") {
                Toggle("Automatic session titles", isOn: $settings.automaticTitles)
                    .disabled(store.authenticating || connected.isEmpty)
                    .tint(AppColors.systemAccent).accentColor(AppColors.systemAccent)
            }
            providerSettings
            Section("Welcome") {
                Toggle("Show onboarding", isOn: $settings.showOnboardingOnLaunch)
                    .tint(AppColors.systemAccent).accentColor(AppColors.systemAccent)
            }
        }
        .formStyle(.grouped)
    }

    private var providerSettings: some View {
        @Bindable var settings = store
        return Group {
            if connected.isEmpty {
                Section { Text("No providers connected").foregroundStyle(.secondary) }
            }
            Section {
                if !connected.isEmpty {
                    Picker("New chat model", selection: Binding(
                        get: { store.effectiveDefaultModel }, set: { store.defaultModel = $0 }
                    )) {
                        Text(store.models.isEmpty ? "No models available" : "Automatic").tag("")
                        ModelPickerOptions(groups: store.modelGroups)
                    }
                    .disabled(store.models.isEmpty)
                    if store.defaultSessionModel?.efforts.isEmpty == false {
                        Picker("Default reasoning", selection: Binding(
                            get: { store.effectiveDefaultEffort }, set: { store.setDefaultEffort($0) }
                        )) {
                            Text("Model default").tag(String?.none)
                            ForEach(store.defaultSessionModel?.efforts ?? []) { effort in
                                Text(effort.name).tag(Optional(effort.id))
                            }
                        }
                    }
                }
                Toggle("Auto mode", isOn: $settings.defaultAutoApproveTools)
                    .tint(AppColors.systemAccent).accentColor(AppColors.systemAccent)
            } header: {
                Text("New Chats")
            }
        }
        .disabled(store.authenticating || connected.isEmpty)
    }
}
