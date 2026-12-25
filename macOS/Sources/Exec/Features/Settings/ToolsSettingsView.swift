#if canImport(ExecRemote)
import ExecRemote
#endif
import SwiftUI

struct ToolsSettingsView: View {
    let store: ChatLibrary
    @State private var availability = ToolAvailabilityObserver()

    var body: some View {
        let query = store.defaultToolAvailabilityQuery
        Form {
            Section("New Sessions") {
                PermissionRows(permissions: Binding(get: { store.defaultPermissions }, set: store.setDefaultPermissions),
                               defaults: ToolPermissions(.standard), available: { capability in
                    capability.tools.contains { availability.status(for: $0, query: query)?.available != false }
                }, editingDefaults: true)
                .padding(.vertical, 4)
            }
        }
        .formStyle(.grouped)
        .task(id: query) {
            await availability.observe(query: query, api: store.toolAvailabilityAPI)
        }
    }
}
