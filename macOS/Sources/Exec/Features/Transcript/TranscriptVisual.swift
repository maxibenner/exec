import SwiftUI

/// A responsive graphic commonly has a linear height at nearby widths (drawing
/// aspect ratio plus a fixed caption). Only continue a slope confirmed by three
/// WebKit measurements. A wrap, edit or big width jump needs a fresh actual fit.
struct IllustrationWidthFit: Equatable {
    let minimumHeight: CGFloat
    private(set) var height: CGFloat
    private var previous, latest: CGSize?
    private var slope: CGFloat?

    init(height: CGFloat, minimumHeight: CGFloat) {
        self.minimumHeight = minimumHeight
        self.height = max(minimumHeight, height)
    }

    mutating func record(_ size: CGSize) {
        guard latest != size else { return }
        slope = nil
        if let a = previous, let b = latest, a.width != size.width,
           abs(b.width - a.width) >= 1, abs(size.width - b.width) >= 1 {
            let segment = (size.height - b.height) / (size.width - b.width)
            if abs(a.height - (b.height + segment * (a.width - b.width))) <= 1 {
                slope = segment
            }
        }
        previous = latest
        latest = size
        height = max(minimumHeight, size.height)
    }

    func height(at width: CGFloat) -> CGFloat {
        guard let slope, let latest, let previous else { return height }
        let dx = width - latest.width, dy = dx * slope
        guard abs(dx) <= min(64, 2 * abs(latest.width - previous.width)), abs(dy) <= 64 else { return height }
        return max(minimumHeight, min(VisualWidgetSurface.maxMeasuredHeight, ceil(latest.height + dy)))
    }
}

/// Mounted rows share one live renderer while SwiftUI replaces their native slots.
@MainActor @Observable final class TranscriptVisual {
    let widget: VisualWidget
    let live: LiveIllustration?
    private let fit: VisualWidgetSurface.RowFit
    private(set) var widthFit: IllustrationWidthFit
    @ObservationIgnored var inlineFitDidChange: (() -> Void)?
    @ObservationIgnored private var surface: VisualWidgetSurface?

    private func makeSurface() -> VisualWidgetSurface {
        // A live guest must not move itself into/out of the viewport by changing
        // its DOM height after seeing private data. Only offline rows auto-fit.
        let surface = VisualWidgetSurface(widget: widget, rowFit: live == nil ? fit : nil)
        surface.autoresizingMask = [.width, .height]
        if let live {
            surface.onRenderFailure = { [weak live] in live?.rendererFailed() }
        } else {
            surface.onContentSizeChange = { [weak self] size in
                guard let self else { return }
                widthFit.record(size)
                inlineFitDidChange?()
            }
        }
        return surface
    }

    private struct WeakSlot { weak var view: TranscriptVisualMount.Slot? }
    @ObservationIgnored private var slots: [WeakSlot] = []
    @ObservationIgnored var readerForSlot: (TranscriptVisualMount.Slot) -> LiveIllustration.Reader? = { _ in nil }
    @ObservationIgnored private var attachedReader = false
    @ObservationIgnored private var attachmentScheduled = false

    init(widget: VisualWidget, fit: VisualWidgetSurface.RowFit, liveInterval: Duration = LiveIllustration.defaultInterval,
         startsPaused: Bool = false, onPauseChanged: @escaping (Bool) -> Void = { _ in }) {
        self.fit = fit
        self.widget = widget
        let live = LiveIllustration(widget: widget, interval: liveInterval, startsPaused: startsPaused, onPauseChanged: onPauseChanged)
        self.live = live
        let preferred = CGFloat(widget.preferredHeight)
        widthFit = .init(height: live == nil ? (fit.height ?? preferred) : preferred, minimumHeight: fit.minimumHeight)
        live?.isVisible = { [weak self] in
            guard let self, let slot = slots.last?.view else { return false }
            return slot.permitsLiveReads && readerForSlot(slot) != nil
        }
        live?.deliver = { [weak self] source, value in self?.surface?.deliverLiveSource(source, value: value) }
        live?.resetSurface = { [weak self] in self?.resetSurface() }
    }

    fileprivate func attach(_ slot: TranscriptVisualMount.Slot) {
        let replacing = !slots.isEmpty
        slots.append(WeakSlot(view: slot))
        if replacing { detachReader() }
        placeSurface()
        visibilityChanged(for: slot)
    }

    fileprivate func detach(_ slot: TranscriptVisualMount.Slot) {
        let wasCurrent = slots.last?.view === slot
        slots.removeAll { $0.view === slot || $0.view == nil }
        guard wasCurrent else { return }
        detachReader()
        placeSurface()
        if let next = slots.last?.view { visibilityChanged(for: next) }
    }

    private func detachReader() {
        attachedReader = false
        live?.detach()
    }

    fileprivate func visibilityChanged(for slot: TranscriptVisualMount.Slot) {
        guard let live, slots.last?.view === slot else { return }
        if slot.window == nil || (attachedReader && readerForSlot(slot) == nil) {
            detachReader()
            return
        }
        // Cancel immediately when scrolled out, even if a noncooperative read
        // returns after we scroll back. Do not spend another library attempt.
        live.visibilityChanged()
        guard !attachedReader, !attachmentScheduled, readerForSlot(slot) != nil else { return }
        // AppKit/SwiftUI can probe several frames synchronously. Take the reader
        // only after layout settles, for the actual published row. The reader
        // checks its current exposure before each request and delivery.
        attachmentScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            attachmentScheduled = false
            guard let current = slots.last?.view, current.window != nil,
                  let reader = readerForSlot(current) else { return }
            attachedReader = true
            live.attach(reader)
        }
    }

    private func resetSurface() {
        // Drop the only owned reference to the old guest, not just its last
        // delivered values. A late failure from it can't revoke the new guest.
        surface?.onRenderFailure = nil
        surface?.removeFromSuperview()
        surface = nil
        if slots.last?.view != nil { placeSurface() }
    }

    private func placeSurface() {
        // Either host can be dismantled first. Keep the newest surviving slot.
        slots.removeAll { $0.view == nil }
        guard let slot = slots.last?.view else {
            surface?.removeFromSuperview()
            return
        }
        let surface = self.surface ?? makeSurface()
        self.surface = surface
        guard surface.superview !== slot else { return }
        surface.frame = slot.bounds
        slot.addSubview(surface)
    }
}

struct TranscriptVisualMount: NSViewRepresentable {
    let visual: TranscriptVisual

    // Snapshot the fit in the SwiftUI body. Both the transcript's fittingSize
    // pass and the actual slot layout use the same height at the proposed width.
    private let fit: IllustrationWidthFit
    init(visual: TranscriptVisual) {
        self.visual = visual
        self.fit = visual.widthFit
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Slot, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return CGSize(width: 0, height: fit.height) }
        return CGSize(width: width, height: fit.height(at: width))
    }

    func makeNSView(context: Context) -> Slot { Slot() }
    func updateNSView(_ view: Slot, context: Context) { view.bind(visual) }
    static func dismantleNSView(_ view: Slot, coordinator: ()) { view.unbind() }

    final class Slot: NSView, CursorExclusionUpdating {
        private var visual: TranscriptVisual?

        fileprivate var permitsLiveReads: Bool {
            guard let window, window.isVisible, !window.isMiniaturized, window.occlusionState.contains(.visible),
                  !isHiddenOrHasHiddenAncestor, window.attachedSheet == nil else { return false }
            // A transcript row host can outlive its viewport (overscan) or even
            // its owning session's scroll view. Mount/onAppear is not visibility.
            if let transcript = enclosingScrollView as? TranscriptScrollView,
               transcript.state.scrollView !== transcript || transcript.state.preview != nil { return false }
            var exposed = bounds.intersection(visibleRect).intersection(convert(window.contentLayoutRect, from: nil))
            if let clip = enclosingScrollView?.contentView {
                exposed = exposed.intersection(convert(clip.bounds, from: clip))
            }
            guard !exposed.isEmpty else { return false }
            // Respect native overlays (composer, sheets, child panels). We only
            // use our own window's geometry, never enumerate other apps' windows.
            let panels = window.childWindows?.filter(\.isVisible) ?? []
            return uncoveredCursorRects(in: exposed).contains { rect in
                let screenRect = window.convertToScreen(convert(rect, to: nil))
                return !panels.contains { $0.frame.intersects(screenRect) }
            }
        }

        func bind(_ visual: TranscriptVisual) {
            guard self.visual !== visual else { return }
            unbind()
            self.visual = visual
            visual.attach(self)
            if visual.live != nil { observeVisibility() }
        }

        func unbind() {
            if visual?.live != nil { removeVisibilityObservers() }
            visual?.detach(self)
            visual = nil
        }

        private func removeVisibilityObservers() {
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        }

        private func observeVisibility() {
            removeVisibilityObservers()
            guard let window else { return }
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(visibilityChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            if let clip = enclosingScrollView?.contentView {
                center.addObserver(self, selector: #selector(visibilityChanged), name: NSView.boundsDidChangeNotification, object: clip)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let visual, visual.live != nil else { return }
            observeVisibility()
            visibilityChanged()
        }

        override func layout() { super.layout(); visibilityChanged() }
        override func viewDidHide() { super.viewDidHide(); visibilityChanged() }
        override func viewDidUnhide() { super.viewDidUnhide(); visibilityChanged() }
        override func updateTrackingAreas() { super.updateTrackingAreas(); visibilityChanged() }
        func refreshCursorExclusions() { visibilityChanged() }
        @objc private func visibilityChanged() { visual?.visibilityChanged(for: self) }
    }
}
