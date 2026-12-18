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
        panel.setFrame(screen.frame, display: true)
        canvas.annotations = annotations
        panel.orderFrontRegardless()
    }

    func dismiss() {
        panel.orderOut(nil)
        canvas.annotations = []
    }
}

private final class AnnotationCanvas: NSView {
    override var isFlipped: Bool { true }
    var annotations: [ScreenAnnotation] = [] {
        didSet {
            subviews.forEach { $0.removeFromSuperview() }
            for item in annotations where item.type == .marker || !item.text.isEmpty {
                addBadge(item)
            }
            needsDisplay = true
        }
    }

    private var accent: NSColor { .controlAccentColor }
    private var increasedContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func shadow() {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 5
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.set()
    }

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
            let pointer = item.type == .arrow || item.type == .line
            NSGraphicsContext.saveGraphicsState()
            shadow()
            (pointer ? NSColor.white.withAlphaComponent(0.85) : accent.withAlphaComponent(0.23)).setStroke()
            path.lineWidth = pointer ? 4.5 : 7
            path.stroke()
            NSGraphicsContext.restoreGraphicsState()
            accent.setStroke()
            path.lineWidth = increasedContrast ? 3.5 : 2.5
            path.stroke()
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
                let length = min(13, hypot(dx, dy) * 0.45)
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

    private func addBadge(_ item: ScreenAnnotation) {
        let marker = item.type == .marker
        let anchor = point(item.x, item.y)
        let text = NSAttributedString(string: item.text.components(separatedBy: .newlines).joined(separator: " "), attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: marker ? .bold : .semibold),
            .foregroundColor: marker ? NSColor.alternateSelectedControlTextColor : NSColor.labelColor
        ])
        let size = text.boundingRect(with: NSSize(width: min(320, bounds.width - 32), height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading]).integral.size
        let height = max(marker ? 26 : 30, size.height + (marker ? 8 : 12))
        let width = max(height, size.width + (marker ? 12 : 22))
        let x = marker ? anchor.x - width / 2 : anchor.x
        let y = marker ? anchor.y - height / 2 : item.type == .label ? anchor.y : anchor.y - height - 8
        let frame = NSRect(x: max(4, min(x, bounds.width - width - 4)),
                           y: max(4, min(y, bounds.height - height - 4)), width: width, height: height)
        let radius = marker ? height / 2 : 10
        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        let label = NSTextField(labelWithAttributedString: text)
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.alignment = .center
        label.frame = NSRect(x: (width - size.width) / 2 - 2, y: (height - size.height) / 2,
                             width: size.width + 4, height: size.height)
        content.addSubview(label)
        if #available(macOS 26, *), !increasedContrast, !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let glass = NSGlassEffectView(frame: frame)
            glass.cornerRadius = radius
            glass.tintColor = marker ? accent : nil
            glass.contentView = content
            addSubview(glass)
        } else {
            content.frame = frame
            content.wantsLayer = true
            content.layer?.cornerRadius = radius
            content.layer?.backgroundColor = (marker ? NSColor.selectedContentBackgroundColor : .controlBackgroundColor).cgColor
            content.layer?.borderColor = (marker ? NSColor.white : .separatorColor).cgColor
            content.layer?.borderWidth = increasedContrast ? 2 : 1
            content.layer?.shadowOpacity = 0.24
            content.layer?.shadowRadius = 4
            addSubview(content)
        }
    }
}
