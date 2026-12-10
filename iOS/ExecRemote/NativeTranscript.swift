import SwiftUI
import UIKit
import ExecRemote
import ExecTranscript

enum AppColors {
    // Match the Mac app's fixed iMessage blue, independent of system accent/appearance.
    static let nativeBlue = UIColor(red: 0, green: 122.0 / 255.0, blue: 1, alpha: 1)
    static let blue = Color(uiColor: nativeBlue)
}

/// UIKit owns virtualization and reuse of the selectable message rows.
struct NativeTranscript: UIViewControllerRepresentable {
    let conversationID: String?
    let snapshot: RemoteJSON
    let showsThinkingIndicator: Bool
    let viewState: TranscriptViewState?
    let sendPin: TranscriptSendPin?
    let saveViewState: (String, TranscriptViewState) -> Void
    let bottomPadding: CGFloat
    let hasEarlier: Bool
    let loadEarlier: @MainActor () async -> Void
    typealias ImageData = @MainActor (String, String, MarkdownImageSource, Bool) async throws -> (Data, String)?
    typealias IllustrationImage = @MainActor (String, RemoteTranscriptRow.IllustrationImages, String, Bool) async throws -> String?
    typealias ImageRatio = @MainActor (String, String, MarkdownImageSource) async -> CGFloat?
    typealias LocalPhoto = (id: UUID, data: Data, mime: String, preview: Data?)
    typealias LocalImage = @MainActor (String, String, UUID) -> LocalPhoto?
    var imageData: ImageData = { _, _, _, _ in nil }
    var imageRatio: ImageRatio = { _, _, _ in nil }
    var localImage: LocalImage = { _, _, _ in nil }
    var illustrationImage: IllustrationImage = { _, _, _, _ in nil }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> UITableViewController {
        let controller = TranscriptViewController(style: .plain)
        let table = TranscriptTableView(frame: .zero, style: .plain)
        controller.tableView = table
        controller.setContentScrollView(table, for: .top)
        table.accessibilityIdentifier = "native-transcript"
        table.backgroundColor = .systemBackground
        table.separatorStyle = .none
        table.rowHeight = UITableView.automaticDimension
        table.selfSizingInvalidation = .enabledIncludingConstraints
        table.estimatedRowHeight = 120
        table.keyboardDismissMode = .interactive
        table.allowsSelection = false
        let coordinator = context.coordinator
        coordinator.attach(table, saveViewState: saveViewState)
        controller.saveViewState = { [weak coordinator, weak table] in
            guard let table else { return }
            coordinator?.savePresentation(table)
        }
        return controller
    }
    func updateUIViewController(_ controller: UITableViewController, context: Context) {
        guard let table = controller.tableView as? TranscriptTableView else { return }
        context.coordinator.imagePresenter.presenter = controller
        context.coordinator.imageData = imageData
        context.coordinator.imageRatio = imageRatio
        context.coordinator.localImage = localImage
        context.coordinator.illustrationImage = illustrationImage
        table.contentInset.bottom = bottomPadding + 12
        table.verticalScrollIndicatorInsets.bottom = bottomPadding
        table.configureEarlierHistory(conversationID: conversationID, hasEarlier: hasEarlier, loadEarlier: loadEarlier)
        context.coordinator.update(conversationID: conversationID, snapshot: snapshot, sendPin: sendPin,
                                   showsThinkingIndicator: showsThinkingIndicator,
                                   viewState: viewState, table: table)
    }
    static func dismantleUIViewController(_ controller: UITableViewController, coordinator: Coordinator) {
        if let table = controller.tableView as? TranscriptTableView { coordinator.detach(table) }
    }
    @MainActor final class Coordinator: NSObject, UITableViewDelegate {
        private struct Update {
            let conversationID: String?
            let imageScope: UUID
            let snapshot: RemoteJSON
            let sendPin: TranscriptSendPin?
            let showsThinkingIndicator: Bool
            var activityLabel: String? {
                showsThinkingIndicator ? RemoteTranscriptRow.toolActivityLabel(in: snapshot) : nil
            }
            let viewState: TranscriptViewState?
        }
        var imageData: ImageData = { _, _, _, _ in nil }
        var imageRatio: ImageRatio = { _, _, _ in nil }
        var localImage: LocalImage = { _, _, _ in nil }
        var illustrationImage: IllustrationImage = { _, _, _, _ in nil }
        var photoSaver = TranscriptPhotoSaver()
        fileprivate let imagePresenter = TranscriptImagePresenter()
        private var source: UITableViewDiffableDataSource<Int, String>?
        private var items: [String: RemoteTranscriptRow] = [:]
        private var expanded: Set<String> = []
        private var imageAspectRatios: [UUID: CGFloat] = [:]
        private var measuredHeights: [String: CGFloat] = [:]
        private var measuredWidth: CGFloat = 0
        private var measuredCategory: UIContentSizeCategory?
        private var conversationID: String?
        private var hasSnapshot = false
        private var currentUpdate: Update?
        private var pendingUpdate: Update?
        private var scheduled = false
        private var applying = false
        private var attached = false
        private var presentation: TranscriptViewState?
        private var saveViewState: ((String, TranscriptViewState) -> Void)?

        func attach(_ table: TranscriptTableView, saveViewState: @escaping (String, TranscriptViewState) -> Void) {
            table.register(MessageCell.self, forCellReuseIdentifier: "message")
            table.register(UITableViewCell.self, forCellReuseIdentifier: "tool")
            attached = true
            self.saveViewState = saveViewState
            table.delegate = self
            table.prepareInitialRows = { [weak self, weak table] in
                guard let self, let table else { return }
                self.primeInitialPosition(table)
            }
            table.didChangeViewState = { [weak self, weak table] in
                guard let table else { return }
                self?.savePresentation(table)
            }
            table.rowTop = { [weak self, weak table] id in
                guard let self, let table else { return nil }
                return self.rowTop(id, table: table)
            }
            table.turnTop = { [weak self, weak table] id in
                guard let self, let table, let top = self.rowTop(id, table: table) else { return nil }
                // Pin the visible bubble, not its table cell's extra top margin.
                return top + MessageCell.verticalContentInset
            }
            table.readingPosition = { [weak self, weak table] in
                guard let self, let table else { return nil }
                return self.readingPosition(table)
            }
            table.didLayoutRows = { [weak self, weak table] in
                guard let self, let table, table.bounds.width > 0 else { return }
                if self.measuredWidth != table.bounds.width || self.measuredCategory != table.traitCollection.preferredContentSizeCategory {
                    self.measuredHeights.removeAll()
                    self.measuredWidth = table.bounds.width
                    self.measuredCategory = table.traitCollection.preferredContentSizeCategory
                }
                for path in table.indexPathsForVisibleRows ?? [] {
                    if let id = self.source?.itemIdentifier(for: path), let cell = table.cellForRow(at: path),
                       self.measuredHeights[id] != cell.bounds.height {
                        self.measuredHeights[id] = cell.bounds.height
                    }
                }
            }
            table.readyForUpdates = { [weak self, weak table] in
                guard let self, let table, self.pendingUpdate != nil else { return }
                self.scheduleUpdate(table)
            }
            source = UITableViewDiffableDataSource(tableView: table) { [weak self, weak table] _, path, id in
                guard let self, let table, let item = self.items[id] else { return UITableViewCell() }
                let disclose: (Bool) -> Void = { [weak self, weak table] open in
                    guard let self, let table else { return }
                    self.setExpanded(open, rowID: id, table: table)
                }
                switch item.content {
                case .message(let message):
                    guard let cell = table.dequeueReusableCell(withIdentifier: "message", for: path) as? MessageCell else { return UITableViewCell() }
                    cell.accessibilityIdentifier = "transcript-message-\(id)"
                    let scope = self.currentUpdate?.imageScope
                    cell.configure(message, images: item.images, width: TranscriptMessageStyle.contentWidth(in: table.bounds.width),
                                   imageAspectRatios: self.imageAspectRatios) { [weak self] tile, source, label, ratio in
                        guard let self, let scope else { return }
                        self.configure(tile, source: source, label: label, ratio: ratio, messageID: id, scope: scope)
                    }
                    return cell
                case let .illustration(html, revision, caption):
                    let cell = table.dequeueReusableCell(withIdentifier: "tool", for: path)
                    let scope = self.currentUpdate?.imageScope, publication = item.illustrationImages
                    let cid = self.imagePresenter.conversationID
                    cell.accessibilityIdentifier = "transcript-illustration-\(id)"
                    let load: IllustrationImageLoader = { [weak self, weak cell] name, cacheOnly in
                        guard let self, let cid, let scope, let publication, publication.names.contains(name) else { return nil }
                        @MainActor func current() -> Bool {
                            !Task.isCancelled && self.imagePresenter.scope == scope && self.items[id]?.illustrationImages == publication
                                && cell?.accessibilityIdentifier == "transcript-illustration-\(id)"
                        }
                        guard current() else { throw CancellationError() }
                        let url = try await self.illustrationImage(cid, publication, name, cacheOnly)
                        guard current() else { throw CancellationError() }
                        return url
                    }
                    let openImage: IllustrationImageOpener = { [weak self, weak cell] data, label, web, rect in
                        guard let self, let scope, cell?.window != nil,
                              cell?.accessibilityIdentifier == "transcript-illustration-\(id)",
                              case let .illustration(_, current, _)? = self.items[id]?.content, current == revision else { return }
                        let source: TranscriptImagePresenter.Source = { [weak self, weak web, weak cell, bounds = web.bounds] in
                            guard let self, self.imagePresenter.scope == scope,
                                  case let .illustration(_, current, _)? = self.items[id]?.content, current == revision,
                                  let web, web.bounds == bounds, let cell, web.isDescendant(of: cell),
                                  cell.accessibilityIdentifier == "transcript-illustration-\(id)" else { return nil }
                            return (web, rect)
                        }
                        self.imagePresenter.show(data, mime: data.first == 0x89 ? "image/png" : "image/jpeg",
                                                 action: .preview(label, source), in: scope)
                    }
                    cell.contentConfiguration = UIHostingConfiguration {
                        VStack(alignment: .leading, spacing: 8) {
                            MobileIllustration(source: html, imageNames: publication?.names ?? [], loadImage: load, onOpenImage: openImage)
                                .id(revision).id(id).id(scope)
                            Text(verbatim: caption).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }.margins(.horizontal, TranscriptMessageStyle.rowInset)
                    return cell
                case let .toolRun(count, open):
                    let cell = table.dequeueReusableCell(withIdentifier: "tool", for: path)
                    cell.accessibilityIdentifier = "transcript-\(id)"
                    cell.contentConfiguration = UIHostingConfiguration {
                        ToolRunDisclosure(count: count, expanded: open) { disclose(!open) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.margins(.horizontal, TranscriptMessageStyle.rowInset)
                        .margins(.top, 4).margins(.bottom, open ? 0 : 4).minSize(height: 0)
                    return cell
                case let .tool(call, result, open, first, last):
                    let cell = table.dequeueReusableCell(withIdentifier: "tool", for: path)
                    cell.accessibilityIdentifier = "transcript-\(id)"
                    cell.contentConfiguration = UIHostingConfiguration {
                        MobileToolCard(call: call, result: result, expanded: Binding(get: { open }, set: disclose),
                                       first: first, last: last)
                    }.margins(.horizontal, TranscriptMessageStyle.rowInset)
                        // Do not let the hosting cell's default minimum leave space between cards.
                        .margins(.top, first ? 4 : 0).margins(.bottom, last ? 4 : 0).minSize(height: 0)
                    return cell
                }
            }
        }
        private func configure(_ tile: TranscriptImageTile, source: MarkdownImageSource, label: String, ratio: CGFloat?,
                               messageID: String, scope: UUID) {
            guard imagePresenter.scope == scope, let cid = imagePresenter.conversationID else { tile.reset(); return }
            let local: LocalPhoto? = if case let .asset(asset) = source { localImage(cid, messageID, asset) } else { nil }
            // A message may be reconfigured without being dequeued. Keep the
            // same raster when a verified upload replaces its provisional ID.
            let identity = local.map { "local-photo:\($0.id)" } ?? "\(source)"
            let key = "\(scope):\(messageID.utf8.count):\(messageID):\(identity)"
            let provisional = items[messageID]?.message["provisionalImages"].bool == true
            let current = { [weak self] in !Task.isCancelled && self?.imagePresenter.scope == scope }
            tile.configure(key: key, label: label, aspectRatio: ratio,
                           local: local.map { ($0.data, $0.mime, $0.preview) }, cached: { [weak self] in
                guard current(), !provisional else { return nil }
                let bytes = try? await self?.imageData(cid, messageID, source, true)
                return current() ? bytes : nil
            }, load: { [weak self] in
                guard current() else { throw CancellationError() }
                guard !provisional else { throw RemoteFailure("Image is unavailable.") }
                let bytes = try await self?.imageData(cid, messageID, source, false)
                guard current() else { throw CancellationError() }
                guard let bytes else { throw RemoteFailure("Image is unavailable.") }
                return bytes
            }, save: { [weak self, weak tile] destination, data, mime in
                guard let self, let tile, tile.window != nil, self.items[messageID] != nil, current() else { return }
                switch destination {
                case .files:
                    self.imagePresenter.show(data, mime: mime, action: .save, in: scope)
                case .photos:
                    let isCurrent = { [weak self, weak tile, generation = tile.generation] in
                        current() && tile?.generation == generation && tile?.window != nil && self?.items[messageID] != nil
                    }
                    Task { [photoSaver = self.photoSaver, weak self] in
                        do { try await photoSaver.save(data, isCurrent: isCurrent) }
                        catch {
                            guard isCurrent() else { return }
                            self?.imagePresenter.showError(title: "Couldn’t Save Image to Photos", error: error)
                        }
                    }
                }
            }, open: { [weak self, weak tile] data, mime in
                guard let self, let tile, tile.window != nil, self.items[messageID] != nil else { return }
                self.imagePresenter.show(data, mime: mime, action: .preview(label, tile.transitionSource()), in: scope)
            }, metadata: { [weak self] in
                guard current(), !provisional, ratio == nil else { return nil }
                let measured = await self?.imageRatio(cid, messageID, source)
                return current() ? measured : nil
            })
        }
        private func setExpanded(_ value: Bool, rowID: String, table: TranscriptTableView) {
            guard items[rowID] != nil, expanded.contains(rowID) != value else { return }
            table.beginDisclosure(rowID: rowID)
            if value { expanded.insert(rowID) } else { expanded.remove(rowID) }
            pendingUpdate = pendingUpdate ?? currentUpdate
            scheduleUpdate(table)
        }
        func update(conversationID: String?, snapshot: RemoteJSON, sendPin: TranscriptSendPin? = nil,
                    showsThinkingIndicator: Bool,
                    viewState: TranscriptViewState?, table: TranscriptTableView) {
            // Revoke old buttons and in-flight work immediately, even when a diff is deferred.
            let owner = snapshot["id"].string == conversationID ? conversationID : nil
            let previousScope = imagePresenter.scope
            imagePresenter.setOwner(owner, generation: viewState?.generation)
            if previousScope != imagePresenter.scope {
                resetVisibleImages(table)
            }
            let update = Update(conversationID: conversationID, imageScope: imagePresenter.scope, snapshot: snapshot, sendPin: sendPin,
                                showsThinkingIndicator: showsThinkingIndicator, viewState: viewState)
            pendingUpdate = update
            // Rows may wait for a diff or a follow animation. Live activity on an
            // already-mounted conversation must not wait (or survive cancellation).
            if attached, self.conversationID == conversationID, presentation?.generation == viewState?.generation {
                table.setThinkingIndicator(showsThinkingIndicator, label: update.activityLabel)
            }
            scheduleUpdate(table)
        }
        private func scheduleUpdate(_ table: TranscriptTableView) {
            guard attached, !scheduled, !applying, !table.defersContentUpdates else { return }
            scheduled = true
            // Streaming snapshots and disclosure changes arriving before the next
            // run-loop turn share one diffable/self-sizing update.
            DispatchQueue.main.async { [weak self, weak table] in
                guard let self, let table else { return }
                self.scheduled = false
                self.applyUpdate(table)
            }
        }
        private func applyUpdate(_ table: TranscriptTableView) {
            guard attached, !table.defersContentUpdates, let source, let update = pendingUpdate ?? currentUpdate else { return }
            pendingUpdate = nil
            let changedConversation = conversationID != update.conversationID || presentation?.generation != update.viewState?.generation
            let initial = changedConversation || currentUpdate == nil
            let nextExpanded = initial ? (update.viewState?.expanded ?? []) : expanded
            let previousRuns = (initial ? update.viewState : presentation)?.toolRunIDs ?? []
            let projected = RemoteTranscriptRow.project(update.snapshot, expanded: nextExpanded, preservingRunIDs: previousRuns)
            let next = Dictionary(uniqueKeysWithValues: projected.map { ($0.id, $0) })
            let nextRatios = TranscriptMarkdownImages.aspectRatios(in: update.snapshot)
            let previousRatios = initial ? (update.viewState?.imageAspectRatios ?? [:]) : imageAspectRatios
            let changedImages = Set(previousRatios.keys).union(nextRatios.keys).filter { previousRatios[$0] != nextRatios[$0] }
            let validSnapshot = update.snapshot["id"].string == update.conversationID && update.conversationID != nil
            let scopeChanged = update.imageScope != currentUpdate?.imageScope
            guard initial || scopeChanged || next != items || !changedImages.isEmpty
                    || (validSnapshot && (!hasSnapshot || update.sendPin != nil)) else {
                // A quiet result can update history without changing any visible rows.
                currentUpdate = update
                return
            }
            applying = true
            if changedConversation {
                savePresentation(table)
                table.resetScroll()
                measuredHeights.removeAll(); hasSnapshot = false
                presentation = update.viewState
            }
            let opening = changedConversation || !table.hasPresentedContent
            currentUpdate = update
            table.beginContentUpdate()
            if initial { table.setThinkingIndicator(update.showsThinkingIndicator, label: update.activityLabel) }
            let rows = projected
            // Opening restores the viewport, even if an unhandled receipt was
            // coalesced into the initial snapshot. Don't carry it forward.
            let pinRowID = validSnapshot ? update.sendPin?.take(in: rows) : nil
            if initial {
                presentation = update.viewState
                measuredHeights = presentation?.rowHeights ?? [:]
                measuredWidth = presentation?.layoutWidth ?? 0
                measuredCategory = presentation.flatMap {
                    $0.contentSizeCategory.isEmpty ? nil : UIContentSizeCategory(rawValue: $0.contentSizeCategory)
                }
                table.restorePresentation(presentation, rows: rows)
            } else if validSnapshot && !hasSnapshot {
                // The first real history establishes the scroll baseline.
                table.scrollState.restoreRows(rows)
            } else {
                _ = table.scrollState.update(rows: rows, pinTo: pinRowID)
            }
            hasSnapshot = hasSnapshot || validSnapshot
            let previousIDs = Set(source.snapshot().itemIdentifiers)
            var changedImageRows: Set<String> = []
            if !changedImages.isEmpty {
                // History can supply dimensions without changing a reply's Markdown.
                // Invalidate only rows that refer to those assets, including restored estimates.
                for item in projected where (previousIDs.contains(item.id) || measuredHeights[item.id] != nil) {
                    let message = item.message
                    guard message["role"].string == "assistant" else { continue }
                    let text = TranscriptMessageStyle.plainText(message)
                    guard text.range(of: "![", options: .literal) != nil,
                          !TranscriptMarkdownImages.assetIDs(in: MarkdownDocument.parse(text)).isDisjoint(with: changedImages) else { continue }
                    changedImageRows.insert(item.id)
                    measuredHeights[item.id] = nil
                }
            }
            let changed = projected.filter {
                previousIDs.contains($0.id) && (scopeChanged || $0 != items[$0.id] || changedImageRows.contains($0.id))
            }.map(\.id)
            // UIKit cannot reconfigure a MessageCell into a hosting cell (or vice versa)
            // when the same result transitions between metadata and a verified preview.
            let replacements = Set(changed.filter { (items[$0]?.message == .null) != (next[$0]?.message == .null) })
            items = next
            if validSnapshot {
                presentation?.toolRunIDs = Set(projected.compactMap { row in
                    if case .toolRun = row.content { return row.id }
                    return nil
                })
            }
            expanded = validSnapshot ? nextExpanded.intersection(next.keys) : nextExpanded
            imageAspectRatios = nextRatios
            measuredHeights = measuredHeights.filter { next[$0.key] != nil }
            conversationID = update.conversationID
            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0]); snapshot.appendItems(projected.map(\.id))
            snapshot.reloadItems(Array(replacements))
            snapshot.reconfigureItems(changed.filter { !replacements.contains($0) })
            source.apply(snapshot, animatingDifferences: false) { [weak self, weak table] in
                guard let self, let table, self.attached else { return }
                self.applying = false
                table.finishContentUpdate(initial: opening, ready: self.hasSnapshot)
                if self.pendingUpdate != nil { self.scheduleUpdate(table) }
            }
        }
        func savePresentation(_ table: TranscriptTableView) {
            guard attached, hasSnapshot, table.hasPresentedContent, !table.updatingContent,
                  let id = conversationID, var value = presentation else { return }
            value.anchor = table.captureReadingPosition()
            value.expanded = expanded
            value.scrollState = table.scrollState
            value.rowHeights = measuredHeights
            value.imageAspectRatios = imageAspectRatios
            value.layoutWidth = measuredWidth
            value.contentSizeCategory = measuredCategory?.rawValue ?? ""
            presentation = value
            saveViewState?(id, value)
        }
        private func resetVisibleImages(_ table: TranscriptTableView) {
            for cell in table.visibleCells {
                if let message = cell as? MessageCell { message.resetImages() }
                else if cell.accessibilityIdentifier?.hasPrefix("transcript-illustration-") == true {
                    cell.contentConfiguration = nil
                }
            }
        }
        func detach(_ table: TranscriptTableView) {
            savePresentation(table)
            imagePresenter.setOwner(nil, generation: nil)
            resetVisibleImages(table)
            attached = false
            pendingUpdate = nil; currentUpdate = nil; source = nil; saveViewState = nil
            table.stopEarlierHistory()
            table.delegate = nil
        }
        private func primeInitialPosition(_ table: TranscriptTableView) {
            guard let source, table.bounds.width > 0, table.bounds.height > 0 else { return }
            let row = table.restorationRowID
            guard let id = row.flatMap({ items[$0]?.id }) ?? source.snapshot().itemIdentifiers.last,
                  let path = source.indexPath(for: id) else { return }
            // Materialize the anchor's cell/tool group before resolving its internal
            // geometry. Cached heights keep the initial table estimate consistent.
            UIView.performWithoutAnimation {
                table.layoutIfNeeded()
                table.scrollToRow(at: path, at: row == nil ? .bottom : .top, animated: false)
                table.layoutIfNeeded()
            }
        }
        private func rowTop(_ rowID: String, table: UITableView) -> CGFloat? {
            guard let path = source?.indexPath(for: rowID) else { return nil }
            return table.rectForRow(at: path).minY
        }
        private func readingPosition(_ table: UITableView) -> TranscriptViewportAnchor? {
            let top = table.contentOffset.y + table.adjustedContentInset.top
            for path in (table.indexPathsForVisibleRows ?? []).sorted() {
                guard let id = source?.itemIdentifier(for: path), let item = items[id], table.rectForRow(at: path).maxY > top else { continue }
                return TranscriptViewportAnchor(rowID: item.id, offset: table.rectForRow(at: path).minY - top)
            }
            return nil
        }
        func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
            // Reapplying a streaming snapshot must not replace known offscreen
            // heights with 120pt guesses and shift the turn's top on every pass.
            source?.itemIdentifier(for: indexPath).flatMap { measuredHeights[$0] } ?? 120
        }
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { (scrollView as? TranscriptTableView)?.beginReaderScroll() }
        func scrollViewDidScroll(_ scrollView: UIScrollView) { (scrollView as? TranscriptTableView)?.readerDidScroll() }
        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            (scrollView as? TranscriptTableView)?.setReaderDirection(velocity.y)
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { (scrollView as? TranscriptTableView)?.endReaderScroll() }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { (scrollView as? TranscriptTableView)?.endReaderScroll() }
    }
}

/// Files and the lightbox share a conversation-scoped, temporary copy of the validated original.
@MainActor fileprivate final class TranscriptImagePresenter: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    typealias Source = @MainActor () -> (UIView, CGRect)?
    enum Action { case save, preview(String, Source) }
    weak var presenter: UIViewController?
    private(set) var conversationID: String?
    private var generation: Int?
    private(set) var scope = UUID()
    private weak var panel: UIViewController?
    private var directory: URL?

    func setOwner(_ id: String?, generation: Int?) {
        guard conversationID != id || self.generation != generation else { return }
        conversationID = id; self.generation = generation; scope = UUID()
        // Dismiss the entire owned stack, even if the lightbox is sharing its file.
        panel?.presentingViewController?.dismiss(animated: false); panel = nil
        discardCopy()
    }

    func show(_ data: Data, mime: String, action: Action, in scope: UUID) {
        guard self.scope == scope, conversationID != nil,
              panel == nil, let presenter, presenter.viewIfLoaded?.window != nil, presenter.presentedViewController == nil else { return }
        do {
            let suffix: String
            switch mime {
            case "image/png": suffix = "png"
            case "image/jpeg": suffix = "jpg"
            default: throw RemoteFailure("Unsupported image type.")
            }
            guard !data.isEmpty else { throw RemoteFailure("The image is empty.") }
            // Never use a host-supplied path or extension on the filesystem.
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            self.directory = directory
            let file = directory.appendingPathComponent("Image-\(UUID().uuidString).\(suffix)")
            try data.write(to: file, options: .atomic)
            let controller: UIViewController
            switch action {
            case .save:
                let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
                picker.delegate = self
                controller = picker
            case let .preview(label, source):
                guard let image = UIImage(data: data) else { throw RemoteFailure("The image could not be opened.") }
                controller = TranscriptImageLightbox(image: image, title: label.isEmpty ? "Image" : label,
                                                    shareURL: file, source: source) { [weak self] in
                    guard let self, self.directory == directory else { return }
                    self.discardCopy(); self.panel = nil
                }
            }
            panel = controller
            presenter.present(controller, animated: true)
            controller.presentationController?.delegate = self
        } catch {
            discardCopy()
            let title: String = switch action { case .save: "Couldn’t Save Image"; case .preview: "Couldn’t Open Image" }
            showError(title: title, error: error)
        }
    }

    func showError(title: String, error: Error) {
        guard panel == nil, let presenter, presenter.viewIfLoaded?.window != nil,
              presenter.presentedViewController == nil else { return }
        let alert = UIAlertController(title: title, message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        panel = alert
        presenter.present(alert, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish(controller) }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(controller) }
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finish(presentationController.presentedViewController) }
    private func finish(_ controller: UIViewController) {
        guard controller === panel else { return }
        discardCopy(); panel = nil
    }
    private func discardCopy() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }
}

/// The navigation item belongs to SwiftUI's hosting controller, not this child.
/// Register the actual underlapping scroll view with that owner; leave the bar's
/// appearance and scroll-edge effect entirely to UIKit.
@MainActor private final class TranscriptViewController: UITableViewController {
    private weak var navigationOwner: UIViewController?
    var saveViewState: (() -> Void)?
    override func viewWillDisappear(_ animated: Bool) {
        saveViewState?()
        super.viewWillDisappear(animated)
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let owner = navigationController?.topViewController, owner !== navigationOwner else { return }
        navigationOwner = owner
        owner.setContentScrollView(tableView, for: .top)
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        navigationOwner?.setContentScrollView(nil, for: .top)
        navigationOwner = nil
    }
}

private struct MobileToolCard: View {
    let call: RemoteJSON
    let result: RemoteJSON
    @Binding var expanded: Bool
    let first: Bool
    let last: Bool

    private var presentation: ToolPresentation {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let arguments = String(decoding: (try? encoder.encode(call["arguments"])) ?? Data(), as: UTF8.self)
        let details = result["details"]
        let display = ToolDisplayResult(text: result["text"].string ?? "", outcome: result["outcome"].string,
            editPath: details["type"].string == "edit" ? details["path"].string : nil,
            searchQuery: details["type"].string == "search" ? details["result"]["query"].string : nil,
            pageText: details["type"].string == "page" ? details["content"]["text"].string : nil)
        return ToolPresentation(name: call["name"].string ?? "Tool", arguments: arguments, result: display)
    }

    var body: some View {
        let presentation = presentation
        ToolCard(presentation: presentation, isExpanded: $expanded, roundsTop: first, roundsBottom: last) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(presentation.inputs.indices, id: \.self) { index in
                    section(presentation.inputs[index].title, text: presentation.inputs[index].text)
                }
                if result["details"]["type"].string == "edit", let diff = result["details"]["diff"].string {
                    section("Diff", text: diff)
                } else if presentation.showsOutput {
                    section(presentation.outputTitle, text: presentation.output)
                } else if let outcome = result["outcome"].string, outcome != "completed", outcome != "running" {
                    // A quiet tool can still have a denial or interruption to inspect.
                    section("Result", text: presentation.detail ?? outcome)
                }
            }.padding(.horizontal, 12).padding(.bottom, 12)
        }
    }

    private func section(_ title: String?, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title { Text(verbatim: title).font(.caption).foregroundStyle(.secondary) }
            Text(verbatim: text.isEmpty ? "No output" : text)
                .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@MainActor final class TranscriptTableView: UITableView {
    private var hasEarlier = false
    private var loadEarlier: (@MainActor () async -> Void)?
    private var pagingConversationID: String?
    private var earlierHistoryTask: Task<Void, Never>?
    var defersContentUpdates: Bool { animatingScroll || earlierHistoryTask != nil }
    private let earlierRefreshControl = UIRefreshControl()
    var rowTop: ((String) -> CGFloat?)?
    var turnTop: ((String) -> CGFloat?)?
    var readingPosition: (() -> TranscriptViewportAnchor?)?
    var didLayoutRows: (() -> Void)?
    var readyForUpdates: (() -> Void)?
    var prepareInitialRows: (() -> Void)?
    var didChangeViewState: (() -> Void)?
    var scrollState = TranscriptScrollState()
    var updatingContent = false
    private(set) var hasPresentedContent = false
    private var contentReady = false
    private var suppressOpeningAnimation = true
    var restorationRowID: String? {
        switch scrollState.intent {
        case .reading: readingAnchor?.rowID
        case .turn(let id): id
        case .latest: nil
        }
    }
    private var readingAnchor: TranscriptViewportAnchor?
    private var restoringReadingAnchor = false
    private var previousSize = CGSize.zero
    private var previousContentHeight: CGFloat = 0
    private var previousInsets = UIEdgeInsets.zero
    private var alignmentNeeded = false
    private var alignmentScheduled = false
    private var immediateAlignment = true
    private var settling = false
    private var correctingOffset = false
    private var scrollAnimator: UIViewPropertyAnimator?
    private var revealAnimator: UIViewPropertyAnimator?
    var animatingScroll: Bool { scrollAnimator != nil }
    private var readerActive = false
    private var readerDirection: CGFloat = 0
    private var readerTranslation: CGFloat = 0
    private var readerContentSize = CGSize.zero
    private var readerViewportSize = CGSize.zero
    private var readerInsets = UIEdgeInsets.zero
    private var thinkingView: (UIView & UIContentView)?
    private var thinkingHeight: CGFloat { thinkingView.map { $0.frame.maxY + 8 } ?? 0 }
    private var lastReaderOffset: CGFloat = 0
    private var reduceMotion: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--transcript-reduce-motion") { return true }
        #endif
        return UIAccessibility.isReduceMotionEnabled
    }

    override init(frame: CGRect, style: UITableView.Style) {
        super.init(frame: frame, style: style)
        alwaysBounceVertical = true
        earlierRefreshControl.accessibilityIdentifier = "transcript-earlier-refresh"
        earlierRefreshControl.accessibilityLabel = "Loading earlier messages"
        earlierRefreshControl.addTarget(self, action: #selector(pulledEarlierHistory), for: .valueChanged)
        NotificationCenter.default.addObserver(self, selector: #selector(motionPolicyChanged),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:style:)") }
    deinit { NotificationCenter.default.removeObserver(self) }

    /// Only UIRefreshControl's native pull gesture emits valueChanged. Neither
    /// beginRefreshing(), reaching the top, nor layout/offset changes request data.
    @objc func pulledEarlierHistory() {
        guard earlierRefreshControl.isRefreshing else { return }
        guard earlierHistoryTask == nil else { return }
        guard hasEarlier, let loadEarlier else {
            earlierRefreshControl.endRefreshing()
            return
        }
        cancelScrollAnimation()
        scrollState.readerScrolled(towardLatest: false, atBottom: false)
        earlierHistoryTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await loadEarlier()
            guard !Task.isCancelled, let self else { return }
            await self.finishEarlierHistory()
        }
    }

    func configureEarlierHistory(conversationID: String?, hasEarlier: Bool,
                                 loadEarlier: @escaping @MainActor () async -> Void) {
        if pagingConversationID != conversationID { stopEarlierHistory() }
        pagingConversationID = conversationID
        self.hasEarlier = hasEarlier
        self.loadEarlier = loadEarlier
        updateRefreshAvailability()
    }

    private func updateRefreshAvailability() {
        let enabled = pagingConversationID != nil && (hasEarlier || earlierHistoryTask != nil)
        if enabled && refreshControl == nil { refreshControl = earlierRefreshControl }
        if !enabled && refreshControl != nil { refreshControl = nil }
    }

    private func finishEarlierHistory() async {
        // UIKit manages the refresh inset and animates its collapse. Applying
        // the page during that animation competes with UIKit for contentOffset.
        var previous: CGPoint?
        while window != nil {
            if isTracking || isDragging || isDecelerating {
                previous = nil
            } else if earlierRefreshControl.isRefreshing {
                earlierRefreshControl.endRefreshing()
                previous = nil
            } else {
                layoutIfNeeded()
                let displayed = layer.presentation()?.bounds.origin ?? contentOffset
                let geometry = CGPoint(x: adjustedContentInset.top, y: displayed.y)
                // endRefreshing() has no completion callback. Wait until the
                // displayed scroll position has caught up with UIKit's model.
                if abs(displayed.y - contentOffset.y) < 0.5, geometry == previous { break }
                previous = geometry
            }
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
        earlierRefreshControl.endRefreshing() // Also stop if the table left the window.

        earlierHistoryTask = nil
        updateRefreshAvailability()
        // The spinner is gone. Anchor what is actually on screen (including
        // any scrolling during the fetch), then allow the coalesced page diff.
        restoringReadingAnchor = false
        rememberReadingPosition()
        readyForUpdates?()
        scheduleAlignment()
    }

    func stopEarlierHistory() {
        earlierHistoryTask?.cancel()
        earlierHistoryTask = nil
        hasEarlier = false
        loadEarlier = nil
        earlierRefreshControl.endRefreshing()
        refreshControl = nil
    }

    func resetScroll() {
        cancelScrollAnimation()
        finishContentReveal()
        scrollState = TranscriptScrollState()
        readingAnchor = nil
        restoringReadingAnchor = false
        thinkingView?.removeFromSuperview()
        thinkingView = nil
        tableFooterView = nil
        immediateAlignment = true
        suppressOpeningAnimation = true
        hasPresentedContent = false
        contentReady = false
        UIView.performWithoutAnimation { alpha = 0 }
    }
    func restorePresentation(_ value: TranscriptViewState?, rows: [RemoteTranscriptRow]) {
        scrollState = value?.scrollState ?? TranscriptScrollState()
        scrollState.restoreRows(rows)
        readingAnchor = value?.anchor
        if scrollState.intent == .reading,
           !rows.contains(where: { $0.id == readingAnchor?.rowID }) {
            scrollState = TranscriptScrollState()
            scrollState.restoreRows(rows)
            readingAnchor = nil
        }
        restoringReadingAnchor = scrollState.intent == .reading && readingAnchor != nil
    }
    func captureReadingPosition() -> TranscriptViewportAnchor? {
        cancelScrollAnimation()
        return readingPosition?() ?? readingAnchor
    }
    func beginContentUpdate() {
        if readingAnchor == nil { rememberReadingPosition() }
        restoringReadingAnchor = scrollState.intent == .reading && readingAnchor != nil
        updatingContent = true
    }
    func finishContentUpdate(initial: Bool, ready: Bool) {
        updatingContent = false
        contentReady = ready
        if !initial { suppressOpeningAnimation = false }
        if scrollState.intent != .reading { restoringReadingAnchor = false }
        scheduleAlignment(immediate: initial)
        // Paging must compensate before the next frame, even with a finger still
        // down. This is an anchor correction, never a follow animation.
        if restoringReadingAnchor { alignViewport() }
    }
    func rememberReadingPosition() {
        // Refresh inset expansion and rubber-band rebound are not a new reading
        // position. Keep the pre-page row anchor until the native spinner ends.
        guard earlierHistoryTask == nil, !earlierRefreshControl.isRefreshing else { return }
        if !restoringReadingAnchor, scrollState.intent == .reading, let anchor = readingPosition?() { readingAnchor = anchor }
    }
    /// Growing or shrinking the trace keeps the tapped header in place, rather
    /// than following the bottom to the newly exposed output.
    func beginDisclosure(rowID: String) {
        cancelScrollAnimation()
        readerActive = false
        scrollState.disclosedTool()
        if let top = rowTop?(rowID) {
            readingAnchor = TranscriptViewportAnchor(rowID: rowID, offset: top - contentOffset.y - adjustedContentInset.top)
        } else { readingAnchor = readingPosition?() }
        restoringReadingAnchor = readingAnchor != nil
    }
    private var thinkingLabel: String?
    private var thinkingWidth: CGFloat {
        max(0, bounds.width * 0.9 - TranscriptMessageStyle.rowInset)
    }
    func setThinkingIndicator(_ visible: Bool, label: String? = nil) {
        guard visible != (thinkingView != nil) || label != thinkingLabel else { return }
        guard visible else {
            thinkingLabel = nil
            thinkingView?.removeFromSuperview()
            thinkingView = nil
            scheduleAlignment()
            return
        }
        thinkingLabel = label
        let configuration = UIHostingConfiguration {
            HStack(spacing: 6) {
                MobileWorkingIndicator(tintColor: AppColors.nativeBlue).frame(width: 28, height: 16)
                    .accessibilityHidden(true) // The visible status text is the single spoken label.
                Text(verbatim: label ?? "Reasoning").font(.body).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.margins(.all, 0).minSize(width: 0, height: 0)
        if let view = thinkingView {
            view.layer.removeAnimation(forKey: "thinkingEntrance")
            view.configuration = configuration
        } else {
            let view = configuration.makeContentView()
            view.frame = CGRect(x: TranscriptMessageStyle.rowInset, y: 10, width: thinkingWidth,
                                height: max(16, ceil(view.intrinsicContentSize.height)))
            view.clipsToBounds = true
            view.accessibilityIdentifier = "transcript-thinking"
            let footer = tableFooterView ?? UIView()
            footer.addSubview(view)
            thinkingView = view
            tableFooterView = footer
            if label == nil, !reduceMotion {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.4
                view.layer.add(fade, forKey: "thinkingEntrance")
            }
        }
        scheduleAlignment()
    }
    func beginReaderScroll() {
        cancelScrollAnimation()
        readerActive = true
        readerDirection = 0
        lastReaderOffset = contentOffset.y
        readerTranslation = panGestureRecognizer.translation(in: self).y
        readerContentSize = contentSize
        readerViewportSize = bounds.size
        readerInsets = adjustedContentInset
        scrollState.readerScrolled(towardLatest: false, atBottom: false)
        rememberReadingPosition()
    }
    func setReaderDirection(_ velocity: CGFloat) {
        if velocity != 0 { readerDirection = velocity > 0 ? 1 : -1 }
    }
    func readerDidScroll() {
        guard readerActive, !correctingOffset, !updatingContent, isDragging || isDecelerating else { return }
        let delta = contentOffset.y - lastReaderOffset
        lastReaderOffset = contentOffset.y
        let translation = panGestureRecognizer.translation(in: self).y
        let movedFinger = abs(translation - readerTranslation) > 0.1
        let geometryChanged = readerContentSize != contentSize || readerViewportSize != bounds.size
            || readerInsets != adjustedContentInset
        readerTranslation = translation
        readerContentSize = contentSize
        readerViewportSize = bounds.size
        readerInsets = adjustedContentInset
        guard !geometryChanged else { return }
        if isDragging {
            guard movedFinger else { return }
            setReaderDirection(-panGestureRecognizer.velocity(in: self).y)
        }
        guard abs(delta) > 0.1, readerDirection != 0 else { return }
        let bottom = TranscriptScrollGeometry.bottom(contentHeight: contentSize.height, viewportHeight: bounds.height,
                                                       topInset: adjustedContentInset.top, bottomInset: adjustedContentInset.bottom)
        // Keep the gesture's direction through momentum/rubber-band rebound.
        // Neither a layout callback nor merely being near the bottom opts in.
        scrollState.readerScrolled(towardLatest: readerDirection > 0, atBottom: contentOffset.y >= bottom - 2)
        if restoringReadingAnchor, let anchor = readingAnchor {
            readingAnchor = TranscriptViewportAnchor(rowID: anchor.rowID, offset: anchor.offset - delta)
        } else { rememberReadingPosition() }
    }
    func endReaderScroll() {
        readerActive = false
        if !immediateAlignment { rememberReadingPosition() }
        scheduleAlignment()
        didChangeViewState?()
    }
    private func finishedScrollAnimation() {
        scrollAnimator = nil
        didChangeViewState?()
        scheduleAlignment()
        readyForUpdates?()
    }
    private func cancelScrollAnimation() {
        guard let animator = scrollAnimator else { return }
        // UIKit keeps the model bounds at the target during this short motion.
        // Rebase to the displayed position before handing control to a reader.
        let displayed = layer.presentation()?.bounds.origin ?? contentOffset
        animator.stopAnimation(true)
        scrollAnimator = nil
        correctingOffset = true
        setContentOffset(displayed, animated: false)
        correctingOffset = false
        readyForUpdates?()
    }
    @objc private func motionPolicyChanged() {
        if UIAccessibility.isReduceMotionEnabled {
            finishContentReveal()
            scheduleAlignment(immediate: true)
        }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            cancelScrollAnimation()
            finishContentReveal()
        } else { scheduleAlignment(immediate: true) }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if let thinkingView {
            if thinkingView.bounds.width != thinkingWidth {
                thinkingView.frame.size.width = thinkingWidth
            }
            // Dynamic Type can change while the same status remains on screen.
            let height = max(16, ceil(thinkingView.intrinsicContentSize.height))
            if thinkingView.bounds.height != height {
                thinkingView.frame.size.height = height
                scheduleAlignment()
            }
        }
        didLayoutRows?()
        let viewportChanged = previousSize != bounds.size || previousInsets != adjustedContentInset
        let contentChanged = abs(previousContentHeight - contentSize.height) > 0.5
        previousSize = bounds.size
        previousInsets = adjustedContentInset
        previousContentHeight = contentSize.height
        // Self-sizing can produce several layouts per snapshot. Never jump from
        // inside layout; consume the final geometry once on the main queue.
        if viewportChanged || contentChanged { scheduleAlignment(immediate: viewportChanged) }
    }
    func scheduleAlignment(immediate: Bool = false) {
        alignmentNeeded = true
        immediateAlignment = immediateAlignment || immediate || suppressOpeningAnimation
        guard !alignmentScheduled, !settling, !updatingContent, !animatingScroll || immediate else { return }
        alignmentScheduled = true
        DispatchQueue.main.async { [weak self] in self?.alignViewport() }
    }
    private func alignViewport() {
        alignmentScheduled = false
        guard earlierHistoryTask == nil,
              alignmentNeeded, contentReady, !updatingContent,
              restoringReadingAnchor || (!isTracking && !isDragging && !isDecelerating),
              window != nil, bounds.height > 0 else { return }
        settling = true
        defer {
            settling = false
            if alignmentNeeded { scheduleAlignment() }
        }
        if !hasPresentedContent { prepareInitialRows?() }
        layoutIfNeeded()
        updateResponseReservation()
        layoutIfNeeded()
        if immediateAlignment || reduceMotion { cancelScrollAnimation() }
        guard !animatingScroll else { return }
        alignmentNeeded = false
        guard let y = resolvedOffset() else { return }
        let animate = hasPresentedContent && !suppressOpeningAnimation
            && TranscriptScrollGeometry.shouldAnimate(initial: false, geometryChanged: immediateAlignment,
                                                       reduceMotion: reduceMotion)
            && scrollState.intent != .reading && abs(contentOffset.y - y) > 0.5
        immediateAlignment = false
        restoringReadingAnchor = false
        correctingOffset = true
        let destination = CGPoint(x: contentOffset.x, y: y)
        if animate {
            let animator = UIViewPropertyAnimator(duration: 0.2, curve: .easeOut) { [weak self] in
                self?.setContentOffset(destination, animated: false)
            }
            animator.addCompletion { [weak self] _ in self?.finishedScrollAnimation() }
            scrollAnimator = animator
            animator.startAnimation()
        } else {
            UIView.performWithoutAnimation {
                setContentOffset(destination, animated: false)
                layoutIfNeeded()
            }
        }
        lastReaderOffset = contentOffset.y
        correctingOffset = false
        if !animate {
            // Self-sizing may refine the target during the synchronous layout.
            // Reveal only the positioned content, never a visible initial travel.
            if let refined = resolvedOffset(), abs(contentOffset.y - refined) > 0.5 {
                scheduleAlignment(immediate: true)
                return
            }
            revealContent()
            didChangeViewState?()
        }
    }
    private func revealContent() {
        // Fade only the first positioned transcript, not later streaming,
        // keyboard or disclosure layouts. Content offsets stay non-animated.
        guard !hasPresentedContent else { return }
        hasPresentedContent = true
        guard !reduceMotion else {
            UIView.performWithoutAnimation { alpha = 1 }
            return
        }
        let animator = UIViewPropertyAnimator(duration: 0.2, curve: .easeOut) { [weak self] in
            self?.alpha = 1
        }
        animator.addCompletion { [weak self] _ in self?.revealAnimator = nil }
        revealAnimator = animator
        animator.startAnimation()
    }
    private func finishContentReveal() {
        revealAnimator?.stopAnimation(true)
        revealAnimator = nil
        if hasPresentedContent { UIView.performWithoutAnimation { alpha = 1 } }
    }
    private func resolvedOffset() -> CGFloat? {
        let maximum = TranscriptScrollGeometry.bottom(contentHeight: contentSize.height, viewportHeight: bounds.height,
                                                       topInset: adjustedContentInset.top, bottomInset: adjustedContentInset.bottom)
        let target: CGFloat
        switch scrollState.intent {
        case .latest: target = maximum
        case .turn(let id):
            guard let top = turnTop?(id) else { return nil }
            target = TranscriptScrollGeometry.turnOffset(rowTop: top, topInset: adjustedContentInset.top)
        case .reading:
            guard let anchor = readingAnchor, let top = rowTop?(anchor.rowID) else { return nil }
            target = top - adjustedContentInset.top - anchor.offset
        }
        return min(maximum, max(-adjustedContentInset.top, target))
    }
    private func updateResponseReservation() {
        let oldHeight = tableFooterView?.frame.height ?? 0
        let height: CGFloat
        if let id = scrollState.reservedTurnID, let top = turnTop?(id) {
            height = max(thinkingHeight, TranscriptScrollGeometry.reservation(
                turnOffset: TranscriptScrollGeometry.turnOffset(rowTop: top, topInset: adjustedContentInset.top),
                naturalHeight: contentSize.height - oldHeight, viewportHeight: bounds.height, bottomInset: adjustedContentInset.bottom))
        } else { height = thinkingHeight }
        guard abs(height - oldHeight) > 0.5 else { return }
        let footer = tableFooterView ?? UIView()
        footer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        tableFooterView = footer
    }
}

private enum TranscriptMarkdownImages {
    static func aspectRatios(in snapshot: RemoteJSON) -> [UUID: CGFloat] {
        var ratios: [UUID: CGFloat] = [:]
        func add(_ image: RemoteJSON) {
            guard let image = RemoteTranscriptRow.ManagedImage(image), let ratio = image.aspectRatio else { return }
            ratios[image.id] = ratio
        }
        for message in snapshot["messages"].array {
            switch message["role"].string {
            case "user": message["images"].array.forEach(add)
            case "tool":
                let details = message["details"]
                if ["image", "shown_image"].contains(details["type"].string) { add(details["image"]) }
            default: break
            }
        }
        return ratios
    }

    static func assetIDs(in blocks: [MarkdownBlock]) -> Set<UUID> {
        var ids: Set<UUID> = []
        func visit(_ block: MarkdownBlock) {
            for reference in block.imageReferences {
                if case .asset(let id) = reference.source { ids.insert(id) }
            }
            block.children.forEach(visit)
        }
        blocks.forEach(visit)
        return ids
    }
}

/// Shared by sent transcript bubbles and the separate composer queue.
enum TranscriptMessageStyle {
    static let rowInset: CGFloat = 16
    static let fontStyle: UIFont.TextStyle = .body
    static let outgoingInsets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)

    static func contentWidth(in rowWidth: CGFloat) -> CGFloat { max(100, rowWidth - 2 * rowInset) }
    static func outgoingWidth(in contentWidth: CGFloat) -> CGFloat { contentWidth * 0.85 }

    static func plainText(_ message: RemoteJSON, showsImages: Bool = false) -> String {
        var lines = [message["text"].string ?? ""].filter { !$0.isEmpty }
        lines += message["files"].array.compactMap { $0["name"].string }.map { "📎 \($0)" }
        lines += message["attachmentLabels"].array.compactMap(\.string).map { "📎 \($0)" }
        if !showsImages, !message["images"].array.isEmpty { lines.append("[Image attachment]") }
        return lines.joined(separator: "\n")
    }

    @MainActor static func configure(_ text: UITextView) {
        text.isEditable = false; text.isSelectable = true; text.isScrollEnabled = false
        text.adjustsFontForContentSizeCategory = true
        text.textContainer.lineFragmentPadding = 0
        text.dataDetectorTypes = []
    }

    @MainActor static func roundBubble(_ view: UIView) {
        view.layer.cornerRadius = 10
        view.layer.cornerCurve = .continuous
    }
}

/// A small, neutral dismiss glyph inside a full-size touch target.
struct ComposerRemoveLabel: View {
    static let hitSize: CGFloat = 44

    var body: some View {
        Image(systemName: "xmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(width: Self.hitSize, height: Self.hitSize)
            .contentShape(Rectangle())
    }
}

struct QueuedMessageBubbles: View {
    let messages: [RemoteJSON]
    let localPreview: (String, UUID) -> Data?
    let canCancel: (String) -> Bool
    let cancel: (String) -> Void

    var body: some View {
        // Size the column once. The text view then measures at the actual bubble
        // width, rather than taking 85% again when SwiftUI places it inside the frame.
        bubbles.containerRelativeFrame(.horizontal) { width, _ in
            TranscriptMessageStyle.outgoingWidth(in: TranscriptMessageStyle.contentWidth(in: width))
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private struct Row: Identifiable {
        let id: String
        let message: RemoteJSON
    }

    private var bubbles: some View {
        let rows = messages.compactMap { message in message["id"].string.map { Row(id: $0, message: message) } }
        return VStack(spacing: 8) {
            ForEach(rows) { row in
                let shape = RoundedRectangle(cornerRadius: 10)
                let images = row.message["images"].array
                let previews = images.compactMap { value -> (thumbnail: UIImage, name: String)? in
                    guard let image = RemoteTranscriptRow.ManagedImage(value),
                          let bytes = localPreview(row.id, image.id), let thumbnail = UIImage(data: bytes) else { return nil }
                    return (thumbnail, image.name ?? "Image")
                }
                let text = TranscriptMessageStyle.plainText(row.message, showsImages: previews.count == images.count)
                VStack(alignment: .leading, spacing: 0) {
                    if !previews.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 6) {
                                ForEach(previews.indices, id: \.self) { index in
                                    let preview = previews[index]
                                    Image(uiImage: preview.thumbnail).resizable().scaledToFill()
                                        .frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 5))
                                        .accessibilityLabel(Text(verbatim: preview.name))
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                        .padding(.leading, TranscriptMessageStyle.outgoingInsets.left)
                        .padding(.trailing, ComposerRemoveLabel.hitSize)
                        .padding(.vertical, 8)
                    }
                    if !text.isEmpty || previews.isEmpty {
                        QueuedMessageText(message: row.message, rowID: row.id, content: text, cancelWidth: ComposerRemoveLabel.hitSize)
                    }
                }
                    .frame(minHeight: ComposerRemoveLabel.hitSize, alignment: .leading)
                    .background {
                        shape.fill(Color(uiColor: .systemBackground))
                            .overlay { shape.fill(ToolCardAppearance.fill) }
                            .overlay { shape.strokeBorder(Color(uiColor: .separator)) }
                    }
                    .overlay(alignment: .topTrailing) {
                        cancelButton(for: row.id, isEnabled: canCancel(row.id))
                    }
            }
        }
    }

    private func cancelButton(for rowID: String, isEnabled: Bool) -> some View {
        Button(role: .destructive) { cancel(rowID) } label: {
            ComposerRemoveLabel()
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel("Cancel Queued Message")
        .accessibilityIdentifier("cancel-queued-message-\(rowID)")
    }
}

private struct QueuedMessageText: UIViewRepresentable {
    let message: RemoteJSON
    let rowID: String
    let content: String
    let cancelWidth: CGFloat

    func makeUIView(context: Context) -> MessagePasteTextView {
        let text = MessagePasteTextView()
        TranscriptMessageStyle.configure(text)
        text.backgroundColor = .clear
        text.configurePasteRendering()
        text.tintColor = AppColors.nativeBlue
        TranscriptMessageStyle.roundBubble(text)
        text.accessibilityHint = "Queued message"
        return text
    }

    func updateUIView(_ view: MessagePasteTextView, context: Context) {
        var insets = TranscriptMessageStyle.outgoingInsets
        if context.environment.layoutDirection == .rightToLeft {
            insets.left = cancelWidth
        } else {
            insets.right = cancelWidth
        }
        if view.textContainerInset != insets { view.textContainerInset = insets }
        let pastes = MessagePasteRun.resolve(message["pasteRanges"], in: message["text"].string ?? "")
        view.update(source: content, pastes: pastes, surface: .neutral)
        view.accessibilityIdentifier = "queued-message-\(rowID)"
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MessagePasteTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: height)
    }
}

private typealias BindImage = (TranscriptImageTile, MarkdownImageSource, String, CGFloat?) -> Void

/// Outgoing attachments form a column inside the bubble. Publications keep Markdown's wrapping layout.
@MainActor private final class ManagedImageGroup: UIView {
    private var tiles: [TranscriptImageTile] = []
    private var outgoing = false
    private var layoutWidth: CGFloat = 0
    private var measuredSize = CGSize.zero

    func reset() {
        tiles.forEach { $0.reset(); $0.removeFromSuperview() }
        tiles.removeAll(); isHidden = true; measure()
    }

    func update(_ images: [RemoteTranscriptRow.ManagedImage], outgoing: Bool, width: CGFloat, bind: BindImage) {
        while tiles.count > images.count {
            let tile = tiles.removeLast()
            tile.reset()
            tile.removeFromSuperview()
        }
        while tiles.count < images.count {
            let tile = TranscriptImageTile()
            tiles.append(tile); addSubview(tile)
        }
        isHidden = images.isEmpty
        self.outgoing = outgoing
        layoutWidth = width
        for (tile, image) in zip(tiles, images) {
            bind(tile, .asset(image.id), image.name ?? "Image", image.aspectRatio)
            tile.onAspectRatioChange = { [weak self] in self?.measure() }
        }
        measure()
    }

    func setLayoutWidth(_ width: CGFloat) {
        guard width != layoutWidth else { return }
        layoutWidth = width; measure()
    }

    private func measure() {
        let size: CGSize
        if outgoing {
            // Bound tall screenshots without reducing the deferred download target below 44 pt.
            let maxHeight: CGFloat = 144
            var column = CGSize.zero
            for tile in tiles {
                let ratio = tile.aspectRatio
                let width = min(layoutWidth, max(44, maxHeight * ratio))
                let height = min(maxHeight, max(44, width / ratio))
                if column.height > 0 { column.height += MarkdownImageLayout.spacing }
                tile.frame = CGRect(x: 0, y: column.height, width: width, height: height)
                column.width = max(column.width, width); column.height += height
            }
            size = column
        } else {
            let layout = MarkdownImageLayout.layout(aspectRatios: tiles.map { $0.aspectRatio }, availableWidth: layoutWidth)
            for (tile, frame) in zip(tiles, layout.frames) { tile.frame = frame }
            size = CGSize(width: UIView.noIntrinsicMetric, height: layout.height)
        }
        if measuredSize != size { measuredSize = size; invalidateIntrinsicContentSize() }
    }
    override var intrinsicContentSize: CGSize { measuredSize }
}

@MainActor private final class MessageCell: UITableViewCell {
    static let verticalContentInset: CGFloat = 10
    private let text = MessagePasteTextView()
    private let markdownBody = UIKitMarkdownView()
    private let body = UIStackView()
    private let attachments = ManagedImageGroup()
    private var bodyWidth: NSLayoutConstraint!
    private var attachmentWidth: CGFloat { bodyWidth.constant - body.layoutMargins.left - body.layoutMargins.right }
    private var sourceText: String?
    private var pasteRuns: [MessagePasteRun] = []
    private var markdown = false
    private var isUser = false
    private var blocks: [MarkdownBlock] = []
    private var imageIDs: Set<UUID> = []
    private var imageAspectRatios: [UUID: CGFloat] = [:]
    private var renderedWidth: CGFloat = 0
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        TranscriptMessageStyle.configure(text)
        text.backgroundColor = .clear
        text.configurePasteRendering()
        text.textContainerInset = .zero
        text.translatesAutoresizingMaskIntoConstraints = false
        body.axis = .vertical
        TranscriptMessageStyle.roundBubble(body)
        body.insetsLayoutMarginsFromSafeArea = false
        body.translatesAutoresizingMaskIntoConstraints = false
        body.addArrangedSubview(text); body.addArrangedSubview(markdownBody)
        body.spacing = MarkdownImageLayout.spacing
        body.addArrangedSubview(attachments)
        contentView.addSubview(body)
        bodyWidth = body.widthAnchor.constraint(equalToConstant: 100)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: TranscriptMessageStyle.rowInset),
            body.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -TranscriptMessageStyle.rowInset),
            body.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Self.verticalContentInset),
            body.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Self.verticalContentInset),
            bodyWidth
        ])
    }
    required init?(coder: NSCoder) { fatalError("Use init(style:reuseIdentifier:)") }
    override func prepareForReuse() {
        super.prepareForReuse()
        sourceText = nil; pasteRuns = []; blocks = []; imageIDs = []; imageAspectRatios = [:]
        text.resetPasteRendering()
        attachments.reset()
        markdownBody.reset()
    }
    func resetImages() {
        markdownBody.configureImages(nil)
        attachments.reset()
    }
    override func layoutSubviews() {
        let width = TranscriptMessageStyle.contentWidth(in: contentView.bounds.width)
        if sourceText != nil, abs(width - renderedWidth) > 1 {
            renderedWidth = width
            bodyWidth.constant = isUser ? TranscriptMessageStyle.outgoingWidth(in: width) : width
            attachments.setLayoutWidth(attachmentWidth)
            if markdown { markdownBody.setLayoutWidth(width) }
        }
        super.layoutSubviews()
    }
    func configure(_ message: RemoteJSON, images: [RemoteTranscriptRow.ManagedImage], width: CGFloat,
                   imageAspectRatios: [UUID: CGFloat], bind: @escaping BindImage) {
        let content = TranscriptMessageStyle.plainText(message, showsImages: !images.isEmpty)
        let useMarkdown = message["role"].string == "assistant"
        let user = message["role"].string == "user"
        let pastes = user ? MessagePasteRun.resolve(message["pasteRanges"], in: message["text"].string ?? "") : []
        let contentChanged = sourceText?.utf8.elementsEqual(content.utf8) != true || pasteRuns != pastes || markdown != useMarkdown || isUser != user
        if contentChanged {
            sourceText = content; pasteRuns = pastes; markdown = useMarkdown; isUser = user
            blocks = useMarkdown ? MarkdownDocument.parse(content) : []
            imageIDs = TranscriptMarkdownImages.assetIDs(in: blocks)
            markdownBody.isHidden = !useMarkdown
            if !useMarkdown { markdownBody.reset() }
            body.backgroundColor = user ? AppColors.nativeBlue : .clear
            body.isLayoutMarginsRelativeArrangement = user
            body.layoutMargins = user ? TranscriptMessageStyle.outgoingInsets : .zero
            text.tintColor = user ? .white : AppColors.nativeBlue
        }
        text.isHidden = useMarkdown || (content.isEmpty && !images.isEmpty)
        bodyWidth.constant = user ? TranscriptMessageStyle.outgoingWidth(in: width) : width
        // Without a caption the widest tile, plus the bubble margins, determines the width.
        bodyWidth.isActive = !(user && text.isHidden)
        attachments.update(images, outgoing: user, width: attachmentWidth, bind: bind)
        var ratios: [UUID: CGFloat] = [:]
        for id in imageIDs { ratios[id] = imageAspectRatios[id] }
        if useMarkdown {
            markdownBody.configureImages { [ratios] tile, reference in
                let ratio: CGFloat? = if case .asset(let id) = reference.source { ratios[id] } else { nil }
                let alt = reference.alt.trimmingCharacters(in: .whitespacesAndNewlines)
                bind(tile, reference.source, alt.isEmpty ? "Image" : alt, ratio)
            }
        }
        guard contentChanged || self.imageAspectRatios != ratios else { return }
        self.imageAspectRatios = ratios
        render(width: width)
    }
    private func render(width: CGFloat) {
        guard let sourceText else { return }
        renderedWidth = width
        if markdown {
            markdownBody.update(blocks, source: sourceText, width: renderedWidth, imageAspectRatios: imageAspectRatios)
        } else {
            text.update(source: sourceText, pastes: pasteRuns, surface: isUser ? .sent : .neutral)
        }
    }
}
