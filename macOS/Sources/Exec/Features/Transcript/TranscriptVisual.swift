import SwiftUI

/// Held by a mounted tool row and, while expanded, its preview. Neither outlet
/// owns the other. The transcript only indexes these owners weakly.
@MainActor @Observable final class TranscriptVisual {
    let widget: VisualWidget
    private(set) var contentSize: CGSize?
    private(set) var previewHeight: CGFloat?
    // Leave tall visuals scrollable inside WebKit instead of consuming many
    // screens of the virtual document. Empty/viewport-only guests stay usable.
    var inlineHeight: CGFloat { min(1536, max(48, contentSize?.height ?? CGFloat(widget.preferredHeight))) }
    @ObservationIgnored var inlineHeightDidChange: (() -> Void)?
    @ObservationIgnored private lazy var surface: VisualWidgetSurface = {
        let surface = VisualWidgetSurface(widget: widget)
        surface.onContentSizeChange = { [weak self, weak surface] size in
            guard let self, let surface else { return }
            if surface.isInPreview {
                previewHeight = max(48, size.height)
            } else {
                let oldHeight = inlineHeight
                contentSize = size
                if inlineHeight != oldHeight { inlineHeightDidChange?() }
            }
        }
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

    func beginPreview() { previewHeight = nil }

    /// Compute the opening frame before moving WebKit. Only width is enlarged;
    /// the first height estimate comes from the live inline content.
    var preferredExpandedSize: CGSize? {
        guard let measured = contentSize else { return nil }
        let inline = surface.inlineContentSize ?? measured
        return CGSize(width: ceil(inline.width * 1.25), height: max(48, inline.height))
    }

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
        surface.move(to: destination, expanding: previewSlot != nil)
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
        // A dismissed preview waiting for its target size must still be a
        // preview (and fail isPresented), never bind later as an inline slot.
        private var preview: ChatMediaPreview?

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
