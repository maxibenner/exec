import Foundation

/// The native mount owns eligibility; only a new guest forgets installed sources.
@MainActor final class LiveIllustration {
    typealias Reader = @MainActor (_ publicationID: UUID, _ name: String) async throws -> String
    typealias StreamReader = @MainActor (_ publicationID: UUID, _ name: String, _ stillEligible: @escaping @MainActor () -> Bool, _ yield: @escaping @MainActor (String) -> Void) async throws -> Void
    typealias Source = VisualWidget.LiveSource
    static let defaultInterval: Duration = .seconds(30)

    var isVisible: () -> Bool = { false }
    var deliver: (Source, String?) -> Void = { _, _ in }
    var resetSurface: () -> Void = {}

    private let publicationID: UUID
    private let finiteSources: [Source]
    private let streamSource: Source?
    private let interval: Duration
    private var reader: Reader?
    private var streamReader: StreamReader?
    private var streamRun: (id: UUID, task: Task<Void, Never>)?
    private var eligible = false
    private var rendererUnavailable = false

    private enum State {
        case due(ContinuousClock.Instant)
        case failed(retryAfter: ContinuousClock.Instant)
        case installed
    }
    private var states: [String: State] = [:] // No entry: never loaded in this guest.

    private enum Lane: CaseIterable { case workspace, https }
    private var jobs: [Lane: Task<Void, Never>] = [:]

    init?(widget: VisualWidget, interval: Duration = LiveIllustration.defaultInterval) {
        let sources = VisualWidgetDocument.liveSources(for: widget)
        guard let id = widget.publicationID, !sources.isEmpty, interval > .zero else { return nil }
        publicationID = id
        finiteSources = sources.filter { $0.kind != .stream }
        streamSource = sources.first { $0.kind == .stream }
        self.interval = interval
    }

    deinit { streamRun?.task.cancel() }

    func attach(_ reader: @escaping Reader, stream: StreamReader? = nil) {
        guard !rendererUnavailable, self.reader == nil else { return }
        self.reader = reader
        streamReader = stream
        visibilityChanged()
    }

    func visibilityChanged() { _ = updateEligibility() }

    private func updateEligibility() -> Bool {
        let visible = reader != nil && isVisible()
        guard visible != eligible else { return visible }
        eligible = visible
        if visible {
            // A genuine new exposure releases failures, but not their cooldown.
            for (name, state) in states {
                if case let .failed(retryAfter) = state { states[name] = .due(retryAfter) }
            }
            for lane in Lane.allCases { scheduleNext(in: lane) }
            startStream()
        } else {
            stopStream()
            for job in jobs.values { job.cancel() }
        }
        return visible
    }

    private func stopStream() {
        let task = streamRun?.task
        streamRun = nil // Revoke even an escaped yield closure before cancelling the read.
        task?.cancel()
    }

    // Only an eligibility transition opens a stream. Neither EOF nor failure
    // schedules another request; neither blocks the finite HTTPS lane.
    private func startStream() {
        guard let streamReader, let source = streamSource else { return }
        let id = UUID()
        streamRun = (id, Task { [weak self, publicationID] in
            defer { if self?.streamRun?.id == id { self?.streamRun = nil } }
            guard self?.streamRun?.id == id, self?.updateEligibility() == true else { return }
            do {
                try await streamReader(publicationID, source.name, { [weak self] in
                    guard let self, streamRun?.id == id else { return false }
                    return updateEligibility()
                }) { [weak self] value in
                    guard let self, streamRun?.id == id, updateEligibility() else { return }
                    guard value.utf8.count <= Source.maxStreamValueBytes else {
                        stopStream()
                        deliver(source, nil)
                        return
                    }
                    deliver(source, value)
                }
            } catch is CancellationError {
                // The mount or its conversation was revoked.
            } catch {
                guard let self, streamRun?.id == id, updateEligibility() else { return }
                deliver(source, nil)
            }
        })
    }

    private func next(in lane: Lane) -> (source: Source, due: ContinuousClock.Instant)? {
        var next: (source: Source, due: ContinuousClock.Instant)?
        for source in finiteSources where source.source.hasPrefix("https://") == (lane == .https) {
            switch states[source.name] {
            case nil: return (source, .now)
            case let .due(deadline):
                if let next, next.due <= deadline { continue }
                next = (source, deadline)
            case .installed, .failed: continue
            }
        }
        return next
    }

    // One finite request (or deadline sleep) per lane. Neither lane's queue,
    // latency nor failures drive the other's clock. No due source means no task.
    private func scheduleNext(in lane: Lane) {
        guard eligible, jobs[lane] == nil, let reader, let (source, due) = next(in: lane) else { return }
        jobs[lane] = Task { [weak self, interval, publicationID] in
            defer {
                // Keep the slot until even a noncooperative reader has returned.
                // Only then consider the current guest and its current exposure.
                self?.jobs[lane] = nil
                self?.scheduleNext(in: lane)
            }
            if due > .now {
                do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            }
            guard !Task.isCancelled, self?.updateEligibility() == true else { return }
            if source.refreshes {
                // Charge the attempt before suspending: focus jitter must not
                // turn a slow periodic read into a burst of network requests.
                self?.states[source.name] = .due(.now + interval)
            }
            let value = try? await reader(publicationID, source.name)
            guard !Task.isCancelled, let self, updateEligibility() else { return }
            if value == nil { states[source.name] = .failed(retryAfter: .now + interval) }
            else if !source.refreshes { states[source.name] = .installed }
            deliver(source, value)
        }
    }

    func rendererFailed() {
        rendererUnavailable = true
        endGuest() // The renderer discards its own failed surface.
    }

    func detach() {
        guard reader != nil else { return }
        endGuest()
        resetSurface()
    }

    private func endGuest() {
        reader = nil
        streamReader = nil
        visibilityChanged()
        states.removeAll()
    }
}
