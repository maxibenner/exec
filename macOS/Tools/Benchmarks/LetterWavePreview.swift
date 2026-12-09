import AppKit
import SwiftUI

private enum SampleTool: String, CaseIterable {
    case illustration = "Creating illustration", search = "Searching files", read = "Reading file", edit = "Editing file", shell = "Running command"

    var symbol: String {
        switch self {
        case .illustration: "chart.xyaxis.line"
        case .search: "magnifyingglass"
        case .read: "doc.text"
        case .edit: "pencil"
        case .shell: "terminal"
        }
    }
}

private struct Demo: View {
    @State private var tool = SampleTool.illustration
    @State private var playing: SignalStyle?
    @State private var reasoning: SignalStyle?
    @State private var start = Date()
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tool activity studies").font(.title2.bold())
                Spacer()
                Picker("Tool", selection: $tool) {
                    ForEach(SampleTool.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("CURRENT   /   LETTER WAVE").font(.caption.bold()).foregroundStyle(.secondary)
                HStack(spacing: 7) {
                    Image(systemName: tool.symbol).foregroundStyle(LetterWave.RestingInk())
                    LetterWave(label: tool.rawValue)
                }.frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .leading)
            }.padding(.horizontal, 12).padding(.top, 8).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(SignalStyle.allCases, id: \.self) { style in
                        Button {
                            // Clicking again returns immediately to the selected tool.
                            if playing == style { playing = nil } else { playing = style }
                            reasoning = nil
                        } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack {
                                    Text(String(format: "%02d", style.rawValue + 1)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    Text(style.name).font(.headline)
                                    Spacer()
                                    Text(String(format: "%.1f s", style.period)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                Group {
                                    if reasoning == style {
                                        WorkingIndicator().frame(width: 28, height: 16).accessibilityLabel("Reasoning")
                                    } else {
                                        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduced)) { tick in
                                            let time = reduced ? 0.3 : tick.date.timeIntervalSince(start)
                                            SignalRow(style: style, label: tool.rawValue, symbol: tool.symbol,
                                                      phase: (time / style.period).truncatingRemainder(dividingBy: 1), dark: scheme == .dark)
                                        }
                                    }
                                }.frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .leading)
                            }.padding(.horizontal, 12).padding(.top, 8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(playing == style ? Color.accentColor : Color.primary.opacity(0.12)))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Preview the handoff for " + style.name)
                    }
                }.padding(2)
            }
            Text("Click a study to see its handoff to reasoning dots. Click again to return.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(16).frame(minWidth: 500, minHeight: 340)
        .task(id: playing) {
            guard let selected = playing else { return }
            try? await Task.sleep(for: .seconds(selected.period))
            if !Task.isCancelled { reasoning = selected }
        }
        .onChange(of: tool) { playing = nil; reasoning = nil }
    }
}

@MainActor private final class DemoDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main private struct LetterWaveDemo {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = DemoDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        let host = NSHostingView(rootView: Demo())
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: 640, height: 550)),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Exec — Tool Activity Studies"
        window.contentMinSize = NSSize(width: 500, height: 340)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        withExtendedLifetime(delegate) { app.run() }
    }
}
