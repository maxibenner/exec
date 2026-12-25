import AppKit
import SwiftUI

@MainActor struct SettingsWindowLayoutTests {
    func nativeHeaderKeepsSidebarVisibleAcrossSections() async throws {
        _ = NSApplication.shared
        let suite = "exec-settings-layout-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        let store = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: FakeAgentTransport())),
                                preferences: preferences)
        let root = SettingsView(store: store, canCheckForUpdates: false, checkForUpdates: {})
            .defaultAppStorage(preferences)
            .tint(.orange)
            .accentColor(.orange)
        let expectedAccent = NSColor(Color.orange).usingColorSpace(.sRGB)!
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.title = "Exec Settings"
        window.setContentSize(CGSize(width: 800, height: 560))
        defer {
            window.orderOut(nil)
            window.contentViewController = nil
            window.close()
            store.closePresentations()
            preferences.removePersistentDomain(forName: suite)
        }

        func select(_ section: ChatLibrary.SettingsTab) async throws {
            store.settingsTab = section
            for _ in 0..<20 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        var mountedIcons: [SettingsSidebarImageView]?
        // Providers uses a padded stack rather than a grouped Form; both must
        // retain the same compact native header when switching sections.
        for section: ChatLibrary.SettingsTab in [.modelsAndTools, .appearance, .tools, .systemPrompt, .accounts] {
            try await select(section)
            guard let content = window.contentView,
                  let split = findSplit(in: content),
                  let sidebar = split.splitViewItems.first(where: { $0.behavior == .sidebar }),
                  let detail = split.splitViewItems.last,
                  let toolbar = window.toolbar else {
                throw CheckFailure(description: "Settings must have a native split view and toolbar")
            }
            let icons = findIcons(in: sidebar.viewController.view)
            try expect(icons.count == ChatLibrary.SettingsTab.allCases.count)
            try expect(icons.allSatisfy { icon in
                guard let actual = icon.accent.usingColorSpace(.sRGB) else { return false }
                return abs(actual.redComponent - expectedAccent.redComponent) < 0.0001 &&
                    abs(actual.greenComponent - expectedAccent.greenComponent) < 0.0001 &&
                    abs(actual.blueComponent - expectedAccent.blueComponent) < 0.0001
            })
            try expect(icons.allSatisfy { $0.image != nil && !$0.allowsVibrancy && $0.bounds.width > 0 && $0.bounds.height > 0 })
            if let mountedIcons {
                try expect(zip(mountedIcons, icons).allSatisfy { $0 === $1 })
            } else {
                mountedIcons = icons
            }
            try expect(window.titleVisibility == .hidden && window.toolbarStyle == .unifiedCompact)
            try expect(!sidebar.canCollapse && !sidebar.isCollapsed)
            try expect(!toolbar.items.contains { $0.itemIdentifier == .toggleSidebar })
            let sidebarTop = sidebar.viewController.view.convert(sidebar.viewController.view.bounds, to: nil).maxY
            let detailTop = detail.viewController.view.convert(detail.viewController.view.bounds, to: nil).maxY
            try expect(abs(sidebarTop - detailTop) < 1)
            // No custom toolbar view may recreate a section-title button.
            try expect(toolbar.items.allSatisfy { $0 is NSTrackingSeparatorToolbarItem || $0.view == nil })
            guard let detailContent = find(SettingsWindowConfiguration.ConfigurationView.self, in: detail.viewController.view) else {
                throw CheckFailure(description: "Missing settings content")
            }
            let contentTop = detailContent.convert(detailContent.bounds, to: nil).maxY
            try expect(abs(contentTop - detailTop) < 1)
        }

        // The QR presenter and grouped form both reach the window top, not just the toolbar's lower edge.
        try await select(.remoteAccess)
        guard let content = window.contentView,
              let pane = find(SettingsWindowConfiguration.ConfigurationView.self, in: content),
              let form = find(RelayFocusDismissal.FocusView.self, in: content)?.enclosingScrollView else {
            throw CheckFailure(description: "Missing Remote Access pane or form")
        }
        let windowTop = content.convert(content.bounds, to: nil).maxY
        try expect(abs(pane.convert(pane.bounds, to: nil).maxY - windowTop) < 1)
        try expect(abs(form.convert(form.bounds, to: nil).maxY - windowTop) < 1)
    }

    func systemPromptSavesOnlyOnClickAndKeepsItsViewport() async throws {
        let saved = "First line of the prompt.\n" + String(repeating: "Another line.\n", count: 40)
        let transport = CatalogRecoveryTransport()
        await transport.setRemotePrompt(saved)
        try await transport.notifications.responses.reply("/v1/conversations", .array([]))
        let suite = "exec-system-prompt-settings-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        let store = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: transport)), preferences: preferences)
        try await store.refreshSharedState()
        store.settingsTab = .systemPrompt
        let root = SettingsView(store: store, canCheckForUpdates: false, checkForUpdates: {})
            .defaultAppStorage(preferences)
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.setContentSize(NSSize(width: 800, height: 560))
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        defer {
            window.close()
            store.closePresentations()
            preferences.removePersistentDomain(forName: suite)
        }

        func settle() async throws {
            for _ in 0..<3 {
                try await Task.sleep(for: .milliseconds(40))
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }
        try await settle()
        guard let content = window.contentView, let editor = find(NSTextView.self, in: content),
              let scroll = editor.enclosingScrollView else {
            throw CheckFailure(description: "Missing System Prompt editor")
        }
        try expect(scroll.enclosingScrollView == nil && editor.string == saved)
        let viewport = scroll.convert(scroll.bounds, to: nil)
        let clip = scroll.contentView.bounds
        let textOrigin = editor.textContainerOrigin
        func clickSave() async throws {
            // Below the editor's 10-point inset and 8-point footer gap.
            let point = NSPoint(x: viewport.maxX - 16, y: viewport.minY - 30)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
                NSApp.postEvent(event, atStart: false)
            }
            try await settle()
        }
        try await clickSave()
        try expect(window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        let sessionPrompt = store.current.systemPrompt
        // Ordinary mid-line typing, then enough text to wrap, without entering a newline.
        for insertion in ["new ", String(repeating: "more text ", count: 12)] {
            editor.insertText(insertion, replacementRange: NSRange(location: NSNotFound, length: 0))
            let selection = editor.selectedRange()
            try expect(scroll.contentView.bounds == clip)
            try await settle()
            try expect(scroll.contentView.bounds == clip && scroll.convert(scroll.bounds, to: nil) == viewport)
            try expect(editor.textContainerOrigin == textOrigin && editor.selectedRange() == selection)
        }
        let draft = "Firstnew " + String(repeating: "more text ", count: 12) + saved.dropFirst(5)
        let beforeSave = await transport.patches
        try expect(editor.string == draft && store.systemPrompt == saved && store.current.systemPrompt == sessionPrompt)
        try expect(beforeSave.isEmpty)

        await transport.holdNextWrite()
        try await clickSave()
        try await SessionLifecycleTests.wait("Save button submits the prompt") { await transport.waiting }
        let promptWhileSaving = store.systemPrompt
        await transport.finish()
        try await SessionLifecycleTests.wait("prompt save is acknowledged") { !store.savingSystemPrompt }
        try expect(promptWhileSaving == saved && store.systemPrompt == draft && store.current.systemPrompt == draft)
        try await settle()
        try expect(editor.string == draft)
        try await clickSave()
        let patches = await transport.patches
        try expect(patches == [.object(["settings": .object(["systemPrompt": .string(draft)])])])
    }

    private func findIcons(in view: NSView) -> [SettingsSidebarImageView] {
        if let icon = view as? SettingsSidebarImageView { return [icon] }
        return view.subviews.flatMap { findIcons(in: $0) }
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = find(type, in: child) { return match }
        }
        return nil
    }

    private func findSplit(in view: NSView) -> NSSplitViewController? {
        if let split = view as? NSSplitView, let controller = split.delegate as? NSSplitViewController,
           controller.splitViewItems.contains(where: { $0.behavior == .sidebar }) {
            return controller
        }
        for child in view.subviews {
            if let split = findSplit(in: child) { return split }
        }
        return nil
    }
}
