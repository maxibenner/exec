import AppKit
import SwiftUI

private enum SampleTool: String, CaseIterable {
    case search = "Searching files", read = "Reading file", edit = "Editing file", shell = "Running command"

    var symbol: String {
        switch self {
        case .search: "magnifyingglass"
        case .read: "doc.text"
        case .edit: "pencil"
        case .shell: "terminal"
        }
    }
}

private struct LetterWave: View {
    let label: String
    @Environment(\.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { tick in
            Text(coloredLabel(at: reduceMotion ? 0.1 : tick.date.timeIntervalSince(start)))
                .font(.body.weight(.regular))
        }
    }

    private func coloredLabel(at time: Double) -> AttributedString {
        let gray = Color(nsColor: .secondaryLabelColor).resolve(in: environment)
        let blue = environment.colorScheme == .dark ? (0.408, 0.678, 1.0) : (0.129, 0.447, 0.824)
        // Composite a little white into the resting secondary label, as in the study.
        let alpha = Double(gray.opacity) * 0.9 + 0.1
        func resting(_ channel: Float) -> Double {
            (Double(channel) * Double(gray.opacity) * 0.9 + 0.1) / alpha
        }
        let rest = (resting(gray.red), resting(gray.green), resting(gray.blue))
        var result = AttributedString()
        var index = 0
        for character in label {
            var letter = AttributedString(String(character))
            // Same 2.4 s color cycle and 55 ms stagger as the stationary prototype.
            let cycle = (time + 1 - Double(index) * 0.055) / 2.4
            let phase = cycle - floor(cycle)
            let ramp = phase < 0.2 ? phase / 0.2 : max(0, (0.45 - phase) / 0.25)
            let t = ramp * ramp * (3 - 2 * ramp)
            letter.foregroundColor = Color(red: rest.0 + (blue.0 - rest.0) * t,
                                           green: rest.1 + (blue.1 - rest.1) * t,
                                           blue: rest.2 + (blue.2 - rest.2) * t,
                                           opacity: alpha + (1 - alpha) * t)
            result.append(letter)
            if !character.isWhitespace { index += 1 }
        }
        return result
    }
}

private enum Phase: String, CaseIterable { case tool = "Tool active", reasoning = "Reasoning" }

private struct Demo: View {
    @State private var tool = SampleTool.search
    @State private var phase = Phase.tool
    @State private var handoff: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Letter wave").font(.title2.bold())
                Spacer()
                Picker("Tool", selection: $tool) {
                    ForEach(SampleTool.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.fixedSize()
            }
            ZStack {
                if phase == .tool {
                    HStack(spacing: 7) {
                        Image(systemName: tool.symbol).foregroundStyle(Color.accentColor)
                        LetterWave(label: tool.rawValue)
                    }
                    .accessibilityElement(children: .ignore).accessibilityLabel(tool.rawValue)
                } else {
                    WorkingIndicator().frame(width: 28, height: 16)
                        .accessibilityElement(children: .ignore).accessibilityLabel("Reasoning")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 78)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
            HStack {
                Picker("Phase", selection: Binding(get: { phase }, set: selectPhase)) {
                    ForEach(Phase.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                Button("Play handoff", systemImage: "play.fill") {
                    selectPhase(.tool)
                    handoff = Task {
                        try? await Task.sleep(for: .seconds(3.3))
                        guard !Task.isCancelled else { return }
                        phase = .reasoning
                    }
                }
            }
        }
        .padding(18).frame(width: 430)
        .onChange(of: tool) { selectPhase(.tool) }
        .onDisappear { handoff?.cancel() }
    }

    private func selectPhase(_ next: Phase) {
        handoff?.cancel()
        phase = next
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
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Exec — Letter Wave"
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        withExtendedLifetime(delegate) { app.run() }
    }
}
