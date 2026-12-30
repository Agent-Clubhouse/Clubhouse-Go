import SwiftUI
import WebKit
import ClubhouseTransport

/// One view per verified version. A reload always gets a fresh origin, website data store and nonce.
@MainActor struct CompanionAgentArtifactSandboxView: UIViewRepresentable {
    typealias Worksheet = @MainActor (AnnexAgentArtifact.Operation) async throws -> AnnexJSON
    let snapshot: CompanionAgentArtifactSnapshot
    let worksheet: Worksheet
    var capture: UUID?
    var captured: @MainActor (UUID, Data?) -> Void = { _, _ in }
    var zoomReset = 0
    /// While on, a tap reports what is under it instead of reaching the page. Scrolling and zooming still work.
    var commenting = false
    /// Shows where the open draft points.
    var marksObservation = false
    var observed: @MainActor (CompanionArtifactAnchor) -> Void = { _ in }
    var changes: @MainActor () -> AsyncStream<AnnexAgentArtifact.Change>? = { nil }
    var ready: @MainActor () -> Void = {}
    var zoomed: @MainActor (Bool) -> Void = { _ in }
    var external: @MainActor (URL) -> Void = { _ in }
    var remote: @MainActor () -> Void = {}
    var failed: @MainActor () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView { context.coordinator.mount() }
    func updateUIView(_ view: WKWebView, context: Context) {
        let owner = context.coordinator
        if owner.lastZoomReset != zoomReset {
            owner.lastZoomReset = zoomReset
            view.scrollView.setZoomScale(owner.initialScale, animated: true)
        }
        if let capture { owner.capture(capture) }
        owner.setCommenting(commenting, marks: marksObservation)
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { coordinator.retire() }

    /// WebKit retains handlers. Keep only a weak link to the UI owner and retire its rules on MainActor (#1129).
    @MainActor final class Proxy: NSObject, WKURLSchemeHandler, WKScriptMessageHandlerWithReply {
        weak var owner: Coordinator?
        let identifier: String = "agent-artifact-" + UUID().uuidString
        nonisolated deinit {
            Task { @MainActor [identifier] in
                try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: identifier)
            }
        }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let owner, owner.webView === webView, !owner.retired,
                  let csp = owner.csp, let (response, bytes) = owner.policy.response(
                    for: task.request, snapshot: owner.page.snapshot, csp: csp) else {
                task.didFailWithError(URLError(.noPermissionsToReadFile))
                return
            }
            task.didReceive(response)
            task.didReceive(bytes)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            guard let owner, !owner.retired, let view = owner.webView, message.webView === view,
                  message.frameInfo.isMainFrame, message.frameInfo.request.url == owner.policy.entryURL,
                  let text = message.body as? String,
                  let action = try? owner.policy.message(text) else { replyHandler(nil, "Denied"); return }
            // The page's handler can only perform worksheet operations, even with a valid nonce.
            switch (message.name, action) {
            case ("artifactNavigation", .remote) where message.world == .defaultClient:
                owner.page.remote()
                replyHandler(nil, nil)
            case ("artifactNavigation", .link(let url)) where message.world == .defaultClient:
                owner.page.external(url)
                replyHandler(nil, nil)
            case ("worksheet", .worksheet(let operation)) where message.world == .page:
                guard owner.pending.count < 16 else { replyHandler(nil, "Busy"); return }
                let id = UUID()
                owner.pending[id] = Task { [weak owner] in
                    defer { owner?.pending[id] = nil }
                    do {
                        guard let owner, !owner.retired else { throw CancellationError() }
                        try Task.checkCancellation()
                        let reply = try await owner.page.worksheet(operation)
                        let data = try AnnexAgentArtifact.Operation.encode(operation.reply(reply))
                        guard !owner.retired, !Task.isCancelled, data.count <= AnnexAgentArtifact.caps.envelopeBytes else {
                            throw CancellationError()
                        }
                        replyHandler(String(decoding: data, as: UTF8.self), nil)
                    } catch AnnexTransportError.forbidden {
                        replyHandler(nil, "Denied")
                    } catch {
                        // Never surface NSError descriptions, host messages, paths or URLs to the guest.
                        replyHandler(nil, "Worksheet unavailable")
                    }
                }
            default:
                replyHandler(nil, "Denied")
            }
        }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, UIScrollViewDelegate {
        let page: CompanionAgentArtifactSandboxView
        let policy = CompanionAgentArtifactPolicy()
        private let proxy = Proxy()
        weak var webView: WKWebView?
        private(set) var csp: String?
        private(set) var retired = false
        private(set) var loaded = false
        private var admitted = false
        private var lastCapture: UUID?
        private var lastRevision: Int?
        private var setup: Task<Void, Never>?
        private var watchdog: Task<Void, Never>?
        private var zoomTask: Task<Void, Never>?
        private var events: Task<Void, Never>?
        private var observation: Task<Void, Never>?
        private var observationID: UUID?
        private var commentSurface: UIView?
        private var commentMarker: UIImageView?
        private var markedPoint = CGPoint.zero
        var pending: [UUID: Task<Void, Never>] = [:]
        var lastZoomReset: Int
        var initialScale: CGFloat = 1

        init(_ page: CompanionAgentArtifactSandboxView) {
            self.page = page
            lastZoomReset = page.zoomReset
        }

        /// On iOS 27.3, sandbox allow-scripts alone runs the relative script and stylesheet but fetch('./data.json')
        /// rejects. With allow-same-origin the fetch succeeds. Each mount has its own random .invalid authority,
        /// nonpersistent data store and manifest-only handler. Nothing is served from an Annex origin.
        func mount(sameOrigin: Bool = true) -> WKWebView {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.preferences.javaScriptCanOpenWindowsAutomatically = false
            config.preferences.isTextInteractionEnabled = false
            config.preferences.isElementFullscreenEnabled = false
            config.dataDetectorTypes = []
            config.allowsAirPlayForMediaPlayback = false
            config.allowsPictureInPictureMediaPlayback = false
            config.mediaTypesRequiringUserActionForPlayback = .all
            config.ignoresViewportScaleLimits = true
            config.userContentController = WKUserContentController()
            proxy.owner = self
            config.setURLSchemeHandler(proxy, forURLScheme: CompanionAgentArtifactPolicy.scheme)
            config.userContentController.addScriptMessageHandler(proxy, contentWorld: .page, name: "worksheet")
            config.userContentController.addUserScript(.init(source: policy.guardScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            config.userContentController.addScriptMessageHandler(proxy, contentWorld: .defaultClient, name: "artifactNavigation")
            config.userContentController.addUserScript(.init(source: policy.navigationScript, injectionTime: .atDocumentStart,
                                                            forMainFrameOnly: true, in: .defaultClient))
            let view = WKWebView(frame: .zero, configuration: config)
            view.accessibilityIdentifier = "agent-artifact-web"
            view.allowsLinkPreview = false
            view.navigationDelegate = self
            // The shared deny delegate also refuses open panels, media, permission requests and context menus.
            view.uiDelegate = CompanionHTMLSandbox.RetiredDelegate.shared
            view.scrollView.delegate = self
            CompanionHTMLSandbox.configureZoom(on: view.scrollView)
            webView = view
            // SwiftUI may coalesce several state updates per frame. Deliver every data event directly.
            if let changes = page.changes() {
                let id = page.snapshot.manifest.artifactId
                events = Task { [weak self] in
                    for await change in changes where change.artifactId == id {
                        guard let self, !retired, !Task.isCancelled else { return }
                        switch change.action {
                        case .data, .cleared: notify(change.dataRevision)
                        case .deleted: retire(); return
                        case .published, .comments: break
                        }
                    }
                }
            }
            setup = Task { [weak self] in
                guard let self else { return }
                do {
                    guard let rules = try await WKContentRuleListStore.default().compileContentRuleList(
                        forIdentifier: proxy.identifier, encodedContentRuleList: policy.rules()),
                        let html = page.snapshot.files[AnnexAgentArtifact.entry],
                        let source = String(data: html, encoding: .utf8), !retired else { throw AnnexTransportError.malformedResponse }
                    view.configuration.userContentController.add(rules)
                    // WebKit's HTML tokenizer handles comments, raw-text elements, quoting and line endings.
                    // A detached template in the initial empty document never executes or connects its contents.
                    let blocks = try await view.callAsyncJavaScript(Self.parseBlocks, arguments: ["source": source],
                                                                    contentWorld: .defaultClient)
                    guard !retired, let blocks = blocks as? [String: [String]],
                          let scripts = blocks["scripts"], let styles = blocks["styles"] else { throw AnnexTransportError.malformedResponse }
                    csp = try CompanionAgentArtifactPolicy.csp(scripts: scripts, styles: styles, sameOrigin: sameOrigin)
                    view.load(URLRequest(url: policy.entryURL, cachePolicy: .reloadIgnoringLocalCacheData))
                } catch { fail() }
            }
            watchdog = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                self?.fail()
            }
            return view
        }

        private static let parseBlocks = #"""
        const template = document.createElement('template');
        template.innerHTML = source;
        const scripts = [], styles = [];
        for (const element of template.content.querySelectorAll('script:not([src]),style')) {
          const type = (element.getAttribute('type') || '').toLowerCase().split(';')[0].trim();
          if (element.localName === 'style') styles.push(element.textContent);
          else if (!element.hasAttribute('href') && !element.hasAttribute('xlink:href') &&
                   (!type || type === 'module' || /^(text|application)\/(x-)?(java|ecma)script$/.test(type))) {
            scripts.push(element.textContent);
          }
        }
        return {scripts,styles};
        """#

        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard !retired, !admitted, csp != nil, action.targetFrame?.isMainFrame == true,
                  action.request.httpMethod == "GET", action.request.url == policy.entryURL,
                  !action.shouldPerformDownload else { decisionHandler(.cancel); return }
            admitted = true
            decisionHandler(.allow)
        }

        func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(!retired && admitted && response.isForMainFrame && response.response.url == policy.entryURL
                && response.canShowMIMEType && response.response.mimeType == "text/html" ? .allow : .cancel)
        }
        func webView(_ view: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            guard !retired, view.url == policy.entryURL else { return }
            loaded = true
            watchdog?.cancel()
            CompanionHTMLSandbox.configureZoom(on: view.scrollView)
            initialScale = view.scrollView.zoomScale
            if let lastRevision { sendReset(lastRevision) }
            page.ready()
        }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if !loaded { fail() }
        }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail() }
        func webViewWebContentProcessDidTerminate(_ view: WKWebView) { fail() }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard loaded, !retired else { return }
            placeMarker()
            zoomTask?.cancel()
            let zoomed = scrollView.zoomScale > initialScale + 0.01
            zoomTask = Task { [weak self] in
                guard let self, !retired, !Task.isCancelled else { return }
                page.zoomed(zoomed)
            }
        }

        /// Export pixels from the viewport only. No active HTML, Javascript or worksheet backing store leaves the viewer.
        func capture(_ id: UUID) {
            guard id != lastCapture, !retired, loaded, let webView else { return }
            lastCapture = id
            webView.takeSnapshot(with: nil) { [weak self] image, _ in
                guard let self, !retired else { return }
                page.captured(id, image?.pngData())
            }
        }

        /// The tap surface is a plain native view above the page inside its scroll view. The page never sees these touches,
        /// and nothing is added to either script world while comment mode is on.
        func setCommenting(_ commenting: Bool, marks: Bool) {
            guard !retired, let scroll = webView?.scrollView else { return }
            if commenting, commentSurface == nil {
                let surface = UIView(frame: CGRect(x: -10_000, y: -10_000, width: 200_000, height: 1_000_000))
                surface.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(commentTap)))
                scroll.addSubview(surface)
                commentSurface = surface
            } else if !commenting, let surface = commentSurface {
                surface.removeFromSuperview()
                commentSurface = nil
                cancelObservation()
            }
            if !marks { commentMarker?.removeFromSuperview(); commentMarker = nil }
        }

        @objc private func commentTap(_ tap: UITapGestureRecognizer) {
            guard let scroll = webView?.scrollView, scroll.zoomScale > 0 else { return }
            let point = tap.location(in: scroll)
            observe(CGPoint(x: point.x / scroll.zoomScale, y: point.y / scroll.zoomScale))
        }

        /// Reports the element at a document point, or the point itself when the page has nothing there or doesn't answer.
        func observe(_ page: CGPoint) {
            guard !retired, loaded, let webView else { return }
            cancelObservation()
            let id = UUID()
            observationID = id
            markedPoint = page
            showMarker()
            let scroll = webView.scrollView
            let fallback = CompanionArtifactAnchor.viewportPoint(x: page.x - scroll.contentOffset.x / scroll.zoomScale,
                                                                 y: page.y - scroll.contentOffset.y / scroll.zoomScale)
            webView.callAsyncJavaScript(CompanionAgentArtifactPolicy.anchorObservation,
                                        arguments: ["pageX": Double(page.x), "pageY": Double(page.y)],
                                        in: nil, in: .defaultClient) { [weak self] result in
                let value = try? result.get()
                self?.report(CompanionArtifactAnchor(observation: value) ?? fallback, for: id)
            }
            // A page stuck in its own script can't answer. The comment still opens.
            observation = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                self?.report(fallback, for: id)
            }
        }
        private func report(_ anchor: CompanionArtifactAnchor, for id: UUID) {
            guard !retired, observationID == id else { return }
            cancelObservation()
            page.observed(anchor)
        }
        private func cancelObservation() {
            observationID = nil
            observation?.cancel()
            observation = nil
        }

        private func showMarker() {
            guard let commentSurface else { return }
            let marker = commentMarker ?? UIImageView(image: UIImage(systemName: "mappin.circle.fill")?
                .withConfiguration(UIImage.SymbolConfiguration(paletteColors: [.white, .tintColor])
                    .applying(UIImage.SymbolConfiguration(pointSize: 26))))
            if marker.superview !== commentSurface { commentSurface.addSubview(marker) }
            marker.isAccessibilityElement = false
            commentMarker = marker
            placeMarker()
        }
        private func placeMarker() {
            guard let commentSurface, let commentMarker, let scale = webView?.scrollView.zoomScale else { return }
            commentMarker.center = CGPoint(x: markedPoint.x * scale - commentSurface.frame.minX,
                                           y: markedPoint.y * scale - commentSurface.frame.minY)
        }

        func notify(_ revision: Int) {
            guard !retired, revision >= 0 else { return }
            lastRevision = revision
            if loaded { sendReset(revision) }
        }
        private func sendReset(_ revision: Int) {
            webView?.callAsyncJavaScript("window.__clubhouseReset(revision)", arguments: ["revision": revision], in: nil, in: .page,
                                         completionHandler: nil)
        }

        private func fail() {
            guard !retired else { return }
            retire()
            page.failed()
        }
        func retire() {
            guard !retired else { return }
            retired = true
            proxy.owner = nil
            events?.cancel()
            setup?.cancel()
            watchdog?.cancel()
            zoomTask?.cancel()
            cancelObservation()
            commentSurface?.removeFromSuperview()
            commentSurface = nil
            commentMarker = nil
            for task in pending.values { task.cancel() }
            pending.removeAll()
            webView?.configuration.userContentController.removeScriptMessageHandler(forName: "worksheet", contentWorld: .page)
            webView?.configuration.userContentController.removeScriptMessageHandler(forName: "artifactNavigation", contentWorld: .defaultClient)
            webView?.navigationDelegate = CompanionHTMLSandbox.RetiredDelegate.shared
            webView?.scrollView.delegate = nil
            webView?.stopLoading()
            // Rules and hardening remain in force while UIKit transitions the old view offscreen.
        }
    }
}
