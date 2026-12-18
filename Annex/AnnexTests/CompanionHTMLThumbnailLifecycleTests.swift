import XCTest
import SwiftUI
import Observation
import WebKit
@testable import ClubhouseGo

@MainActor final class CompanionHTMLThumbnailLifecycleTests: XCTestCase {
    func testUnrelatedCompletionDoesNotStrandHeldReadOnVisibleCard() async throws {
        try await twoCards(holdRender: false)
    }
    func testUnrelatedCompletionDoesNotStrandHeldRenderOnVisibleCard() async throws {
        try await twoCards(holdRender: true)
    }
    func testTargetedInvalidationDoesNotCancelOrStrandLongHeldSiblingCard() async throws {
        let held = expectation(description: "B long-held read started")
        let model = ThumbnailRequestHarness(holdRender: false, activated: true, usesScopedKeyRevisions: true)
        model.onHeld = { held.fulfill() }
        let window = try mount(model, references: [model.a, model.b])
        defer { model.release(); window.isHidden = true; window.rootViewController = nil }
        await fulfillment(of: [held], timeout: 5)
        // Invalidating A while B's read is held must not cancel B's task or force B to wait on its own lease.
        model.state.invalidate([model.a.id + ":false"])
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.cancelledReads[model.b.id, default: 0], 0,
                       "Invalidating key A must not cancel sibling chip B's task")
        XCTAssertEqual(model.startedReads[model.b.id, default: 0], 1,
                       "Invalidating key A must not start a competing second load for sibling chip B")
        model.release()
        let recovered = await eventually { model.published[model.b.id] != nil }
        XCTAssertTrue(recovered, "Long-held sibling chip B must finish and publish cleanly after A is invalidated")
        XCTAssertEqual(model.startedReads[model.b.id, default: 0], 1,
                       "Sibling chip B must complete on its original single read without waiting out a lease timeout")
    }
    private func twoCards(holdRender: Bool) async throws {
        let held = expectation(description: "B request held")
        let model = ThumbnailRequestHarness(holdRender: holdRender, activated: true)
        model.onHeld = { held.fulfill() }
        let window = try mount(model, references: [model.a, model.b])
        defer { model.release(); window.isHidden = true; window.rootViewController = nil }
        await fulfillment(of: [held], timeout: 5)
        // This is the tool-completion signal. Real chip tasks own all requests and restarts.
        model.state.invalidate([model.a.id + ":false"])
        try await Task.sleep(for: .milliseconds(150))
        model.release()
        let recovered = await eventually { model.published[model.b.id] != nil }
        XCTAssertTrue(recovered, "Visible B must recover after A completes, without scrolling or requesting B manually")
    }
    func testFirstScopeActivationDoesNotStrandVisibleRequest() async throws {
        let held = expectation(description: "Initial request held")
        let model = ThumbnailRequestHarness(holdRender: false, activated: false)
        model.onHeld = { held.fulfill() }
        let window = try mount(model, references: [model.b])
        defer { model.release(); window.isHidden = true; window.rootViewController = nil }
        await fulfillment(of: [held], timeout: 5)
        try await Task.sleep(for: .milliseconds(150))
        model.release()
        let recovered = await eventually { model.published[model.b.id] != nil }
        XCTAssertTrue(recovered, "Initial scope activation must not cancel and strand its first request")
    }
    func testQueueWaitHasAnIndependentBound() async throws {
        let held = expectation(description: "Renderer held")
        var release: CheckedContinuation<Void, Never>?
        let first = Task {
            await CompanionHTMLThumbnail.render(path: UUID().uuidString, source: "<p>A</p>", dark: false,
                timeout: 15, afterAdmission: { _ in
                    held.fulfill()
                    await withCheckedContinuation { release = $0 }
                })
        }
        defer { release?.resume(); first.cancel() }
        await fulfillment(of: [held], timeout: 5)
        var finished = false
        var admitted = false
        let second = Task {
            let result = await CompanionHTMLThumbnail.render(path: UUID().uuidString, source: "<p>B</p>",
                dark: false, timeout: 15, queueTimeout: 0.1, afterAdmission: { _ in admitted = true })
            XCTAssertNil(result)
            finished = true
        }
        defer { second.cancel() }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(finished, "Queue admission must have its own finite deadline")
        XCTAssertFalse(admitted)
    }
    func testNoTextPermanentRefusalsAreCachedWithoutAnotherRead() async {
        let cases: [(CompanionContent, CompanionHTMLThumbnailState.Result.Status)] = [
            (.init(kind: "text", name: "large.html", mimeType: "text/html", size: 9 * 1024 * 1024, tooLarge: true), .overCap),
            (.init(kind: "text", name: "refused.html", mimeType: "text/html", tooLarge: true), .rejected),
            (.init(kind: "text", name: "truncated.html", mimeType: "text/html", truncated: true), .rejected),
            (.init(kind: "text", name: "plain.txt", mimeType: "text/plain"), .rejected),
            (.init(kind: "text", name: "untrusted.html", mimeType: "text/html", permitsScriptedHTML: false), .rejected)
        ]
        for (content, expected) in cases {
            var state = CompanionHTMLThumbnailState()
            state.activate("fixture")
            let binding = Binding(get: { state }, set: { state = $0 })
            let reference = CompanionContentReference.file(content.name)
            var reads = 0
            for _ in 0..<2 {
                let result = await CompanionHTMLThumbnailRequestPipeline.load(reference: reference, dark: false,
                    scope: "fixture", state: binding, isCurrent: { true }, read: {
                        reads += 1
                        return content
                    }, render: { _, _, _ in XCTFail("Refused content must never render"); return nil })
                XCTAssertNil(result)
            }
            XCTAssertEqual(reads, 1, "A permanent no-text refusal must not be fetched again: \(content.name)")
            XCTAssertTrue(state.cached(reference.id + ":false")?.status == expected)
        }
    }
    // Direct pipeline proofs for revision admission and lease contention (wait, reuse, takeover, cancel).
    func testStaleRevisionIsRejectedAtEntryWithoutTakingTheLease() async {
        let box = PipelineStateBox()
        var reads = 0
        let result = await box.load(revision: box.state.revision - 1, read: { reads += 1; return box.card })
        XCTAssertNil(result)
        XCTAssertEqual(reads, 0, "A superseded request must not read")
        XCTAssertNotNil(box.state.begin(box.key), "A superseded request must not hold the lease")
    }
    func testWaiterReusesTheHoldersSnapshotWithExactlyOneRead() async throws {
        let box = PipelineStateBox()
        let gate = PipelineReadGate()
        var reads = 0
        let revision = box.state.revision
        let holder = Task { await box.load(revision: revision, read: { reads += 1; await gate.hold(); return box.card }) }
        try await gate.waitUntilHeld()
        var waiterReads = 0
        let waiter = Task { await box.load(revision: revision, read: { waiterReads += 1; return box.card }) }
        try await Task.sleep(for: .milliseconds(150)) // The waiter is now refused and polling.
        gate.release()
        let held = await holder.value, waited = await waiter.value
        XCTAssertEqual(held, Data([7]))
        XCTAssertEqual(waited, Data([7]), "The waiter must reuse the holder's cached snapshot")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(waiterReads, 0, "Contention must not cause a second read")
    }
    func testWaiterTakesOverAfterTheHolderIsCancelled() async throws {
        let box = PipelineStateBox()
        let gate = PipelineReadGate()
        let revision = box.state.revision
        let holder = Task { await box.load(revision: revision, read: { await gate.hold(); return box.card }) }
        try await gate.waitUntilHeld()
        var waiterReads = 0, renders = 0
        let waiter = Task { await box.load(revision: revision, read: { waiterReads += 1; return box.card },
                                           render: { renders += 1; return Data([9]) }) }
        try await Task.sleep(for: .milliseconds(150))
        holder.cancel()
        gate.release()
        let held = await holder.value, waited = await waiter.value
        XCTAssertNil(held, "The cancelled holder publishes nothing")
        XCTAssertEqual(waited, Data([9]), "The waiter must acquire the abandoned lease and render")
        XCTAssertEqual(waiterReads, 1)
        XCTAssertEqual(renders, 1)
    }
    func testCancellingAWaiterReturnsPromptly() async throws {
        let box = PipelineStateBox()
        let gate = PipelineReadGate()
        let revision = box.state.revision
        let holder = Task { await box.load(revision: revision, read: { await gate.hold(); return box.card }) }
        defer { gate.release(); holder.cancel() }
        try await gate.waitUntilHeld()
        let waiter = Task { await box.load(revision: revision, read: { XCTFail("A cancelled waiter must not read"); return box.card }) }
        try await Task.sleep(for: .milliseconds(150))
        let cancelled = ContinuousClock.now
        waiter.cancel()
        let waited = await waiter.value
        XCTAssertNil(waited)
        XCTAssertLessThan(cancelled.duration(to: .now), .seconds(1), "Cancellation must not wait out the 20-second bound")
    }
    func testRevisionBumpDuringTheWaitExitsWithoutTakingTheNewLease() async throws {
        let box = PipelineStateBox()
        let gate = PipelineReadGate()
        let revision = box.state.revision
        let holder = Task { await box.load(revision: revision, read: { await gate.hold(); return box.card }) }
        defer { gate.release(); holder.cancel() }
        try await gate.waitUntilHeld()
        var waiterReads = 0
        let waiter = Task { await box.load(revision: revision, read: { waiterReads += 1; return box.card }) }
        try await Task.sleep(for: .milliseconds(150))
        // invalidate() releases every lease and bumps the revision. SwiftUI's cancellation of the old-revision
        // task has not arrived yet, so the waiter must notice the revision itself.
        box.state.invalidate([])
        let waited = await waiter.value
        XCTAssertNil(waited)
        XCTAssertEqual(waiterReads, 0, "A superseded waiter must not start a duplicate read")
        XCTAssertNotNil(box.state.begin(box.key), "A superseded waiter must not take the new revision's lease")
    }
    func testTransientRenderFailureRetriesOnNextAppearanceWithoutImmediateRestart() async {
        var state = CompanionHTMLThumbnailState()
        state.activate("fixture")
        let binding = Binding(get: { state }, set: { state = $0 })
        let reference = CompanionContentReference.file("transient.html")
        var reads = 0
        var renders = 0
        // Every in-request retry fails too; only the next appearance may read again.
        let attempts = 1 + CompanionHTMLThumbnailRequestPipeline.transientRenderRetries
        func request() async -> Data? {
            await CompanionHTMLThumbnailRequestPipeline.load(reference: reference, dark: false,
                scope: "fixture", state: binding, renderRetryDelay: .milliseconds(10), isCurrent: { true }, read: {
                    reads += 1
                    return CompanionContent(kind: "text", name: reference.label, mimeType: "text/html", text: "<p>Card</p>")
                }, render: { _, _, _ in
                    renders += 1
                    return renders <= attempts ? nil : Data([7])
                })
        }
        let revision = state.revision
        let first = await request()
        XCTAssertNil(first)
        XCTAssertTrue(state.ready.isEmpty, "A transient failure must not publish readiness and restart its own task")
        XCTAssertEqual(state.revision, revision)
        let nextAppearance = await request()
        XCTAssertEqual(nextAppearance, Data([7]), "Next appearance must retry a transient timeout instead of reusing permanent failure")
        XCTAssertEqual(reads, 2, "In-request retries reuse the source; only the next appearance reads again")
        XCTAssertEqual(renders, attempts + 1)
    }
    func testVisibleCardRecoversFromATransientFailureWithoutScrolling() async throws {
        // A timed-out or refused render records nothing. On a slow device the later serialized
        // cards hit this while they stay on screen (#1051); they must not stay plain.
        let model = ThumbnailRequestHarness(holdRender: false, activated: true)
        model.failingRenders = 1
        // The harness holds B's first read; let it straight through.
        model.onHeld = { Task { @MainActor in model.release() } }
        let window = try mount(model, references: [model.b])
        defer { model.release(); window.isHidden = true; window.rootViewController = nil }
        let recovered = await eventually(within: 5) { model.published[model.b.id] != nil }
        XCTAssertTrue(recovered, "A visible card must retry a transient render failure without scrolling")
        XCTAssertEqual(model.renders, 2)
        XCTAssertEqual(model.reads, 1, "The retry renders the source already read")
        XCTAssertEqual(model.state.ready, [CompanionHTMLThumbnailState.rawKey(model.b.id + ":false")])
    }
    func testVisibleCardReadFailureCostsOneHostReadPerAppearance() async throws {
        let model = ThumbnailRequestHarness(holdRender: false, activated: true)
        model.failingReads = true
        model.onHeld = { Task { @MainActor in model.release() } }
        let window = try mount(model, references: [model.b])
        defer { model.release(); window.isHidden = true; window.rootViewController = nil }
        let attempted = await eventually { model.reads > 0 }
        XCTAssertTrue(attempted)
        // Longer than every render retry pause together: a read failure must not be retried at all.
        let pipeline = CompanionHTMLThumbnailRequestPipeline.self
        try await Task.sleep(for: pipeline.transientRenderRetryDelay * pipeline.transientRenderRetries + .seconds(1))
        XCTAssertEqual(model.reads, 1, "A visible card whose host read fails must not read again until its next appearance")
        XCTAssertEqual(model.renders, 0)
        XCTAssertNil(model.published[model.b.id])
    }
    func testTransientRenderFailureRetriesTheRenderWithoutAnotherRead() async {
        let box = PipelineStateBox()
        var reads = 0, renders = 0
        let result = await box.load(revision: box.state.revision, retryDelay: .milliseconds(10), read: {
            reads += 1; return box.card
        }, render: { renders += 1; return renders == 1 ? nil : Data([7]) })
        XCTAssertEqual(result, Data([7]))
        XCTAssertEqual(reads, 1, "A render retry must reuse the source it already read")
        XCTAssertEqual(renders, 2)
        XCTAssertEqual(box.state.ready, [CompanionHTMLThumbnailState.rawKey(box.key)])
    }
    func testReadFailureIsReadOnceWithoutRetries() async {
        let box = PipelineStateBox()
        var reads = 0, renders = 0
        let result = await box.load(revision: box.state.revision, retryDelay: .milliseconds(10), read: {
            reads += 1; return nil
        }, render: { renders += 1; return Data([7]) })
        XCTAssertNil(result)
        XCTAssertEqual(reads, 1, "A failed host read (404, not shared, refused) must not be retried")
        XCTAssertEqual(renders, 0)
        XCTAssertTrue(box.state.ready.isEmpty, "A failed read stays transient for the next appearance")
    }
    func testRenderRetriesAreBoundedAndEndWithTheirTask() async throws {
        let box = PipelineStateBox()
        var reads = 0, renders = 0
        let exhausted = await box.load(revision: box.state.revision, retryDelay: .milliseconds(10), read: {
            reads += 1; return box.card
        }, render: { renders += 1; return nil })
        XCTAssertNil(exhausted)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(renders, 1 + CompanionHTMLThumbnailRequestPipeline.transientRenderRetries, "Retries must stay bounded")
        XCTAssertTrue(box.state.ready.isEmpty, "A transient failure must not publish readiness and restart its own task")
        XCTAssertNotNil(box.state.begin(box.key), "The exhausted request must release its lease")
        let cancelledBox = PipelineStateBox()
        renders = 0
        let started = ContinuousClock.now
        let task = Task { @MainActor in
            await cancelledBox.load(revision: cancelledBox.state.revision, retryDelay: .seconds(30), read: { cancelledBox.card },
                                    render: { renders += 1; return nil })
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let cancelled = await task.value
        XCTAssertNil(cancelled)
        XCTAssertEqual(renders, 1, "Scrolling away (task cancellation) must end the retries")
        XCTAssertLessThan(started.duration(to: .now), .seconds(5))
        XCTAssertNotNil(cancelledBox.state.begin(cancelledBox.key), "A cancelled retry must release its lease")
    }
    func testQueuedCardGetsItsOwnRenderBudgetAfterAdmission() async throws {
        let held = expectation(description: "First renderer held")
        var release: CheckedContinuation<Void, Never>?
        let first = Task {
            await CompanionHTMLThumbnail.render(path: "queue-first-" + UUID().uuidString,
                source: "<p>First</p>", dark: false, timeout: 15, afterAdmission: { _ in
                    held.fulfill()
                    await withCheckedContinuation { release = $0 }
                })
        }
        defer { release?.resume(); first.cancel() }
        await fulfillment(of: [held], timeout: 5)
        var admitted = false
        let second = Task {
            await CompanionHTMLThumbnail.render(path: "queue-second-" + UUID().uuidString,
                source: "<p>Second</p>", dark: false, afterAdmission: { _ in admitted = true })
        }
        defer { second.cancel() }
        // Queue waiting exceeds the four-second execution budget, without doing any B work.
        try await Task.sleep(for: .milliseconds(4300))
        release?.resume(); release = nil
        _ = await first.value
        let snapshot = await second.value
        XCTAssertTrue(admitted, "Waiting behind another visible card must not consume this card's render budget")
        XCTAssertNotNil(snapshot, "A queued card must receive a full render budget once admitted")
    }
    func testLateRetiredRendererCannotAcceptAnotherRenderersSnapshot() async throws {
        let aReady = expectation(description: "A document served and held")
        let bReady = expectation(description: "B snapshot ready and held")
        var releaseA: CheckedContinuation<Void, Never>?
        var releaseB: CheckedContinuation<Void, Never>?
        let aPath = "late-a-" + UUID().uuidString
        let bPath = "late-b-" + UUID().uuidString
        let aSource = "<body style='background:red'>A</body>"
        let bSource = "<body style='background:blue'>B</body>"
        let a = Task {
            await CompanionHTMLThumbnail.render(path: aPath, source: aSource, dark: false, timeout: 15,
                afterAdmission: { coordinator in
                    while !coordinator.document.served || coordinator.webView?.isLoading != false {
                        if coordinator.retired { return }
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    aReady.fulfill()
                    await withCheckedContinuation { releaseA = $0 }
                })
        }
        defer { releaseA?.resume(); releaseB?.resume(); a.cancel() }
        await fulfillment(of: [aReady], timeout: 5)
        let foreground = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail($0) })
        let foregroundView = CompanionHTMLSandbox.makeWebView(coordinator: foreground)
        foreground.retire() // Human preview relinquishes admission before B starts.
        defer { withExtendedLifetime(foregroundView) {} }
        let b = Task {
            await CompanionHTMLThumbnail.render(path: bPath, source: bSource, dark: false, timeout: 15,
                afterSnapshot: {
                    bReady.fulfill()
                    await withCheckedContinuation { releaseB = $0 }
                })
        }
        defer { b.cancel() }
        await fulfillment(of: [bReady], timeout: 5)
        releaseA?.resume(); releaseA = nil
        let late = await a.value
        XCTAssertNil(late, "Retired A must never accept B's bytes")
        XCTAssertNil(CompanionHTMLThumbnail.cache[CompanionHTMLThumbnail.key(path: aPath, source: aSource, dark: false)])
        releaseB?.resume(); releaseB = nil
        let current = await b.value
        XCTAssertNotNil(current)
        XCTAssertEqual(CompanionHTMLThumbnail.cache[CompanionHTMLThumbnail.key(path: bPath, source: bSource, dark: false)], current)
    }
    private func eventually(within seconds: TimeInterval = 2, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }
    private func mount(_ model: ThumbnailRequestHarness, references: [CompanionContentReference]) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: ThumbnailRequestHarnessView(model: model, references: references))
        window.makeKeyAndVisible()
        return window
    }
}

@MainActor private final class PipelineStateBox {
    var state = CompanionHTMLThumbnailState()
    let reference = CompanionContentReference.file("contended.html")
    var key: String { reference.id + ":false" }
    var card: CompanionContent { CompanionContent(kind: "text", name: reference.label, mimeType: "text/html", text: "<p>Card</p>") }
    init() { state.activate("fixture") }
    func load(revision: Int, retryDelay: Duration = CompanionHTMLThumbnailRequestPipeline.transientRenderRetryDelay,
              read: @escaping @MainActor () async -> CompanionContent?,
              render: @escaping @MainActor () async -> Data? = { Data([7]) }) async -> Data? {
        await CompanionHTMLThumbnailRequestPipeline.load(reference: reference, dark: false, scope: "fixture",
            state: Binding(get: { self.state }, set: { self.state = $0 }), revision: revision,
            renderRetryDelay: retryDelay, isCurrent: { true }, read: read, render: { _, _, _ in await render() })
    }
}

/// Holds one read open until released; independent of SwiftUI and the network.
@MainActor private final class PipelineReadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var held = false
    func hold() async { held = true; await withCheckedContinuation { continuation = $0 } }
    func release() { let pending = continuation; continuation = nil; pending?.resume() }
    func waitUntilHeld() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !held, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(held, "The holder must take the lease and start its read")
    }
}

@Observable @MainActor private final class ThumbnailRequestHarness {
    let a = CompanionContentReference.file("a.html")
    let b = CompanionContentReference.file("b.html")
    let holdRender: Bool
    let usesScopedKeyRevisions: Bool
    var state = CompanionHTMLThumbnailState()
    var published: [String: Data] = [:]
    var startedReads: [String: Int] = [:]
    var cancelledReads: [String: Int] = [:]
    var onHeld: () -> Void = {}
    /// Renders that time out before one succeeds; a timeout publishes nothing.
    var failingRenders = 0
    private(set) var renders = 0
    private(set) var reads = 0
    /// Host reads that fail (404, not shared, refused) and return no content.
    var failingReads = false
    private var held: CheckedContinuation<Void, Never>?
    private var didHold = false
    init(holdRender: Bool, activated: Bool, usesScopedKeyRevisions: Bool = false) {
        self.holdRender = holdRender
        self.usesScopedKeyRevisions = usesScopedKeyRevisions
        if activated { state.activate("fixture") }
    }
    var binding: Binding<CompanionHTMLThumbnailState> { Binding(get: { self.state }, set: { self.state = $0 }) }
    func release() { let continuation = held; held = nil; continuation?.resume() }
    private func hold(_ reference: CompanionContentReference, duringRender: Bool) async {
        guard reference == b, holdRender == duringRender, !didHold else { return }
        didHold = true; onHeld()
        await withCheckedContinuation { held = $0 }
    }
    var presenter: CompanionContentPresenter {
        // Like CompanionContentView: each presenter's loads carry the revision its chip task is keyed by.
        let revision = state.revision
        let resetRev = state.resetRevision
        let keyRevs = state.keyRevisions
        let scoped = usesScopedKeyRevisions
        return .init(richContentAvailable: true, open: { _ in }, loadHTMLThumbnail: { reference, dark in
            let expectedKeyRev: CompanionHTMLThumbnailState.KeyRevision? = scoped
                ? .init(reset: resetRev, key: keyRevs[CompanionHTMLThumbnailState.rawKey(reference.id + ":" + String(dark))] ?? 0)
                : nil
            let result = await CompanionHTMLThumbnailRequestPipeline.load(reference: reference, dark: dark,
                scope: "fixture", state: self.binding, revision: revision, keyRevision: expectedKeyRev, isCurrent: { true }, read: {
                    self.startedReads[reference.id, default: 0] += 1
                    await self.hold(reference, duringRender: false)
                    if Task.isCancelled { self.cancelledReads[reference.id, default: 0] += 1 }
                    self.reads += 1
                    if self.failingReads { return nil }
                    return CompanionContent(kind: "text", name: reference.label, mimeType: "text/html", text: "<p>Card</p>")
                }, render: { _, _, _ in
                    await self.hold(reference, duringRender: true)
                    self.renders += 1
                    return self.renders <= self.failingRenders ? nil : Data([7])
                })
            if !Task.isCancelled, let result { self.published[reference.id] = result }
            return result
        }, htmlReady: state.ready, htmlRevision: state.revision,
        htmlResetRevision: state.resetRevision, htmlKeyRevisions: state.keyRevisions,
        usesScopedHTMLKeyRevisions: scoped)
    }
}

@MainActor private struct ThumbnailRequestHarnessView: View {
    let model: ThumbnailRequestHarness
    let references: [CompanionContentReference]
    var body: some View {
        ScrollView {
            VStack {
                ForEach(references) { CompanionContentChip(reference: $0, presenter: model.presenter) }
            }
        }
        .companionHTMLThumbnailScope("fixture", state: model.binding)
    }
}
