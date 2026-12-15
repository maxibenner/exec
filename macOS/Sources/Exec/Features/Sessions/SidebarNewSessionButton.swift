import AppKit
import SwiftUI

struct SidebarNewSessionButton: View {
    let action: (_ withoutWorkspace: Bool) -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glass
    @State private var expanded = false
    @State private var pendingChoice: UUID?
    @State private var selection: Choice?
    @AccessibilityFocusState private var focusedChoice: Choice?

    private enum Choice: String, CaseIterable {
        case choose = "Choose workspace"
        case without = "Without workspace"

        var icon: String { self == .choose ? "folder" : "bubble.left" }
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer {
                ZStack(alignment: .bottomTrailing) {
                    if expanded {
                        choices
                            .glassEffect(.regular, in: .rect(cornerRadius: 18))
                            .glassEffectID("newSession", in: glass)
                            .glassEffectTransition(.matchedGeometry)
                    } else {
                        Button { setExpanded(true) } label: { plus }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .tint(nil)
                            .accentColor(nil)
                            .help("New Session")
                            .glassEffectID("newSession", in: glass)
                            .glassEffectTransition(.matchedGeometry)
                    }
                }
                .fixedSize()
                .background(NewSessionMenuEvents(active: expanded, keyDown: keyDown, dismiss: dismiss))
            }
            // Keep the footer's scroll inset fixed as the glass grows up and left.
            .frame(width: 36, height: 36, alignment: .bottomTrailing)
            .onChange(of: isEnabled) { _, enabled in if !enabled { dismiss() } }
            .onDisappear { pendingChoice = nil; expanded = false }
        } else {
            Menu {
                ForEach(Choice.allCases, id: \.self) { choice in
                    Button(choice.rawValue, systemImage: choice.icon) { action(choice == .without) }
                }
            } label: { plus }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .tint(nil)
            .accentColor(nil)
            .help("New Session")
        }
    }

    private var plus: some View {
        Label("New Session", systemImage: "plus")
            .labelStyle(.iconOnly)
            .foregroundStyle(.primary)
            .font(.system(size: 14.5))
            .frame(width: 24, height: 24)
    }

    private var choices: some View {
        VStack(spacing: 0) {
            ForEach(Choice.allCases, id: \.self) { choice in
                let selected = selection == choice
                let selectedForeground = Color(nsColor: .selectedMenuItemTextColor)
                Button { choose(choice) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: choice.icon)
                            .foregroundStyle(selected ? selectedForeground : .secondary)
                            .frame(width: 16)
                            .accessibilityHidden(true)
                        Text(choice.rawValue)
                            .foregroundStyle(selected ? selectedForeground : .primary.opacity(0.75))
                            .lineLimit(1)
                    }
                    .font(.body)
                    .padding(.horizontal, 10)
                    .frame(width: 170, height: 32, alignment: .leading)
                    .background(selected ? Color(nsColor: .selectedContentBackgroundColor) : .clear,
                                in: .rect(cornerRadius: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityFocused($focusedChoice, equals: choice)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onHover { inside in
                    if inside { selection = choice }
                    else if selected { selection = nil }
                }
            }
        }
        .padding(5)
        // Catch clicks on the glass rim rather than activating a session underneath.
        .background { Color.clear.contentShape(Rectangle()).onTapGesture(perform: dismiss) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("New Session")
        .accessibilityAction(.escape, dismiss)
        .onAppear { focusedChoice = .choose }
    }

    private var menuAnimation: Animation? { reduceMotion ? nil : .snappy(duration: 0.28) }

    private func setExpanded(_ open: Bool) {
        pendingChoice = nil
        selection = nil
        withAnimation(menuAnimation) { expanded = open }
    }

    private func dismiss() { setExpanded(false) }

    private func choose(_ choice: Choice) {
        guard expanded, isEnabled else { return }
        guard let menuAnimation else {
            dismiss()
            action(choice == .without)
            return
        }

        // Run either choice after the visible collapse, without waiting for the spring's settling tail.
        let request = UUID()
        pendingChoice = request
        selection = nil
        withAnimation(menuAnimation, completionCriteria: .logicallyComplete) {
            expanded = false
        } completion: {
            // SwiftUI also completes interrupted animations, e.g. when the menu reopens.
            guard pendingChoice == request else { return }
            pendingChoice = nil
            action(choice == .without)
        }
    }

    // Don't move the first responder out of the composer just to navigate the menu.
    private func keyDown(_ event: NSEvent) -> Bool {
        guard expanded, isEnabled else { return false }
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            dismiss()
            return false
        }
        switch event.keyCode {
        case 53: dismiss() // Escape
        case 125, 126: // Down / Up, wrapping between the two choices.
            if let selection { self.selection = selection == .choose ? .without : .choose }
            else { selection = event.keyCode == 125 ? .choose : .without }
        case 36, 76, 49: // Return, keypad Enter, Space
            if !event.isARepeat, let selection { choose(selection) }
        default:
            dismiss()
            return false
        }
        return true
    }
}

/// Listen only while the menu is open. The bounds here are the full menu, not the footer's inset.
private struct NewSessionMenuEvents: NSViewRepresentable {
    let active: Bool
    let keyDown: (NSEvent) -> Bool
    let dismiss: () -> Void

    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ view: Host, context: Context) { view.callbacks = active ? self : nil }
    static func dismantleNSView(_ view: Host, coordinator: ()) { view.callbacks = nil }

    final class Host: NSView {
        var callbacks: NewSessionMenuEvents? {
            didSet { if (oldValue == nil) != (callbacks == nil) { updateMonitor() } }
        }
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateMonitor() }

        private func updateMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            NotificationCenter.default.removeObserver(self)
            guard callbacks != nil, let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(resignedKey),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
                guard let self, let menu = self.callbacks, let window = self.window else { return event }
                if event.window !== window || self.isHiddenOrHasHiddenAncestor {
                    menu.dismiss()
                } else if event.type == .keyDown {
                    return menu.keyDown(event) ? nil : event
                } else if event.type != .leftMouseDown || !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    menu.dismiss()
                }
                return event
            }
        }

        @objc private func resignedKey() { callbacks?.dismiss() }
    }
}
