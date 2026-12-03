import ExecRemote
import ExecTranscript
import UIKit

/// Display-only metadata: a malformed range leaves the entire original text visible.
struct MessagePasteRun: Equatable {
    let range: NSRange
    let text: String

    static func resolve(_ metadata: RemoteJSON, in source: String) -> [Self] {
        guard case .array(let entries) = metadata, !entries.isEmpty else { return [] }
        let bytes = source.utf8
        var previousIndex = bytes.startIndex
        var previousEnd = 0
        var utf16End = 0
        let count = bytes.count
        var runs: [Self] = []
        for entry in entries {
            guard let start = entry["start"].number.flatMap({ Int(exactly: $0) }),
                  let length = entry["length"].number.flatMap({ Int(exactly: $0) }),
                  start >= previousEnd, start <= count, length > 0, length <= count - start else { return [] }
            let lower = bytes.index(previousIndex, offsetBy: start - previousEnd)
            let upper = bytes.index(lower, offsetBy: length)
            guard let lowerScalar = lower.samePosition(in: source.unicodeScalars),
                  let upperScalar = upper.samePosition(in: source.unicodeScalars) else { return [] }
            let paste = String(source.unicodeScalars[lowerScalar..<upperScalar])
            // Measure between scalar boundaries, not Character boundaries.
            let location = utf16End + source.utf16.distance(from: previousIndex, to: lower)
            let range = NSRange(location: location, length: paste.utf16.count)
            runs.append(Self(range: range, text: paste))
            previousIndex = upper
            previousEnd = start + length
            utf16End = NSMaxRange(range)
        }
        return runs
    }
}

/// The surrounding text and the inline badge are drawn on different surfaces.
/// In particular a translucent system fill disappears against the sent bubble's blue.
enum MessageTextSurface {
    case sent, neutral

    var textColor: UIColor { self == .sent ? .white : .label }
    var badgeFill: UIColor { self == .sent ? .white : .systemGray4 }
    var badgeInk: UIColor { self == .sent ? UIColor(red: 0.02, green: 0.18, blue: 0.38, alpha: 1) : .label }
}

/// One selectable TextKit character, with the original paste stored separately from its badge image.
final class MessagePasteBadge: NSTextAttachment {
    let source: String
    let title: String
    private let label: NSAttributedString
    private let fill: UIColor
    private static let padding: CGFloat = 7

    @MainActor init(source: String, bodyFont: UIFont, surface: MessageTextSurface, traits: UITraitCollection) {
        self.source = source
        let count = source.count
        title = "\(count) pasted \(count == 1 ? "character" : "characters")"
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        label = NSAttributedString(string: title, attributes: [
            .font: UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .semibold), compatibleWith: traits),
            .foregroundColor: surface.badgeInk.resolvedColor(with: traits), .paragraphStyle: style
        ])
        fill = surface.badgeFill.resolvedColor(with: traits)
        super.init(data: nil, ofType: nil)
        let size = label.size()
        let descent = floor(-bodyFont.descender)
        bounds = CGRect(x: 0, y: -descent, width: ceil(size.width) + 2 * Self.padding,
                        height: min(ceil(size.height) + 4, floor(bodyFont.ascender) + descent))
        image = badgeImage(size: bounds.size)
    }

    required init?(coder: NSCoder) { nil }

    private func badgeBounds(for line: CGRect) -> CGRect {
        var frame = bounds
        frame.size.width = min(frame.width, max(1, line.width))
        return frame
    }

    private func badgeImage(size: CGSize) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { _ in
            let frame = CGRect(origin: .zero, size: size)
            let radius = min(5, size.width / 2, size.height / 2)
            fill.setFill()
            UIBezierPath(roundedRect: frame, cornerRadius: radius).fill()
            let verticalPadding = max(0, (size.height - ceil(label.size().height)) / 2)
            let labelRect = frame.insetBy(dx: Self.padding, dy: verticalPadding)
            if !labelRect.isEmpty { label.draw(in: labelRect) }
        }
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment: CGRect,
                                   position: CGPoint) -> CGRect {
        badgeBounds(for: proposedLineFragment)
    }

    override func image(for bounds: CGRect, attributes: [NSAttributedString.Key: Any],
                        location: any NSTextLocation, textContainer: NSTextContainer?) -> UIImage? {
        bounds.size == self.bounds.size || bounds.isEmpty ? image : badgeImage(size: bounds.size)
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect,
                                   glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        badgeBounds(for: lineFrag)
    }

    override func image(forBounds bounds: CGRect, textContainer: NSTextContainer?, characterIndex charIndex: Int) -> UIImage? {
        bounds.size == self.bounds.size || bounds.isEmpty ? image : badgeImage(size: bounds.size)
    }
}

final class MessagePasteTextView: UITextView, UITextViewDelegate {
    private var source: String?
    private var pastes: [MessagePasteRun] = []
    private var surface: MessageTextSurface = .neutral

    func update(source: String, pastes: [MessagePasteRun], surface: MessageTextSurface) {
        guard self.source?.utf8.elementsEqual(source.utf8) != true || self.pastes != pastes || self.surface != surface else { return }
        self.source = source
        self.pastes = pastes
        self.surface = surface
        render()
    }

    func configurePasteRendering() {
        delegate = self
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self,
                                 UITraitAccessibilityContrast.self]) { (view: MessagePasteTextView, _: UITraitCollection) in
            view.render(preservingSelection: true)
        }
    }

    func resetPasteRendering() {
        source = nil
        pastes = []
        attributedText = nil
        selectedRange = NSRange(location: 0, length: 0)
        accessibilityValue = nil
    }

    private func render(preservingSelection: Bool = false) {
        guard let source else { return }
        let selection = preservingSelection ? selectedRange : NSRange(location: 0, length: 0)
        let body = UIFont.preferredFont(forTextStyle: TranscriptMessageStyle.fontStyle, compatibleWith: traitCollection)
        let result = NSMutableAttributedString(string: source, attributes: [.font: body, .foregroundColor: surface.textColor])
        for paste in pastes.reversed() {
            let badge = MessagePasteBadge(source: paste.text, bodyFont: body, surface: surface, traits: traitCollection)
            let run = NSMutableAttributedString(attachment: badge)
            run.addAttributes([.font: body, .foregroundColor: surface.textColor], range: NSRange(location: 0, length: run.length))
            result.replaceCharacters(in: paste.range, with: run)
        }
        attributedText = result
        accessibilityValue = pastes.isEmpty ? nil : source
        if preservingSelection { selectedRange = selection }
    }

    func expandedText(in range: NSRange) -> String? {
        guard let contents = attributedText, range.location >= 0, range.location <= contents.length,
              range.length > 0, range.length <= contents.length - range.location else { return nil }
        let displayed = contents.string as NSString
        var result = ""
        contents.enumerateAttribute(.attachment, in: range) { value, run, _ in
            if let badge = value as? MessagePasteBadge {
                for _ in 0..<run.length { result += badge.source }
            } else {
                result += displayed.substring(with: run)
            }
        }
        return result
    }

    override func copy(_ sender: Any?) {
        guard !pastes.isEmpty, let expanded = expandedText(in: selectedRange) else { super.copy(sender); return }
        UIPasteboard.general.string = expanded
    }

    func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
        switch textItem.content {
        case .textAttachment(let badge as MessagePasteBadge): return previewAction(for: badge)
        case .link(let url): return MarkdownDocument.allowsLink(url) ? defaultAction : nil
        default: return defaultAction
        }
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let contents = attributedText, range.length == 1, range.location >= 0, range.location < contents.length,
              let badge = contents.attribute(.attachment, at: range.location, effectiveRange: nil) as? MessagePasteBadge else { return nil }
        return UIMenu(children: suggestedActions + [previewAction(for: badge)])
    }

    private func previewAction(for badge: MessagePasteBadge) -> UIAction {
        UIAction(title: "View Pasted Text", image: UIImage(systemName: "doc.text")) { [weak self] _ in
            self?.showPaste(badge)
        }
    }

    private func showPaste(_ badge: MessagePasteBadge) {
        var responder: UIResponder? = self
        while let current = responder, !(current is UIViewController) { responder = current.next }
        guard let presenter = responder as? UIViewController else { return }
        let preview = UIViewController()
        preview.title = badge.title
        let contents = UITextView()
        contents.isEditable = false
        contents.adjustsFontForContentSizeCategory = true
        contents.font = .preferredFont(forTextStyle: .body)
        contents.textContainerInset = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        contents.text = badge.source
        preview.view = contents
        preview.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak preview] _ in
            preview?.dismiss(animated: true)
        })
        presenter.present(UINavigationController(rootViewController: preview), animated: true)
    }
}
