import AppKit
import ImageIO

enum MessageImageLimitTests {
    static func check() throws {
        func image(bytes: Int) -> ImageAttachment {
            ImageAttachment(name: "image.png", mediaType: "image/png", data: Data(repeating: 0, count: bytes))
        }
        let small = image(bytes: 1), full = image(bytes: 32 * 1024 * 1024)
        try ImageAttachment.validate([full])
        try expectFailure { try ImageAttachment.validate([full, small]) }
        try ImageAttachment.validate(Array(repeating: small, count: 600))
        try expectFailure { try ImageAttachment.validate(Array(repeating: small, count: 601)) }

        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8400, pixelsHigh: 8,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let original = bitmap.representation(using: .png, properties: [:])!
        let single = try ImageDrop.normalize(original, name: "wide.png", maximumSide: ImageAttachment.maximumSide(count: 14))
        let dense = try ImageDrop.fit(single, maximumSide: ImageAttachment.maximumSide(count: 15))
        func width(_ attachment: ImageAttachment) -> Int? {
            guard let source = CGImageSourceCreateWithData(attachment.data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
            return properties[kCGImagePropertyPixelWidth] as? Int
        }
        try expect(width(single) == 8192 && width(dense) == 4096 && dense.id == single.id)
        try expect(try ImageDrop.fit(dense, maximumSide: 4096) == dense)
    }
}
