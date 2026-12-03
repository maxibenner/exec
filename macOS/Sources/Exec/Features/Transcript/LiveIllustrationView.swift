import SwiftUI

/// Approval and refresh work belong to one mounted, verified publication. The
/// guest gets values, never this reader, a source locator, or a refresh action.
@MainActor @Observable final class LiveIllustration {
    typealias Reader = @MainActor (_ publicationID: UUID, _ name: String) async throws -> String

    let sources: [VisualWidget.LiveSource]
    private let publicationID: UUID
    private let interval: Duration
    var reviewing = false
    private(set) var failed: Set<String> = []
    private(set) var unavailable = false
    private var reader: Reader?
    var enabled: Bool { reader != nil }
    var hasLibraries: Bool { sources.contains { $0.kind == .script } }

    @ObservationIgnored var isVisible: () -> Bool = { false }
    @ObservationIgnored var deliver: (VisualWidget.LiveSource, String?) -> Void = { _, _ in }
    @ObservationIgnored var resetSurface: () -> Void = {}
    @ObservationIgnored private var attemptedLibraries: Set<String> = []
    @ObservationIgnored private var inFlightLibraries: Set<String> = []
    @ObservationIgnored private var clock: Task<Void, Never>?
    private enum Lane: CaseIterable { case workspace, https }
    @ObservationIgnored private var reads: [Lane: Task<Void, Never>] = [:]

    static let defaultInterval: Duration = .seconds(30)

    init?(widget: VisualWidget, interval: Duration = LiveIllustration.defaultInterval) {
        let sources = VisualWidgetDocument.liveSources(for: widget)
        guard let id = widget.publicationID, !sources.isEmpty else { return nil }
        publicationID = id
        self.sources = sources
        self.interval = interval
    }

    func allow(_ read: @escaping Reader) {
        guard reviewing, !enabled, !unavailable else { return }
        reviewing = false
        reader = read
        // A scroll, resize, guest event, or completed read cannot advance this clock.
        clock = Task { [weak self, sources, interval] in
            // Allow closes a native popover. In a narrow window it may still
            // cover the entire illustration for the dismissal animation.
            if self?.isVisible() == false {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            while !Task.isCancelled, self != nil {
                self?.refresh(sources)
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    func retryFailed() {
        guard isVisible() else { return }
        let retry = sources.filter { failed.contains($0.name) }
        attemptedLibraries.subtract(failed)
        failed.removeAll()
        refresh(retry)
    }

    private func refresh(_ batch: [VisualWidget.LiveSource]) {
        guard let reader, isVisible() else { return }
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
        stop()
    }

    func stop() {
        guard enabled || reviewing else { return }
        clock?.cancel()
        clock = nil
        cancelReads()
        let wasEnabled = enabled
        reader = nil
        reviewing = false
        failed.removeAll()
        attemptedLibraries.removeAll()
        guard wasEnabled else { return }
        if hasLibraries {
            // Null cannot revoke code, listeners or DOM changes. Revoke the
            // whole guest, even if a library was still queued for delivery.
            resetSurface()
        } else {
            for source in sources { deliver(source, nil) }
        }
    }
}

struct LiveIllustrationView: View {
    @Bindable var live: LiveIllustration
    let read: LiveIllustration.Reader

    var body: some View {
        HStack {
            if live.enabled {
                Button(live.hasLibraries ? "Stop and reset illustration" : "Stop live data") { live.stop() }
                if !live.failed.isEmpty {
                    Button("Retry failed sources (\(live.failed.count))") { live.retryFailed() }
                }
            } else {
                Button(live.hasLibraries ? "Enable libraries…" : "Enable live data…") { live.reviewing = true }
                    .disabled(live.unavailable)
                    .popover(isPresented: $live.reviewing) { review }
            }
        }
        .controlSize(.small)
    }

    private func literal(_ value: String) -> some View {
        Text(verbatim: value)
            .font(.system(.body, design: .monospaced)).textSelection(.enabled)
            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 12) {
            if live.hasLibraries {
                Text("Run libraries in this illustration?").font(.headline)
                Text("Exec reads each executable library once. A library can read or change the illustration and see any data you approve below. It cannot access the network or files directly. HTTPS reads contact the listed servers.")
                    .fixedSize(horizontal: false, vertical: true)
                if live.sources.contains(where: { $0.kind != .script }) {
                    Text("Data sources refresh about every 30 seconds while the illustration is visible.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Allow live data for this illustration?").font(.headline)
                Text("Exec will read the sources below and share their values with this illustration, now and about every 30 seconds while it is visible. HTTPS reads contact the listed remote servers. You can stop at any time.")
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            HStack {
                Spacer()
                Button("Cancel") { live.reviewing = false }.keyboardShortcut(.cancelAction)
                Button("Allow") { live.allow(read) }
            }
        }
        .padding(16).frame(width: 380)
    }
}
