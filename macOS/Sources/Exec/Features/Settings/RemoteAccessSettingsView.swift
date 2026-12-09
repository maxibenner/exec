import AppKit
import SwiftUI
import CoreImage.CIFilterBuiltins

struct RemoteAccessSettingsView: View {
    @Bindable var settings: RemoteAccessSettings
    @FocusState private var relayFocused: Bool
    @State private var invitation: PairingQRCode?
    @State private var error: String?
    @State private var busy = false
    @State private var revokePrompt = DeviceRevocationPrompt()
    private var api: AgentAPI { settings.api }
    private var status: AgentJSON { settings.status }
    var body: some View {
        Form {
            Section {
                LabeledContent("Remote access") {
                    if settings.knowsTogglePosition {
                        RemoteAccessSwitch(enabled: settings.enabled) { value in
                            relayFocused = false
                            Task { await settings.save(enabled: value); invitation = nil }
                        }
                        .fixedSize()
                    } else {
                        // No guessed off position while the first read is pending.
                        Color.clear.frame(width: 38, height: 22).accessibilityHidden(true)
                    }
                }
                TextField("Relay address", text: $settings.relay, prompt: Text(RemoteAccessSettings.defaultRelay))
                    .focused($relayFocused)
                    .background(RelayFocusDismissal(isFocused: relayFocused) { relayFocused = false })
                    .onSubmit { relayFocused = false }
                    .onChange(of: relayFocused) { _, focused in
                        if !focused { Task { await settings.save(); invitation = nil } }
                    }
                LabeledContent("Status") {
                    Text(settings.connection).foregroundStyle(settings.connectionColor)
                }
            } footer: {
                Text("Exec must remain open and the Mac awake. Exec attempts to connect devices directly using WebRTC, with a relay as fallback. You can also [host your own relay](https://github.com/maxibenner/exec/tree/main/relay)")
                    .tint(AppColors.systemAccent)
            }
            if status["enabled"].bool || !status["devices"].array.isEmpty {
                Section {
                    if status["devices"].array.isEmpty {
                        Text("No paired devices").foregroundStyle(.secondary)
                    }
                    ForEach(status["devices"].array, id: \.selfID) { device in
                        HStack {
                            Text(device["name"].string ?? "Device")
                            Spacer()
                            Button("Revoke") { requestRevocation(of: device["id"].string) }
                        }
                    }
                } header: {
                    Text("Paired Devices")
                } footer: {
                    if status["enabled"].bool {
                        VStack(alignment: .leading, spacing: 12) {
                            Button("Create Pairing QR Code") { perform {
                                let response = try await api.request("POST", "/v1/remote/invitations", .object([:]))
                                invitation = try PairingQRCode(response)
                            } }
                            .buttonStyle(.bordered)
                            .disabled(!status["connected"].bool)
                        }
                    }
                }
            }
            if let error = error ?? settings.error { Section { Text(error).foregroundStyle(.red).textSelection(.enabled) } }
        }
        .formStyle(.grouped)
        .disabled(busy || settings.saving || !settings.loaded)
        .background(WindowReference { revokePrompt.window = $0 })
        .mediaPopup(item: { invitation }, dismiss: { invitation = nil }) { code, _ in
            PairingQRCodePopup(code: code) { invitation = nil }
        }
        .task {
            do {
                try await settings.refresh()
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(2))
                    if !busy && !settings.saving {
                        let observedInvitation = invitation?.id
                        try await settings.refresh()
                        // An older poll must not dismiss a newly created invitation.
                        if !busy, observedInvitation == invitation?.id, !status["invitationActive"].bool {
                            invitation = nil
                        }
                    }
                    if let expiry = invitation?.expires, expiry <= Date().timeIntervalSince1970 { invitation = nil }
                }
            } catch is CancellationError {} catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .onDisappear {
            invitation = nil
            revokePrompt.cancel()
        }
    }

    private func requestRevocation(of id: String?) {
        guard let id, !id.isEmpty, !busy, settings.loaded, !settings.saving else { return }
        revokePrompt.present {
            perform {
                _ = try await api.request("DELETE", "/v1/remote/devices/\(id)")
                try await settings.refresh()
            }
        }
    }
    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true; error = nil
        Task { defer { busy = false }; do { try await action() } catch { self.error = error.localizedDescription } }
    }
}

/// Initialize the native control before mounting it. SwiftUI's switch can
/// otherwise animate from its default off position when the form row remounts.
private struct RemoteAccessSwitch: NSViewRepresentable {
    let enabled: Bool
    let onChange: (Bool) -> Void
    @Environment(\.isEnabled) private var isInteractive

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSwitch {
        let control = NSSwitch()
        control.state = enabled ? .on : .off
        control.setAccessibilityLabel("Remote access")
        control.target = context.coordinator
        control.action = #selector(Coordinator.changed(_:))
        return control
    }

    func updateNSView(_ control: NSSwitch, context: Context) {
        context.coordinator.onChange = onChange
        control.isEnabled = isInteractive
        let state: NSControl.StateValue = enabled ? .on : .off
        if control.state != state { control.state = state }
    }

    final class Coordinator: NSObject {
        var onChange: ((Bool) -> Void)?
        @objc func changed(_ control: NSSwitch) { onChange?(control.state == .on) }
    }
}

@MainActor private final class DeviceRevocationPrompt {
    weak var window: NSWindow?
    private var alert: NSAlert?

    func present(onConfirm: @escaping () -> Void) {
        guard alert == nil, let window, window.isVisible, window.attachedSheet == nil else { return }
        let prompt = DestructiveConfirmationAlert.revokeDevice()
        alert = prompt
        prompt.beginSheetModal(for: window) { [weak self] response in
            guard let self, self.alert === prompt else { return }
            self.alert = nil
            if response == .alertFirstButtonReturn { onConfirm() }
        }
    }

    func cancel() {
        guard let sheet = alert?.window else { return }
        alert = nil
        sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
    }
}

// Prepare both before presenting; redraws must not re-encode the invitation or replace its image.
struct PairingQRCode: Identifiable {
    let id = UUID()
    let text: String
    let image: NSImage
    let expires: TimeInterval?

    init(_ invitation: AgentJSON) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(invitation)
        let filter = CIFilter.qrCodeGenerator(); filter.message = data; filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output.transformed(by: .init(scaleX: 6, y: 6)), from: output.extent.applying(.init(scaleX: 6, y: 6))) else {
            throw ExecError("The pairing QR code could not be generated.")
        }
        text = String(decoding: data, as: UTF8.self)
        self.image = NSImage(cgImage: image, size: .init(width: image.width, height: image.height))
        expires = invitation["expires"].number
    }
}
private extension AgentJSON { var selfID: String { self["id"].string ?? "" } }
