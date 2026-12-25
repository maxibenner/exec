#if canImport(ExecRemote)
import ExecRemote
#endif
import SwiftUI

struct SessionToolMenu: View {
    let conversation: ChatStore
    @Environment(\.isEnabled) private var isEnabled
    @State private var isPresented = false
    @State private var availability = ToolAvailabilityObserver()

    var body: some View {
        let query = conversation.toolAvailabilityQuery
        Button {
            isPresented.toggle()
        } label: {
            Label("Session permissions", systemImage: "slider.horizontal.3")
        }
        .help("Session permissions")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            PermissionRows(permissions: Binding(get: { conversation.permissions }, set: conversation.setPermissions)) { capability in
                capability.tools.contains { availability.status(for: $0, query: query)?.available == true }
            }
            .controlSize(.regular)
            .padding(16)
            .frame(width: 300)
            .disabled(!isEnabled || !conversation.canSelectTools)
            .task(id: query) {
                await availability.observe(query: query, api: conversation.provider.api)
            }
        }
    }
}

struct PermissionRows: View {
    @Binding var permissions: ToolPermissions
    let available: (ToolCapability) -> Bool
    var editingDefaults = false
    @State private var terminalConfirmation = false

    var body: some View {
        VStack(spacing: 10) {
            ForEach(ToolCapability.allCases) { capability in
                let unavailable = !available(capability)
                HStack {
                    Label(capability.label, systemImage: capability.icon)
                        .labelStyle(.titleAndIcon)
                        .opacity(unavailable ? 0.35 : 1)
                    Spacer()
                    Picker(capability.label, selection: selection(for: capability)) {
                        if permissions.isMixed(capability) {
                            Text("Mixed").tag(nil as ToolPermission?).disabled(true)
                        }
                        ForEach(ToolPermission.allCases, id: \.self) { permission in
                            Text(permission.label).tag(Optional(permission))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .accessibilityIdentifier("permission-\(capability.rawValue)")
                    .accessibilityValue(permissions.isMixed(capability) ? "Mixed" : permissions[capability].label)
                }
                .disabled(unavailable && !editingDefaults)
            }
        }
        .alert("Allow Terminal without asking?", isPresented: $terminalConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Allow", role: .destructive) {
                permissions[.terminal] = .allow
            }
        } message: {
            Text("Commands can modify or delete files and access sensitive information without further approval.")
        }
    }

    private func selection(for capability: ToolCapability) -> Binding<ToolPermission?> {
        Binding(get: {
            permissions.isMixed(capability) ? nil : permissions[capability]
        }, set: { permission in
            guard let permission else { return }
            if capability == .terminal && permission == .allow {
                terminalConfirmation = true
            } else {
                permissions[capability] = permission
            }
        })
    }
}
