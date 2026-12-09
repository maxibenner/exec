import AppKit
import SwiftUI
import Observation
import ExecTranscript

/// Only data survives a conversation switch. No hidden scroll views or row hosts.
@MainActor @Observable final class TranscriptState {
    enum Surface { case conversation, investigation }
    let surface: Surface

    init(surface: Surface = .conversation) {
        self.surface = surface
        // Read an investigation from its query, not the end of its answer.
        followsLatest = surface == .conversation
    }

    var followsLatest: Bool {
        didSet {
            // Releasing the bottom pin (e.g. opening a tool disclosure) is a
            // native reading action even when the clip has not moved yet.
            if oldValue, !followsLatest { sourceReadAnchor = anchor }
        }
    }
    var jumpRequest = 0
    var trailingInset: CGFloat = 0
    var workspaceRoot: URL?
    private(set) var preview: ChatMediaPreview?
    var imagePreview: ChatImagePreview? { preview?.content }
    @ObservationIgnored var readIllustrationSource: LiveIllustration.Reader?
    @ObservationIgnored var streamIllustrationSource: LiveIllustration.StreamReader?
    // A standalone transcript (including a measurement host) is not a session window.
    @ObservationIgnored var isSelectedSession: ((NSWindow) -> Bool)?
    @ObservationIgnored private let visualRows = NSMapTable<NSUUID, TranscriptVisual>.strongToWeakObjects()
    // Session-local geometry survives row recycling and switching away. Eviction
    // only costs a cold measurement, not the live owner of a mounted WebKit view.
    @ObservationIgnored private let visualFits = NSCache<NSUUID, VisualWidgetSurface.RowFit>()
    @ObservationIgnored private weak var pendingFocusReturn: ChatMediaPreview?
    @ObservationIgnored weak var scrollView: TranscriptScrollView?
    @ObservationIgnored var anchor: TranscriptLayout.Anchor?
    // Unlike the reading anchor above, never recapture this during DOM fit or
    // pin restoration. Only native reader movement/navigation chooses it.
    @ObservationIgnored fileprivate var sourceReadAnchor: TranscriptLayout.Anchor?
    // Keep a consumed receipt from retriggering a jump on updates or remounts.
    @ObservationIgnored var handledImmediateSendID: UUID?
    // Reserve a viewport for a newly sent turn, including across view remounts.
    @ObservationIgnored var sentMessageID: UUID?
    @ObservationIgnored var layout = TranscriptLayout()
    @ObservationIgnored var expandedRuns: Set<UUID> = []
    @ObservationIgnored var expanded: [UUID: Bool] = [:]
    let investigations = InvestigationController()
    @ObservationIgnored let markdown = MarkdownCache()
    @ObservationIgnored let composerEditingState = ComposerEditingState()
    func jumpToLatest() { followsLatest = true; jumpRequest += 1 }

    // A weak index lets mounted rows share an owner without caching offscreen web views.
    func visual(for messageID: UUID, widget: VisualWidget) -> TranscriptVisual {
        let key = messageID as NSUUID
        if let existing = visualRows.object(forKey: key), existing.widget == widget { return existing }
        let fit = visualFits.object(forKey: key) ?? VisualWidgetSurface.RowFit()
        visualFits.setObject(fit, forKey: key)
        let visual = TranscriptVisual(widget: widget, fit: fit, sessionManaged: isSelectedSession != nil)
        visual.streamReader = streamIllustrationSource
        visual.readerForSlot = { [weak self, weak visual] slot in
            guard let self, visualRows.object(forKey: key) === visual,
                  let scrollView, scrollView.owns(slot, inRow: messageID) else { return nil }
            return readIllustrationSource
        }
        visual.inlineFitDidChange = { [weak self, weak visual] in
            guard let self, visualRows.object(forKey: key) === visual else { return }
            scrollView?.invalidateVisualHeight(for: messageID)
        }
        visualRows.setObject(visual, forKey: key)
        return visual
    }

    // Session selection can change without moving or laying out a native row.
    func illustrationVisibilityChanged() {
        guard let rows = visualRows.objectEnumerator() else { return }
        for case let visual as TranscriptVisual in rows {
            visual.sessionVisibilityChanged()
        }
    }

    func showImage(_ image: ChatImagePreview) {
        showImage(image, origin: .standalone)
    }

    func showImage(_ image: ChatImagePreview, origin: ChatImageOrigin, rowID: UUID? = nil) {
        guard preview == nil else { return }
        let gallery: ChatImageGallery?
        switch origin {
        case .standalone: gallery = nil
        case .attachments(let attachments, let index):
            gallery = TranscriptImageGallery.attachmentStrip(attachments, index: index)
        case .markdown, .tool:
            gallery = rowID.flatMap { scrollView?.imageGallery(rowID: $0, origin: origin) }
        }
        pendingFocusReturn = nil
        // Capture the source before resigning it. Disabling a SwiftUI pane alone
        // doesn't resign an embedded AppKit editor; it could still consume Escape.
        let imagePreview = ChatMediaPreview(image, owner: self, gallery: gallery)
        scrollView?.window?.makeFirstResponder(nil)
        preview = imagePreview
    }

    func closePreview(restoringFocus: Bool) {
        pendingFocusReturn = restoringFocus ? preview : nil
        preview = nil
    }

    func previewDidDisappear(_ preview: ChatMediaPreview) {
        guard pendingFocusReturn === preview else { return }
        // The popup has left its focus scope. Finish the current SwiftUI update
        // before restoring a native responder in the re-enabled row or composer.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingFocusReturn === preview else { return }
            self.pendingFocusReturn = nil
            preview.restoreFocus()
        }
    }
}

// Shared by the native transcript and overlays aligned to its viewport.
enum TranscriptColumn {
    static let maxWidth: CGFloat = 820
    static let horizontalInset: CGFloat = 20
}

struct TranscriptView: View {
    let messages: [Message]
    let state: TranscriptState
    var images: ConversationImages?
    var bottomInset: CGFloat = 0
    var showsThinkingIndicator = false
    var activityLabel: String?
    var activitySymbol: String?
    var immediateSendID: UUID?
    var body: some View {
        VirtualTranscript(messages: messages, state: state, images: images, jumpRequest: state.jumpRequest,
                          bottomInset: bottomInset, showsThinkingIndicator: showsThinkingIndicator,
                          activityLabel: activityLabel, activitySymbol: activitySymbol, immediateSendID: immediateSendID)
            .ignoresSafeArea(.container, edges: .top)
            .focusedSceneValue(\.transcriptNavigation, messages.contains { $0.role == .user } ? state : nil)
    }
}

extension View {
    /// Keep both the preview and the composer's native cursor exclusions scoped
    /// to the mounted conversation (or investigation), never the split-view sidebar.
    func transcriptMediaOverlay(state: TranscriptState, investigation: TranscriptState? = nil) -> some View {
        func preview() -> ChatMediaPreview? { investigation?.preview ?? state.preview }
        return mediaPopup(item: preview, dismiss: { preview()?.dismiss() }) { item, size in
            ChatMediaOverlay(preview: item, availableSize: size)
        }
        .overlayPreferenceValue(TranscriptCursorOverlayBounds.self) { anchors in
            GeometryReader { geometry in
                let pane = CGRect(origin: .zero, size: geometry.size)
                let coversPane = preview() != nil || state.investigations.isPresented
                TranscriptCursorOverlay(state: state, regions: anchors.map { geometry[$0] }, modalPane: coversPane ? pane : nil)
                if let investigation, investigation.preview != nil {
                    TranscriptCursorOverlay(state: investigation, regions: [], modalPane: pane)
                }
            }
            .accessibilityHidden(true)
        }
    }
}

private struct VirtualTranscript: NSViewRepresentable {
    let messages: [Message]
    let state: TranscriptState
    let images: ConversationImages?
    let jumpRequest: Int
    let bottomInset: CGFloat
    let showsThinkingIndicator: Bool
    let activityLabel: String?
    let activitySymbol: String?
    let immediateSendID: UUID?
    func makeNSView(context: Context) -> TranscriptScrollView { TranscriptScrollView(state: state, images: images) }
    func updateNSView(_ view: TranscriptScrollView, context: Context) {
        view.update(messages: messages, jumpRequest: jumpRequest, bottomInset: bottomInset,
                    showsThinkingIndicator: showsThinkingIndicator, activityLabel: activityLabel, activitySymbol: activitySymbol, immediateSendID: immediateSendID)
    }
    static func dismantleNSView(_ view: TranscriptScrollView, coordinator: ()) { view.detach() }
}

/// A native scroll surface with a viewport-sized pool of SwiftUI message hosts.
/// Offscreen messages have geometry only. Height corrections preserve the top
/// message and its pixel offset, or the bottom edge when following a response.
/// Width reflow additionally preserves the reading character in ordinary text.
@MainActor final class TranscriptScrollView: NSScrollView {
    private final class DocumentView: CursorExclusionContainer {
        override var isFlipped: Bool { true }
    }
    /// Keep AppKit's actual NSScroller rendering path. Overlay-compatible
    /// subclasses can receive an undersized native knob texture on newer macOS.
    /// Only action delivery needs customization, not the control or its drawing.
    @MainActor private final class ReaderScrollAction: NSObject {
        weak var target: AnyObject?
        var action: Selector?
        var track: ((() -> Void) -> Void)?

        func attach(to scroller: NSScroller?) {
            guard let scroller, scroller.target !== self else { return }
            target = scroller.target
            action = scroller.action
            scroller.target = self
            scroller.action = #selector(scroll(_:))
        }

        @objc private func scroll(_ sender: NSScroller) {
            guard let action else { return }
            let forward = { _ = NSApp.sendAction(action, to: self.target, from: sender) }
            if let track { track(forward) } else { forward() }
        }
    }
    private let readerScrollAction = ReaderScrollAction()
    private let content = DocumentView()
    // A pane popup blocks all pointer interaction, but its dimmed transcript is
    // still visible. Only ordinary overlays (e.g. the composer) clip exposure.
    private(set) var illustrationExclusionsInWindow: [CGRect] = []
    var cursorExclusionsInWindow: [CGRect] { content.excludedCursorRectsInWindow }
    private weak var overlayRegionSource: NSView?
    private var cursorExclusionRefreshScheduled = false
    private var showsThinkingIndicator = false
    private var activityLabel: String?
    private var activitySymbol: String?
    private var thinkingFooter: NSHostingView<ThinkingFooter>?
    var thinkingIndicatorFrame: CGRect? { thinkingFooter?.frame }

    private var trackingReaderScroll = false
    private var lastScrollY: CGFloat = 0
    private var wheelDirection: CGFloat = 0
    private static let bottomTolerance: CGFloat = 2
    let state: TranscriptState
    private let images: ConversationImages?
    private var items = TranscriptProjection()
    // The clip can move independently of snapshot updates during elastic scrolling.
    // Keep the messages that own the committed layout so newly exposed rows can mount.
    private var renderedItems = TranscriptProjection()
    private var streamingGrowthPending = false
    private let growthMotion = TranscriptGrowthMotion()
    private var layoutNeedsUpdate = true
    private var rows: [UUID: MessageHost] = [:]
    private var reuse: [MessageHost] = []
    private var scheduled = false
    private var refreshNeeded = false
    private var updating = false
    private var initialized = false
    private var detached = false
    private var lastSize = CGSize.zero
    private var jumpRequest = 0
    private var navigationAnchor: TranscriptLayout.Anchor?
    // Keep the original character across every frame of a width animation;
    // recapturing the start of each newly wrapped line would accumulate drift.
    private var readingAnchor: (id: UUID, position: LinkedText.TextView.ReadingPosition)?
    private static let navigationPadding: CGFloat = 20
    private var requestedScroll = false
    private struct ScrollAnimation {
        let origin: CGFloat
        let started: TimeInterval
    }
    private var scrollAnimation: ScrollAnimation?
    var isAnimatingScroll: Bool { scrollAnimation != nil }
    private var scrollAnimationTask: Task<Void, Never>?
    private var bottomInset: CGFloat = 0
    private var renderedBottomInset: CGFloat = 0
    // Rows move down by the header overlap; anchors remain relative to the
    // unobscured viewport. Equal extra document and viewport height cancel out,
    // preserving the original scroll range, row widths and navigation targets.
    private(set) var topInset: CGFloat = 0
    private var renderedTopInset: CGFloat = 0
    private var selectionClearing: TranscriptSelectionClearing?
    var mountedRowCount: Int { rows.count }
    private(set) var rowMeasurementCount = 0

    init(state: TranscriptState, images: ConversationImages? = nil) {
        self.state = state
        self.images = images
        jumpRequest = state.jumpRequest
        super.init(frame: .zero)
        state.scrollView = self
        drawsBackground = false
        borderType = .noBorder
        readerScrollAction.track = { [weak self] action in self?.withReaderScroll(action) }
        hasVerticalScroller = true
        readerScrollAction.attach(to: verticalScroller)
        verticalScrollElasticity = .allowed
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        content.wantsLayer = true
        documentView = content
        growthMotion.layer = content.layer
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged(_:)),
            name: NSTextView.didChangeSelectionNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(motionPolicyChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification, object: contentView)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    fileprivate func invalidateVisualHeight(for id: UUID) {
        // Same batched fittingSize/anchor pass as disclosure and width reflow.
        // Only mounted rows need a measurement pass.
        rows[id]?.invalidateMeasurement()
    }

    func updateHeaderInset(_ inset: CGFloat) {
        topInset = max(0, inset)
        if scrollerInsets.top != topInset { scrollerInsets.top = topInset }
    }

    func setOverlayRegions(_ regions: [CGRect], modalPane: CGRect?, from source: NSView) {
        guard !detached else { return }
        overlayRegionSource = source
        let cursorRects = modalPane.map { [$0] } ?? regions
        guard cursorRects != cursorExclusionsInWindow || regions != illustrationExclusionsInWindow else { return }
        content.excludedCursorRectsInWindow = cursorRects
        illustrationExclusionsInWindow = regions
        scheduleCursorExclusionRefresh()
    }

    func clearOverlayRegions(from source: NSView) {
        guard overlayRegionSource === source else { return }
        setOverlayRegions([], modalPane: nil, from: source)
        overlayRegionSource = nil
    }

    private func scheduleCursorExclusionRefresh() {
        guard !cursorExclusionRefreshScheduled else { return }
        cursorExclusionRefreshScheduled = true
        // SwiftUI and AppKit can move the overlay and rows in the same layout
        // pass. Remeasure cursor registrations once both have their new frames.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cursorExclusionRefreshScheduled = false
            guard !self.detached, self.window != nil else { return }
            @MainActor func refresh(_ view: NSView) {
                (view as? CursorExclusionUpdating)?.refreshCursorExclusions()
                for child in view.subviews { refresh(child) }
            }
            refresh(self.content)
        }
    }

    func update(messages: [Message], jumpRequest: Int, bottomInset: CGFloat = 0,
                showsThinkingIndicator: Bool = false, activityLabel: String? = nil, activitySymbol: String? = nil,
                immediateSendID: UUID? = nil) {
        guard !detached else { return }
        self.showsThinkingIndicator = showsThinkingIndicator
        if self.activityLabel != activityLabel || self.activitySymbol != activitySymbol {
            self.activitySymbol = activitySymbol
            self.activityLabel = activityLabel
            thinkingFooter?.layer?.removeAnimation(forKey: "thinkingEntrance")
            thinkingFooter?.rootView = ThinkingFooter(label: activityLabel, symbol: activitySymbol)
        }
        self.bottomInset = max(0, bottomInset)
        updateProjection(messages)
        // A receipt or its snapshot may arrive first. Anchor only this exact
        // local send, even when other user rows arrive in the same update.
        if let id = immediateSendID, id != state.handledImmediateSendID,
           items.contains(where: { $0.id == id && $0.visibleMessage?.role == .user }) {
            state.handledImmediateSendID = id
            beginSendAnimation()
            state.sentMessageID = id
            state.followsLatest = false
            navigationAnchor = TranscriptLayout.Anchor(id: id, offset: -Self.navigationPadding)
            state.sourceReadAnchor = navigationAnchor
            requestedScroll = true
        }
        if let id = state.sentMessageID, !items.contains(where: { $0.id == id }) {
            state.sentMessageID = nil
        }
        if jumpRequest != self.jumpRequest {
            cancelScrollAnimation()
            cancelGrowthMotion()
            state.sentMessageID = nil
            state.followsLatest = true
            state.sourceReadAnchor = nil
            self.jumpRequest = jumpRequest
            requestedScroll = true
        }
        refresh()
    }

    private func updateProjection(_ messages: [Message]) {
        let next = TranscriptProjection(messages, expandedRuns: state.expandedRuns, earlierToolCalls: state.surface == .investigation)
        let common = items.commonPrefixLength(with: next)
        let oldSuffix = items[common...], newSuffix = next[common...]
        streamingGrowthPending = initialized && Self.isStreamingGrowth(from: oldSuffix, to: newSuffix)
        if !oldSuffix.isEmpty || !newSuffix.isEmpty {
            if !streamingGrowthPending, growthMotion.isActive, !preservesCompletedRendering(from: oldSuffix, to: newSuffix) {
                cancelGrowthMotion()
            }
            readingAnchor = nil
            // Only a replacement of the last row can take this shortcut. Check all
            // layout inputs; the mounted host still gets the new message and remeasures.
            // Keep any *earlier* pending structural change through elastic/zero-size passes.
            if !layoutNeedsUpdate, oldSuffix.count == 1, newSuffix.count == 1,
               let a = oldSuffix.first, let b = newSuffix.first {
                layoutNeedsUpdate = a.id != b.id || a.spacingAfter != b.spacingAfter || a.readHeightHint != b.readHeightHint
            } else {
                layoutNeedsUpdate = true
            }
        }
        items = next
    }

    func toggleToolRun(_ id: UUID) {
        guard !detached else { return }
        rebaseGrowthForReaderInteraction()
        cancelScrollAnimation()
        navigationAnchor = nil
        state.followsLatest = false
        if !state.expandedRuns.insert(id).inserted { state.expandedRuns.remove(id) }
        updateProjection(items.messages)
        refresh()
    }

    private func updateThinkingFooter(visible: Bool) {
        guard visible else {
            thinkingFooter?.removeFromSuperview()
            thinkingFooter = nil
            return
        }
        if thinkingFooter == nil {
            let footer = NSHostingView(rootView: ThinkingFooter(label: activityLabel, symbol: activitySymbol))
            thinkingFooter = footer
            content.addSubview(footer)
            if activityLabel == nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                footer.wantsLayer = true
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.4
                footer.layer?.add(fade, forKey: "thinkingEntrance")
            }
        }
        // Use the same committed geometry as the message rows.
        if let footer = thinkingFooter {
            footer.frame = CGRect(x: (contentSize.width - state.layout.width) / 2,
                                  y: state.layout.totalHeight - 8 + topInset,
                                  width: max(28, state.layout.width), height: ThinkingFooter.height)
        }
    }

    override func tile() {
        super.tile()
        // AppKit can replace/reconfigure its controls when the style changes.
        readerScrollAction.attach(to: verticalScroller)
    }

    override func layout() {
        super.layout()
        if let window {
            // Read the actual native titlebar overlap, including detached and
            // full-screen windows, rather than assuming a toolbar height.
            updateHeaderInset(min(bounds.height, convert(bounds, to: nil).maxY - window.contentLayoutRect.maxY))
        }
        // Commit row widths in this layout pass. Deferring to the main queue lets
        // a live split-view resize display one frame with the previous text width.
        if refreshNeeded || contentSize != lastSize || topInset != renderedTopInset { refresh() }
    }
    override func viewWillDraw() {
        // Hosting views may invalidate their natural size after the outer layout
        // pass. Consume that correction before this frame is painted, not on a
        // later animation tick/run-loop turn.
        super.viewWillDraw()
        if refreshNeeded { refresh() }
        growthMotion.commit()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelScrollAnimation(); cancelGrowthMotion() }
        selectionClearing?.stop()
        selectionClearing = nil
        if window != nil, !detached {
            selectionClearing = TranscriptSelectionClearing(self) { [weak self] in
                self?.rebaseGrowthForReaderInteraction()
            }
            scheduleRefresh()
        }
    }
    /// Use the current viewport after manual scrolling, or the last explicit target
    /// for repeated commands. Native clip-view scrolling is intentionally immediate.
    func navigateSentMessage(_ direction: MessageNavigationDirection) {
        guard !detached, !updating, contentSize.width > 0, contentSize.height > 0 else { return }
        cancelScrollAnimation()
        cancelGrowthMotion()
        // Settle even during rubber-banding so message indices and geometry agree.
        requestedScroll = true
        refresh()
        let sent = items.indices.filter { items[$0].visibleMessage?.role == .user }
        guard let first = sent.first else { return }
        let target: Int?
        if let anchor = navigationAnchor, let current = sent.firstIndex(where: { items[$0].id == anchor.id }) {
            switch direction {
            case .previous: target = sent[max(0, current - 1)]
            case .next: target = current + 1 < sent.count ? sent[current + 1] : nil
            }
        } else {
            let top = contentView.bounds.minY + Self.navigationPadding
            switch direction {
            case .previous:
                // From the bottom, skip recent messages already below the padded
                // top edge rather than inventing room to lift them above it.
                target = sent.last(where: { state.layout.offsets[$0] < top - 1 }) ?? first
            case .next:
                target = state.followsLatest ? nil : sent.first(where: { state.layout.offsets[$0] > top + 1 })
            }
        }
        navigationAnchor = target.map { TranscriptLayout.Anchor(id: items[$0].id, offset: -Self.navigationPadding) }
        state.followsLatest = target == nil
        state.sourceReadAnchor = navigationAnchor
        if target == nil { state.sentMessageID = nil }
        requestedScroll = true
        refresh()
    }

    fileprivate func owns(_ slot: TranscriptVisualMount.Slot, inRow id: UUID) -> Bool {
        guard !detached, slot.enclosingScrollView === self, let row = rows[id] else { return false }
        return slot.isDescendant(of: row)
    }

    // Where the original fixed-height publication would be in the viewport,
    // using the reader's explicit anchor or the native bottom pin. Never derive
    // this origin from the first visible row after a WebKit-driven layout pass.
    func sourceReadFootprint(for id: UUID, in slot: NSView) -> CGRect? {
        let layout = state.layout
        guard let top = layout.readOffset(for: id), let height = layout.readHeights[id] else { return nil }
        let origin: CGFloat
        if state.followsLatest {
            let footer: CGFloat = showsThinkingIndicator ? ThinkingFooter.height : 0
            origin = max(0, layout.readTotalHeight + footer + bottomInset + topInset - contentSize.height)
        } else if let anchor = state.sourceReadAnchor {
            guard let start = layout.readOffset(for: anchor.id) else { return nil }
            // Do not clamp a reading offset inside an expanded row back into
            // its short read footprint when only the extension is visible.
            origin = max(0, start + anchor.offset)
        } else {
            origin = 0
        }
        var rect = slot.convert(slot.bounds, to: content)
        rect.origin.y = contentView.bounds.minY + topInset + top - origin
        rect.size.height = height
        return slot.convert(rect, from: content)
    }

    func imageGallery(rowID: UUID, origin: ChatImageOrigin) -> ChatImageGallery? {
        guard !detached else { return nil }
        // Match the clicked host's committed projection, including its offscreen rows.
        return TranscriptImageGallery.build(from: renderedItems, state: state, images: images,
                                            rowID: rowID, origin: origin)
    }

    func rowID(containing view: NSView) -> UUID? {
        rows.first { view === $0.value || view.isDescendant(of: $0.value) }?.key
    }

    func detach() {
        cancelScrollAnimation()
        cancelGrowthMotion()
        detached = true
        if state.scrollView === self {
            state.closePreview(restoringFocus: false)
            state.scrollView = nil
        }
        selectionClearing?.stop()
        selectionClearing = nil
        rememberAnchor()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        for row in rows.values { row.didInvalidateSize = nil; row.removeFromSuperview() }
        rows.removeAll()
        reuse.removeAll()
        thinkingFooter?.removeFromSuperview()
        thinkingFooter = nil
    }
    @objc private func scrolled() {
        let previousY = lastScrollY
        lastScrollY = contentView.bounds.minY
        guard !updating else { return }
        // Bounds changes also come from TextKit, delayed hosting layout and
        // rubber-band recovery. None of those is permission to change intent.
        let eventType = NSApp.currentEvent?.type
        if initialized, contentSize == lastSize,
           trackingReaderScroll || eventType == .keyDown || eventType == .leftMouseDragged {
            let delta = lastScrollY - previousY
            if delta != 0 { readerScrolled(down: delta > 0) }
        }
        rememberAnchor()
        scheduleRefresh()
    }

    // Scope native scroller actions and keyboard scrolling, not layout work
    // that happens to produce a bounds notification between reader actions.
    func withReaderScroll(_ action: () -> Void) {
        rebaseGrowthForReaderInteraction()
        let wasTracking = trackingReaderScroll
        trackingReaderScroll = true
        defer { trackingReaderScroll = wasTracking }
        action()
    }

    override func keyDown(with event: NSEvent) {
        withReaderScroll { super.keyDown(with: event) }
    }

    private func readerScrolled(down: Bool) {
        cancelScrollAnimation()
        cancelGrowthMotion()
        navigationAnchor = nil
        readingAnchor = nil
        if !down {
            state.followsLatest = false
        } else if content.bounds.height - contentView.bounds.maxY <= Self.bottomTolerance {
            state.followsLatest = true
            state.sentMessageID = nil
        }
        state.sourceReadAnchor = state.followsLatest ? nil : state.layout.anchor(at: contentView.bounds.minY)
        rememberAnchor()
        scheduleRefresh()
    }

    override func scrollWheel(with event: NSEvent) {
        rebaseGrowthForReaderInteraction()
        // Momentum keeps the gesture's direction. A spring rebound must not
        // undo upward intent, nor opt a downward gesture out of following.
        if event.momentumPhase.isEmpty, event.scrollingDeltaY != 0 {
            wheelDirection = event.scrollingDeltaY
        }
        if event.scrollingDeltaY != 0 {
            cancelScrollAnimation()
            if wheelDirection > 0 { readerScrolled(down: false) }
        }
        super.scrollWheel(with: event)
        // Check after delivery even at a boundary where no bounds event fires.
        if event.scrollingDeltaY != 0, wheelDirection != 0 {
            readerScrolled(down: wheelDirection < 0)
        }
    }

    // Only an append to a live tail or newly delivered live rows qualifies.
    // History replacement/removal, restyling and tool status updates are immediate.
    private static func isStreamingGrowth(from old: Slice<TranscriptProjection>, to new: Slice<TranscriptProjection>) -> Bool {
        // The entire common prefix has already been compared. A change before the
        // previous tail, or any removal, cannot be append-only growth.
        guard old.count <= 1, new.count >= old.count, !new.isEmpty else { return false }
        if let item = old.first {
            guard var previous = item.visibleMessage, let next = new.first?.visibleMessage,
                  previous.role == .assistant, previous.status == .streaming,
                  next.status == .streaming || next.status == .complete,
                  next.text.utf8.count > previous.text.utf8.count,
                  next.text.utf8.starts(with: previous.text.utf8) else { return false }
            previous.text = next.text
            previous.status = next.status // A final delivery can carry the last appended bytes.
            guard previous == next else { return false }
        }
        return new.dropFirst(old.count).allSatisfy {
            guard let message = $0.visibleMessage else { return false }
            return message.role == .assistant && message.status == .streaming
        }
    }

    // Completion can be data-only, but provisional Markdown may instead become
    // literal text or lose an empty fence. Preserve motion only for identical
    // rendering, not merely identical source or equal row height.
    private func preservesCompletedRendering(from old: Slice<TranscriptProjection>, to new: Slice<TranscriptProjection>) -> Bool {
        guard old.count == new.count else { return false }
        return zip(old, new).allSatisfy { previous, next in
            if previous == next { return true }
            guard let previous = previous.visibleMessage, let next = next.visibleMessage,
                  previous.role == .assistant, previous.compaction == nil,
                  previous.pendingTool == nil, previous.toolResult == nil,
                  previous.status == .streaming, next.status == .complete else { return false }
            var completed = previous
            completed.status = .complete
            guard completed.hasSameRowContent(as: next) else { return false }
            // Compare renderer inputs, not native attributed strings: identical
            // code/table blocks allocate distinct NSTextTableBlock objects.
            func sameBlocks(_ a: [MarkdownBlock], _ b: [MarkdownBlock]) -> Bool {
                a.count == b.count && zip(a, b).allSatisfy {
                    $0.kind == $1.kind && $0.text == $1.text &&
                        $0.imageReferences == $1.imageReferences &&
                        sameBlocks($0.children, $1.children)
                }
            }
            return sameBlocks(StreamingMarkdown.parse(previous.text), MarkdownDocument.parse(next.text))
        }
    }

    private var hasTextSelection: Bool {
        func selected(_ view: NSView) -> Bool {
            if let text = view as? NSTextView, text.selectedRanges.contains(where: { $0.rangeValue.length > 0 }) { return true }
            return view.subviews.contains(where: selected)
        }
        return selected(content)
    }

    func cancelGrowthMotion() {
        streamingGrowthPending = false
        growthMotion.cancel()
    }

    @objc private func selectionChanged(_ notification: Notification) {
        guard let text = notification.object as? NSTextView, text.isDescendant(of: content),
              text.selectedRanges.contains(where: { $0.rangeValue.length > 0 }) else { return }
        rebaseGrowthForReaderInteraction()
    }

    @objc private func motionPolicyChanged() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            cancelGrowthMotion()
            cancelScrollAnimation()
        }
    }

    // Called before mouse delivery/target selection, or by native selection and
    // keyboard/scroll input. Passive hit testing must never mutate the viewport.
    private func rebaseGrowthForReaderInteraction() {
        guard !updating, !detached, growthMotion.isActive else { return }
        var y = contentView.bounds.minY
        if let document = content.layer?.presentation(), let clip = contentView.layer?.presentation() {
            // In this flipped hierarchy: newY = pinnedY - displayedOffset.
            // Convert the actual presentation viewport, including its scroll
            // origin: a queued prepaint arrival may have changed BOTH the model
            // pin and pending compensation without displaying either yet.
            y = document.convert(clip.bounds.origin, from: clip).y
        }
        let maximum = max(0, content.bounds.height - contentView.bounds.height)
        y = min(maximum, max(0, y.isFinite ? y : contentView.bounds.minY))
        cancelScrollAnimation()
        updating = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView.scroll(to: NSPoint(x: contentView.bounds.minX, y: y))
        reflectScrolledClipView(contentView)
        cancelGrowthMotion()
        CATransaction.commit()
        updating = false
        state.followsLatest = false
        navigationAnchor = nil
        readingAnchor = nil
        rememberAnchor()
        scheduleRefresh()
    }

    private func cancelScrollAnimation() {
        scrollAnimationTask?.cancel()
        scrollAnimationTask = nil
        scrollAnimation = nil
    }

    private func beginSendAnimation() {
        cancelScrollAnimation()
        cancelGrowthMotion()
        // Initial mounting/reopening and offscreen geometry remain immediate.
        guard initialized, window != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let now = ProcessInfo.processInfo.systemUptime
        scrollAnimation = ScrollAnimation(origin: contentView.bounds.minY, started: now)
        scrollAnimationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) }
                catch { return }
                guard let self, self.scrollAnimation != nil else { return }
                guard !self.detached, self.window != nil,
                      self.contentSize.width > 0, self.contentSize.height > 0 else {
                    self.cancelScrollAnimation()
                    return
                }
                // Use the normal virtualization/measurement pass at every frame;
                // all our bounds changes stay under `updating`, not manual scrolls.
                self.refresh()
                if self.scrollAnimation == nil { return }
            }
        }
    }

    private func rememberAnchor() {
        guard initialized else { return }
        state.anchor = state.layout.anchor(at: contentView.bounds.minY)
        guard !state.followsLatest, navigationAnchor == nil else { readingAnchor = nil; return }
        guard readingAnchor == nil, contentSize == lastSize,
              let anchor = state.anchor, let text = rows[anchor.id]?.readingText else { return }
        let y = text.convert(NSPoint(x: 0, y: contentView.bounds.minY + topInset), from: content).y
        if let position = text.readingPosition(at: y) { readingAnchor = (anchor.id, position) }
    }
    private func scheduleRefresh() {
        guard !detached else { return }
        refreshNeeded = true
        needsLayout = true
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            // A synchronous resize/update may already have handled this request.
            if self.refreshNeeded { self.refresh() }
        }
    }

    func refresh() {
        guard !updating, !detached, contentSize.width > 0, contentSize.height > 0 else { return }
        let size = contentSize
        let oldY = contentView.bounds.minY
        let selecting = hasTextSelection
        let canAnimateGrowth = streamingGrowthPending && initialized && state.followsLatest &&
            window != nil && !requestedScroll && size == lastSize &&
            topInset == renderedTopInset && bottomInset == renderedBottomInset &&
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !selecting &&
            NSEvent.pressedMouseButtons == 0
        streamingGrowthPending = false
        if !state.followsLatest || requestedScroll || size != lastSize ||
            topInset != renderedTopInset || bottomInset != renderedBottomInset ||
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || selecting {
            cancelGrowthMotion()
        }
        if scrollAnimation != nil, size != lastSize || topInset != renderedTopInset ||
            bottomInset != renderedBottomInset || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            cancelScrollAnimation()
            requestedScroll = true
        }
        // Match overlays to the actual viewport, not an assumed scrollbar style.
        // Publish outside the representable update/layout pass to avoid mutating
        // SwiftUI state while it is rendering. Read current geometry when delivered.
        if state.trailingInset != max(0, self.bounds.width - size.width) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.detached else { return }
                self.state.trailingInset = max(0, self.bounds.width - self.contentSize.width)
            }
        }
        // Preserve native rubber-banding, but still mount committed rows as the clip
        // exposes them. The footer is not virtualized and otherwise appears alone.
        // Treat subpixel AppKit alignment at the edge as in bounds.
        let bounds = contentView.bounds
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        let isElastic = initialized && size == lastSize && topInset == renderedTopInset && !requestedScroll &&
            (bounds.minY < -pixel || bounds.maxY > content.bounds.height + pixel)
        if isElastic {
            cancelScrollAnimation()
            cancelGrowthMotion()
        }
        updating = true
        refreshNeeded = false
        defer { updating = false }
        let width = max(1, min(TranscriptColumn.maxWidth, size.width - 2 * TranscriptColumn.horizontalInset))
        if requestedScroll && state.followsLatest { navigationAnchor = nil }
        if let navigationAnchor, !isElastic, !items.contains(where: { $0.id == navigationAnchor.id }) {
            self.navigationAnchor = nil
        }
        var anchor = navigationAnchor ?? (initialized ? state.layout.anchor(at: contentView.bounds.minY) : state.anchor)
        let pinBottom = state.followsLatest
        let reading = !isElastic && !pinBottom && navigationAnchor == nil && width != state.layout.width ? readingAnchor : nil
        if !isElastic {
            let oldHeight = state.layout.totalHeight
            let needsRestore = !initialized || requestedScroll || size != lastSize ||
                bottomInset != renderedBottomInset || topInset != renderedTopInset
            renderedBottomInset = bottomInset
            renderedTopInset = topInset
            if layoutNeedsUpdate {
                state.layout.update(items: items, width: width)
                layoutNeedsUpdate = false
            } else {
                state.layout.resize(to: width)
            }
            renderedItems = items
            lastSize = size
            setDocumentSize()
            if pinBottom || needsRestore || oldHeight != state.layout.totalHeight || scrollAnimation != nil {
                restore(anchor, pinBottom: pinBottom)
            }
            requestedScroll = false
            initialized = true
        }
        let items = renderedItems
        func viewportRows(overscan: CGFloat = 0) -> Range<Int> {
            state.layout.visibleRange(y: contentView.bounds.minY - topInset, height: size.height, overscan: overscan)
        }
        // Compensated growth can expose pixels just above the logical viewport.
        let overscan = max(size.height * 0.5, TranscriptGrowthMotion.maximumOffset)
        var changed = false
        var missingVisibleRows: Bool
        var passes = 0
        repeat {
            refreshNeeded = false
            passes += 1
            let range = viewportRows(overscan: overscan)
            let wanted = Set(range.map { items[$0].id })
            for id in Array(rows.keys) where !wanted.contains(id) {
                if let row = rows.removeValue(forKey: id) {
                    row.didInvalidateSize = nil
                    row.layer?.removeAnimation(forKey: "streamEntrance")
                    row.removeFromSuperview()
                    row.rootView = TranscriptRow(item: nil, state: state, width: width)
                    if reuse.count < 4 { reuse.append(row) }
                }
            }
            var measurements: [(id: UUID, height: CGFloat)] = []
            for index in range {
                let item = items[index]
                let row: MessageHost
                if let existing = rows[item.id] { row = existing }
                else {
                    row = reuse.popLast() ?? MessageHost(rootView: TranscriptRow(item: nil, state: state, width: width))
                    rows[item.id] = row
                    content.addSubview(row)
                    row.didInvalidateSize = { [weak self] in self?.scheduleRefresh() }
                }
                if row.rootView.item != item || row.rootView.width != width {
                    row.rootView = TranscriptRow(item: item, state: state, width: width, images: images)
                }
                if let height = row.measureHeightIfNeeded() {
                    rowMeasurementCount += 1
                    measurements.append((item.id, height))
                }
            }
            changed = state.layout.measure(measurements)
            if changed && !isElastic {
                if !canAnimateGrowth { cancelGrowthMotion() }
                setDocumentSize()
            }
            for index in range {
                let frame = CGRect(x: (size.width - width) / 2, y: state.layout.offsets[index] + topInset,
                                   width: width, height: state.layout.heights[index])
                if rows[items[index].id]?.frame != frame { rows[items[index].id]?.frame = frame }
                rows[items[index].id]?.layoutSubtreeIfNeeded()
            }
            // Clip bounds notifications check live guest exposure synchronously. Place the
            // fitted row before moving the bottom pin past its old clipping boundary.
            if changed && !isElastic { restore(anchor, pinBottom: pinBottom) }
            if let reading, let row = rows[reading.id] {
                row.layoutSubtreeIfNeeded()
                if let text = row.readingText, let y = text.position(of: reading.position) {
                    let offset = text.convert(NSPoint(x: 0, y: y), to: row).y
                    anchor = TranscriptLayout.Anchor(id: reading.id, offset: offset)
                    restore(anchor, pinBottom: false)
                }
            }
            changed = changed || refreshNeeded
            // Corrections and anchor restoration can bring more rows onscreen.
            // Limit speculative passes, never coverage of the actual viewport.
            missingVisibleRows = !range.contains(viewportRows())
        } while missingVisibleRows || (changed && ((pinBottom && !isElastic) || passes < 3))
        if changed { scheduleRefresh() }
        if !cursorExclusionsInWindow.isEmpty { scheduleCursorExclusionRefresh() }
        // During bounce, keep the committed row geometry and native scroll
        // extent, but don't freeze live activity (including approval or Stop).
        updateThinkingFooter(visible: showsThinkingIndicator)
        guard !isElastic else { return }
        // Ordinary navigation clamps to the natural bottom. A newly sent turn
        // keeps its padded top anchor even while the response area is empty.
        if state.sentMessageID == nil, navigationAnchor != nil,
           contentView.bounds.maxY >= content.bounds.height - 1 {
            navigationAnchor = nil
            state.followsLatest = true
        }
        let growth = contentView.bounds.minY - oldY
        if canAnimateGrowth, growth > 0 {
            growthMotion.add(growth: growth)
            needsDisplay = true
        } else if growth != 0 {
            // Late measurements, reflow and other corrections are not arrivals.
            cancelGrowthMotion()
        }
        rememberAnchor()
    }
    private func setDocumentSize() {
        let turnTop = state.sentMessageID.flatMap {
            state.layout.position(of: TranscriptLayout.Anchor(id: $0, offset: -Self.navigationPadding))
        } ?? 0
        // This is a minimum height, not a fixed footer: answers consume the blank
        // space, then extend naturally below the fold without moving the reader.
        let footerHeight: CGFloat = showsThinkingIndicator ? ThinkingFooter.height : 0
        let size = CGSize(width: contentSize.width,
                          height: max(contentSize.height + turnTop,
                                      state.layout.totalHeight + footerHeight + bottomInset + topInset))
        if content.frame.size != size { content.setFrameSize(size) }
    }
    private func restore(_ anchor: TranscriptLayout.Anchor?, pinBottom: Bool) {
        let maximum = max(0, content.bounds.height - contentView.bounds.height)
        let y = pinBottom ? maximum : anchor.flatMap { state.layout.position(of: $0) } ?? contentView.bounds.minY
        var target = min(maximum, max(0, y))
        // Only the separate send-to-top anchor is animated (200 ms). Following
        // pins synchronously after every document-size/measurement correction.
        if pinBottom { cancelScrollAnimation() }
        if let scroll = scrollAnimation {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                cancelScrollAnimation()
            } else {
                let progress = min(1, max(0, (ProcessInfo.processInfo.systemUptime - scroll.started) / 0.2))
                if target > scroll.origin {
                    target = scroll.origin + (target - scroll.origin) * (1 - pow(1 - progress, 3))
                }
                if progress == 1 { cancelScrollAnimation() }
            }
        }
        let origin = NSPoint(x: 0, y: target)
        if contentView.bounds.origin != origin {
            contentView.scroll(to: origin)
            reflectScrolledClipView(contentView)
        }
    }
}

private struct ThinkingFooter: View {
    static let height: CGFloat = 40
    let label: String?
    let symbol: String?

    var body: some View {
        HStack(alignment: .center, spacing: 7) {
            if let label {
                Image(systemName: symbol ?? "wrench.and.screwdriver")
                    .foregroundStyle(Color.accentColor)
                    .fixedSize()
                LetterWave(label: label)
            } else {
                WorkingIndicator().frame(width: 28, height: 16)
            }
        }
        // Both children use the same leading edge and vertical center. The
        // scroll document reserves this exact height regardless of phase.
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label ?? "Reasoning"))
    }
}

private struct TranscriptRow: View {
    let item: TranscriptItem?
    let state: TranscriptState
    let width: CGFloat
    var images: ConversationImages?
    var heightDidChange: ((CGFloat) -> Void)?
    // Installed on each independent NSHostingView, including recycled tool cards.
    private var investigationScope: InvestigationScope? {
        guard state.surface == .conversation else { return nil }
        switch item {
        case .message(let message): return InvestigationScope(controller: state.investigations, messageID: message.id, surface: "body")
        case .card(let id, _, _, _, _): return InvestigationScope(controller: state.investigations, messageID: id, surface: "tool.header")
        default: return nil
        }
    }

    var body: some View {
        Group {
            switch item {
            case .message(let message):
                MessageView(message: message, state: state).equatable()
            case .run(let id, let count, let expanded):
                // The outer transition alone leaves a recycled disclosure blank on first display.
                ToolRunDisclosure(count: count, expanded: expanded, earlier: state.surface == .investigation) {
                    state.scrollView?.toggleToolRun(id)
                }
                    .id(id).transition(.identity)
            case .card(let id, let call, let message, let first, let last):
                // A finished result can retain its temporary pending UUID until reload. The card's
                // per-call UUID comes from the persisted plan, not that transient ID or view position.
                ToolHistoryCard(call: call, message: message, state: state, cardID: id,
                                roundsTop: first, roundsBottom: last)
            case nil: EmptyView()
            }
        }
        .id(item?.id)
        // A recycled host must draw its new item immediately, without an insertion fade.
        .transition(.identity)
        // Row hosts do not inherit the SwiftUI chat viewport's environment.
        .environment(\.investigationScope, investigationScope)
        .environment(\.allowsDirectMarkdownImageReads, state.surface == .conversation)
        .environment(\.conversationImages, images)
        .environment(\.showChatImage, { [rowID = item?.id, state] image, origin in
            state.showImage(image, origin: origin, rowID: rowID)
        })
        .frame(width: width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        // Observe natural content height, before the outer frame accepts the
        // previously committed height. Local/async SwiftUI state does not always
        // call NSHostingView.invalidateIntrinsicContentSize().
        .onGeometryChange(for: CGFloat.self) { max(1, ceil($0.size.height)) } action: {
            heightDidChange?($0)
        }
        // Accept even the stale collapsed height while the native row is being
        // remeasured. Without minHeight: 0, SwiftUI keeps the expanded minimum
        // height and the hosting view centers it over the disclosure header.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
    }
}

// SwiftUI's ideal-size/layout probes can temporarily grow the hosting view before
// the virtual transcript has measured it and moved subsequent rows. A separate,
// native clipping boundary must retain the last committed row frame throughout.
private final class MessageHost: NSView {
    private let hosted: TranscriptCursorHost<TranscriptRow>
    private var needsMeasurement = true
    private var measuredHeight: CGFloat?
    var didInvalidateSize: (() -> Void)?
    var rootView: TranscriptRow {
        get { hosted.rootView }
        set {
            needsMeasurement = true
            var root = newValue
            root.heightDidChange = { [weak self] height in
                guard let self, !self.needsMeasurement, height != self.measuredHeight else { return }
                self.invalidateMeasurement()
            }
            hosted.rootView = root
        }
    }

    init(rootView: TranscriptRow) {
        hosted = TranscriptCursorHost(rootView: rootView)
        // The transcript owns row frames. Keep ideal sizing for fittingSize,
        // without also probing automatic minimum/maximum sizing constraints.
        hosted.sizingOptions = [.intrinsicContentSize]
        super.init(frame: .zero)
        clipsToBounds = true
        wantsLayer = true
        layer?.masksToBounds = true
        hosted.autoresizingMask = [.width, .height]
        addSubview(hosted)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { hosted.fittingSize }

    // Tool cards can contain multiple independently scrolling text surfaces;
    // retain their pixel anchor instead of guessing which content is being read.
    var readingText: LinkedText.TextView? {
        guard let message = rootView.item?.visibleMessage, message.toolResult == nil,
              message.pendingTool == nil, message.compaction == nil else { return nil }
        func find(in view: NSView) -> LinkedText.TextView? {
            (view as? LinkedText.TextView) ?? view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        return find(in: hosted)
    }

    func invalidateMeasurement() {
        needsMeasurement = true
        didInvalidateSize?()
    }

    func measureHeightIfNeeded() -> CGFloat? {
        guard needsMeasurement else { return nil }
        let height = hosted.fittingSize.height
        measuredHeight = max(1, ceil(height))
        needsMeasurement = false
        return height
    }

    override func layout() {
        hosted.frame = bounds
        super.layout()
    }
}

private struct MessageView: View, Equatable {
    let message: Message
    let state: TranscriptState


    // Width belongs to the row's layout, not its content. Reflow existing views
    // without rebuilding attributed text, tool presentations or decoded images.
    // Descendant SwiftUI state/environment updates still invalidate normally.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message.hasSameRowContent(as: rhs.message) && lhs.state === rhs.state
    }

    var body: some View {
        if let output = message.transcriptToolOutput {
            ToolMessageView(output: output, state: state, message: message)
        } else if message.role == .user {
            UserMessageBubble(message: message)
        } else {
            MarkdownView(source: message.text, cache: state.markdown, isStreaming: message.status == .streaming)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain).accessibilityLabel("Assistant reply")
        }
    }
}
