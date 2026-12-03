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

    @ObservationIgnored var isVisible: () -> Bool = { false }
    @ObservationIgnored var deliver: (VisualWidget.LiveSource, String?) -> Void = { _, _ in }
    @ObservationIgnored private var clock: Task<Void, Never>?
    private enum Lane: CaseIterable { case workspace, https }
    @ObservationIgnored private var reads: [Lane: Task<Void, Never>] = [:]

    init?(widget: VisualWidget, interval: Duration = .seconds(30)) {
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
        let retry = sources.filter { failed.contains($0.name) }
        failed.removeAll()
        refresh(retry)
    }

    private func refresh(_ batch: [VisualWidget.LiveSource]) {
        guard let reader, isVisible() else { return }
        // The helper has two read slots. Serialize within each lane so that four
        // declared sources do not race for those slots and local file contents
        // or read latency cannot determine the timing of the remote requests.
        for lane in Lane.allCases where reads[lane] == nil {
            let group = batch.filter { ($0.source.hasPrefix("https://") == (lane == .https)) && !failed.contains($0.name) }
            guard !group.isEmpty else { continue }
            reads[lane] = Task { [weak self, publicationID] in
                defer { if !Task.isCancelled { self?.reads[lane] = nil } }
                for source in group {
                    guard !Task.isCancelled, self?.isVisible() == true else { return }
                    let value = try? await reader(publicationID, source.name)
                    guard !Task.isCancelled, let self, isVisible() else { return }
                    if value == nil { failed.insert(source.name) }
                    deliver(source, value)
                }
            }
        }
    }

    func visibilityChanged() {
        if !reads.isEmpty, !isVisible() { cancelReads() }
    }

    private func cancelReads() {
        for read in reads.values { read.cancel() }
        reads.removeAll()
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
        // WebKit can still be sealing the guest. Supersede any values queued
        // for its first delivery before revoking this mount's approval.
        if enabled { for source in sources { deliver(source, nil) } }
        reader = nil
        reviewing = false
        failed.removeAll()
    }
}

struct LiveIllustrationView: View {
    @Bindable var live: LiveIllustration
    let read: LiveIllustration.Reader

    var body: some View {
        HStack {
            if live.enabled {
                Button("Stop live data") { live.stop() }
                if !live.failed.isEmpty {
                    Button("Retry failed sources (\(live.failed.count))") { live.retryFailed() }
                }
            } else {
                Button("Enable live data…") { live.reviewing = true }
                    .disabled(live.unavailable)
                    .popover(isPresented: $live.reviewing) { review }
            }
        }
        .controlSize(.small)
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Allow live data for this illustration?").font(.headline)
            Text("Exec will read the sources below and share their values with this illustration, now and about every 30 seconds while it is visible. HTTPS reads contact the listed remote servers. You can stop at any time.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(live.sources, id: \.name) { source in
                        VStack(alignment: .leading, spacing: 3) {
                            let location = source.source.hasPrefix("https://") ? "Remote HTTPS" : "Local workspace file"
                            Text(verbatim: "\(source.name) · \(source.kind.rawValue) · \(location)").font(.subheadline.bold())
                            Text(verbatim: source.source)
                                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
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
