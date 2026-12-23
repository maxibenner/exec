import SwiftUI
import WebKit
import ExecRemote

struct MobileSite: View {
    let site: RemoteTranscriptRow.Site
    let browser: MobileSiteBrowser
    @State private var expanded = false

    var body: some View {
        let height = CGFloat(min(600, max(160, site.preferredHeight ?? 320)))
        VStack(spacing: 4) {
            HStack(spacing: 18) {
                if let host = site.onlineURL?.host { Text(verbatim: host).lineLimit(1).foregroundStyle(.secondary) }
                Spacer()
                Button("Reload site", systemImage: "arrow.clockwise") { browser.open() }
                Button(expanded ? "Collapse site" : "Expand site", systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                    expanded.toggle()
                }
            }
            .font(.subheadline).labelStyle(.iconOnly).buttonStyle(.borderless)
            ZStack {
                Browser(browser: browser)
                if let error = browser.error {
                    Text(verbatim: error).font(.footnote).textSelection(.enabled).padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                }
            }
            .frame(maxWidth: .infinity).frame(height: expanded ? max(680, height * 1.5) : height)
            .clipped()
        }
    }
}

private struct Browser: UIViewRepresentable {
    let browser: MobileSiteBrowser
    func makeUIView(context: Context) -> WKWebView { browser.webView }
    func updateUIView(_ web: WKWebView, context: Context) {}
}

/// The transcript owns visited browsers, not the table's reusable cells.
@MainActor @Observable final class MobileSiteBrowser: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private let onlineURL: URL?
    private let read: RemoteSiteServer.Reader
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var server: RemoteSiteServer?
    private(set) var error: String?

    init(site: RemoteTranscriptRow.Site, read: @escaping RemoteSiteServer.Reader) {
        self.onlineURL = site.onlineURL
        self.read = read
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.preferences.inactiveSchedulingPolicy = .none
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.allowsBackForwardNavigationGestures = true
        open()
    }

    func open() {
        stop()
        error = nil
        webView.navigationDelegate = self
        if let onlineURL {
            webView.load(URLRequest(url: onlineURL, cachePolicy: .reloadIgnoringLocalCacheData))
        } else {
            let server = RemoteSiteServer(read: read)
            self.server = server
            opening = Task { @MainActor [weak self] in
                do {
                    let url = try await server.start()
                    try Task.checkCancellation()
                    self?.webView.load(URLRequest(url: url))
                } catch {
                    server.stop()
                    if !Task.isCancelled { self?.error = error.localizedDescription }
                }
            }
        }
    }

    func stop() {
        webView.navigationDelegate = nil
        webView.stopLoading()
        opening?.cancel()
        server?.stop()
        server = nil
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            return (.performDefaultHandling, nil)
        }
        return (.cancelAuthenticationChallenge, nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as? URLError)?.code != .cancelled { self.error = error.localizedDescription }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as? URLError)?.code != .cancelled { self.error = error.localizedDescription }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { error = "The web page stopped responding." }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse,
           http.statusCode >= 400, http.expectedContentLength == 0 {
            error = "HTTP \(http.statusCode): \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))"
        }
        return .allow
    }
}
