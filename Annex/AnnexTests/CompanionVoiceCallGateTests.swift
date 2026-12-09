import XCTest
import SwiftUI
@testable import ClubhouseGo
import ClubhouseTransport

/// #1061 on the mounted Dispatcher composer: the mic follows the computer's answer, and its action starts the
/// call with nothing in between but the one-time disclosure.
@MainActor final class CompanionVoiceCallGateTests: XCTestCase {
    @MainActor final class Computer {
        nonisolated deinit {}
        let incarnation = UUID(), epoch = UUID()
        var response = Computer.answer(enabled: true)
        var requests = 0
        static func answer(enabled: Bool) -> AnnexHTTPResponse {
            .init(status: 200, data: Data(#"{"availability":{"voice":{"enabled":\#(enabled),"disclosureVersion":2,"reasons":[]}}}"#.utf8))
        }
        func availability() -> CompanionVoiceAvailability {
            .init(binding: { [incarnation, epoch] in .init(hostID: $0, incarnation: incarnation, epoch: epoch) },
                  fetch: { [self] _ in requests += 1; return response }, log: { _ in })
        }
    }
    @MainActor final class Seen {
        nonisolated deinit {}
        var frames: Set<String> = []
        var start: CompanionVoiceStartAction?
        var willStart = 0, didGoLive = 0
    }
    @Observable final class Flags {
        nonisolated deinit {}
        var minimized = false
        var target: CompanionTarget?
    }
    private struct ActionReader: View {
        let seen: Seen
        @Environment(\.companionVoiceStart) private var voiceStart
        var body: some View {
            Color.clear.onAppear { seen.start = voiceStart }
        }
    }
    private struct Fixture: View {
        let voice: CompanionVoiceController
        let availability: CompanionVoiceAvailability
        let store: CompanionStore
        let agent: CompanionAgent
        let enabled: Bool
        let seen: Seen
        @Bindable var flags: Flags
        var body: some View {
            NavigationStack {
                CompanionConversationView(store: store, agent: agent, isVisible: true)
                    .background(ActionReader(seen: seen))
            }
            .modifier(CompanionVoiceHost(voice: voice, store: store, enabled: enabled, target: $flags.target,
                                         minimized: $flags.minimized, availability: availability,
                                         willStart: { seen.willStart += 1 }, didGoLive: { seen.didGoLive += 1 }))
            .environment(\.companionLayoutProbe, CompanionLayoutProbe { id, _ in seen.frames.insert(id) })
        }
    }

    private struct Mounted {
        let voice: CompanionVoiceController
        let broker: CompanionMockVoiceBroker
        let audio: CompanionMockVoiceAudio
        let availability: CompanionVoiceAvailability
        let seen: Seen
        let controller: UIViewController
        let close: () -> Void
        var mic: String { "\(CompanionPreviewService.dispatcherTarget.agentID)/voice-mic" }
    }

    private func mount(_ computer: Computer, enabled: Bool = true, accepted: Bool = true) async throws -> Mounted {
        let broker = CompanionMockVoiceBroker(), audio = CompanionMockVoiceAudio(), seen = Seen(), flags = Flags()
        let voice = CompanionVoiceController(
            broker: broker, makePeer: { CompanionMockVoicePeer() }, audio: audio, pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: accepted ? CompanionVoiceController.disclosureVersion : 0))
        let store = CompanionStore(service: CompanionPreviewService(showsDispatcher: true))
        store.start()
        let target = CompanionPreviewService.dispatcherTarget
        let started = await CompanionMediaRouteHarness.waitUntil { store.hosts.contains { $0.id == target.hostID } }
        XCTAssertTrue(started, "preview hosts")
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now, dispatcher: true)))
        let agent = try XCTUnwrap(store.agent(for: target))
        let availability = computer.availability()
        let (_, controller, close) = try CompanionMediaRouteHarness.host(
            Fixture(voice: voice, availability: availability, store: store, agent: agent, enabled: enabled, seen: seen, flags: flags))
        let composer = await CompanionMediaRouteHarness.waitUntil {
            seen.frames.contains("\(target.agentID)/companion-composer-region")
        }
        XCTAssertTrue(composer, "composer mounted, seen \(seen.frames.sorted())")
        return Mounted(voice: voice, broker: broker, audio: audio, availability: availability, seen: seen,
                       controller: controller, close: { close(); voice.shutdown(); store.shutdown() })
    }

    func testMicAppearsOnlyAfterTheComputerSaysItCanTakeTheCall() async throws {
        let computer = Computer()
        computer.response = Computer.answer(enabled: false)
        let mounted = try await mount(computer)
        defer { mounted.close() }
        let asked = await CompanionMediaRouteHarness.waitUntil { computer.requests > 0 }
        XCTAssertTrue(asked, "opening the chat asks the computer")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(mounted.seen.frames.contains(mounted.mic), "no mic for a computer that refuses calls")

        computer.response = Computer.answer(enabled: true)
        mounted.availability.pairingChanged(hostID: CompanionPreviewService.dispatcherTarget.hostID)
        let shown = await CompanionMediaRouteHarness.waitUntil { mounted.seen.frames.contains(mounted.mic) }
        XCTAssertTrue(shown, "a pairing change asks again and the mic appears")
    }

    func testLocalVoiceOffOffersNoCallAndAsksNothing() async throws {
        let computer = Computer()
        let mounted = try await mount(computer, enabled: false)
        defer { mounted.close() }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(mounted.seen.start)
        XCTAssertFalse(mounted.seen.frames.contains(mounted.mic))
        XCTAssertEqual(computer.requests, 0)
    }

    func testAcceptedDisclosureStartsTheCallOnTheTapWithNoOtherScreen() async throws {
        let mounted = try await mount(Computer())
        defer { mounted.close() }
        let ready = await CompanionMediaRouteHarness.waitUntil { mounted.seen.start != nil && mounted.seen.frames.contains(mounted.mic) }
        XCTAssertTrue(ready)
        XCTAssertEqual(mounted.seen.didGoLive, 0)
        mounted.seen.start?.start(CompanionPreviewService.dispatcherTarget)
        let live = await CompanionMediaRouteHarness.waitUntil {
            mounted.voice.phase == .live && mounted.controller.presentedViewController != nil && mounted.seen.didGoLive == 1
        }
        XCTAssertTrue(live, "phase \(mounted.voice.phase), live callbacks \(mounted.seen.didGoLive)")
        XCTAssertEqual(mounted.broker.starts.count, 1)
        XCTAssertEqual(mounted.seen.willStart, 1)
        XCTAssertFalse(mounted.controller.presentedViewController is UIAlertController)
        XCTAssertNil(mounted.controller.presentedViewController?.presentedViewController, "nothing on top of the call")
    }

    func testUnacceptedDisclosureShowsOnlyTheDisclosure() async throws {
        let mounted = try await mount(Computer(), accepted: false)
        defer { mounted.close() }
        let ready = await CompanionMediaRouteHarness.waitUntil { mounted.seen.start != nil }
        XCTAssertTrue(ready)
        mounted.seen.start?.start(CompanionPreviewService.dispatcherTarget)
        let shown = await CompanionMediaRouteHarness.waitUntil {
            mounted.voice.phase == .disclosure && mounted.controller.presentedViewController != nil
        }
        XCTAssertTrue(shown, "phase \(mounted.voice.phase)")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(mounted.voice.phase, .disclosure)
        XCTAssertFalse(mounted.controller.presentedViewController is UIAlertController)
        XCTAssertNil(mounted.controller.presentedViewController?.presentedViewController)
        XCTAssertTrue(mounted.broker.starts.isEmpty)
        XCTAssertEqual(mounted.audio.permissionRequests, 0)
        XCTAssertEqual(mounted.seen.didGoLive, 0)

        await mounted.voice.acceptDisclosure()
        let live = await CompanionMediaRouteHarness.waitUntil { mounted.voice.phase == .live && mounted.seen.didGoLive == 1 }
        XCTAssertTrue(live, "Start voice goes straight into the call")
    }
}
