#if canImport(ExecRemote)
import ExecRemote
#endif
import SwiftUI

struct OnboardingToolsPage: View {
    let store: ChatLibrary

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(PermissionPreset.allCases, id: \.self) { preset in
                    let choice = store.defaultPermissions.restoring(ToolPermissions(preset))
                    let selected = store.defaultPermissions == choice
                    Button {
                        store.setDefaultPermissions(choice)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(preset.label).font(.headline)
                                Text(summary(preset)).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("preset-\(preset.rawValue)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(12)
        }
    }

    private func summary(_ preset: PermissionPreset) -> String {
        switch preset {
        case .readOnly: "Read files and browse the web."
        case .standard: "Ask before edits, previews, image generation, and screen capture."
        case .autonomous: "Ask only before screen capture. Terminal stays off."
        }
    }
}
