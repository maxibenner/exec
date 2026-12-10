import Foundation
import Security
import ExecRemote

struct SavedHost: Identifiable, Codable {
    let id: UUID
    var name: String
    var credential: PairedHost
    var discoveredHostType: RemoteHostType?
    var hostTypeOverride: RemoteHostType?
    var effectiveHostType: RemoteHostType? { hostTypeOverride ?? discoveredHostType }

    init(id: UUID = UUID(), name: String, credential: PairedHost,
         discoveredHostType: RemoteHostType? = nil, hostTypeOverride: RemoteHostType? = nil) {
        self.id = id
        self.name = name
        self.credential = credential
        self.discoveredHostType = discoveredHostType
        self.hostTypeOverride = hostTypeOverride
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        credential = try values.decode(PairedHost.self, forKey: .credential)
        // Missing or unrecognized appearance metadata must never strand a pairing.
        discoveredHostType = try? values.decode(RemoteHostType.self, forKey: .discoveredHostType)
        hostTypeOverride = try? values.decode(RemoteHostType.self, forKey: .hostTypeOverride)
    }
}

struct SavedHosts: Codable {
    var hosts: [SavedHost]
    var selectedID: UUID?

    init(hosts: [SavedHost] = [], selectedID: UUID? = nil) {
        self.hosts = hosts
        self.selectedID = selectedID
    }
}

enum SavedHostsCodec {
    static func encode(_ value: SavedHosts) throws -> Data {
        try JSONEncoder().encode(Payload(directory: value))
    }

    static func decode(_ data: Data) throws -> SavedHosts {
        try JSONDecoder().decode(Payload.self, from: data).directory
    }

    private struct Payload: Codable {
        private static let version = 1
        // Reserved for the legacy slot; UUID() never generates this ID.
        private static let legacyID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

        let directory: SavedHosts
        private enum CodingKeys: String, CodingKey { case version, directory }

        init(directory: SavedHosts) {
            self.directory = directory
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            // Once an envelope marker is present, malformed or unsupported data is never legacy.
            if values.contains(.version) || values.contains(.directory) {
                let version = try values.decode(Int.self, forKey: .version)
                guard version == Self.version else {
                    throw RemoteFailure("Unsupported saved host directory version.")
                }
                directory = try values.decode(SavedHosts.self, forKey: .directory)
            } else {
                let credential = try PairedHost(from: decoder)
                let host = SavedHost(id: Self.legacyID, name: "Paired Host", credential: credential)
                directory = SavedHosts(hosts: [host], selectedID: host.id)
            }
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(Self.version, forKey: .version)
            try values.encode(directory, forKey: .directory)
        }
    }
}

@MainActor enum DeviceStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.exec.remote.pairing",
        kSecAttrAccount as String: "host"
    ]

    static func loadHosts() throws -> SavedHosts {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return SavedHosts() }
        guard status == errSecSuccess, let data = item as? Data else {
            throw RemoteFailure("Could not read the saved host directory.")
        }
        return try SavedHostsCodec.decode(data)
    }

    static func saveHosts(_ value: SavedHosts) throws {
        let data = try SavedHostsCodec.encode(value)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var entry = query
            entry[kSecValueData as String] = data
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else {
                throw RemoteFailure("Could not save the host directory.")
            }
        } else if status != errSecSuccess {
            throw RemoteFailure("Could not update the saved host directory.")
        }
    }
}
