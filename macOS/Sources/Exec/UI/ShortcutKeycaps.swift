import SwiftUI

struct ShortcutKeycaps: View {
    let keys: [String]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(keys, id: \.self) { key in
                Text(verbatim: key).font(.system(.subheadline, design: .rounded, weight: .medium))
                    .padding(.horizontal, 4).frame(minWidth: 20, minHeight: 20)
                    .background(.background, in: RoundedRectangle(cornerRadius: 4))
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary) }
            }
        }
        .fixedSize()
    }
}
