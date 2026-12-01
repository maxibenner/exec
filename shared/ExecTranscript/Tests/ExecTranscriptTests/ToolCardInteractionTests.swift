#if os(macOS)
import SwiftUI
import XCTest
@testable import ExecTranscript

final class ToolCardInteractionTests: XCTestCase {
    @Observable final class RowState { var expanded = true }

    @MainActor func testEditHeaderTogglesOnBothSidesWithoutTogglingFromFilename() throws {
        _ = NSApplication.shared
        NSApp.finishLaunching()
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhancedUI)
        NSApp.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhancedUI) }

        @Bindable var row = RowState()
        var opens = 0
        let edit = ToolPresentation(name: "edit_file", arguments: "{}",
                                    result: .init(text: "Edited", editPath: "Sources/Example.swift"))
        let card = ToolCard(presentation: edit, isExpanded: $row.expanded,
                            headerLink: .init(prefix: "Sources/", text: "Example.swift", color: .blue) { opens += 1 }) {
            Text("Diff")
        }
        let host = NSHostingView(rootView: card.frame(width: 500, height: 100, alignment: .top))
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil }
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        func frame(_ role: NSAccessibility.Role) throws -> CGRect {
            let children = (host.accessibilityChildren() ?? []).map { $0 as AnyObject }
            let control = try XCTUnwrap(children.first { $0.accessibilityRole?() == role })
            return host.convert(window.convertFromScreen(try XCTUnwrap(control.accessibilityFrame?())), from: nil)
        }
        func click(_ point: CGPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
            host.layoutSubtreeIfNeeded()
        }

        let file = try frame(.link)
        let trailing = CGPoint(x: host.bounds.maxX - 10, y: file.midY)
        XCTAssertTrue(try frame(.button).contains(trailing), "The trailing space belongs to the disclosure control")
        try click(trailing)
        XCTAssertFalse(row.expanded)
        try click(.init(x: file.midX, y: file.midY))
        XCTAssertEqual(opens, 1)
        XCTAssertFalse(row.expanded)
        try click(trailing)
        XCTAssertTrue(row.expanded)
        try click(.init(x: file.minX / 2, y: file.midY))
        XCTAssertFalse(row.expanded)
        XCTAssertEqual(opens, 1)
    }
}
#endif
