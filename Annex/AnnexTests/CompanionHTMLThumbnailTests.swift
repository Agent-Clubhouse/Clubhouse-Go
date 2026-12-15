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
        // Flush any post-makeKeyAndVisible scene/window environment activation before measuring steady-state rebuilds.
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(counters.openURLTicks.isEmpty)
        XCTAssertFalse(counters.markdownPresenterTicks.isEmpty)
        previewBodies = 0
        counters.plainTicks.removeAll()
        counters.fullEventTicks.removeAll()
        counters.openURLTicks.removeAll()
        counters.markdownPresenterTicks.removeAll()

        for step in 1...40 {
            counters.currentTick = step
            driver.tick = step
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
            let box: ActionBox
            let onExternal: @MainActor (URL) -> Void
            let onRootPreview: @MainActor (CompanionRootContentPreviewRequest) -> Void
            var body: some View {
                ProbeView(box: box).equatable()
                    .companionContentPreviews(store: store, target: target, contentRoots: roots)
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
            store: store, target: targetA, roots: windowsRoots, box: box,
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
        let cachedOpenURL = try XCTUnwrap(box.openURL)
        let backslashFileLink = try XCTUnwrap(URL(string: "file:///C:/repo%5Cmain.swift"))
        cachedOpenURL(backslashFileLink)
        XCTAssertTrue(previewLog.isEmpty, "Percent-encoded backslash file URL should be rejected under Windows roots")

        // Replace roots (windows -> unix), target, external OpenURLAction, and rootPreview without rebuilding the child probe.
        controller.rootView = HostView(
            store: store, target: targetB, roots: unixRoots, box: box,
            onExternal: { externalLog.append((1, $0.absoluteString)) },
            onRootPreview: { previewLog.append((1, $0.target, $0.archiveRoots, $0.reference)) }
        )
        controller.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        // Invoking the previously captured openURL must observe the new Unix roots, target, and handlers.
        cachedOpenURL(backslashFileLink)
        cachedOpenURL(try XCTUnwrap(URL(string: "https://example.com/live")))
        XCTAssertEqual(previewLog.count, 1)
        XCTAssertEqual(previewLog.first?.0, 1)
        XCTAssertEqual(previewLog.first?.1, targetB)
        XCTAssertEqual(previewLog.first?.2, unixRoots)
        XCTAssertEqual(previewLog.first?.3, .link("file:///C:/repo%5Cmain.swift"))
        XCTAssertEqual(externalLog.map(\.0), [1])
        XCTAssertEqual(externalLog.map(\.1), ["https://example.com/live"])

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
}
