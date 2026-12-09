import Foundation
import Observation
import ExecRemote

/// Store-owned, not view-owned: resident hidden sessions observe every response
/// gap too. Reopening a transcript must not restart an already elapsed delay.
@MainActor @Observable final class ThinkingIndicatorLifecycle {
    private(set) var visible: Set<String> = []
    @ObservationIgnored private var gaps: [String: Gap] = [:]
    private struct Gap {
        let operationID: String
        let token: UUID
        let task: Task<Void, Never>?
    }
    private let sleep: @Sendable (Double) async throws -> Void

    init(sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.sleep = sleep
    }

    static func operation(in snapshot: RemoteJSON) -> String? {
        guard snapshot["operation"]["state"].string == "running", snapshot["approval"] == .null,
              let operationID = snapshot["operation"]["id"].string else { return nil }
        // Only a reported phase can override visible streaming prose, not elapsed time or a proposed tool name.
        if snapshot["responseGap"].bool || snapshot["generatingToolArguments"].bool ||
            snapshot["activeToolCallID"].string?.isEmpty == false { return operationID }
        let hasStreamingText = snapshot["messages"].array.contains {
            $0["role"].string == "assistant" && $0["status"].string == "streaming" &&
                !($0["text"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return hasStreamingText ? nil : operationID
    }

    func update(_ snapshot: RemoteJSON, suppressed: Bool = false, connected: Bool = true) {
        guard let id = snapshot["id"].string else { return }
        let operation = suppressed ? nil : Self.operation(in: snapshot)
        // Offline navigation can reapply a resident snapshot. Keep only activity that
        // was actually displayed for this operation; never start a gap from stale data.
        if !connected {
            if !visible.contains(id) || gaps[id]?.operationID != operation { remove(id) }
            return
        }
        if let operation, snapshot["activeToolCallID"].string?.isEmpty == false {
            if gaps[id]?.operationID != operation || !visible.contains(id) {
                remove(id)
                gaps[id] = Gap(operationID: operation, token: UUID(), task: nil)
                visible.insert(id)
            }
            return
        }
        guard gaps[id]?.operationID != operation else { return }
        remove(id)
        guard let operation else { return }
        let token = UUID()
        let task = Task { @MainActor [weak self, sleep] in
            do { try await sleep(0.5) } catch { return }
            guard !Task.isCancelled, let self, self.gaps[id]?.token == token else { return }
            self.visible.insert(id)
        }
        gaps[id] = Gap(operationID: operation, token: token, task: task)
    }

    func remove(_ id: String) {
        gaps.removeValue(forKey: id)?.task?.cancel()
        visible.remove(id)
    }

    func retain(_ isResident: (String) -> Bool) {
        for id in Set(gaps.keys).union(visible) where !isResident(id) { remove(id) }
    }

    func cancelPendingDelays() {
        for id in Set(gaps.keys).subtracting(visible) { remove(id) }
    }

    func reset() { retain { _ in false } }
    deinit { for gap in gaps.values { gap.task?.cancel() } }
}
