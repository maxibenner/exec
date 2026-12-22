import AppKit
import Combine
import ServiceManagement
import SwiftUI

struct QuickAssistSettingsSection: View {
    private let helperID: String
    private let defaults: UserDefaults
    private let service: SMAppService
    @State private var status: SMAppService.Status = .notRegistered
    @State private var shortcut = 0
    @State private var conflict = false
    @State private var registrationError: String?

    init?() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let helperID = bundleID + ".QuickAssist"
        guard let defaults = UserDefaults(suiteName: helperID) else { return nil }
        self.helperID = helperID
        self.defaults = defaults
        service = .loginItem(identifier: helperID)
    }

    var body: some View {
        Section("Quick Assist") {
            Toggle("Enable Quick Assist at login", isOn: Binding(
                get: { status == .enabled || status == .requiresApproval },
                set: setEnabled
            ))
            .tint(AppColors.systemAccent).accentColor(AppColors.systemAccent)

            if status == .requiresApproval {
                LabeledContent("Quick Assist needs approval") {
                    Button("Open Login Items") {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                }
            }
            if let registrationError {
                Text(registrationError).foregroundStyle(.red)
            }

            Picker("Global shortcut", selection: Binding(get: { shortcut }, set: setShortcut)) {
                Text("⌥ Space").tag(0)
                Text("⌃⌥ Space").tag(1)
                Text("⌃⇧ Space").tag(2)
            }
            if status == .enabled && conflict {
                Label("This shortcut is already in use. Choose another shortcut.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name(helperID + ".status"))) { _ in
            conflict = defaults.bool(forKey: "quickAssistConflict")
        }
    }

    private func refresh() {
        status = service.status
        shortcut = defaults.integer(forKey: "quickAssistShortcut")
        conflict = defaults.bool(forKey: "quickAssistConflict")
    }

    private func setEnabled(_ enabled: Bool) {
        registrationError = nil
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            registrationError = error.localizedDescription
        }
        refresh()
    }

    private func setShortcut(_ value: Int) {
        shortcut = value
        conflict = false
        defaults.set(value, forKey: "quickAssistShortcut")
        defaults.synchronize()
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(helperID + ".reload"), object: nil, userInfo: nil, deliverImmediately: true
        )
    }
}
