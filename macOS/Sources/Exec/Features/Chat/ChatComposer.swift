import ExecTranscript
import SwiftUI
import UniformTypeIdentifiers

struct ChatComposer: View {
    @Environment(\.compactTranscript) private var compact
    @Bindable var store: ChatPanel
    @Environment(SessionWindows.self) private var windows: SessionWindows?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.isEnabled) private var isEnabled
    @Binding var focused: Bool
    var focusRequest: Int? = nil
    var editingState: ComposerEditingState?
    var onInputHeightChange: (CGFloat) -> Void = { _ in }
    @State private var inputHeight: CGFloat = 0
    @State private var attachmentDropTargeted = false
    @State private var dismissedDraft: ComposerDraft?
    @State private var footerPage: ComposerCommand.Page?
    @State private var highlight: Highlight?

    private struct Highlight {
        let id: String
        let reveal: Bool
    }

    private struct Choice: Identifiable {
        let id: String
        let title: String
        var detail = ""
        var selected = false
        var enabled = true
    }

    private var command: ComposerCommand? { store.composerDraft.command }
    private var paletteVisible: Bool {
        store.canNavigate && focused && (footerPage != nil || (command != nil && dismissedDraft != store.composerDraft))
    }
    private var page: ComposerCommand.Page? {
        footerPage ?? command?.page.flatMap { $0.hasOptions ? $0 : nil }
    }
    private var query: String {
        if footerPage != nil { return "" }
        if let action = command?.page, !action.hasOptions { return action.commandName }
        return command?.query ?? ""
    }
    private var modelName: String {
        store.modelPickerPrompt ?? store.models.first { $0.id == store.selectedModel }?.name ?? ""
    }
    private var efforts: [ChatEffort] { store.current.model?.efforts ?? [] }
    private var activeEffort: ChatEffort? {
        let id = store.selectedEffort ?? store.current.model?.defaultEffort
        return efforts.first { $0.id == id }
    }
    private var canSelectModel: Bool {
        store.canNavigate && store.current.canRequestCommands && store.library.hasConnectedProvider && !store.models.isEmpty
    }
    private var canSelectEffort: Bool {
        store.canNavigate && store.current.canRequestCommands && !efforts.isEmpty
    }
    private var choices: [Choice] {
        let items: [Choice]
        switch page {
        case nil:
            items = [Choice(id: "model", title: "model", detail: modelName, enabled: canSelectModel),
                     Choice(id: "effort", title: "reasoning", detail: activeEffort?.name ?? "", enabled: canSelectEffort),
                     Choice(id: "compact", title: "compact", enabled: store.canCompact),
                     Choice(id: "fork", title: "fork", enabled: store.library.canRequestFork(store.current)),
                     Choice(id: "clear", title: "clear", detail: "Clear history and context", enabled: store.canClear),
                     Choice(id: "workspace", title: "workspace", detail: "Choose workspace folder", enabled: store.canChooseWorkspace),
                     Choice(id: "finder", title: "finder", detail: "Open workspace in Finder", enabled: store.workspace != nil),
                     Choice(id: "terminal", title: "terminal", detail: "Open workspace in Terminal", enabled: store.workspace != nil)]
        case .model:
            let groups = store.library.modelGroups
            let providerNames = groups.count > 1 ? Dictionary(uniqueKeysWithValues: groups.flatMap { group in
                group.models.map { ($0.id, group.name) }
            }) : [:]
            items = store.models.map {
                Choice(id: $0.id, title: $0.name, detail: providerNames[$0.id] ?? "",
                       selected: $0.id == store.selectedModel, enabled: canSelectModel)
            }
        case .effort:
            let activeID = activeEffort?.id
            items = efforts.map {
                Choice(id: $0.id, title: $0.name, selected: $0.id == activeID, enabled: canSelectEffort)
            }
        case .compact, .fork, .clear, .workspace, .finder, .terminal:
            items = [] // Actions stay in the root command list.
        }
        return items.filter {
            if page == nil { return ComposerCommand.Page(rawValue: $0.id)?.matches(query) == true }
            return query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
                || (page == .model && $0.detail.localizedCaseInsensitiveContains(query))
        }
    }

    static let topInset: CGFloat = 12
    static let bottomInset: CGFloat = 20

    var body: some View {
        let topInset = Self.topInset
        let margin = compact ? TranscriptColumn.compactInset : TranscriptColumn.horizontalInset
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                input
                    .anchorPreference(key: TranscriptCursorOverlayBounds.self, value: .bounds) { [$0] }
                    .frame(maxWidth: 820)
                    .padding(.horizontal, margin).padding(.top, topInset)
                    .frame(maxWidth: .infinity)
                Color.clear.frame(height: Self.bottomInset).allowsHitTesting(false)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                inputHeight = height
                onInputHeightChange(height)
            }
            // Reserve real hit-test bounds above the editor. An overflowing
            // overlay would draw here but give its clicks to the native transcript.
            if paletteVisible, inputHeight > topInset {
                palette
                    .anchorPreference(key: TranscriptCursorOverlayBounds.self, value: .bounds) { [$0] }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 820)
                    .padding(.horizontal, margin)
                    .padding(.bottom, inputHeight - topInset + 8)
            }
        }
        .frame(maxWidth: .infinity)
        .background {
            // Retain the window-wide cancellation shortcut without visible progress UI.
            if store.isWorking {
                Button("Stop", action: store.stop)
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(store.current.isStopping)
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: store.composerDraft) { _, _ in
            footerPage = nil
            highlight = nil
            dismissedDraft = nil
        }
        .onChange(of: focused) { _, focused in
            if !focused { footerPage = nil; highlight = nil }
        }
        .onChange(of: ObjectIdentifier(store.current)) { _, _ in close() }
        .onChange(of: store.canNavigate) { _, allowed in if !allowed { close() } }
        .onKeyPress(.upArrow) { move(-1) }
        .onKeyPress(.downArrow) { move(1) }
        .onExitCommand {
            guard isEnabled else { return }
            if paletteVisible { close(); focused = true }
            else if store.isWorking { store.stop() }
        }
    }

    private var input: some View {
        let inset: CGFloat = 12
        let footerTopPadding: CGFloat = 3
        // Move a little of the existing gap into the footer's hit area without moving the labels.
        return VStack(alignment: .leading, spacing: 10 - footerTopPadding) {
            inputFields(inset: inset).padding(.top, inset)
            footerControls
                .padding([.horizontal, .bottom], inset)
                .padding(.top, footerTopPadding)
                .frame(maxWidth: .infinity)
                .background {
                    // Own passive footer clicks above the full-size composer backdrop.
                    Color.clear.contentShape(Rectangle()).onTapGesture {}
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
                .modifier(ComposerSurfaceCursor(style: .arrow))
                .anchorPreference(key: ComposerControlBounds.self, value: .bounds) { [$0] }
        }
        .clipShape(composerShape)
        .background {
            composerBackground.contentShape(composerShape).onTapGesture {
                guard store.canEditDraft else { return }
                focused = true
            }
            .modifier(ComposerSurfaceCursor(style: .text))
        }
        .overlayPreferenceValue(ComposerControlBounds.self) { anchors in
            if #unavailable(macOS 15.0) {
                GeometryReader { geometry in ComposerCursor(exclusions: anchors.map { geometry[$0] }) }
            }
        }
        .overlay {
            composerShape
                .strokeBorder(attachmentDropTargeted || focused ? AppColors.systemAccent : Color.clear, lineWidth: attachmentDropTargeted ? 4 : 1)
                .allowsHitTesting(false)
                .animation(.easeOut(duration: 0.18), value: focused)
        }
        .overlay {
            // Keep file/image drops above the native text field so its default
            // drop handling cannot insert a file path into the draft. Leave the
            // clear layer without a contentShape so clicks and selection pass through.
            Color.clear
                .onDrop(of: [UTType.fileURL.identifier, UTType.image.identifier], isTargeted: $attachmentDropTargeted) { providers in
                    guard store.canNavigate else { return false }
                    let destination = store.current
                    return destination.importAttachments { try await AttachmentDrop.load(providers, existingImages: destination.draftImages.count) } != nil
                }
                .accessibilityHidden(true)
        }
    }

    private func inputFields(inset: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Inset the scroll content, not the viewport, so overflow reaches the composer border.
            if !store.current.draftImages.isEmpty {
                AttachmentStrip(images: store.current.draftImages) { id in
                    store.current.draftImages.removeAll { $0.id == id }
                }
                .contentMargins(.horizontal, inset, for: .scrollContent)
                .disabled(!store.canNavigate)
                .anchorPreference(key: ComposerControlBounds.self, value: .bounds) { [$0] }
            }
            if !store.current.draftFiles.isEmpty {
                FileAttachmentStrip(files: store.current.draftFiles) { id in
                    store.current.draftFiles.removeAll { $0.id == id }
                }
                .contentMargins(.horizontal, inset, for: .scrollContent)
                .disabled(!store.canNavigate)
                .modifier(ComposerSurfaceCursor(style: .arrow))
                .anchorPreference(key: ComposerControlBounds.self, value: .bounds) { [$0] }
            }
            ComposerTextInput(draft: $store.composerDraft, focused: $focused,
                              session: ObjectIdentifier(store.current), request: focusRequest,
                              editingState: editingState, enabled: isEnabled && store.canEditDraft,
                              placeholder: store.isWorking ? "Message or / for commands, esc to cancel" : "Message or / for commands",
                              onSubmit: {
                                  if paletteVisible { chooseHighlighted() }
                                  else if command != nil { dismissedDraft = nil }
                                  else { store.send() }
                              }, onMove: { move($0) == .handled }, onEscape: {
                                  if paletteVisible { close(); focused = true }
                                  else if store.isWorking { store.stop() }
                              })
                .padding(.vertical, 8)
                .padding(.horizontal, inset)
        }
    }

    private var footerControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                modelControls
                usageControls
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) { modelControls }
                HStack(spacing: 6) { usageControls }
            }
            VStack(alignment: .leading, spacing: 4) {
                modelControls
                contextUsage
            }
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
        .font(.caption).foregroundStyle(.secondary)
        .lineLimit(1)
    }

    @ViewBuilder private var modelControls: some View {
        let prompt = store.modelPickerPrompt
        let needsProvider = !store.library.hasConnectedProvider
        footerButton(modelName, label: prompt ?? "Model: \(modelName)", enabled: needsProvider ? store.canNavigate : canSelectModel) {
            if needsProvider {
                store.library.settingsTab = .accounts
                openSettings()
            } else {
                open(.model)
            }
        }
        .foregroundStyle(prompt == nil ? Color.secondary : AppColors.unavailableRed)
        if prompt == nil && !efforts.isEmpty {
            let name = activeEffort?.name
            footerButton(name ?? "Reasoning", label: name.map { "Reasoning: \($0)" } ?? "Reasoning", enabled: canSelectEffort) {
                open(.effort)
            }
        }
    }

    @ViewBuilder private var usageControls: some View {
        Spacer(minLength: 8)
        contextUsage
    }

    private func footerButton(_ title: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).contentShape(Rectangle()) }
            .focusEffectDisabled()
            .focusable(false)
            .disabled(!enabled)
            .accessibilityLabel(label)
    }

    private var composerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
    }

    @ViewBuilder private var composerBackground: some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular.interactive(), in: composerShape)
        } else {
            composerShape.fill(.regularMaterial)
        }
    }

    private var contextUsage: some View {
        let percent = store.current.contextUsage?.percent
        let label = percent.map { "\($0)% of context used" } ?? "Context usage has not been reported yet."
        let radius: CGFloat = 7
        let center = CGPoint(x: radius, y: radius)
        return Circle()
            .fill(Color.secondary.opacity(0.18))
            .overlay {
                if let percent, percent > 0 {
                    Path { path in
                        path.move(to: center)
                        path.addArc(center: center, radius: radius, startAngle: .degrees(-90),
                                    endAngle: .degrees(Double(percent) * 3.6 - 90), clockwise: false)
                        path.closeSubpath()
                    }
                    .fill(Color.secondary)
                }
            }
            .overlay { Circle().strokeBorder(Color.secondary, lineWidth: 1) }
            .frame(width: radius * 2, height: radius * 2)
            .contentShape(Rectangle())
            .help(label)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }

    private var palette: some View {
        let choices = self.choices
        let highlightedID = highlightedIndex(in: choices).map { choices[$0].id }
        // Pointer movement only selects rows already in view. Don't scroll on hover.
        let revealID = highlight?.reveal == false ? nil : highlightedID
        // A 6 pt inset plus the 6 pt row corners keeps the curves concentric.
        let inset: CGFloat = 6
        let shell = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let visibleRowLimit = 6
        let rows = VStack(spacing: 2) {
            ForEach(choices) { choice in
                Button { choose(choice) } label: {
                    HStack(spacing: 10) {
                        Text(page == nil ? "/" + choice.title : choice.title)
                        Spacer(minLength: 4)
                        Text(choice.detail).foregroundStyle(.secondary).lineLimit(1)
                        Group {
                            if page == nil, ComposerCommand.Page(rawValue: choice.id)?.hasOptions == true {
                                Image(systemName: "chevron.right")
                            } else if choice.selected {
                                Image(systemName: "checkmark")
                            } else { Color.clear }
                        }
                        .frame(width: 12)
                    }
                    .opacity(choice.enabled ? 1 : 0.5)
                    .padding(8).contentShape(Rectangle())
                    .background(choice.id == highlightedID ? Color.gray.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(ComposerButtonStyle())
                .focusEffectDisabled()
                .focusable(false)
                .disabled(!choice.enabled)
                .accessibilityAddTraits(choice.id == highlightedID ? .isSelected : [])
                .anchorPreference(key: PaletteRowBounds.self, value: .bounds) { [choice.id: $0] }
                .id(choice.id)
            }
        }
        return Group {
            if choices.count > visibleRowLimit {
                ScrollViewReader { proxy in
                    ScrollView { rows }
                        .frame(height: CGFloat(visibleRowLimit) * 34)
                        .onChange(of: revealID, initial: true) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                }
            } else {
                // Fit the actual row heights so the shell's vertical insets match.
                rows.frame(maxWidth: .infinity)
                    .frame(minHeight: choices.isEmpty ? 34 : nil)
            }
        }
        .padding(inset).font(.callout)
        .background {
            // Blank space and disabled choices belong to the menu, not the transcript.
            shell.fill(.background.secondary).contentShape(shell).onTapGesture {}
                .accessibilityHidden(true)
        }
        .contentShape(shell)
        .modifier(ComposerSurfaceCursor(style: .arrow))
        .backgroundPreferenceValue(PaletteRowBounds.self) { anchors in
            GeometryReader { geometry in
                let viewport = CGRect(origin: .zero, size: geometry.size).insetBy(dx: inset, dy: inset)
                ComposerPalettePointer(rows: anchors.mapValues { geometry[$0].intersection(viewport) },
                                       hover: hover, dismiss: close)
            }
        }
        .overlay { shell.strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .accessibilityLabel("Composer commands")
    }

    private func hover(_ id: String) {
        guard highlight?.id != id || highlight?.reveal != false else { return }
        highlight = Highlight(id: id, reveal: false)
    }

    private func highlightedIndex(in choices: [Choice]) -> Int? {
        choices.firstIndex { $0.id == highlight?.id } ?? choices.firstIndex(where: \.selected) ?? choices.indices.first
    }

    private func open(_ page: ComposerCommand.Page) {
        footerPage = page
        highlight = nil
        focused = true
    }

    private func close() {
        footerPage = nil
        dismissedDraft = store.composerDraft
        highlight = nil
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        guard paletteVisible else { return .ignored }
        let choices = self.choices
        if let index = highlightedIndex(in: choices) {
            let next = min(max(0, index + delta), choices.count - 1)
            highlight = Highlight(id: choices[next].id, reveal: true)
        }
        return .handled
    }

    private func chooseHighlighted() {
        let choices = self.choices
        if let index = highlightedIndex(in: choices) { choose(choices[index]) }
    }

    private func choose(_ choice: Choice) {
        guard store.canNavigate, choice.enabled else { return }
        guard let page else {
            guard let destination = ComposerCommand.Page(rawValue: choice.id) else { return }
            switch destination {
            case .compact:
                guard store.canCompact else { return }
                store.draft = ""
                close()
                store.compact()
            case .fork:
                guard store.library.canRequestFork(store.current) else { return }
                store.draft = ""
                if let windows { windows.forkConversation(store.current) }
                else { store.library.forkConversation(store.current) }
                close()
            case .clear:
                guard store.canClear else { return }
                store.clear()
                close()
            case .workspace:
                guard store.canChooseWorkspace else { return }
                store.draft = ""
                close()
                store.chooseWorkspace()
            case .finder:
                guard store.workspace != nil else { return }
                store.draft = ""
                close()
                store.openWorkspaceInFinder()
            case .terminal:
                guard store.workspace != nil else { return }
                store.draft = ""
                close()
                store.openWorkspaceInTerminal()
            case .model, .effort:
                store.draft = "/\(destination.commandName) "
                highlight = nil
            }
            focused = true
            return
        }
        switch page {
        case .model: store.selectedModel = choice.id
        case .effort: store.selectedEffort = choice.id
        case .compact, .fork, .clear, .workspace, .finder, .terminal: return
        }
        // A typed command is consumed; a picker opened from the footer isn't draft text.
        if footerPage == nil { store.draft = "" }
        close(); focused = true
    }
}

private struct PaletteRowBounds: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// Palette rows show state through their label or selection, not a press tint.
private struct ComposerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
