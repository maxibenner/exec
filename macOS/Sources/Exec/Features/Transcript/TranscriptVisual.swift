import SwiftUI

/// Held by a mounted tool row and, while expanded, its preview. Neither outlet
/// owns the other. The transcript only indexes these owners weakly.
@MainActor @Observable final class TranscriptVisual {
    let widget: VisualWidget
    private(set) var contentSize: CGSize?
    @ObservationIgnored private lazy var surface: VisualWidgetSurface = {
        let surface = VisualWidgetSurface(widget: widget)
        surface.onContentSizeChange = { [weak self] in self?.contentSize = $0 }
        return surface
    }()
    // Normally one slot per role. SwiftUI can briefly mount a replacement and
    // dismantle either host first; fall back to the newest surviving slot.
    private struct Outlet {
        weak var view: NSView?
        let isPreview: Bool
    }
    @ObservationIgnored private var outlets: [Outlet] = []
    private var previewSlot: NSView? { outlets.last(where: \.isPreview)?.view }

    init(widget: VisualWidget) { self.widget = widget }

    fileprivate func attach(_ slot: NSView, preview: ChatMediaPreview?) {
        if let preview, !preview.isPresented { return }
        outlets.append(Outlet(view: slot, isPreview: preview != nil))
        placeSurface()
    }

    fileprivate func detach(_ slot: NSView) {
        guard let index = outlets.firstIndex(where: { $0.view === slot }) else { return }
        outlets.remove(at: index)
        placeSurface()
    }

    func returnInline() {
        guard outlets.contains(where: \.isPreview) else { return }
        outlets.removeAll(where: \.isPreview)
        placeSurface()
    }

    func hasPreviewFocus(in window: NSWindow) -> Bool {
        guard let previewSlot, let responder = window.firstResponder as? NSView else { return false }
        return responder === previewSlot || responder.isDescendant(of: previewSlot)
    }

    private func placeSurface() {
        // Remounting/measuring the row while a popup is open updates the return
        // address, never the displayed surface. No queued moves or reloads.
        outlets.removeAll { $0.view == nil }
        let destination = previewSlot ?? outlets.last?.view
        guard surface.superview !== destination else { return }
        if let destination {
            // Commit the new bounds and attachment together; never animate the
            // web layer from its old inline dimensions into the popup.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if destination.bounds.width > 0, destination.bounds.height > 0 { surface.frame = destination.bounds }
            destination.addSubview(surface)
            CATransaction.commit()
        } else {
            surface.removeFromSuperview()
        }
    }
}

/// The representable owns an empty native slot, not the reparentable NSView.
struct TranscriptVisualMount: NSViewRepresentable {
    let visual: TranscriptVisual
    var preview: ChatMediaPreview? = nil

    var previewSize: CGSize?
    func makeNSView(context: Context) -> Slot { Slot() }
    func updateNSView(_ view: Slot, context: Context) { view.bind(visual, preview: preview, size: previewSize) }
    static func dismantleNSView(_ view: Slot, coordinator: ()) { view.unbind() }

    final class Slot: NSView {
        private var visual: TranscriptVisual?
        private weak var preview: ChatMediaPreview?

        private var targetSize: CGSize?
        private var attached = false

        func bind(_ visual: TranscriptVisual, preview: ChatMediaPreview? = nil, size: CGSize? = nil) {
            if self.visual !== visual || self.preview !== preview {
                unbind()
                self.visual = visual
                self.preview = preview
            }
            targetSize = size
            fitSurface()
        }

        // A newly installed, still-empty slot has no subviews to autoresize.
        override func layout() { super.layout(); fitSurface() }
        override func resizeSubviews(withOldSize oldSize: NSSize) { fitSurface() }

        private func fitSurface() {
            // SwiftUI can install this representable at zero size before its first
            // layout pass. Leave the live widget inline until its final slot is ready.
            guard let visual else { return }
            if let targetSize, bounds.isEmpty || abs(bounds.width - targetSize.width) > 0.5 ||
                abs(bounds.height - targetSize.height) > 0.5 { return }
            if !attached {
                attached = true
                visual.attach(self, preview: preview)
            }
            if bounds.width > 0, bounds.height > 0, let surface = subviews.first, surface.frame != bounds {
                surface.frame = bounds
            }
        }

        func unbind() {
            if attached { visual?.detach(self) }
            attached = false
            visual = nil
            preview = nil
            targetSize = nil
        }
    }
}
