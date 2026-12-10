import Foundation
import XCTest
import ExecRemote
@testable import ExecRemoteStore

final class SavedHostsTests: XCTestCase {
    func testRoundTripPreservesOrderNamesSelectionAndCredentials() throws {
        let decoder = JSONDecoder()
        var paired = try decoder.decode(PairedHost.self, from: legacyData())
        paired.invitation.secret = nil
        let pending = try decoder.decode(PairedHost.self, from: legacyData(keyByte: 2))
        let work = SavedHost(name: "Work Mac", credential: paired)
        let home = SavedHost(name: "Home Mac", credential: pending)
        let directory = SavedHosts(hosts: [work, home], selectedID: home.id)

        let decoded = try SavedHostsCodec.decode(SavedHostsCodec.encode(directory))

        XCTAssertEqual(decoded.hosts.map(\.id), [work.id, home.id])
        XCTAssertEqual(decoded.hosts.map(\.name), [work.name, home.name])
        XCTAssertEqual(decoded.selectedID, home.id)
        for (actual, expected) in zip(decoded.hosts, directory.hosts) {
            assertCredential(actual.credential, matches: expected.credential)
        }
    }

    func testLegacyCredentialMigratesWithStableSelectedID() throws {
        let data = legacyData()
        let expected = try JSONDecoder().decode(PairedHost.self, from: data)
        let first = try SavedHostsCodec.decode(data)
        let second = try SavedHostsCodec.decode(data)

        XCTAssertEqual(first.hosts.count, 1)
        let host = try XCTUnwrap(first.hosts.first)
        XCTAssertEqual(host.name, "Paired Host")
        XCTAssertEqual(first.selectedID, host.id)
        XCTAssertEqual(second.hosts.first?.id, host.id)
        assertCredential(host.credential, matches: expected)

        let persisted = try SavedHostsCodec.decode(SavedHostsCodec.encode(first))
        XCTAssertEqual(persisted.hosts.map(\.id), [host.id])
        XCTAssertEqual(persisted.selectedID, host.id)
    }

    func testEmptyDirectoryRoundTripsAsVersionedData() throws {
        let data = try SavedHostsCodec.encode(SavedHosts())
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["version"] as? Int, 1)
        let decoded = try SavedHostsCodec.decode(data)
        XCTAssertTrue(decoded.hosts.isEmpty)
        XCTAssertNil(decoded.selectedID)
    }

    func testCorruptDataThrows() {
        XCTAssertThrowsError(try SavedHostsCodec.decode(Data()))
        XCTAssertThrowsError(try SavedHostsCodec.decode(Data(#"{"version":1,"directory":{}}"#.utf8)))
        XCTAssertThrowsError(try SavedHostsCodec.decode(Data(#"{"directory":{"hosts":[]}}"#.utf8)))
    }

    func testFutureVersionThrowsEvenWhenLegacyFieldsExist() throws {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyData()) as? [String: Any])
        root["version"] = 2
        root["directory"] = ["hosts": [] as [String]]
        let data = try JSONSerialization.data(withJSONObject: root)
        XCTAssertThrowsError(try SavedHostsCodec.decode(data))
    }

    private func legacyData(keyByte: UInt8 = 1) -> Data {
        Data("""
        {
          "invitation": {
            "version": 1,
            "relay": "wss://relay.example.invalid",
            "route": "\(String(repeating: "a", count: 64))",
            "hostKey": "\(Data(repeating: keyByte, count: 32).base64EncodedString())",
            "secret": "\(String(repeating: "b", count: 64))",
            "expires": 1234.5,
            "localDevelopment": false
          },
          "devicePrivateKey": "\(Data(repeating: keyByte ^ 0xff, count: 32).base64EncodedString())",
          "deviceName": "Fixture iPhone"
        }
        """.utf8)
    }

    private func assertCredential(
        _ actual: PairedHost,
        matches expected: PairedHost,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(actual), try encoder.encode(expected), file: file, line: line)
    }
}
