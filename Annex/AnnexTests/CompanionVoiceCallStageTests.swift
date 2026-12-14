import XCTest
import SwiftUI
import Vision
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
                // A hosted test window is never scene-active on its own; the renderer runs only when it is.
                .environment(\.scenePhase, .active)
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
        // Frames from before the screen had its size (the geometry's first, zero-size pass) aren't the stage moving.
        let baseline = recorder.all("voice-stage").count - 1
        XCTAssertGreaterThan(stage.height, 100, file: file, line: line)
        var clocks: [Double] = [render.clock.realClock]
        await stream(voice, turns: 8) { clocks.append(render.clock.realClock) }
        window.layoutIfNeeded()

        let frames = Array(recorder.all("voice-stage").dropFirst(baseline))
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

    /// #1047 native layout: name and status over a big hero, a couple of transcript rows, then large Mute,
    /// Speaker/route and End in the bottom safe area. Every layout keeps the controls on screen and at least 44 pt.
    func testNativeLayoutKeepsLargeControlsReachableInEveryLayout() async throws {
        let cases: [(name: String, size: CGSize, landscape: Bool, text: DynamicTypeSize)] = [
            ("portrait", CGSize(width: 402, height: 874), false, .large),
            ("landscape", CGSize(width: 874, height: 402), true, .large),
            ("ax-xl", CGSize(width: 402, height: 874), false, .accessibility3),
            ("ax-xl-landscape", CGSize(width: 874, height: 402), true, .accessibility3),
            ("compact", CGSize(width: 375, height: 667), false, .large),
            ("compact-ax-xl", CGSize(width: 375, height: 667), false, .accessibility3),
        ]
        for c in cases {
            let voice = await makeVoice()
            for turn in 0..<6 {
                voice.handle(.transcript(speaker: turn % 2 == 0 ? .voice : .person, text: "Turn \(turn) with enough words to wrap a line or two.",
                                         itemID: "t\(turn)", isFinal: true, sessionID: voice.sessionID), hostID: "fixture")
            }
            let store = CompanionStore(service: CompanionPreviewService())
            let recorder = Recorder()
            let (window, _, close) = try CompanionMediaRouteHarness.host(
                Fixture(voice: voice, store: store, recorder: recorder, renderState: nil, landscape: c.landscape, textSize: c.text), size: c.size)
            let ids = ["voice-stage", "voice-identity", "voice-transcript-area", "voice-mute", "voice-route", "voice-end"]
            let ready = await CompanionMediaRouteHarness.waitUntil { ids.allSatisfy { recorder.last($0) != nil } }
            try? await Task.sleep(for: .milliseconds(300))
            window.layoutIfNeeded()
            let bounds = CGRect(origin: .zero, size: c.size)
            let frames = Dictionary(uniqueKeysWithValues: ids.map { ($0, recorder.last($0) ?? .null) })
            CompanionMediaRouteHarness.attach("\(c.name): \(frames.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))",
                                              name: "Native layout \(c.name)", to: self)
            XCTAssertTrue(ready, c.name)
            let stage = frames["voice-stage"]!, identity = frames["voice-identity"]!, area = frames["voice-transcript-area"]!
            if !c.landscape {
                XCTAssertLessThanOrEqual(identity.maxY, stage.minY + 0.5, "\(c.name): name and status sit above the hero")
                XCTAssertGreaterThanOrEqual(stage.height, 120, "\(c.name): a big hero")
                XCTAssertGreaterThanOrEqual(area.minY, stage.maxY - 0.5, "\(c.name): the transcript sits below the hero")
            } else {
                XCTAssertLessThanOrEqual(stage.maxX, area.minX + 0.5, "\(c.name): the transcript sits beside the hero")
            }
            XCTAssertGreaterThan(area.height, 40, "\(c.name): room for transcript rows")
            for id in ["voice-mute", "voice-route", "voice-end"] {
                let frame = frames[id]!
                XCTAssertGreaterThanOrEqual(frame.width, 44, "\(c.name) \(id)")
                XCTAssertGreaterThanOrEqual(frame.height, 44, "\(c.name) \(id)")
                XCTAssertTrue(bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(c.name) \(id) \(frame) is on screen")
                XCTAssertFalse(frame.intersects(stage), "\(c.name) \(id) clears the hero")
                XCTAssertGreaterThanOrEqual(frame.minY, area.maxY - 0.5, "\(c.name) \(id) sits under the transcript")
                if !c.landscape && !c.text.isAccessibilitySize {
                    XCTAssertGreaterThanOrEqual(frame.width, CompanionVoiceControlStyle.diameter - 0.5, "\(c.name) \(id): large, familiar controls")
                }
            }
            close(); voice.shutdown(); store.shutdown()
        }
    }

    private static func scrollViews(in view: UIView) -> [UIScrollView] {
        let own: [UIScrollView] = (view as? UIScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { scrollViews(in: $0) }
    }

    /// A late approval after a long history, with the person's place held mid-transcript, scrolls into view so its
    /// actions can be reached (#1065 with #1043). `scrollTo(id:)` needs the cards as scroll targets of a String ID.
    func testALateApprovalScrollsIntoViewAfterALongHistory() async throws {
        let voice = await makeVoice()
        for turn in 0..<30 {
            voice.handle(.transcript(speaker: turn % 2 == 0 ? .voice : .person,
                                     text: "Turn \(turn): " + String(repeating: "a long line that wraps across the phone ", count: 3),
                                     itemID: "t\(turn)", isFinal: true, sessionID: voice.sessionID), hostID: "fixture")
        }
        let store = CompanionStore(service: CompanionPreviewService())
        let recorder = Recorder()
        let (window, _, close) = try CompanionMediaRouteHarness.host(
            Fixture(voice: voice, store: store, recorder: recorder, renderState: nil, landscape: false, textSize: .large),
            size: CGSize(width: 402, height: 874))
        defer { close(); voice.shutdown(); store.shutdown() }
        let ready = await CompanionMediaRouteHarness.waitUntil { recorder.last("voice-transcript-area") != nil }
        XCTAssertTrue(ready)
        try? await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        let scroll = try XCTUnwrap(Self.scrollViews(in: window).max { $0.contentSize.height < $1.contentSize.height })
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height * 3, "a long history")
        // The person's place, mid-transcript: the top of the content (where a new card goes) is far above the viewport.
        scroll.setContentOffset(CGPoint(x: 0, y: (scroll.contentSize.height - scroll.bounds.height) / 2), animated: false)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(scroll.contentOffset.y, 200)

        voice.handle(.attention(agentID: "agent-late", sessionID: voice.sessionID), hostID: "fixture")
        let revealed = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            // The stage compacts for the approval, so the transcript area is re-read after it changes.
            guard let card = recorder.last("voice-approval-card"), let area = recorder.last("voice-transcript-area") else { return false }
            return card.minY >= area.minY - 1 && card.minY < area.maxY - 44
        }
        let card = recorder.last("voice-approval-card"), area = recorder.last("voice-transcript-area") ?? .null
        CompanionMediaRouteHarness.attach("area=\(area) card=\(String(describing: card)) offset=\(scroll.contentOffset.y) content=\(scroll.contentSize.height)",
                                          name: "Late approval reveal", to: self)
        XCTAssertTrue(revealed, "The late approval card scrolls into the transcript's viewport (card \(String(describing: card)), area \(area))")
    }

    /// The stage's size is a pure function of the screen, never of the transcript.
    func testStageSizeComesOnlyFromTheScreen() {
        let portrait = CompanionVoiceCallStage.size(in: CGSize(width: 402, height: 800), landscape: false, accessibilityText: false, approvalPending: false)
        XCTAssertEqual(portrait.height, CompanionVoiceCallStage.maximumSide, "38% of 800 caps at the maximum")
        let shorter = CompanionVoiceCallStage.size(in: CGSize(width: 402, height: 780), landscape: false, accessibilityText: false, approvalPending: false)
        XCTAssertEqual(shorter.height, 296)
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

    private static func renderedText(in window: UIWindow) throws -> String {
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        let cgImage = try XCTUnwrap(image.cgImage)
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }

    /// #1195 / #1196: voice approval cards never show a raw internal agent ID; Dispatcher helpers show their label,
    /// humanized approval title, deduplicated summary, and Allow/Deny honouring `canAllow` with no "Open in chat";
    /// unknown agents fall back to "An agent"; normal agents keep all actions.
    func testApprovalCardCoversHelperUnknownAndNormalAgent() async throws {
        let options: [CompanionApprovalOption] = [
            .init(id: "allow", label: "Allow once", kind: .allowOnce),
            .init(id: "deny", label: "Deny", kind: .rejectOnce)
        ]
        let helperApproval = CompanionApproval(id: "req-helper", toolName: "Bash", summary: "Run helper check",
                                               title: "Run helper check", options: options)
        let mcpHelperApproval = CompanionApproval(id: "req-mcp-helper", toolName: "mcp__clubhouse__message_parent",
                                                  summary: "mcp__clubhouse__message_parent", title: nil, options: options)
        var cutApproval = CompanionApproval(id: "req-cut", toolName: "Bash", summary: "Truncated input",
                                            title: "Run cut check", options: options)
        cutApproval.sourceTruncated = true
        let normalApproval = CompanionApproval(id: "req-normal", toolName: "Bash", summary: "Run preview build",
                                               title: "Run preview build", options: options)
        let normalTarget = CompanionTarget(hostID: "fixture", projectID: "proj", agentID: "durable_normal_1")
        let normalAgent = CompanionAgent(id: normalTarget, name: "River", subtitle: "", status: .approval)
        var host = CompanionHost(id: "fixture", name: "Studio", endpoint: "", connection: .connected,
                                 projects: [.init(id: "proj", name: "Repo", agents: [normalAgent])])
        host.dispatcherHelperPermissions = [
            .init(hostID: "fixture", agentID: "durable_helper_allow", label: "Helper worker", approval: helperApproval),
            .init(hostID: "fixture", agentID: "durable_helper_mcp", label: "Helper worker", approval: mcpHelperApproval),
            .init(hostID: "fixture", agentID: "durable_helper_cut", label: "Helper worker", approval: cutApproval)
        ]

        func renderCard(agentID: String, waitingFor expected: String) async throws -> String {
            let voice = await makeVoice()
            let store = CompanionStore(service: CompanionPreviewService())
            store.apply(.hosts([host]))
            await store.load(normalTarget)
            store.apply(.timeline(normalTarget, items: [.approval(normalApproval)], sequence: 1, reset: true, sessionID: "voice-approval-test"))
            let item = CompanionVoiceAttention(hostID: "fixture", agentID: agentID)
            let view = CompanionVoiceApprovalCard(voice: voice, store: store, item: item, openChat: { _ in })
                .padding()
                .background(Color.white)
                .environment(\.colorScheme, .light)
            let (window, _, close) = try CompanionMediaRouteHarness.host(view, size: CGSize(width: 402, height: 360))
            defer { close(); voice.shutdown(); store.shutdown() }
            var text = ""
            let started = ContinuousClock.now
            var polls = 0
            while true {
                polls += 1
                text = (try? Self.renderedText(in: window)) ?? ""
                if text.contains(expected) { break }
                let elapsed = started.duration(to: .now)
                if (polls >= 3 && elapsed >= .seconds(3)) || elapsed >= .seconds(12) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            return text
        }

        // 1. Dispatcher helper with full request: label + title, duplicate summary suppressed, Allow & Deny, no Open in chat, no raw ID.
        let helper = try await renderCard(agentID: "durable_helper_allow", waitingFor: "Helper worker")
        XCTAssertTrue(helper.contains("Helper worker asks: Run helper check"), "OCR=\(helper)")
        XCTAssertEqual(helper.components(separatedBy: "Run helper check").count - 1, 1,
                       "Duplicate summary must be suppressed: \(helper)")
        XCTAssertFalse(helper.contains("durable_helper"), "Never show raw agent ID: \(helper)")
        XCTAssertTrue(helper.contains("Allow once"), "OCR=\(helper)")
        XCTAssertTrue(helper.contains("Deny"), "OCR=\(helper)")
        XCTAssertFalse(helper.contains("Open in chat"), "Helpers have no chat: \(helper)")
        XCTAssertFalse(helper.contains("cut short"), "Full helper request must not show deny-only notice: \(helper)")

        // 1b. Dispatcher helper with nil-title MCP tool and duplicate raw summary: humanized title, no raw MCP string.
        let mcpHelper = try await renderCard(agentID: "durable_helper_mcp", waitingFor: "Clubhouse")
        XCTAssertTrue(mcpHelper.contains("Helper worker asks:"), "OCR=\(mcpHelper)")
        XCTAssertTrue(mcpHelper.contains("Clubhouse"), "OCR=\(mcpHelper)")
        XCTAssertTrue(mcpHelper.contains("message parent"), "OCR=\(mcpHelper)")
        XCTAssertFalse(mcpHelper.contains("mcp__") || mcpHelper.contains("mcp_") || mcpHelper.contains("durable_helper"),
                       "Never show raw MCP identifier or agent ID: \(mcpHelper)")

        // 2. Dispatcher helper with truncated request: Deny only + reason, distinct summary kept, no Allow, no Open in chat.
        let cut = try await renderCard(agentID: "durable_helper_cut", waitingFor: "Run cut check")
        XCTAssertTrue(cut.contains("Helper worker asks: Run cut check"), "OCR=\(cut)")
        XCTAssertTrue(cut.contains("Truncated input"), "Distinct summary must stay visible: \(cut)")
        XCTAssertTrue(cut.contains("cut short"), "Cut helper request must show deny-only reason: \(cut)")
        XCTAssertFalse(cut.contains("durable_helper"), "Never show raw agent ID: \(cut)")
        XCTAssertFalse(cut.contains("Allow once"), "Cut helper requests are deny-only: \(cut)")
        XCTAssertTrue(cut.contains("Deny"), "OCR=\(cut)")
        XCTAssertFalse(cut.contains("Open in chat"), "Helpers have no chat: \(cut)")

        // 3. Unknown / unlisted agent: generic fallback name, never raw internal ID.
        let unknown = try await renderCard(agentID: "durable_1793551471435_unlisted", waitingFor: "An agent")
        XCTAssertTrue(unknown.contains("An agent needs your approval"), "OCR=\(unknown)")
        XCTAssertFalse(unknown.contains("durable_1793551471435"), "Never show raw agent ID: \(unknown)")

        // 4. Normal agent: display name + approval title, Allow & Deny, and Open in chat.
        let normal = try await renderCard(agentID: "durable_normal_1", waitingFor: "River")
        XCTAssertTrue(normal.contains("River asks: Run preview build"), "OCR=\(normal)")
        XCTAssertFalse(normal.contains("durable_normal"), "Never show raw agent ID: \(normal)")
        XCTAssertTrue(normal.contains("Allow once"), "OCR=\(normal)")
        XCTAssertTrue(normal.contains("Deny"), "OCR=\(normal)")
        XCTAssertTrue(normal.contains("Open in chat"), "Normal agents keep Open in chat: \(normal)")
    }
}
