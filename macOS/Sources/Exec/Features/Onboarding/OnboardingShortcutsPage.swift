import SwiftUI

struct OnboardingShortcutsPage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("Sessions") {
                VStack(spacing: 8) {
                    shortcut("New session", "⌘T", spoken: "Command T")
                    shortcut("Open sidebar session 1–9", "⌘1–9", spoken: "Command and a number from 1 to 9")
                    shortcut("Show or hide sidebar", "⌘S", spoken: "Command S")
                }
            }

            GroupBox("Conversation") {
                VStack(spacing: 8) {
                    shortcut("Send message", "Return", spoken: "Return")
                    shortcut("Insert line break", "⇧Return", spoken: "Shift Return")
                    shortcut("Stop response", "⌘.", spoken: "Command Period")
                    shortcut("Previous or next sent message", "⌘↑ / ⌘↓", spoken: "Command Up Arrow or Command Down Arrow")
                }
            }
        }
        .padding(24)
    }

    private func shortcut(_ action: LocalizedStringKey, _ keys: String, spoken: LocalizedStringKey) -> some View {
        LabeledContent {
            Text(verbatim: keys)
                .monospacedDigit()
        } label: {
            Text(action)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(action))
        .accessibilityValue(Text(spoken))
    }
}
