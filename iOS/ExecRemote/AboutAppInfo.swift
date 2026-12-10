import Foundation

/// Local identity of this installation, independent of the selected host.
struct AboutAppInfo {
    static let current = Self(bundle: .main)

    let name: String
    let version: String
    let build: String
    let iconURL: URL?

    init(bundle: Bundle) {
        func string(_ key: String) -> String? { bundle.object(forInfoDictionaryKey: key) as? String }
        name = string("CFBundleDisplayName") ?? string("CFBundleName") ?? "—"
        version = string("CFBundleShortVersionString") ?? "—"
        build = string("CFBundleVersion") ?? "—"

        let icons = bundle.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        // CFBundleIconName identifies layered app artwork, not a UIImage asset.
        // Use only the flat PNGs that actool exports alongside the catalog.
        let files = primary?["CFBundleIconFiles"] as? [String] ?? []
        iconURL = files.reversed().lazy.compactMap { file -> URL? in
            let stem = (file as NSString).deletingPathExtension
            for suffix in ["@3x", "@2x", ""] {
                if let url = bundle.url(forResource: stem + suffix, withExtension: "png") { return url }
            }
            return nil
        }.first
    }

    var searchTerms: String { "About \(name) Version \(version) Build \(build)" }
}
