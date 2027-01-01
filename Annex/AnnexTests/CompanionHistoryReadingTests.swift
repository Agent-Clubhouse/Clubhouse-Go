import XCTest
import SwiftUI
import UIKit
@testable import ClubhouseGo

@MainActor private final class HistoryReadingService: PreviewBackedService {
    // Test fixture owns only the ARC-only preview and scalar gate state.
    nonisolated deinit {}
    let preview = CompanionPreviewService(showsReadingScenario: true)
    var historyRequested = false
    var releaseHistory = false {
        didSet {
            guard releaseHistory else { return }
            let pending = historyWaiters
            historyWaiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }
    private var historyWaiters: [CheckedContinuation<Void, Never>] = []
    var hasEarlierMessages = false
    var hasLongNativeTopEntry = false
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        historyRequested = true
        if !releaseHistory {
            await withCheckedContinuation { historyWaiters.append($0) }
        }
        try Task.checkCancellation()
        var history = try await preview.history(for: target)
        history.hasEarlierMessages = hasEarlierMessages
        if hasLongNativeTopEntry {
            history.items = history.items.map { item in
                guard case .message(var message) = item, message.id == "reading-100" else { return item }
                // Hard line breaks make one real entry tall on iPad without exceeding the slice budget.
                message.text = "Reading marker 100.\n\n" + (1...40).map { "Native top line \($0).  " }.joined(separator: "\n")
                return .message(message)
            }
        }
        return history
    }
}

/// A long chat whose desktop sends 20 messages a page. Each page starts and ends with a tool call, so the runs on either
/// side of a page's edge fold into one row when it joins.
@MainActor private final class PagedHistoryService: PreviewBackedService {
    nonisolated deinit {}
    let preview = CompanionPreviewService()
    private(set) var cursors: [Int64] = []
    /// A page arrives once the test has seen the screen without it.
    var releasedPages = 0
    /// What the next older page has in place of messages.
    enum Content { case messages, nothing, tools }
    var content = Content.messages
    static let newest = 200
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    private func page(before: Int64) -> [CompanionTimelineItem] {
        let last = Int(before) - 1, first = last - 19
        func tool(_ id: String) -> CompanionTimelineItem {
            .tool(.init(id: id, name: "Read file", summary: "Preview file", state: .completed, kind: .read))
        }
        return [tool("start-\(first)")] + (first...last).map {
            .message(.init(id: "paged-\($0)", role: .assistant, text: "Paged marker \($0).\n\nA stable paragraph for reading older messages."))
        } + [tool("end-\(last)")]
    }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        .init(items: page(before: Int64(Self.newest) + 1), hasEarlierMessages: true, nextBeforeSequence: Int64(Self.newest) - 19,
              lastSequence: Self.newest, sessionID: "paged")
    }
    func earlierHistory(for target: CompanionTarget, sessionID: String, before: Int64,
                        whenReady: @MainActor () async throws -> Void) async throws -> CompanionEarlierHistory {
        cursors.append(before)
        let page = cursors.count
        while releasedPages < page { try await Task.sleep(for: .milliseconds(5)) }
        try await whenReady()
        let next = before - 20
        let items: [CompanionTimelineItem] = switch content {
        case .messages: self.page(before: before)
        case .nothing: []
        case .tools: [.tool(.init(id: "run-\(before)", name: "Read file", summary: "Preview file", state: .completed, kind: .read))]
        }
        return .init(items: items, hasEarlierMessages: next > 1, nextBeforeSequence: next > 1 ? next : nil, lastSequence: Self.newest)
    }
}

@MainActor final class CompanionHistoryReadingTests: XCTestCase {
    private final class NativeTopDelegate: NSObject, UIScrollViewDelegate {
        var allowsTop = true
        var topRequests = 0
        var scrolls = 0
        var scrolled: (@MainActor (UIScrollView) -> Void)?
        func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool { topRequests += 1; return allowsTop }
        func scrollViewDidScroll(_ scrollView: UIScrollView) { scrolls += 1; scrolled?(scrollView) }
    }

    private func transcript(_ view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.bounds.width > 300, scroll.contentSize.height > scroll.bounds.height { return scroll }
        return view.subviews.firstNonNil(transcript)
    }
    /// Keep the window's root stable. Replacing a visible root while NavigationStack is
    /// appearing leaves UIKit transitions in flight and can change its native scroll offset later.
    private final class ReadingHost: UIViewController {
        private var hosted: UIViewController?
        private(set) var hasAppeared = false
        override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            hosted?.beginAppearanceTransition(true, animated: animated)
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            hosted?.endAppearanceTransition()
            hasAppeared = true
        }
        override func viewWillDisappear(_ animated: Bool) {
            hasAppeared = false
            hosted?.beginAppearanceTransition(false, animated: animated)
            super.viewWillDisappear(animated)
        }
        override func viewDidDisappear(_ animated: Bool) {
            hosted?.endAppearanceTransition()
            super.viewDidDisappear(animated)
        }

        func mount<Content: View>(_ content: Content) {
            mount(UIHostingController(rootView: content))
        }

        func mount(_ child: UIViewController) {
            precondition(hosted == nil)
            loadViewIfNeeded()
            addChild(child)
            child.view.frame = view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if hasAppeared { child.beginAppearanceTransition(true, animated: false) }
            view.addSubview(child.view)
            child.didMove(toParent: self)
            if hasAppeared { child.endAppearanceTransition() }
            hosted = child
        }

        func unmount() {
            guard let child = hosted else { return }
            child.willMove(toParent: nil)
            if hasAppeared { child.beginAppearanceTransition(false, animated: false) }
            child.view.removeFromSuperview()
            if hasAppeared { child.endAppearanceTransition() }
            child.removeFromParent()
            hosted = nil
        }
    }

    private var deliveredDisplayFrames = 0

    override func setUp() {
        super.setUp()
        deliveredDisplayFrames = 0
    }

    private func attachFixtureSnapshot(in window: UIWindow, framesDelivered: Int, context: String,
                                       observedScroll: UIScrollView? = nil, bookmark: CompanionReadingBookmark? = nil) {
        var lines = ["context=\(context) framesDelivered=\(framesDelivered) totalFixtureFrames=\(deliveredDisplayFrames)",
                     "window bounds=\(window.bounds) key=\(window.isKeyWindow) hidden=\(window.isHidden) alpha=\(window.alpha) rootAppeared=\((window.rootViewController as? ReadingHost)?.hasAppeared.description ?? "n/a")"]
        func describe(_ scroll: UIScrollView, label: String) {
            let shown = scroll.convert(scroll.bounds, to: window).intersection(window.bounds)
            lines.append("\(label)=\(ObjectIdentifier(scroll)) offset=\(scroll.contentOffset) content=\(scroll.contentSize) bounds=\(scroll.bounds) insets=\(scroll.adjustedContentInset) attached=\(scroll.window === window) hidden=\(scroll.isHidden) alpha=\(scroll.alpha) visibleRect=\(shown) animating=\(scroll.isScrollAnimating) delegate=\(String(describing: scroll.delegate))")
        }
        if let observedScroll { describe(observedScroll, label: "observedScroll") }
        func visit(_ view: UIView) {
            if let scroll = view as? UIScrollView, scroll.bounds.width > 300 { describe(scroll, label: "windowScroll") }
            view.subviews.forEach(visit)
        }
        visit(window)
        if let bookmark {
            let viewport = bookmark.viewport, position = bookmark.position
            let hasEntry = position.entryID.map { viewport.frames[$0] != nil } ?? true
            lines.append("bookmark entry=\(position.entryID ?? "nil") distance=\(position.distanceFromEntry) offset=\(position.offset) follows=\(position.followsLatest) initialized=\(viewport.hasInitialized) restoring=\(viewport.isRestoring) nativeTop=\(viewport.isScrollingToTop) outcome=\(String(describing: viewport.restoration?.outcome)) framesCount=\(viewport.frames.count) hasEntry=\(hasEntry) deliveryStarted=\(viewport.restoration?.deliveryStartedAt != nil)")
            lines.append("metrics=\(String(describing: viewport.metrics)) nativeMetrics=\(String(describing: viewport.nativeMetrics)) frameContentHeight=\(String(describing: viewport.frameContentHeight))")
        }
        let report = lines.joined(separator: "\n")
        print("HISTORY_FIXTURE_SNAPSHOT \(report)")
        let attachment = XCTAttachment(string: report)
        attachment.name = "Hosted reading fixture — " + context
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Resume after UIKit has had a display opportunity, rather than racing a wall-clock sleep
    /// against a busy simulator. The link owns its target until the one-shot callback invalidates it.
    private final class DisplayFrame: NSObject {
        let continuation: CheckedContinuation<Void, Never>
        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
        @objc func delivered(_ link: CADisplayLink) {
            link.invalidate()
            continuation.resume()
        }
    }

    private func nextDisplayFrame(in window: UIWindow) async throws {
        try Task.checkCancellation()
        window.layoutIfNeeded()
        window.rootViewController?.view.layoutIfNeeded()
        await withCheckedContinuation { continuation in
            let target = DisplayFrame(continuation)
            let link = CADisplayLink(target: target, selector: #selector(DisplayFrame.delivered(_:)))
            link.add(to: .main, forMode: .common)
        }
        deliveredDisplayFrames += 1
        try Task.checkCancellation()
    }

    private func waitUntil(in window: UIWindow, observedScroll: UIScrollView? = nil,
                           bookmark: CompanionReadingBookmark? = nil, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        // Bound delivered layout opportunities, not runner speed. XCTest's per-test watchdog
        // still catches a display server that stops delivering entirely.
        for _ in 0..<300 {
            window.layoutIfNeeded()
            window.rootViewController?.view.layoutIfNeeded()
            if (window.rootViewController as? ReadingHost)?.hasAppeared != false, condition() { return }
            try await nextDisplayFrame(in: window)
        }
        attachFixtureSnapshot(in: window, framesDelivered: 300, context: "settle line \(line)", observedScroll: observedScroll, bookmark: bookmark)
        XCTFail("The hosted reading fixture did not settle after 300 display frames", file: file, line: line)
        throw FixtureDidNotSettle()
    }

    private struct FixtureDidNotSettle: Error {}

    private func visibleEntryDistance(_ entryID: String, bookmark: CompanionReadingBookmark) -> Double? {
        let viewport = bookmark.viewport
        guard let metrics = viewport.metrics, let frame = viewport.frames[entryID] else { return nil }
        let offset = metrics.normalizedOffset
        let height = max(0, metrics.containerHeight - metrics.topInset - metrics.bottomInset)
        guard frame.upperBound > offset + CompanionReadingPosition.minimumVisibleExtent,
              frame.lowerBound < offset + height else { return nil }
        return offset - frame.lowerBound
    }

    private func isRestored(_ expected: CompanionReadingPosition, bookmark: CompanionReadingBookmark) -> Bool {
        let viewport = bookmark.viewport
        guard viewport.hasInitialized, !viewport.isRestoring, viewport.restoration?.outcome == .arrived,
              !bookmark.position.followsLatest, let id = expected.entryID, bookmark.position.entryID == id,
              let distance = visibleEntryDistance(id, bookmark: bookmark) else { return false }
        // Bookmark-first remounts change the content origin, not the saved entry or its pixel alignment.
        return abs(distance - expected.distanceFromEntry) <= 1
            && abs(bookmark.position.distanceFromEntry - expected.distanceFromEntry) <= 1
    }

    func testNativeTopAdapterPreservesTheEnclosingScrollDelegate() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.screen.bounds
        let controller = UIViewController()
        let host = ReadingHost()
        window.rootViewController = host
        host.mount(controller)
        let scroll = UIScrollView(frame: window.bounds)
        scroll.contentSize = CGSize(width: window.bounds.width, height: window.bounds.height * 3)
        let original = NativeTopDelegate()
        scroll.delegate = original
        let anchor = CompanionNativeScrollTopObserver.Anchor()
        var requests = 0
        var nativeMetrics: CompanionScrollMetrics?
        anchor.geometryChanged = { nativeMetrics = $0 }
        anchor.requested = { requests += 1 }
        scroll.addSubview(anchor)
        controller.view.addSubview(scroll)
        window.makeKeyAndVisible()
        defer { anchor.disconnect(); host.unmount(); window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        try await waitUntil(in: window) { host.hasAppeared }
        scroll.contentInset = UIEdgeInsets(top: 8, left: 0, bottom: 100, right: 0)
        scroll.bounds.size.height -= 50
        scroll.contentOffset.y = 500
        XCTAssertTrue(scroll.delegate === anchor)
        nativeMetrics = nil
        original.scrolled = { scroll in
            XCTAssertEqual(nativeMetrics, CompanionScrollMetrics(offset: scroll.contentOffset.y, contentHeight: scroll.contentSize.height,
                containerHeight: scroll.bounds.height, topInset: scroll.adjustedContentInset.top, bottomInset: scroll.adjustedContentInset.bottom),
                "The native viewport must be available before SwiftUI processes its forwarded scroll callback")
        }
        let before = original.scrolls
        scroll.delegate?.scrollViewDidScroll?(scroll)
        XCTAssertEqual(original.scrolls, before + 1, "Unintercepted SwiftUI delegate callbacks must still be delivered")
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) == true)
        XCTAssertEqual(requests, 1)
        original.allowsTop = false
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) == false)
        XCTAssertEqual(original.topRequests, 2)
        XCTAssertEqual(requests, 1, "A veto must not pause following")

        let replacement = NativeTopDelegate()
        scroll.delegate = replacement
        anchor.connect()
        XCTAssertTrue(scroll.delegate === anchor)
        anchor.disconnect()
        XCTAssertTrue(scroll.delegate === replacement, "Dismantling must restore the latest delegate")
    }

    func testNativeTopAdapterSurvivesItsOriginalDelegate() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.screen.bounds
        let controller = UIViewController()
        let host = ReadingHost()
        window.rootViewController = host
        host.mount(controller)
        let scroll = UIScrollView(frame: window.bounds)
        scroll.contentSize = CGSize(width: window.bounds.width, height: window.bounds.height * 3)
        var original: NativeTopDelegate? = NativeTopDelegate()
        weak var weakOriginal = original
        scroll.delegate = original
        let anchor = CompanionNativeScrollTopObserver.Anchor()
        scroll.addSubview(anchor)
        controller.view.addSubview(scroll)
        window.makeKeyAndVisible()
        defer { anchor.disconnect(); host.unmount(); window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        try await waitUntil(in: window) { host.hasAppeared }
        scroll.contentOffset.y = 500
        XCTAssertTrue(scroll.delegate === anchor)
        XCTAssertGreaterThan(original?.scrolls ?? 0, 0)
        original = nil
        XCTAssertNil(weakOriginal)
        scroll.contentOffset.y = 600
        XCTAssertTrue(scroll.delegate === anchor)
    }

    func testNativeTopAdapterPreservesUIKitDefaultsWithoutAnOriginalDelegate() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.screen.bounds
        let controller = UIViewController()
        let host = ReadingHost()
        window.rootViewController = host
        host.mount(controller)
        let scroll = UIScrollView(frame: window.bounds)
        scroll.contentSize = CGSize(width: window.bounds.width, height: window.bounds.height * 3)
        scroll.maximumZoomScale = 3
        let zoomRect = CGRect(origin: .zero, size: CGSize(width: window.bounds.width / 2, height: window.bounds.height / 2))
        scroll.zoom(to: zoomRect, animated: false)
        let unadaptedZoom = scroll.zoomScale
        let anchor = CompanionNativeScrollTopObserver.Anchor()
        var requests = 0
        anchor.requested = { requests += 1 }
        scroll.addSubview(anchor)
        controller.view.addSubview(scroll)
        window.makeKeyAndVisible()
        defer { anchor.disconnect(); host.unmount(); window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        try await waitUntil(in: window) { host.hasAppeared }
        scroll.contentOffset.y = 500
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) == true)
        XCTAssertEqual(requests, 1)
        XCTAssertNil(scroll.delegate?.viewForZooming?(in: scroll))
        scroll.zoom(to: zoomRect, animated: false)
        XCTAssertEqual(scroll.zoomScale, unadaptedZoom, "An absent zoom view must retain UIKit's disabled-zoom behavior")
        var target = CGPoint(x: 7, y: 11)
        scroll.delegate?.scrollViewWillEndDragging?(scroll, withVelocity: CGPoint(x: 1, y: 2), targetContentOffset: &target)
        XCTAssertEqual(target, CGPoint(x: 7, y: 11), "An absent drag callback must not change UIKit's target")
    }

    func testNativeTopBookmarkSurvivesYieldedHistoryRestore() async throws {
        let service = HistoryReadingService()
        service.releaseHistory = true
        service.hasLongNativeTopEntry = true
        let store = CompanionStore(service: service), target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.screen.bounds
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        var synchronizePosition: ((Double) -> Void)?
        CompanionReadingRestoreProbe.positionController = { incoming, move in
            if incoming == target { synchronizePosition = move }
        }
        defer { CompanionReadingRestoreProbe.positionController = nil }
        let host = ReadingHost()
        window.rootViewController = host
        func mount() {
            host.mount(NavigationStack { CompanionConversationView(store: store, agent: agent) })
            window.makeKeyAndVisible()
        }
        mount()
        defer { host.unmount(); window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        let bookmark = store.readingBookmark(for: target)
        try await waitUntil(in: window, bookmark: bookmark) { bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true }
        let entry = "message:reading-100"
        XCTAssertEqual(CompanionTimelineEntry.entries(for: store.timelineRows(for: target).filter { $0.contains(entryID: entry) }).map(\.id),
                       [entry], "Native travel must stay within the same actual, unsliced semantic entry")
        let frame = try XCTUnwrap(bookmark.viewport.frames[entry])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entry,
            distanceFromEntry: 8, offset: frame.lowerBound + 8, shownEntries: bookmark.position.shownEntries)
        host.unmount()
        try await nextDisplayFrame(in: window)
        bookmark.position = seed
        mount()
        try await waitUntil(in: window, bookmark: bookmark) { self.isRestored(seed, bookmark: bookmark) }
        XCTAssertEqual(try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark)), seed.distanceFromEntry, accuracy: 1)

        // The approved opening starts at this row, so its old global offset is no longer meaningful.
        // Establish real >500pt native travel inside the SAME measured entry before testing top's authority.
        let openedFrame = try XCTUnwrap(bookmark.viewport.frames[entry])
        let travel = 600.0
        XCTAssertGreaterThan(openedFrame.upperBound - openedFrame.lowerBound,
                             travel + CompanionReadingPosition.minimumVisibleExtent)
        let openedScroll = try XCTUnwrap(transcript(window))
        // UIKit assignment alone leaves SwiftUI's old seed command intact. Pair both states at
        // the source of this synthetic move, as production bookmark restoration does with scrollTo(y:).
        try XCTUnwrap(synchronizePosition)(openedFrame.lowerBound + travel)
        openedScroll.setContentOffset(CGPoint(x: 0, y: openedFrame.lowerBound + travel - openedScroll.adjustedContentInset.top), animated: false)
        try await waitUntil(in: window, observedScroll: openedScroll, bookmark: bookmark) {
            !bookmark.viewport.isRestoring && bookmark.position.entryID == entry
                && abs((self.visibleEntryDistance(entry, bookmark: bookmark) ?? -1) - travel) <= 1
                && abs(bookmark.position.distanceFromEntry - travel) <= 1
        }
        XCTAssertGreaterThan(openedScroll.contentOffset.y + openedScroll.adjustedContentInset.top, 500)
        print("HISTORY_NATIVE_TOP entry=\(entry) seedDistance=\(seed.distanceFromEntry) measuredDistance=\(try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark))) offset=\(openedScroll.contentOffset.y + openedScroll.adjustedContentInset.top)")
        // Let SwiftUI process the refresh layout before intercepting the suspended restore.
        // This recreates the runner ordering without competing with the desktop for CPU.
        var readyToIntercept = false
        var resumeHistory: CheckedContinuation<Void, Never>?
        func releaseResume() { let pending = resumeHistory; resumeHistory = nil; pending?.resume() }
        var requestedPoint: Double?
        CompanionReadingOpeningProbe.record = { sample in
            guard sample.target == target else { return }
            if sample.phase == .historyTask || sample.phase == .geometry {
                requestedPoint = sample.pointY
            }
        }
        CompanionReadingRestoreProbe.beforeHistoryResume = { _ in
            for _ in 0..<3 { try? await self.nextDisplayFrame(in: window) }
            readyToIntercept = true
            await withCheckedContinuation { resumeHistory = $0 }
        }
        defer {
            CompanionReadingRestoreProbe.beforeHistoryResume = nil
            CompanionReadingOpeningProbe.record = nil
            releaseResume()
        }
        var interceptedYield = false
        let monitor = Task { @MainActor in
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !Task.isCancelled, ContinuousClock.now < deadline {
                if readyToIntercept, !bookmark.viewport.hasInitialized, let restore = bookmark.viewport.restoration, restore.outcome == nil {
                    let scroll = try XCTUnwrap(self.transcript(window))
                    if scroll.contentOffset.y + scroll.adjustedContentInset.top <= 500 {
                        self.attachFixtureSnapshot(in: window, framesDelivered: 0, context: "yield interception", observedScroll: scroll, bookmark: bookmark)
                    }
                    print("HISTORY_YIELD_POINT requested=\(requestedPoint ?? -1) native=\(scroll.contentOffset.y + scroll.adjustedContentInset.top) saved=\(bookmark.position.offset) content=\(scroll.contentSize.height)")
                    XCTAssertEqual(try XCTUnwrap(requestedPoint), scroll.contentOffset.y + scroll.adjustedContentInset.top, accuracy: 1,
                                   "The fixture's native move and SwiftUI requested position must agree before refresh restoration resumes")
                    XCTAssertGreaterThan(scroll.contentOffset.y + scroll.adjustedContentInset.top, 500)
                    XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
                    XCTAssertTrue(bookmark.viewport.isScrollingToTop)
                    XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
                    interceptedYield = true
                    releaseResume()
                    let restoreDeadline = ContinuousClock.now.advanced(by: .seconds(5))
                    while !bookmark.viewport.hasInitialized, !Task.isCancelled, ContinuousClock.now < restoreDeadline {
                        await Task.yield()
                    }
                    XCTAssertTrue(bookmark.viewport.hasInitialized)
                    XCTAssertTrue(bookmark.viewport.isScrollingToTop)
                    XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1, "The yielded history task must not save its pre-native offset over the top bookmark")
                    return
                }
                await Task.yield()
            }
            XCTFail("Did not intercept the yielded history task")
        }
        defer { monitor.cancel() }
        await store.load(target, force: true)
        try await monitor.value
        XCTAssertTrue(interceptedYield)

    }

    func testNewHistoryRestorationCannotReclaimPendingNativeTop() async throws {
        let service = HistoryReadingService()
        service.releaseHistory = true
        let store = CompanionStore(service: service), target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.screen.bounds
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let host = ReadingHost()
        window.rootViewController = host
        host.mount(NavigationStack { CompanionConversationView(store: store, agent: agent) })
        window.makeKeyAndVisible()
        defer { host.unmount(); window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        let bookmark = store.readingBookmark(for: target)
        try await waitUntil(in: window, bookmark: bookmark) { bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true }
        let scroll = try XCTUnwrap(transcript(window))
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        XCTAssertTrue(bookmark.viewport.isScrollingToTop)
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
        service.hasEarlierMessages = true
        await store.load(target, force: true)
        let revision = store.conversation(for: target).historyRevision
        try await waitUntil(in: window) {
            bookmark.viewport.historyRevision == revision && bookmark.viewport.hasInitialized
                && !bookmark.viewport.isRestoring && bookmark.viewport.restoration?.outcome != nil
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1,
                       "A new history restore must not reclaim a pending native-top request")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
    }

    /// Runs `body` with the paged chat on screen, opened at its latest message.
    private func withPagedChat(_ body: (PagedHistoryService, CompanionStore, UIWindow, UIScrollView, CompanionReadingBookmark) async throws -> Void) async throws {
        let service = PagedHistoryService()
        let store = CompanionStore(service: service), target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.screen.bounds
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let host = ReadingHost()
        window.rootViewController = host
        host.mount(NavigationStack { CompanionConversationView(store: store, agent: agent) })
        window.makeKeyAndVisible()
        defer { host.unmount(); window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        let bookmark = store.readingBookmark(for: target)
        try await waitUntil(in: window, bookmark: bookmark) { bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true }
        try await body(service, store, window, try XCTUnwrap(transcript(window)), bookmark)
    }

    private func scrollUp(_ scroll: UIScrollView, to offset: CGFloat) {
        scroll.setContentOffset(CGPoint(x: 0, y: offset - scroll.adjustedContentInset.top), animated: false)
    }

    /// The reported dead end: scrolling up stopped at the page the chat opened with.
    func testScrollingUpCarriesOnThroughEarlierPagesWithoutMovingTheReader() async throws {
        try await withPagedChat { service, store, window, scroll, bookmark in
            let target = CompanionPreviewService.target, viewport = bookmark.viewport
            let revision = store.conversation(for: target).historyRevision
            XCTAssertEqual(service.cursors, [], "Opening a chat reads only its latest page")
            var cursor = Int64(PagedHistoryService.newest) - 19
            for page in 1...9 {
                scrollUp(scroll, to: 600)
                try await waitUntil(in: window, bookmark: bookmark) { !bookmark.position.followsLatest && abs((viewport.metrics?.normalizedOffset ?? 0) - 600) <= 1 }
                XCTAssertEqual(service.cursors.count, page - 1, "Nothing is read this far from the top")
                // The first visible message here isn't at the page's edge.
                scrollUp(scroll, to: 200)
                try await waitUntil(in: window, bookmark: bookmark) { service.cursors.count == page }
                let entry = "message:paged-\(cursor + 3)"
                let before = try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark))
                let count = store.conversation(for: target).items.count, height = scroll.contentSize.height
                service.releasedPages = page
                try await waitUntil(in: window, bookmark: bookmark) {
                    store.conversation(for: target).items.count == count + 22 && scroll.contentSize.height > height + 500 && !viewport.isRestoring
                }
                // Later layout passes and a live reply below mustn't move it either.
                store.apply(.upsert(target, .message(.init(id: "live-\(page)", role: .assistant, text: "A reply while reading.")), sequence: PagedHistoryService.newest + page))
                for _ in 0..<10 { try await nextDisplayFrame(in: window) }
                let after = try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark), "The message being read left the screen on page \(page)")
                XCTAssertEqual(after, before, accuracy: 1, "Page \(page) moved the message being read")
                XCTAssertFalse(bookmark.position.followsLatest)
                XCTAssertGreaterThan(viewport.metrics?.normalizedOffset ?? 0, 600, "The new page is above, ready to scroll into")
                XCTAssertNotNil(viewport.frames["message:paged-\(cursor - 20)"], "The whole page is laid out, with no Show earlier in the way")
                XCTAssertEqual(service.cursors.last, cursor)
                cursor -= 20
            }
            let chat = store.conversation(for: target)
            XCTAssertFalse(chat.hasEarlierMessages)
            XCTAssertEqual(chat.historyRevision, revision)
            let messages = chat.items.compactMap { item -> String? in if case .message(let message) = item { message.id } else { nil } }
            XCTAssertEqual(messages, (1...PagedHistoryService.newest).map { "paged-\($0)" } + (1...9).map { "live-\($0)" })
            scrollUp(scroll, to: 0)
            for _ in 0..<10 { try await nextDisplayFrame(in: window) }
            XCTAssertEqual(service.cursors.count, 9, "The start of the chat is the end of the pages")
        }
    }

    /// At the very top the first row is a run of tool calls, which grows and changes identity as the page's last run joins it.
    func testAPageThatFoldsIntoTheTopRowKeepsTheReadersPlace() async throws {
        try await withPagedChat { service, store, window, scroll, bookmark in
            let target = CompanionPreviewService.target
            scrollUp(scroll, to: 0)
            try await waitUntil(in: window, bookmark: bookmark) { service.cursors.count == 1 }
            let entry = "message:paged-181"
            try await waitUntil(in: window, bookmark: bookmark) { visibleEntryDistance(entry, bookmark: bookmark) != nil }
            let before = try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark))
            service.releasedPages = 1
            try await waitUntil(in: window, bookmark: bookmark) {
                store.conversation(for: target).items.count == 44 && bookmark.viewport.frames["message:paged-161"] != nil && !bookmark.viewport.isRestoring
            }
            for _ in 0..<10 { try await nextDisplayFrame(in: window) }
            XCTAssertNil(bookmark.viewport.frames["activity:tool:start-181"], "The two runs are one row now")
            XCTAssertEqual(try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark)), before, accuracy: 1)
            XCTAssertFalse(bookmark.position.followsLatest)
        }
    }

    /// Holding the reader's place waits for new layout, and a page that brings little or none left that wait to time out.
    func testAPageThatAddsNoHeightDoesntHoldTheReader() async throws {
        for content in [PagedHistoryService.Content.nothing, .tools] {
            try await withPagedChat { service, store, window, scroll, bookmark in
                let target = CompanionPreviewService.target
                service.content = content
                scrollUp(scroll, to: 200)
                try await waitUntil(in: window, bookmark: bookmark) { service.cursors.count == 1 }
                let entry = "message:paged-184"
                let before = try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark))
                service.releasedPages = 5
                try await waitUntil(in: window, bookmark: bookmark) { !store.conversation(for: target).isLoadingEarlier }
                XCTAssertEqual(service.cursors.count, 5, "Pages without messages lead on to the next")
                for _ in 0..<20 { try await nextDisplayFrame(in: window) }
                XCTAssertFalse(bookmark.viewport.isRestoring, "\(content)")
                XCTAssertEqual(try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark)), before, accuracy: 1, "\(content)")
            }
        }
    }

    /// Only the transcript on screen can keep the reader's place, so its page goes with it.
    func testLeavingTheChatDropsThePageBeingRead() async throws {
        try await withPagedChat { service, store, window, scroll, bookmark in
            let target = CompanionPreviewService.target
            scrollUp(scroll, to: 200)
            try await waitUntil(in: window, bookmark: bookmark) { service.cursors.count == 1 }
            XCTAssertTrue(store.conversation(for: target).isLoadingEarlier)
            (window.rootViewController as? ReadingHost)?.unmount()
            try await waitUntil(in: window) { !store.conversation(for: target).isLoadingEarlier }
            service.releasedPages = 1
            for _ in 0..<20 { try await nextDisplayFrame(in: window) }
            XCTAssertEqual(store.conversation(for: target).items.count, 22)
            XCTAssertNil(store.conversation(for: target).earlierError)
        }
    }

    /// Rows added above a moving finger would pull the text out from under it.
    func testAPageWaitsForTheGestureToEnd() async throws {
        try await withPagedChat { service, store, window, scroll, bookmark in
            let target = CompanionPreviewService.target
            scrollUp(scroll, to: 600)
            try await waitUntil(in: window, bookmark: bookmark) { !bookmark.position.followsLatest }
            bookmark.viewport.isInteracting = true
            scrollUp(scroll, to: 200)
            try await waitUntil(in: window, bookmark: bookmark) { service.cursors.count == 1 }
            service.releasedPages = 1
            for _ in 0..<20 { try await nextDisplayFrame(in: window) }
            XCTAssertEqual(store.conversation(for: target).items.count, 22)
            XCTAssertTrue(store.conversation(for: target).isLoadingEarlier)
            let entry = "message:paged-184"
            let before = try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark))
            bookmark.viewport.isInteracting = false
            bookmark.viewport.gesture.end()
            try await waitUntil(in: window, bookmark: bookmark) {
                store.conversation(for: target).items.count == 44 && bookmark.viewport.frames["message:paged-161"] != nil && !bookmark.viewport.isRestoring
            }
            XCTAssertEqual(try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark)), before, accuracy: 1)
        }
    }

    func testNativeTopRepairIsOneShotAndNewUserIntentDisarmsIt() async throws {
        for intent in ["stalled", "ended", "drag", "navigation"] {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previousWindow = scene.windows.first(where: \.isKeyWindow)
            let window = UIWindow(windowScene: scene); window.frame = scene.screen.bounds
            let controller = UIViewController()
            let host = ReadingHost()
            window.rootViewController = host
            host.mount(controller)
            let scroll = UIScrollView(frame: window.bounds)
            scroll.contentSize = CGSize(width: window.bounds.width, height: window.bounds.height * 3)
            let anchor = CompanionNativeScrollTopObserver.Anchor()
            var pending = false, repairs = 0
            anchor.requested = { pending = true }
            anchor.pending = { pending }
            anchor.repaired = { repairs += 1 }
            scroll.addSubview(anchor)
            controller.view.addSubview(scroll)
            window.makeKeyAndVisible()
            defer { anchor.disconnect(); host.unmount(); window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
            try await waitUntil(in: window) { host.hasAppeared }
            scroll.contentOffset.y = 500
            XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) == true)
            if intent == "drag" { scroll.delegate?.scrollViewWillBeginDragging?(scroll) }
            if intent == "navigation" { pending = false }
            if intent == "ended" {
                scroll.contentOffset.y = 250
                scroll.delegate?.scrollViewDidEndScrollingAnimation?(scroll)
            }
            if intent == "stalled" || intent == "ended" {
                try await waitUntil(in: window) { repairs == 1 }
                XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1)
            }
            scroll.contentOffset.y = 600
            let intentOffset = scroll.contentOffset.y + scroll.adjustedContentInset.top
            scroll.delegate?.scrollViewDidEndScrollingAnimation?(scroll)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(repairs, intent == "stalled" || intent == "ended" ? 1 : 0, intent)
            XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, intentOffset, accuracy: 1,
                           "A repair must never override newer intent: \(intent)")
        }
    }

    func testNativeTopOwnsTheViewportBeforeTheFirstAnimationSample() async throws {
        let service = HistoryReadingService()
        service.releaseHistory = true
        let store = CompanionStore(service: service), target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.screen.bounds
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let host = ReadingHost()
        window.rootViewController = host
        host.mount(NavigationStack { CompanionConversationView(store: store, agent: agent) })
        window.makeKeyAndVisible()
        defer { host.unmount(); window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        let bookmark = store.readingBookmark(for: target)
        try await waitUntil(in: window, bookmark: bookmark) { bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true }
        let scroll = try XCTUnwrap(transcript(window))
        XCTAssertGreaterThan(scroll.contentOffset.y + scroll.adjustedContentInset.top, 500)

        // UIKit asks before moving. Deliver a chunk in that same turn, before
        // SwiftUI can publish the native animation's first upward geometry.
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? true)
        XCTAssertFalse(bookmark.position.followsLatest, "The explicit request must pause before any offset changes")
        let before = scroll.contentSize.height
        store.apply(.upsert(target, .message(.init(id: "reading-helper", role: .assistant,
            text: String(repeating: "A chunk arriving as the native jump starts. ", count: 100),
            isStreaming: true, subagentID: "preview-helper")), sequence: nil))
        try await waitUntil(in: window, observedScroll: scroll, bookmark: bookmark) { scroll.contentSize.height > before }
        XCTAssertFalse(bookmark.position.followsLatest, "A pending bottom sample cannot take ownership back")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1, "Pending geometry cannot replace the requested top bookmark")
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: true)
        try await waitUntil(in: window, observedScroll: scroll, bookmark: bookmark) { abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) <= 1 }
        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1,
                       "A same-turn follow command must not cancel native top")
        XCTAssertFalse(bookmark.position.followsLatest)
        let firstChunkHeight = scroll.contentSize.height
        store.apply(.upsert(target, .message(.init(id: "reading-helper", role: .assistant,
            text: String(repeating: "The next chunk must leave the top alone. ", count: 120),
            isStreaming: true, subagentID: "preview-helper")), sequence: nil))
        try await Task.sleep(for: .milliseconds(300))
        // Replacing the streaming row re-measures it: on a slow runner the content height can still read the
        // pre-chunk value here (#990). Jumping to that stale bottom leaves the transcript above the true bottom once
        // the row lands, so following can never resume. Wait until UIKit, SwiftUI geometry and the frame preference
        // agree on the larger chunk for two consecutive frames before asserting the top or computing the bottom.
        var settledHeight: CGFloat?
        try await waitUntil(in: window, observedScroll: scroll, bookmark: bookmark) {
            let height = scroll.contentSize.height
            defer { settledHeight = height }
            guard height > firstChunkHeight, settledHeight == height,
                  let metrics = bookmark.viewport.metrics, let frameHeight = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - height) < 1 && abs(frameHeight - height) < 1
        }
        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1)
        XCTAssertFalse(bookmark.position.followsLatest)
        XCTAssertFalse(bookmark.viewport.isScrollingToTop)
        let bottom = max(-scroll.adjustedContentInset.top,
                         scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        try await waitUntil(in: window, observedScroll: scroll, bookmark: bookmark) { bookmark.position.followsLatest && bookmark.viewport.metrics?.isAtTrueBottom == true }
    }

    func testFiveLiveItemsThenHistoryCannotSaveAnOffsetResetAsReadingIntent() async throws {
        let service = HistoryReadingService()
        // Release a pending load even if a settle condition throws before the planned release.
        defer { service.releaseHistory = true }
        let loading = CompanionStore(service: service), target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        loading.apply(.hosts(hosts))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.screen.bounds
        // Explicit paragraphs keep five items taller than the viewport even when iPad wraps less text.
        let paragraphs = Int(ceil((window.bounds.height + 600) / (5 * UIFont.preferredFont(forTextStyle: .body).lineHeight)))
        let liveText = String(repeating: "Live preview update.\n\n", count: paragraphs)
        for id in 0..<5 {
            loading.apply(.upsert(target, .message(.init(id: "live-\(id)", role: .assistant,
                text: liveText)), sequence: nil))
        }
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let host = ReadingHost()
        window.rootViewController = host
        host.mount(NavigationStack { CompanionConversationView(store: loading, agent: agent) })
        window.makeKeyAndVisible()
        defer { host.unmount(); window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        try await waitUntil(in: window) {
            service.historyRequested && self.transcript(window).map {
                $0.contentOffset.y + $0.adjustedContentInset.top > 500
            } == true
        }
        XCTAssertTrue(service.historyRequested)
        XCTAssertEqual(loading.conversation(for: target).items.count, 5)
        let scroll = try XCTUnwrap(transcript(window)), bookmark = loading.readingBookmark(for: target)
        let before = scroll.contentOffset.y + scroll.adjustedContentInset.top
        XCTAssertGreaterThan(before, 500)
        // Force the history-load offset reset seen on 26.5. No gesture or status-bar tap occurs.
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
        service.releaseHistory = true
        try await waitUntil(in: window) {
            window.layoutIfNeeded()
            return loading.conversation(for: target).items.count == 182
                && bookmark.viewport.historyRevision == loading.conversation(for: target).historyRevision
                && bookmark.viewport.hasInitialized && !bookmark.viewport.isRestoring
                && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertEqual(loading.conversation(for: target).items.count, 182)
        let followedAfterHistory = bookmark.position.followsLatest
        let reachedBottom = bookmark.viewport.metrics?.isAtTrueBottom == true
        XCTAssertTrue(followedAfterHistory, "The reset must not persist a false reading choice")
        XCTAssertTrue(reachedBottom, "Loaded history re-anchors the follower")
        // UIKit's raw offset assignment did not establish a paused SwiftUI state on 26.5;
        // why it differs is unknown. Real drags/native taps are covered by the reading UI suite.
        // Here, explicitly restore a saved reading bookmark before testing a full refresh.
        let rawScroll = scroll
        rawScroll.setContentOffset(CGPoint(x: 0, y: 200 - rawScroll.adjustedContentInset.top), animated: false)
        try await Task.sleep(for: .milliseconds(200))
        let activeScroll = try XCTUnwrap(transcript(window))
        print("HISTORY_RAW targetAttached=\(rawScroll.window === window ? 1 : 0) sameTarget=\(rawScroll === activeScroll ? 1 : 0) rawOffset=\(rawScroll.contentOffset.y) activeOffset=\(activeScroll.contentOffset.y) following=\(bookmark.position.followsLatest ? 1 : 0)")
        let entry = "message:reading-100"
        let frame = try XCTUnwrap(bookmark.viewport.frames[entry])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entry,
            distanceFromEntry: 8, offset: frame.lowerBound + 8, shownEntries: bookmark.position.shownEntries)
        host.unmount()
        try await nextDisplayFrame(in: window)
        bookmark.position = seed
        host.mount(NavigationStack { CompanionConversationView(store: loading, agent: agent) })
        window.makeKeyAndVisible()
        try await waitUntil(in: window, bookmark: bookmark) { self.isRestored(seed, bookmark: bookmark) }
        XCTAssertEqual(try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark)), seed.distanceFromEntry, accuracy: 1)
        let saved = bookmark.position
        XCTAssertFalse(saved.followsLatest)
        XCTAssertEqual(saved.entryID, seed.entryID)
        XCTAssertEqual(saved.distanceFromEntry, seed.distanceFromEntry, accuracy: 1)

        // Force another offset reset at the new history's first body pass, before its anchoring task.
        // Without the revision gate this overwrites the real reading bookmark and fails below.
        let previousRevision = loading.conversation(for: target).historyRevision
        var resetDuringRefresh = false
        CompanionConversationBuildProbe.record = { kind, incoming in
            guard kind == .body, incoming == target, !resetDuringRefresh,
                  loading.conversation(for: target).historyRevision != previousRevision else { return }
            resetDuringRefresh = true
            if let current = self.transcript(window) {
                current.setContentOffset(CGPoint(x: 0, y: -current.adjustedContentInset.top), animated: false)
            }
        }
        defer { CompanionConversationBuildProbe.record = nil }
        await loading.load(target, force: true)
        try await waitUntil(in: window) {
            resetDuringRefresh && self.isRestored(saved, bookmark: bookmark)
        }
        XCTAssertTrue(resetDuringRefresh)
        XCTAssertFalse(bookmark.position.followsLatest)
        XCTAssertEqual(bookmark.position.entryID, saved.entryID)
        XCTAssertEqual(bookmark.position.distanceFromEntry, saved.distanceFromEntry, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(visibleEntryDistance(entry, bookmark: bookmark)), saved.distanceFromEntry, accuracy: 1)
        XCTAssertEqual(bookmark.viewport.metrics?.normalizedOffset ?? -1, saved.offset, accuracy: 1)
        let retained = saved.entryID != nil && bookmark.position.entryID == saved.entryID
            && abs(bookmark.position.distanceFromEntry - saved.distanceFromEntry) <= 1
        print("HISTORY_READING partialCount=5 fullCount=182 oldOffset=\(before) forcedOffset=0 followsAfterHistory=\(followedAfterHistory ? 1 : 0) reachedBottom=\(reachedBottom ? 1 : 0) readingRefreshRetained=\(retained ? 1 : 0)")
    }
}
