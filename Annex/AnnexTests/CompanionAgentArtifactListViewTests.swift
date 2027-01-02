import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

@MainActor final class CompanionAgentArtifactListViewTests: XCTestCase {
    private var teardown: [() -> Void] = []
    override func tearDown() {
        teardown.reversed().forEach { $0() }
        teardown = []
        super.tearDown()
    }

    @MainActor private final class ScopeFlipArtifactService: CompanionService {
        nonisolated deinit {}
        var currentScope: CompanionAgentArtifactScope?
        var requestedScopes: [CompanionAgentArtifactScope] = []
        var nextListHandler: ((CompanionAgentArtifactScope) async throws -> AnnexAgentArtifact.Reply)?
        private var continuation: AsyncStream<CompanionEvent>.Continuation?
        private var fixture = CompanionAgentArtifactFixture()
        private let target: CompanionTarget

        init(target: CompanionTarget, initialScope: CompanionAgentArtifactScope?) {
            self.target = target
            self.currentScope = initialScope
        }

        func events() -> AsyncStream<CompanionEvent> {
            AsyncStream { continuation in
                self.continuation = continuation
                continuation.yield(.hosts(CompanionPreviewService.hosts(now: .now)))
            }
        }

        func agentArtifactScope(for target: CompanionTarget) -> CompanionAgentArtifactScope? {
            target == self.target ? currentScope : nil
        }

        func agentArtifact(_ request: AnnexAgentArtifact.Request, scope: CompanionAgentArtifactScope) async throws -> AnnexAgentArtifact.Reply {
            requestedScopes.append(scope)
            if case .list = request, let handler = nextListHandler {
                nextListHandler = nil
                return try await handler(scope)
            }
            guard currentScope == scope else { throw AnnexTransportError.disconnected }
            let (reply, _) = try fixture.request(request, target: scope.target)
            return reply
        }

        func publishTides() throws -> AnnexAgentArtifact.Change {
            let change = try fixture.change("tides", action: .published, target: target)
            continuation?.yield(.agentArtifact(hostID: target.hostID, change))
            return change
        }
    }

    private func mountList(service: ScopeFlipArtifactService, target: CompanionTarget) throws -> (CompanionStore, UIWindow) {
        let store = CompanionStore(service: service)
        store.start()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionAgentArtifactListView(store: store, target: target)
        })
        window.makeKeyAndVisible()
        teardown.append {
            window.isHidden = true
            window.rootViewController = nil
            store.shutdown()
        }
        return (store, window)
    }

    private func waitForScreenText(_ window: UIWindow, timeout: TimeInterval = 10,
                                   description: String,
                                   predicate: @escaping (String) -> Bool) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(timeout)
        var last = ""
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            last = try ScreenText.joined(in: window.render())
            if predicate(last) { return last }
            try await Task.sleep(for: .milliseconds(80))
        }
        window.layoutIfNeeded()
        last = try ScreenText.joined(in: window.render())
        XCTAssertTrue(predicate(last), "Timed out waiting for \(description); screen text: \(last)")
        return last
    }

    func testBackgroundReloadFailureKeepsReadyListWhenSameScopeIsStillLive() async throws {
        let target = CompanionPreviewService.target
        let epoch1 = CompanionAgentArtifactScope(target: target, transportID: UUID(), epoch: "epoch-1")
        let service = ScopeFlipArtifactService(target: target, initialScope: epoch1)
        let (_, window) = try mountList(service: service, target: target)

        _ = try await waitForScreenText(window, description: "initial Tide Almanac row") {
            $0.contains("Tide Almanac") && $0.contains("v2")
        }

        service.nextListHandler = { _ in throw AnnexTransportError.disconnected }
        _ = try service.publishTides()
        try await waitUntilMet("background reload request on epoch-1") { service.requestedScopes.count >= 2 }
        try await Task.sleep(for: .milliseconds(200))

        let text = try ScreenText.joined(in: window.render())
        XCTAssertTrue(text.contains("Tide Almanac"), "Transient error on live scope must keep ready list; got: \(text)")
        XCTAssertFalse(text.contains("Couldn’t load artifacts") || text.contains("Couldn't load artifacts"), "Transient error must not show retry; got: \(text)")
        XCTAssertFalse(text.contains("Artifacts unavailable"), "Live scope must not show unavailable; got: \(text)")
    }

    func testBackgroundReloadFailureShowsUnavailableWhenScopeBecomesNil() async throws {
        let target = CompanionPreviewService.target
        let epoch1 = CompanionAgentArtifactScope(target: target, transportID: UUID(), epoch: "epoch-1")
        let service = ScopeFlipArtifactService(target: target, initialScope: epoch1)
        let (_, window) = try mountList(service: service, target: target)

        _ = try await waitForScreenText(window, description: "initial Tide Almanac row") {
            $0.contains("Tide Almanac")
        }

        var resumeBackground: CheckedContinuation<AnnexAgentArtifact.Reply, Error>?
        service.nextListHandler = { _ in
            try await withCheckedThrowingContinuation { continuation in
                resumeBackground = continuation
            }
        }
        _ = try service.publishTides()
        try await waitUntilMet("in-flight background reload on epoch-1") { resumeBackground != nil }

        // Desktop disconnects while the background reload is in flight.
        service.currentScope = nil
        resumeBackground?.resume(throwing: AnnexTransportError.disconnected)

        let text = try await waitForScreenText(window, description: "Artifacts unavailable after scope disconnect") {
            $0.contains("Artifacts unavailable")
        }
        XCTAssertFalse(text.contains("Tide Almanac"), "Stale epoch-1 rows must be cleared when scope becomes nil; got: \(text)")
    }

    func testBackgroundReloadFailureReloadsWhenScopeAdvancesToNewEpoch() async throws {
        let target = CompanionPreviewService.target
        let epoch1 = CompanionAgentArtifactScope(target: target, transportID: UUID(), epoch: "epoch-1")
        let epoch2 = CompanionAgentArtifactScope(target: target, transportID: UUID(), epoch: "epoch-2")
        let service = ScopeFlipArtifactService(target: target, initialScope: epoch1)
        let (_, window) = try mountList(service: service, target: target)

        _ = try await waitForScreenText(window, description: "initial Tide Almanac v2 row") {
            $0.contains("Tide Almanac") && $0.contains("v2")
        }

        var resumeBackground: CheckedContinuation<AnnexAgentArtifact.Reply, Error>?
        service.nextListHandler = { _ in
            try await withCheckedThrowingContinuation { continuation in
                resumeBackground = continuation
            }
        }
        _ = try service.publishTides()
        try await waitUntilMet("in-flight background reload on epoch-1") { resumeBackground != nil }

        // Desktop reconnects on epoch-2 while epoch-1's background reload is in flight.
        service.currentScope = epoch2
        resumeBackground?.resume(throwing: AnnexTransportError.disconnected)

        try await waitUntilMet("list reloads on epoch-2") { service.requestedScopes.contains(epoch2) }
        let text = try await waitForScreenText(window, description: "reloaded Tide Almanac v3 row on epoch-2") {
            $0.contains("Tide Almanac") && $0.contains("v3")
        }
        XCTAssertTrue(service.requestedScopes.contains(epoch2))
        XCTAssertTrue(text.contains("v3"), "Reloaded list must reflect epoch-2; got: \(text)")
    }

    func testBackgroundReloadScopeChangeDoesNotLoopWhenNewEpochFails() async throws {
        let target = CompanionPreviewService.target
        let epoch1 = CompanionAgentArtifactScope(target: target, transportID: UUID(), epoch: "epoch-1")
        let epoch2 = CompanionAgentArtifactScope(target: target, transportID: UUID(), epoch: "epoch-2")
        let service = ScopeFlipArtifactService(target: target, initialScope: epoch1)
        let (_, window) = try mountList(service: service, target: target)

        _ = try await waitForScreenText(window, description: "initial Tide Almanac row") {
            $0.contains("Tide Almanac")
        }

        var resumeBackground: CheckedContinuation<AnnexAgentArtifact.Reply, Error>?
        service.nextListHandler = { _ in
            try await withCheckedThrowingContinuation { continuation in
                resumeBackground = continuation
            }
        }
        _ = try service.publishTides()
        try await waitUntilMet("in-flight background reload on epoch-1") { resumeBackground != nil }

        // Reconnect to epoch-2, whose first list fetch also fails while epoch-2 remains live.
        service.currentScope = epoch2
        service.nextListHandler = { _ in throw AnnexTransportError.disconnected }
        resumeBackground?.resume(throwing: AnnexTransportError.disconnected)

        let text = try await waitForScreenText(window, description: "retry screen when epoch-2 initial load fails") {
            $0.contains("Couldn’t load artifacts") || $0.contains("Couldn't load artifacts")
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(service.requestedScopes.filter { $0 == epoch2 }.count, 1,
                       "A failing epoch-2 initial load must settle on retry without looping; got: \(text)")
    }
}
