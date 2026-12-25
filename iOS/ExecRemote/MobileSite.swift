import SwiftUI
import WebKit
import ExecRemote
import ExecTranscript

struct MobileSite: View {
    let site: RemoteTranscriptRow.Site
    let browser: MobileSiteBrowser

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let url = site.onlineURL, let host = url.host {
                ToolHeaderLink(text: host, color: .accentColor, url: url)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12).background(ToolCardAppearance.fill)
            }
            ZStack {
                Browser(browser: browser)
                if let error = browser.error {
                    Text(verbatim: error).font(.footnote).textSelection(.enabled).padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                }
            }
            .frame(maxWidth: .infinity).frame(height: browser.surface.height ?? CGFloat(min(600, max(160, site.preferredHeight ?? 320))))
        }
        .clipShape(RoundedRectangle(cornerRadius: ToolCardAppearance.cornerRadius))
    }
}

private struct Browser: UIViewRepresentable {
    let browser: MobileSiteBrowser
    func makeUIView(context: Context) -> WKWebView { browser.webView }
    func updateUIView(_ web: WKWebView, context: Context) {}
}

/// The transcript owns visited browsers, not the table's reusable cells.
@MainActor @Observable final class MobileSiteBrowser: NSObject, WKNavigationDelegate {
    let surface = InlineSiteSurface()
    let webView: WKWebView
    private let onlineURL: URL?
    private let read: RemoteSiteServer.Reader
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var server: RemoteSiteServer?
    private(set) var error: String?

    init(site: RemoteTranscriptRow.Site, read: @escaping RemoteSiteServer.Reader) {
        self.onlineURL = site.onlineURL
        self.read = read
        webView = surface.makeWebView()
        super.init()
        open()
    }

    private func open() {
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
