import Foundation

/// Local identity of this installation, independent of the selected host.
struct AboutAppInfo {
    static let current = Self(bundle: .main)

    let name: String
    let version: String
    let build: String
    let iconNames: [String]

    init(bundle: Bundle) {
        func string(_ key: String) -> String? { bundle.object(forInfoDictionaryKey: key) as? String }
        name = string("CFBundleDisplayName") ?? string("CFBundleName") ?? "—"
        version = string("CFBundleShortVersionString") ?? "—"
        build = string("CFBundleVersion") ?? "—"

        let icons = bundle.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        // Try the compiled catalog first, then actool’s device-sized PNGs.
        let catalog = primary?["CFBundleIconName"] as? String
        let files = primary?["CFBundleIconFiles"] as? [String] ?? []
        iconNames = [catalog].compactMap { $0 } + files.reversed()
    }

    var searchTerms: String { "About \(name) Version \(version) Build \(build)" }
}
