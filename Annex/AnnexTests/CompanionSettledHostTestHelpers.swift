import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Shared window, lookup and pixel helpers for the hosted settled-transcript suites. Declares no tests.
@MainActor class CompanionSettledHostTestCase: XCTestCase {
    func makeKeyWindow(size: CGSize = CGSize(width: 430, height: 932)) throws -> (window: UIWindow, previous: UIWindow?) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        return (window, previous)
    }

    /// Loads the preview desktop's main chat into `store`.
    func loadPreviewChat(into store: CompanionStore) async throws -> (target: CompanionTarget, agent: CompanionAgent) {
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        return (target, try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target }))
    }

    /// Shows the real chat screen as `window`'s root.
    @discardableResult func showChat(_ store: CompanionStore, _ agent: CompanionAgent, in window: UIWindow) -> UIViewController {
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        return host
    }

    /// Takes the test's window down and gives the key window back.
    func close(_ window: UIWindow, restoring previous: UIWindow?, stopping store: CompanionStore) {
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKey()
        store.stop()
    }

    /// Marks every streaming message of the loaded chat finished, so all of its rows are settled.
    func finishStreaming(_ store: CompanionStore, _ target: CompanionTarget, sequence: Int) {
        let conversation = store.conversation(for: target)
        let items = conversation.items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: items, sequence: sequence, reset: true, sessionID: conversation.sessionID))
    }

    func attach(_ view: some View, to parent: UIViewController) -> UIViewController {
        let child = UIHostingController(rootView: view)
        parent.addChild(child)
        child.view.frame = parent.view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)
        return child
    }

    func detachChild(_ child: UIViewController) {
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
    }

    /// Lays `window` out until `condition` holds; false if it doesn't within five seconds.
    /// Kept from Objective-C, which XCTestCase exposes methods to: its async bridge can't take a non-escaping closure.
    @nonobjc func settles(_ window: UIWindow, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            window.layoutIfNeeded()
            if condition() { return true }
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func pump(_ window: UIWindow, cycles: Int = 15, stepMs: Int = 20) async throws {
        for _ in 0..<cycles {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(stepMs))
        }
    }

    func findSettledHostController(in root: UIViewController?) -> CompanionSettledHostViewController? {
        guard let root else { return nil }
        if let found = root as? CompanionSettledHostViewController { return found }
        for child in root.children {
            if let found = findSettledHostController(in: child) { return found }
        }
        return nil
    }

    func findScrollView(in view: UIView?) -> UIScrollView? {
        guard let view else { return nil }
        if let scroll = view as? UIScrollView { return scroll }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    func findTouchAnchor(in view: UIView?) -> CompanionReadingTouchObserver.Anchor? {
        guard let view else { return nil }
        if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
        return view.subviews.firstNonNil { self.findTouchAnchor(in: $0) }
    }

    func waitForRenderedCenterPixel(
        in view: UIView,
        window: UIWindow,
        predicate: ((r: UInt8, g: UInt8, b: UInt8)) -> Bool
    ) async throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var lastPixel: (r: UInt8, g: UInt8, b: UInt8) = (0, 0, 0)
        var attempts = 0
        while attempts < 5 || ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            let bounds = view.bounds
            if bounds.width > 0 && bounds.height > 0 {
                attempts += 1
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = false
                let snapshot = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
                    view.drawHierarchy(in: bounds, afterScreenUpdates: true)
                }
                if let px = Self.sampleCenterPixel(of: snapshot) {
                    lastPixel = px
                    if predicate(px) { return px }
                }
            } else if ContinuousClock.now >= deadline {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for expected rendered pixel; last center pixel was \(lastPixel)")
        return lastPixel
    }

    static func makeSolidBMP(red: UInt8, green: UInt8, blue: UInt8, width: Int = 16, height: Int = 16) -> Data {
        let rowStride = ((width * 3 + 3) / 4) * 4
        let pixelBytes = rowStride * height
        let fileSize = 54 + pixelBytes
        var data = Data(count: fileSize)
        data[0] = 0x42; data[1] = 0x4D // "BM"
        func writeU32(_ offset: Int, _ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        func writeU16(_ offset: Int, _ value: UInt16) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.replaceSubrange(offset..<(offset + 2), with: $0) }
        }
        writeU32(2, UInt32(fileSize))
        writeU32(10, 54) // pixel data offset
        writeU32(14, 40) // BITMAPINFOHEADER size
        writeU32(18, UInt32(width))
        writeU32(22, UInt32(height))
        writeU16(26, 1)  // planes
        writeU16(28, 24) // 24-bit BGR
        writeU32(34, UInt32(pixelBytes))
        for y in 0..<height {
            let rowStart = 54 + y * rowStride
            for x in 0..<width {
                let p = rowStart + x * 3
                data[p] = blue
                data[p + 1] = green
                data[p + 2] = red
            }
        }
        return data
    }

    static func sampleCenterPixel(of image: UIImage) -> (r: UInt8, g: UInt8, b: UInt8)? {
        guard let cgImage = image.cgImage, cgImage.width >= 4, cgImage.height >= 4 else { return nil }
        let cropRect = CGRect(x: cgImage.width / 2 - 2, y: cgImage.height / 2 - 2, width: 4, height: 4)
        guard let center = cgImage.cropping(to: cropRect) else { return nil }
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (pixel[0], pixel[1], pixel[2])
    }
}

// MARK: - Test Helpers

/// Calls `onTick` once per display frame, for `frames` frames.
@MainActor final class DisplayLinkStreamer: NSObject {
    var remaining: Int
    let onTick: @MainActor () -> Void
    var link: CADisplayLink?
    var continuation: CheckedContinuation<Void, Never>?
    init(frames: Int, onTick: @escaping @MainActor () -> Void) {
        self.remaining = frames
        self.onTick = onTick
    }
    @objc func step(_ sender: CADisplayLink) {
        guard remaining > 0 else {
            finish()
            return
        }
        remaining -= 1
        onTick()
        if remaining == 0 {
            finish()
        }
    }
    func runToCompletion() async {
        guard remaining > 0 else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let dl = CADisplayLink(target: self, selector: #selector(step(_:)))
            dl.add(to: .main, forMode: .common)
            self.link = dl
        }
    }
    func finish() {
        link?.invalidate()
        link = nil
        let cont = continuation
        continuation = nil
        cont?.resume()
    }
}

@MainActor @Observable final class SettledEnvironmentTestDriver {
    var colorScheme: ColorScheme
    var dynamicTypeSize: DynamicTypeSize
    var reduceMotion: Bool
    var legibilityWeight: LegibilityWeight?
    var layoutDirection: LayoutDirection
    var scenePhase: ScenePhase
    var palette: CompanionPalette
    var performanceCounter: AnnexPerformanceCounter
    var openURLTag: String
    let onOpenURL: @MainActor (String, URL) -> Void

    nonisolated deinit {}

    init(
        colorScheme: ColorScheme,
        dynamicTypeSize: DynamicTypeSize,
        reduceMotion: Bool,
        legibilityWeight: LegibilityWeight?,
        layoutDirection: LayoutDirection,
        scenePhase: ScenePhase,
        palette: CompanionPalette,
        performanceCounter: AnnexPerformanceCounter,
        openURLTag: String,
        onOpenURL: @escaping @MainActor (String, URL) -> Void
    ) {
        self.colorScheme = colorScheme
        self.dynamicTypeSize = dynamicTypeSize
        self.reduceMotion = reduceMotion
        self.legibilityWeight = legibilityWeight
        self.layoutDirection = layoutDirection
        self.scenePhase = scenePhase
        self.palette = palette
        self.performanceCounter = performanceCounter
        self.openURLTag = openURLTag
        self.onOpenURL = onOpenURL
    }
}

struct SettledEnvironmentTestWrapper: View {
    let driver: SettledEnvironmentTestDriver
    let store: CompanionStore
    let agent: CompanionAgent

    var body: some View {
        let tag = driver.openURLTag
        let handler = driver.onOpenURL
        NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }
        .environment(\.colorScheme, driver.colorScheme)
        .environment(\.dynamicTypeSize, driver.dynamicTypeSize)
        .environment(\.legibilityWeight, driver.legibilityWeight)
        .environment(\.layoutDirection, driver.layoutDirection)
        .environment(\.scenePhase, driver.scenePhase)
        .environment(\.companionPalette, driver.palette)
        .environment(\.companionPerformanceCounter, driver.performanceCounter)
        .environment(\.openURL, OpenURLAction { url in
            handler(tag, url)
            return .handled
        })
    }
}

/// A direct hosting root exposes SwiftUI's AX nodes to hosted XCTest without the
/// automation-only UIScrollView adapter. Uses the production split, rows, layout and tail AX modifier.
struct AccessibilityTranscriptRootHarness: View {
    let store: CompanionStore
    let target: CompanionTarget
    @State private var settledCache = CompanionTranscriptSectionCache(collectsScopeMetadata: true)
    @State private var tailCache = CompanionTranscriptSectionCache(collectsScopeMetadata: false)
    @State private var frameSink = CompanionLayoutFrameSink()
    @State private var invalidator = CompanionSettledLayoutInvalidator()
    @State private var visibility = CompanionTranscriptViewportVisibility()
    @State private var liveSnapshots = CompanionTranscriptLiveSnapshots()
    @State private var relay: CompanionOpenURLRelay

    init(store: CompanionStore, target: CompanionTarget) {
        self.store = store
        self.target = target
        _relay = State(initialValue: CompanionOpenURLRelay(scope: .init(
            storeIdentity: ObjectIdentifier(store), target: target, archiveSessionID: nil, isArchive: false)))
    }

    var body: some View {
        let _ = store.drafts[target]
        let rows = CompanionTimelineFolding.rows(for: store.conversation(for: target).items)
        let entries = CompanionTimelineWindow(rows: rows, limit: 50).entries
        let split = CompanionTranscriptSplit.split(entries)
        let state = CompanionTranscriptEntryState(
            canRetry: false, canRemoveQueued: false, canRespond: false, persistentApprovals: false,
            hostName: nil, richContentAvailable: false, richContentUnavailableMessage: "", recoveryIsVisible: false)
        let settledRevision = settledCache.update(entries: split.settled, removesLeadingTopPadding: true,
            hintRowID: nil, queuePositions: [:], target: target, entryCapabilities: [], entryState: state)
        let tailRevision = tailCache.update(entries: split.tail, removesLeadingTopPadding: false,
            hintRowID: nil, queuePositions: [:], target: target, entryCapabilities: [], entryState: state)
        CompanionTranscriptRootLayout(topPadding: 0, sink: frameSink, settledHeightVersion: 0) {
            Text("History").accessibilityElement(children: .contain).accessibilitySortPriority(3)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .header)
            CompanionSettledHostBridge(
                revision: settledRevision, cache: settledCache, store: store,
                expansion: store.transcriptExpansion(for: target), frameSink: frameSink,
                invalidator: invalidator, viewportVisibility: visibility,
                onChildHeightChanged: {}, onAccessibilityFocusInSettled: { _ in })
                .accessibilityElement(children: .contain).accessibilitySortPriority(2)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .settled)
            CompanionTranscriptTailSection(
                revision: tailRevision, cache: tailCache, store: store,
                expansion: store.transcriptExpansion(for: target), liveSnapshots: liveSnapshots,
                frameSink: frameSink, viewportVisibility: visibility)
                .equatable()
                .modifier(CompanionTranscriptTailAccessibilityOrder())
                .accessibilitySortPriority(1)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .tail)
            Color.clear.frame(height: 0).accessibilityElement(children: .contain)
                .accessibilitySortPriority(0)
                .layoutValue(key: CompanionTranscriptPartKey.self, value: .endSpacer)
        }
        .accessibilityElement(children: .contain)
        .environment(\.companionOpenURLRelay, relay)
        .environment(\.scenePhase, .active)
    }
}

struct DirectBridgeEnvironmentWrapper: View {
    let driver: SettledEnvironmentTestDriver
    let revision: UInt64
    let cache: CompanionTranscriptSectionCache
    let store: CompanionStore
    let target: CompanionTarget
    @State private var frameSink = CompanionLayoutFrameSink()
    @State private var invalidator = CompanionSettledLayoutInvalidator()
    @State private var visibility = CompanionTranscriptViewportVisibility()

    var body: some View {
        CompanionSettledHostBridge(
            revision: revision,
            cache: cache,
            store: store,
            expansion: store.transcriptExpansion(for: target),
            frameSink: frameSink,
            invalidator: invalidator,
            viewportVisibility: visibility,
            onChildHeightChanged: {},
            onAccessibilityFocusInSettled: { _ in }
        )
        .environment(\.companionPerformanceCounter, driver.performanceCounter)
        .environment(\.legibilityWeight, driver.legibilityWeight)
    }
}

@MainActor final class SettledHostMockService: CompanionService {
    nonisolated deinit {}
    let preview = CompanionPreviewService()
    var confirmedPaths: [String] = []
    var htmlBody: String = "<h1>Preview</h1>"
    var htmlContentFetchCount = 0
    var sentTexts: [String] = []
    var customHistoryItems: [CompanionTimelineItem]? = nil
    var customHistorySessionID: String = "custom-history"

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        if let customHistoryItems {
            return CompanionHistory(items: customHistoryItems, sessionID: customHistorySessionID)
        }
        return try await preview.history(for: target)
    }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> {
        Set(paths.filter { path in confirmedPaths.contains(where: { $0.utf8.elementsEqual(path.utf8) }) })
    }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        let size = href.hasSuffix(".html") ? htmlBody.utf8.count : 42
        return .file(path: href, name: href, kind: "text", size: size)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await content(reference, target: target, maximumBytes: CompanionContent.maximumPreviewBytes)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent {
        if reference.label.hasSuffix(".html") {
            htmlContentFetchCount += 1
            return CompanionContent(kind: "text", name: reference.label, mimeType: "text/html", size: htmlBody.utf8.count, text: htmlBody)
        }
        return try await preview.content(reference, target: target, maximumBytes: maximumBytes)
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        sentTexts.append(request.text)
        return try await preview.send(request)
    }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { try await preview.cancel(target, clientCommandID: clientCommandID) }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        try await preview.respond(to: approvalID, optionID: optionID, target: target, clientCommandID: clientCommandID)
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { try await preview.spawn(request) }
    func reconnect(hostID: String) async {}
}

@MainActor final class GatedContentMockService: CompanionService {
    nonisolated deinit {}
    let preview = CompanionPreviewService()
    private var continuations: [CheckedContinuation<CompanionContent, Error>] = []
    var pendingCount: Int { continuations.count }

    func resumeFirstWithError() {
        guard !continuations.isEmpty else { return }
        let first = continuations.removeFirst()
        first.resume(throwing: CancellationError())
    }

    func resumeRemainingWithSuccess() {
        let all = continuations
        continuations.removeAll()
        for cont in all {
            cont.resume(returning: CompanionContent(kind: "text", name: "report.txt", mimeType: "text/plain", size: 42, bytes: nil, text: "hello"))
        }
    }

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { try await preview.history(for: target) }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> { Set(paths) }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget { .file(path: href, name: href, kind: "text", size: 42) }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await content(reference, target: target, maximumBytes: CompanionContent.maximumPreviewBytes)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent {
        try await withCheckedThrowingContinuation { continuation in
            continuations.append(continuation)
        }
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { try await preview.send(request) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { try await preview.cancel(target, clientCommandID: clientCommandID) }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        try await preview.respond(to: approvalID, optionID: optionID, target: target, clientCommandID: clientCommandID)
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { try await preview.spawn(request) }
    func reconnect(hostID: String) async {}
}

@MainActor final class NativeTopArchiveHeaderMockService: CompanionService {
    nonisolated deinit {}
    let preview = CompanionPreviewService(showsReadingScenario: true)
    var hasEarlierMessages = false

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        var history = try await preview.history(for: target)
        history.hasEarlierMessages = hasEarlierMessages
        return history
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { try await preview.send(request) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { try await preview.cancel(target, clientCommandID: clientCommandID) }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        try await preview.respond(to: approvalID, optionID: optionID, target: target, clientCommandID: clientCommandID)
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { try await preview.spawn(request) }
    func reconnect(hostID: String) async {}
}
