import SwiftUI

// Preview only. Each treatment uses one steady baseline and the system body font.
enum SignalStyle: Int, CaseIterable {
    case fog, inverse, graphite, glint, tide, echo, relay, pulse, rail, negative

    var name: String {
        switch self {
        case .fog: "Mist sweep"
        case .inverse: "Reverse ink"
        case .graphite: "Graphite breath"
        case .glint: "Needle glint"
        case .tide: "Violet tide"
        case .echo: "Twin echoes"
        case .relay: "Word relay"
        case .pulse: "Icon heartbeat"
        case .rail: "Trace line"
        case .negative: "Blueprint"
        }
    }

    var period: Double {
        switch self {
        case .fog: 3.8
        case .inverse: 2.8
        case .graphite: 3.4
        case .glint: 1.4
        case .tide: 4.2
        case .echo: 2.6
        case .relay: 2.2
        case .pulse: 2.0
        case .rail: 1.8
        case .negative: 3.2
        }
    }
}

struct SignalRow: View {
    let style: SignalStyle
    let label: String
    let symbol: String
    let phase: Double
    let dark: Bool

    private var blue: Color { dark ? Color(red: 0.41, green: 0.69, blue: 1) : Color(red: 0.13, green: 0.40, blue: 0.77) }
    private var breath: Double { (1 - cos(phase * 2 * .pi)) / 2 }
    private var beat: Double {
        func beat(at t: Double, width: Double) -> Double { max(0, 1 - abs(phase - t) / width) }
        return max(beat(at: 0.18, width: 0.13), beat(at: 0.44, width: 0.1) * 0.78)
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .foregroundStyle(style == .negative ? .white : style == .graphite ? .secondary : blue)
                .opacity(style == .pulse ? 0.45 + 0.55 * beat : 1)
                .scaleEffect(style == .pulse ? 1 + 0.16 * beat : 1)
            letters
        }
        .font(.body.weight(.regular)).lineLimit(1).fixedSize()
        .padding(.horizontal, style == .negative ? 7 : 0)
        .padding(.vertical, style == .negative ? 3 : 0)
        .background { if style == .negative { RoundedRectangle(cornerRadius: 4).fill(Color(red: 0.10, green: 0.24, blue: 0.43)) } }
        .accessibilityElement(children: .ignore).accessibilityLabel(label)
    }

    @ViewBuilder private var letters: some View {
        switch style {
        case .fog:
            sweep(base: .secondary, crest: blue.opacity(0.65), position: phase, width: 0.85)
        case .inverse:
            sweep(base: blue, crest: .primary, position: 1 - phase, width: 0.45)
        case .graphite:
            Text(label).foregroundStyle(Color.primary.opacity(0.53 + 0.39 * breath))
        case .glint:
            sweep(base: .primary.opacity(0.74), crest: .cyan, position: phase, width: 0.24)
        case .tide:
            sweep(base: blue, crest: dark ? .purple : .indigo, position: breath, width: 1.45)
        case .echo:
            Text(label).foregroundStyle(.secondary).overlay {
                GeometryReader { g in
                    band(blue.opacity(0.50), position: phase, width: 0.3, in: g.size.width)
                    band(blue, position: (phase + 0.2).truncatingRemainder(dividingBy: 1), width: 0.3, in: g.size.width)
                }.mask(Text(label))
            }
        case .relay:
            let words = label.split(separator: " ")
            HStack(spacing: 0) {
                ForEach(Array(words.enumerated()), id: \.offset) { i, word in
                    let glow = (1 + cos((phase - Double(i) / Double(words.count)) * 2 * .pi)) / 2
                    Text((i == 0 ? "" : " ") + word).foregroundStyle(.secondary)
                        .overlay { Text((i == 0 ? "" : " ") + word).foregroundStyle(blue).opacity(glow) }
                }
            }
        case .pulse:
            Text(label).foregroundStyle(.secondary)
        case .rail:
            Text(label).foregroundStyle(.primary.opacity(0.8)).overlay(alignment: .bottom) {
                GeometryReader { g in
                    Rectangle().fill(blue.opacity(0.16))
                    band(blue, position: phase, width: 0.5, in: g.size.width)
                }.frame(height: 1.5).clipped().offset(y: 3)
            }
        case .negative:
            sweep(base: Color(red: 0.68, green: 0.84, blue: 1), crest: .white, position: phase, width: 0.7)
        }
    }

    private func sweep(base: Color, crest: Color, position: Double, width: Double) -> some View {
        Text(label).foregroundStyle(base).overlay {
            GeometryReader { g in band(crest, position: position, width: width, in: g.size.width) }
                .mask(Text(label))
        }
    }

    private func band(_ color: Color, position: Double, width fraction: Double, in width: CGFloat) -> some View {
        let bandWidth = width * fraction
        return LinearGradient(colors: [color.opacity(0), color, color.opacity(0)], startPoint: .leading, endPoint: .trailing)
            .frame(width: bandWidth).offset(x: (width + bandWidth) * position - bandWidth)
    }
}
