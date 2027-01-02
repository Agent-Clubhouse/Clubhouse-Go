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
                    }, render: { _, _, _, _ in XCTFail("Refused content must never render"); return nil })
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
        XCTAssertLessThan(cancelled.duration(to: .now), .seconds(1), "Cancellation must not wait out the lease bound")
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
        func request() async -> Data? {
            await CompanionHTMLThumbnailRequestPipeline.load(reference: reference, dark: false,
                scope: "fixture", state: binding, isCurrent: { true }, read: {
                    reads += 1
                    return CompanionContent(kind: "text", name: reference.label, mimeType: "text/html", text: "<p>Card</p>")
                }, render: { _, _, _, _ in
                    renders += 1
                    return renders == 1 ? nil : Data([7])
                }, renderAttempts: 1)
        }
        let revision = state.revision
        let first = await request()
        XCTAssertNil(first)
        XCTAssertTrue(state.ready.isEmpty, "A transient failure must not publish readiness and restart its own task")
        XCTAssertEqual(state.revision, revision)
        let nextAppearance = await request()
        XCTAssertEqual(nextAppearance, Data([7]), "Next appearance must retry a transient timeout instead of reusing permanent failure")
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(renders, 2)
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
    func testTimedOutRenderRetriesUnderTheSameRequest() async {
        let box = PipelineStateBox()
        var reads = 0, renders = 0
        let result = await box.load(revision: box.state.revision, read: { reads += 1; return box.card },
                                    render: { renders += 1; return renders == 1 ? nil : Data([7]) })
        XCTAssertEqual(result, Data([7]))
        XCTAssertEqual(renders, 2)
        XCTAssertEqual(reads, 1, "A retry reuses the source already read")
        XCTAssertEqual(box.state.cachedSnapshot(for: box.key), Data([7]))
    }
    func testRenderRetriesAreBoundedByCountAndWindow() async {
        for (window, expected) in [(Duration.seconds(20), 3), (Duration.zero, 1)] {
            let box = PipelineStateBox()
            var renders = 0
            let result = await box.load(revision: box.state.revision, read: { box.card },
                                        render: { renders += 1; return nil }, retryWindow: window)
            XCTAssertNil(result)
            XCTAssertEqual(renders, expected)
            XCTAssertTrue(box.state.ready.isEmpty)
            XCTAssertNotNil(box.state.begin(box.key), "Exhausted retries must release the lease")
        }
    }
    func testLosingOwnershipOrForegroundStopsRenderRetries() async {
        enum Loss: CaseIterable { case invalidated, rescoped, stale, takenOver, takenOverAndClosed, alreadyForeground }
        for loss in Loss.allCases {
            let box = PipelineStateBox()
            var renders = 0
            var current = true
            var epoch: Int? = loss == .alreadyForeground ? nil : 0
            let result = await box.load(revision: box.state.revision, read: { box.card }, render: {
                renders += 1
                switch loss {
                case .invalidated: box.state.invalidate([box.key])
                case .rescoped: box.state.activate("replacement")
                case .stale: current = false
                case .takenOver: epoch = nil
                case .takenOverAndClosed: epoch = 1
                case .alreadyForeground: break
                }
                return nil
            }, isCurrent: { current }, foregroundEpoch: { epoch })
            XCTAssertNil(result)
            XCTAssertEqual(renders, 1, "\(loss)")
        }
    }
    func testCancellationDuringTheRetryDelayReturnsPromptly() async throws {
        let box = PipelineStateBox()
        let rendered = expectation(description: "First attempt timed out")
        var renders = 0
        let revision = box.state.revision
        let request = Task {
            await box.load(revision: revision, read: { box.card },
                           render: { renders += 1; rendered.fulfill(); return nil }, retryDelay: .seconds(30))
        }
        await fulfillment(of: [rendered], timeout: 5)
        let cancelled = ContinuousClock.now
        request.cancel()
        let result = await request.value
        XCTAssertNil(result)
        XCTAssertLessThan(cancelled.duration(to: .now), .seconds(5))
        XCTAssertEqual(renders, 1)
    }
    func testACardCutShortByTheBackgroundRendersAfterTheAppReturns() async throws {
        let box = PipelineStateBox()
        var epoch: Int? = 0
        var reads = 0, renders = 0
        let request = Task {
            await box.load(revision: box.state.revision, read: { reads += 1; return box.card }, render: {
                renders += 1
                if renders == 1 { epoch = nil; return nil }
                return Data([7])
            }, appEpoch: { epoch })
        }
        try await waitUntilMet("The first render") { renders == 1 }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(renders, 1, "Nothing renders in the background"); XCTAssertEqual(reads, 1)
        XCTAssertTrue(box.state.ready.isEmpty, "An interrupted render is not remembered as the card's result")
        let lease = try XCTUnwrap(box.state.begin(box.key), "The lease must be free while the app is away")
        box.state.abandon(lease)
        epoch = 1
        let result = await request.value
        XCTAssertEqual(result, Data([7]))
        XCTAssertEqual(renders, 2)
        XCTAssertEqual(box.state.cachedSnapshot(for: box.key), Data([7]))
    }
    func testAWaitingCardDoesNotTakeTheLeaseInTheBackground() async throws {
        let box = PipelineStateBox()
        let lease = try XCTUnwrap(box.state.begin(box.key))
        var epoch: Int? = 0
        var reads = 0
        let waiter = Task {
            await box.load(revision: box.state.revision, read: { reads += 1; return box.card }, appEpoch: { epoch })
        }
        try await Task.sleep(for: .milliseconds(150))
        epoch = nil
        box.state.abandon(lease)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(reads, 0, "A second card for the same file must not read in the background")
        let free = try XCTUnwrap(box.state.begin(box.key)); box.state.abandon(free)
        epoch = 1
        let result = await waiter.value
        XCTAssertEqual(result, Data([7])); XCTAssertEqual(reads, 1)
    }
    func testACardWaitingInTheBackgroundEndsWhenItsScopeDoes() async throws {
        let box = PipelineStateBox()
        let request = Task {
            await box.load(revision: box.state.revision, read: { XCTFail("No reads in the background"); return nil }, appEpoch: { nil })
        }
        try await Task.sleep(for: .milliseconds(300))
        box.state.activate("replacement")
        let result = await request.value
        XCTAssertNil(result)
    }
    func testEnteringTheBackgroundEndsARealRenderWithoutCachingIt() async throws {
        let releaseWarmUp = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { releaseWarmUp() }
        let path = "background-" + UUID().uuidString, source = "<p>Background</p>"
        let before = try XCTUnwrap(CompanionHTMLThumbnail.visibleAppEpoch)
        var interrupted: CompanionHTMLSandbox.Coordinator?
        let snapshot = await CompanionHTMLThumbnail.render(path: path, source: source, dark: false, afterAdmission: {
            interrupted = $0
            CompanionHTMLThumbnail.appEnteredBackground()
        })
        XCTAssertNil(snapshot)
        XCTAssertEqual(interrupted?.retired, true); XCTAssertNil(interrupted?.document.data)
        XCTAssertNotEqual(CompanionHTMLThumbnail.visibleAppEpoch, before)
        XCTAssertNil(CompanionHTMLThumbnail.cache[CompanionHTMLThumbnail.key(path: path, source: source, dark: false)])
        let again = await CompanionHTMLThumbnail.render(path: path, source: source, dark: false, timeout: 15, launchTimeout: 30)
        XCTAssertNotNil(again, "The next render starts cleanly")
    }
    func testThumbnailLaunchExceeding15SecondsSucceedsBeforeLaunchTimeout() async throws {
        let releaseWarmUp = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { releaseWarmUp() }
        var delayedLoad: Task<Void, Never>?
        defer { delayedLoad?.cancel() }
        var coordinator: CompanionHTMLSandbox.Coordinator?
        var setupArmedAtAdmission = false
        var watchdogArmedAtSnapshot = false
        var heartbeatArmedAtSnapshot = false
        let path = "slow-15s-" + UUID().uuidString
        let snapshot = await CompanionHTMLThumbnail.render(
            path: path,
            source: "<p>Slow launch</p>",
            dark: false,
            timeout: 15,
            launchTimeout: 30,
            afterAdmission: { coord in
                coordinator = coord
                setupArmedAtAdmission = coord.setupWatchdog != nil
                let view = coord.webView
                coord.webView = nil
                delayedLoad = Task { @MainActor in
                    // Exceeds Coordinator's 15 s foreground setup watchdog while staying within launchTimeout (30 s).
                    try? await Task.sleep(for: .milliseconds(15500))
                    guard !Task.isCancelled, !coord.retired, let view else { return }
                    coord.webView = view
                    coord.update(source: "<p>Slow launch served</p>")
                }
            },
            afterSnapshot: {
                watchdogArmedAtSnapshot = coordinator?.watchdog != nil
                heartbeatArmedAtSnapshot = coordinator?.heartbeat != nil
            }
        )
        XCTAssertNotNil(snapshot, "Thumbnail launch exceeding 15 s must succeed before launchTimeout 30 s")
        XCTAssertEqual(coordinator?.watchdogs, .callerManaged)
        XCTAssertFalse(setupArmedAtAdmission, "Caller-managed thumbnail render must not arm the 15 s foreground setupWatchdog")
        XCTAssertFalse(watchdogArmedAtSnapshot, "Caller-managed thumbnail render must not arm the 5 s foreground JS probe watchdog")
        XCTAssertFalse(heartbeatArmedAtSnapshot, "Caller-managed thumbnail render must not schedule foreground JS heartbeat polls")
    }
    func testNonThumbnailSandboxStillArmsSetupWatchdogAndHeartbeat() async throws {
        let releaseWarmUp = try await CompanionHTMLWebKitTestSupport.warmUpAndHold(in: self)
        defer { releaseWarmUp() }
        let coordinator = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail("Unexpected stop: \($0)") })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: coordinator)
        let close = try await CompanionHTMLWebKitTestSupport.mount(view, in: self)
        defer { coordinator.retire(); close(); withExtendedLifetime(view) {} }

        coordinator.update(source: "<p>Managed preview</p>")
        XCTAssertEqual(coordinator.watchdogs, .managed)
        XCTAssertNotNil(coordinator.setupWatchdog, "Non-thumbnail sandbox must still arm the 15 s setup watchdog")

        let committed = await eventually(timeout: .seconds(15)) { coordinator.hasCommitted }
        XCTAssertTrue(committed, "Managed sandbox must commit")
        XCTAssertNil(coordinator.setupWatchdog, "Setup watchdog must clear once committed")

        let heartbeatRunning = await eventually(timeout: .seconds(5)) {
            coordinator.watchdog != nil || coordinator.heartbeat != nil
        }
        XCTAssertTrue(heartbeatRunning, "Non-thumbnail sandbox must still arm its post-commit JS heartbeat/watchdog")
    }
    func testForegroundAdmissionChangesTheIdleEpoch() throws {
        let before = try XCTUnwrap(CompanionHTMLThumbnail.idleForegroundEpoch)
        let foreground = CompanionHTMLSandbox.Coordinator(stopped: { XCTFail($0) })
        let view = CompanionHTMLSandbox.makeWebView(coordinator: foreground)
        defer { foreground.retire(); withExtendedLifetime(view) {} }
        XCTAssertNil(CompanionHTMLThumbnail.idleForegroundEpoch)
        foreground.retire()
        let after = try XCTUnwrap(CompanionHTMLThumbnail.idleForegroundEpoch)
        XCTAssertNotEqual(before, after)
    }
    func testSlowWebKitStartDoesNotConsumeTheRenderBudget() async {
        // Withholds the load past the full render budget (4 s) so the served-wait loop actually waits
        // on launchTimeout, then serves and renders — proving the render timer starts after served.
        var delayedLoad: Task<Void, Never>?
        defer { delayedLoad?.cancel() }
        let snapshot = await CompanionHTMLThumbnail.render(path: "cold-" + UUID().uuidString, source: "<p>Cold</p>",
            dark: false, timeout: 4, launchTimeout: 30, afterAdmission: { coordinator in
                let view = coordinator.webView
                coordinator.webView = nil
                delayedLoad = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(4500))
                    guard !Task.isCancelled, !coordinator.retired, let view else { return }
                    coordinator.webView = view
                    coordinator.update(source: "<p>Cold served</p>")
                }
            })
        XCTAssertNotNil(snapshot)
    }
    func testWebKitThatNeverServesStopsAtTheLaunchBound() async {
        let started = ContinuousClock.now
        var hung: CompanionHTMLSandbox.Coordinator?
        let path = "hung-" + UUID().uuidString, source = "<p>Hung</p>"
        let snapshot = await CompanionHTMLThumbnail.render(path: path, source: source,
            dark: false, timeout: 60, launchTimeout: 0.3, afterAdmission: { coordinator in
                hung = coordinator
                coordinator.webView = nil // The pending load finds no view, so the document is never requested.
            })
        XCTAssertNil(snapshot)
        XCTAssertEqual(hung?.retired, true)
        XCTAssertEqual(hung?.watchdogs, .callerManaged)
        XCTAssertNil(hung?.setupWatchdog)
        XCTAssertNil(CompanionHTMLThumbnail.cache[CompanionHTMLThumbnail.key(path: path, source: source, dark: false)],
                     "A launch-timed-out thumbnail render must never be cached")
        XCTAssertLessThan(started.duration(to: .now), .seconds(20), "The render budget must not extend a hung launch")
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
    func load(revision: Int, read: @escaping @MainActor () async -> CompanionContent?,
              render: @escaping @MainActor () async -> Data? = { Data([7]) },
              isCurrent: @escaping @MainActor () -> Bool = { true },
              retryDelay: Duration = .milliseconds(10), retryWindow: Duration = .seconds(20),
              foregroundEpoch: @escaping @MainActor () -> Int? = { 0 },
              appEpoch: @escaping @MainActor () -> Int? = { 0 }) async -> Data? {
        await CompanionHTMLThumbnailRequestPipeline.load(reference: reference, dark: false, scope: "fixture",
            state: Binding(get: { self.state }, set: { self.state = $0 }), revision: revision,
            isCurrent: isCurrent, read: read, render: { _, _, _, _ in await render() },
            retryDelay: retryDelay, retryWindow: retryWindow, foregroundEpoch: foregroundEpoch, appEpoch: appEpoch)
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
                    return CompanionContent(kind: "text", name: reference.label, mimeType: "text/html", text: "<p>Card</p>")
                }, render: { _, _, _, _ in
                    await self.hold(reference, duringRender: true)
                    return Data([7])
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
