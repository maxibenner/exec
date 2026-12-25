#if canImport(ExecRemote)
import ExecRemote
#endif
import SwiftUI

struct SessionToolMenu: View {
    let conversation: ChatStore
    let library: ChatLibrary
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
            PermissionRows(permissions: Binding(get: { conversation.permissions }, set: conversation.setPermissions),
                           defaults: library.defaultPermissions) { capability in
                capability.tools.contains { availability.status(for: $0, query: query)?.available == true }
            }
            .controlSize(.regular)
            .padding(16)
            .frame(width: 380)
            .disabled(!isEnabled || !conversation.canSelectTools)
            .task(id: query) {
                await availability.observe(query: query, api: conversation.provider.api)
            }
        }
    }
}

struct PermissionRows: View {
    @Binding var permissions: ToolPermissions
    let defaults: ToolPermissions
    let available: (ToolCapability) -> Bool
    var editingDefaults = false
    @State private var terminalConfirmation = false
    @State private var restoring = false

    var body: some View {
        VStack(spacing: 10) {
            if editingDefaults {
                HStack {
                    Text("Preset")
                    Spacer()
                    Menu(permissions.preset?.label ?? "Custom") {
                        ForEach(PermissionPreset.allCases, id: \.self) { preset in
                            Button(preset.label) { permissions = permissions.restoring(ToolPermissions(preset)) }
                        }
                    }.frame(width: 178)
                }
                Divider()
            }
            ForEach(ToolCapability.allCases) { capability in
                let unavailable = !available(capability)
                HStack {
                    Label(capability.label, systemImage: capability.icon)
                        .labelStyle(.titleAndIcon)
                        .opacity(unavailable ? 0.35 : 1)
                    Spacer()
                    Picker(capability.label, selection: selection(for: capability)) {
                        ForEach(ToolPermission.allCases, id: \.self) { permission in
                            Text(permission.label).tag(Optional(permission))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 178)
                    .accessibilityIdentifier("permission-\(capability.rawValue)")
                    .accessibilityValue(permissions.isMixed(capability) ? "Mixed" : permissions[capability].label)
                }
                .disabled(unavailable && !editingDefaults)
            }
            Divider()
            HStack {
                Spacer()
                Button("Restore defaults") {
                    if defaults[.terminal] == .allow && permissions[.terminal] != .allow {
                        restoring = true
                        terminalConfirmation = true
                    } else {
                        permissions = permissions.restoring(defaults)
                    }
                }
                .disabled(permissions == permissions.restoring(defaults))
            }
        }
        .alert("Allow Terminal without asking?", isPresented: $terminalConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Allow", role: .destructive) {
                if restoring { permissions = permissions.restoring(defaults) }
                else { permissions[.terminal] = .allow }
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
                restoring = false
                terminalConfirmation = true
            } else {
                permissions[capability] = permission
            }
        })
    }
}
