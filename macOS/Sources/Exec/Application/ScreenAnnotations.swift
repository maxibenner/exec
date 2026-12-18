import AppKit

@MainActor protocol AnnotationLayer {
    func replace(_ annotations: [ScreenAnnotation], on screen: NSScreen)
    func dismiss()
}

extension ScreenAnnotationPanel: AnnotationLayer {}

/// Replacement is per conversation, not per display. No foreground-session gate.
@MainActor final class ScreenAnnotations: NSObject {
    private var panels: [UUID: any AnnotationLayer] = [:]
    private let makeLayer: () -> any AnnotationLayer

    init(makeLayer: @escaping () -> any AnnotationLayer = { ScreenAnnotationPanel() }) {
        self.makeLayer = makeLayer
    }

    private var monitors: [Any] = []

    func replace(_ items: [ScreenAnnotation], for conversation: UUID) -> Bool {
        guard items.count <= 20 else { return false }
        if items.isEmpty {
            dismiss(conversation)
            return true
        }
        let captured = NSApplication.shared.windows.lazy.compactMap {
            ($0.windowController as? QuickSessionController)?.annotationScreen(for: conversation)
        }.first
        guard let screen = captured ?? NSScreen.screens.first else { return false }
        if panels.isEmpty { monitorInteractions() }
        let panel = panels[conversation] ?? makeLayer()
        panels[conversation] = panel
        panel.replace(items, on: screen)
        return true
    }

    private func monitorInteractions() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
                                          .magnify, .rotate, .swipe, .smartMagnify]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            self?.invalidate()
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask.union(.keyDown), handler: { [weak self] event in
            self?.interaction(in: event.window)
            return event
        }) { monitors.append(local) }
        let center = NotificationCenter.default
        for name in [NSApplication.didResignActiveNotification, NSApplication.didChangeScreenParametersNotification] {
            center.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(changed(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    func interaction(in target: NSWindow?) {
        if (target?.sheetParent ?? target)?.windowController is QuickSessionController { return }
        invalidate()
    }

    @objc private func changed(_ note: Notification) { invalidate() }

    func dismiss(_ conversation: UUID) {
        panels.removeValue(forKey: conversation)?.dismiss()
        if panels.isEmpty { invalidate() }
    }

    func invalidate() {
        for panel in panels.values { panel.dismiss() }
        panels.removeAll()
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}
