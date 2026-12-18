import AppKit
import ServiceManagement

@MainActor final class QuickAssistReceiver: NSObject {
    private let helperID = (Bundle.main.bundleIdentifier ?? "") + ".QuickAssist"
    private var capture: Task<ImageAttachment, Error>?
    private var target: NSScreen?
    var hasPendingRequest: Bool { capture != nil }
    weak var windows: SessionWindows? { didSet { presentIfReady() } }

    func start() {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(receive(_:)), name: Notification.Name(helperID + ".invoke"),
            object: nil, suspensionBehavior: .deliverImmediately
        )
        receive(nil)
    }

    // A distributed notification is only a wakeup. Consume a recent helper request
    // once, including when Exec was launched before the library was ready.
    @objc private func receive(_ notification: Notification?) {
        guard SMAppService.loginItem(identifier: helperID).status == .enabled,
              let defaults = UserDefaults(suiteName: helperID),
              let request = defaults.dictionary(forKey: "quickAssistRequest") else { return }
        defaults.removeObject(forKey: "quickAssistRequest")
        defaults.synchronize()
        guard capture == nil, let time = request["time"] as? Date, (-10...0).contains(time.timeIntervalSinceNow),
              let id = request["display"] as? CGDirectDisplayID,
              let screen = NSScreen.screens.first(where: {
                  $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == id
              }) else { return }
        windows?.library.current.provider.api.desktop.annotations.invalidate()
        target = screen
        capture = Task {
            let result = try await ScreenshotCapture.capture(.init(target: .desktop, window_id: 0), displayID: id)
            guard let image = result.image else { throw ExecError("No screen image was captured.") }
            return image
        }
        presentIfReady()
    }

    private func presentIfReady() {
        guard let windows, let capture, let target else { return }
        self.target = nil
        Task {
            defer { self.capture = nil }
            do {
                let image = try await capture.value
                guard self.windows === windows else { return }
                try windows.openQuickAssist(image: image, screen: target)
                NSApp.activate()
            } catch {
                NSApp.activate()
                NSAlert(error: error).runModal()
                if windows.mainWindow?.isVisible != true { windows.showMainWindow() }
            }
        }
    }
}
