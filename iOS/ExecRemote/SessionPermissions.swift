import SwiftUI
import ExecRemote

struct SessionPermissionsForm: View {
    @Binding var permissions: ToolPermissions
    let defaults: ToolPermissions
    let availability: [String: Bool]?
    @State private var pendingTerminalGrant: ToolPermissions?

    var body: some View {
        Form {
            Section {
                Menu {
                    ForEach(PermissionPreset.allCases, id: \.self) { preset in
                        Button(preset.label) { apply(ToolPermissions(preset)) }
                    }
                } label: {
                    LabeledContent("Preset", value: permissions.preset?.label ?? "Custom")
                }
            }
            Section {
                ForEach(ToolCapability.allCases) { capability in
                    row(capability)
                        .disabled(!capability.tools.contains { availability == nil || availability?[$0] == true })
                }
            }
            Button("Restore Defaults") { apply(defaults) }
                .disabled(permissions == defaults)
        }
        .navigationTitle("Permissions")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Allow Terminal without asking?", isPresented: Binding(
            get: { pendingTerminalGrant != nil }, set: { if !$0 { pendingTerminalGrant = nil } }
        )) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Terminal", role: .destructive) {
                if let pendingTerminalGrant { permissions = pendingTerminalGrant }
            }
        } message: { Text(terminalWarning) }
    }

    private func row(_ capability: ToolCapability) -> some View {
        let mixed = permissions.isMixed(capability)
        let selection = Binding<ToolPermission?>(get: { mixed ? nil : permissions[capability] }, set: { value in
            guard let value else { return }
            var next = permissions
            next[capability] = value
            apply(next)
        })
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(capability.label, systemImage: capability.icon)
                if mixed { Spacer(); Text("Mixed").foregroundStyle(.secondary) }
            }
            Picker(capability.label, selection: selection) {
                ForEach(ToolPermission.allCases, id: \.self) { permission in
                    Text(permission.label).tag(Optional(permission))
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("permission-\(capability.rawValue)")
        }
        .padding(.vertical, 4)
    }

    private func apply(_ value: ToolPermissions) {
        let value = permissions.restoring(value)
        if permissions[.terminal] != .allow && value[.terminal] == .allow {
            pendingTerminalGrant = value
        } else {
            permissions = value
        }
    }
}

private let terminalWarning = "Commands can change or delete files and run programs on the host without further approval in this session."

struct SessionPermissionsSheet: View {
    let store: RemoteStore
    let conversationID: String
    @Environment(\.dismiss) private var dismiss
    @State private var original: ToolPermissions
    @State private var draft: ToolPermissions

    init(store: RemoteStore, conversationID: String) {
        self.store = store
        self.conversationID = conversationID
        let permissions = ToolPermissions(snapshot: store.snapshot)
        _original = State(initialValue: permissions)
        _draft = State(initialValue: permissions)
    }

    var body: some View {
        let snapshot = store.snapshot
        let model = snapshot["configuration"]["model"].string ?? snapshot["model"].string ?? ""
        let request = store.toolAvailabilityRequest(model: .object(["id": .string(model)]),
                                                     settings: snapshot["configuration"]["settings"])
        let editable = store.canEditPermissions(conversationID)
        let stale = ToolPermissions(snapshot: snapshot) != original
        NavigationStack {
            SessionPermissionsForm(permissions: $draft, defaults: RemoteSessionCreation.ToolSelection(library: store.library).defaults,
                                   availability: store.toolAvailability(for: request))
                .disabled(!editable || stale)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { dismiss() }
                            .disabled(store.isUpdatingConversation(conversationID))
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            let changes = draft
                            Task { await store.savePermissions(changes, for: conversationID, replacing: original) { dismiss() } }
                        }
                        .disabled(!editable || stale || draft == original)
                    }
                }
                .overlay(alignment: .bottom) {
                    if stale {
                        Text("Permissions changed on the host. Reopen to edit.")
                            .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    } else {
                        SessionNotice(message: Binding(get: { store.visibleError }, set: { _ in store.error = nil }))
                    }
                }
        }
        .interactiveDismissDisabled(store.isUpdatingConversation(conversationID))
        .task(id: request) { await store.refreshToolAvailability(request) }
    }
}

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
