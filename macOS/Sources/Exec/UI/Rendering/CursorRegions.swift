import AppKit

enum CursorRegions {
    static func uncovered(in bounds: CGRect, excluding exclusions: [CGRect]) -> [CGRect] {
        exclusions.reduce([bounds]) { regions, exclusion in
            regions.flatMap { rect -> [CGRect] in
                let cut = rect.intersection(exclusion)
                guard !cut.isNull, !cut.isEmpty else { return [rect] }
                return [
                    CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
                    CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
                    CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
                    CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height)
                ].filter { !$0.isEmpty }
            }
        }
    }
}

/// Only pointer tracking is affected. Views retain their drawing, hit testing and selection.
class CursorExclusionContainer: NSView {
    var excludedCursorRectsInWindow: [CGRect] = []
}

@MainActor protocol CursorExclusionUpdating: AnyObject {
    func refreshCursorExclusions()
}

extension NSView {
    private var cursorExclusionsInWindow: [CGRect] {
        var ancestor = superview
        while let view = ancestor {
            if let container = view as? CursorExclusionContainer { return container.excludedCursorRectsInWindow }
            ancestor = view.superview
        }
        return []
    }

    func cursorExclusions(in rect: CGRect) -> [CGRect] {
        cursorExclusionsInWindow.compactMap { excluded in
            let overlap = convert(excluded, from: nil).intersection(rect)
            return overlap.isEmpty ? nil : overlap
        }
    }

    func uncoveredCursorRects(in rect: CGRect) -> [CGRect] {
        CursorRegions.uncovered(in: rect, excluding: cursorExclusions(in: rect))
    }

    func isCursorExcluded(for event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        return cursorExclusionsInWindow.contains { $0.contains(event.locationInWindow) }
    }
}
