import SwiftUI

enum AppAppearance: String, CaseIterable {
    case system, light, dark

    static let preferenceKey = "appAppearance"

    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

struct AppearanceSettingsView: View {
    @AppStorage(AppAppearance.preferenceKey) private var mode = AppAppearance.system

    var body: some View {
        Form {
            Picker("Appearance", selection: $mode) {
                ForEach(AppAppearance.allCases, id: \.self) { mode in
                    Text(mode.rawValue.capitalized).tag(mode)
                }
            }
            .pickerStyle(.menu)
        }
        .formStyle(.grouped)
    }
}
