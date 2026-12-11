import AppKit
import Security
import WebKit

private struct Unavailable: Error {}

@MainActor private final class FrameProbe: NSObject, WKScriptMessageHandler {
    var frame: WKFrameInfo?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if !message.frameInfo.isMainFrame, message.frameInfo.request.url == VisualWidgetDocument.frame {
            frame = message.frameInfo
        }
    }
}

@main private enum Inspect {
    // Big-endian UInt16 width and height, UTF-8 basename NUL source. Never accept a path or URL.
    private static let maxSource = 256 * 1024
    private static let maxInput = 4 + 255 + 1 + maxSource
    private static func input() throws -> (Int, Int, String, String) {
        var data = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: min(8192, maxInput + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= maxInput else { throw Unavailable() }
        }
        guard data.count >= 4 else { throw Unavailable() }
        let width = Int(data[0]) << 8 | Int(data[1])
        let height = Int(data[2]) << 8 | Int(data[3])
        guard (180...2160).contains(height), (240...1440).contains(width), let nul = data.dropFirst(4).firstIndex(of: 0),
              (1...255).contains(nul - 4), data.count - nul - 1 <= maxSource,
              let name = String(data: data[4..<nul], encoding: .ascii),
              name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._-]*\.(?:html|svg)/) != nil,
              !data[(nul + 1)...].contains(0),
              let source = String(data: data[(nul + 1)...], encoding: .utf8),
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Unavailable() }
        return (width, height, name, source)
    }

    // No bridge in the page world, no arbitrary JS, URLs, exception strings or resource contents.
    @MainActor private static let observe = """
        if (self !== top && parent === top && location.href === '\(VisualWidgetDocument.frame.absoluteString)') {
          let errors = 0, csp = 0;
          addEventListener('error', e => { if (e.isTrusted && e instanceof ErrorEvent) ++errors }, true);
          addEventListener('unhandledrejection', e => { if (e.isTrusted) ++errors }, true);
          addEventListener('securitypolicyviolation', e => { if (e.isTrusted) ++csp }, true);
          globalThis.inspectFacts = isSVG => {
            // A successful HTML publication replaces the bootstrap document. A chart need not contain text.
            if (!isSVG && document.querySelector('script[data-exec-bootstrap]')) return null;
            // SVG must be the successfully decoded inert image.
            if (isSVG && !(document.images.length === 1 && document.images[0].complete && document.images[0].naturalWidth > 0)) return null;
            const text = document.body?.innerText ?? '';
            const root = document.scrollingElement ?? document.documentElement;
            return {status:'sampled', text:text.slice(0, 1024).replace(/[\\uD800-\\uDBFF]$/, ''), textTruncated:text.length > 1024,
                    viewportWidth:innerWidth, viewportHeight:innerHeight,
                    scrollWidth:root.scrollWidth, scrollHeight:root.scrollHeight,
                    scriptErrorEvents:errors, cspViolationEvents:csp};
          };
          webkit.messageHandlers.ready.postMessage(0);
        }
        """

    // Normalize Retina snapshots to exactly one opaque sRGB pixel per CSS pixel. Only
    // draw the image returned by WKWebView: no screen, window or view-hierarchy capture.
    @MainActor private static func png(_ image: NSImage, width: Int, height: Int) throws -> Data {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Unavailable() }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor.white)
        context.fill(rect)
        context.draw(source, in: rect)
        guard let rgb = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: rgb).representation(using: .png, properties: [:]),
              png.count <= 3 * 1024 * 1024 else { throw Unavailable() }
        return png
    }

    @MainActor private static func render(width: Int, height: Int, name: String, source: String) async throws -> Data {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        // Never order front, activate or load a file URL.
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let isSVG = name.hasSuffix(".svg")
        let widget = isSVG
            ? VisualWidget.svg(name: name, source: source, title: name, summary: "", preferredHeight: height)
            : VisualWidget.document(name: name, source: source, title: name, summary: "", preferredHeight: height)
        window.appearance = NSAppearance(named: .aqua)
        let surface = VisualWidgetSurface(widget: widget)
        surface.frame = bounds
        window.contentView = surface
        defer { window.contentView = nil }
        guard let view = surface.subviews.compactMap({ $0 as? WKWebView }).first else { throw Unavailable() }
        let world = WKContentWorld.world(name: "ExecHTMLInspection")
        let controller = view.configuration.userContentController
        let probe = FrameProbe()
        controller.add(probe, contentWorld: world, name: "ready")
        controller.addUserScript(WKUserScript(source: observe, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: world))
        defer { controller.removeScriptMessageHandler(forName: "ready", contentWorld: world) }
        for _ in 0..<400 {
            guard view.superview === surface else { throw Unavailable() }
            if let frame = probe.frame, !view.isLoading, !view.isHidden {
                // Sample after load, not a claim that animations/async JS have finished.
                try await Task.sleep(for: .milliseconds(150))
                let facts = try await view.evaluateJavaScript("globalThis.inspectFacts(\(isSVG))", in: frame, contentWorld: world)
                guard let facts = facts as? [String: Any],
                      facts["viewportWidth"] as? Int == width, facts["viewportHeight"] as? Int == height,
                      let image = try await surface.inspectionSnapshot(of: view) else { throw Unavailable() }
                var packet = try JSONSerialization.data(withJSONObject: facts)
                guard packet.count <= 8192 else { throw Unavailable() }
                packet.append(0)
                packet.append(try png(image, width: width, height: height))
                return packet
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Unavailable()
    }

    // A connected UDP socket only selects a peer; no packet is sent without a
    // write. Require EPERM on numeric IPv4 and IPv6 loopback before reading any
    // draft. Fail closed if a host ignores the signed (remote ip) denial rule.
    private static func ipDenied(_ loopback: String) -> Bool {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_DGRAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(loopback, "9", &hints, &info) == 0, let info else { return false }
        defer { freeaddrinfo(info) }
        let address = info.pointee
        let fd = socket(address.ai_family, SOCK_DGRAM, 0)
        guard fd >= 0 else { return errno == EPERM }
        defer { close(fd) }
        return connect(fd, address.ai_addr, address.ai_addrlen) == -1 && errno == EPERM
    }

    @MainActor static func main() async {
        // A killed agent cannot run its Tokio cleanup. Bound this one-shot
        // helper's lifetime even if it is blocked in stdin or a framework call.
        signal(SIGALRM, SIG_DFL)
        alarm(15)
        do {
            guard CommandLine.arguments.count == 1, let task = SecTaskCreateFromSelf(nil),
                  SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true,
                  ipDenied("127.0.0.1"), ipDenied("::1")
            else { throw Unavailable() }
            let (width, height, name, source) = try input()
            let output = try await render(width: width, height: height, name: name, source: source)
            try FileHandle.standardOutput.write(contentsOf: output)
        } catch { exit(1) } // No guest data or framework diagnostics in tool errors.
    }
}
