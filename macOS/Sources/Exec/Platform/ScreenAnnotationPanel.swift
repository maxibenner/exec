import AppKit

struct ScreenAnnotation: Decodable, Sendable {
    enum Kind: String, Decodable, Sendable {
        case rectangle, ellipse, arrow, line, label, marker, spotlight
    }

    let type: Kind
    let x, y, x2, y2: Double
    let text: String

    private enum CodingKeys: String, CodingKey { case type, x, y, x2, y2, text }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func coordinate(_ key: CodingKeys) throws -> Double {
            let value = try values.decode(Double.self, forKey: key)
            guard (0...1000).contains(value) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "Expected 0...1000.")
            }
            return value
        }
        type = try values.decode(Kind.self, forKey: .type)
        x = try coordinate(.x)
        y = try coordinate(.y)
        x2 = try coordinate(.x2)
        y2 = try coordinate(.y2)
        text = try values.decode(String.self, forKey: .text)
        guard text.count <= 80 else {
            throw DecodingError.dataCorruptedError(forKey: .text, in: values, debugDescription: "Text exceeds 80 characters.")
        }
    }
}

@MainActor final class ScreenAnnotationPanel {
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true)
    private let canvas = AnnotationCanvas()

    init() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.contentView = canvas
    }

    func replace(_ annotations: [ScreenAnnotation], on screen: NSScreen) {
        guard !annotations.isEmpty else { return dismiss() }
        canvas.annotations = annotations
        panel.setFrame(screen.frame, display: true)
        panel.orderFrontRegardless()
    }

    func dismiss() {
        panel.orderOut(nil)
        canvas.annotations = []
    }
}

private final class AnnotationCanvas: NSView {
    override var isFlipped: Bool { true }
    var annotations: [ScreenAnnotation] = [] { didSet { needsDisplay = true } }

    private let accent = NSColor(srgbRed: 0.18, green: 0.92, blue: 1, alpha: 1)
    private let ink = NSColor(srgbRed: 0.03, green: 0.08, blue: 0.14, alpha: 0.96)

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(dirtyRect)
        let spotlights = annotations.filter { $0.type == .spotlight }
        if !spotlights.isEmpty {
            NSColor.black.withAlphaComponent(0.52).setFill()
            bounds.fill()
            // Clear each cutout independently so overlapping spotlights stay transparent.
            context.saveGState()
            context.setBlendMode(.clear)
            for item in spotlights { outline(item).fill() }
            context.restoreGState()
        }

        for item in annotations where item.type != .label && item.type != .marker {
            let path = outline(item)
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            ink.setStroke()
            path.lineWidth = 6
            path.stroke()
            accent.setStroke()
            path.lineWidth = 3
            path.stroke()
        }
        for item in annotations where item.type == .marker || !item.text.isEmpty {
            drawBadge(item)
        }
    }

    private func point(_ x: Double, _ y: Double) -> NSPoint {
        NSPoint(x: x * bounds.width / 1000, y: y * bounds.height / 1000)
    }

    private func outline(_ item: ScreenAnnotation) -> NSBezierPath {
        let start = point(item.x, item.y)
        let end = point(item.x2, item.y2)
        let dx = end.x - start.x, dy = end.y - start.y
        let rect = NSRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(dx), height: abs(dy))
        switch item.type {
        case .rectangle, .spotlight:
            return NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        case .ellipse:
            return NSBezierPath(ovalIn: rect)
        case .line, .arrow:
            let path = NSBezierPath()
            path.move(to: start)
            path.line(to: end)
            if item.type == .arrow {
                let angle = atan2(dy, dx)
                let length = min(18, hypot(dx, dy) * 0.45)
                for direction in [angle - 0.5, angle + 0.5] {
                    path.move(to: end)
                    path.line(to: NSPoint(x: end.x - length * cos(direction), y: end.y - length * sin(direction)))
                }
            }
            return path
        case .label, .marker:
            return NSBezierPath()
        }
    }

    private func drawBadge(_ item: ScreenAnnotation) {
        let marker = item.type == .marker
        let anchor = point(item.x, item.y)
        let text = NSAttributedString(string: item.text.components(separatedBy: .newlines).joined(separator: " "), attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
            .foregroundColor: marker ? ink : NSColor.white
        ])
        let size = text.boundingRect(with: NSSize(width: min(420, bounds.width - 32), height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading]).integral.size
        let height = max(32, size.height + 12)
        let width = max(height, size.width + 20)
        let x = marker ? anchor.x - width / 2 : anchor.x
        let y = marker ? anchor.y - height / 2 : item.type == .label ? anchor.y : anchor.y - height - 6
        let frame = NSRect(x: max(4, min(x, bounds.width - width - 4)),
                           y: max(4, min(y, bounds.height - height - 4)), width: width, height: height)
        let radius = marker ? height / 2 : 8
        let badge = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
        (marker ? accent : ink).setFill()
        badge.fill()
        (marker ? ink : accent).setStroke()
        badge.lineWidth = 2
        badge.stroke()
        text.draw(with: NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                               width: size.width, height: size.height), options: [.usesLineFragmentOrigin, .usesFontLeading])
    }
}
