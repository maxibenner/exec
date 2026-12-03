import SwiftUI

/// The visible native row drives this reader; the guest only receives declared
/// values. A manual pause outlives recycling via its owning transcript state.
@MainActor @Observable final class LiveIllustration {
    typealias Reader = @MainActor (_ publicationID: UUID, _ name: String) async throws -> String

    let sources: [VisualWidget.LiveSource]
    private let publicationID: UUID
    private let interval: Duration
    private let onPauseChanged: (Bool) -> Void
    private(set) var paused: Bool
    private(set) var failed: Set<String> = []
    private(set) var unavailable = false
    @ObservationIgnored private var reader: Reader?

    @ObservationIgnored var isVisible: () -> Bool = { false }
    @ObservationIgnored var deliver: (VisualWidget.LiveSource, String?) -> Void = { _, _ in }
    @ObservationIgnored var resetSurface: () -> Void = {}
    @ObservationIgnored private var attemptedLibraries: Set<String> = []
    @ObservationIgnored private var inFlightLibraries: Set<String> = []
    @ObservationIgnored private var clock: Task<Void, Never>?
    private enum Lane: CaseIterable { case workspace, https }
    @ObservationIgnored private var reads: [Lane: Task<Void, Never>] = [:]

    static let defaultInterval: Duration = .seconds(30)

    init?(widget: VisualWidget, interval: Duration = LiveIllustration.defaultInterval,
          startsPaused: Bool = false, onPauseChanged: @escaping (Bool) -> Void = { _ in }) {
        let sources = VisualWidgetDocument.liveSources(for: widget)
        guard let id = widget.publicationID, !sources.isEmpty else { return nil }
        publicationID = id
        self.sources = sources
        self.interval = interval
        self.paused = startsPaused
        self.onPauseChanged = onPauseChanged
    }

    func attach(_ read: @escaping Reader) {
        guard !unavailable, reader == nil else { return }
        reader = read
        startClockIfNeeded()
    }

    private func startClockIfNeeded() {
        guard reader != nil, !paused, !unavailable, clock == nil else { return }
        // Once started, layout and visibility notifications cannot advance this clock.
        clock = Task { [weak self, sources, interval] in
            // AppKit may finish ordering an existing window onscreen without
            // another row layout or bounds notification. While awaiting its
            // first exposure, only sample geometry; never start a hidden read.
            while !Task.isCancelled, let visible = self?.isVisible(), !visible {
                do { try await Task.sleep(for: min(interval, .seconds(1))) } catch { return }
            }
            while !Task.isCancelled, self != nil {
                self?.refresh(sources)
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    func retryFailed() {
        guard reader != nil, !paused, !unavailable, isVisible() else { return }
        let retry = sources.filter { failed.contains($0.name) }
        attemptedLibraries.subtract(failed)
        failed.removeAll()
        refresh(retry)
    }

    private func refresh(_ batch: [VisualWidget.LiveSource]) {
        guard let reader, !paused, !unavailable, isVisible() else { return }
        // The helper has two read slots. Serialize within each lane so that four
        // declared sources do not race for those slots and local file contents
        // or read latency cannot determine the timing of the remote requests.
        for lane in Lane.allCases where reads[lane] == nil {
            let group = batch.filter {
                ($0.source.hasPrefix("https://") == (lane == .https)) && !failed.contains($0.name) && !attemptedLibraries.contains($0.name)
            }
            guard !group.isEmpty else { continue }
            reads[lane] = Task { [weak self, publicationID] in
                defer { if !Task.isCancelled { self?.reads[lane] = nil } }
                for source in group {
                    guard !Task.isCancelled, self?.isVisible() == true else { return }
                    // Spend the attempt before suspending. Losing visibility must
                    // not turn a cancelled library read into an automatic retry.
                    if source.kind == .script {
                        self?.attemptedLibraries.insert(source.name)
                        self?.inFlightLibraries.insert(source.name)
                    }
                    let value = try? await reader(publicationID, source.name)
                    // A cancelled reader may return after a new attempt for the same name.
                    guard !Task.isCancelled, let self else { return }
                    inFlightLibraries.remove(source.name)
                    guard isVisible() else {
                        if source.kind == .script { failed.insert(source.name) }
                        return
                    }
                    if value == nil { failed.insert(source.name) }
                    deliver(source, value)
                }
            }
        }
    }

    func visibilityChanged() {
        if !reads.isEmpty, !isVisible() {
            failed.formUnion(inFlightLibraries)
            cancelReads()
        }
    }

    private func cancelReads() {
        for read in reads.values { read.cancel() }
        reads.removeAll()
        inFlightLibraries.removeAll()
    }

    func rendererFailed() {
        unavailable = true
        reader = nil
        endRun(resetGuest: false) // The renderer itself discards the failed WebView.
    }

    func detach() {
        reader = nil
        endRun(resetGuest: true)
    }

    func stop() {
        guard !paused, !unavailable else { return }
        paused = true
        onPauseChanged(true)
        endRun(resetGuest: true)
    }

    func resume() {
        guard paused, !unavailable else { return }
        paused = false
        onPauseChanged(false)
        startClockIfNeeded()
    }

    private func endRun(resetGuest: Bool) {
        guard clock != nil else { return }
        clock?.cancel()
        clock = nil
        cancelReads()
        failed.removeAll()
        attemptedLibraries.removeAll()
        // Both external libraries and inline page code can retain delivered data.
        // A null event alone can't restore the document to its offline state.
        if resetGuest { resetSurface() }
    }
}

struct LiveIllustrationView: View {
    let live: LiveIllustration
    @State private var showsSources = false

    var body: some View {
        HStack {
            Button(live.paused ? "Resume sources" : "Stop and reset illustration") {
                if live.paused { live.resume() } else { live.stop() }
            }
            .disabled(live.unavailable)
            if !live.failed.isEmpty {
                Button("Retry failed sources (\(live.failed.count))") { live.retryFailed() }
            }
            Button("Sources…") { showsSources = true }
                .popover(isPresented: $showsSources) { sourceList }
        }
        .controlSize(.small)
    }

    private func literal(_ value: String) -> some View {
        Text(verbatim: value)
            .font(.system(.body, design: .monospaced)).textSelection(.enabled)
            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
    }

    private var sourceList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Illustration sources").font(.headline)
            Text("These sources load while the illustration is visible. HTTPS requests contact the listed servers. Workspace files are shared with the illustration, including any libraries it runs.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(live.sources, id: \.name) { source in
                        VStack(alignment: .leading, spacing: 3) {
                            let location = source.source.hasPrefix("https://") ? "Remote HTTPS" : "Local workspace file"
                            let kind = source.kind == .script ? "Executable library" : source.kind.rawValue
                            Text(verbatim: "\(source.name) · \(kind) · \(location)").font(.subheadline.bold())
                            literal(source.source)
                            if source.kind == .script {
                                if let pin = source.sha256 {
                                    literal("SHA-256: \(pin)")
                                } else {
                                    Text("Unpinned: the library code may change.").font(.callout.bold())
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 180)
        }
        .padding(16).frame(width: 380)
    }
}
