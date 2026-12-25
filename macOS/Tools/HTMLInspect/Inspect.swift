import AppKit
import Security
import WebKit

private struct Unavailable: Error {}

private func webURL(_ url: URL?) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = url.host, !host.isEmpty else { return false }
    return url.user == nil && url.password == nil
}

@MainActor private final class Navigation: NSObject, WKNavigationDelegate {
    var finished = false
    var failed = false
    var status = 0

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if action.targetFrame?.isMainFrame == true && !webURL(action.request.url) { return .cancel }
        return .allow
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame {
            guard response.canShowMIMEType, let http = response.response as? HTTPURLResponse else {
                failed = true
                return .cancel
            }
            status = http.statusCode
        }
        return .allow
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed = true }
    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed = true
    }
    func webViewWebContentProcessDidTerminate(_ view: WKWebView) { failed = true }
}

@main private enum Inspect {
    // One request: big-endian UInt16 width and height, then UTF-8 URL through EOF.
    private static func input() throws -> (Int, Int, URL) {
        guard let data = try FileHandle.standardInput.readToEnd(), data.count > 4,
              let raw = String(data: data.dropFirst(4), encoding: .utf8),
              let url = URL(string: raw, encodingInvalidCharacters: false), webURL(url) else { throw Unavailable() }
        let width = Int(data[0]) << 8 | Int(data[1])
        let height = Int(data[2]) << 8 | Int(data[3])
        guard (180...2160).contains(height), (240...1440).contains(width) else { throw Unavailable() }
        return (width, height, url)
    }

    // This isolated world has no native message handlers or page-visible objects.
    private static let observe = #"""
        let errors = 0, resources = 0, csp = 0;
        addEventListener('error', e => {
          if (!e.isTrusted) return;
          if (e instanceof ErrorEvent) ++errors;
          else ++resources;
        }, true);
        addEventListener('unhandledrejection', e => { if (e.isTrusted) ++errors }, true);
        addEventListener('securitypolicyviolation', e => { if (e.isTrusted) ++csp }, true);
        globalThis.inspectFacts = () => {
          const text = document.body?.innerText ?? '';
          const root = document.scrollingElement ?? document.documentElement;
          return {status:'sampled', text:text.slice(0, 1024).replace(/[\uD800-\uDBFF]$/, ''), textTruncated:text.length > 1024,
                  viewportWidth:innerWidth, viewportHeight:innerHeight,
                  scrollWidth:root.scrollWidth, scrollHeight:root.scrollHeight,
                  resourceErrorEvents:resources, scriptErrorEvents:errors, cspViolationEvents:csp};
        };
        """#

    // Only draw the image returned by WKWebView. Normalize Retina snapshots to
    // one opaque sRGB pixel per CSS pixel, without desktop or window capture.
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
              let png = NSBitmapImageRep(cgImage: rgb).representation(using: .png, properties: [:])
        else { throw Unavailable() }
        return png
    }

    @MainActor private static func render(width: Int, height: Int, url: URL, local: Bool) async throws -> Data {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if local, let script = InlineSiteAccent.script(for: url) {
            configuration.userContentController.addUserScript(script)
        }
        let world = WKContentWorld.world(name: "ExecHTMLInspection")
        configuration.userContentController.addUserScript(WKUserScript(
            source: observe, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world
        ))
        let view = WKWebView(frame: bounds, configuration: configuration)
        let navigation = Navigation()
        view.navigationDelegate = navigation
        window.contentView = view
        defer { view.stopLoading(); window.contentView = nil }
        view.load(URLRequest(url: url))
        while !navigation.finished || view.isLoading {
            if navigation.failed { throw Unavailable() }
            try await Task.sleep(for: .milliseconds(20))
        }
        // Sample after load, not a claim that animations or asynchronous JS have finished.
        try await Task.sleep(for: .milliseconds(200))
        guard !navigation.failed, !view.isLoading, navigation.status != 0, webURL(view.url),
              var facts = try await view.evaluateJavaScript("globalThis.inspectFacts()", in: nil, contentWorld: world) as? [String: Any],
              facts["viewportWidth"] as? Int == width, facts["viewportHeight"] as? Int == height else { throw Unavailable() }
        facts["httpStatus"] = navigation.status
        var packet = try JSONSerialization.data(withJSONObject: facts)
        guard packet.count <= 8192 else { throw Unavailable() }
        let image = try await view.takeSnapshot(configuration: nil)
        packet.append(0)
        packet.append(try png(image, width: width, height: height))
        return packet
    }

    @MainActor static func main() async {
        signal(SIGALRM, SIG_DFL)
        alarm(15) // Also clean up if the agent dies while the helper is running.
        do {
            let flags = CommandLine.arguments.dropFirst()
            guard flags.isEmpty || flags.elementsEqual(["--local-site"]), let task = SecTaskCreateFromSelf(nil),
                  SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
            else { throw Unavailable() }
            let (width, height, url) = try input()
            let output = try await render(width: width, height: height, url: url, local: !flags.isEmpty)
            try FileHandle.standardOutput.write(contentsOf: output)
        } catch { exit(1) }
    }
}
