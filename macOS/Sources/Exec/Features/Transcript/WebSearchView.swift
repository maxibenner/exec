import SwiftUI

struct WebSearchView: View {
    let result: WebSearchResult

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !result.answer.isEmpty {
                MarkdownView(source: result.answer)
                    .toolInvestigationSurface("search.answer")
            }
            ToolSection(title: "Sources") {
                VStack(alignment: .leading, spacing: 8) {
                    if result.sources.isEmpty {
                        Text("No sources returned").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(Array(result.sources.enumerated()), id: \.offset) { index, source in
                        // The citation number is part of the stored result, including for duplicate URLs.
                        let number = index + 1
                        LinkedText(source: citation(number: number, source: source), fontSize: 12)
                            .toolInvestigationSurface("search.citation.\(number)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func citation(number: Int, source: WebSearchResult.Source) -> AttributedString {
        var text = AttributedString("[\(number)] \(source.title)\n\(source.url)")
        text.link = source.link
        return text
    }
}
