import XCTest
@testable import ExecRemoteStore

final class AboutAppInfoTests: XCTestCase {
    func testAboutUsesInstalledBundleMetadataAndPrimaryIcon() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).bundle")
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let plist: [String: Any] = [
            "CFBundleName": "InternalName", "CFBundleDisplayName": "Fixture Remote",
            "CFBundleShortVersionString": "3.7", "CFBundleVersion": "421",
            "CFBundleIcons": ["CFBundlePrimaryIcon": ["CFBundleIconName": "FixtureIcon",
                                                      "CFBundleIconFiles": ["Fixture60x60"]]]
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))

        let resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let flatIcon = resources.appendingPathComponent("Fixture60x60@2x.png")
        try Data().write(to: flatIcon)
        let info = AboutAppInfo(bundle: try XCTUnwrap(Bundle(url: url)))
        XCTAssertEqual(info.name, "Fixture Remote")
        XCTAssertEqual(info.version, "3.7")
        XCTAssertEqual(info.build, "421")
        XCTAssertEqual(info.iconURL?.lastPathComponent, flatIcon.lastPathComponent)
        for query in ["about", "version 3.7", "build 421"] {
            XCTAssertTrue(info.searchTerms.localizedCaseInsensitiveContains(query), query)
        }
    }
}
