import ClubhouseTransport
import SwiftUI
import WebKit

/// Review-gated iOS mapping. Never shares the app's bridge, persistent website data or file access.
@MainActor struct CompanionHTMLSandbox: UIViewRepresentable {
    let source: String
    let stopped: @MainActor (String) -> Void
    var ownerID = UUID()
    var zoomResetToken: Int = 0
    var onZoomScaleChange: (@MainActor @Sendable (CGFloat) -> Void)? = nil
    /// Files beside the page, for a page opened from the desktop. Without it the page is a single document.
    var siblings: Siblings? = nil
    /// WebKit ended the page's process. The page is already retired; without this, `stopped` is told instead.
    var terminated: (@MainActor (String) -> Void)? = nil
    /// The app is inactive, so iOS may freeze the page. Its time limits hold still until the app is active again.
    var paused = false
    struct Siblings {
        let source: CompanionHTMLSiblingSource
        /// A link the person tapped, resolved to a real desktop path inside the page's folder. The page itself never navigates.
        let open: @MainActor (Result<String, any Error>) -> Void
    }
    func makeCoordinator() -> Coordinator { Coordinator(ownerID: ownerID, stopped: stopped, terminated: terminated, onZoomScaleChange: onZoomScaleChange, siblings: siblings) }
    func makeUIView(context: Context) -> WKWebView { Self.makeWebView(coordinator: context.coordinator) }
    static func configureZoom(on scrollView: UIScrollView) {
        let minScale = CGFloat(CompanionHTMLZoom.minimumScale)
        let maxScale = CGFloat(CompanionHTMLZoom.maximumScale)
        if scrollView.minimumZoomScale != minScale { scrollView.minimumZoomScale = minScale }
        if scrollView.maximumZoomScale != maxScale { scrollView.maximumZoomScale = maxScale }
        if !scrollView.bouncesZoom { scrollView.bouncesZoom = true }
        if scrollView.decelerationRate != .normal { scrollView.decelerationRate = .normal }
    }
    static func makeWebView(coordinator: Coordinator, scripts: Bool = true, documentHandler: (any WKURLSchemeHandler)? = nil) -> WKWebView {
        // A chat card's page never runs scripts, whatever the caller asks for.
        let scripts = scripts && coordinator.document.stylesheets == nil
        if scripts { CompanionHTMLThumbnail.admitForeground(coordinator) }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isTextInteractionEnabled = false // Source supplies selection/copy; no rendered edit/share menus.
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.dataDetectorTypes = []
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.defaultWebpagePreferences.allowsContentJavaScript = scripts
        configuration.ignoresViewportScaleLimits = scripts
        configuration.userContentController = WKUserContentController()
        configuration.userContentController.addUserScript(.init(source: CompanionHTMLPreviewPolicy.disableRealtime, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if scripts, coordinator.openSibling != nil {
            configuration.userContentController.addUserScript(.init(source: CompanionHTMLPreviewPolicy.retargetTappedLinks, injectionTime: .atDocumentStart,
                                                                    forMainFrameOnly: true, in: .world(name: "clubhouse-html-links")))
        }
        configuration.setURLSchemeHandler(documentHandler ?? coordinator.document, forURLScheme: CompanionHTMLPreviewPolicy.scheme)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = coordinator; view.uiDelegate = coordinator
        if scripts {
            // Do not implement viewForZooming(in:) on Coordinator so WKScrollView's internal delegate keeps pinch-to-zoom.
            view.scrollView.delegate = coordinator
            Self.configureZoom(on: view.scrollView)
        }
        view.allowsLinkPreview = false
        view.accessibilityIdentifier = "companion-html-preview"
        coordinator.webView = view
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onZoomScaleChange = onZoomScaleChange
        if context.coordinator.lastZoomResetToken != zoomResetToken {
            context.coordinator.lastZoomResetToken = zoomResetToken
            context.coordinator.resetZoom(animated: true)
        }
        context.coordinator.setPaused(paused)
        context.coordinator.update(source: source)
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { coordinator.retire() }

    @MainActor final class Document: NSObject, WKURLSchemeHandler {
        /// One sibling request WebKit is still waiting on.
        private struct SiblingRequest {
            let id = UUID()
            let task: any WKURLSchemeTask
        }
        var url: URL?
        var data: Data?
        var csp = ""
        var served = false
        var retiredRuleIdentifiers: [String] = []
        var origin: CompanionHTMLSiblingOrigin?
        let siblings: CompanionHTMLSiblingLoader?
        /// Set only for a chat card's page: the only files it may have. It never has `siblings`.
        let stylesheets: CompanionHTMLStylesheets?
        private var requests: [ObjectIdentifier: SiblingRequest] = [:]
        init(siblings: CompanionHTMLSiblingLoader? = nil, stylesheets: CompanionHTMLStylesheets? = nil) {
            self.siblings = stylesheets == nil ? siblings : nil; self.stylesheets = stylesheets
        }
        // The configuration retains this scheme handler at least as long as its WKWebView.
        // Never isolated deinit: iOS 26.0 aborts releasing one inside a task-local scope (#1129).
        nonisolated deinit {
            Task { @MainActor [retiredRuleIdentifiers, requests] in
                for identifier in retiredRuleIdentifiers { WKContentRuleListStore.default().removeContentRuleList(forIdentifier: identifier) { _ in } }
                withExtendedLifetime(requests) {}
            }
        }
        func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
            if served, urlSchemeTask.request.url != url, let siblings, let origin, urlSchemeTask.request.httpMethod == "GET",
               let requested = urlSchemeTask.request.url, let path = origin.relativePath(for: requested) {
                serve(path, at: requested, from: siblings, to: urlSchemeTask); return
            }
            if served, let stylesheets, let origin, urlSchemeTask.request.httpMethod == "GET", let requested = urlSchemeTask.request.url,
               let path = origin.relativePath(for: requested), let asset = stylesheets.assets[path] {
                let answer = asset.response(range: nil)
                guard let response = HTTPURLResponse(url: requested, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers) else {
                    urlSchemeTask.didFailWithError(URLError(.badServerResponse)); return
                }
                urlSchemeTask.didReceive(response); urlSchemeTask.didReceive(answer.body); urlSchemeTask.didFinish(); return
            }
            guard !served, let url, urlSchemeTask.request.url == url, urlSchemeTask.request.httpMethod == "GET", let data,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": csp, "Referrer-Policy": "no-referrer", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"
                  ]) else { urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile)); return }
            served = true
            urlSchemeTask.didReceive(response); urlSchemeTask.didReceive(data); urlSchemeTask.didFinish()
        }
        func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
            guard let request = requests.removeValue(forKey: ObjectIdentifier(urlSchemeTask)) else { return }
            siblings?.cancel(request.id)
        }
        private func serve(_ path: String, at url: URL, from siblings: CompanionHTMLSiblingLoader, to task: any WKURLSchemeTask) {
            // WebKit raises an exception for any call on a task it has stopped, so only a request still listed here is
            // ever answered, and it leaves the list first.
            let key = ObjectIdentifier(task), request = SiblingRequest(task: task)
            requests[key] = request
            siblings.load(path, id: request.id) { [weak self] result in
                guard let self, self.requests[key]?.id == request.id else { return }
                self.requests[key] = nil
                guard case .success(let asset) = result else { task.didFailWithError(URLError(.noPermissionsToReadFile)); return }
                let answer = asset.response(range: task.request.value(forHTTPHeaderField: "Range"))
                guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers) else {
                    task.didFailWithError(URLError(.badServerResponse)); return
                }
                task.didReceive(response)
                if !answer.body.isEmpty { task.didReceive(answer.body) }
                task.didFinish()
            }
        }
        /// Ends every unanswered sibling request, for a page that is being replaced or retired.
        func endSiblingRequests() {
            let ending = requests
            requests = [:]
            for request in ending.values {
                siblings?.cancel(request.id)
                request.task.didFailWithError(URLError(.cancelled))
            }
        }
        var siblingRequestCount: Int { requests.count }
    }

    /// Owns no page, callback or view; a lingering retired WKWebView keeps unconditional native denial.
    @MainActor final class RetiredDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
        static let shared = RetiredDelegate()
        private(set) var deniedNavigations = 0
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) { deniedNavigations += 1; decisionHandler(.cancel) }
        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) { decisionHandler(.cancel) }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) { completionHandler(nil) }
        func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
        func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo, completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) { completionHandler(nil) }
        func webView(_ webView: WKWebView, contextMenuForElement elementInfo: WKContextMenuElementInfo, willCommitWithAnimator animator: any UIContextMenuInteractionCommitAnimating) {}
        func webView(_ webView: WKWebView, insertInputSuggestion inputSuggestion: UIInputSuggestion) {}
        // Preserve WebKit's trusted OS security warning; never replace/suppress a Lockdown Mode gate.
        func webView(_ webView: WKWebView, showLockdownModeFirstUseMessage message: String, completionHandler: @escaping (WKDialogResult) -> Void) { completionHandler(.showDefault) }
        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) { completionHandler(.cancelAuthenticationChallenge, nil) }
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) { completionHandler() }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) { completionHandler(false) }
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) { completionHandler(nil) }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, UIScrollViewDelegate {
        let document: Document
        weak var webView: WKWebView?
        let stopped: @MainActor (String) -> Void
        private let terminated: (@MainActor (String) -> Void)?
        var onZoomScaleChange: (@MainActor @Sendable (CGFloat) -> Void)?
        var lastZoomResetToken = 0
        private var lastReportedZoomScale: CGFloat = CGFloat(CompanionHTMLZoom.minimumScale)
        private var pendingZoomScale: CGFloat?
        private var zoomPublishTask: Task<Void, Never>?
        var current: String?
        var allowedInitial: URL?
        var generation = UUID()
        var retired = false
        var watchdog: Task<Void, Never>?
        var heartbeat: Task<Void, Never>?
        var setupWatchdog: Task<Void, Never>?
        var awaitingCommit = false
        var hasCommitted = false
        var pendingProbe: UUID?
        private(set) var paused = false
        private var watchdogDeadline: ContinuousClock.Instant?
        private var setupDeadline: ContinuousClock.Instant?
        /// What was left of each limit when the app went inactive. Going inactive again never adds to it.
        private var watchdogLeft: Duration?
        private var setupLeft: Duration?
        var currentNavigation: WKNavigation?
        nonisolated static let setupWatchdogSeconds: Double = 15
        var ruleIdentifiers: [String] = []
        private var appliedRules: [WKContentRuleList] = []
        typealias RuleCompiler = @MainActor (String, String) async throws -> WKContentRuleList?
        private let compileRules: RuleCompiler
        private(set) var deniedNavigations = 0
        private(set) var deniedPopups = 0
        private(set) var deniedDownloads = 0
        private static weak var active: Coordinator?
        /// Whether this coordinator owns its 15 s setup watchdog and 5 s JS heartbeat, or the caller owns
        /// all launch and render deadlines (only `CompanionHTMLThumbnail.render`).
        enum WatchdogPolicy: Equatable, Sendable {
            case managed
            case callerManaged
        }
        let watchdogs: WatchdogPolicy
        private let ownerID: UUID
        private var admitted = false
        private(set) var openSibling: (@MainActor (Result<String, any Error>) -> Void)?
        private var siblingLink: Task<Void, Never>?
        init(ownerID: UUID = UUID(), stopped: @escaping @MainActor (String) -> Void,
             terminated: (@MainActor (String) -> Void)? = nil,
             onZoomScaleChange: (@MainActor @Sendable (CGFloat) -> Void)? = nil,
             siblings: Siblings? = nil, stylesheets: CompanionHTMLStylesheets? = nil,
             watchdogs: WatchdogPolicy = .managed,
             compileRules: @escaping RuleCompiler = { identifier, source in
                 try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: source)
             }) {
            self.ownerID = ownerID; self.stopped = stopped; self.terminated = terminated; self.onZoomScaleChange = onZoomScaleChange; self.watchdogs = watchdogs; self.compileRules = compileRules
            document = Document(siblings: siblings.map { CompanionHTMLSiblingLoader($0.source) }, stylesheets: stylesheets)
            openSibling = stylesheets == nil ? siblings?.open : nil
        }
        func resetZoom(animated: Bool) {
            guard !retired, let scrollView = webView?.scrollView else { return }
            let minScale = CGFloat(CompanionHTMLZoom.minimumScale)
            CompanionHTMLSandbox.configureZoom(on: scrollView)
            scrollView.setZoomScale(minScale, animated: animated)
            if abs(scrollView.zoomScale - minScale) < 0.001 {
                publishZoomScale(minScale)
            }
        }
        private func publishZoomScale(_ rawScale: CGFloat) {
            guard !retired else { return }
            let clamped = CGFloat(CompanionHTMLZoom.clamped(Double(rawScale)))
            pendingZoomScale = clamped
            guard zoomPublishTask == nil else { return }
            zoomPublishTask = Task { @MainActor [weak self] in
                defer { self?.zoomPublishTask = nil }
                await Task.yield()
                guard let self, !self.retired, let scale = self.pendingZoomScale else { return }
                self.pendingZoomScale = nil
                let minScale = CGFloat(CompanionHTMLZoom.minimumScale)
                let wasShowingPill = CompanionHTMLZoom.shouldShowResetPill(Double(self.lastReportedZoomScale))
                let nowShowingPill = CompanionHTMLZoom.shouldShowResetPill(Double(scale))
                let wasBlockingDismiss = CompanionHTMLZoom.shouldDisableInteractiveDismiss(Double(self.lastReportedZoomScale))
                let nowBlockingDismiss = CompanionHTMLZoom.shouldDisableInteractiveDismiss(Double(scale))
                guard abs(scale - self.lastReportedZoomScale) >= 0.01
                        || wasShowingPill != nowShowingPill
                        || wasBlockingDismiss != nowBlockingDismiss
                        || (scale == minScale && self.lastReportedZoomScale != minScale)
                else { return }
                self.lastReportedZoomScale = scale
                self.onZoomScaleChange?(scale)
            }
        }
        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            // WebKit resets scrollView.maximumZoomScale to its default 5.0 after layout commits; re-apply on zoom begin/end.
            CompanionHTMLSandbox.configureZoom(on: scrollView)
        }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            publishZoomScale(scrollView.zoomScale)
        }
        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            CompanionHTMLSandbox.configureZoom(on: scrollView)
            publishZoomScale(scrollView.zoomScale)
        }
        func update(source: String) {
            guard !retired, current != source else { return }
            if !admitted {
                if let active = Self.active, active !== self {
                    guard active.ownerID == ownerID else { stop("Another HTML preview is active. Close it before opening this page. Source remains available."); return }
                    active.retire()
                }
                Self.active = self; admitted = true
            }
            current = source
            generation = UUID(); let generation = generation
            // The old document still executes until the replacement commits. Preserve its
            // pending probe and original deadline across any number of setup generations.
            heartbeat?.cancel(); heartbeat = nil
            currentNavigation = nil
            document.url = nil; document.data = nil; document.served = false; document.origin = nil
            document.endSiblingRequests()
            siblingLink?.cancel(); siblingLink = nil
            awaitingCommit = true
            armSetupWatchdog()
            // A reused view can still be executing its old document during isolation setup.
            if hasCommitted { ping() }
            Task { [weak self] in
                guard let self, let webView = self.webView else { return }
                do {
                    let stylesheets = self.document.stylesheets
                    let data = try CompanionHTMLPreviewPolicy.document(source, fixedScale: stylesheets?.assets.isEmpty == false)
                    let hasOrigin = self.document.siblings != nil || stylesheets?.assets.isEmpty == false
                    let origin = hasOrigin ? CompanionHTMLSiblingOrigin() : nil
                    let url = origin?.documentURL ?? URL(string: "\(CompanionHTMLPreviewPolicy.scheme)://\(UUID().uuidString)/document")!
                    let identifier = "companion-html-" + UUID().uuidString
                    self.ruleIdentifiers.append(identifier)
                    let rules = try await self.compileRules(identifier, CompanionHTMLPreviewPolicy.rules(documentURL: url, siblings: origin,
                                                                                                                       scope: stylesheets == nil ? .foreground : .stylesheetsOnly))
                    guard !self.retired, self.generation == generation, let rules else {
                        WKContentRuleListStore.default().removeContentRuleList(forIdentifier: identifier) { _ in }
                        return
                    }
                    let controller = webView.configuration.userContentController
                    controller.add(rules) // Add the replacement deny policy before removing its predecessor.
                    for previous in self.appliedRules { controller.remove(previous) }
                    self.appliedRules = [rules]
                    self.document.url = url; self.document.data = data; self.document.csp = stylesheets == nil ? CompanionHTMLPreviewPolicy.csp(siblings: origin) : CompanionHTMLPreviewPolicy.thumbnailCSP(stylesheets: origin); self.document.served = false; self.document.origin = origin
                    self.allowedInitial = url
                    self.currentNavigation = webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
                } catch { guard !self.retired, self.generation == generation else { return }; self.stop("HTML isolation could not be configured. Source remains available.") }
            }
        }
        // Both watchdogs stay off `AnnexClock.after`: the deadline is fixed when armed, so a busy main actor can't extend it.
        func armSetupWatchdog(limit: Duration = .seconds(setupWatchdogSeconds)) {
            setupWatchdog?.cancel(); setupWatchdog = nil
            guard watchdogs == .managed else { return }
            guard !paused else { setupLeft = limit; return }
            let generation = generation
            let deadline = ContinuousClock.now.advanced(by: limit)
            setupDeadline = deadline
            setupWatchdog = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled, !self.retired, self.generation == generation, self.awaitingCommit else { return }
                self.stop("Page stopped: HTML preview setup did not complete within 15 seconds. Source remains available.")
            }
        }
        func armWatchdog(probe: UUID, limit: Duration = .seconds(CompanionHTMLPreviewPolicy.watchdogSeconds)) {
            watchdog?.cancel()
            let deadline = ContinuousClock.now.advanced(by: limit)
            watchdogDeadline = deadline
            watchdog = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled, !self.retired, self.pendingProbe == probe else { return }
                self.stop("Page stopped: the HTML preview did not respond within 5 seconds. Source remains available.")
            }
        }
        /// While paused nothing is asked of the page and no limit runs. Afterwards an unanswered probe or unfinished
        /// setup gets only the time it had left, so a hung page can't win a new deadline.
        func setPaused(_ next: Bool) {
            guard !retired, paused != next else { return }
            paused = next
            if next {
                heartbeat?.cancel(); heartbeat = nil
                if pendingProbe != nil { watchdogLeft = watchdogDeadline.map { ContinuousClock.now.duration(to: $0) } }
                if awaitingCommit { setupLeft = setupDeadline.map { ContinuousClock.now.duration(to: $0) } }
                watchdog?.cancel(); watchdog = nil
                setupWatchdog?.cancel(); setupWatchdog = nil
            } else {
                if awaitingCommit, let setupLeft { armSetupWatchdog(limit: setupLeft) }
                if let pendingProbe, let watchdogLeft { armWatchdog(probe: pendingProbe, limit: watchdogLeft) }
                setupLeft = nil; watchdogLeft = nil
                ping()
            }
        }
        func ping() {
            // A chat card with sibling files has a sandbox that refuses every script, this probe included.
            // Caller-managed thumbnail renders enforce their own deadlines in CompanionHTMLThumbnail.
            guard !retired, !paused, watchdogs == .managed, hasCommitted, pendingProbe == nil, document.stylesheets?.assets.isEmpty != false, let webView else { return }
            let probe = UUID(); pendingProbe = probe
            heartbeat?.cancel(); heartbeat = nil
            // Only an actual outstanding probe has a response deadline. A delayed idle
            // poll is not evidence that the WebContent process failed to respond.
            armWatchdog(probe: probe)
            // Probe identity belongs to the executing document, not the requested source.
            // Commit/retire invalidate it before any late response can affect a new document.
            webView.evaluateJavaScript("globalThis.__clubhousePreviewRealtimeDisabled === true") { [weak self] result, error in
                guard let self, !self.retired, self.pendingProbe == probe else { return }
                // WebKit can fail this call before it reports the same lost process to the delegate.
                if let error = error as? WKError, error.code == .webContentProcessTerminated { self.processEnded(); return }
                guard error == nil, result as? Bool == true else { self.stop("HTML isolation checks failed. Source remains available."); return }
                self.pendingProbe = nil
                self.watchdog?.cancel(); self.watchdog = nil
                guard !self.paused else { return }
                self.heartbeat = AnnexClock.live.after(.seconds(1)) { [weak self] in self?.ping() }
            }
        }
        private func isCurrent(_ navigation: WKNavigation?, in webView: WKWebView) -> Bool {
            if let currentNavigation { return navigation === currentNavigation }
            // Native hosted probes load the admitted document directly without update().
            return document.url != nil && webView.url == document.url
        }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard !retired, isCurrent(navigation, in: webView) else { return }
            if webView.configuration.defaultWebpagePreferences.allowsContentJavaScript {
                CompanionHTMLSandbox.configureZoom(on: webView.scrollView)
                publishZoomScale(webView.scrollView.zoomScale)
            }
            awaitingCommit = false; hasCommitted = true
            setupWatchdog?.cancel(); setupWatchdog = nil
            pendingProbe = nil; watchdog?.cancel(); watchdog = nil
            heartbeat?.cancel(); heartbeat = nil
            ping()
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !retired, isCurrent(navigation, in: webView) else { return }
            if webView.configuration.defaultWebpagePreferences.allowsContentJavaScript {
                CompanionHTMLSandbox.configureZoom(on: webView.scrollView)
                publishZoomScale(webView.scrollView.zoomScale)
            }
            if !hasCommitted { self.webView(webView, didCommit: navigation) }
            else { ping() }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { processEnded() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { stop("This HTML preview couldn't load in isolation. Source remains available.") }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard !retired, !navigationAction.shouldPerformDownload, let initial = allowedInitial,
                  navigationAction.request.url == initial, navigationAction.targetFrame?.isMainFrame == true else {
                deniedNavigations += 1
                if navigationAction.shouldPerformDownload { deniedDownloads += 1 }
                openTappedSibling(navigationAction)
                decisionHandler(.cancel); return
            }
            allowedInitial = nil; decisionHandler(.allow)
        }
        /// The navigation is already refused. A tapped link to a file beside the page may open in the app's own viewer instead.
        private func openTappedSibling(_ action: WKNavigationAction) {
            // A script's `link.click()` is `.linkActivated` too. WebKit reports a button only for a trusted click.
            guard !retired, let openSibling, let siblings = document.siblings, action.navigationType == .linkActivated,
                  !action.buttonNumber.isEmpty, action.sourceFrame.isMainFrame,
                  let url = action.request.url, let path = document.origin?.relativePath(for: url) else { return }
            siblingLink?.cancel()
            siblingLink = Task { [weak self] in
                let result: Result<String, any Error>
                do { result = .success(try await siblings.file(path)) } catch { result = .failure(error) }
                guard let self, !Task.isCancelled, !self.retired else { return }
                openSibling(result)
            }
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(!retired && navigationResponse.isForMainFrame && navigationResponse.response.url == document.url && navigationResponse.canShowMIMEType ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { deniedPopups += 1; return nil }
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) { completionHandler() }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) { completionHandler(false) }
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) { completionHandler(nil) }
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) { completionHandler(nil); stop("File selection is unavailable in this preview. Source remains available.") }
        func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
        func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo, completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) { completionHandler(nil) }
        func webView(_ webView: WKWebView, contextMenuForElement elementInfo: WKContextMenuElementInfo, willCommitWithAnimator animator: any UIContextMenuInteractionCommitAnimating) {}
        func webView(_ webView: WKWebView, insertInputSuggestion inputSuggestion: UIInputSuggestion) {}
        // Preserve WebKit's trusted OS security warning; never replace/suppress a Lockdown Mode gate.
        func webView(_ webView: WKWebView, showLockdownModeFirstUseMessage message: String, completionHandler: @escaping (WKDialogResult) -> Void) { completionHandler(.showDefault) }
        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
        private func processEnded() {
            let reason = "Page stopped: WebKit ended this preview. Source remains available."
            guard let terminated else { stop(reason); return }
            guard !retired else { return }
            retire(); terminated(reason)
        }
        func stop(_ reason: String) { guard !retired else { return }; retire(); stopped(reason) }
        func retire() {
            guard !retired else { return }; retired = true
            generation = UUID(); watchdog?.cancel(); heartbeat?.cancel(); setupWatchdog?.cancel()
            zoomPublishTask?.cancel(); zoomPublishTask = nil; pendingZoomScale = nil; onZoomScaleChange = nil
            watchdog = nil; heartbeat = nil; setupWatchdog = nil
            watchdogDeadline = nil; setupDeadline = nil; watchdogLeft = nil; setupLeft = nil
            pendingProbe = nil; currentNavigation = nil; awaitingCommit = false; hasCommitted = false
            if admitted, Self.active === self { Self.active = nil }
            admitted = false
            allowedInitial = nil
            if webView?.scrollView.delegate === self { webView?.scrollView.delegate = nil }
            webView?.stopLoading()
            // UIKit may retain a transitioning/retired view. Its deny policy must outlive this owner.
            webView?.navigationDelegate = RetiredDelegate.shared; webView?.uiDelegate = RetiredDelegate.shared
            document.data = nil; document.url = nil; document.origin = nil
            document.endSiblingRequests(); document.siblings?.retire()
            siblingLink?.cancel(); siblingLink = nil; openSibling = nil
            document.retiredRuleIdentifiers.append(contentsOf: ruleIdentifiers)
            ruleIdentifiers.removeAll(); appliedRules.removeAll(); current = nil
            // Leave content rules and the all-frame hardening installed until WKWebView deallocation.
        }
    }
}
