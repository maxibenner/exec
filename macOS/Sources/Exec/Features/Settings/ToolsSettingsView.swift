#if canImport(ExecRemote)
import ExecRemote
#endif
import SwiftUI

struct ToolsSettingsView: View {
    let store: ChatLibrary

    var body: some View {
        Form {
            Section("New Sessions") {
                DefaultPermissionRows(store: store)
                    .padding(.vertical, 4)
            }
        }
        .formStyle(.grouped)
    }
}

struct DefaultPermissionRows: View {
    let store: ChatLibrary
    @State private var availability = ToolAvailabilityObserver()

    var body: some View {
        let query = store.defaultToolAvailabilityQuery
        PermissionRows(permissions: Binding(get: { store.defaultPermissions }, set: store.setDefaultPermissions),
                       available: { capability in
            capability.tools.contains { availability.status(for: $0, query: query)?.available != false }
        }, editingDefaults: true)
        .task(id: query) {
            await availability.observe(query: query, api: store.toolAvailabilityAPI)
        }
    }
}
