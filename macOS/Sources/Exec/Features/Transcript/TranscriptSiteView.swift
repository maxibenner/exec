import ExecTranscript
import SwiftUI
import WebKit

extension SitePublication {
    // Used only until WebKit measures the document.
    var estimatedHeight: CGFloat { CGFloat(min(1_200, max(120, preferredHeight ?? 360))) }
}

struct TranscriptSiteView: View {
    let site: SitePublication
    let state: TranscriptState
    @State private var browser = SiteBrowser()

    @ViewBuilder private var header: some View {
        if site.root == nil, let url = SitePublication.webURL(site.path) {
            ToolHeaderLink(text: site.path, color: AppColors.systemAccent, url: url)
        } else if let file = ToolFileTarget.published(site, session: state.sessionDirectory) {
            file.target.headerLink(in: file.root, prefix: file.prefix)
        } else {
            ToolSummaryLabel(site.path)
        }
    }

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: ToolCardAppearance.cornerRadius)
        VStack(alignment: .leading, spacing: 0) {
            header
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(ToolCardAppearance.fill)
            if let error = browser.error {
                Text(verbatim: error).font(.callout).textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.bottom, 12)
            }
            SiteWebView(browser: browser)
                .frame(maxWidth: .infinity)
                .frame(height: browser.surface.height ?? site.estimatedHeight)
        }
        .clipShape(outline)
        .overlay(outline.strokeBorder(ToolCardAppearance.outline).allowsHitTesting(false))
        .task {
            await browser.open(local: site.root != nil) {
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

@MainActor @Observable final class SiteBrowser: NSObject, WKNavigationDelegate {
    let surface = InlineSiteSurface()
    private(set) var error: String?
    @ObservationIgnored private(set) lazy var webView: WKWebView = {
        let view = surface.makeWebView()
        view.navigationDelegate = self
        return view
    }()

    @ObservationIgnored var chooseDestination: @MainActor (NSWindow, String) async -> URL? = { window, filename in
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.isExtensionHidden = false
        return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
    }
    @ObservationIgnored private var downloads: [WKDownload: SiteDownload] = [:]
    @ObservationIgnored private var localURL: URL?
    @ObservationIgnored private var accentScript: WKUserScript?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(colorsChanged),
            name: NSColor.systemColorsDidChangeNotification, object: nil)
    }

    @objc private func colorsChanged() {
        guard localURL != nil else { return }
        updateAccentScript()
        if let accentScript {
            webView.evaluateJavaScript(accentScript.source, in: nil, in: .defaultClient, completionHandler: nil)
        }
    }

    private func updateAccentScript() {
        let next = localURL.flatMap { InlineSiteAccent.script(for: $0) }
        guard next?.source != accentScript?.source else { return }
        let controller = webView.configuration.userContentController
        // WebKit can only remove all scripts. Preserve the layout observer.
        if let accentScript {
            let others = controller.userScripts.filter { $0.source != accentScript.source }
            controller.removeAllUserScripts()
            for script in others { controller.addUserScript(script) }
        }
        if let next { controller.addUserScript(next) }
        accentScript = next
    }

    func open(local: Bool = false, _ resolve: @MainActor () async throws -> URL) async {
        error = nil
        do {
            let url = try await resolve()
            try Task.checkCancellation()
            localURL = local ? url : nil
            updateAccentScript()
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

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.shouldPerformDownload ? .download : .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            error = "HTTP \(http.statusCode) · \(http.url?.absoluteString ?? "")"
            return .allow
        }
        if response.isForMainFrame {
            let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
            if !response.canShowMIMEType || disposition?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "attachment" {
                return .download
            }
        }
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

// WebKit requires a nonexistent destination. Stage beside the chosen volume so
// a failed or cancelled transfer never destroys the user's previous file.
private final class SiteDownload {
    let destination: URL
    let directory: URL
    let replace: Bool
    var file: URL { directory.appendingPathComponent("download") }

    init(destination: URL) throws {
        self.destination = destination
        replace = FileManager.default.fileExists(atPath: destination.path)
        directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                appropriateFor: destination, create: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func finish() throws {
        if replace {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: file)
        } else {
            try FileManager.default.moveItem(at: file, to: destination)
        }
    }
}

extension SiteBrowser: WKDownloadDelegate {
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        guard let window = webView.window, window.attachedSheet == nil else {
            error = "The save dialog couldn't open in this window."
            return nil
        }
        let name = (suggestedFilename as NSString).lastPathComponent
        guard let url = await chooseDestination(window, name) else { return nil }
        do {
            let transfer = try SiteDownload(destination: url)
            downloads[download] = transfer
            return transfer.file
        } catch {
            showFailure(error)
            return nil
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        do { try downloads.removeValue(forKey: download)?.finish() }
        catch { showFailure(error) }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloads.removeValue(forKey: download)
        showFailure(error)
    }
}
