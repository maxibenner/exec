import AppKit

@MainActor struct ScreenAnnotationTests {
    private final class Layer: AnnotationLayer {
        var text: [String] = []
        func replace(_ annotations: [ScreenAnnotation], on screen: NSScreen) { text = annotations.map(\.text) }
        func dismiss() { text = [] }
    }

    func replacement() throws {
        var layers: [Layer] = []
        let controller = ScreenAnnotations {
            let layer = Layer()
            layers.append(layer)
            return layer
        }
        defer { controller.invalidate() }
        let a = UUID(), b = UUID()
        let marker = try JSONDecoder().decode(ScreenAnnotation.self, from: Data(
            #"{"type":"marker","x":0,"y":1000,"x2":0,"y2":0,"text":"1"}"#.utf8))
        try expect(controller.replace([marker, marker], for: a))
        try expect(controller.replace([marker], for: b))
        try expect(controller.replace([marker], for: a))
        try expect(!controller.replace(Array(repeating: marker, count: 21), for: b))
        try expect(layers.map(\.text) == [["1"], ["1"]])
        try expect(controller.replace([], for: a))
        try expect(layers.map(\.text) == [[], ["1"]])
        controller.interaction(in: nil)
        try expect(layers.allSatisfy { $0.text.isEmpty })
    }
}
