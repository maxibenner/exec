import SwiftUI
import ExecRemote

struct SessionPermissionsForm: View {
    @Binding var permissions: ToolPermissions
    let availability: [String: Bool]?
    @State private var terminalConfirmation = false

    var body: some View {
        Form {
            ForEach(ToolCapability.allCases) { capability in
                Picker(selection: selection(for: capability)) {
                    if permissions.isMixed(capability) {
                        Text("Mixed").tag(nil as ToolPermission?).disabled(true)
                    }
                    ForEach(ToolPermission.allCases, id: \.self) { permission in
                        Text(permission.label).tag(Optional(permission))
                    }
                } label: {
                    Label(capability.label, systemImage: capability.icon)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("permission-\(capability.rawValue)")
                .accessibilityValue(permissions.isMixed(capability) ? "Mixed" : permissions[capability].label)
                .disabled(!capability.tools.contains { availability == nil || availability?[$0] == true })
            }
        }
        .navigationTitle("Permissions")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Allow Terminal without asking?", isPresented: $terminalConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Terminal", role: .destructive) { permissions[.terminal] = .allow }
        } message: { Text(terminalWarning) }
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

private let terminalWarning = "Commands can change or delete files and run programs on the host without further approval in this session."

struct ApprovalActions: View {
    let store: RemoteStore
    let target: RemoteStore.ApprovalTarget?
    let isTerminal: Bool
    @State private var confirmTerminal = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { actions }.fixedSize(horizontal: true, vertical: false)
            VStack { actions }
        }
        .font(.subheadline)
        .alert("Allow Terminal without asking?", isPresented: $confirmTerminal) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Terminal", role: .destructive) { respond(.allowForSession) }
        } message: { Text(terminalWarning) }
    }

    @ViewBuilder private var actions: some View {
        Button("Always deny", role: .destructive) { respond(.alwaysDeny) }
        Button("Allow for session") {
            if isTerminal { confirmTerminal = true }
            else { respond(.allowForSession) }
        }
        Button("Allow once") { respond(.allowOnce) }.buttonStyle(.borderedProminent)
    }

    private func respond(_ choice: RemoteStore.ApprovalChoice) {
        if let target { Task { await store.approve(target, choice: choice) } }
    }
}
