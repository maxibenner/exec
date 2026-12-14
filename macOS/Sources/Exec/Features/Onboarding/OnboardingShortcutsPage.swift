import SwiftUI

struct OnboardingShortcutsPage: View {
    var body: some View {
        GroupBox {
            VStack(spacing: 10) {
                shortcut("New session", ["⌘", "T"], spoken: "Command T")
                shortcut("New session without workspace", ["⌘", "⇧", "T"], spoken: "Command Shift T")
                shortcut("Jump to session", ["⌘", "1–9"], spoken: "Command and a number from 1 to 9")
                shortcut("Stop response", ["esc"], spoken: "Escape")
                shortcut("Jump between sent messages", ["⌘", "↑ / ↓"], spoken: "Command Up Arrow or Command Down Arrow")
            }
            .padding(10)
        }
    }

    private func shortcut(_ action: LocalizedStringKey, _ keys: [String], spoken: LocalizedStringKey) -> some View {
        HStack(spacing: 6) {
            Text(action)
            Spacer(minLength: 0)
            ShortcutKeycaps(keys: keys)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(action))
        .accessibilityValue(Text(spoken))
    }
}
