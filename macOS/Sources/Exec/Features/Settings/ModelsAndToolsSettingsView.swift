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
            if !connected.isEmpty {
                Section {
                    ForEach(connected.filter { $0.webSearch != .model }) { connection in
                        if case .service(let name) = connection.webSearch {
                            LabeledContent(connection.name, value: name)
                        } else {
                            LabeledContent(connection.name, value: "Unavailable")
                        }
                    }
                    if connected.contains(where: { $0.webSearch == .model }) {
                        if store.searchModels.isEmpty {
                            LabeledContent("Search model", value: "Unavailable")
                        } else {
                            Picker("Search model", selection: Binding(
                                get: { store.effectiveSearchModel }, set: { store.searchModel = $0 }
                            )) {
                                Text("Automatic").tag("")
                                ModelPickerOptions(groups: store.groupedModels(store.searchModels))
                            }
                        }
                    }
                } header: {
                    Text("Web Search")
                } footer: {
                    Text("A search model override only applies to chats using the same account.")
                }
            }
        }
        .disabled(store.authenticating || connected.isEmpty)
    }
}
