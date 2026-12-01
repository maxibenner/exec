import SwiftUI

/// Held by a mounted tool row and, while expanded, its preview. Neither outlet
/// owns the other. The transcript only indexes these owners weakly.
@MainActor final class TranscriptVisual {
    let widget: VisualWidget
    private lazy var surface = VisualWidgetSurface(widget: widget)
    // Normally one slot per role. SwiftUI can briefly mount a replacement and
    // dismantle either host first; fall back to the newest surviving slot.
    private struct Outlet {
        weak var view: NSView?
        let isPreview: Bool
    }
    private var outlets: [Outlet] = []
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
            destination.addSubview(surface)
            surface.frame = destination.bounds
            surface.autoresizingMask = [.width, .height]
        } else {
            surface.removeFromSuperview()
        }
    }
}

/// The representable owns an empty native slot, not the reparentable NSView.
struct TranscriptVisualMount: NSViewRepresentable {
    let visual: TranscriptVisual
    var preview: ChatMediaPreview? = nil

    func makeNSView(context: Context) -> Slot { Slot() }
    func updateNSView(_ view: Slot, context: Context) { view.bind(visual, preview: preview) }
    static func dismantleNSView(_ view: Slot, coordinator: ()) { view.unbind() }

    final class Slot: NSView {
        private var visual: TranscriptVisual?
        private weak var preview: ChatMediaPreview?

        func bind(_ visual: TranscriptVisual, preview: ChatMediaPreview? = nil) {
            guard self.visual !== visual || self.preview !== preview else { return }
            unbind()
            self.visual = visual
            self.preview = preview
            visual.attach(self, preview: preview)
        }

        func unbind() {
            visual?.detach(self)
            visual = nil
            preview = nil
        }
    }
}
