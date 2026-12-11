import SwiftUI

struct OnboardingToolsPage: View {
    let store: ChatLibrary
    @State private var availability = ToolAvailabilityObserver()

    var body: some View {
        let query = store.defaultToolAvailabilityQuery
        GroupBox {
            OnboardingColumns {
                section(.inspect, query: query)
            } trailing: {
                VStack(alignment: .leading, spacing: 16) {
                    section(.modify, query: query)
                    section(.execute, query: query)
                }
            }
            .padding(.vertical, 8)
        }
        .task(id: query) { await availability.observe(query: query, api: store.toolAvailabilityAPI) }
    }

    private func section(_ group: SessionTool.Group, query: ToolAvailabilityQuery) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(group.rawValue).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(SessionTool.all.filter { $0.group == group }) { tool in
                DefaultToolToggle(store: store, tool: tool,
                                  unavailable: availability.status(for: tool.name, query: query)?.available == false)
                    .labelStyle(.titleOnly)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
