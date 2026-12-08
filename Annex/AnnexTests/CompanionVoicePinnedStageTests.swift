import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionVoicePinnedStageTests: XCTestCase {
    private func voice() -> CompanionVoiceController {
        CompanionVoiceController(broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() },
            audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
    }

    private func assertFixed(_ before: CGRect, _ after: CGRect, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(before.minX, after.minX, accuracy: 0.5, "\(label) x", file: file, line: line)
        XCTAssertEqual(before.minY, after.minY, accuracy: 0.5, "\(label) y", file: file, line: line)
        XCTAssertEqual(before.width, after.width, accuracy: 0.5, "\(label) width", file: file, line: line)
        XCTAssertEqual(before.height, after.height, accuracy: 0.5, "\(label) height", file: file, line: line)
    }

    private func exercise(size: CGSize, type: DynamicTypeSize, insets: UIEdgeInsets) async throws {
        let voice = voice()
        await voice.start(hostID: "pinned", hostName: "Studio", targetName: "Dispatcher")
        defer { voice.shutdown() }
        XCTAssertEqual(voice.phase, .live)
        let store = CompanionStore(service: CompanionPreviewService())
        var frames: [String: CGRect] = [:]
        let root = CompanionVoiceCallView(voice: voice, store: store, target: nil, openChat: { _ in }, minimize: {})
            .environment(\.dynamicTypeSize, type)
            .environment(\.companionVoiceCallFrameProbe, { frames[$0] = $1 })
        let (window, controller, close) = try CompanionMediaRouteHarness.host(root, size: size)
        defer { close() }
        controller.additionalSafeAreaInsets = insets
        window.layoutIfNeeded()
        let ready = await CompanionMediaRouteHarness.waitUntil {
            ["stage", "controls", "transcript", "scroll"].allSatisfy { (frames[$0]?.height ?? 0) > 0 }
        }
        XCTAssertTrue(ready, "Mounted call regions must report actual layout")
        let stage = try XCTUnwrap(frames["stage"]), controls = try XCTUnwrap(frames["controls"])
        let transcript = try XCTUnwrap(frames["transcript"])
        let originalScroll = try XCTUnwrap(frames["scroll"])
        let safe = controller.view.safeAreaLayoutGuide.layoutFrame
        for (label, frame) in [("stage", stage), ("controls", controls), ("transcript", transcript)] {
            XCTAssertTrue(safe.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(label) within safe bounds: \(frame) safe=\(safe)")
        }
        XCTAssertGreaterThan(stage.height, 140, "The stage retains the avatar badge, not the compact meter-only rendering")
        XCTAssertGreaterThan(transcript.height, 40, "A usable bounded transcript remains at large type")
        var previousHeight = originalScroll.height
        var log = ["size=\(size) type=\(type) safe=\(safe)", "BEFORE stage=\(stage) controls=\(controls) transcript=\(transcript) scroll=\(originalScroll)"]
        for chunk in 1...3 {
            let text = (1...(chunk * 20)).map { "Streaming line \($0): a long reply that must scroll inside the transcript." }.joined(separator: "\n")
            voice.handle(.transcript(speaker: .voice, text: text, itemID: "stream", isFinal: false, sessionID: voice.sessionID), hostID: "pinned")
            let oldHeight = previousHeight
            let appended = await CompanionMediaRouteHarness.waitUntil {
                guard let scroll = frames["scroll"] else { return false }
                return scroll.height > oldHeight + 100 && scroll.minY > originalScroll.minY + 20
            }
            XCTAssertTrue(appended, "The actual transcript content grows and scrolls internally after chunk \(chunk)")
            let afterStage = try XCTUnwrap(frames["stage"]), afterControls = try XCTUnwrap(frames["controls"])
            assertFixed(stage, afterStage, "stage after chunk \(chunk)")
            assertFixed(controls, afterControls, "controls after chunk \(chunk)")
            assertFixed(transcript, try XCTUnwrap(frames["transcript"]), "transcript viewport")
            previousHeight = frames["scroll"]?.height ?? 0
            log.append("AFTER \(chunk) stage=\(afterStage) controls=\(afterControls) scroll=\(String(describing: frames["scroll"]))")
        }
        XCTAssertFalse(stage.intersects(transcript), "Art and transcript occupy separate regions")
        XCTAssertFalse(stage.intersects(controls), "No controls overlap the art")
        CompanionMediaRouteHarness.attach(log.joined(separator: "\n"), name: "0805 pinned geometry \(size) \(type)", to: self)
        let screenshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        let attachment = XCTAttachment(image: screenshot); attachment.name = "0805 pinned stage \(size) \(type)"; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testPortraitStreamingTranscriptCannotMoveStageOrControls() async throws {
        try await exercise(size: CGSize(width: 393, height: 852), type: .large,
                           insets: UIEdgeInsets(top: 12, left: 0, bottom: 12, right: 0))
    }
    func testLandscapeLargeTypeStreamingTranscriptCannotMoveStageOrControls() async throws {
        try await exercise(size: CGSize(width: 852, height: 393), type: .accessibility3,
                           insets: UIEdgeInsets(top: 0, left: 44, bottom: 12, right: 44))
    }
    func testCompactPortraitLargeTypeStreamingTranscriptCannotMoveStageOrControls() async throws {
        try await exercise(size: CGSize(width: 320, height: 568), type: .accessibility3,
                           insets: UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
    }

    @Observable final class Visibility {
        nonisolated deinit {}
        var shown = true
        var phase: ScenePhase = .active
    }
    private struct PinnedIndicator: View {
        let voice: CompanionVoiceController
        let model: CompanionVoiceIndicatorModel
        let visibility: Visibility
        var body: some View {
            VStack {
                if visibility.shown { CompanionVoiceIndicatorView(voice: voice, agent: nil, name: "Dispatcher", model: model).frame(width: 220, height: 220) }
                Spacer()
            }
            .environment(\.scenePhase, visibility.phase)
        }
    }
    func testPinnedIndicatorRunsPausesAndReturns() async throws {
        let voice = voice(), visibility = Visibility()
        let model = CompanionVoiceIndicatorModel(input: .init(state: .listen, muted: false, level: 0, reducedMotion: false, fallbackColor: "#6366f1"))
        let (_, _, close) = try CompanionMediaRouteHarness.host(PinnedIndicator(voice: voice, model: model, visibility: visibility))
        defer { close(); voice.shutdown() }
        let running = await CompanionMediaRouteHarness.waitUntil { model.running && model.clock.realClock > 0 }
        XCTAssertTrue(running, "A pinned indicator outside ScrollView must run")
        visibility.phase = .background
        let backgroundPaused = await CompanionMediaRouteHarness.waitUntil { !model.running }
        XCTAssertTrue(backgroundPaused)
        visibility.phase = .active
        let resumed = await CompanionMediaRouteHarness.waitUntil { model.running }
        XCTAssertTrue(resumed)
        visibility.shown = false
        let removed = await CompanionMediaRouteHarness.waitUntil { !model.running }
        XCTAssertTrue(removed)
        visibility.shown = true
        let returned = await CompanionMediaRouteHarness.waitUntil { model.running }
        XCTAssertTrue(returned)
        CompanionMediaRouteHarness.attach("pinnedRunning=\(running) backgroundPaused=\(backgroundPaused) resumed=\(resumed) removedPaused=\(removed) returnedRunning=\(returned)", name: "0805 pinned indicator lifecycle", to: self)
    }
}
