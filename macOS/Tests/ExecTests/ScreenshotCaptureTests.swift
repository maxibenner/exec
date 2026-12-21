import AppKit

@MainActor struct ScreenshotCaptureTests {
    func largeScreenshot() throws {
        let config = try ScreenshotCapture.configuration(contentSize: CGSize(width: 1280, height: 720), pointPixelScale: 2)
        try expect(config.width == 2560 && config.height == 1440)
        // High-detail synthetic desktop: its lossless PNG exceeds both 4 and 8 MiB.
        guard let context = CGContext(data: nil, width: config.width, height: config.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), let pixels = context.data else {
            throw CheckFailure(description: "Missing test pixels")
        }
        arc4random_buf(pixels, context.bytesPerRow * context.height)
        guard let frame = context.makeImage() else { throw CheckFailure(description: "Missing test frame") }
        let tool = try ScreenshotCapture.encode(frame)
        try expect(tool.mediaType == "image/jpeg" && tool.data.count <= 8 * 1024 * 1024)
        try expect(NSBitmapImageRep(data: tool.data)?.pixelsWide == config.width)
    }
}
