import SwiftUI

public extension EnvironmentValues {
    /// Set by narrow transcript hosts that cannot fit the inline card header.
    @Entry var compactTranscript = false
}

public enum ToolCardAppearance {
    public static let cornerRadius: CGFloat = 8

    public static var fill: some ShapeStyle {
        #if os(macOS)
        Color(nsColor: nativeHeaderFill)
        #else
        HierarchicalShapeStyle.quaternary.opacity(0.25)
        #endif
    }

    #if os(macOS)
    public static let nativeHeaderFill = NSColor(name: nil) { appearance in
        var fill = NSColor.clear
        appearance.performAsCurrentDrawingAppearance {
            let color = NSColor.quaternaryLabelColor
            fill = color.withAlphaComponent(color.alphaComponent * 0.25)
        }
        return fill
    }
    #endif

    public static var outline: Color {
        #if os(macOS)
        Color(nsColor: .separatorColor)
        #else
        Color(uiColor: .separator)
        #endif
    }
}

/// Compact run control, using the same surface and outline as the cards it reveals.
public struct ToolRunDisclosure: View {
    let caption: String
    let expanded: Bool
    let toggle: () -> Void

    public init(count: Int, expanded: Bool, earlier: Bool = false, toggle: @escaping () -> Void) {
        caption = earlier ? (count == 1 ? "Earlier tool call" : "\(count) earlier tool calls")
                          : (count == 1 ? "Ran 1 tool" : "Ran \(count) tools")
        self.expanded = expanded; self.toggle = toggle
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: ToolCardAppearance.cornerRadius)
        Button(action: toggle) {
            HStack(spacing: 6) {
                Text(verbatim: caption)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .imageScale(.small).accessibilityHidden(true)
            }
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(shape.fill(ToolCardAppearance.fill))
            .overlay { shape.strokeBorder(ToolCardAppearance.outline).allowsHitTesting(false) }
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

/// Shared tool disclosure/header. Its owner keeps expansion state by stable row
/// identity, so both AppKit and UIKit virtualized lists may recycle the view.
public struct ToolCard<Content: View>: View {
    @Environment(\.compactTranscript) private var compact
    let presentation: ToolPresentation
    @Binding var isExpanded: Bool
    let awaitingApproval: Bool
    let isRunning: Bool
    let roundsTop: Bool
    let roundsBottom: Bool
    let showsBackground: Bool
    let content: Content
    let headerLink: ToolHeaderLink?
    public init(presentation: ToolPresentation, isExpanded: Binding<Bool>, awaitingApproval: Bool = false, isRunning: Bool = false,
                roundsTop: Bool = true, roundsBottom: Bool = true, showsBackground: Bool = true,
                headerLink: ToolHeaderLink? = nil, @ViewBuilder content: () -> Content) {
        self.presentation = presentation; _isExpanded = isExpanded
        self.awaitingApproval = awaitingApproval
        self.isRunning = isRunning || presentation.isRunning
        self.roundsTop = roundsTop
        self.roundsBottom = roundsBottom
        self.showsBackground = showsBackground
        self.headerLink = headerLink
        self.content = content()
    }
    public var body: some View {
        let disclosure = DisclosureGroup(isExpanded: $isExpanded) { content } label: {
            if compact {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: presentation.icon)
                        status
                    }
                    Text(verbatim: presentation.title).fontWeight(.medium)
                    if let detail = presentation.detail {
                        ToolCallHeader(presentation: presentation).detailLabel(detail)
                    }
                }
                .font(.callout)
            } else {
                HStack(spacing: 8) {
                    ToolCallHeader(presentation: presentation)
                    Color.clear.frame(width: 16, height: 16).overlay { status }
                }
            }
        }
        .disclosureGroupStyle(InstantToolDisclosureStyle(
            headerShape: showsBackground ? shape(roundsBottom: roundsBottom && !isExpanded) : nil,
            presentation: presentation, headerLink: headerLink))

        Group {
            if showsBackground {
                let outline = shape(roundsBottom: roundsBottom)
                disclosure.clipShape(outline).overlay {
                    outline.strokeBorder(ToolCardAppearance.outline)
                        // The preceding card already draws the shared edge.
                        .padding(.top, roundsTop ? 0 : -1)
                        .clipped()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            } else {
                disclosure
            }
        }
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
    }

    @ViewBuilder private var status: some View {
        if isRunning {
            ProgressView().controlSize(.small).accessibilityLabel("Running")
        } else if awaitingApproval {
            Image(systemName: "hand.raised").foregroundStyle(.secondary).accessibilityLabel("Awaiting approval")
        }
    }

    private func shape(roundsBottom: Bool) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: roundsTop ? ToolCardAppearance.cornerRadius : 0,
            bottomLeadingRadius: roundsBottom ? ToolCardAppearance.cornerRadius : 0,
            bottomTrailingRadius: roundsBottom ? ToolCardAppearance.cornerRadius : 0,
            topTrailingRadius: roundsTop ? ToolCardAppearance.cornerRadius : 0)
    }
}

/// Optional link supplied by the host (for example, a local file or a website).
public struct ToolHeaderLink {
    enum Destination {
        case action(@MainActor () -> Void)
        case website(URL)
    }

    let prefix: String
    let text: String
    let color: Color
    let destination: Destination

    public init(prefix: String, text: String, color: Color, open: @escaping @MainActor () -> Void) {
        self.prefix = prefix
        self.text = text
        self.color = color
        destination = .action(open)
    }

    public init(text: String, color: Color, url: URL) {
        prefix = ""
        self.text = text
        self.color = color
        destination = .website(url)
    }
}

private extension VerticalAlignment {
    // Align the link with the title's baseline, not the surrounding symbols.
    static let toolHeaderTextBaseline = VerticalAlignment(ToolHeaderTextBaseline.self)

    private enum ToolHeaderTextBaseline: AlignmentID {
        static func defaultValue(in dimensions: ViewDimensions) -> CGFloat {
            dimensions[.firstTextBaseline]
        }
    }
}

/// Secondary text alongside a tool title or above a published page.
public struct ToolSummaryLabel: View {
    private let text: String
    public init(_ text: String) { self.text = text }

    public var body: some View {
        Text(verbatim: text).font(.callout).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
    }
}

public struct ToolCallHeader: View {
    let presentation: ToolPresentation
    public init(presentation: ToolPresentation) { self.presentation = presentation }
    public var body: some View {
        HStack(spacing: 8) {
            icon
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                title
                if let summary = presentation.singleLineSummary {
                    ToolSummaryLabel(summary)
                        #if os(macOS)
                        .help(presentation.summary ?? summary)
                        #endif
                }
                if let detail = presentation.detail {
                    detailLabel(detail)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    fileprivate func detailLabel(_ detail: String) -> some View {
        Text(verbatim: detail).font(.caption)
            .foregroundStyle(detail == "Error" ? Color.red : Color.secondary)
            .fixedSize()
    }

    fileprivate var icon: some View {
        Image(systemName: presentation.icon).frame(width: 16)
    }

    fileprivate var title: some View {
        Text(verbatim: presentation.title).fontWeight(.medium).fixedSize()
            .alignmentGuide(.toolHeaderTextBaseline) { $0[.firstTextBaseline] }
    }
}

private struct ToolHeaderLinkBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
private struct InstantToolDisclosureStyle: DisclosureGroupStyle {
    let headerShape: UnevenRoundedRectangle?
    let presentation: ToolPresentation
    let headerLink: ToolHeaderLink?

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ToolDisclosureHeader(label: configuration.label, isExpanded: configuration.isExpanded, shape: headerShape,
                                 presentation: presentation, headerLink: headerLink) {
                var transaction = Transaction(animation: nil); transaction.disablesAnimations = true
                withTransaction(transaction) { configuration.isExpanded.toggle() }
            }
            if configuration.isExpanded {
                configuration.content.padding(.top, headerShape == nil ? 0 : 12)
            }
        }
    }
}

private struct ToolDisclosureHeader<Label: View>: View {
    @Environment(\.compactTranscript) private var compact
    let label: Label
    let isExpanded: Bool
    let shape: UnevenRoundedRectangle?
    let presentation: ToolPresentation
    let headerLink: ToolHeaderLink?
    let toggle: () -> Void

    var body: some View {
        Group {
            if compact {
                VStack(alignment: .leading, spacing: 0) {
                    disclosureButton {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .top, spacing: 6) { chevron; label }
                            if headerLink == nil, let summary = presentation.singleLineSummary {
                                Text(verbatim: summary).font(.callout).foregroundStyle(.secondary)
                                    .lineLimit(3).help(summary)
                            }
                        }
                    }
                    if let headerLink { headerLink.padding([.horizontal, .bottom], 8) }
                }
            } else if let headerLink {
                linkedHeader(headerLink)
            } else {
                disclosureButton {
                    HStack(spacing: 8) {
                        chevron
                        label
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if shape != nil && isExpanded {
                // Match the collapsed outline, drawn inside the header's bottom edge.
                Rectangle().fill(ToolCardAppearance.outline)
                    .frame(height: 1)
                    .padding(.horizontal, 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var chevron: some View {
        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
            .font(.caption).foregroundStyle(.secondary).frame(width: 12)
    }

    private func disclosureButton<Row: View>(@ViewBuilder label: () -> Row) -> some View {
        Button(action: toggle) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(compact ? 8 : 12)
                .background { if let shape { shape.fill(ToolCardAppearance.fill) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
    }

    private func linkedHeader(_ link: ToolHeaderLink) -> some View {
        let title = [presentation.title, presentation.detail].compactMap { $0 }.joined(separator: ", ")
        return disclosureButton { linkedLabel(link) }
            .accessibilityLabel(Text(verbatim: title))
            .accessibilitySortPriority(1)
            .overlayPreferenceValue(ToolHeaderLinkBounds.self) { anchor in
                if let anchor {
                    GeometryReader { proxy in
                        let bounds = proxy[anchor]
                        link.control
                            .frame(width: bounds.width, height: bounds.height)
                            .position(x: bounds.midX, y: bounds.midY)
                    }
                }
            }
            .font(.callout)
    }

    private func linkedLabel(_ link: ToolHeaderLink) -> some View {
        let header = ToolCallHeader(presentation: presentation)
        return HStack(alignment: .toolHeaderTextBaseline, spacing: 0) {
            HStack(spacing: 8) {
                chevron
                header.icon
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    header.title
                    if !link.prefix.isEmpty {
                        ToolSummaryLabel(link.prefix)
                    }
                }
            }
            .padding(.trailing, link.prefix.isEmpty ? 8 : 0)

            // Lay out the link inline; its interactive counterpart is a sibling of the disclosure.
            link.label
                .hidden()
                .alignmentGuide(.toolHeaderTextBaseline) { $0[.firstTextBaseline] }
                .layoutPriority(1)
                .anchorPreference(key: ToolHeaderLinkBounds.self, value: .bounds) { $0 }

            if let detail = presentation.detail {
                header.detailLabel(detail)
                    .padding(.leading, 8)
            }
        }
    }
}

// Without a surrounding disclosure the link can be placed directly next to
// the directory. Use the same control and hit target as the Read File header.
@MainActor extension ToolHeaderLink: View {
    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if !prefix.isEmpty { ToolSummaryLabel(prefix) }
            control.layoutPriority(1)
        }
        .font(.callout)
    }

    fileprivate var label: some View {
        Text(verbatim: text)
            .foregroundStyle(color)
            .lineLimit(1).truncationMode(.middle)
            .contentShape(Rectangle())
    }

    @ViewBuilder fileprivate var control: some View {
        let control = Group {
            switch destination {
            case .action(let open):
                Button(action: open) { label }
                    .accessibilityRemoveTraits(.isButton)
                    .accessibilityAddTraits(.isLink)
            case .website(let url):
                Link(destination: url) { label }
            }
        }
        .buttonStyle(.plain)
        #if os(macOS)
        if #available(macOS 15, *) {
            control.pointerStyle(.link)
        } else {
            control.onHover { hovering in
                if hovering { NSCursor.pointingHand.set() }
                else if NSCursor.current == .pointingHand { NSCursor.arrow.set() }
            }
        }
        #else
        control
        #endif
    }
}
