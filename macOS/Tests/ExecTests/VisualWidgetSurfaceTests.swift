import AppKit
import CryptoKit
import Network
import WebKit

@MainActor struct VisualWidgetSurfaceTests {
    func svgStaysAnInertInlineImage() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        var accepted = false
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { accepted = true }
            connection.cancel()
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        for _ in 0..<200 where listener.port == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard let port = listener.port else { throw CheckFailure(description: "Loopback fixture did not bind") }
        let address = "http://127.0.0.1:\(port.rawValue)/fixture"
        let source = """
            <svg xmlns="http://www.w3.org/2000/svg" width="72" height="48">
              <script>document.documentElement.dataset.executed = 'yes'</script>
              <a href="\(address)"><rect width="72" height="48" fill="blue"/></a>
              <image href="\(address)" width="1" height="1"/>
              <foreignObject width="1" height="1"><p xmlns="http://www.w3.org/1999/xhtml">private markup</p></foreignObject>
            </svg>
            """
        let widget = VisualWidget.svg(name: "plot.svg", source: source, title: "Plot", summary: "\"><script>not markup</script>", preferredHeight: 320)
        let inert = """
            (() => {
              const img = document.images[0];
              return !!img && img.complete && img.naturalWidth === 72 && img.naturalHeight === 48 &&
                document.body.childElementCount === 1 && document.body.firstElementChild === img &&
                img.src === 'data:image/svg+xml;base64,\(Data(source.utf8).base64EncodedString())' &&
                !getComputedStyle(img).getPropertyValue('--exec-label') &&
                document.querySelectorAll('svg,script,a,object,embed,iframe,foreignObject').length === 0 &&
                document.querySelector('meta[http-equiv="Content-Security-Policy"]').content.includes("script-src 'none'");
            })()
            """
        let fixture = try await WidgetFixture(widget)
        try await fixture.waitFor(inert)
        try await fixture.waitForSize { $0 == CGSize(width: 72, height: 48) }
        let opaque = try await fixture.bool("self.origin === 'null'")
        try expect(opaque)

        try await Task.sleep(for: .milliseconds(150))
        try expect(!accepted && fixture.webView.url == VisualWidgetDocument.shell)
    }

    func authoredDocumentRunsWithPolicyAndParserLifecycle() async throws {
        let source = """
            <!doctype html><html lang="fr"><head id="authored"><script>
              const root = document.documentElement;
              root.dataset.themed = CSS.supports('color', getComputedStyle(root).getPropertyValue('--exec-label'));
              root.dataset.first = [document.readyState, document.body === null, self.origin,
                typeof RTCPeerConnection, typeof webkitRTCPeerConnection, typeof WebTransport, typeof window.webkit?.messageHandlers?.contentSize].join('/');
              document.addEventListener('securitypolicyviolation', e => root.dataset.denied = e.effectiveDirective);
              fetch('data:text/plain,blocked').catch(() => {});
              document.addEventListener('DOMContentLoaded', () => document.querySelector('button').textContent += ' ready');
              addEventListener('load', () => document.querySelector('button').textContent += ' loaded');
            </script><title>Étude</title><style>body{width:128px;height:60px}</style>
            </head><body><button onclick="document.body.style.height='90px'">Go</button>
            <script>document.querySelector('button').textContent += ' parsed';</script></body></html>
            """
        let widget = VisualWidget.document(name: "study.html", source: source, title: "Study", summary: "Summary", preferredHeight: 220)
        let fixture = try await WidgetFixture(widget)
        // Preserve the user’s system policy; enabling JIT here must not expose direct transports.
        try expect(fixture.webView.configuration.defaultWebpagePreferences.isLockdownModeEnabled == WKWebpagePreferences().isLockdownModeEnabled)
        try await fixture.waitFor("document.querySelector('button')?.textContent === 'Go parsed ready loaded'")
        let identity = try await fixture.string("[document.compatMode, document.documentElement.lang, document.head.id, document.title, document.documentElement.dataset.first].join('/')")
        try expect(identity == "CSS1Compat/fr/authored/Étude/loading/true/null/undefined/undefined/undefined/undefined")
        try await fixture.waitFor("document.documentElement.dataset.themed === 'true'")
        try await fixture.waitFor("document.documentElement.dataset.denied === 'connect-src'")
        try await fixture.waitForSize { $0 == CGSize(width: 128, height: 60) }
        _ = try await fixture.bool("document.querySelector('button').click(); true")
        try await fixture.waitForSize { $0 == CGSize(width: 128, height: 90) }
        _ = try await fixture.bool("location.assign('data:text/html,elsewhere'); true")
        try await Task.sleep(for: .milliseconds(150))
        let stayed = try await fixture.string("document.title")
        try expect(stayed == "Étude" && fixture.webView.url == VisualWidgetDocument.shell)

        let plain = try await WidgetFixture(.document(name: "plain.html", source: "<p>Plain</p>",
                                                       title: "Plain", summary: "Plain", preferredHeight: 180))
        try await plain.waitFor("document.doctype === null && document.compatMode === 'BackCompat'")

        let hostStyle = """
            [document.documentElement, document.body].every(el => {
              const s = getComputedStyle(el);
              return s.padding === '0px' && s.margin === '0px' && s.backgroundColor === 'rgba(0, 0, 0, 0)';
            }) && !!getComputedStyle(document.documentElement).getPropertyValue('--exec-label')
            """
        try await plain.waitFor(hostStyle)
        try await fixture.waitFor(hostStyle)

        let unsafe = try await WidgetFixture(widget, simulateExposedTransport: true)
        try await unsafe.waitFor("""
            document.readyState === 'complete' && document.body.innerText.trim() === '' && !document.querySelector('#authored,button')
            """)
    }

    // A single synthetic 1x1 PNG; no endpoint, filesystem or snapshot needed.
    private let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPgEpEDAABoAD1UCKP3AAAAAElFTkSuQmCC"

    func liveSourcesPushOnlyDeclaredDataToSealedGuest() async throws {
        let caption = VisualWidget.LiveSource(name: "caption", kind: .text, source: "fixture.txt")
        let image = VisualWidget.LiveSource(name: "pixel", kind: .image, source: "fixture.png")
        let widget = VisualWidget.document(name: "live.html", source: """
            <!doctype html><body><img id="pixel"><output></output>
            <pre data-exec-source="caption"></pre><pre data-exec-source="other">other</pre><span data-exec-source="caption">static</span>
            <script>
              const state = document.body.dataset;
              state.isolated = String(self.origin === 'null' && self !== top && !window.webkit?.messageHandlers);
              let count = 0;
              window.addEventListener('exec-source', e => {
                state.count = ++count;
                if (!(e instanceof CustomEvent) || e.target !== window || Object.keys(e.detail).sort().join() !== 'kind,name,value')
                  state.malformed = 'yes';
                const {name, kind, value} = e.detail;
                if (kind === 'text') {
                  const preview = document.querySelector('pre[data-exec-source="caption"]');
                  if (preview.textContent !== (value ?? '') || preview.childElementCount !== 0 ||
                      document.querySelector('pre[data-exec-source="other"]').textContent !== 'other' ||
                      document.querySelector('span').textContent !== 'static') state.malformed = 'yes';
                }
                state.last = [name, kind, value === null ? 'null' : typeof value].join('/');
                document.querySelector('output').textContent = value;
                if (kind === 'image' && value !== null) document.querySelector('#pixel').src = value;
              });
              document.addEventListener('securitypolicyviolation', e => document.body.setAttribute('data-denied-' + e.effectiveDirective, ''));
              const blocked = 'https://127.0.0.1:0/no-service';
              fetch(blocked).catch(() => state.fetch = 'rejected');
              const img = new Image(); img.src = blocked; document.body.append(img);
              const script = document.createElement('script'); script.src = 'data:text/javascript,void(0)'; document.body.append(script);
              const frame = document.createElement('iframe'); frame.src = 'data:text/html,blocked'; document.body.append(frame);
            </script>
            """, title: "Live", summary: "Local fixture", preferredHeight: 180, publicationID: UUID(), liveSources: [caption, image])
        let literal = "\"'); throw new Error();//\n</script><em>é & 🌱</em>\u{2028}"
        let fixture = try await WidgetFixture(widget, beforeNavigation: { surface in
            surface.deliverLiveSource(caption, value: "superseded")
            surface.deliverLiveSource(caption, value: literal)
        })
        try await fixture.waitFor("document.body.dataset.last === 'caption/text/string' && document.body.dataset.count === '1'")
        let delivered = try await fixture.string("document.querySelector('output').textContent")
        try expect(delivered == literal)
        try await fixture.waitFor("""
            document.body.matches('[data-isolated=true][data-fetch=rejected][data-denied-connect-src][data-denied-img-src][data-denied-frame-src]') &&
              document.body.matches('[data-denied-script-src], [data-denied-script-src-elem]')
            """)

        fixture.surface.deliverLiveSource(.init(name: caption.name, kind: .text, source: "different.txt"), value: "mismatch")
        fixture.surface.deliverLiveSource(.init(name: image.name, kind: .text, source: image.source), value: "wrong kind")
        fixture.surface.deliverLiveSource(image, value: "https://127.0.0.1:0/not-pixels")
        fixture.surface.deliverLiveSource(image, value: "file:///not-pixels")
        fixture.surface.deliverLiveSource(image, value: "data:text/html,not-pixels")
        fixture.surface.deliverLiveSource(image, value: pixel)
        try await fixture.waitFor("document.body.dataset.last === 'pixel/image/string' && document.querySelector('#pixel').naturalWidth === 1")
        let uri = try await fixture.string("document.querySelector('#pixel').src")
        try expect(uri == pixel)
        let full = String(repeating: "é", count: 2 * 1024 * 1024)
        fixture.surface.deliverLiveSource(caption, value: full + " ")
        fixture.surface.deliverLiveSource(caption, value: full)
        try await fixture.waitFor("document.querySelector('output').textContent.length === 2097152")
        fixture.surface.deliverLiveSource(caption, value: nil)
        try await fixture.waitFor("document.body.matches('[data-last=\"caption/text/null\"][data-count=\"4\"]:not([data-malformed])')")
        try expect(fixture.webView.url == VisualWidgetDocument.shell)
    }

    func approvedLibrariesAndAssetsStayInGuest() async throws {
        let base = VisualWidget.LiveSource(name: "base", kind: .script, source: "base.js")
        let image = VisualWidget.LiveSource(name: "icon", kind: .image, source: "icon.png")
        let baseCode = "const localLabel = () => '</script>'; document.body.dataset.trace += 'A';"
        let addOnCode = """
            document.body.dataset.trace += 'B';
            document.body.dataset.label = localLabel() + 'e\u{301}';
            document.body.dataset.guest = String(self !== top && self.origin === 'null' && !window.webkit?.messageHandlers &&
              document.readyState === 'complete' && document.currentScript?.src === '');
            const blocked = 'http://127.0.0.1:0/not-a-library';
            fetch(blocked).catch(() => document.body.dataset.fetch = 'denied');
            const remote = document.createElement('script'); remote.src = blocked; document.head.append(remote);
            new Image().src = blocked;
            fetch('file:///not-an-approved-source').catch(() => document.body.dataset.file = 'denied');
            """
        let pin = SHA256.hash(data: Data(addOnCode.utf8)).map { String(format: "%02x", $0) }.joined()
        let addOn = VisualWidget.LiveSource(name: "extra", kind: .script, source: "extra.js", sha256: pin)
        let markup = """
            <!doctype html><body data-trace=""><img data-exec-source="icon"><img data-exec-source="other"><script>
              const state = document.body.dataset;
              window.addEventListener('exec-library', e => {
                if (e.target !== window || !(e instanceof CustomEvent) || Object.keys(e.detail).sort().join() !== 'available,name')
                  state.malformed = 'yes';
                const {name, available} = e.detail;
                if (available === true) state.trace += ':' + name + ';';
                else if (available === false) state[name] = Number(state[name] || 0) + 1;
                else state.malformed = 'yes';
              });
              window.addEventListener('exec-source', ({detail: {name, kind, value}}) => {
                if (name !== 'icon' || kind !== 'image' || document.images[0].getAttribute('src') !== value) state.malformed = 'yes';
                state.icon = value === null ? 'cleared' : 'set';
              });
              document.addEventListener('securitypolicyviolation', e => document.body.setAttribute('data-denied-' + e.effectiveDirective, ''));
            </script>
            """
        func widget(_ id: UUID?) -> VisualWidget {
            .document(name: "figure.html", source: markup, title: "Figure", summary: "Static fallback", preferredHeight: 180,
                      publicationID: id, liveSources: [base, image, addOn])
        }
        let fixture = try await WidgetFixture(widget(UUID()), beforeNavigation: { surface in
            // Byte-different but canonically equal; the declared pin must be checked over UTF-8.
            surface.deliverLiveSource(addOn, value: addOnCode.precomposedStringWithCanonicalMapping)
            surface.deliverLiveSource(base, value: baseCode)
            surface.deliverLiveSource(base, value: nil) // Stop before the renderer is ready.
        })
        let surface = fixture.surface
        try await fixture.waitFor("document.body.matches('[data-base=\"1\"][data-extra=\"1\"][data-trace=\"\"]')")
        surface.deliverLiveSource(addOn, value: addOnCode) // Arrives first; cannot run ahead of base.
        // A different descriptor (even one with the same name/URL but no pin) cannot revoke or replace it.
        surface.deliverLiveSource(.init(name: addOn.name, kind: .script, source: addOn.source), value: nil)
        surface.deliverLiveSource(.init(name: addOn.name, kind: .script, source: "other.js", sha256: pin), value: nil)
        for (i, bad) in [" \t\n", "/*\0*/", String(repeating: "é", count: 2 * 1024 * 1024) + " "].enumerated() {
            surface.deliverLiveSource(base, value: bad)
            try await fixture.waitFor("document.body.dataset.base === '\(i + 2)' && !document.body.dataset.trace")
        }
        surface.deliverLiveSource(image, value: pixel)
        try await fixture.waitFor("document.body.dataset.icon === 'set' && document.images[0].naturalWidth === 1 && !document.images[1].hasAttribute('src')")

        let atLimit = baseCode + String(repeating: " ", count: 4 * 1024 * 1024 - baseCode.utf8.count)
        surface.deliverLiveSource(base, value: atLimit)
        surface.deliverLiveSource(base, value: baseCode) // Retry races the insertion acknowledgement.
        try await fixture.waitFor("document.body.dataset.trace === 'A:base;B:extra;' && document.body.dataset.guest === 'true'")
        let label = try await fixture.string("document.body.dataset.label")
        try expect(label.utf8.elementsEqual("</script>e\u{301}".utf8))
        try await fixture.waitFor("""
            document.body.matches('[data-fetch=denied][data-file=denied][data-denied-connect-src][data-denied-img-src]') &&
            document.body.matches('[data-denied-script-src], [data-denied-script-src-elem]')
            """)
        surface.deliverLiveSource(base, value: nil) // Installed code cannot be unloaded.
        surface.deliverLiveSource(base, value: baseCode)
        surface.deliverLiveSource(addOn, value: addOnCode)
        surface.deliverLiveSource(image, value: nil)
        try await fixture.waitFor("""
            document.body.matches('[data-icon=cleared][data-trace="A:base;B:extra;"][data-base="4"][data-extra="1"]:not([data-malformed])') &&
              !document.images[0].hasAttribute('src')
            """)
        try expect(fixture.webView.url == VisualWidgetDocument.shell)

        // Neither an unverified document nor an unsafe realm may install even local bytes.
        for exposedTransport in [false, true] {
            let offline = try await WidgetFixture(widget(exposedTransport ? UUID() : nil), simulateExposedTransport: exposedTransport,
                                                   beforeNavigation: { $0.deliverLiveSource(base, value: baseCode) })
            // Give even a blank guest real geometry so the size observer identifies its frame for delivery.
            _ = try await offline.bool("document.body.style.minHeight = '64px'; true")
            try await offline.waitForSize { $0.height >= 64 }
            let ran = try await offline.bool("!!document.body.dataset.trace || [...document.scripts].some(s => s.textContent.startsWith('const localLabel'))")
            try expect(!ran)
        }
    }

    func inlinePixelsRequireVerifiedImageDeclaration() async throws {
        let image = VisualWidget.LiveSource(name: "pixel", kind: .image, source: "fixture.png")
        let text = VisualWidget.LiveSource(name: "caption", kind: .text, source: "fixture.txt")
        let source = """
            <!doctype html><body><script>
              window.addEventListener('exec-source', () => document.body.dataset.received = 'yes');
              document.addEventListener('securitypolicyviolation', e => document.body.dataset.denied = e.effectiveDirective);
            </script><img src="\(pixel)">
            """
        for (id, declarations): (UUID?, [VisualWidget.LiveSource]) in [(nil, [image]), (UUID(), [text])] {
            let widget = VisualWidget.document(name: "offline.html", source: source, title: "Offline", summary: "Local fixture",
                preferredHeight: 180, publicationID: id, liveSources: declarations)
            let fixture = try await WidgetFixture(widget, beforeNavigation: { $0.deliverLiveSource(image, value: pixel) })
            try await fixture.waitFor("document.body.dataset.denied === 'img-src' && document.images[0].naturalWidth === 0")
            try await fixture.waitForSize { $0.height > 0 }
            fixture.surface.deliverLiveSource(image, value: pixel)
            let received = try await fixture.bool("!!document.body.dataset.received")
            try expect(!received)
        }
    }

    func semanticDefaultsYieldToAuthorStyles() async throws {
        let markup = """
            <section class="exec-card"><h2>Activity</h2>
              <table><caption>This week</caption><tr><th>Runs</th><td>12</td></tr></table>
              <button>Refresh</button><input type="text">
              <svg width="12" height="12"><circle r="4" stroke="var(--exec-series-1)"/>
                <path fill="none" stroke="currentColor"/></svg>
            </section><section class="exec-card custom">Custom</section>
            """
        // Even zero-specificity author rules beat the defaults in the adopted sheet.
        let css = ":where(html){--exec-series-1:#123456} :where(.custom){padding:2px;border:0}"
        let document = VisualWidget.document(name: "activity.html", source: "<!doctype html><style>\(css)</style>\(markup)",
                                             title: "Activity", summary: "This week", preferredHeight: 180)
        let legacy = VisualWidget(title: "Activity", summary: "This week", html: markup, css: css, javascript: "", preferredHeight: 180)
        for widget in [document, legacy] {
            let fixture = try await WidgetFixture(widget)
            let defaults = """
                (() => {
                  const s = q => getComputedStyle(document.querySelector(q));
                  return s('h2').fontWeight === '600' && s('table').borderCollapse === 'collapse' &&
                    s('td').borderBottomStyle === 'solid' && parseFloat(s('caption').fontSize) < parseFloat(s('body').fontSize) &&
                    s('button').fontWeight === '500' && s('input').fontFamily === s('body').fontFamily &&
                    parseFloat(s('.exec-card').borderRadius) > 0 && s('.exec-card').borderTopStyle === 'solid' &&
                    s('.custom').padding === '2px' && s('.custom').borderTopStyle === 'none' &&
                    s('circle').stroke === 'rgb(18, 52, 86)' && s('circle').fill === s('body').color &&
                    s('path').stroke === s('body').color && s('path').fill === 'none';
                })()
                """
            try await fixture.waitFor(defaults)
            let captionColor = "getComputedStyle(document.querySelector('caption')).color"
            let light = try await fixture.string(captionColor)
            fixture.window.appearance = NSAppearance(named: .darkAqua)
            try await fixture.waitFor("matchMedia('(prefers-color-scheme:dark)').matches")
            let dark = try await fixture.string(captionColor)
            try expect(light != dark)
            try await fixture.waitFor(defaults)
        }
    }

    func unpaintedCanvasPreservesTransparency() async throws {
        let source = """
            <!doctype html><style>
              body { height: 100vh; background: linear-gradient(to right, red 0 33%, rgb(0 255 0 / 50%) 33% 67%, transparent 67%) }
            </style><body id="stripes"></body>
            """
        let fixture = try await WidgetFixture(.document(name: "alpha.html", source: source,
                                                       title: "Stripes", summary: "Paint and empty space", preferredHeight: 180))
        for dark in [false, true] {
            fixture.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await fixture.waitFor("document.body.id === 'stripes' && matchMedia('(prefers-color-scheme:dark)').matches === \(dark)")
            // Sample the renderer, not computed CSS: the page can report transparent while WebKit paints behind it.
            let rgba = try await fixture.snapshotSamples()
            try expect(rgba[0..<4].elementsEqual([255, 0, 0, 255]))
            try expect((127...128).contains(rgba[7]) && rgba[4..<7].elementsEqual([0, rgba[7], 0]))
            try expect(rgba[11] == 0)
        }
    }

    func liveAccentChangeRepaintsAuthoredSVG() async throws {
        let source = """
            <!doctype html><button style="position:absolute" onclick="this.textContent = Number(this.textContent) + 1">0</button>
            <svg width="100%" height="100vh" viewBox="0 0 2 1" preserveAspectRatio="none">
              <rect width="1" height="1" fill="var(--exec-accent)"/>
              <rect x="1" width="1" height="1" style="--exec-accent:lime" fill="var(--exec-accent)"/>
            </svg>
            """
        @MainActor final class Palette { var accent = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1) }
        let palette = Palette()
        let fixture = try await WidgetFixture(.document(name: "accent.html", source: source, title: "Accent",
            summary: "Two swatches", preferredHeight: 200), accentColor: { palette.accent })
        let fill = "getComputedStyle(document.querySelector('rect')).fill"
        let click = "document.querySelector('button').click(); document.querySelector('button').textContent"
        let first = try await fixture.string(click)
        try expect(first == "1")
        let originalFill = try await fixture.string(fill)
        let before = try await fixture.snapshotSamples()
        try expect(before[0..<4].elementsEqual([255, 0, 0, 255]) && before[8..<12].elementsEqual([0, 255, 0, 255]))

        // Keep the window appearance fixed: only the system-color notification should be needed.
        palette.accent = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
        NotificationCenter.default.post(name: NSColor.systemColorsDidChangeNotification, object: nil)
        try await fixture.waitFor("\(fill) !== '\(originalFill)'")
        let after = try await fixture.snapshotSamples()
        try expect(after[0..<4].elementsEqual([0, 0, 255, 255]) && after[8..<12] == before[8..<12])
        let second = try await fixture.string(click)
        try expect(second == "2")
    }

    func dashboardStreamKeepsBoundedOrderedSamples() async throws {
        let feed = VisualWidget.LiveSource(name: "station", kind: .stream, source: "https://example.org/station", refresh: false)
        let widget = VisualWidget.document(name: "station.html", source: """
            <!doctype html><output></output><script>
              const samples = []; addEventListener('exec-source', ({detail}) => {
                if (detail.kind === 'stream' && detail.name === 'station') {
                  samples.push(detail.value); document.querySelector('output').value = samples.join(',');
                }
              });
            </script>
            """, title: "Station", summary: "Offline", preferredHeight: 180, publicationID: UUID(), liveSources: [feed])
        let fixture = try await WidgetFixture(widget, beforeNavigation: { surface in
            for n in 0..<20 { surface.deliverLiveSource(feed, value: String(n)) }
        })
        let newest = (4..<20).map(String.init).joined(separator: ",")
        try await fixture.waitFor("document.querySelector('output').value === '\(newest)'")
    }

    func guestExecutionSuspendsAndResumes() async throws {
        // A test-only isolated-world listener forwards the guest timer's DOM event.
        // It doesn't retain the web view or rely on the surface accepting IPC.
        final class Clock: NSObject, WKScriptMessageHandler {
            weak var view: WKWebView?
            var ticks = 0
            var last: [String] = []
            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
                guard let state = message.body as? [String] else { return }
                ticks += 1
                last = state
            }
        }
        let feed = VisualWidget.LiveSource(name: "feed", kind: .stream, source: "fixture.txt")
        let icon = VisualWidget.LiveSource(name: "icon", kind: .image, source: "fixture.png")
        let base = VisualWidget.LiveSource(name: "base", kind: .script, source: "base.js")
        let extra = VisualWidget.LiveSource(name: "extra", kind: .script, source: "extra.js")
        let widget = VisualWidget.document(name: "clock.html", source: """
            <!doctype html><body style="height:72px"><img data-exec-source="icon"><script>
              const state = document.body.dataset;
              Object.assign(state, {boot: String(Date.now()), feed:'', icon:'', libs:'', error:''});
              onerror = () => { state.error = 'error' };
              onunhandledrejection = () => { state.error = 'rejection' };
              addEventListener('exec-source', ({detail: {name, kind, value}}) => {
                state[name] += kind === 'image' ? String(document.images[0].src === value) : kind + ':' + value;
              });
              addEventListener('exec-library', ({detail: {name, available}}) => state.libs += ':' + name + ':' + available + ';');
              setInterval(() => dispatchEvent(new Event('tick')), 50);
            </script>
            """, title: "Clock", summary: "Local timer", preferredHeight: 180, publicationID: UUID(), liveSources: [base, extra, feed, icon])
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 360, height: 200)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let surface = VisualWidgetSurface(widget: widget, initiallyActive: false)
        surface.frame = bounds
        window.contentView = surface
        var failures = 0
        surface.onRenderFailure = { failures += 1 }
        func wait(_ description: String, until condition: () -> Bool) async throws {
            for _ in 0..<300 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CheckFailure(description: description)
        }
        func activate(_ clock: Clock) throws {
            surface.setExecutionActive(true)
            guard let view = surface.subviews.compactMap({ $0 as? WKWebView }).first else { throw CheckFailure(description: "Missing renderer") }
            clock.view = view
            let world = WKContentWorld.world(name: "ClockTest")
            let controller = view.configuration.userContentController
            controller.add(clock, contentWorld: world, name: "tick")
            controller.addUserScript(WKUserScript(source: """
                if (self !== top) setTimeout(() => addEventListener('tick', () => {
                  const {boot, feed, icon, libs, error} = document.body.dataset;
                  webkit.messageHandlers.tick.postMessage([boot, feed, icon, libs, error]);
                }), 0);
                """, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world))
        }

        surface.deliverLiveSource(extra, value: "state.libs += dependency + 'B'") // Arrives before its dependency.
        surface.deliverLiveSource(base, value: "const dependency = 'A'; state.libs += dependency")
        surface.deliverLiveSource(feed, value: "first")
        surface.deliverLiveSource(icon, value: pixel)
        try await Task.sleep(for: .milliseconds(150))
        try expect(!surface.subviews.contains { $0 is WKWebView } && surface.measuredContentSize == nil)

        let first = Clock(), libraries = "A:base:true;AB:extra:true;"
        try activate(first)
        try await wait("First guest did not tick with ordered libraries and live data") {
            first.ticks >= 2 && first.last.dropFirst().elementsEqual(["stream:first", "true", libraries, ""]) && surface.measuredContentSize?.height == 72
        }
        let boot = first.last[0], size = surface.measuredContentSize
        surface.setExecutionActive(false)
        surface.deliverLiveSource(feed, value: "obsolete")
        surface.deliverLiveSource(feed, value: "latest")
        surface.deliverLiveSource(feed, value: String(repeating: "é", count: 64 * 1024 + 1)) // Over the UTF-8 limit.
        try await wait("Retired renderer was retained") { first.view == nil }
        let stopped = first.ticks
        try await Task.sleep(for: .milliseconds(2200)) // Longer than two throttled ticks; no JS evaluation to wake WebKit.
        try expect(first.ticks == stopped && surface.measuredContentSize == size && surface.frame == bounds && surface.window === window)

        // A visibility flip before rule installation must not load this view,
        // nor can a late delegate callback from it fail the replacement.
        let interrupted = Clock()
        try activate(interrupted)
        guard let unstarted = interrupted.view else { throw CheckFailure(description: "Missing pending renderer") }
        surface.setExecutionActive(false)
        let second = Clock()
        try activate(second)
        surface.webViewWebContentProcessDidTerminate(unstarted)
        try expect(second.view?.frame == surface.bounds)
        try await wait("Fresh guest did not replay the latest inputs once in dependency order") {
            second.ticks >= 2 && second.last[0] != boot && second.last.dropFirst().elementsEqual(["stream:latest", "true", libraries, ""])
        }
        try expect(first.ticks == stopped && interrupted.ticks == 0 && unstarted.url == nil && failures == 0)
    }

    func interactiveStateSurvivesAppearanceAndReparenting() async throws {
        let widget = VisualWidget(title: "Counter", summary: "A local counter.",
            html: "<button>Increment</button><output>0</output>",
            css: "output { color:var(--exec-label) }",
            javascript: """
                let count = 0;
                document.querySelector('button').onclick = () => {
                  document.querySelector('output').textContent = `${++count} · </script>`;
                };
                """, preferredHeight: 180)
        let fixture = try await WidgetFixture(widget)
        let click = "document.querySelector('button').click(); document.querySelector('output').textContent"
        let first = try await fixture.string(click)
        try expect(first == "1 · </script>")
        let label = "getComputedStyle(document.querySelector('output')).color"
        let light = try await fixture.string(label)
        let colors = try await fixture.bool("""
            ['accent','label','secondary-label','separator','series-1','series-2','series-3','series-4']
              .every(name => CSS.supports('color', getComputedStyle(document.documentElement).getPropertyValue('--exec-' + name).trim()))
            """)
        try expect(colors)
        try expect(fixture.surface.accessibilityLabel() == widget.title)
        try expect(fixture.surface.accessibilityHelp() == widget.summary)

        let slot = NSView(frame: fixture.surface.frame)
        fixture.window.contentView = slot
        slot.addSubview(fixture.surface)
        fixture.window.appearance = NSAppearance(named: .darkAqua)
        try await fixture.waitFor("matchMedia('(prefers-color-scheme:dark)').matches")
        let dark = try await fixture.string(label)
        let second = try await fixture.string(click)
        try expect(light != dark && second == "2 · </script>")
    }

    func opaqueFrameDeniesConnectionsAndSubresources() async throws {
        // The only IP address used is a fresh test-owned listener on IPv4 loopback.
        // CSP violation events distinguish a policy denial from an unreachable URL.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        var accepted = false
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { accepted = true }
            connection.cancel()
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        for _ in 0..<200 where listener.port == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard let port = listener.port else { throw CheckFailure(description: "Loopback fixture did not bind") }
        let widget = VisualWidget(title: "Offline", summary: "No resources needed.", html: "<output>Local only</output>", css: "",
            javascript: """
                const target = 'http://127.0.0.1:\(port.rawValue)/fixture';
                document.addEventListener('securitypolicyviolation', e => {
                  if (e.effectiveDirective === 'connect-src') document.body.dataset.connect = 'blocked';
                  if (e.effectiveDirective === 'img-src') document.body.dataset.image = 'blocked';
                });
                fetch(target, {mode:'no-cors',credentials:'omit'}).catch(() => document.body.dataset.fetch = 'rejected');
                const image = new Image(); image.src = target; document.body.append(image);
                const hint = document.createElement('link'); hint.rel = 'preconnect'; hint.href = target; document.head.append(hint);
                document.body.dataset.isolated = String(self !== top && self.origin === 'null' && !('RTCPeerConnection' in self));
                """, preferredHeight: 180)
        let fixture = try await WidgetFixture(widget)
        try await fixture.waitFor("document.body.dataset.connect === 'blocked' && document.body.dataset.image === 'blocked' && document.body.dataset.fetch === 'rejected'")
        let opaque = try await fixture.bool("document.body.dataset.isolated === 'true'")
        // A speculative connection has no DOM completion event.
        try await Task.sleep(for: .milliseconds(250))
        try expect(opaque && !accepted)
        try expect(!fixture.webView.configuration.websiteDataStore.isPersistent)
    }

    func measuresFixedAndTextContentInPlace() async throws {
        let widget = VisualWidget(title: "Sizes", summary: "Local layout",
            html: "<div><svg width='480' height='90' viewBox='0 0 480 90'></svg></div>",
            css: "body {padding:10px 12px; margin:0 auto} svg,canvas {display:block} p {margin:0;line-height:20px}",
            javascript: "document.body.dataset.bridge = typeof window.webkit?.messageHandlers?.contentSize",
            preferredHeight: 180)
        let fixture = try await WidgetFixture(widget)
        try await fixture.waitForSize { $0 == CGSize(width: 504, height: 110) }
        let noGuestBridge = try await fixture.bool("document.body.dataset.bridge === 'undefined'")
        try expect(noGuestBridge)

        var updates: [CGSize] = []
        fixture.surface.onContentSizeChange = { updates.append($0) }
        _ = try await fixture.bool("document.querySelector('svg').style.cssText = 'max-width:100%;height:auto'; true")
        try await fixture.waitForSize { $0 == CGSize(width: 360, height: 83) }
        _ = try await fixture.bool("document.body.innerHTML = '<canvas width=140 height=60></canvas>'; true")
        try await fixture.waitForSize { $0 == CGSize(width: 164, height: 80) }
        _ = try await fixture.bool("document.body.innerHTML = '<div><p>Hello</p><p>World</p></div>'; true")
        try await fixture.waitForSize { (40...100).contains($0.width) && $0.height == 60 }
        try expect(updates.count == 3)
    }

    // The survey and satellite rows deliberately have the same nonempty, colored base.
    // Neither a successful layout at the final viewport nor nonblank pixels prove tile readiness.
    private func surveyMap(height: Int = 200, overlay: String = "", sources: [VisualWidget.LiveSource] = []) -> VisualWidget {
        .document(name: "survey.html", source: """
            <!doctype html><style>
            body {position:relative} svg,img {display:block;width:100%;height:\(height)px}
            img {position:absolute;inset:0} img:not([src]) {display:none}
            </style><svg viewBox="0 0 100 50" preserveAspectRatio="none">
            <rect width="100" height="50" fill="navy"/><path id="land" d="M0 0H60L40 50H0Z" fill="teal"/></svg>
            \(overlay)
            """, title: "Survey", summary: "Survey coast", preferredHeight: 200, publicationID: UUID(), liveSources: sources)
    }

    func initialSatellitePaint(unavailable: Bool) async throws {
        let tile = VisualWidget.LiveSource(name: "tile", kind: .image, source: "tile.png", refresh: false)
        // Fit immediately on success; deliberately leave the height offer unapplied in the
        // unavailable case so that only the one-second geometry escape hatch could expose it.
        let widget = surveyMap(height: unavailable ? 144 : 200, overlay: """
            <img data-exec-source="tile" alt=""><script>
              addEventListener('exec-source', ({detail}) => {
                if (detail.name === 'tile' && detail.value === null) document.body.dataset.tile = 'unavailable';
              });
            </script>
            """, sources: [tile])
        let row = try await WidgetFixture(widget, rowFit: .init())
        // Start the hold after navigation and the real base map, not at window creation.
        try await row.waitFor("document.readyState === 'complete' && document.querySelector('#land')?.getBoundingClientRect().width > 0 && !document.images[0].hasAttribute('src')")
        try await row.expectHiddenPastFitWatchdog()
        row.surface.deliverLiveSource(tile, value: unavailable ? nil : pixel)
        try await row.expectFirstPaint(unavailable ? "document.body.dataset.tile === 'unavailable' && !document.images[0].hasAttribute('src')" :
            "document.images[0].complete && document.images[0].naturalWidth === 1 && document.images[0].naturalHeight === 1")
    }

    func resumedSatelliteMapWaitsForLayer() async throws {
        let tile = VisualWidget.LiveSource(name: "tile", kind: .image, source: "tile.png", refresh: false)
        let layer = VisualWidget.LiveSource(name: "layer", kind: .script, source: "layer.js", refresh: false)
        let widget = surveyMap(overlay: "<img style='display:none' data-exec-source='tile' alt=''>", sources: [tile, layer])
        let row = try await WidgetFixture(widget, rowFit: .init(), beforeNavigation: { $0.deliverLiveSource(tile, value: nil) })
        try await row.expectFirstPaint("!!document.querySelector('#land') && !document.images[0].hasAttribute('src')")

        let old = row.webView
        row.surface.setExecutionActive(false)
        try expect(old.superview == nil)
        row.surface.deliverLiveSource(tile, value: pixel)
        try await row.resume()
        try expect(row.webView !== old)
        // Both the previous fit and an actual loaded tile are available, but this map
        // only paints the satellite layer via its source-backed drawing library.
        try await row.waitFor("document.images[0]?.complete && document.images[0].naturalWidth === 1 && !document.querySelector('canvas')")
        try await row.expectHiddenPastFitWatchdog()
        row.surface.deliverLiveSource(layer, value: """
            const tile = document.images[0];
            tile.decode().then(() => {
              const canvas = document.createElement('canvas'); canvas.width = canvas.height = 1;
              canvas.style.cssText = 'position:absolute;inset:0;width:100%;height:100%';
              canvas.getContext('2d').drawImage(tile, 0, 0); document.body.append(canvas);
            });
            """)
        try await row.expectFirstPaint("document.querySelector('canvas')?.getBoundingClientRect().width > 0")
        let rgba = try await row.snapshotSamples()
        try expect(rgba[4..<8].elementsEqual([10, 20, 30, 255])) // Satellite pixel, not the underlying SVG.
    }

    func baseMapDoesNotWaitForOrdinaryLiveData() async throws {
        let text = VisualWidget.LiveSource(name: "note", kind: .text, source: "note.txt", refresh: true)
        let stream = VisualWidget.LiveSource(name: "feed", kind: .stream, source: "https://example.org/station", refresh: false)
        for inputs in [[], [stream], [text]] {
            let row = try await WidgetFixture(surveyMap(sources: inputs), rowFit: .init())
            try await row.expectFirstPaint("document.querySelector('#land')?.getBoundingClientRect().width > 0")
        }
    }

    func fittedRowRevealsAtMeasuredHeight() async throws {
        _ = NSApplication.shared
        let widget = VisualWidget.document(name: "responsive.html", source: """
            <!doctype html><style>article { height: 108px } @media(min-width:400px) { article { height: 32px } }</style>
            <article>Ready</article>
            """, title: "Responsive", summary: "Summary, not a loading placeholder", preferredHeight: 200)
        let bounds = NSRect(x: 0, y: 0, width: 360, height: 200)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let surface = VisualWidgetSurface(widget: widget, rowFit: .init())
        surface.frame = bounds
        window.contentView = surface
        guard let web = surface.subviews.compactMap({ $0 as? WKWebView }).first else {
            throw CheckFailure(description: "Missing fitted renderer")
        }
        try expect(!surface.subviews.contains { $0 is NSTextField })
        func wait(_ description: String, for condition: () -> Bool) async throws {
            for _ in 0..<300 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CheckFailure(description: description)
        }
        try expect(web.isHidden)
        try await wait("No initial measurement at the preferred height") {
            !web.isLoading && surface.measuredContentSize?.height == 108
        }
        try expect(web.isHidden)
        // A width change overtakes the first height offer before the row can adopt it.
        window.setContentSize(CGSize(width: 440, height: 108))
        try await wait("No measurement at the new width") { surface.measuredContentSize?.height == 32 }
        try expect(web.isHidden)
        window.setContentSize(CGSize(width: 440, height: 48)) // Host applies its floor.
        try await wait("Fitted widget did not reveal") { !web.isHidden }
        window.setContentSize(bounds.size)
        try await wait("No live measurement after reveal") { surface.measuredContentSize?.height == 108 }
        try expect(!web.isHidden)
    }

    func publishedGridMeasuresAtAvailableWidth() async throws {
        let source = """
            <!doctype html><style>
            body {margin:0;padding:0;display:grid;grid-template-columns:repeat(auto-fit,minmax(140px,1fr));gap:8px}
            article {height:60px}
            </style><article>Fold</article><article>Sew</article><article>Glue</article><article>Press</article>
            """
        let fixture = try await WidgetFixture(.document(name: "bookbinding.html", source: source,
            title: "Bookbinding", summary: "Four steps", preferredHeight: 400))
        try await fixture.waitForSize { $0.height == 128 } // Two columns at 360, not the fit-content probe's one.
        fixture.window.setContentSize(CGSize(width: 360, height: 80))
        try await fixture.waitFor("innerHeight === 80 && (scrollTo(0, 40), scrollY === 40)")
        fixture.window.setContentSize(CGSize(width: 600, height: 200))
        try await fixture.waitForSize { $0.height == 60 }
        _ = try await fixture.bool("document.body.append(document.createElement('article')); true")
        try await fixture.waitForSize { $0.height == 128 }
        _ = try await fixture.bool("document.body.lastElementChild.remove(); true")
        try await fixture.waitForSize { $0.height == 60 }

        // A published fragment without a doctype uses WebKit's quirks scroller,
        // whose scrollHeight includes the viewport even when the grid is short.
        let fragment = try await WidgetFixture(.document(name: "fragment.html",
            source: source.replacingOccurrences(of: "<!doctype html>", with: ""),
            title: "Bookbinding", summary: "Four steps", preferredHeight: 400))
        try await fragment.waitForSize { $0.height == 128 }
    }

    func responsiveMeasurementSettlesAndTracksChanges() async throws {
        let widget = VisualWidget(title: "Fluid", summary: "Viewport-relative chart",
            html: "<div></div>", css: "body {padding:0} div {width:80vw;height:50vh}", javascript: "", preferredHeight: 180)
        let fixture = try await WidgetFixture(widget)
        try await fixture.waitForSize { $0 == CGSize(width: 288, height: 100) }
        var updates = 0
        fixture.surface.onContentSizeChange = { size in
            updates += 1
            fixture.window.setContentSize(CGSize(width: fixture.surface.bounds.width, height: size.height))
        }
        defer { fixture.surface.onContentSizeChange = nil }
        fixture.window.setContentSize(CGSize(width: 400, height: 240))
        try await fixture.waitForSize { $0 == CGSize(width: 320, height: 120) }
        try await fixture.waitFor("innerWidth === 400 && innerHeight === 120")
        try await Task.sleep(for: .milliseconds(500))
        try expect(updates == 1)
        _ = try await fixture.bool("document.querySelector('div').style.height = 'calc(100vh + 8px)'; true")
        try await fixture.waitFor("innerHeight === 128")
        try await Task.sleep(for: .milliseconds(350))
        try expect(updates == 2 && fixture.surface.bounds.height == 128)
        _ = try await fixture.bool("document.querySelector('div').style.width = '20000px'; true")
        try await fixture.waitForSize { $0.width == 4096 }
    }

    func legacyRenderErrorClearsVisibleContent() async throws {
        let widget = VisualWidget(title: "Example", summary: "Change < 2% & stable.", html: "<p>Rendering</p>", css: "",
            javascript: "document.documentElement.dataset.attempted = 'yes'; throw new Error('test fixture')", preferredHeight: 180)
        let fixture = try await WidgetFixture(widget)
        try await fixture.waitFor("document.documentElement.dataset.attempted === 'yes' && document.body.innerText.trim() === ''")
        try expect(fixture.surface.accessibilityHelp() == widget.summary)
    }

    func dormantAndFailedSurfacesStayBlank() throws {
        _ = NSApplication.shared
        let widget = VisualWidget.document(name: "chart.html", source: "<p>Chart</p>", title: "Trend", summary: "Rising", preferredHeight: 180)
        let surface = VisualWidgetSurface(widget: widget, initiallyActive: false)
        surface.frame.size = CGSize(width: 360, height: 180)
        func expectBlank() throws {
            try expect(!surface.subviews.contains { $0 is WKWebView || $0 is NSTextField })
            try expect(surface.measuredContentSize == nil)
            try expect(surface.accessibilityLabel() == widget.title && surface.accessibilityHelp() == widget.summary)
        }
        try expectBlank()

        var failures = 0, sizeChanges = 0
        surface.onRenderFailure = { failures += 1 }
        surface.onContentSizeChange = { _ in sizeChanges += 1 }
        surface.setExecutionActive(true)
        guard let web = surface.subviews.compactMap({ $0 as? WKWebView }).first else { throw CheckFailure(description: "Missing renderer") }
        // Fail before navigation can measure anything, without killing a WebKit process.
        surface.webViewWebContentProcessDidTerminate(web)
        surface.setExecutionActive(true)
        try expect(failures == 1 && sizeChanges == 0)
        try expectBlank()
    }
}

/// Test-only frame observation in an isolated content world. No page-world message
/// handler, reply, production test hook, user events, screen capture, or visible window.
@MainActor private final class WidgetFixture {
    private final class FrameProbe: NSObject, WKScriptMessageHandler {
        var frame: WKFrameInfo?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if !message.frameInfo.isMainFrame, message.frameInfo.request.url == VisualWidgetDocument.frame { frame = message.frameInfo }
        }
    }

    let window: NSWindow
    let surface: VisualWidgetSurface
    private(set) var webView: WKWebView
    private var frame: WKFrameInfo
    private static let world = WKContentWorld.world(name: "VisualWidgetTest")

    init(_ widget: VisualWidget, rowFit: VisualWidgetSurface.RowFit? = nil, simulateExposedTransport: Bool = false,
         beforeNavigation: (VisualWidgetSurface) -> Void = { _ in },
         accentColor: @escaping @MainActor () -> NSColor = { .controlAccentColor }) async throws {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 360, height: 200)
        window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        surface = VisualWidgetSurface(widget: widget, rowFit: rowFit, accentColor: accentColor)
        surface.frame = bounds
        window.contentView = surface
        (webView, frame) = try await Self.loadedGuest(in: surface, waitForReveal: rowFit == nil,
            simulateExposedTransport: simulateExposedTransport, beforeNavigation: beforeNavigation)
    }

    func resume() async throws {
        surface.setExecutionActive(true)
        (webView, frame) = try await Self.loadedGuest(in: surface, waitForReveal: false)
    }

    private static func loadedGuest(in surface: VisualWidgetSurface, waitForReveal: Bool, simulateExposedTransport: Bool = false,
                                    beforeNavigation: (VisualWidgetSurface) -> Void = { _ in }) async throws -> (WKWebView, WKFrameInfo) {
        guard let view = surface.subviews.compactMap({ $0 as? WKWebView }).first else {
            throw CheckFailure(description: "No widget web view")
        }
        let probe = FrameProbe()
        let controller = view.configuration.userContentController
        let testWorld = world
        if simulateExposedTransport {
            // Marker only, not a transport: the guard checks API presence and
            // must leave even authored head markup unparsed when it fails.
            controller.addUserScript(WKUserScript(source: "if (self !== top) self.WebTransport = null",
                                                  injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        controller.add(probe, contentWorld: testWorld, name: "frame")
        controller.addUserScript(WKUserScript(source: "if (self !== top) webkit.messageHandlers.frame.postMessage(0)",
                                             injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: testWorld))
        defer { controller.removeScriptMessageHandler(forName: "frame", contentWorld: testWorld) }
        beforeNavigation(surface)
        for _ in 0..<500 {
            if let loaded = probe.frame, !view.isLoading, !waitForReveal || !view.isHidden { return (view, loaded) }
            if view.superview == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CheckFailure(description: "Isolated widget frame did not finish loading")
    }

    func expectHiddenPastFitWatchdog() async throws {
        let deadline = ContinuousClock.now + .milliseconds(1250)
        repeat {
            guard webView.superview === surface, webView.isHidden else {
                throw CheckFailure(description: "Base map exposed while the satellite layer was pending")
            }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        try expect(webView.isHidden)
    }

    func expectFirstPaint(_ ready: String) async throws {
        try await SessionLifecycleTests.wait("map row to reveal") { !self.webView.isHidden && self.webView.window === self.window }
        // Inspect at first observed visibility; don't give the guest another wait to catch up.
        guard try await bool(ready) else { throw CheckFailure(description: "Guest revealed before: \(ready)") }
    }

    // Sample the center of each horizontal third in premultiplied sRGB RGBA.
    func snapshotSamples() async throws -> [UInt8] {
        guard let image = try await surface.inspectionSnapshot(of: webView),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw CheckFailure(description: "Missing widget image") }
        var rgba = [UInt8](repeating: 0, count: 12)
        try rgba.withUnsafeMutableBytes { pixels in
            guard let context = CGContext(data: pixels.baseAddress, width: 3, height: 1, bitsPerComponent: 8, bytesPerRow: 12,
                                          space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw CheckFailure(description: "Cannot sample widget pixels") }
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(cg, in: CGRect(x: 0, y: 0, width: 3, height: 1))
        }
        return rgba
    }

    func string(_ expression: String) async throws -> String {
        try await webView.evaluateJavaScript(expression, in: frame, contentWorld: Self.world) as? String ?? ""
    }
    func bool(_ expression: String) async throws -> Bool {
        try await webView.evaluateJavaScript(expression, in: frame, contentWorld: Self.world) as? Bool == true
    }
    func waitForSize(_ matches: (CGSize) -> Bool) async throws {
        for _ in 0..<150 {
            if let size = surface.measuredContentSize, matches(size) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CheckFailure(description: "Unexpected measured widget size: \(String(describing: surface.measuredContentSize))")
    }

    func waitFor(_ condition: String) async throws {
        for _ in 0..<100 {
            if try await bool(condition) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CheckFailure(description: "Widget did not satisfy: \(condition)")
    }
}
