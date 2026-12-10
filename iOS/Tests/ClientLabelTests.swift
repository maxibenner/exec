import XCTest
@testable import ExecRemoteStore

@MainActor final class ClientLabelTests: XCTestCase {
    func testNormalizationTrimsWhitespaceAndRemovesControls() {
        XCTAssertEqual(ClientLabel.normalized(" \nÉlo\u{85}die’s\t Phone \r"), "Élodie’s Phone")
        XCTAssertEqual(ClientLabel.normalized(" \t\u{0}\u{7f}"), "iPhone")
    }

    func testByteLimitKeepsWholeCharactersAndDropsTrailingWhitespace() {
        let emoji = "👩🏽‍💻"
        let prefix = String(repeating: "a", count: 80 - emoji.utf8.count)
        XCTAssertEqual(ClientLabel.normalized(prefix + emoji + "!"), prefix + emoji)
        XCTAssertEqual(ClientLabel.normalized(prefix + " " + emoji), prefix)
        let oversizedCharacter = "e" + String(repeating: "\u{301}", count: 40)
        XCTAssertEqual(ClientLabel.normalized(oversizedCharacter), "iPhone")
    }
}
