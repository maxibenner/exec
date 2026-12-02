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
    private let fit: VisualWidgetSurface.RowFit
    private(set) var widthFit: IllustrationWidthFit
    @ObservationIgnored var inlineFitDidChange: (() -> Void)?
    @ObservationIgnored private lazy var surface: VisualWidgetSurface = {
        let surface = VisualWidgetSurface(widget: widget, rowFit: fit)
        surface.autoresizingMask = [.width, .height]
        surface.onContentSizeChange = { [weak self] size in
            guard let self else { return }
            widthFit.record(size)
            inlineFitDidChange?()
        }
        return surface
    }()

    private struct WeakSlot { weak var view: NSView? }
    @ObservationIgnored private var slots: [WeakSlot] = []

    init(widget: VisualWidget, fit: VisualWidgetSurface.RowFit) {
        self.fit = fit
        self.widget = widget
        widthFit = .init(height: fit.height ?? CGFloat(widget.preferredHeight), minimumHeight: fit.minimumHeight)
    }

    fileprivate func attach(_ slot: NSView) {
        slots.append(WeakSlot(view: slot))
        placeSurface()
    }

    fileprivate func detach(_ slot: NSView) {
        slots.removeAll { $0.view === slot }
        placeSurface()
    }

    private func placeSurface() {
        // Either host can be dismantled first. Keep the newest surviving slot.
        slots.removeAll { $0.view == nil }
        let slot = slots.last?.view
        guard surface.superview !== slot else { return }
        if let slot {
            surface.frame = slot.bounds
            slot.addSubview(surface)
        } else {
            surface.removeFromSuperview()
        }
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

    final class Slot: NSView {
        private var visual: TranscriptVisual?

        func bind(_ visual: TranscriptVisual) {
            guard self.visual !== visual else { return }
            unbind()
            self.visual = visual
            visual.attach(self)
        }

        func unbind() {
            visual?.detach(self)
            visual = nil
        }
    }
}
