import SwiftUI

struct OnboardingShortcutsPage: View {
    var body: some View {
        GroupBox {
            OnboardingColumns {
                section("Sessions", symbol: "sidebar.left") {
                    shortcut("New session", ["⌘", "T"], spoken: "Command T")
                    shortcut("Jump to session", ["⌘", "1–9"], spoken: "Command and a number from 1 to 9")
                    shortcut("Toggle sidebar", ["⌘", "S"], spoken: "Command S")
                }
            } trailing: {
                section("Conversation", symbol: "bubble.left") {
                    shortcut("Send message", ["↩"], spoken: "Return")
                    shortcut("Insert line break", ["⇧", "↩"], spoken: "Shift Return")
                    shortcut("Stop response", ["⌘", "."], spoken: "Command Period")
                    shortcut("Browse sent messages", ["⌘", "↑ / ↓"], spoken: "Command Up Arrow or Command Down Arrow")
                }
            }
            .padding(.vertical, 10)
        }
    }

    private func section<Rows: View>(_ title: LocalizedStringKey, symbol: String,
                                     @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: symbol).font(.headline).accessibilityAddTraits(.isHeader)
                .padding(.bottom, 4)
            rows()
        }
    }

    private func shortcut(_ action: LocalizedStringKey, _ keys: [String], spoken: LocalizedStringKey) -> some View {
        HStack(spacing: 6) {
            Text(action)
            Spacer(minLength: 0)
            HStack(spacing: 3) {
                ForEach(keys, id: \.self) { key in
                    Text(verbatim: key).font(.system(.subheadline, design: .rounded, weight: .medium))
                        .padding(.horizontal, 4).frame(minWidth: 20, minHeight: 20)
                        .background(.background, in: RoundedRectangle(cornerRadius: 4))
                        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary) }
                }
            }
            .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(action))
        .accessibilityValue(Text(spoken))
    }
}
