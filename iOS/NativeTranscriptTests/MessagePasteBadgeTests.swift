import ExecRemote
import UIKit
import XCTest

@MainActor final class MessagePasteBadgeTests: XCTestCase {
    private func range(_ start: Int, _ length: Int) -> RemoteJSON {
        .object(["start": .number(Double(start)), "length": .number(Double(length))])
    }

    func testAdjacentPastesRenderAsSingleCharactersAndCopyVerbatim() throws {
        let prefix = "🐈[", first = " cafe\u{301}\r\n雪\t", second = "👩🏽‍💻", suffix = "]尾"
        let source = prefix + first + second + suffix
        let metadata: RemoteJSON = .array([range(prefix.utf8.count, first.utf8.count),
                                          range((prefix + first).utf8.count, second.utf8.count)])
        let runs = MessagePasteRun.resolve(metadata, in: source)
        let position = prefix.utf16.count
        let view = MessagePasteTextView()
        for surface in [MessageTextSurface.sent, .neutral] {
            view.update(source: source + "\n[Image attachment]", pastes: runs, surface: surface)
            XCTAssertEqual(view.text, prefix + "\u{fffc}\u{fffc}" + suffix + "\n[Image attachment]")
            XCTAssertEqual(view.accessibilityValue, source + "\n[Image attachment]")
            for (offset, title) in ["2 pasted words", "0 pasted words"].enumerated() {
                let badge = try XCTUnwrap(view.attributedText.attribute(.attachment, at: position + offset,
                                                                        effectiveRange: nil) as? MessagePasteBadge)
                XCTAssertEqual(badge.title, title)
                XCTAssertNotNil(badge.image)
            }
            XCTAssertEqual(view.attributedText.attribute(.foregroundColor, at: position, effectiveRange: nil) as? UIColor, surface.textColor)
            for (selection, expected) in [(NSRange(location: position, length: 1), first),
                                          (NSRange(location: position + 1, length: 2), second + "]"),
                                          (NSRange(location: 0, length: view.attributedText.length), source + "\n[Image attachment]")] {
                XCTAssertEqual(view.expandedText(in: selection).map { Array($0.utf8) }, Array(expected.utf8))
            }
        }
        // Metadata may arrive or disappear without changing text (or the row ID).
        view.update(source: source + "\n[Image attachment]", pastes: [], surface: .neutral)
        XCTAssertEqual(view.text, source + "\n[Image attachment]")
    }

    func testMalformedRangesFallBackAndScalarBoundariesRemainValid() {
        let source = "X🦊e\u{301} tail"
        let valid = range(0, 1)
        for invalid in [range(-1, 1), range(1, 0), range(1, -1), range(100, 1), range(1, .max), range(.max, .max),
                        range(2, 3), range(1, 3), valid, .string("invalid"), .object(["start": .number(1.5), "length": .number(4)])] {
            XCTAssertTrue(MessagePasteRun.resolve(.array([valid, invalid]), in: source).isEmpty)
        }
        XCTAssertTrue(MessagePasteRun.resolve(.null, in: source).isEmpty)
        let runs = MessagePasteRun.resolve(.array([range(6, 2)]), in: source)
        XCTAssertEqual(runs, [MessagePasteRun(range: NSRange(location: 4, length: 1), text: "\u{301}")])
        let view = MessagePasteTextView()
        view.update(source: source, pastes: runs, surface: .sent)
        XCTAssertEqual(view.text, "X🦊e\u{fffc} tail")
    }

    func testBadgeFitsBodyLineAndWrapsAsAnInlineUnit() {
        let view = MessagePasteTextView()
        TranscriptMessageStyle.configure(view)
        view.textContainerInset = .zero
        let paste = String(repeating: "abc\n", count: 100)
        let source = "A" + paste + "Z"
        let runs = MessagePasteRun.resolve(.array([range(1, paste.utf8.count)]), in: source)
        func height(_ width: CGFloat) -> CGFloat {
            view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        }
        view.update(source: "AZ", pastes: [], surface: .sent)
        let baseline = height(390)
        view.update(source: source, pastes: runs, surface: .sent)
        XCTAssertEqual(height(390), baseline, accuracy: 1)
        XCTAssertGreaterThan(height(90), baseline)
        XCTAssertLessThanOrEqual(height(90), baseline * 3 + 1)
    }
}
