import Foundation

/// Browser destinations shown in tool results never invoke non-web URL schemes.
enum WebLink {
    static func url(from text: String) -> URL? {
        guard text.utf8.count <= 2_048,
              text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let components = URLComponents(string: text),
              ["https", "http"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }
}
