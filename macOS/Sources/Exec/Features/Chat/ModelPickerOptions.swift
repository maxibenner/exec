import SwiftUI

struct ProviderModelGroup: Identifiable {
    let id: String
    let name: String
    let models: [ChatModel]

    func label(for model: ChatModel, showProvider: Bool) -> String {
        showProvider ? "\(model.name) — \(name)" : model.name
    }
}

/// All model menus use the library's authenticated catalog, never saved IDs.
struct ModelPickerOptions: View {
    let groups: [ProviderModelGroup]

    var body: some View {
        ForEach(groups) { group in
            ForEach(group.models) { Text(group.label(for: $0, showProvider: groups.count > 1)).tag($0.id) }
        }
    }
}
