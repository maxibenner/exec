import AppKit
import UserNotifications

@MainActor final class SessionNotifications: NSObject, UNUserNotificationCenterDelegate {
    private nonisolated static let sessionIDKey = "sessionID"
    private var pendingSessionID: UUID?
    weak var windows: SessionWindows? {
        didSet { openPendingSession() }
    }

    private struct Alert: Equatable {
        let operationID: UUID?
        let title: String

        init?(_ summary: SessionSummary) {
            guard !summary.unreadable else { return nil }
            operationID = summary.operationID
            if summary.hasStorageError || summary.operationState == "failed" {
                title = "Session failed"
            } else if summary.awaitingApproval {
                title = "Approval needed"
            } else if summary.parent == nil, summary.completedTurnID != nil {
                title = "Session finished"
            } else {
                return nil
            }
        }
    }

    private let isActive: @MainActor () -> Bool
    private let post: @MainActor (UNNotificationRequest) -> Void
    private var requestedAuthorization = false

    init(isActive: @escaping @MainActor () -> Bool = { NSApplication.shared.isActive },
         post: @escaping @MainActor (UNNotificationRequest) -> Void = { SessionNotifications.center?.add($0) }) {
        self.isActive = isActive
        self.post = post
    }

    private static var center: UNUserNotificationCenter? {
        // Unbundled SwiftPM executables have no notification identity.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return .current()
    }

    func registerForResponses() {
        Self.center?.delegate = self
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let sessionID = response.notification.request.content.userInfo[Self.sessionIDKey] as? String
        await handleResponse(actionIdentifier: response.actionIdentifier, sessionID: sessionID)
    }

    func handleResponse(actionIdentifier: String, sessionID: String?) {
        guard actionIdentifier == UNNotificationDefaultActionIdentifier,
              let sessionID, let id = UUID(uuidString: sessionID) else { return }
        // A click can launch Exec before the restored catalog and windows are ready.
        pendingSessionID = id
        openPendingSession()
    }

    private func openPendingSession() {
        guard let windows, let id = pendingSessionID else { return }
        pendingSessionID = nil
        guard windows.library.sessionList.contains(where: { $0.id == id && !$0.unreadable }) else { return }
        windows.openSession(id)
    }

    func requestAuthorizationIfNeeded() {
        guard !requestedAuthorization, isActive(), let center = Self.center else { return }
        requestedAuthorization = true
        // macOS remembers the user's choice and only prompts the first time.
        center.requestAuthorization(options: [.alert]) { _, _ in }
    }

    func catalogDidChange(from previous: [SessionSummary], to current: [SessionSummary]) {
        guard !isActive() else { return }
        let previousByID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        for summary in current {
            guard let alert = Alert(summary), alert != previousByID[summary.id].flatMap(Alert.init) else { continue }
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = summary.title
            content.userInfo = [Self.sessionIDKey: summary.id.uuidString]
            post(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
