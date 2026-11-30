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
        #expect(paragraph.imageReferences.map(\.source) == [.asset(first), .asset(second), .asset(first), .asset(first)])
        #expect(paragraph.imageReferences.map(\.alt) == ["Sky & sea 🌊", "Beach", "", "Sky & sea 🌊"])
        #expect(String(paragraph.text.characters).filter { !$0.isWhitespace } == "Sky&sea🌊BeachSky&sea🌊")
        #expect(paragraph.text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
        let emptyAlt = try #require(blocks.last)
        #expect(emptyAlt.imageReferences.map(\.source) == [.asset(second)])
        #expect(emptyAlt.imageReferences.map(\.alt) == [""])
        #expect(emptyAlt.text.characters.isEmpty)
    }

    @Test func workspaceAndHTTPSDestinationsRenderWithoutAssetSyntax() throws {
        let url = "HTTPS://example.org:8443/images/a%20b.png?size=1#preview"
        let blocks = MarkdownDocument.parse("""
        ![Logo](docs/img/logo.png) ![Café](./.screens/Caf%C3%A9%20light.png)
        ![Screen][screen] ![Remote](\(url))

        [screen]: <examples/launch screen (2).png>
        """)
        let paragraph = try #require(blocks.first)
        #expect(blocks.count == 1)
        #expect(paragraph.imageReferences.map(\.source) == [
            .workspace("docs/img/logo.png"), .workspace(".screens/Café light.png"),
            .workspace("examples/launch screen (2).png"), .https(url),
        ])
        #expect(paragraph.imageReferences.map(\.alt) == ["Logo", "Café", "Screen", "Remote"])
        #expect(paragraph.kind == .paragraph)
    }

    @Test func rejectsUnsupportedAndMalformedDestinations() throws {
        let uuid = first.uuidString.lowercased()
        for destination in [
            "http://example.org/image.png", "file:///tmp/image.png", "data:image/png;base64,eA==", "//example.org/image.png",
            "/tmp/image.png", "%2Ftmp/image.png", "~/image.png", "../image.png", "docs/../image.png",
            "docs/%2e%2E/image.png", "docs%2f..%2fimage.png", "docs/%252e%252e/image.png", "docs/../%CC%81image.png",
            "%2F%CC%81image.png", "C:/image.png", "C%3A/image.png", "path%5Cimage.png", "path%00image.png",
            "path%0Aimage.png", "path%zzimage.png", "path%FFimage.png", "docs/", "docs//image.png",
            "image.png?size=1", "image.png#preview", "image%3Fsize.png", "image%23preview.png",
            "https:example.org/image.png", "https:///image.png", "https://user:pass@example.org/image.png",
            "https://user@example.org/image.png", "https://@example.org/image.png", "https://%2Fexample.org/image.png",
            "https://example.org:65536/image.png", "https://example.org:bad/image.png",
            "asset:/\(uuid)", "asset://\(uuid)", "asset:\(uuid)/image", "asset:\(uuid)?size=1", "asset:\(uuid)#preview",
            "asset:1234", "asset:%61\(uuid.dropFirst())",
        ] {
            let blocks = MarkdownDocument.parse("\(image("Good", first))\n\n![Fallback](\(destination))")
            #expect(blocks.count == 2, "\(destination)")
            #expect(blocks.first?.imageReferences.map(\.source) == [.asset(first)], "\(destination)")
            let unsupported = try #require(blocks.last)
            #expect(unsupported.imageReferences.isEmpty, "\(destination)")
            #expect(String(unsupported.text.characters) == "Fallback", "\(destination)")
            #expect(unsupported.text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil }, "\(destination)")
        }
    }

    @Test func previewBudgetIsSharedAcrossSourcesAndDoesNotSplitParagraphs() {
        let direct = "![Local](docs/image.png) ![Remote](https://example.org/image.png)"
        let pair = "\(image("Stored", first)) ![Local](docs/image.png)"
        let source = Array(repeating: pair, count: 31).joined(separator: "\n\n")
            + "\n\n\(pair) \(direct)\n\n\(direct)\n\n\(image("Late", second))"
        let blocks = MarkdownDocument.parse(source)
        #expect(blocks.flatMap(\.imageReferences).count == 64)
        #expect(blocks.dropFirst(31).map { $0.imageReferences.map(\.source) } == [
            [], [.workspace("docs/image.png"), .https("https://example.org/image.png")], [],
        ])
        #expect(blocks.dropFirst(31).first?.text.characters.isEmpty == false)
    }

    @Test func mixedOrNonParagraphContentNeverQualifies() {
        let managed = image("Label", first)
        let cases: [(source: String, fallback: String)] = [
            ("Before \(managed)", "Before Label"), ("\(managed)\nAfter", "After"),
            ("\(managed) ![External](http://example.org/image.png)", "Label External"),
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
        #expect(flat.flatMap(\.imageReferences).map(\.source) == [.asset(first), .asset(first)])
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
        #expect(MarkdownDocument.parse("\(prefix)\n\n\(partial)").flatMap(\.imageReferences).map(\.source) == [.asset(first)])
        #expect(MarkdownDocument.parse("\(prefix)\n\(complete)").flatMap(\.imageReferences).map(\.source) == [.asset(first), .asset(second)])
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
