import XCTest
import SwiftUI
import UIKit
@testable import ClubhouseGo

@MainActor final class CompanionDispatcherResetDisappearanceTests: XCTestCase {
    func testClosingOnSettingsDropsAHeldAskBeforeAnyPromptExists() async throws { try await disappearance(off: false, switchOn: false) }
    func testClosingOffSettingsDropsAHeldAskBeforeAnyPromptExists() async throws { try await disappearance(off: true, switchOn: false) }
    func testSwitchingDispatcherOnDropsTheOffSectionsHeldAsk() async throws { try await disappearance(off: true, switchOn: true) }

    private func disappearance(off: Bool, switchOn: Bool) async throws {
        let service = DisappearanceService(off: off)
        let store = CompanionStore(service: service)
        var host = CompanionPreviewService.hosts(now: .now, dispatcher: true)[0]
        host.canEditDispatcherSettings = true; host.controlEpoch = "synthetic-epoch"
        host.dispatcher?.enabled = !off; host.dispatcherSettings = off ? nil : service.settings
        store.apply(.hosts([host]))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let mounted = expectation(description: "Actual settings section mounted")
        let disappeared = expectation(description: "Actual settings section disappeared")
        mounted.assertForOverFulfill = false; disappeared.assertForOverFulfill = false
        let content = ResetDisappearanceContent(store: store, hostID: host.id, off: off,
            appeared: { mounted.fulfill() }, disappeared: { disappeared.fulfill() })
        let controller = UIHostingController(rootView: AnyView(content))
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer {
            service.release(); store.shutdown(); window.isHidden = true
            window.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        await fulfillment(of: [mounted], timeout: 10)
        if off { try await wait { service.readCalls > 0 } } // Complete the off section's availability GET first.
        service.hold = true
        let asking = Task { await store.askDispatcherReset(.forgetEverything, hostID: host.id) }
        try await wait { service.pending != nil }
        XCTAssertNil(store.dispatcherResetPrompt, "The ask GET is genuinely held before presentation")
        if switchOn {
            host.dispatcher?.enabled = true; store.apply(.hosts([host]))
        } else { controller.rootView = AnyView(EmptyView()) }
        await fulfillment(of: [disappeared], timeout: 10)
        service.release(); await asking.value
        XCTAssertNil(store.dispatcherResetPrompt, "A disappeared section cannot publish a late destructive question")
        XCTAssertEqual(service.resetCalls, 0)
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The synthetic settings read was not held"); throw CancellationError()
    }
}

@MainActor private struct ResetDisappearanceContent: View {
    @Bindable var store: CompanionStore
    let hostID: String
    let off: Bool
    let appeared: () -> Void
    let disappeared: () -> Void
    @State private var drafts = CompanionDispatcherSettingsDrafts()
    var body: some View {
        // Eagerly mount all on-state sections; native Form/button behavior has separate UI journeys.
        VStack {
            if off {
                if store.hosts.first(where: { $0.id == hostID })?.dispatcher?.enabled == false {
                    CompanionDispatcherForgetSection(store: store, hostID: hostID, desktopName: "Synthetic desktop")
                        .onAppear(perform: appeared).onDisappear(perform: disappeared)
                }
            } else {
                CompanionDispatcherSettingsSections(store: store, hostID: hostID, options: .init(), drafts: $drafts,
                    loadError: nil, reload: {})
                    .onAppear(perform: appeared).onDisappear(perform: disappeared)
            }
        }
    }
}

@MainActor private final class DisappearanceService: CompanionService {
    let off: Bool
    var settings = CompanionPreviewService.previewDispatcherSettings
    var hold = false
    var pending: CheckedContinuation<Void, Never>?
    var readCalls = 0
    var resetCalls = 0
    init(off: Bool) { self.off = off }
    func release() { pending?.resume(); pending = nil }
    func dispatcherSettings(hostID: String) async throws -> CompanionDispatcherSettings {
        readCalls += 1
        if hold { await withCheckedContinuation { pending = $0 } }
        if off { throw CompanionDispatcherSettingsError.off(expectedState: "synthetic-state") }
        return settings
    }
    func resetDispatcher(_ prompt: CompanionDispatcherResetPrompt, clientCommandID: String) async throws -> CompanionDispatcherResetOutcome {
        resetCalls += 1; throw CancellationError()
    }
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { throw CancellationError() }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { throw CancellationError() }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { throw CancellationError() }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws { throw CancellationError() }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { throw CancellationError() }
    func reconnect(hostID: String) async {}
}
