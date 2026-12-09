import AppKit
import SwiftUI

extension View {
    func investigationLoupe(transcript: TranscriptState) -> some View {
        modifier(InvestigationLoupeOverlay(transcript: transcript))
    }
}

private struct InvestigationLoupeOverlay: ViewModifier {
    let transcript: TranscriptState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let controller = transcript.investigations
        let loupe = controller.loupe
        content.overlay {
            GeometryReader { _ in
                if let selection = loupe.selection {
                    SelectionLoupeButton {
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) { loupe.dismiss() }
                        selection.investigate()
                    }
                    .frame(width: SelectionLoupe.side, height: SelectionLoupe.side)
                    .anchorPreference(key: TranscriptCursorOverlayBounds.self, value: .bounds) { [$0] }
                    .onHover { if $0 { NSCursor.arrow.set() } }
                    .position(selection.center)
                    .id(selection.id)
                    .transition(.asymmetric(insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: SelectionLoupe.entranceTravel)),
                                            removal: .identity))
                }
            }
            // Measure this overlay in its own pane, which may sit beside a sidebar.
            .background(InvestigationLoupeHost(state: loupe))
            .animation(.easeOut(duration: 0.18), value: loupe.selection?.id)
        }
        .onChange(of: transcript.preview != nil) { _, visible in
            if visible { loupe.dismiss() }
        }
    }
}

private struct InvestigationLoupeHost: NSViewRepresentable {
    let state: InvestigationLoupeState
    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ view: Host, context: Context) { view.attach(state) }
    static func dismantleNSView(_ view: Host, coordinator: ()) { view.attach(nil) }

    final class Host: NSView {
        private weak var state: InvestigationLoupeState?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func attach(_ next: InvestigationLoupeState?) {
            if state !== next, let state, state.host === self {
                state.dismiss()
                state.host = nil
            }
            state = next
            next?.host = self
        }
    }
}

@MainActor private struct SelectionLoupe: Identifiable {
    static let side: CGFloat = 38
    static let faceRadius: CGFloat = 14
    static let highlightGap: CGFloat = 2
    static let entranceTravel: CGFloat = 2
    static let buttonBounds = CGRect(x: 0, y: 0, width: side, height: side)
    let id = UUID()
    let endpoint: CGPoint
    let size: CGSize
    let investigate: () -> Void

    var center: CGPoint {
        let inset = Self.side / 2 + 4
        let x = min(max(endpoint.x, inset), size.width - inset)
        // Stay next to the active line even when an earlier line is also highlighted.
        let y = endpoint.y - Self.faceRadius - Self.highlightGap
        return CGPoint(x: x, y: min(max(y, inset), size.height - inset))
    }

    func contains(_ point: CGPoint) -> Bool {
        Self.buttonBounds.offsetBy(dx: center.x - Self.side / 2, dy: center.y - Self.side / 2).contains(point)
    }
}

private struct SelectionLoupeButton: View {
    let investigate: () -> Void

    var body: some View {
        let button = Button {
            investigate()
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 19, height: 19)
        }
        Group {
            if #available(macOS 26.0, *) {
                button.buttonStyle(.glass)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .buttonBorderShape(.circle)
        .accessibilityLabel("Investigate selected text")
    }
}

@MainActor @Observable final class InvestigationLoupeState: NSObject {
    fileprivate private(set) var selection: SelectionLoupe?
    @ObservationIgnored fileprivate weak var host: NSView?
    @ObservationIgnored private var monitor: Any?

    func offer(in window: NSWindow, endpoint: CGPoint, investigate: @escaping () -> Void) {
        guard let host, host.window === window else { return }
        let point = host.convert(endpoint, from: nil)
        guard host.bounds.contains(point) else { return }
        dismiss()
        selection = SelectionLoupe(endpoint: point, size: host.bounds.size, investigate: investigate)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown,
                                                             .otherMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            guard let self, let selection = self.selection, let host = self.host,
                  event.window === host.window else { return event }
            if event.type != .leftMouseDown || !selection.contains(host.convert(event.locationInWindow, from: nil)) {
                self.dismiss()
            }
            return event
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
        }
    }

    @objc private func windowChanged(_ notification: Notification) { dismiss() }

    func dismiss() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
        selection = nil
    }
}
