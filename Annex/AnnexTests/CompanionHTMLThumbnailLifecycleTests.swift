import XCTest
import SwiftUI
import Observation
import WebKit
@testable import ClubhouseGo

@MainActor final class CompanionHTMLThumbnailLifecycleTests: XCTestCase {
    func testCancelledHeldReadDoesNotOwnTheReplacementLease() async {
        var state = CompanionHTMLThumbnailState()
        state.activate("fixture")
        let binding = Binding(get: { state }, set: { state = $0 })
        let held = expectation(description: "Cancelled read remains held")
        var release: CheckedContinuation<Void, Never>?
        let first = Task {
            await CompanionHTMLThumbnailRequestPipeline.load(reference: .file("held.html"), dark: false,
                scope: "fixture", revision: state.revision, state: binding, isCurrent: { true }, read: {
                    held.fulfill()
                    await withCheckedContinuation { release = $0 }
                    return CompanionContent(kind: "text", name: "held.html", mimeType: "text/html", text: "old")
                }, render: { _, _, _ in XCTFail("Cancelled work must not render"); return nil })
        }
        await fulfillment(of: [held], timeout: 5)
        first.cancel()
        let replacement = await CompanionHTMLThumbnailRequestPipeline.load(reference: .file("held.html"), dark: false,
            scope: "fixture", revision: state.revision, state: binding, isCurrent: { true }, read: {
                CompanionContent(kind: "text", name: "held.html", mimeType: "text/html", text: "new")
            }, render: { _, _, _ in Data([7]) })
        XCTAssertEqual(replacement, Data([7]), "Cancellation must release ownership before a visible replacement begins")
        release?.resume()
        let old = await first.value
        XCTAssertNil(old)
        XCTAssertEqual(state.cached(CompanionContentReference.file("held.html").id + ":false")?.snapshot, Data([7]),
                       "Late cancelled work must not abandon or overwrite its replacement")
    }
    func testStaleTaskCannotAcquireAfterScopeActivationOrCompletion() async {
        for activating in [true, false] {
            var state = CompanionHTMLThumbnailState()
            if !activating { state.activate("fixture") }
            let staleRevision = state.revision
            if activating { state.activate("fixture") }
            else { state.invalidate(["unrelated.html:false"]) }
            let binding = Binding(get: { state }, set: { state = $0 })
            var reads = 0
            var renders = 0
            func request(_ revision: Int) async -> Data? {
                await CompanionHTMLThumbnailRequestPipeline.load(reference: .file("visible.html"), dark: false,
                    scope: "fixture", revision: revision, state: binding, isCurrent: { true }, read: {
                        reads += 1
                        return CompanionContent(kind: "text", name: "visible.html", mimeType: "text/html", text: "<p>Visible</p>")
                    }, render: { _, _, _ in renders += 1; return Data([7]) })
            }
            let stale = await request(staleRevision)
            XCTAssertNil(stale, "A task captured before the revision changed must not acquire current ownership")
            XCTAssertEqual(reads, 0, "A stale task must not read before its replacement starts")
            XCTAssertEqual(renders, 0, "A stale task must not render before its replacement starts")
            let current = await request(state.revision)
            XCTAssertEqual(current, Data([7]), "The current visible task must acquire and publish without a manual restart")
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(renders, 1)
        }
    }
    func testUnrelatedCompletionDoesNotStrandHeldReadOnVisibleCard() async throws {
        try await twoCards(holdRender: false)
    }
    func testUnrelatedCompletionDoesNotStrandHeldRenderOnVisibleCard() async throws {
        try await twoCards(holdRender: true)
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
        XCTAssertTrue(recovered, "Initial scope activation must not cancel and strand its first request; \(model.events)")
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
                    scope: "fixture", revision: state.revision, state: binding, isCurrent: { true }, read: {
                        reads += 1
                        return content
                    }, render: { _, _, _ in XCTFail("Refused content must never render"); return nil })
                XCTAssertNil(result)
            }
            XCTAssertEqual(reads, 1, "A permanent no-text refusal must not be fetched again: \(content.name)")
            XCTAssertTrue(state.cached(reference.id + ":false")?.status == expected)
        }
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
                scope: "fixture", revision: state.revision, state: binding, isCurrent: { true }, read: {
                    reads += 1
                    return CompanionContent(kind: "text", name: reference.label, mimeType: "text/html", text: "<p>Card</p>")
                }, render: { _, _, _ in
                    renders += 1
                    return renders == 1 ? nil : Data([7])
                })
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
    private func eventually(_ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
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

@Observable @MainActor private final class ThumbnailRequestHarness {
    let a = CompanionContentReference.file("a.html")
    let b = CompanionContentReference.file("b.html")
    let holdRender: Bool
    var state = CompanionHTMLThumbnailState()
    var published: [String: Data] = [:]
    var events: [String] = []
    var onHeld: () -> Void = {}
    private var held: CheckedContinuation<Void, Never>?
    private var didHold = false
    init(holdRender: Bool, activated: Bool) {
        self.holdRender = holdRender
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
        let revision = state.revision
        return .init(richContentAvailable: true, open: { _ in }, loadHTMLThumbnail: { reference, dark in
            self.events.append("start \(reference.id) revision=\(revision) current=\(self.state.revision) dark=\(dark)")
            let result = await CompanionHTMLThumbnailRequestPipeline.load(reference: reference, dark: dark,
                scope: "fixture", revision: revision, state: self.binding, isCurrent: { true }, read: {
                    await self.hold(reference, duringRender: false)
                    return CompanionContent(kind: "text", name: reference.label, mimeType: "text/html", text: "<p>Card</p>")
                }, render: { _, _, _ in
                    await self.hold(reference, duringRender: true)
                    return Data([7])
                })
            self.events.append("end \(reference.id) revision=\(revision) current=\(self.state.revision) cancelled=\(Task.isCancelled) result=\(result != nil)")
            if !Task.isCancelled, let result { self.published[reference.id] = result }
            return result
        }, htmlReady: state.ready, htmlRevision: revision)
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
