import SwiftUI

/// Mounted rows share one live renderer while SwiftUI replaces their native slots.
@MainActor @Observable final class TranscriptVisual {
    let widget: VisualWidget
    private(set) var inlineHeight: CGFloat
    @ObservationIgnored var inlineHeightDidChange: (() -> Void)?
    @ObservationIgnored private lazy var surface: VisualWidgetSurface = {
        let surface = VisualWidgetSurface(widget: widget)
        surface.autoresizingMask = [.width, .height]
        surface.onContentSizeChange = { [weak self] size in
            let height = max(48, size.height)
            guard let self, inlineHeight != height else { return }
            inlineHeight = height
            inlineHeightDidChange?()
        }
        return surface
    }()

    private struct WeakSlot { weak var view: NSView? }
    @ObservationIgnored private var slots: [WeakSlot] = []

    init(widget: VisualWidget) {
        self.widget = widget
        inlineHeight = max(48, CGFloat(widget.preferredHeight))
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
