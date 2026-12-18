import AppKit
import Carbon.HIToolbox

@main
@MainActor
final class QuickAssist: NSObject {
    private static let shared = QuickAssist()
    private let helperID = Bundle.main.bundleIdentifier!
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    static func main() {
        let app = NSApplication.shared
        DistributedNotificationCenter.default().addObserver(
            shared, selector: #selector(reload(_:)), name: shared.notification("reload"),
            object: nil, suspensionBehavior: .deliverImmediately
        )
        let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            // AppKit draws bottom-up. Match the three accents in the Exec icon.
            for (y, accentX) in [(13, 7), (7, 13), (1, 1)] {
                for x in [1, 7, 13] {
                    NSColor.black.withAlphaComponent(x == accentX ? 1 : 0.6).setFill()
                    NSBezierPath(ovalIn: NSRect(x: x, y: y, width: 4, height: 4)).fill()
                }
            }
            return true
        }
        icon.isTemplate = true
        if let button = shared.item.button {
            button.image = icon
            button.setAccessibilityLabel("Open Exec Quick Assist")
            button.toolTip = "Exec Quick Assist"
            button.target = shared
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.action = #selector(statusItemClicked(_:))
        }
        shared.reload(nil)
        app.run()
    }

    private func notification(_ suffix: String) -> Notification.Name {
        Notification.Name("\(helperID).\(suffix)")
    }

    private func post(_ suffix: String) {
        DistributedNotificationCenter.default().postNotificationName(
            notification(suffix), object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    @objc private func reload(_ notification: Notification?) {
        let defaults = UserDefaults.standard
        let modifiers: Int
        switch defaults.integer(forKey: "quickAssistShortcut") {
        case 1: modifiers = controlKey | optionKey
        case 2: modifiers = controlKey | shiftKey
        default: modifiers = optionKey
        }
        let conflict = !register(modifiers: UInt32(modifiers))
        defaults.set(conflict, forKey: "quickAssistConflict")
        defaults.synchronize() // Publish the domain change before the parent reads it.
        post("status")
    }

    private func register(modifiers: UInt32) -> Bool {
        let target = GetApplicationEventTarget()
        if handler == nil {
            var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                        eventKind: UInt32(kEventHotKeyPressed))
            guard InstallEventHandler(target, { _, _, _ in
                MainActor.assumeIsolated { QuickAssist.shared.invoke() }
                return noErr
            }, 1, &pressed, nil, &handler) == noErr else { return false }
        }
        if let hotKey {
            guard UnregisterEventHotKey(hotKey) == noErr else { return false }
            self.hotKey = nil
        }
        let keyID = EventHotKeyID(signature: 0x45585141, id: 1) // EXQA
        return RegisterEventHotKey(UInt32(kVK_Space), modifiers, keyID, target, 0, &hotKey) == noErr
    }

    @objc private func statusItemClicked(_ button: NSStatusBarButton) {
        let event = NSApp.currentEvent
        guard event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true else {
            invoke()
            return
        }
        let menu = NSMenu()
        let quit = menu.addItem(withTitle: "Quit Exec Helper", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: button.bounds.maxY), in: button)
    }

    private func invoke() {
        // Parent.app/Contents/Library/LoginItems/QuickAssist.app
        var parent = Bundle.main.bundleURL
        for _ in 0..<4 { parent.deleteLastPathComponent() }
        guard let id = Bundle(url: parent)?.bundleIdentifier, id + ".QuickAssist" == helperID else { return }
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }),
              let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        let defaults = UserDefaults.standard
        defaults.set(["display": display, "time": Date()] as [String: Any], forKey: "quickAssistRequest")
        defaults.synchronize()
        if NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.isFinishedLaunching }) {
            post("invoke")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: parent, configuration: configuration) { app, _ in
            guard app != nil else { return }
            Task { @MainActor in self.post("invoke") }
        }
    }
}
