import XCTest
import SwiftUI
@testable import ClubhouseGo

/// #1043: the call screen owns a fixed-size Cosmic stage. Sustained streaming, long lines and new turns never
/// resize, move or remount it, and never reset its animation clock, seed or palette. Mounted in a real window.
@MainActor final class CompanionVoiceCallStageTests: XCTestCase {
    /// Stage mounts and frames, gathered from the mounted call screen's DEBUG probes.
    @MainActor final class Recorder {
        nonisolated deinit {}
        var mounts: [UUID] = []
        var unmounts: [UUID] = []
        var frames: [String: [CGRect]] = [:]
        func last(_ id: String) -> CGRect? { frames.first { $0.key.hasSuffix(id) }?.value.last }
        func all(_ id: String) -> [CGRect] { frames.first { $0.key.hasSuffix(id) }?.value ?? [] }
    }

    private struct Fixture: View {
        let voice: CompanionVoiceController
        let store: CompanionStore
        let recorder: Recorder
        let renderState: CompanionCosmicV2RenderState?
        let landscape: Bool
        let textSize: DynamicTypeSize
        var body: some View {
            CompanionVoiceCallView(voice: voice, store: store, target: nil, openChat: { _ in }, minimize: {})
                .environment(\.verticalSizeClass, landscape ? .compact : .regular)
                .environment(\.dynamicTypeSize, textSize)
                .environment(\.companionLayoutProbe, CompanionLayoutProbe { id, frame in recorder.frames[id, default: []].append(frame) })
                .environment(\.companionVoiceStageProbe, CompanionVoiceStageProbe(mounted: { recorder.mounts.append($0) },
                                                                                  unmounted: { recorder.unmounts.append($0) }))
                .environment(\.companionVoiceStageRenderState, renderState)
        }
    }

    private func makeVoice() async -> CompanionVoiceController {
        let voice = CompanionVoiceController(broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() },
                                             audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(),
                                             disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        await voice.start(hostID: "fixture", hostName: "Studio", targetName: "Navi")
        XCTAssertEqual(voice.phase, .live)
        return voice
    }

    private static func renderState() -> CompanionCosmicV2RenderState {
        CompanionCosmicV2RenderState(input: CompanionVoiceIndicatorInput(
            state: .idle, muted: false, level: 0, inputLevel: 0, outputLevel: 0, approvalPending: false, reducedMotion: false,
            highContrast: false, picture: nil, initials: "N", fallbackColor: "#5E5CE6"))
    }

    /// Streams `turns` replies a word at a time (with a person's turn between each), yielding to layout often.
    private func stream(_ voice: CompanionVoiceController, turns: Int, sample: () -> Void) async {
        let long = String(repeating: "a reply that keeps wrapping across the phone's width while it streams in ", count: 4)
        for turn in 0..<turns {
            let words = ("Turn \(turn): " + long + "end.").split(separator: " ")
            for (n, word) in words.enumerated() {
                voice.handle(.transcript(speaker: .voice, text: String(word) + " ", itemID: "v\(turn)", isFinal: n == words.count - 1,
                                         sessionID: voice.sessionID), hostID: "fixture")
                if n % 4 == 0 {
                    await Task.yield()
                    try? await Task.sleep(for: .milliseconds(8))
                    sample()
                }
            }
            voice.handle(.transcript(speaker: .person, text: "And then what happened next in turn \(turn)",
                                     itemID: "p\(turn)", isFinal: true, sessionID: voice.sessionID), hostID: "fixture")
            // One unbroken token far wider than the screen.
            voice.handle(.transcript(speaker: .person, text: " " + String(repeating: "W", count: 400), itemID: "p\(turn)",
                                     isFinal: true, sessionID: voice.sessionID), hostID: "fixture")
        }
        try? await Task.sleep(for: .milliseconds(200))
        sample()
    }

    private func assertPinned(landscape: Bool, textSize: DynamicTypeSize, file: StaticString = #filePath, line: UInt = #line) async throws {
        let voice = await makeVoice()
        let store = CompanionStore(service: CompanionPreviewService())
        let recorder = Recorder(), render = Self.renderState()
        let size = landscape ? CGSize(width: 874, height: 402) : CGSize(width: 402, height: 874)
        let (window, _, close) = try CompanionMediaRouteHarness.host(
            Fixture(voice: voice, store: store, recorder: recorder, renderState: render, landscape: landscape, textSize: textSize), size: size)
        defer { close(); voice.shutdown(); store.shutdown() }
        let mounted = await CompanionMediaRouteHarness.waitUntil { recorder.mounts.count == 1 && recorder.last("voice-stage") != nil && render.running }
        XCTAssertTrue(mounted, "The stage mounts once and its renderer runs (visible, in its viewport, scene active)", file: file, line: line)
        let seed = render.seed, palette = render.paletteGeneration
        let stage = try XCTUnwrap(recorder.last("voice-stage"))
        XCTAssertGreaterThan(stage.height, 100, file: file, line: line)
        var clocks: [Double] = [render.clock.realClock]
        await stream(voice, turns: 8) { clocks.append(render.clock.realClock) }
        window.layoutIfNeeded()

        let frames = recorder.all("voice-stage")
        let worst = frames.map { max(abs($0.minX - stage.minX), abs($0.minY - stage.minY), abs($0.width - stage.width), abs($0.height - stage.height)) }.max() ?? 0
        CompanionMediaRouteHarness.attach("landscape=\(landscape) text=\(textSize) stage=\(stage) frames=\(frames.count) worst=\(worst) lines=\(voice.lines.count) mounts=\(recorder.mounts.count) unmounts=\(recorder.unmounts.count) seed=\(seed) palette=\(palette)->\(render.paletteGeneration) clock=\(clocks.first ?? 0)->\(clocks.last ?? 0)",
                                          name: "Pinned stage under streaming", to: self)
        XCTAssertGreaterThan(voice.lines.count, 12, "Sustained streaming really ran", file: file, line: line)
        XCTAssertLessThanOrEqual(worst, 1, "The stage never moves or resizes by more than 1 pt", file: file, line: line)
        XCTAssertEqual(recorder.mounts.count, 1, "Streaming never remounts the stage", file: file, line: line)
        XCTAssertTrue(recorder.unmounts.isEmpty, "Streaming never unmounts the stage", file: file, line: line)
        XCTAssertEqual(render.seed, seed, "Same seed", file: file, line: line)
        XCTAssertEqual(render.paletteGeneration, palette, "Palette never released or rebuilt", file: file, line: line)
        XCTAssertTrue(render.running, "Still animating after streaming", file: file, line: line)
        XCTAssertEqual(clocks, clocks.sorted(), "The animation clock only moves forward (never reset)", file: file, line: line)
        // The transcript lives in its own bounded area below (or beside) the stage and never overlaps it.
        let area = try XCTUnwrap(recorder.last("voice-transcript-area"))
        XCTAssertFalse(area.intersects(stage.insetBy(dx: 0.5, dy: 0.5)), "Transcript area \(area) stays clear of the stage \(stage)", file: file, line: line)
        XCTAssertLessThanOrEqual(area.maxY, size.height + 0.5, file: file, line: line)
    }

    func testStreamingNeverMovesResizesOrRemountsTheStagePortrait() async throws {
        try await assertPinned(landscape: false, textSize: .large)
    }

    func testStreamingNeverMovesResizesOrRemountsTheStageLandscape() async throws {
        try await assertPinned(landscape: true, textSize: .large)
    }

    func testStreamingNeverMovesResizesOrRemountsTheStageAtAccessibilitySizes() async throws {
        try await assertPinned(landscape: false, textSize: .accessibility3)
        try await assertPinned(landscape: true, textSize: .accessibility3)
    }

    /// The stage's size is a pure function of the screen, never of the transcript.
    func testStageSizeComesOnlyFromTheScreen() {
        let portrait = CompanionVoiceCallStage.size(in: CGSize(width: 402, height: 780), landscape: false, accessibilityText: false, approvalPending: false)
        XCTAssertEqual(portrait.height, CompanionVoiceCallStage.maximumSide)
        let small = CompanionVoiceCallStage.size(in: CGSize(width: 375, height: 560), landscape: false, accessibilityText: false, approvalPending: false)
        XCTAssertEqual(small.height, 213)
        let landscape = CompanionVoiceCallStage.size(in: CGSize(width: 800, height: 340), landscape: true, accessibilityText: false, approvalPending: false)
        XCTAssertEqual(landscape.width, landscape.height)
        XCTAssertLessThanOrEqual(landscape.height, 340 - 64)
        // #1065: a pending approval compacts the stage so the reply and the card's actions stay on screen.
        XCTAssertEqual(CompanionVoiceCallStage.size(in: CGSize(width: 402, height: 780), landscape: false, accessibilityText: false, approvalPending: true).height, 80)
        XCTAssertEqual(CompanionVoiceCallStage.size(in: CGSize(width: 402, height: 780), landscape: false, accessibilityText: true, approvalPending: true).height, 48)
    }

    /// Negative control: the pre-#1043 layout, with the stage inside the transcript's scroll and auto-follow,
    /// pushes the stage off the top while text streams.
    func testOldInScrollStageMovesUnderStreaming() async throws {
        struct OldLayout: View {
            let voice: CompanionVoiceController
            let recorder: Recorder
            var body: some View {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 12) {
                            CompanionVoiceIndicatorView(voice: voice, agent: nil, name: "Navi").companionLayoutProbe("voice-stage")
                            ForEach(voice.lines) { CompanionVoiceTranscriptLine(line: $0, name: "Navi").id($0.id) }
                        }
                    }
                    .onChange(of: voice.lines.last?.text) { _, _ in if let last = voice.lines.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
                .environment(\.companionLayoutProbe, CompanionLayoutProbe { id, frame in recorder.frames[id, default: []].append(frame) })
            }
        }
        let voice = await makeVoice()
        let recorder = Recorder()
        let (_, _, close) = try CompanionMediaRouteHarness.host(OldLayout(voice: voice, recorder: recorder), size: CGSize(width: 402, height: 874))
        defer { close(); voice.shutdown() }
        let ready = await CompanionMediaRouteHarness.waitUntil { recorder.last("voice-stage") != nil }
        XCTAssertTrue(ready)
        let first = try XCTUnwrap(recorder.last("voice-stage"))
        await stream(voice, turns: 4) {}
        let worst = recorder.all("voice-stage").map { abs($0.minY - first.minY) }.max() ?? 0
        CompanionMediaRouteHarness.attach("old layout stage moved by \(worst) pt", name: "Negative control", to: self)
        XCTExpectFailure("The old in-scroll stage moves with the transcript") {
            XCTAssertLessThanOrEqual(worst, 1)
        }
    }
}
