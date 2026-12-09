import AppKit
import SwiftUI

/// A stationary, single-line tool label. Only its foreground color animates.
struct LetterWave: View {
    let label: String
    @Environment(\.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    var body: some View {
        let letters = Self.displayLetters(label)
        let palette = Palette(environment)
        Group {
            if reduceMotion {
                Text(Self.frame(letters, palette: palette, time: 0.1))
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                    Text(Self.frame(letters, palette: palette, time: tick.date.timeIntervalSince(start)))
                }
            }
        }
        .font(.body.weight(.regular))
        .lineLimit(1)
        .truncationMode(.tail)
        .accessibilityLabel(Text(verbatim: label))
    }

    private struct Letter {
        let text: AttributedString
        let delay: Double
    }

    // Let Text handle ordinary width-based truncation. Also cap the animation's
    // input, so a tool argument or path can't produce thousands of runs per tick.
    // The byte budget bounds even a single unusually large composed character.
    private static func displayLetters(_ label: String) -> [Letter] {
        let byteLimit = label.utf8.index(label.startIndex, offsetBy: 1024, limitedBy: label.endIndex) ?? label.endIndex
        var letters: [Letter] = []
        var cursor = label.startIndex
        var delayIndex = 0
        while cursor < byteLimit, letters.count < 128 {
            let next = label.index(after: cursor)
            guard next <= byteLimit else { break } // Never split a grapheme to meet the byte budget.
            let character = label[cursor]
            letters.append(Letter(text: AttributedString(String(character)), delay: Double(delayIndex) * 0.055))
            if !character.isWhitespace { delayIndex += 1 }
            cursor = next
        }
        if cursor < label.endIndex {
            letters.append(Letter(text: AttributedString("…"), delay: Double(delayIndex) * 0.055))
        }
        return letters
    }

    struct RestingInk: ShapeStyle {
        func resolve(in environment: EnvironmentValues) -> Color {
            Palette(environment).restingColor
        }
    }

    private struct Palette {
        let rest: (Double, Double, Double)
        let blue: (Double, Double, Double)
        let alpha: Double
        let restingColor: Color

        init(_ environment: EnvironmentValues) {
            let gray = Color(nsColor: .secondaryLabelColor).resolve(in: environment)
            blue = environment.colorScheme == .dark ? (0.408, 0.678, 1.0) : (0.129, 0.447, 0.824)
            // Composite a little white into the resting secondary label, as in the study.
            let opacity = Double(gray.opacity) * 0.9
            func resting(_ channel: Float) -> Double { (Double(channel) * opacity + 0.1) / (opacity + 0.1) }
            rest = (resting(gray.red), resting(gray.green), resting(gray.blue))
            alpha = opacity + 0.1
            restingColor = Color(red: rest.0, green: rest.1, blue: rest.2, opacity: alpha)
        }

        func color(at cycle: Double) -> Color {
            let phase = cycle - floor(cycle)
            guard phase < 0.45 else { return restingColor }
            let ramp = phase < 0.2 ? phase / 0.2 : (0.45 - phase) / 0.25
            let t = ramp * ramp * (3 - 2 * ramp)
            return Color(red: rest.0 + (blue.0 - rest.0) * t,
                         green: rest.1 + (blue.1 - rest.1) * t,
                         blue: rest.2 + (blue.2 - rest.2) * t,
                         opacity: alpha + (1 - alpha) * t)
        }
    }

    private static func frame(_ letters: [Letter], palette: Palette, time: Double) -> AttributedString {
        var result = AttributedString()
        for letter in letters {
            var run = letter.text
            run.foregroundColor = palette.color(at: (time + 1 - letter.delay) / 2.4)
            result.append(run)
        }
        return result
    }
}
