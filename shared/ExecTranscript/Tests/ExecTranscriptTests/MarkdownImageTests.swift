import CoreGraphics
import Foundation
import Testing
import ExecTranscript

struct MarkdownImageParsingTests {
    private let first = UUID(uuidString: "abcdefab-1234-5678-90ab-abcdefabcdef")!
    private let second = UUID(uuidString: "deadbeef-1234-5678-90ab-abcdefabcdef")!

    private func image(_ alt: String, _ id: UUID) -> String {
        "![\(alt)](asset:\(id.uuidString.lowercased()))"
    }

    private func flattened(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
        blocks.flatMap { [$0] + flattened($0.children) }
    }

    @Test func imageOnlyParagraphPreservesOrderRepeatsAndFallbackAlt() throws {
        let firstImage = image("**Sky** &amp; sea 🌊", first)
        let secondImage = "![Beach](asset:\(second.uuidString))"
        let blocks = MarkdownDocument.parse("\(firstImage) \t\(secondImage)\r\n\(image("", first)) \(firstImage)\r\n \t\r\n\(image("", second))")
        #expect(blocks.count == 2)
        let paragraph = try #require(blocks.first)
        #expect(paragraph.kind == .paragraph)
        #expect(paragraph.imageReferences.map(\.id) == [first, second, first, first])
        #expect(paragraph.imageReferences.map(\.alt) == ["Sky & sea 🌊", "Beach", "", "Sky & sea 🌊"])
        #expect(String(paragraph.text.characters).filter { !$0.isWhitespace } == "Sky&sea🌊BeachSky&sea🌊")
        #expect(paragraph.text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
        let emptyAlt = try #require(blocks.last)
        #expect(emptyAlt.imageReferences.map(\.id) == [second])
        #expect(emptyAlt.imageReferences.map(\.alt) == [""])
        #expect(emptyAlt.text.characters.isEmpty)
    }

    @Test func onlyOpaqueManagedDestinationsQualify() throws {
        let uuid = first.uuidString.lowercased()
        for destination in [
            "https://example.org/image.png", "file:///tmp/image.png", "data:image/png;base64,eA==", "image.png",
            "asset:/\(uuid)", "asset://\(uuid)", "asset:\(uuid)/image", "asset:\(uuid)?size=1", "asset:\(uuid)#preview",
            "asset:1234", "asset:%61\(uuid.dropFirst())",
        ] {
            let blocks = MarkdownDocument.parse("\(image("Good", first))\n\n![Fallback](\(destination))")
            #expect(blocks.count == 2, "\(destination)")
            #expect(blocks.first?.imageReferences.map(\.id) == [first], "\(destination)")
            let unsupported = try #require(blocks.last)
            #expect(unsupported.imageReferences.isEmpty, "\(destination)")
            #expect(String(unsupported.text.characters) == "Fallback", "\(destination)")
            #expect(unsupported.text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil }, "\(destination)")
        }
    }

    @Test func mixedOrNonParagraphContentNeverQualifies() {
        let managed = image("Label", first)
        let cases: [(source: String, fallback: String)] = [
            ("Before \(managed)", "Before Label"), ("\(managed)\nAfter", "After"),
            ("\(managed) ![External](https://example.org/image.png)", "Label External"),
            ("\(managed)\(managed)", "LabelLabel"), ("\(image("", first))\(managed)", "Label"),
            ("\(managed)  \n\(managed)", "Label\nLabel"),
            ("\(managed)\\\n\(managed)", "Label\nLabel"),
            ("**\(managed)**", "Label"), ("# \(managed)", "Label"),
            ("| \(managed) |\n| --- |", "Label"), ("[\(managed)](https://example.org)", "Label"),
            ("`\(managed)`", managed), ("```markdown\n\(managed)\n```", managed), ("    \(managed)", managed),
            ("<span>\(managed)</span>", "<span>Label</span>"), ("<div>\n\(managed)\n</div>", managed),
            ("<img alt=\"Label\" src=\"asset:\(first.uuidString)\">", "<img"), ("\\\(managed)", "!Label"),
        ]
        for (source, fallback) in cases {
            let blocks = flattened(MarkdownDocument.parse(source))
            let text = blocks.map { String($0.text.characters) }.joined()
            #expect(blocks.allSatisfy { $0.imageReferences.isEmpty }, "\(source)")
            #expect(text.contains(fallback), "\(source)")
            #expect(!text.contains("\u{fffc}"), "\(source)")
        }
    }

    @Test func nestedParagraphsAndSafeLinksKeepTheirExistingStructure() {
        let managed = image("Label", first)
        let blocks = MarkdownDocument.parse("""
        > \(managed)
        >
        > [Safe](https://example.org) [Managed](asset:\(first)) [File](file:///tmp/image.png) [HTTP](http://example.org)

        - \(managed)
        """)
        let flat = flattened(blocks)
        #expect(flat.filter { !$0.imageReferences.isEmpty }.map(\.kind) == [.paragraph, .paragraph])
        #expect(flat.flatMap(\.imageReferences).map(\.id) == [first, first])
        #expect(flat.flatMap { $0.text.runs.compactMap(\.link) } == [
            URL(string: "https://example.org")!, URL(string: "http://example.org")!,
        ])
    }

    @Test func streamingRequiresCompleteImagesAndKeepsBlankLineBoundaries() {
        let prefix = image("First", first)
        let complete = image("Second", second)
        let partial = String(complete.dropLast())
        #expect(MarkdownDocument.parse(partial).flatMap(\.imageReferences).isEmpty)
        #expect(MarkdownDocument.parse("\(prefix)\n\(partial)").flatMap(\.imageReferences).isEmpty)
        #expect(MarkdownDocument.parse("```markdown\n\(prefix)\n\(complete)").flatMap(\.imageReferences).isEmpty)
        #expect(MarkdownDocument.parse("\(prefix)\n\n\(partial)").flatMap(\.imageReferences).map(\.id) == [first])
        #expect(MarkdownDocument.parse("\(prefix)\n\(complete)").flatMap(\.imageReferences).map(\.id) == [first, second])
    }
}

struct MarkdownImageLayoutTests {
    @Test func wrapsLeftInOrderWithExactFitsAndNoTrailingSpacing() {
        let result = MarkdownImageLayout.layout(aspectRatios: [1, 0.5, 2, 0.5, 1], availableWidth: 248)
        #expect(result.frames == [
            CGRect(x: 0, y: 0, width: 160, height: 160),
            CGRect(x: 168, y: 0, width: 80, height: 160),
            CGRect(x: 0, y: 168, width: 248, height: 160),
            CGRect(x: 0, y: 336, width: 80, height: 160),
            CGRect(x: 88, y: 336, width: 160, height: 160),
        ])
        #expect(result.height == 496)
    }

    @Test func invalidRatiosUseFallbackAndEvenExtremeRatiosStayInBounds() {
        let width: CGFloat = 800
        let result = MarkdownImageLayout.layout(aspectRatios: [0, -1, .infinity, .nan, .greatestFiniteMagnitude], availableWidth: width)
        #expect(result.frames.count == 5)
        for frame in result.frames.dropLast() {
            #expect(abs(frame.width - 160 * (4.0 / 3.0)) < 0.0001)
            #expect(frame.height == 160)
            #expect(frame.minX >= 0)
            #expect(frame.maxX <= width)
        }
        #expect(result.frames.last == CGRect(x: 0, y: 336, width: width, height: 160))
        #expect(result.height == 496)
        let narrow = MarkdownImageLayout.layout(aspectRatios: [1, .nan], availableWidth: 1)
        #expect(narrow.frames.map(\.width) == [1, 1])
        #expect(narrow.frames.map(\.minX) == [0, 0])
        #expect(narrow.height == 328)
    }

    @Test func unusableWidthOrEmptyInputHasNoFramesOrHeight() {
        let unusableWidths: [CGFloat] = [0, -1, .infinity, -.infinity, .nan]
        for width in unusableWidths {
            let result = MarkdownImageLayout.layout(aspectRatios: [1], availableWidth: width)
            #expect(result.frames.isEmpty)
            #expect(result.height == 0)
        }
        let empty = MarkdownImageLayout.layout(aspectRatios: [], availableWidth: 320)
        #expect(empty.frames.isEmpty)
        #expect(empty.height == 0)
    }
}
