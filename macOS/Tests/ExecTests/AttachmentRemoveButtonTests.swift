import AppKit
import SwiftUI

@MainActor struct AttachmentRemoveButtonTests {
    func marksStayCentered() throws {
        for scale: CGFloat in [1, 2] {
            for scheme in [ColorScheme.light, .dark] {
                for overlaysImage in [false, true] {
                    try checkCentered(scale: scale, scheme: scheme, overlaysImage: overlaysImage)
                }
            }
        }
    }

    private func checkCentered(scale: CGFloat, scheme: ColorScheme, overlaysImage: Bool) throws {
        let renderer = ImageRenderer(content: AttachmentRemoveButton(name: "Attachment", overlaysImage: overlaysImage, action: {})
            .environment(\.colorScheme, scheme))
        renderer.scale = scale
        guard let image = renderer.cgImage else {
            throw CheckFailure(description: "Missing attachment remove button rendering")
        }
        let bitmap = NSBitmapImageRep(cgImage: image)
        try expect(bitmap.pixelsWide == Int(25 * scale))
        try expect(bitmap.pixelsHigh == Int(25 * scale))
        let center = CGFloat(bitmap.pixelsWide) / 2

        // Composite onto mid-gray: in dark mode the white mark and white fill
        // differ in opacity, not RGB. Sample only inside the circle's solid interior.
        func brightnessAt(_ x: Int, _ y: Int) -> CGFloat {
            let color = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
            return color.redComponent * color.alphaComponent + 0.5 * (1 - color.alphaComponent)
        }
        let fill = brightnessAt(Int(8 * scale), bitmap.pixelsHigh / 2)
        var mass: CGFloat = 0
        var xMoment: CGFloat = 0
        var yMoment: CGFloat = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let dx = CGFloat(x) + 0.5 - center
                let dy = CGFloat(y) + 0.5 - center
                guard hypot(dx, dy) <= 4 * scale else { continue }
                let weight = max(0, brightnessAt(x, y) - fill)
                mass += weight
                xMoment += dx * weight
                yMoment += dy * weight
            }
        }
        try expect(mass > 3 * scale * scale)
        try expect(abs(xMoment / mass) < 0.2)
        try expect(abs(yMoment / mass) < 0.2)
    }
}
