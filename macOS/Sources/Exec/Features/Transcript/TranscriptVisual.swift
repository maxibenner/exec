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
    fileprivate let gatesExecution: Bool
    private let fit: VisualWidgetSurface.RowFit
    private(set) var widthFit: IllustrationWidthFit
    @ObservationIgnored var inlineFitDidChange: (() -> Void)?
    @ObservationIgnored private var surface: VisualWidgetSurface?

    private func makeSurface() -> VisualWidgetSurface {
        let surface = VisualWidgetSurface(widget: widget, rowFit: fit, initiallyActive: !gatesExecution)
        surface.autoresizingMask = [.width, .height]
        if let live {
            surface.onRenderFailure = { [weak live] in live?.rendererFailed() }
        }
        surface.onContentSizeChange = { [weak self] size in
            guard let self else { return }
            widthFit.record(size)
            inlineFitDidChange?()
        }
        return surface
    }

    private struct WeakSlot { weak var view: TranscriptVisualMount.Slot? }
    @ObservationIgnored private var slots: [WeakSlot] = []
    @ObservationIgnored var readerForSlot: (TranscriptVisualMount.Slot) -> LiveIllustration.Reader? = { _ in nil }
    @ObservationIgnored var streamReader: LiveIllustration.StreamReader?
    @ObservationIgnored private var attachedReader = false
    @ObservationIgnored private var attachmentScheduled = false

    init(widget: VisualWidget, fit: VisualWidgetSurface.RowFit, sessionManaged: Bool = false) {
        self.fit = fit
        self.widget = widget
        let live = LiveIllustration(widget: widget)
        self.live = live
        gatesExecution = live != nil || (sessionManaged && widget.authoredDocument?.format != .svg)
        let preferred = CGFloat(widget.preferredHeight)
        widthFit = .init(height: fit.height ?? preferred, minimumHeight: fit.minimumHeight)
        live?.isVisible = { [weak self] in
            guard let self, let slot = slots.last?.view, readerForSlot(slot) != nil,
                  let id = widget.publicationID, let transcript = slot.enclosingScrollView as? TranscriptScrollView,
                  let footprint = transcript.sourceReadFootprint(for: id, in: slot) else { return false }
            return slot.isExposed(in: footprint)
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
        if gatesExecution { surface?.setExecutionActive(false) }
        detachReader()
        placeSurface()
        if let next = slots.last?.view { visibilityChanged(for: next) }
    }

    private func detachReader() {
        attachedReader = false
        live?.detach()
    }

    func sessionVisibilityChanged() {
        if let slot = slots.last?.view { visibilityChanged(for: slot) }
    }

    fileprivate func visibilityChanged(for slot: TranscriptVisualMount.Slot) {
        guard gatesExecution, slots.last?.view === slot else { return }
        // A visible extension may display cached inputs without earning another
        // broker read. A truly offscreen or unfocused guest still stops entirely.
        surface?.setExecutionActive(slot.isExposed() && readerForSlot(slot) != nil)
        guard let live else { return }
        if slot.window == nil || (attachedReader && readerForSlot(slot) == nil) {
            detachReader()
            return
        }
        // The native slot keeps its geometry and bounded inputs, not an executing hidden page.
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
            live.attach(reader, stream: streamReader)
        }
    }

    private func resetSurface() {
        // Drop the only owned reference to the old guest, not just its last
        // delivered values. A late failure from it can't revoke the new guest.
        surface?.onRenderFailure = nil
        surface?.onContentSizeChange = nil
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

        private var observers: [NSObjectProtocol] = []
        private var exposureCheck: Task<Void, Never>?
        private var losingFocus = false

        fileprivate func isExposed(in footprint: CGRect? = nil) -> Bool {
            guard !losingFocus, let window, NSApp.isActive, window.isKeyWindow, NSApp.keyWindow === window,
                  window.isVisible, !window.isMiniaturized, window.alphaValue > 0, window.occlusionState.contains(.visible),
                  !isHiddenOrHasHiddenAncestor, window.attachedSheet == nil,
                  let transcript = enclosingScrollView as? TranscriptScrollView,
                  transcript.state.scrollView === transcript,
                  transcript.state.isSelectedSession?(window) == true else { return false }
            // Being mounted (including overscan) is not evidence that any part
            // of the illustration itself is exposed below the titlebar/composer.
            let clip = transcript.contentView
            let viewport = convert(window.contentLayoutRect, from: nil).intersection(convert(clip.visibleRect, from: clip))
            let actual = bounds.intersection(visibleRect).intersection(viewport)
            guard !actual.isEmpty else { return false }
            var ancestor: NSView? = self
            while let view = ancestor {
                guard view.alphaValue > 0 else { return false }
                ancestor = view.superview
            }
            let panels = window.childWindows?.filter(\.isVisible).map(\.frame) ?? []
            func uncovered(_ area: CGRect) -> Bool {
                guard !area.isEmpty else { return false }
                let pieces = CursorRegions.uncovered(in: convert(area, to: nil), excluding: transcript.illustrationExclusionsInWindow)
                return pieces.contains { rect in
                    let onScreen = window.convertToScreen(rect)
                    return CursorRegions.uncovered(in: onScreen, excluding: panels).contains { piece in
                        NSScreen.screens.contains { $0.frame.intersects(piece) }
                    }
                }
            }
            return uncovered(actual) && (footprint.map { uncovered($0.intersection(viewport)) } ?? true)
        }

        func bind(_ visual: TranscriptVisual) {
            guard self.visual !== visual else { return }
            unbind()
            self.visual = visual
            visual.attach(self)
            if visual.gatesExecution { observeVisibility() }
        }

        func unbind() {
            if visual?.gatesExecution == true { removeVisibilityObservers() }
            visual?.detach(self)
            visual = nil
        }

        private func removeVisibilityObservers() {
            observers.forEach(NotificationCenter.default.removeObserver(_:))
            observers.removeAll()
            exposureCheck?.cancel()
            exposureCheck = nil
        }

        private func observeVisibility() {
            removeVisibilityObservers()
            guard let window else { return }
            func observe(_ name: Notification.Name, _ object: AnyObject, loss: Bool = false) {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                    // AppKit posts these on main. Do not coalesce a quick resign /
                    // become-key pair into a single evaluation of the final state.
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.losingFocus = loss
                        self.visibilityChanged()
                        self.losingFocus = false
                    }
                })
            }
            observe(NSWindow.didResignKeyNotification, window, loss: true)
            observe(NSWindow.didBecomeKeyNotification, window)
            observe(NSWindow.willBeginSheetNotification, window, loss: true)
            observe(NSWindow.didEndSheetNotification, window)
            observe(NSWindow.didChangeOcclusionStateNotification, window)
            observe(NSApplication.didResignActiveNotification, NSApp, loss: true)
            observe(NSApplication.didBecomeActiveNotification, NSApp)
            if let clip = enclosingScrollView?.contentView { observe(NSView.boundsDidChangeNotification, clip) }

            // Ordering a child panel or completing a sheet animation need not
            // produce another layout/occlusion callback. Sample only mounted live
            // slots, never issue a request from the sampler or advance a deadline.
            exposureCheck = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self else { return }
                    visibilityChanged()
                }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard visual?.gatesExecution == true else { return }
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
