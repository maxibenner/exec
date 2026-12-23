import SwiftUI
import WebKit

extension SitePublication {
    // A height hint sizes the viewport, never the document or its scroll range.
    var viewportHeight: CGFloat { CGFloat(min(1_200, max(120, preferredHeight ?? 360))) }
}

struct TranscriptSiteView: View {
    let site: SitePublication
    let state: TranscriptState
    @State private var browser = SiteBrowser()
    @State private var reload = 0
    @State private var expanded: Bool?

    private var isExpanded: Bool { expanded ?? state.expanded[site.messageID] ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(verbatim: site.path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button("Reload site", systemImage: "arrow.clockwise") { reload += 1 }
                Button(isExpanded ? "Collapse site" : "Expand site",
                       systemImage: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                    state.followsLatest = false
                    let next = !isExpanded
                    state.expanded[site.messageID] = next
                    expanded = next
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .padding(.horizontal, 10).frame(height: 32)
            if let error = browser.error {
                Text(verbatim: error).font(.callout).textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.bottom, 8)
            }
            SiteWebView(browser: browser)
                .frame(maxWidth: .infinity)
                .frame(height: isExpanded ? max(720, site.viewportHeight * 2) : site.viewportHeight)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator).allowsHitTesting(false))
        .task(id: reload) {
            // Resolve again on an explicit reload: the helper may have restarted
            // or the original file may have moved. Resizing keeps this page alive.
            await browser.open {
                guard let resolve = state.siteURL else { throw ExecError("No conversation for this site.") }
                return try await resolve(site)
            }
        }
    }
}

private struct SiteWebView: NSViewRepresentable {
    let browser: SiteBrowser
    func makeNSView(context: Context) -> WKWebView { browser.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

/// One top-level browser per mounted site. No injected scripts, native message
/// handlers, scheme handlers, shared cookie store or agent request headers.
@MainActor @Observable final class SiteBrowser: NSObject, WKNavigationDelegate {
    private(set) var error: String?
    @ObservationIgnored private(set) lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.isInspectable = true
        return view
    }()

    func open(_ resolve: @MainActor () async throws -> URL) async {
        error = nil
        do {
            let url = try await resolve()
            try Task.checkCancellation()
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    // Leave TLS verification to WebKit, but never offer stored credentials or
    // a client certificate to a page or one of its subresources.
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            return (.performDefaultHandling, nil)
        }
        return (.cancelAuthenticationChallenge, nil)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        error = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            error = "HTTP \(http.statusCode) · \(http.url?.absoluteString ?? "")"
        }
        // Keep the server's own error page visible, too.
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showFailure(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showFailure(error)
    }

    private func showFailure(_ failure: Error) {
        let failure = failure as NSError
        guard failure.domain != NSURLErrorDomain || failure.code != NSURLErrorCancelled else { return }
        let address = (failure.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString
        error = [failure.localizedDescription, address].compactMap { $0 }.joined(separator: " · ")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        error = "The web content process terminated."
    }
}
