import XCTest
import SwiftUI
@testable import ClubhouseGo

/// #1033: the Dispatcher chat shows a voice call's card, and its summary replaces the pending card in place.
/// Mounts the real conversation view and records what the card's own body shows.
@MainActor final class CompanionVoiceCallCardTests: XCTestCase {
    func testTheDispatcherChatShowsTheCallCardAndItsSummaryReplacesItInPlace() async throws {
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.dispatcherTarget
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now, dispatcher: true)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let title = "Voice call 2026-12-11 09:30 (4 min)"
        let pending = CompanionVoiceCallCard(callID: "call-1", title: title, state: "pending", summary: nil)
        store.apply(.timeline(target, items: [
            .message(.init(id: "before", role: .user, text: "Call me about the launch.")),
            .voiceCall(pending),
            .message(.init(id: "after", role: .assistant, text: "Anything else?")),
        ], sequence: 6_000, reset: true, sessionID: "voice-card"))

        var shown: [CompanionVoiceCallCard] = []
        let oldProbe = CompanionConversationBuildProbe.recordVoiceCall
        CompanionConversationBuildProbe.recordVoiceCall = { shown.append($0) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            CompanionConversationBuildProbe.recordVoiceCall = oldProbe
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey()
            store.stop()
        }
        await waitForCondition(timeout: 10, "the pending card rendered") { shown.last?.callID == "call-1" }
        XCTAssertEqual(shown.last?.text, "Summary pending.")
        XCTAssertEqual(shown.last?.title, title)

        store.apply(.upsert(target, .voiceCall(.init(callID: "call-1", title: title, state: "written",
                                                      summary: "We moved the launch to Friday.")), sequence: 6_001))
        await waitForCondition(timeout: 10, "the summary rendered") { shown.last?.isWritten == true }
        XCTAssertEqual(shown.last?.text, "We moved the launch to Friday.")
        XCTAssertEqual(Set(shown.map(\.callID)), ["call-1"], "One card per call")
        let ids = store.conversation(for: target).items.map(\.id)
        XCTAssertEqual(ids, ["message:before", "voice-call:call-1", "message:after"], "The summary replaced the card where it stands")
    }
}
