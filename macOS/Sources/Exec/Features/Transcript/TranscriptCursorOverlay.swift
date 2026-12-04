import AppKit
import SwiftUI

struct TranscriptCursorOverlayBounds: PreferenceKey {
    static let defaultValue: [Anchor<CGRect>] = []
    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value += nextValue()
    }
}

/// Converts the composer and menu's current SwiftUI bounds into the transcript window's coordinates.
/// The bridge itself never draws or receives input.
struct TranscriptCursorOverlay: NSViewRepresentable {
    let state: TranscriptState
    let regions: [CGRect]
    let modalPane: CGRect?

    func makeNSView(context: Context) -> BridgeView { BridgeView() }
    func updateNSView(_ view: BridgeView, context: Context) { view.update(self) }
    static func dismantleNSView(_ view: BridgeView, coordinator: ()) { view.stop() }

    final class BridgeView: NSView {
        private weak var state: TranscriptState?
        private weak var transcript: TranscriptScrollView?
        private var regions: [CGRect] = []
        private var modalPane: CGRect?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update(_ overlay: TranscriptCursorOverlay) {
            state = overlay.state
            regions = overlay.regions
            modalPane = overlay.modalPane
            publish()
        }

        override func layout() {
            super.layout()
            publish()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            publish()
        }

        private func publish() {
            let next = state?.scrollView
            guard let window, let next, next.window === window else {
                transcript?.clearOverlayRegions(from: self)
                transcript = nil
                return
            }
            if transcript !== next { transcript?.clearOverlayRegions(from: self) }
            transcript = next
            next.setOverlayRegions(regions.filter { !$0.isEmpty }.map { convert($0, to: nil) },
                                   modalPane: modalPane.map { convert($0, to: nil) }, from: self)
        }

        func stop() {
            transcript?.clearOverlayRegions(from: self)
            transcript = nil
            state = nil
        }
    }
}

/// SwiftUI's link pointer/hover tracking is installed on each row host. Clip its
/// native tracking areas too, without changing the buttons or their hit tests.
final class TranscriptCursorHost<Content: View>: NSHostingView<Content>, CursorExclusionUpdating {
    private struct TrackingRequest {
        let original: NSTrackingArea
        var installed: [NSTrackingArea] = []
        // nil preserves the exact original area and its inVisibleRect behavior.
        var pieces: [CGRect]?
    }
    private var requests: [ObjectIdentifier: TrackingRequest] = [:]

    override func addCursorRect(_ rect: NSRect, cursor: NSCursor) {
        for piece in uncoveredCursorRects(in: rect) { super.addCursorRect(piece, cursor: cursor) }
    }

    override func addTrackingArea(_ trackingArea: NSTrackingArea) {
        let key = ObjectIdentifier(trackingArea)
        guard requests[key] == nil else { return }
        requests[key] = TrackingRequest(original: trackingArea)
        updateTrackingRequest(key)
    }

    override func removeTrackingArea(_ trackingArea: NSTrackingArea) {
        let key = requests[ObjectIdentifier(trackingArea)].map { ObjectIdentifier($0.original) } ??
            requests.first(where: { $0.value.installed.contains { $0 === trackingArea } })?.key
        guard let key, let request = requests.removeValue(forKey: key) else {
            super.removeTrackingArea(trackingArea)
            return
        }
        for area in request.installed { super.removeTrackingArea(area) }
    }

    private var lastExclusions: [CGRect] = []
    func refreshCursorExclusions() {
        let exclusions = cursorExclusions(in: visibleRect)
        if exclusions != lastExclusions {
            lastExclusions = exclusions
            window?.invalidateCursorRects(for: self)
        }
        for key in Array(requests.keys) { updateTrackingRequest(key) }
    }

    private func updateTrackingRequest(_ key: ObjectIdentifier) {
        guard var request = requests[key] else { return }
        let original = request.original
        let rect = original.options.contains(.inVisibleRect) ? visibleRect : original.rect
        let exposed = uncoveredCursorRects(in: rect.intersection(visibleRect))
        let pieces = cursorExclusions(in: rect.intersection(visibleRect)).isEmpty ? nil : exposed
        guard pieces != request.pieces || (pieces == nil && request.installed.isEmpty) else { return }
        for area in request.installed { super.removeTrackingArea(area) }
        if let pieces, let owner = original.owner {
            request.installed = pieces.map { rect in
                NSTrackingArea(rect: rect, options: original.options.subtracting(.inVisibleRect),
                               owner: owner, userInfo: original.userInfo)
            }
        } else {
            request.installed = [original]
        }
        request.pieces = pieces
        requests[key] = request
        for area in request.installed { super.addTrackingArea(area) }
    }
}
