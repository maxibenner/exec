import AppKit
import SwiftUI
import ExecTranscript

/// TextKit supplies link-only cursor rectangles while retaining normal text selection and wrapping.
struct LinkedText: NSViewRepresentable {
    let text: NSAttributedString
    private var reuseDisplayFit = false
    private var fitsContentWidth = false
    private var onAccentBackground = false
    private var imageRatios: [MarkdownImageSource: CGFloat] = [:]
    private var imageAttachments: [UUID: ImageAttachment] = [:]
    private var directImages: [MarkdownImageSource: DirectMarkdownImages.State] = [:]
    private var directLoader: DirectMarkdownImages?
    @Environment(\.investigationScope) private var investigationScope
    @Environment(\.openURL) private var openURL
    @Environment(\.showChatImage) private var showChatImage

    init(source: AttributedString, fontSize: CGFloat = NSFont.systemFontSize, weight: NSFont.Weight = .regular,
         foregroundColor: NSColor = .labelColor, fitsContentWidth: Bool = false) {
        text = Self.attributed(source, fontSize: fontSize, weight: weight, foregroundColor: foregroundColor)
        self.fitsContentWidth = fitsContentWidth
    }

    init(text: NSAttributedString, fitsContentWidth: Bool = false, onAccentBackground: Bool = false, reuseDisplayFit: Bool = false,
         imageRatios: [MarkdownImageSource: CGFloat] = [:], imageAttachments: [UUID: ImageAttachment] = [:],
         directImages: [MarkdownImageSource: DirectMarkdownImages.State] = [:], directLoader: DirectMarkdownImages? = nil) {
        self.text = text
        self.reuseDisplayFit = reuseDisplayFit
        self.onAccentBackground = onAccentBackground
        self.fitsContentWidth = fitsContentWidth
        self.imageRatios = imageRatios
        self.imageAttachments = imageAttachments
        self.directImages = directImages
        self.directLoader = directLoader
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TextView {
        // Use the same complete-document engine as measurement. Viewport-driven
        // TextKit 2 can leave an unvisited tail estimated even in a full-height row.
        let storage = NSTextStorage()
        let layout = InvestigationLayoutManager()
        let container = MarkdownTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let view = TextView(frame: .zero, textContainer: container)
        view.isEditable = false
        if #available(macOS 15.0, *) { view.writingToolsBehavior = .none }
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isHorizontallyResizable = false
        // SwiftUI owns the frame; native self-sizing would displace text inside
        // its unflipped representable host when the two heights disagree.
        view.isVerticallyResizable = false
        view.textContainer?.heightTracksTextView = false
        view.isAutomaticLinkDetectionEnabled = false
        // Link runs supply the base color; the layout manager can dim just the pressed run.
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        view.addGestureRecognizer(view.linkPress)
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: TextView, context: Context) {
        context.coordinator.open = context.environment.isEnabled ? { url in openURL(url) } : nil
        view.linkPress.isEnabled = context.environment.isEnabled
        view.presentImage = context.environment.isEnabled ? showChatImage : nil
        (view.layoutManager as? InvestigationLayoutManager)?.onAccentBackground = onAccentBackground
        let displayedSize = view.update(text, imageRatios: imageRatios, reuseDisplayFit: reuseDisplayFit)
        view.updateInvestigations(in: investigationScope, enabled: context.environment.isEnabled)
        view.updateImageAttachments(imageAttachments)
        view.updateDirectImages(directImages, loader: directLoader)
        context.coordinator.measurement.update(text, imageRatios: imageRatios, displayedSize: displayedSize)
    }

    static var bodyParagraphStyle: NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return paragraph
    }

    static func attributed(_ source: AttributedString, fontSize: CGFloat = NSFont.systemFontSize,
                           weight: NSFont.Weight = .regular,
                           foregroundColor: NSColor = .labelColor) -> NSAttributedString {
        let text = NSMutableAttributedString(string: "")
        let paragraph = bodyParagraphStyle
        for run in source.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = intent.contains(.code)
                ? NSFont.monospacedSystemFont(ofSize: fontSize, weight: weight)
                : NSFont.systemFont(ofSize: fontSize, weight: weight)
            if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: foregroundColor, .paragraphStyle: paragraph
            ]
            if intent.contains(.code) {
                attributes[.backgroundColor] = NSColor.quaternarySystemFill
                attributes[MarkdownText.codeSnippet] = String(source[run.range].characters)
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let url = run.link, MarkdownDocument.allowsLink(url) {
                attributes[.link] = url
                attributes[.foregroundColor] = AppColors.nativeSystemAccent
                attributes[.cursor] = NSCursor.pointingHand
            }
            text.append(NSAttributedString(string: String(source[run.range].characters), attributes: attributes))
        }
        return text
    }

    final class TextView: NSTextView, CursorExclusionUpdating {
        fileprivate let linkPress = MarkdownLinkPress(target: nil, action: nil)
        private var lastCursorExclusions: [CGRect] = []

        func refreshCursorExclusions() {
            let exclusions = cursorExclusions(in: visibleRect)
            guard exclusions != lastCursorExclusions else { return }
            lastCursorExclusions = exclusions
            window?.invalidateCursorRects(for: self)
        }

        override func addCursorRect(_ rect: NSRect, cursor: NSCursor) {
            for piece in uncoveredCursorRects(in: rect) { super.addCursorRect(piece, cursor: cursor) }
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            let visible = visibleRect
            for rect in imageCursorRects(in: visible) { addCursorRect(rect.intersection(visible), cursor: .chatImageZoomIn) }
        }

        // TextKit can also set its link or text cursor from a tracking event.
        override func cursorUpdate(with event: NSEvent) {
            guard !isCursorExcluded(for: event) else { return }
            if !updateImageCursor(for: event) { super.cursorUpdate(with: event) }
        }

        override func mouseMoved(with event: NSEvent) {
            guard !isCursorExcluded(for: event) else { return }
            if !updateImageCursor(for: event) { super.mouseMoved(with: event) }
        }

        override func mouseEntered(with event: NSEvent) {
            guard !isCursorExcluded(for: event) else { return }
            if !updateImageCursor(for: event) { super.mouseEntered(with: event) }
        }

        private func updateImageCursor(for event: NSEvent) -> Bool {
            let point = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(point),
                  imageCursorRects(in: CGRect(origin: point, size: CGSize(width: 1, height: 1)))
                    .contains(where: { $0.contains(point) }) else { return false }
            NSCursor.chatImageZoomIn.set()
            return true
        }

        private func imageCursorRects(in rect: CGRect) -> [CGRect] {
            guard presentImage != nil, !decodedImages.isEmpty || !loadedDirectSources.isEmpty else { return [] }
            return imageTiles(in: rect, excludingLinks: true).compactMap { _, reference, frame in
                canActivateMarkdownImage(reference.source) ? frame : nil
            }
        }

        private func imageTiles(in rect: CGRect, excludingLinks: Bool = false) -> [(ImageTileKey, MarkdownImageReference, CGRect)] {
            guard !rect.isEmpty, let layout = layoutManager, let container = textContainer, let storage = textStorage else { return [] }
            let origin = textContainerOrigin
            let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: rect.offsetBy(dx: -origin.x, dy: -origin.y),
                                           in: container)
            guard glyphs.length > 0 else { return [] }
            let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            var result: [(ImageTileKey, MarkdownImageReference, CGRect)] = []
            storage.enumerateAttribute(.attachment, in: characters) { value, range, _ in
                guard let attachment = value as? NSTextAttachment,
                      let cell = attachment.attachmentCell as? MarkdownImageCell,
                      !excludingLinks || storage.attribute(.link, at: range.location, effectiveRange: nil) == nil else { return }
                let glyph = layout.glyphIndexForCharacter(at: range.location)
                let frame = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                    .offsetBy(dx: origin.x, dy: origin.y)
                for (index, tile) in cell.imageFrames(in: frame, container: container).enumerated() where tile.1.intersects(rect) {
                    result.append((ImageTileKey(character: range.location, index: index), tile.0, tile.1))
                }
            }
            return result
        }

        private(set) var investigationScope: InvestigationScope?
        private(set) var investigations: [InvestigationRecord] = []
        private var sourceRecords: [InvestigationRecord] = []
        private var pendingReopen: Task<Void, Never>?

        func updateInvestigations(in scope: InvestigationScope?, enabled: Bool) {
            investigationScope = enabled ? scope : nil
            // Read the observable controller in updateNSView so completion/eviction
            // refreshes the marks even when the message text hasn't changed.
            let records = scope.map { $0.controller.records(messageID: $0.messageID, surface: $0.surface) } ?? []
            guard records != sourceRecords else { return }
            sourceRecords = records
            matchInvestigations()
        }

        private func matchInvestigations() {
            investigations = sourceRecords.filter { record in
                guard let quote = investigationQuote(in: record.anchor.range) else { return false }
                return quote.utf16.elementsEqual(record.anchor.quote.utf16)
            }
            (layoutManager as? InvestigationLayoutManager)?.ranges = investigations.map(\.anchor.range)
        }

        private var changingLayout = false
        // TextKit substitutes fallback fonts (for example emoji) in storage.
        // Compare renderer inputs, not normalized storage, on width-only updates.
        private var renderedText: NSAttributedString?
        private var imageAttachments: [UUID: ImageAttachment] = [:]
        private var decodedImages: [UUID: NSImage] = [:]
        private var directImages: [MarkdownImageSource: DirectMarkdownImages.State] = [:]
        private weak var directLoader: DirectMarkdownImages?
        private var pendingDirectImages: Set<MarkdownImageSource> = []
        private var loadedDirectSources: Set<MarkdownImageSource> = []
        var presentImage: (@MainActor (ChatImagePreview) -> Void)? {
            didSet {
                if (oldValue == nil) != (presentImage == nil) { window?.invalidateCursorRects(for: self) }
            }
        }
        private var highlighting: CodeHighlighting?
        private var codeRanges: [NSRange] = []

        /// Syntax colors belong to the display layout, never the measured document.
        private func updateHighlighting(_ text: NSAttributedString) {
            var blocks: [CodeHighlighting.Block] = []
            let source = text.string as NSString
            text.enumerateAttribute(MarkdownText.codeLanguage, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                guard let language = value as? String,
                      CodeHighlighter.normalizedLanguage(language) != nil else { return }
                blocks.append(.init(source: source.substring(with: range), language: language, range: range))
            }
            codeRanges = blocks.map(\.range)
            guard !blocks.isEmpty else {
                highlighting?.reset()
                highlighting = nil
                return
            }
            if highlighting == nil {
                highlighting = CodeHighlighting { [weak self] tokens in self?.applySyntaxColors(tokens) }
            }
            highlighting?.update(blocks)
        }

        private func clearSyntaxColors() {
            guard let layout = layoutManager, let storage = textStorage else { return }
            for range in codeRanges where NSMaxRange(range) <= storage.length {
                layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
            }
        }

        private func applySyntaxColors(_ tokens: [SyntaxToken]) {
            guard let layout = layoutManager, let storage = textStorage else { return }
            clearSyntaxColors()
            for token in tokens where NSMaxRange(token.range) <= storage.length {
                layout.addTemporaryAttribute(.foregroundColor, value: SyntaxPalette.color(for: token.kind),
                                             forCharacterRange: token.range)
            }
            // No storage edits, layout completion, intrinsic-size invalidation or selection changes.
        }

        override func setFrameSize(_ newSize: NSSize) {
            let wasChanging = changingLayout
            changingLayout = true
            defer { changingLayout = wasChanging }
            super.setFrameSize(newSize)
            completeLayout()
        }

        override func viewDidEndLiveResize() {
            // AppKit invokes its private frame-sizing path here without going
            // through setFrameSize, including after native sidebar animations.
            let wasChanging = changingLayout
            changingLayout = true
            defer { changingLayout = wasChanging }
            super.viewDidEndLiveResize()
            completeLayout()
        }

        private func completeLayout() {
            guard let container = textContainer, let layout = layoutManager else { return }
            if container.widthTracksTextView {
                // A newly created representable has no assigned width yet.
                // Avoid laying out a large document into a synthetic 1pt column.
                guard bounds.width > 0 else { return }
                container.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
            }
            layout.ensureLayout(for: container)
        }

        override func scrollRangeToVisible(_ range: NSRange) {
            guard !changingLayout else { return }
            super.scrollRangeToVisible(range)
        }

        override func scrollToVisible(_ rect: NSRect) -> Bool {
            // TextKit's frame/selection maintenance is not reader intent. Keep
            // genuine selection, accessibility and keyboard scrolling outside
            // these synchronous layout operations working normally.
            guard !changingLayout else { return false }
            return super.scrollToVisible(rect)
        }

        struct ReadingPosition {
            let character: Int
            let lineOffset: CGFloat
        }

        func readingPosition(at y: CGFloat) -> ReadingPosition? {
            guard let layout = layoutManager, let container = textContainer,
                  y >= 0, y < layout.usedRect(for: container).maxY, layout.numberOfGlyphs > 0 else { return nil }
            let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: y), in: container)
            guard glyph < layout.numberOfGlyphs else { return nil }
            var range = NSRange()
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
            return ReadingPosition(character: layout.characterIndexForGlyph(at: range.location), lineOffset: y - line.minY)
        }

        func position(of reading: ReadingPosition) -> CGFloat? {
            guard let layout = layoutManager, reading.character < (textStorage?.length ?? 0) else { return nil }
            let glyph = layout.glyphIndexForCharacter(at: reading.character)
            return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + reading.lineOffset
        }

        // Full-height selectable text is not a scroll surface. Preserve the
        // original event (including phases/momentum) through normal delivery.
        override func scrollWheel(with event: NSEvent) {
            nextResponder?.scrollWheel(with: event)
        }

        override func autoscroll(with event: NSEvent) -> Bool {
            if let horizontal = enclosingScrollView as? HorizontalContentScrollView {
                return horizontal.autoscrollSelection(with: event)
            }
            return super.autoscroll(with: event)
        }

        func markdownImage(_ source: MarkdownImageSource) -> NSImage? {
            if case let .asset(id) = source { return decodedImages[id] }
            if case let .loaded(image, _) = directImages[source] { return image }
            return nil
        }

        func directImageState(_ source: MarkdownImageSource) -> DirectMarkdownImages.State {
            directImages[source] ?? .unavailable
        }

        func updateDirectImages(_ images: [MarkdownImageSource: DirectMarkdownImages.State], loader: DirectMarkdownImages?) {
            let hasImages = !directImages.isEmpty || !images.isEmpty
            directImages = images
            directLoader = loader
            if hasImages {
                needsDisplay = true
                if needsImageSpinnerRefresh { scheduleImageSpinnerRefresh() }
            }
            let loaded = Set<MarkdownImageSource>(images.compactMap { source, state in
                if case .loaded = state { return source }
                return nil
            })
            if loaded != loadedDirectSources {
                loadedDirectSources = loaded
                window?.invalidateCursorRects(for: self)
            }
        }

        private func isMarkdownImageVisible(_ rect: CGRect) -> Bool {
            window != nil && !isHiddenOrHasHiddenAncestor && !rect.intersection(visibleRect).isEmpty
        }

        func displayMarkdownImage(_ source: MarkdownImageSource, in rect: CGRect) {
            guard case .available = directImages[source], let loader = directLoader, isMarkdownImageVisible(rect),
                  pendingDirectImages.insert(source).inserted else { return }
            // Don't publish SwiftUI state changes from inside AppKit drawing.
            Task { [weak self, weak loader] in
                guard let self else { return }
                defer { pendingDirectImages.remove(source) }
                guard let loader, directLoader === loader, isMarkdownImageVisible(rect),
                      case .available = directImages[source] else { return }
                loader.display(source)
            }
        }

        private struct ImageTileKey: Hashable {
            let character: Int
            let index: Int
        }

        private var imageSpinners: [ImageTileKey: SmallProgressSpinner] = [:]
        private var spinnerRefresh: (deadline: TimeInterval, task: Task<Void, Never>)?

        private var needsImageSpinnerRefresh: Bool {
            !imageSpinners.isEmpty || directImages.contains { source, state in
                if case (.https, .loading) = (source, state) { return true }
                return false
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            // The visible tiles can change when the transcript scrolls. Update
            // subviews after drawing, not from inside an attachment cell.
            if needsImageSpinnerRefresh { scheduleImageSpinnerRefresh() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                linkPress.clear()
                pendingReopen?.cancel()
                spinnerRefresh?.task.cancel()
                spinnerRefresh = nil
                clearImageSpinners()
            }
        }

        private func scheduleImageSpinnerRefresh(at deadline: TimeInterval = 0) {
            guard window != nil, spinnerRefresh.map({ deadline < $0.deadline }) ?? true else { return }
            spinnerRefresh?.task.cancel()
            spinnerRefresh = (deadline, Task { [weak self] in
                let delay = deadline - ProcessInfo.processInfo.systemUptime
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(delay)) }
                    catch { return }
                }
                guard let self, !Task.isCancelled else { return }
                spinnerRefresh = nil
                refreshImageSpinners()
            })
        }

        private func refreshImageSpinners() {
            guard window != nil, !isHiddenOrHasHiddenAncestor else {
                clearImageSpinners()
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            var visible: Set<ImageTileKey> = []
            var nextReveal = TimeInterval.infinity
            for (key, reference, rect) in imageTiles(in: visibleRect) {
                guard case .https = reference.source, case let .loading(since) = directImages[reference.source] else { continue }
                let reveal = since + 1
                guard now >= reveal else {
                    nextReveal = min(nextReveal, reveal)
                    continue
                }
                visible.insert(key)
                let size = SmallProgressSpinner.diameter
                let frame = CGRect(x: rect.midX - size / 2, y: rect.midY - size / 2, width: size, height: size)
                if let spinner = imageSpinners[key] {
                    if spinner.frame != frame { spinner.frame = frame }
                } else {
                    let spinner = SmallProgressSpinner(frame: frame)
                    spinner.alphaValue = 0
                    addSubview(spinner)
                    spinner.startAnimation(nil)
                    imageSpinners[key] = spinner
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.2
                        spinner.animator().alphaValue = 1
                    }
                }
            }
            for key in imageSpinners.keys.filter({ !visible.contains($0) }) { removeImageSpinner(key) }
            if nextReveal.isFinite { scheduleImageSpinnerRefresh(at: nextReveal) }
        }

        private func removeImageSpinner(_ key: ImageTileKey) {
            guard let spinner = imageSpinners.removeValue(forKey: key) else { return }
            spinner.stopAnimation(nil)
            spinner.removeFromSuperview()
        }

        private func clearImageSpinners() {
            for key in Array(imageSpinners.keys) { removeImageSpinner(key) }
        }

        func canActivateMarkdownImage(_ source: MarkdownImageSource) -> Bool {
            presentImage != nil && markdownImage(source) != nil
        }

        func activateMarkdownImage(_ reference: MarkdownImageReference) {
            guard let presentImage else { return }
            let source = reference.source
            if case let .asset(id) = source, let image = decodedImages[id], let attachment = imageAttachments[id] {
                let label = reference.alt.isEmpty ? attachment.name : reference.alt
                presentImage(ChatImagePreview(attachment: attachment, image: image, label: label))
            } else if case let .loaded(image, bytes) = directImages[source] {
                // Direct URLs/paths and alt text aren't trustworthy filenames. The loader admits PNG and JPEG only.
                let filename = bytes.starts(with: [0xff, 0xd8]) ? "Image.jpg" : "Image.png"
                presentImage(ChatImagePreview(image: image, label: reference.alt.isEmpty ? "Image" : reference.alt,
                                              data: bytes, filename: filename))
            }
        }

        func updateImageAttachments(_ attachments: [UUID: ImageAttachment]) {
            guard imageAttachments != attachments else { return }
            for id in Set(imageAttachments.keys).union(attachments.keys) where imageAttachments[id] != attachments[id] {
                decodedImages[id] = attachments[id].flatMap { NSImage(data: $0.data) }
            }
            imageAttachments = attachments
            needsDisplay = true // Bytes never invalidate TextKit layout or the virtual row's height.
            window?.invalidateCursorRects(for: self)
        }

        @discardableResult
        func update(_ text: NSAttributedString, imageRatios: [MarkdownImageSource: CGFloat] = [:], reuseDisplayFit: Bool = false) -> CGSize? {
            let container = textContainer as? MarkdownTextContainer
            let ratiosChanged = container != nil && container?.imageRatios != imageRatios
            let textChanged = renderedText?.isEqual(to: text) != true
            guard textChanged || ratiosChanged else { return nil }
            let wasChanging = changingLayout
            changingLayout = true
            defer { changingLayout = wasChanging }
            if ratiosChanged { container?.imageRatios = imageRatios }
            if textChanged {
                linkPress.clear()
                renderedText = NSAttributedString(attributedString: text)
                let selection = selectedRange()
                let edit = RenderedTextEdit(from: string, to: text.string)
                clearSyntaxColors()
                textStorage?.setAttributedString(text)
                matchInvestigations()
                updateHighlighting(text)
                completeLayout()
                // Streaming updates must not clear an in-progress selection.
                let start = min(edit.map(selection.location, afterInsertion: selection.length > 0), text.length)
                let end = min(edit.map(NSMaxRange(selection)), text.length)
                setSelectedRange(NSRange(location: start, length: max(0, end - start)))
            } else {
                let range = NSRange(location: 0, length: text.length)
                layoutManager?.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
                completeLayout()
                needsDisplay = true
            }
            invalidateIntrinsicContentSize()
            if !decodedImages.isEmpty || !loadedDirectSources.isEmpty { window?.invalidateCursorRects(for: self) }
            // Both paths above just completed this full-height TextKit layout. Reuse its
            // height *only at this exact width*, never resize the display to answer a probe.
            // An empty/terminal paragraph can acquire typing attributes from the
            // NSTextView (unlike the independent measuring stack).
            guard reuseDisplayFit, text.length > 0, let container, let layoutManager,
                  layoutManager.extraLineFragmentTextContainer == nil, container.widthTracksTextView,
                  !container.heightTracksTextView, container.lineFragmentPadding == 0,
                  textContainerInset == .zero, bounds.width >= 1, container.containerSize.width == bounds.width,
                  container.containerSize.height == .greatestFiniteMagnitude else { return nil }
            return CGSize(width: bounds.width, height: ceil(layoutManager.usedRect(for: container).height))
        }

        override func mouseDown(with event: NSEvent) {
            pendingReopen?.cancel()
            guard let scope = investigationScope, !investigations.isEmpty, let window,
                  event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty,
                  let index = linkedTextCharacter(at: event), let record = investigation(at: index) else {
                super.mouseDown(with: event)
                return
            }
            // Peek, don't consume a drag. TextKit needs the original down *and*
            // its tracking events for native selection, autoscroll, and word clicks.
            if event.clickCount == 1,
               let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                                           inMode: .eventTracking, dequeue: false), next.type == .leftMouseUp,
               let end = linkedTextCharacter(at: next), investigation(at: end)?.id == record.id {
                // A double-click begins with an ordinary single click. Don't open
                // a popup under the second down; let it select the word instead.
                pendingReopen = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
                    guard let self, self.window != nil, investigationScope == scope,
                          investigation(at: end)?.id == record.id else { return }
                    scope.controller.reopen(record)
                }
                return
            }
            // A native link can initiate a URL drag rather than a text selection.
            // Mask only the touched link during native tracking; leave normal links,
            // their context menus, and the original rich document unchanged.
            var run = NSRange()
            if investigationScope == scope, let current = linkedTextCharacter(at: event), investigation(at: current)?.id == record.id,
               let storage = textStorage, let link = storage.attribute(.link, at: current, effectiveRange: &run) {
                let document = renderedText
                storage.removeAttribute(.link, range: run)
                super.mouseDown(with: event)
                if renderedText === document { storage.addAttribute(.link, value: link, range: run) }
            } else {
                super.mouseDown(with: event)
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            // AppKit selects the word under a context click in super.menu(for:).
            // Resolve the original hit and capture the quote *before* that happens.
            pendingReopen?.cancel()
            let index = linkedTextCharacter(at: event)
            let investigate = index.flatMap(investigationMenuItem(at:))
            let code = index.flatMap { textStorage?.attribute(MarkdownText.codeSnippet, at: $0, effectiveRange: nil) as? String }
            let menu = super.menu(for: event) ?? NSMenu()
            LinkedTextMenu.keepReadingActions(in: menu)
            if let code {
                let item = NSMenuItem(title: "Copy Code", action: #selector(copyCode(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = code
                menu.insertItem(item, at: 0)
            }
            if let investigate { menu.insertItem(investigate, at: 0) }
            return menu
        }

        // Leave native rich-text export alone for ordinary text and Markdown images.
        private var selectionHasPasteBadge: Bool {
            guard let storage = textStorage else { return false }
            return selectedRanges.contains { selection in
                let range = selection.rangeValue
                guard range.length > 0 else { return false }
                var found = false
                storage.enumerateAttribute(.attachment, in: range) { value, _, stop in
                    if value is ComposerPasteAttachment { found = true; stop.pointee = true }
                }
                return found
            }
        }

        override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
            selectionHasPasteBadge ? [.string] : super.writablePasteboardTypes
        }

        override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            guard selectionHasPasteBadge, let storage = textStorage else { return super.writeSelection(to: pasteboard, type: type) }
            guard type == .string || type.rawValue == "NSStringPboardType" else { return false }
            let strings = selectedRanges.map { ComposerDraft(attributedString: storage.attributedSubstring(from: $0.rangeValue)).text }
            return pasteboard.setString(strings.joined(separator: "\n"), forType: type)
        }

        @objc private func copyCode(_ sender: NSMenuItem) {
            guard let code = sender.representedObject as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TextView, context: Context) -> CGSize? {
        let measurement = context.coordinator.measurement
        if fitsContentWidth, let width = proposal.width {
            let natural = measurement.size(width: nil)
            if natural.width <= width { return natural }
        }
        return measurement.size(width: proposal.width)
    }

    static func measuredSize(of text: NSAttributedString, width: CGFloat?) -> CGSize {
        let measurement = LinkedTextMeasurement()
        measurement.update(text)
        return measurement.size(width: width)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let measurement = LinkedTextMeasurement()
        var open: ((URL) -> Void)?
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = link as? URL, MarkdownDocument.allowsLink(url) { open?(url) }
            return true // Never let AppKit open a URL outside the allowlist.
        }
    }
}

/// Separate from the live text view: sizing probes must never change displayed wrapping.
@MainActor
final class LinkedTextMeasurement {
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = MarkdownTextContainer()
    private var renderedText: NSAttributedString?
    private var sizes: [CGFloat?: CGSize] = [:]

    init() {
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
    }

    func update(_ text: NSAttributedString, imageRatios: [MarkdownImageSource: CGFloat] = [:], displayedSize: CGSize? = nil) {
        let textChanged = renderedText?.isEqual(to: text) != true
        guard textChanged || container.imageRatios != imageRatios else { return }
        container.imageRatios = imageRatios
        if textChanged {
            renderedText = NSAttributedString(attributedString: text)
            storage.setAttributedString(text)
        } else {
            layout.invalidateLayout(forCharacterRange: NSRange(location: 0, length: text.length), actualCharacterRange: nil)
        }
        sizes.removeAll(keepingCapacity: true)
        if let displayedSize { sizes[displayedSize.width] = displayedSize }
    }

    func size(width: CGFloat?) -> CGSize {
        if let cached = sizes[width] { return cached }
        container.containerSize = CGSize(width: max(1, width ?? 10_000), height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        let result = CGSize(width: width ?? ceil(used.width), height: ceil(used.height))
        // Resizing a window must not accumulate an unbounded set of widths.
        if sizes.count >= 8 { sizes.removeAll(keepingCapacity: true) }
        sizes[width] = result
        return result
    }
}

/// One contiguous rendered edit, with unchanged prefix/suffix retained. This
/// also recognizes insertion before a code cell's retained paragraph terminator.
struct RenderedTextEdit {
    let oldRange: NSRange
    let newRange: NSRange
    var delta: Int { newRange.length - oldRange.length }

    init(from old: String, to new: String) {
        let before = old as NSString, after = new as NSString
        // Keep appends inside partial graphemes on the append path.
        if after.length >= before.length,
           after.compare(old, options: .literal, range: NSRange(location: 0, length: before.length)) == .orderedSame {
            oldRange = NSRange(location: before.length, length: 0)
            newRange = NSRange(location: before.length, length: after.length - before.length)
            return
        }
        var prefix = 0, suffix = 0
        for (a, b) in zip(old, new) {
            guard String(a).utf16.elementsEqual(String(b).utf16) else { break }
            prefix += String(a).utf16.count
        }
        for (a, b) in zip(old.reversed(), new.reversed()) {
            let length = String(a).utf16.count
            guard String(a).utf16.elementsEqual(String(b).utf16),
                  prefix + suffix + length <= min(before.length, after.length) else { break }
            suffix += length
        }
        oldRange = NSRange(location: prefix, length: before.length - prefix - suffix)
        newRange = NSRange(location: prefix, length: after.length - prefix - suffix)
    }

    func map(_ offset: Int, afterInsertion: Bool = false) -> Int {
        // A nonempty selection starts after inserted delimiters, but its end
        // stays before appended text. A caret keeps its existing affinity.
        if afterInsertion, oldRange.length == 0, offset == oldRange.location { return NSMaxRange(newRange) }
        if offset <= oldRange.location { return offset }
        if offset >= NSMaxRange(oldRange) { return offset + delta }
        return newRange.location + min(offset - oldRange.location, newRange.length)
    }
}
