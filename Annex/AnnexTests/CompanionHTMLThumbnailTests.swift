import XCTest
import WebKit
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

@MainActor final class CompanionHTMLThumbnailTests: XCTestCase {
    func testScopeReplacementRejectsHeldOldReadAndRender() throws {
        var state = CompanionHTMLThumbnailState()
        state.activate("session-a:epoch-1")
        let old = try XCTUnwrap(state.begin("page.html:false"))
        state.activate("session-b:epoch-2")
        let replacement = try XCTUnwrap(state.begin("page.html:false"))
        XCTAssertFalse(state.finish(old, result: .init(status: .rendered, snapshot: Data([1]))))
        state.abandon(old)
        XCTAssertTrue(state.owns(replacement))
        XCTAssertTrue(state.finish(replacement, result: .init(status: .rendered, snapshot: Data([2]))))
        XCTAssertEqual(state.cached("page.html:false")?.snapshot, Data([2]))
        state.activate("session-b:epoch-3")
        XCTAssertNil(state.cached("page.html:false"))
    }
    func testCompletionInvalidationRestartsHeldOperationWithoutScrolling() throws {
        var state = CompanionHTMLThumbnailState()
        state.activate("session")
        let old = try XCTUnwrap(state.begin("file:page.html:false"))
        state.invalidate(["file:page.html:false"])
        let new = try XCTUnwrap(state.begin("file:page.html:false"))
        state.abandon(old)
        XCTAssertTrue(state.owns(new))
        XCTAssertFalse(state.finish(old, result: .init(status: .rendered)))
        XCTAssertTrue(state.finish(new, result: .init(status: .rendered, snapshot: Data([2]))))
        XCTAssertEqual(state.cached("file:page.html:false")?.snapshot, Data([2]))
    }
    func testCompletedOutputOnlyToolInvalidatesItsOwnFiles() {
        let tool = CompanionTool(id: "edit", name: "Edit", summary: "done", output: "Updated `report.html`", state: .completed)
        XCTAssertEqual(CompanionHTMLThumbnailState.completedPaths(in: [.tool(tool)])["edit"], ["report.html"])
    }
    func testForegroundAdmissionRetiresHeldThumbnail() async throws {
        let admitted = expectation(description: "Thumbnail admitted")
        var held: CheckedContinuation<Void, Never>?
        var thumbnail: CompanionHTMLSandbox.Coordinator?
        let task = Task {
            await CompanionHTMLThumbnail.render(path: "held.html", source: "<p>held</p>", dark: false, afterAdmission: { coordinator in
                thumbnail = coordinator
                admitted.fulfill()
                await withCheckedContinuation { held = $0 }
            })
        }
        await fulfillment(of: [admitted], timeout: 5)
        let foreground = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail($0) })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: foreground)
        defer { foreground.retire(); held?.resume(); task.cancel() }
        foreground.update(source: "<p>Human preview</p>", remote: false)
        XCTAssertTrue(thumbnail?.retired == true)
        XCTAssertFalse(foreground.retired)
        XCTAssertNotNil(view)
    }
    func testClippedCardBehindComposerDoesNotRead() async {
        var reads = 0
        let reference = CompanionContentReference.file("page.html")
        let presenter = CompanionContentPresenter(richContentAvailable: true, open: { _ in }, loadHTMLThumbnail: { _, _ in reads += 1; return nil })
        let host = UIHostingController(rootView: VStack(spacing: 0) {
            ScrollView {
                VStack { Color.clear.frame(height: 400); CompanionContentChip(reference: reference, presenter: presenter) }
            }.frame(height: 200).clipped()
            Color.gray.frame(height: 400) // Composer/keyboard leaves only the scroll viewport above it.
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(reads, 0)
    }
    func testRenderedSnapshotIsReused() async throws {
        let source = "<style>body{background:white;color:black}</style><h1>Snapshot cache</h1>"
        let first = await CompanionHTMLThumbnail.render(path: "cache.html", source: source, dark: false)
        let bytes = try XCTUnwrap(first)
        let second = await CompanionHTMLThumbnail.render(path: "cache.html", source: source, dark: false)
        XCTAssertEqual(bytes, second)
        XCTAssertEqual(CompanionHTMLThumbnail.cache[CompanionHTMLThumbnail.key(path: "cache.html", source: source, dark: false)], bytes)
    }
    func testLoadedChipRetainsOffscreenSnapshotOnlyForMatchingContentAndAppearance() async throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 16)).image { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 12, height: 16))
        }
        let bytes = try XCTUnwrap(image.pngData())
        let visibility = CompanionEntryVisibilityToken(isVisible: false)
        var reads = 0
        var cacheLookups = 0
        var reference = CompanionContentReference.file("retained.html")
        var dark = false
        var presenter = CompanionContentPresenter(richContentAvailable: true, open: { _ in },
            cachedHTMLThumbnail: { _, _ in cacheLookups += 1; return bytes },
            loadHTMLThumbnail: { _, _ in reads += 1; return bytes })
        func content() -> some View {
            CompanionContentChip(reference: reference, presenter: presenter)
                .environment(\.companionEntryViewportVisibility, visibility)
                .environment(\.colorScheme, dark ? .dark : .light)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: content())
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func height() -> CGFloat {
            window.layoutIfNeeded()
            return host.sizeThatFits(in: CGSize(width: 350, height: CGFloat.greatestFiniteMagnitude)).height
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertLessThan(height(), 150, "A never-visible chip must not display another chip's cached snapshot")
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(cacheLookups, 0)

        for change in 0..<7 {
            visibility.isVisible = true
            let loaded = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) { height() >= 160 && reads > change }
            XCTAssertTrue(loaded)
            let loadedHeight = height()
            visibility.isVisible = false
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(height(), loadedHeight, accuracy: 1, "Viewport exit must preserve loaded geometry")
            let offscreenReads = reads
            let offscreenLookups = cacheLookups
            switch change {
            case 0: dark.toggle()
            case 1: reference = .file("replacement.html")
            case 2:
                presenter.statScope = .init(target: CompanionPreviewService.target, sessionID: "replacement",
                    roots: .init(), epoch: nil, trust: UUID(), context: .init(sessionID: "replacement"))
            case 3: presenter.htmlRevision += 1
            case 4: presenter.usesScopedHTMLKeyRevisions = true
            case 5:
                let key = CompanionHTMLThumbnailState.rawKey(reference.id + ":" + String(dark))
                presenter.htmlKeyRevisions[key, default: 0] += 1
            default: presenter.htmlResetRevision += 1
            }
            host.rootView = content()
            let invalidated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) { height() < 150 }
            XCTAssertTrue(invalidated, "Content/appearance change \(change) must retire the old offscreen snapshot")
            XCTAssertEqual(reads, offscreenReads, "Invalidating an offscreen chip must not start a read")
            XCTAssertEqual(cacheLookups, offscreenLookups, "Offscreen chips must not fall back to shared cache")
        }
    }
    func testSourceCapAndTimeoutFallBack() async {
        let oversized = String(repeating: "x", count: CompanionHTMLThumbnail.maximumSourceBytes + 1)
        let over = await CompanionHTMLThumbnail.render(path: "large.html", source: oversized, dark: false)
        XCTAssertNil(over)
        let timedOut = await CompanionHTMLThumbnail.render(path: "timeout.html", source: "<p>Hello</p>", dark: false, timeout: 0)
        XCTAssertNil(timedOut)
    }
    func testCacheSeparatesContentAndAppearanceAndStaysBounded() {
        let first = CompanionHTMLThumbnail.key(path: "page.html", source: "one", dark: false)
        XCTAssertEqual(first, CompanionHTMLThumbnail.key(path: "page.html", source: "one", dark: false))
        XCTAssertNotEqual(first, CompanionHTMLThumbnail.key(path: "page.html", source: "two", dark: false))
        XCTAssertNotEqual(first, CompanionHTMLThumbnail.key(path: "page.html", source: "one", dark: true))
        for index in 0..<100 { CompanionHTMLThumbnail.remember(Data([1]), for: String(index)) }
        XCTAssertLessThanOrEqual(CompanionHTMLThumbnail.cache.count, 24)
        XCTAssertEqual(CompanionHTMLThumbnail.cache["99"], Data([1]))
        CompanionHTMLThumbnail.remember(Data([1]), for: "76")
        CompanionHTMLThumbnail.remember(Data([2]), for: "new")
        XCTAssertNotNil(CompanionHTMLThumbnail.cache["76"])
        XCTAssertNil(CompanionHTMLThumbnail.cache["77"])
        XCTAssertEqual(CompanionHTMLThumbnail.cache.count, 24)
    }
    func testRenderBlocksNetworkAndInlineScripts() async throws {
        let trap = try CompanionHTMLNetworkTrap()
        try await trap.start()
        defer { trap.close() }
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { _ in })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, scripts: false)
        defer { coordinator.retire() }
        let probe = CompanionHTMLNativeLoadProbe(view: view, coordinator: coordinator)
        coordinator.update(source: "<p id='result'>unchanged</p><script>document.getElementById('result').textContent='script ran';fetch('\(trap.http)/script')</script><img src='\(trap.http)/image'><style>@import url('\(trap.http)/style');</style>", remote: false)
        try await probe.waitForFinish()
        let text = try await view.evaluateJavaScript("document.getElementById('result').textContent") as? String
        XCTAssertEqual(text, "unchanged")
        let requests = trap.snapshot
        XCTAssertEqual(requests.tcpConnections, 0)
        XCTAssertTrue(requests.paths.isEmpty)
    }
    func testThumbnailWebViewDisablesPageScripts() {
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { _ in })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator, scripts: false)
        defer { coordinator.retire() }
        XCTAssertFalse(view.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(view.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
    }

    func testFullEventPresenterEqualityUsesStableActionSource() {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let targetA = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let targetB = CompanionTarget(hostID: "h", projectID: "p", agentID: "b")
        let id = UUID()
        let first = CompanionFullEventPresenter(
            actionSource: .init(presentationID: id, storeIdentity: ObjectIdentifier(store), target: targetA),
            open: { _ in }, canApprove: { _ in true }, reason: { _ in nil })
        let second = CompanionFullEventPresenter(
            actionSource: .init(presentationID: id, storeIdentity: ObjectIdentifier(store), target: targetA),
            open: { _ in }, canApprove: { _ in true }, reason: { _ in nil })
        let differentTarget = CompanionFullEventPresenter(
            actionSource: .init(presentationID: id, storeIdentity: ObjectIdentifier(store), target: targetB),
            open: { _ in }, canApprove: { _ in true }, reason: { _ in nil })
        let differentPresentation = CompanionFullEventPresenter(
            actionSource: .init(presentationID: UUID(), storeIdentity: ObjectIdentifier(store), target: targetA),
            open: { _ in }, canApprove: { _ in true }, reason: { _ in nil })
        let unkeyed = CompanionFullEventPresenter(open: { _ in }, canApprove: { _ in true }, reason: { _ in nil })

        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, differentTarget)
        XCTAssertNotEqual(first, differentPresentation)
        XCTAssertNotEqual(unkeyed, unkeyed)
        XCTAssertNotEqual(first, unkeyed)
    }

    func testStreamingDeltasAndUnrelatedHostUpdatesDoNotRebuildContentPreviewsOrFullEventButton() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        defer { store.stop() }
        let host = CompanionHost(id: "host-a", name: "Desktop A", endpoint: "127.0.0.1:8443", connection: .connected, projects: [
            .init(id: "proj-0", name: "Project 0", agents: [
                .init(id: .init(hostID: "host-a", projectID: "proj-0", agentID: "worker"), name: "Worker", subtitle: "Agent", status: .working),
                .init(id: .init(hostID: "host-a", projectID: "proj-0", agentID: "other"), name: "Other", subtitle: "Agent", status: .idle)
            ])
        ], richContentAvailable: true, canStatFiles: true)
        let target = CompanionTarget(hostID: "host-a", projectID: "proj-0", agentID: "worker")
        store.apply(.hosts([host]))
        let tools: [CompanionTimelineItem] = (0..<60).map { idx in
            .tool(.init(id: "tool-\(idx)", name: "Edit", summary: "edit",
                        output: "Updated `Sources/File\(idx).swift`", state: .completed))
        }
        store.apply(.timeline(target, items: tools, sequence: 60, reset: true, sessionID: "sess"))

        var reply = CompanionMessage(id: "live-1", role: .assistant, text: "", isStreaming: true)
        reply.appendStreamingText("Initial ")
        store.apply(.upsert(target, .message(reply), sequence: 61))

        let ref = try XCTUnwrap(CompanionEventReference(event: .object([
            "type": .string("tool_call_update"),
            "sessionId": .string("sess"),
            "seq": .integer(60),
            "truncation": .object(["output": .bool(true)])
        ])))

        let approval = CompanionApproval(id: "appr-1", toolName: "Bash", summary: "swift test",
                                         title: "Run tests", detail: nil, options: [
                                            .init(id: "allow", label: "Allow once", kind: .allowOnce),
                                            .init(id: "deny", label: "Deny", kind: .rejectOnce)
                                         ])
        var previewBodies = 0
        var fullEventButtonBodies = 0
        var approvalCardBodies = 0
        CompanionConversationBuildProbe.recordContentPreviews = { if $0 == target { previewBodies += 1 } }
        CompanionConversationBuildProbe.recordFullEventButton = { fullEventButtonBodies += 1 }
        CompanionConversationBuildProbe.recordApprovalCard = { if $0 == "appr-1" { approvalCardBodies += 1 } }
        defer {
            CompanionConversationBuildProbe.recordContentPreviews = nil
            CompanionConversationBuildProbe.recordFullEventButton = nil
            CompanionConversationBuildProbe.recordApprovalCard = nil
        }

        let root = VStack {
            CompanionFullEventButton(reference: ref)
            CompanionApprovalCard(approval: approval, queuePosition: "1 of 1", canRespond: true,
                                  actionsArePinned: true, persistentApprovals: false) { _ in }
        }
        .companionContentPreviews(store: store, target: target)
        let controller = UIHostingController(rootView: root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))

        // Reset after initial mount + cachedLinkAction seeding.
        previewBodies = 0
        fullEventButtonBodies = 0
        approvalCardBodies = 0

        // 1. Streaming assistant chunks into an active reply must never rebuild ContentPreviews, FullEventButton, or ApprovalCard.
        for step in 1...20 {
            reply.appendStreamingText("Chunk \(step) ")
            store.apply(.upsert(target, .message(reply), sequence: 61 + step))
            controller.view.layoutIfNeeded()
        }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(previewBodies, 0, "Streaming chunks must not re-evaluate CompanionContentPreviews")
        XCTAssertEqual(fullEventButtonBodies, 0, "Streaming chunks must not rebuild CompanionFullEventButton")
        XCTAssertEqual(approvalCardBodies, 0, "Streaming chunks must not rebuild CompanionApprovalCard")

        // 2. Updating an existing completed tool's output in place notifies CompanionContentPreviews via completedToolFilePaths
        //    without altering conversationChrome, proving Equatable FullEventPresenter + stable OpenURLAction shield descendants.
        let updatedTool = CompanionTool(id: "tool-0", name: "Edit", summary: "edit",
                                        output: "Updated `report.html`", state: .completed)
        store.apply(.upsert(target, .tool(updatedTool), sequence: 82))
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertGreaterThan(previewBodies, 0, "Updated completed tool should notify CompanionContentPreviews")
        XCTAssertEqual(fullEventButtonBodies, 0, "Equatable CompanionFullEventPresenter must not invalidate CompanionFullEventButton")
        XCTAssertEqual(approvalCardBodies, 0, "Equatable CompanionFullEventPresenter + stable OpenURLAction must not invalidate CompanionApprovalCard")

        // 3. Unrelated sibling agent status update may re-run CompanionContentPreviews via store.hosts,
        //    but Equatable CompanionFullEventPresenter must still shield CompanionFullEventButton.
        var updatedHost = host
        updatedHost.projects[0].agents[1].status = .working
        store.apply(.hosts([updatedHost]))
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fullEventButtonBodies, 0, "Equatable CompanionFullEventPresenter must not invalidate CompanionFullEventButton on sibling status update")
    }

    func testReplacementOpenURLAndRootPreviewHandlersTakeEffectImmediately() async throws {
        final class ActionBox {
            var trigger: ((URL) -> Void)?
        }
        struct ProbeView: View {
            let box: ActionBox
            @Environment(\.openURL) private var openURL
            var body: some View {
                let _ = { box.trigger = { url in openURL(url) } }()
                Text("Probe")
            }
        }
        struct HostView: View {
            let store: CompanionStore
            let target: CompanionTarget
            let box: ActionBox
            let generation: Int
            let onExternal: (Int) -> Void
            let onRootPreview: (Int) -> Void
            var body: some View {
                ProbeView(box: box)
                    .companionContentPreviews(store: store, target: target)
                    .environment(\.openURL, OpenURLAction { _ in onExternal(generation); return .handled })
                    .environment(\.companionRootContentPreview, CompanionRootContentPreviewAction(
                        open: { _ in onRootPreview(generation) },
                        dismissForTarget: { _ in }
                    ))
            }
        }

        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host-a", projectID: "proj-0", agentID: "worker")
        let box = ActionBox()
        var externalHits: [Int] = []
        var previewHits: [Int] = []

        let controller = UIHostingController(rootView: HostView(
            store: store, target: target, box: box, generation: 0,
            onExternal: { externalHits.append($0) },
            onRootPreview: { previewHits.append($0) }
        ))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        // Replace parent OpenURLAction and companionRootContentPreview for the exact same store & target.
        controller.rootView = HostView(
            store: store, target: target, box: box, generation: 1,
            onExternal: { externalHits.append($0) },
            onRootPreview: { previewHits.append($0) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        let trigger = try XCTUnwrap(box.trigger)
        trigger(try XCTUnwrap(URL(string: "https://example.com")))
        trigger(try XCTUnwrap(URL(string: "Sources/App.swift")))
        XCTAssertEqual(externalHits, [1], "Replacement OpenURLAction must be invoked")
        XCTAssertEqual(previewHits, [1], "Replacement companionRootContentPreview must be invoked")
    }

    func testContentPreviewsRemovalReleasesExternalOpenURLCapture() async throws {
        final class Token {}
        struct Container: View {
            let store: CompanionStore
            let target: CompanionTarget
            let mounted: Bool
            let action: OpenURLAction
            var body: some View {
                Group {
                    if mounted {
                        Text("Mounted").companionContentPreviews(store: store, target: target)
                    } else {
                        Text("Unmounted")
                    }
                }
                .environment(\.openURL, action)
            }
        }

        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host-a", projectID: "proj-0", agentID: "worker")

        weak var weakToken: Token?
        let controller: UIHostingController<Container> = {
            let token = Token()
            weakToken = token
            let action = OpenURLAction { _ in _ = token; return .handled }
            return UIHostingController(rootView: Container(store: store, target: target, mounted: true, action: action))
        }()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(weakToken)

        controller.rootView = Container(store: store, target: target, mounted: false, action: OpenURLAction { _ in .handled })
        controller.view.layoutIfNeeded()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while weakToken != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(weakToken, "Removing CompanionContentPreviews must not retain the previous OpenURLAction closure")
    }

    func testMarkdownBlockPresenterEqualityUsesPresentationID() {
        let id = UUID()
        let first = CompanionMarkdownBlockPresenter(presentationID: id, open: { _ in })
        let second = CompanionMarkdownBlockPresenter(presentationID: id, open: { _ in })
        let different = CompanionMarkdownBlockPresenter(presentationID: UUID(), open: { _ in })
        let unkeyed = CompanionMarkdownBlockPresenter(open: { _ in })

        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, different)
        XCTAssertNotEqual(unkeyed, unkeyed)
        XCTAssertNotEqual(first, unkeyed)
    }

    @MainActor @Observable final class AncestorRebuildDriver {
        var tick = 0
    }

    func testAncestorRebuildsDoNotInvalidateOpenURLOrMarkdownBlockPresenter() async throws {
        @MainActor final class Counters {
            var plainTicks: [Int] = []
            var fullEventTicks: [Int] = []
            var openURLTicks: [Int] = []
            var markdownPresenterTicks: [Int] = []
            var currentTick = 0
            var openURLTrigger: ((URL) -> Void)?
            var markdownTrigger: ((CompanionMarkdownBlockPreview) -> Void)?
        }
        struct SettledPlainRow: View, Equatable {
            let counters: Counters
            nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
                ObjectIdentifier(lhs.counters) == ObjectIdentifier(rhs.counters)
            }
            var body: some View {
                let _ = { counters.plainTicks.append(counters.currentTick) }()
                Text("Plain Row")
            }
        }
        struct SettledFullEventRow: View, Equatable {
            let counters: Counters
            @Environment(\.companionFullEventPresenter) private var presenter
            nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
                ObjectIdentifier(lhs.counters) == ObjectIdentifier(rhs.counters)
            }
            var body: some View {
                let _ = {
                    _ = presenter
                    counters.fullEventTicks.append(counters.currentTick)
                }()
                Text("FullEvent Row")
            }
        }
        struct SettledOpenURLRow: View, Equatable {
            let counters: Counters
            @Environment(\.openURL) private var openURL
            nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
                ObjectIdentifier(lhs.counters) == ObjectIdentifier(rhs.counters)
            }
            var body: some View {
                let _ = {
                    counters.openURLTicks.append(counters.currentTick)
                    counters.openURLTrigger = { url in openURL(url) }
                }()
                Text("OpenURL Row")
            }
        }
        struct SettledMarkdownPresenterRow: View, Equatable {
            let counters: Counters
            @Environment(\.companionMarkdownBlockPresenter) private var presenter
            nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
                ObjectIdentifier(lhs.counters) == ObjectIdentifier(rhs.counters)
            }
            var body: some View {
                let _ = {
                    counters.markdownPresenterTicks.append(counters.currentTick)
                    counters.markdownTrigger = { preview in presenter?.open(preview) }
                }()
                Text("Markdown Row")
            }
        }
        struct HostView: View {
            let store: CompanionStore
            let target: CompanionTarget
            let driver: AncestorRebuildDriver
            let counters: Counters
            var body: some View {
                VStack {
                    Text("Tick \(driver.tick)")
                    SettledPlainRow(counters: counters).equatable()
                    SettledFullEventRow(counters: counters).equatable()
                    SettledOpenURLRow(counters: counters).equatable()
                    SettledMarkdownPresenterRow(counters: counters).equatable()
                }
                .companionContentPreviews(store: store, target: target)
            }
        }

        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let host = CompanionHost(id: "host-a", name: "Desktop A", endpoint: "127.0.0.1:8443", connection: .connected, projects: [
            .init(id: "proj-0", name: "Project 0", agents: [
                .init(id: .init(hostID: "host-a", projectID: "proj-0", agentID: "worker"), name: "Worker", subtitle: "Agent", status: .working),
                .init(id: .init(hostID: "host-a", projectID: "proj-0", agentID: "other"), name: "Other", subtitle: "Agent", status: .idle)
            ])
        ], richContentAvailable: true, canStatFiles: true)
        let target = CompanionTarget(hostID: "host-a", projectID: "proj-0", agentID: "worker")
        store.apply(.hosts([host]))
        let driver = AncestorRebuildDriver()
        let counters = Counters()
        var externalURLs: [URL] = []
        let externalAction = OpenURLAction { url in externalURLs.append(url); return .handled }
        var previewBodies = 0
        CompanionConversationBuildProbe.recordContentPreviews = { if $0 == target { previewBodies += 1 } }
        defer { CompanionConversationBuildProbe.recordContentPreviews = nil }

        let controller = UIHostingController(rootView: HostView(
            store: store, target: target, driver: driver, counters: counters
        ).environment(\.openURL, externalAction))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
        // Prime one warm-up layout tick so UIWindow scene activation settles before measuring 40 steady-state rebuilds.
        driver.tick = 1
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(counters.openURLTicks.isEmpty)
        XCTAssertFalse(counters.markdownPresenterTicks.isEmpty)
        previewBodies = 0
        counters.plainTicks.removeAll()
        counters.fullEventTicks.removeAll()
        counters.openURLTicks.removeAll()
        counters.markdownPresenterTicks.removeAll()

        for step in 1...40 {
            counters.currentTick = step
            driver.tick = 1 + step
            var updatedHost = host
            updatedHost.projects[0].agents[1].status = step.isMultiple(of: 2) ? .idle : .working
            store.apply(.hosts([updatedHost]))
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(25))
        }
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertGreaterThanOrEqual(previewBodies, 40, "Ancestor ticks must re-evaluate CompanionContentPreviews")
        XCTAssertEqual(counters.plainTicks, [], "Control plain row must not rebuild (previewBodies=\(previewBodies))")
        XCTAssertEqual(counters.fullEventTicks, [], "Control fullEvent row must not rebuild (previewBodies=\(previewBodies))")
        XCTAssertEqual(counters.openURLTicks, [], "Ancestor rebuilds must cause 0 settled-row \\.openURL invalidations (previewBodies=\(previewBodies))")
        XCTAssertEqual(counters.markdownPresenterTicks, [], "Ancestor rebuilds must cause 0 settled-row \\.companionMarkdownBlockPresenter invalidations (previewBodies=\(previewBodies))")
        print("ENV_STABILITY_40_TICKS previewBodies=\(previewBodies) plain=\(counters.plainTicks.count) fullEvent=\(counters.fullEventTicks.count) openURL=\(counters.openURLTicks.count) markdownPresenter=\(counters.markdownPresenterTicks.count)")

        // Cached actions still work after repeated ancestor rebuilds.
        let triggerURL = try XCTUnwrap(counters.openURLTrigger)
        let webURL = try XCTUnwrap(URL(string: "https://example.com/after-rebuilds"))
        triggerURL(webURL)
        XCTAssertEqual(externalURLs, [webURL])

        let triggerMarkdown = try XCTUnwrap(counters.markdownTrigger)
        triggerMarkdown(CompanionMarkdownBlockPreview(CompanionMarkdownBlockPreview.Content.code(language: "swift", code: "let x = 1")))
    }

    func testLiveReplacementUpdatesFileRootsWebLinksAndMarkdownBlockPresenter() async throws {
        @MainActor final class ActionBox {
            var openURL: ((URL) -> Void)?
            var openBlock: ((CompanionMarkdownBlockPreview) -> Void)?
        }
        struct ProbeView: View, Equatable {
            let box: ActionBox
            @Environment(\.openURL) private var openURL
            @Environment(\.companionMarkdownBlockPresenter) private var presenter
            nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
                ObjectIdentifier(lhs.box) == ObjectIdentifier(rhs.box)
            }
            var body: some View {
                let _ = {
                    box.openURL = { url in openURL(url) }
                    box.openBlock = { preview in presenter?.open(preview) }
                }()
                Text("Probe")
            }
        }
        struct HostView: View {
            let store: CompanionStore
            let target: CompanionTarget
            let roots: CompanionContentRoots
            let sessionID: String
            let box: ActionBox
            let onExternal: @MainActor (URL) -> Void
            let onRootPreview: @MainActor (CompanionRootContentPreviewRequest) -> Void
            var body: some View {
                ProbeView(box: box).equatable()
                    .companionContentPreviews(store: store, target: target, contentRoots: roots, sessionID: sessionID)
                    .environment(\.openURL, OpenURLAction { url in onExternal(url); return .handled })
                    .environment(\.companionRootContentPreview, CompanionRootContentPreviewAction(
                        open: onRootPreview,
                        dismissForTarget: { _ in }
                    ))
            }
        }

        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let targetA = CompanionTarget(hostID: "host-a", projectID: "proj-0", agentID: "worker-a")
        let targetB = CompanionTarget(hostID: "host-b", projectID: "proj-1", agentID: "worker-b")
        let unixRoots = CompanionContentRoots(paths: ["/repo"], windows: false)
        let windowsRoots = CompanionContentRoots(paths: ["C:\\repo"], windows: true)
        let box = ActionBox()
        var externalLog: [(Int, String)] = []
        var previewLog: [(Int, CompanionTarget, CompanionContentRoots?, CompanionContentReference)] = []

        let controller = UIHostingController(rootView: HostView(
            store: store, target: targetA, roots: windowsRoots, sessionID: "sess-1", box: box,
            onExternal: { externalLog.append((0, $0.absoluteString)) },
            onRootPreview: { previewLog.append((0, $0.target, $0.archiveRoots, $0.reference)) }
        ))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        // Under Windows roots, a file:// URL with percent-encoded backslash (%5C) is rejected as a file link.
        let openURLUnderA = try XCTUnwrap(box.openURL)
        let backslashFileLink = try XCTUnwrap(URL(string: "file:///C:/repo%5Cmain.swift"))
        openURLUnderA(backslashFileLink)
        XCTAssertTrue(previewLog.isEmpty, "Percent-encoded backslash file URL should be rejected under Windows roots")

        // Within the same scope (same store, targetA, sessionID), live roots and handler updates apply to the cached openURL.
        controller.rootView = HostView(
            store: store, target: targetA, roots: unixRoots, sessionID: "sess-1", box: box,
            onExternal: { externalLog.append((1, $0.absoluteString)) },
            onRootPreview: { previewLog.append((1, $0.target, $0.archiveRoots, $0.reference)) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        openURLUnderA(backslashFileLink)
        openURLUnderA(try XCTUnwrap(URL(string: "https://example.com/live")))
        XCTAssertEqual(previewLog.count, 1)
        XCTAssertEqual(previewLog.first?.0, 1)
        XCTAssertEqual(previewLog.first?.1, targetA)
        XCTAssertEqual(previewLog.first?.2, unixRoots)
        XCTAssertEqual(previewLog.first?.3, .link("file:///C:/repo%5Cmain.swift"))
        XCTAssertEqual(externalLog.map(\.0), [1])
        XCTAssertEqual(externalLog.map(\.1), ["https://example.com/live"])

        // Switching scope to targetB retires A's relay: an action captured under A must do nothing, while a fresh tap under B works.
        controller.rootView = HostView(
            store: store, target: targetB, roots: unixRoots, sessionID: "sess-1", box: box,
            onExternal: { externalLog.append((2, $0.absoluteString)) },
            onRootPreview: { previewLog.append((2, $0.target, $0.archiveRoots, $0.reference)) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        openURLUnderA(backslashFileLink)
        openURLUnderA(try XCTUnwrap(URL(string: "https://example.com/stale-from-a")))
        XCTAssertEqual(previewLog.count, 1, "Action taken under A must do nothing after switching to B")
        XCTAssertEqual(externalLog.count, 1, "External action taken under A must do nothing after switching to B")

        let freshOpenURLUnderB = try XCTUnwrap(box.openURL)
        freshOpenURLUnderB(backslashFileLink)
        freshOpenURLUnderB(try XCTUnwrap(URL(string: "https://example.com/fresh-from-b")))
        XCTAssertEqual(previewLog.count, 2)
        XCTAssertEqual(previewLog.last?.0, 2)
        XCTAssertEqual(previewLog.last?.1, targetB)
        XCTAssertEqual(previewLog.last?.2, unixRoots)
        XCTAssertEqual(externalLog.map(\.0), [1, 2])
        XCTAssertEqual(externalLog.map(\.1), ["https://example.com/live", "https://example.com/fresh-from-b"])

        // Live replacement of CompanionMarkdownBlockPresenter (code and table blocks).
        struct PresenterHost: View {
            let box: ActionBox
            let presenter: CompanionMarkdownBlockPresenter
            var body: some View {
                ProbeView(box: box)
                    .environment(\.companionMarkdownBlockPresenter, presenter)
            }
        }
        let presenterBox = ActionBox()
        var blockLog: [(Int, CompanionMarkdownBlockPreview.Content)] = []
        let presenterController = UIHostingController(rootView: PresenterHost(
            box: presenterBox,
            presenter: CompanionMarkdownBlockPresenter(open: { blockLog.append((0, $0.content)) })
        ))
        window.rootViewController = presenterController
        presenterController.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        let codePreview = CompanionMarkdownBlockPreview(CompanionMarkdownBlockPreview.Content.code(language: "swift", code: "print(1)"))
        try XCTUnwrap(presenterBox.openBlock)(codePreview)
        XCTAssertEqual(blockLog.count, 1)
        XCTAssertEqual(blockLog.first?.0, 0)

        presenterController.rootView = PresenterHost(
            box: presenterBox,
            presenter: CompanionMarkdownBlockPresenter(open: { blockLog.append((1, $0.content)) })
        )
        presenterController.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        let tablePreview = CompanionMarkdownBlockPreview(CompanionMarkdownBlockPreview.Content.table(CompanionMarkdownTable(
            alignments: [.leading],
            header: [AttributedString("Col")],
            rows: [[AttributedString("Val")]],
            markdown: "| Col |\n| --- |\n| Val |"
        )))
        try XCTUnwrap(presenterBox.openBlock)(tablePreview)
        XCTAssertEqual(blockLog.count, 2)
        XCTAssertEqual(blockLog.last?.0, 1)
        XCTAssertEqual(blockLog.last?.1, tablePreview.content)
    }

    func testContentPreviewsAndMarkdownPreviewsReleaseCapturesAndHostingController() async throws {
        final class Token {}
        @MainActor final class ActionBox {
            var openURL: ((URL) -> Void)?
        }
        struct ProbeView: View {
            let box: ActionBox
            @Environment(\.openURL) private var openURL
            var body: some View {
                let _ = { box.openURL = { url in openURL(url) } }()
                Text("Mounted")
            }
        }
        struct Container: View {
            let store: CompanionStore
            let target: CompanionTarget
            let box: ActionBox
            let externalAction: OpenURLAction
            let rootPreview: CompanionRootContentPreviewAction
            var body: some View {
                ProbeView(box: box)
                    .companionContentPreviews(store: store, target: target)
                    .environment(\.openURL, externalAction)
                    .environment(\.companionRootContentPreview, rootPreview)
            }
        }

        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host-a", projectID: "proj-0", agentID: "worker")
        let box = ActionBox()

        weak var weakOldExternal: Token?
        weak var weakOldPreview: Token?
        weak var weakNewExternal: Token?
        weak var weakNewPreview: Token?
        weak var weakController: UIHostingController<Container>?

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { window.isHidden = true; window.rootViewController = nil }

        var controller: UIHostingController<Container>? = {
            let oldExternal = Token()
            let oldPreview = Token()
            weakOldExternal = oldExternal
            weakOldPreview = oldPreview
            let view = Container(
                store: store,
                target: target,
                box: box,
                externalAction: OpenURLAction { _ in _ = oldExternal; return .handled },
                rootPreview: CompanionRootContentPreviewAction(
                    open: { _ in _ = oldPreview },
                    dismissForTarget: { _ in _ = oldPreview }
                )
            )
            return UIHostingController(rootView: view)
        }()
        weakController = controller
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller?.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        // Exercise both file and web link paths before replacing handlers.
        let trigger = try XCTUnwrap(box.openURL)
        trigger(try XCTUnwrap(URL(string: "https://example.com")))
        trigger(try XCTUnwrap(URL(string: "Sources/App.swift")))
        XCTAssertNotNil(weakOldExternal)
        XCTAssertNotNil(weakOldPreview)

        // Replace handlers while still mounted: old captures must release promptly.
        do {
            let newExternal = Token()
            let newPreview = Token()
            weakNewExternal = newExternal
            weakNewPreview = newPreview
            controller?.rootView = Container(
                store: store,
                target: target,
                box: box,
                externalAction: OpenURLAction { _ in _ = newExternal; return .handled },
                rootPreview: CompanionRootContentPreviewAction(
                    open: { _ in _ = newPreview },
                    dismissForTarget: { _ in _ = newPreview }
                )
            )
        }
        controller?.view.layoutIfNeeded()
        let replaceDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (weakOldExternal != nil || weakOldPreview != nil), ContinuousClock.now < replaceDeadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(weakOldExternal, "Replacing OpenURLAction must release the previous external handler capture")
        XCTAssertNil(weakOldPreview, "Replacing companionRootContentPreview must release the previous preview capture")

        // Tear down the hosting controller completely (even while box still holds the cached OpenURLAction).
        window.rootViewController = nil
        window.isHidden = true
        controller = nil
        let teardownDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (weakNewExternal != nil || weakNewPreview != nil || weakController != nil), ContinuousClock.now < teardownDeadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(weakNewExternal, "Tearing down CompanionContentPreviews must release the external OpenURLAction capture")
        XCTAssertNil(weakNewPreview, "Tearing down CompanionContentPreviews must release the companionRootContentPreview capture")
        XCTAssertNil(weakController, "CompanionContentPreviews and CompanionMarkdownBlockPreviews must not retain UIHostingController")
    }

    func testScopeSwitchRetiresRetainedPresenterAndOpenURLWithoutCrossAgentRouting() async throws {
        @MainActor final class ActionBox {
            var openURL: OpenURLAction?
            var presenter: CompanionContentPresenter?
        }
        struct ProbeView: View {
            let box: ActionBox
            @Environment(\.openURL) private var openURL
            @Environment(\.companionContentPresenter) private var presenter
            var body: some View {
                let _ = {
                    box.openURL = openURL
                    box.presenter = presenter
                }()
                Text("ScopeProbe")
            }
        }
        struct HostView: View {
            let store: CompanionStore
            let target: CompanionTarget
            let roots: CompanionContentRoots?
            let sessionID: String?
            let box: ActionBox
            let onExternal: @MainActor (URL) -> Void
            let onRootPreview: @MainActor (CompanionRootContentPreviewRequest) -> Void
            var body: some View {
                ProbeView(box: box)
                    .companionContentPreviews(store: store, target: target, contentRoots: roots, sessionID: sessionID)
                    .environment(\.openURL, OpenURLAction { url in onExternal(url); return .handled })
                    .environment(\.companionRootContentPreview, CompanionRootContentPreviewAction(
                        open: onRootPreview,
                        dismissForTarget: { _ in }
                    ))
            }
        }

        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let targetA = CompanionTarget(hostID: "host-a", projectID: "proj-a", agentID: "agent-a")
        let targetB = CompanionTarget(hostID: "host-b", projectID: "proj-b", agentID: "agent-b")
        let rootsA = CompanionContentRoots(paths: ["/repo-a"], windows: false)
        let rootsB = CompanionContentRoots(paths: ["/repo-b"], windows: false)
        let box = ActionBox()
        var externalURLs: [URL] = []
        var previews: [CompanionRootContentPreviewRequest] = []

        let controller = UIHostingController(rootView: HostView(
            store: store, target: targetA, roots: rootsA, sessionID: "sess-a", box: box,
            onExternal: { externalURLs.append($0) },
            onRootPreview: { previews.append($0) }
        ))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        let retainedPresenterA = try XCTUnwrap(box.presenter)
        let retainedOpenURLA = try XCTUnwrap(box.openURL)
        XCTAssertEqual(retainedPresenterA.actionSource.target, targetA)

        // Switch modifier from agent A to agent B.
        controller.rootView = HostView(
            store: store, target: targetB, roots: rootsB, sessionID: "sess-b", box: box,
            onExternal: { externalURLs.append($0) },
            onRootPreview: { previews.append($0) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        // Retained presenter and openURL from A must never resolve against B's roots or scope.
        retainedPresenterA.open(.file("Sources/OnlyInA.swift"))
        var acceptedFileA: Bool?
        retainedOpenURLA(try XCTUnwrap(URL(string: "Sources/OnlyInA.swift"))) { acceptedFileA = $0 }
        var acceptedWebA: Bool?
        retainedOpenURLA(try XCTUnwrap(URL(string: "https://example.com/a"))) { acceptedWebA = $0 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(acceptedFileA, false, "Retired agent A openURL must fail closed for file links")
        XCTAssertEqual(acceptedWebA, false, "Retired agent A openURL must fail closed for web links")
        XCTAssertTrue(previews.isEmpty, "Retained agent A presenter and openURL must not present under B")
        XCTAssertTrue(externalURLs.isEmpty, "Retained agent A openURL must not open external links after retirement")

        // Fresh presenter and openURL under B work normally.
        let presenterB = try XCTUnwrap(box.presenter)
        let openURLB = try XCTUnwrap(box.openURL)
        XCTAssertEqual(presenterB.actionSource.target, targetB)
        presenterB.open(.file("Sources/InB.swift"))
        var acceptedFileB: Bool?
        openURLB(try XCTUnwrap(URL(string: "Sources/LinkInB.swift"))) { acceptedFileB = $0 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(acceptedFileB, true)
        XCTAssertEqual(previews.map(\.target), [targetB, targetB])
        XCTAssertEqual(previews.map(\.archiveRoots), [rootsB, rootsB])

        // Switching archive session for the same targetB retires the previous session's actions.
        controller.rootView = HostView(
            store: store, target: targetB, roots: rootsB, sessionID: "sess-b-2", box: box,
            onExternal: { externalURLs.append($0) },
            onRootPreview: { previews.append($0) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        presenterB.open(.file("Sources/OldSession.swift"))
        var acceptedOldSession: Bool?
        openURLB(try XCTUnwrap(URL(string: "Sources/OldSession.swift"))) { acceptedOldSession = $0 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(acceptedOldSession, false, "Switching archive session must retire the previous openURL")
        XCTAssertEqual(previews.count, 2, "Retained presenter from previous archive session must open nothing")

        // A -> B -> A: switching back to A creates a fresh A relay; old A must remain retired forever.
        controller.rootView = HostView(
            store: store, target: targetA, roots: rootsA, sessionID: "sess-a", box: box,
            onExternal: { externalURLs.append($0) },
            onRootPreview: { previews.append($0) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        retainedPresenterA.open(.file("Sources/StaleOldA.swift"))
        var acceptedStaleA: Bool?
        retainedOpenURLA(try XCTUnwrap(URL(string: "Sources/StaleOldA.swift"))) { acceptedStaleA = $0 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(acceptedStaleA, false, "Old A openURL must remain retired even after returning to A")
        XCTAssertEqual(previews.count, 2, "Old A presenter must remain retired even after returning to A")

        let freshA = try XCTUnwrap(box.openURL)
        var acceptedFreshA: Bool?
        freshA(try XCTUnwrap(URL(string: "Sources/FreshA.swift"))) { acceptedFreshA = $0 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(acceptedFreshA, true)
        XCTAssertEqual(previews.count, 3)
        XCTAssertEqual(previews.last?.target, targetA)

        // live(nil) vs archive(nil) via isArchive must create distinct scopes.
        controller.rootView = HostView(
            store: store, target: targetA, roots: nil, sessionID: nil, box: box,
            onExternal: { externalURLs.append($0) },
            onRootPreview: { previews.append($0) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        let liveOpenURL = try XCTUnwrap(box.openURL)
        let livePresenter = try XCTUnwrap(box.presenter)

        controller.rootView = HostView(
            store: store, target: targetA, roots: CompanionContentRoots(), sessionID: nil, box: box,
            onExternal: { externalURLs.append($0) },
            onRootPreview: { previews.append($0) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        livePresenter.open(.file("Sources/LiveBeforeArchive.swift"))
        var acceptedLiveAfterArchive: Bool?
        liveOpenURL(try XCTUnwrap(URL(string: "Sources/LiveBeforeArchive.swift"))) { acceptedLiveAfterArchive = $0 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(acceptedLiveAfterArchive, false, "Switching live(nil) to archive(nil) must retire live openURL")
        XCTAssertEqual(previews.count, 3, "Switching live(nil) to archive(nil) must retire live presenter")

        // Same target in a different CompanionStore instance retires the old store's relay.
        let archiveOpenURLStore1 = try XCTUnwrap(box.openURL)
        let archivePresenterStore1 = try XCTUnwrap(box.presenter)
        let store2 = CompanionStore(service: CompanionPreviewService())
        defer { store2.stop() }
        controller.rootView = HostView(
            store: store2, target: targetA, roots: CompanionContentRoots(), sessionID: nil, box: box,
            onExternal: { externalURLs.append($0) },
            onRootPreview: { previews.append($0) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        archivePresenterStore1.open(.file("Sources/FromStore1.swift"))
        var acceptedStore1: Bool?
        archiveOpenURLStore1(try XCTUnwrap(URL(string: "Sources/FromStore1.swift"))) { acceptedStore1 = $0 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(acceptedStore1, false, "Replacing CompanionStore for the same target must retire previous openURL")
        XCTAssertEqual(previews.count, 3, "Replacing CompanionStore for the same target must retire previous presenter")
    }

    func testTwoSimultaneousLiveChatsKeepIndependentOpenURLAndPresenters() async throws {
        @MainActor final class ActionBox {
            var openURL: OpenURLAction?
            var presenter: CompanionContentPresenter?
        }
        struct ChatProbe: View {
            let box: ActionBox
            @Environment(\.openURL) private var openURL
            @Environment(\.companionContentPresenter) private var presenter
            var body: some View {
                let _ = {
                    box.openURL = openURL
                    box.presenter = presenter
                }()
                Text("Chat")
            }
        }
        struct DualChatHost: View {
            let store: CompanionStore
            let targetA: CompanionTarget
            let targetB: CompanionTarget
            let boxA: ActionBox
            let boxB: ActionBox
            let driver: AncestorRebuildDriver
            let onRootPreview: @MainActor (CompanionRootContentPreviewRequest) -> Void
            var body: some View {
                HStack {
                    Text("Tick \(driver.tick)")
                    ChatProbe(box: boxA)
                        .companionContentPreviews(store: store, target: targetA)
                    ChatProbe(box: boxB)
                        .companionContentPreviews(store: store, target: targetB)
                }
                .environment(\.companionRootContentPreview, CompanionRootContentPreviewAction(
                    open: onRootPreview,
                    dismissForTarget: { _ in }
                ))
            }
        }

        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let targetA = CompanionTarget(hostID: "host-a", projectID: "proj-a", agentID: "agent-a")
        let targetB = CompanionTarget(hostID: "host-b", projectID: "proj-b", agentID: "agent-b")
        let boxA = ActionBox()
        let boxB = ActionBox()
        let driver = AncestorRebuildDriver()
        var opened: [(CompanionTarget, CompanionContentReference)] = []

        let controller = UIHostingController(rootView: DualChatHost(
            store: store, targetA: targetA, targetB: targetB, boxA: boxA, boxB: boxB, driver: driver,
            onRootPreview: { opened.append(($0.target, $0.reference)) }
        ))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        let openURLA = try XCTUnwrap(boxA.openURL)
        let openURLB = try XCTUnwrap(boxB.openURL)
        let presenterA = try XCTUnwrap(boxA.presenter)
        let presenterB = try XCTUnwrap(boxB.presenter)

        // Rebuild ancestor while both live chats stay mounted.
        driver.tick = 1
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(50))

        openURLA(try XCTUnwrap(URL(string: "Sources/A.swift")))
        openURLB(try XCTUnwrap(URL(string: "Sources/B.swift")))
        presenterA.open(.file("Sources/A2.swift"))
        presenterB.open(.file("Sources/B2.swift"))

        XCTAssertEqual(opened.count, 4)
        XCTAssertEqual(opened[0].0, targetA)
        XCTAssertEqual(opened[0].1, .link("Sources/A.swift"))
        XCTAssertEqual(opened[1].0, targetB)
        XCTAssertEqual(opened[1].1, .link("Sources/B.swift"))
        XCTAssertEqual(opened[2].0, targetA)
        XCTAssertEqual(opened[2].1, .file("Sources/A2.swift"))
        XCTAssertEqual(opened[3].0, targetB)
        XCTAssertEqual(opened[3].1, .file("Sources/B2.swift"))

        // Two separate live modifiers for the SAME target with distinct external/root handlers must not share state.
        struct SameTargetDualHost: View {
            let store: CompanionStore
            let target: CompanionTarget
            let box1: ActionBox
            let box2: ActionBox
            let onExternal1: @MainActor (URL) -> Void
            let onExternal2: @MainActor (URL) -> Void
            let onPreview1: @MainActor (CompanionRootContentPreviewRequest) -> Void
            let onPreview2: @MainActor (CompanionRootContentPreviewRequest) -> Void
            var body: some View {
                HStack {
                    ChatProbe(box: box1)
                        .companionContentPreviews(store: store, target: target)
                        .environment(\.openURL, OpenURLAction { url in onExternal1(url); return .handled })
                        .environment(\.companionRootContentPreview, CompanionRootContentPreviewAction(open: onPreview1, dismissForTarget: { _ in }))
                    ChatProbe(box: box2)
                        .companionContentPreviews(store: store, target: target)
                        .environment(\.openURL, OpenURLAction { url in onExternal2(url); return .handled })
                        .environment(\.companionRootContentPreview, CompanionRootContentPreviewAction(open: onPreview2, dismissForTarget: { _ in }))
                }
            }
        }
        let sameBox1 = ActionBox()
        let sameBox2 = ActionBox()
        var handlerLog: [String] = []
        let sameController = UIHostingController(rootView: SameTargetDualHost(
            store: store, target: targetA, box1: sameBox1, box2: sameBox2,
            onExternal1: { handlerLog.append("ext1:\($0.absoluteString)") },
            onExternal2: { handlerLog.append("ext2:\($0.absoluteString)") },
            onPreview1: { handlerLog.append("prev1:\($0.reference.id)") },
            onPreview2: { handlerLog.append("prev2:\($0.reference.id)") }
        ))
        window.rootViewController = sameController
        sameController.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        try XCTUnwrap(sameBox1.openURL)(try XCTUnwrap(URL(string: "https://one.example")))
        try XCTUnwrap(sameBox2.openURL)(try XCTUnwrap(URL(string: "https://two.example")))
        try XCTUnwrap(sameBox1.presenter).open(.file("One.swift"))
        try XCTUnwrap(sameBox2.presenter).open(.file("Two.swift"))
        XCTAssertEqual(handlerLog, [
            "ext1:https://one.example",
            "ext2:https://two.example",
            "prev1:file:One.swift",
            "prev2:file:Two.swift"
        ])
    }

    func testReleasedStoreFailsClosedForFileAndExternalLinksAndPresenter() async throws {
        let target = CompanionTarget(hostID: "host-a", projectID: "proj-0", agentID: "worker")
        var externalHits = 0
        var previewHits = 0

        // 1. Relay with rootPreview fails closed once its weak store is released.
        weak var weakStoreWithRoot: CompanionStore?
        let relayWithRoot: CompanionOpenURLRelay = {
            let store = CompanionStore(service: CompanionPreviewService())
            defer { store.stop() }
            weakStoreWithRoot = store
            let scope = CompanionOpenURLRelay.Scope(
                storeIdentity: ObjectIdentifier(store), target: target, archiveSessionID: nil, isArchive: false
            )
            let relay = CompanionOpenURLRelay(scope: scope)
            relay.update(
                store: store,
                archiveRoots: nil,
                roots: CompanionContentRoots(paths: ["/repo"], windows: false),
                openExternalURL: OpenURLAction { _ in externalHits += 1; return .handled },
                rootPreview: CompanionRootContentPreviewAction(
                    open: { _ in previewHits += 1 },
                    dismissForTarget: { _ in }
                )
            )
            return relay
        }()

        // 2. Relay without rootPreview (local selected fallback) also fails closed once store is released.
        weak var weakStoreLocal: CompanionStore?
        let relayLocal: CompanionOpenURLRelay = {
            let store = CompanionStore(service: CompanionPreviewService())
            defer { store.stop() }
            weakStoreLocal = store
            let scope = CompanionOpenURLRelay.Scope(
                storeIdentity: ObjectIdentifier(store), target: target, archiveSessionID: nil, isArchive: false
            )
            let relay = CompanionOpenURLRelay(scope: scope)
            relay.update(
                store: store,
                archiveRoots: nil,
                roots: CompanionContentRoots(paths: ["/repo"], windows: false),
                openExternalURL: OpenURLAction { _ in externalHits += 1; return .handled },
                rootPreview: nil
            )
            return relay
        }()

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (weakStoreWithRoot != nil || weakStoreLocal != nil), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(weakStoreWithRoot, "Test store (rootPreview) must be released before checking fail-closed behavior")
        XCTAssertNil(weakStoreLocal, "Test store (local sheet) must be released before checking fail-closed behavior")

        let fileURL = try XCTUnwrap(URL(string: "Sources/App.swift"))
        let webURL = try XCTUnwrap(URL(string: "https://example.com"))

        // Retained relay actions must report .discarded and perform no presentation or external open.
        XCTAssertFalse(relayWithRoot.openPreview(.file("Sources/App.swift")))
        XCTAssertFalse(relayLocal.openPreview(.file("Sources/App.swift")))
        var acceptedRootFile: Bool?
        relayWithRoot.action(fileURL) { acceptedRootFile = $0 }
        var acceptedRootWeb: Bool?
        relayWithRoot.action(webURL) { acceptedRootWeb = $0 }
        var acceptedLocalFile: Bool?
        relayLocal.action(fileURL) { acceptedLocalFile = $0 }
        var acceptedLocalWeb: Bool?
        relayLocal.action(webURL) { acceptedLocalWeb = $0 }
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(acceptedRootFile, false, "File link must return .discarded after store release")
        XCTAssertEqual(acceptedRootWeb, false, "External web link must return .discarded after store release")
        XCTAssertEqual(acceptedLocalFile, false, "Local fallback file link must return .discarded after store release")
        XCTAssertEqual(acceptedLocalWeb, false, "Local fallback web link must return .discarded after store release")
        XCTAssertEqual(previewHits, 0, "rootPreview.open must not be invoked after store release")
        XCTAssertEqual(externalHits, 0, "openExternalURL must not be invoked after store release")
        XCTAssertNil(relayWithRoot.selected, "selected must remain nil after store release")
        XCTAssertNil(relayLocal.selected, "local selected fallback must remain nil after store release")
    }

    func testHeldLoadedCallbackAfterResetOrScopeSwitchDoesNotPopulateDetails() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host-a", projectID: "proj-0", agentID: "worker")
        let host = CompanionHost(id: "host-a", name: "Desktop A", endpoint: "127.0.0.1:8443", connection: .connected, projects: [
            .init(id: "proj-0", name: "Project 0", agents: [
                .init(id: target, name: "Worker", subtitle: "Agent", status: .idle)
            ])
        ], richContentAvailable: true, canStatFiles: true)
        store.apply(.hosts([host]))

        let roots = CompanionContentRoots(paths: ["/repo"], windows: false)
        let scope = CompanionOpenURLRelay.Scope(
            storeIdentity: ObjectIdentifier(store), target: target, archiveSessionID: nil, isArchive: true
        )
        let relay = CompanionOpenURLRelay(scope: scope)
        var capturedRequests: [CompanionRootContentPreviewRequest] = []
        relay.update(
            store: store,
            archiveRoots: roots,
            roots: roots,
            openExternalURL: OpenURLAction { _ in .handled },
            rootPreview: CompanionRootContentPreviewAction(
                open: { capturedRequests.append($0) },
                dismissForTarget: { _ in }
            )
        )

        let ref = CompanionContentReference.file("/repo/app.swift")
        let sample = CompanionContent(kind: "text", name: "app.swift", mimeType: "text/plain", size: 12, text: "let x = 1\n")

        // 1. Hold a loaded callback across a detailsEpoch reset (e.g. roots refresh / reconnect).
        XCTAssertTrue(relay.openPreview(ref, expectedScope: scope))
        let staleAfterReset = try XCTUnwrap(capturedRequests.last)
        relay.invalidateDetails()
        await staleAfterReset.loaded(sample)
        XCTAssertTrue(relay.details.isEmpty, "Loaded callback captured before detailsEpoch reset must not populate current details")

        // 2. Positive control: a fresh preview under the current epoch populates details.
        XCTAssertTrue(relay.openPreview(ref, expectedScope: scope))
        let currentRequest = try XCTUnwrap(capturedRequests.last)
        await currentRequest.loaded(sample)
        XCTAssertNotNil(relay.details[ref.id], "Fresh preview loaded callback in current epoch should populate details")

        // 3. Hold a loaded callback across retirement (A -> B scope switch).
        XCTAssertTrue(relay.openPreview(ref, expectedScope: scope))
        let staleAfterRetire = try XCTUnwrap(capturedRequests.last)
        relay.retire()
        await staleAfterRetire.loaded(sample)
        XCTAssertTrue(relay.details.isEmpty, "Loaded callback held across relay retirement must not populate details")
    }

    func testImmediateTeardownRetiresRetainedActionsSynchronouslyBeforeNextTurn() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host-a", projectID: "proj-0", agentID: "worker")
        var externalHits = 0
        var previewHits = 0

        // Part A: Direct CompanionOpenURLRelayBox deinit must retire synchronously BEFORE any Task hop or sleep.
        let scope = CompanionOpenURLRelay.Scope(
            storeIdentity: ObjectIdentifier(store), target: target, archiveSessionID: nil, isArchive: false
        )
        var relayBox: CompanionOpenURLRelayBox? = CompanionOpenURLRelayBox()
        let retainedRelay = try XCTUnwrap(relayBox?.relay(for: scope))
        retainedRelay.update(
            store: store,
            archiveRoots: nil,
            roots: CompanionContentRoots(paths: ["/repo"], windows: false),
            openExternalURL: OpenURLAction { _ in externalHits += 1; return .handled },
            rootPreview: CompanionRootContentPreviewAction(
                open: { _ in previewHits += 1 },
                dismissForTarget: { _ in }
            )
        )
        let retainedRelayAction = retainedRelay.action
        let fileURL = try XCTUnwrap(URL(string: "Sources/ImmediateAfterDeinit.swift"))
        let webURL = try XCTUnwrap(URL(string: "https://example.com/immediate"))

        // Deallocate the box and immediately exercise retained actions with ZERO await / Task.yield / sleep.
        relayBox = nil
        XCTAssertTrue(retainedRelay.isRetired, "Relay box deinit must synchronously mark its relay retired")
        XCTAssertFalse(retainedRelay.openPreview(.file("Sources/ImmediateAfterDeinit.swift"), expectedScope: scope))
        var syncAcceptedFile: Bool?
        retainedRelayAction(fileURL) { syncAcceptedFile = $0 }
        var syncAcceptedWeb: Bool?
        retainedRelayAction(webURL) { syncAcceptedWeb = $0 }
        XCTAssertEqual(previewHits, 0, "Immediate post-deinit file call must fail closed with no one-turn window")
        XCTAssertEqual(externalHits, 0, "Immediate post-deinit external URL call must fail closed with no one-turn window")
        XCTAssertNil(retainedRelay.selected)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(syncAcceptedFile, false, "Immediate post-deinit file openURL must report .discarded")
        XCTAssertEqual(syncAcceptedWeb, false, "Immediate post-deinit web openURL must report .discarded")

        // Part B: Mounted CompanionContentPreviews unmount retires retained contentPresenter, openURL, and fullEventPresenter cleanly.
        @MainActor final class ActionBox {
            var openURL: OpenURLAction?
            var presenter: CompanionContentPresenter?
            var fullEventPresenter: CompanionFullEventPresenter?
        }
        final class MountToken {}
        struct ProbeView: View {
            let box: ActionBox
            @Environment(\.openURL) private var openURL
            @Environment(\.companionContentPresenter) private var presenter
            @Environment(\.companionFullEventPresenter) private var fullEventPresenter
            var body: some View {
                let _ = {
                    box.openURL = openURL
                    box.presenter = presenter
                    box.fullEventPresenter = fullEventPresenter
                }()
                Text("Mounted")
            }
        }
        struct Container: View {
            let store: CompanionStore
            let target: CompanionTarget
            let mounted: Bool
            let box: ActionBox
            let externalAction: OpenURLAction
            let onRootPreview: @MainActor (CompanionRootContentPreviewRequest) -> Void
            var body: some View {
                Group {
                    if mounted {
                        ProbeView(box: box).companionContentPreviews(store: store, target: target)
                    } else {
                        Text("Unmounted")
                    }
                }
                .environment(\.openURL, externalAction)
                .environment(\.companionRootContentPreview, CompanionRootContentPreviewAction(
                    open: onRootPreview,
                    dismissForTarget: { _ in }
                ))
            }
        }

        let box = ActionBox()
        let connectedHost = CompanionHost(id: "host-a", name: "Desktop A", endpoint: "127.0.0.1:8443", connection: .connected, projects: [
            .init(id: "proj-0", name: "Project 0", agents: [
                .init(id: target, name: "Worker", subtitle: "Agent", status: .working)
            ])
        ], richContentAvailable: true, canStatFiles: true)
        store.apply(.hosts([connectedHost]))
        store.apply(.timeline(target, items: [], sequence: 1, reset: true, sessionID: "sess"))
        let sampleApproval = CompanionApproval(
            id: "appr-unmount", toolName: "Bash", summary: "ls", title: "List", detail: nil,
            options: [.init(id: "allow", label: "Allow once", kind: .allowOnce)]
        )
        let sampleEventRef = try XCTUnwrap(CompanionEventReference(event: .object([
            "type": .string("tool_call_update"),
            "sessionId": .string("sess"),
            "seq": .integer(1),
            "truncation": .object(["output": .bool(true)])
        ])))
        weak var weakToken: MountToken?
        let controller: UIHostingController<Container> = {
            let token = MountToken()
            weakToken = token
            return UIHostingController(rootView: Container(
                store: store, target: target, mounted: true, box: box,
                externalAction: OpenURLAction { _ in _ = token; externalHits += 1; return .handled },
                onRootPreview: { _ in previewHits += 1 }
            ))
        }()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        let retainedPresenter = try XCTUnwrap(box.presenter)
        let retainedOpenURL = try XCTUnwrap(box.openURL)
        let retainedFullEventPresenter = try XCTUnwrap(box.fullEventPresenter)

        // Positive mounted check for fullEventPresenter before unmount.
        XCTAssertTrue(retainedFullEventPresenter.canApprove(sampleApproval), "Mounted fullEventPresenter must delegate canApprove to live store")
        XCTAssertNil(retainedFullEventPresenter.reason(sampleApproval))

        controller.rootView = Container(
            store: store, target: target, mounted: false, box: box,
            externalAction: OpenURLAction { _ in externalHits += 1; return .handled },
            onRootPreview: { _ in previewHits += 1 }
        )
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let unmountDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while weakToken != nil, ContinuousClock.now < unmountDeadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(weakToken, "Unmounting CompanionContentPreviews must release the old relay and external handler even when contentPresenter, openURL and fullEventPresenter are retained")

        retainedPresenter.open(.file("Sources/AfterUnmount.swift"))
        retainedFullEventPresenter.open(sampleEventRef)
        XCTAssertFalse(retainedFullEventPresenter.canApprove(sampleApproval), "Post-unmount retained fullEventPresenter must fail closed")
        XCTAssertNil(retainedFullEventPresenter.reason(sampleApproval))
        var acceptedFile: Bool?
        retainedOpenURL(try XCTUnwrap(URL(string: "Sources/AfterUnmount.swift"))) { acceptedFile = $0 }
        var acceptedWeb: Bool?
        retainedOpenURL(try XCTUnwrap(URL(string: "https://example.com/after-unmount"))) { acceptedWeb = $0 }

        XCTAssertEqual(previewHits, 0, "Post-unmount presenter/file call must fail closed")
        XCTAssertEqual(externalHits, 0, "Post-unmount external URL call must fail closed")
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(acceptedFile, false, "Post-unmount file openURL must report .discarded")
        XCTAssertEqual(acceptedWeb, false, "Post-unmount web openURL must report .discarded")
    }
}
