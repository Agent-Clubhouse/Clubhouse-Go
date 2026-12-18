import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// #1062: letting the goodbye finish before a host-initiated voice hang-up.
/// After `voice.ending` for the current session, the phone sends ONE immediate extra `voice.heartbeat`
/// with `playbackDrained: true` and the next `seq` once goodbye audio has been heard and followed by
/// ~400 ms of continuous near-silence with no new transcript delta and no hold/pause.
@MainActor private final class DrainHarness {
    let broker = CompanionMockVoiceBroker()
    let audio = CompanionMockVoiceAudio()
    let path = CompanionMockVoicePath()
    let disclosure = CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    let controller: CompanionVoiceController

    init() {
        let peerBox = PeerBox()
        controller = CompanionVoiceController(
            broker: broker,
            makePeer: {
                let p = CompanionMockVoicePeer()
                p.level = 0
                peerBox.peers.append(p)
                return p
            },
            audio: audio,
            pathMonitor: path,
            disclosure: disclosure,
            clock: clock.clock
        )
        self.peerBox = peerBox
    }

    private final class PeerBox { var peers: [CompanionMockVoicePeer] = [] }
    private let peerBox: PeerBox
    var currentPeer: CompanionMockVoicePeer { peerBox.peers.last! }

    func start(hostID: String = "host-a") async {
        await controller.start(hostID: hostID, hostName: "Studio Mac", targetName: "Navi")
        await settle("start clock barrier")
    }

    /// Waits until every active controller/detector clock loop has completed its current tick and
    /// registered its next sleeper on `clock` (or exited cleanly on drain/teardown).
    /// Fails explicitly on timeout instead of guessing with fixed `Task.yield()` counts (#1317).
    func settle(
        _ context: String = "voice clock loops quiescent",
        timeout: Duration = .seconds(10),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let deadline = ContinuousClock.now + timeout
        var attempts = 0
        while true {
            let expected = controller.expectedClockSleeperCountForTesting
            if clock.sleeperCount == expected { return }
            if ContinuousClock.now >= deadline {
                Issue.record(
                    "Timed out waiting for \(context): sleeperCount=\(clock.sleeperCount) expected=\(expected)",
                    sourceLocation: sourceLocation
                )
                return
            }
            attempts += 1
            if attempts < 50 {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    /// Advances the manual clock in fixed 50 ms steps, waiting before and after each step until every
    /// active monitor/poll/heartbeat loop has handled the tick and parked on `clock` (or exited).
    func advance(
        milliseconds total: Int,
        step: Int = 50,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        await settle("pre-advance clock barrier", sourceLocation: sourceLocation)
        var remaining = total
        while remaining > 0 {
            let chunk = min(step, remaining)
            clock.advance(by: .milliseconds(chunk))
            await settle("post-advance(\(chunk)ms) clock barrier", sourceLocation: sourceLocation)
            remaining -= chunk
        }
    }

    /// Waits for a non-clock-sleeper async side effect (e.g. fire-and-forget `broker.end`) with a bounded deadline.
    func waitUntil(
        _ context: String,
        timeout: Duration = .seconds(10),
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        var attempts = 0
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for \(context)", sourceLocation: sourceLocation)
                return
            }
            attempts += 1
            if attempts < 50 {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    var drainBeats: [CompanionMockVoiceBroker.Heartbeat] {
        broker.heartbeats.filter(\.playbackDrained)
    }
}

@MainActor private final class MutableLevel {
    var value: Double
    init(_ value: Double) { self.value = value }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionVoicePlaybackDrainTests {
    private func waitForDetector(
        _ detector: CompanionVoicePlaybackDrainDetector,
        on clock: AnnexManualClock,
        _ context: String = "standalone detector quiescent",
        timeout: Duration = .seconds(10),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let deadline = ContinuousClock.now + timeout
        var attempts = 0
        while true {
            let expected = (detector.isMonitoringForTesting ? 1 : 0) + (detector.isPollingForTesting ? 1 : 0)
            if clock.sleeperCount == expected { return }
            if ContinuousClock.now >= deadline {
                Issue.record(
                    "Timed out waiting for \(context): sleeperCount=\(clock.sleeperCount) expected=\(expected)",
                    sourceLocation: sourceLocation
                )
                return
            }
            attempts += 1
            if attempts < 50 {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    private func waitForNoSleepers(
        on clock: AnnexManualClock,
        _ context: String = "all sleepers cancelled",
        timeout: Duration = .seconds(10),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let deadline = ContinuousClock.now + timeout
        var attempts = 0
        while clock.sleeperCount > 0 {
            if ContinuousClock.now >= deadline {
                Issue.record(
                    "Timed out waiting for \(context): sleeperCount=\(clock.sleeperCount)",
                    sourceLocation: sourceLocation
                )
                return
            }
            attempts += 1
            if attempts < 50 {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    // MARK: Wire decoding

    @Test func voiceEndingWireDecodingRequiresNonEmptySessionID() {
        #expect(CompanionVoiceWire.event(type: "voice.ending", payload: .object(["sessionId": .string("vb_abc")])) == .ending(sessionID: "vb_abc"))
        #expect(CompanionVoiceWire.event(type: "voice:ending", payload: .object(["session_id": .string("vb_def")])) == .ending(sessionID: "vb_def"))
        #expect(CompanionVoiceWire.event(type: "voice_ending", payload: .object(["voiceSessionId": .string("vb_ghi")])) == .ending(sessionID: "vb_ghi"))
        #expect(CompanionVoiceWire.event(type: "voice.ending", payload: .object([:])) == nil)
        #expect(CompanionVoiceWire.event(type: "voice.ending", payload: .object(["sessionId": .string("")])) == nil)
    }

    // MARK: Core contract

    /// Drain after `voice.ending` sends exactly one immediate heartbeat with `playbackDrained: true` and the next `seq`,
    /// sharing the same sequence counter as periodic heartbeats.
    @Test func drainAfterEndingSendsExactlyOneHeartbeatWithNextSeq() async {
        let h = DrainHarness()
        await h.start()
        #expect(h.controller.phase == .live)
        #expect(h.broker.heartbeats == [.init(hostID: "host-a", sessionID: "mock-session-1", seq: 1, playbackDrained: false)])

        // One periodic beat passes (seq 2).
        h.clock.advance(by: .seconds(10))
        await h.settle()
        #expect(h.broker.heartbeats.map(\.seq) == [1, 2])
        #expect(h.drainBeats.isEmpty)

        // Host signals goodbye start. Audio hasn't arrived yet (200 ms quiet): must not drain.
        h.currentPeer.level = 0
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()
        await h.advance(milliseconds: 200)
        #expect(h.drainBeats.isEmpty)

        // Goodbye audio rises above near-silence floor for 200 ms.
        h.currentPeer.level = 0.35
        await h.advance(milliseconds: 200)
        #expect(h.drainBeats.isEmpty)

        // Audio drops to near-silence: still waiting at 350 ms, drains at 400 ms.
        h.currentPeer.level = 0.02
        await h.advance(milliseconds: 50) // first quiet sample sets quietSince
        await h.advance(milliseconds: 350)
        #expect(h.drainBeats.isEmpty, "Must wait the full 400 ms quiet window")

        await h.advance(milliseconds: 50)
        #expect(h.drainBeats == [.init(hostID: "host-a", sessionID: "mock-session-1", seq: 3, playbackDrained: true)])

        // Next periodic beat continues the same sequence counter (seq 4, normal heartbeat).
        h.clock.advance(by: .seconds(10))
        await h.settle()
        #expect(h.broker.heartbeats.last == .init(hostID: "host-a", sessionID: "mock-session-1", seq: 4, playbackDrained: false))
        #expect(h.drainBeats.count == 1)
        h.controller.end()
    }

    /// A user End stays immediate (existing DELETE path) and cancels the detector with no drain frame.
    @Test func userEndCancelsDetectorWithNoDrainFrame() async {
        let h = DrainHarness()
        await h.start()
        h.currentPeer.level = 0.4
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()
        // Audio heard, then 250 ms of quiet.
        h.currentPeer.level = 0
        await h.advance(milliseconds: 300)
        #expect(h.drainBeats.isEmpty)

        // User taps End before the 400 ms quiet window completes.
        h.controller.end()
        await h.settle("user end cancels clock sleepers")
        await h.waitUntil("broker hang-up recorded") { !h.broker.hangUps.isEmpty }
        #expect(h.controller.phase == .idle, "The person's End returns straight to idle (#1070)")
        #expect(h.broker.hangUps == ["mock-session-1"])
        #expect(h.clock.sleeperCount == 0, "End cancels both heartbeat and drain detector sleepers immediately")

        await h.advance(milliseconds: 2_000)
        #expect(h.drainBeats.isEmpty, "No playbackDrained frame after user End")
    }

    /// At most one `playbackDrained: true` frame per session, even if duplicate `voice.ending` or more audio arrives.
    @Test func noDuplicateDrainFrame() async {
        let h = DrainHarness()
        await h.start()
        h.currentPeer.level = 0.5
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()
        h.currentPeer.level = 0
        await h.advance(milliseconds: 500)
        #expect(h.drainBeats.count == 1)
        #expect(h.drainBeats[0].seq == 2)

        // Duplicate voice.ending plus another audio/silence cycle must never emit a second drain beat.
        h.currentPeer.level = 0.6
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()
        await h.advance(milliseconds: 100)
        h.currentPeer.level = 0
        await h.advance(milliseconds: 1_000)
        #expect(h.drainBeats.count == 1)
        h.controller.end()
    }

    /// A `voice.ending` for another or stale session (or another host, or before a session exists) is ignored.
    @Test func staleOrOtherSessionIsIgnored() async {
        let h = DrainHarness()
        await h.start()
        h.currentPeer.level = 0.5

        // Wrong session ID.
        h.controller.handle(.ending(sessionID: "other-session"), hostID: "host-a")
        // Wrong host ID.
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-b")
        await h.settle()
        h.currentPeer.level = 0
        await h.advance(milliseconds: 1_000)
        #expect(h.drainBeats.isEmpty)

        // Reconnect to a new session (mock-session-2): a stale voice.ending for mock-session-1 is ignored.
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        await h.settle()
        #expect(h.controller.sessionID == "mock-session-2")
        h.currentPeer.level = 0.5
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()
        h.currentPeer.level = 0
        await h.advance(milliseconds: 1_000)
        #expect(h.drainBeats.isEmpty, "Stale session ending must never drain on the new session")
        h.controller.end()
    }

    /// Shared check for "no audio heard after voice.ending means no drain frame", used by both the normal test
    /// and its negative control.
    private func checkNoDrainWhenAudioNeverExceedsFloor(bypassAudioGate: Bool) async -> (passed: Bool, drainCount: Int) {
        let h = DrainHarness()
        h.controller.bypassPlaybackDrainAudioHeardGateForTesting = bypassAudioGate
        await h.start()
        // Level stays at or below the near-silence floor for the whole ending window.
        h.currentPeer.level = CompanionVoicePlaybackDrainDetector.defaultNearSilenceFloor
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()
        // Transcript deltas alone do not count as hearing remote audio.
        h.controller.handle(.transcript(speaker: .voice, text: "Goodbye!", itemID: "g1", isFinal: false, sessionID: "mock-session-1"), hostID: "host-a")
        await h.advance(milliseconds: 500)
        h.currentPeer.level = 0
        await h.advance(milliseconds: 8_000)
        let drains = h.drainBeats.count
        h.controller.end()
        return (drains == 0, drains)
    }

    /// If no goodbye audio is heard after `voice.ending`, send nothing; the host's 8 s cap handles it.
    @Test func noAudioHeardMeansNoFrame() async {
        let result = await checkNoDrainWhenAudioNeverExceedsFloor(bypassAudioGate: false)
        #expect(result.passed, "Must send no playbackDrained beat when remote audio never rose above the silence floor")
        #expect(result.drainCount == 0)
    }

    /// Negative control: proves the test above actually fails if the detector fires before audio is heard.
    @Test func negativeControlFailsIfDetectorFiresBeforeAudioIsHeard() async {
        let result = await checkNoDrainWhenAudioNeverExceedsFloor(bypassAudioGate: true)
        #expect(!result.passed, "Negative control must fail the invariant when the audio-heard gate is bypassed")
        #expect(result.drainCount == 1, "Bypassed detector fires prematurely after the quiet window with zero audio heard")
    }

    /// A new remote transcript delta (or new audio) restarts the 400 ms quiet window.
    @Test func newTranscriptDeltaAndAudioResetQuietWindow() async {
        let h = DrainHarness()
        await h.start()
        h.currentPeer.level = 0.4
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()

        // Drop to quiet for 300 ms (quietSince at +50 ms -> 250 ms quiet at +300 ms).
        h.currentPeer.level = 0
        await h.advance(milliseconds: 300)
        #expect(h.drainBeats.isEmpty)

        // New voice transcript delta arrives: must restart the quiet window.
        h.controller.handle(.transcript(speaker: .voice, text: "Talk soon.", itemID: "g1", isFinal: false, sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()

        // 300 ms after delta (600 ms since audio stopped, only 250 ms observed quiet post-delta): still no drain.
        await h.advance(milliseconds: 300)
        #expect(h.drainBeats.isEmpty, "Quiet window must have reset on the transcript delta")

        // New audio burst also restarts the quiet window.
        h.currentPeer.level = 0.25
        await h.advance(milliseconds: 50)
        h.currentPeer.level = 0
        await h.advance(milliseconds: 350) // 50 ms sets quietSince, 300 ms quiet so far
        #expect(h.drainBeats.isEmpty, "Quiet window must have reset on new audio")

        // Reaching 400 ms continuous quiet after the burst triggers the single drain beat.
        await h.advance(milliseconds: 100)
        #expect(h.drainBeats == [.init(hostID: "host-a", sessionID: "mock-session-1", seq: 2, playbackDrained: true)])
        h.controller.end()
    }

    /// While the call is on hold / paused (audio interruption or injected paused state), send nothing.
    @Test func holdOrPausedMeansNoFrame() async {
        // Case 1: Interrupted/paused after audio was heard, before quiet window completes.
        let h1 = DrainHarness()
        await h1.start()
        h1.currentPeer.level = 0.4
        h1.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h1.settle()
        // Call goes on hold / interrupted and remote audio drops to 0.
        h1.audio.send(.interruptionBegan)
        h1.currentPeer.level = 0
        await h1.settle()
        #expect(h1.controller.isInterrupted)
        await h1.advance(milliseconds: 8_000)
        #expect(h1.drainBeats.isEmpty, "Must never send playbackDrained while paused/on hold")
        h1.controller.end()

        // Case 2: Already on hold / interrupted when voice.ending arrives.
        let h2 = DrainHarness()
        await h2.start()
        h2.audio.send(.interruptionBegan)
        await h2.settle()
        h2.currentPeer.level = 0.5
        h2.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h2.advance(milliseconds: 200)
        h2.currentPeer.level = 0
        await h2.advance(milliseconds: 2_000)
        #expect(h2.drainBeats.isEmpty, "Audio and silence while on hold must not trigger drain")
        h2.controller.end()

        // Case 3: Standalone detector with injectable isPaused flag.
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        let level = MutableLevel(0.5)
        let paused = true
        var drained: [String] = []
        let detector = CompanionVoicePlaybackDrainDetector(
            clock: clock.clock,
            readLevel: { level.value },
            isPaused: { paused },
            onDrain: { drained.append($0) }
        )
        detector.arm(sessionID: "s1")
        await waitForDetector(detector, on: clock, "paused detector armed")
        level.value = 0
        for _ in 0..<40 {
            clock.advance(by: .milliseconds(50))
            await waitForDetector(detector, on: clock, "paused detector tick")
        }
        #expect(drained.isEmpty)
        detector.reset()
        await waitForDetector(detector, on: clock, "paused detector reset")
        #expect(clock.sleeperCount == 0)
    }

    /// Reconnect to a new session, teardown, and deinit all clear detector state and cancel polling sleepers.
    @Test func reconnectTeardownAndDeinitClearDetectorState() async {
        // 1. Reconnect to a new session clears armed state from the old session.
        let h = DrainHarness()
        await h.start()
        h.currentPeer.level = 0.5
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()
        h.currentPeer.level = 0
        await h.advance(milliseconds: 200)
        #expect(h.drainBeats.isEmpty)

        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        await h.settle()
        #expect(h.controller.sessionID == "mock-session-2")
        await h.advance(milliseconds: 1_000)
        #expect(h.drainBeats.isEmpty, "Reconnect to a new session must clear the old session's armed detector")

        // New session can still arm and drain cleanly on its own voice.ending with its own seq.
        h.currentPeer.level = 0.5
        h.controller.handle(.ending(sessionID: "mock-session-2"), hostID: "host-a")
        await h.settle()
        h.currentPeer.level = 0
        await h.advance(milliseconds: 500)
        #expect(h.drainBeats == [.init(hostID: "host-a", sessionID: "mock-session-2", seq: 2, playbackDrained: true)])

        // 2. Teardown via voice.ended cancels everything.
        h.controller.handle(.ended(.hangup, sessionID: "mock-session-2"), hostID: "host-a")
        await h.settle()
        #expect(h.clock.sleeperCount == 0)

        // 3. Deinit of an armed detector cancels its polling task and clears sleepers immediately.
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        var drainedAfterDeinit: [String] = []
        do {
            let detector = CompanionVoicePlaybackDrainDetector(
                clock: clock.clock,
                readLevel: { 0.0 },
                isPaused: { false },
                onDrain: { drainedAfterDeinit.append($0) }
            )
            detector.arm(sessionID: "ephemeral-session")
            await waitForDetector(detector, on: clock, "ephemeral detector armed")
            #expect(clock.sleeperCount == 1, "Armed detector should be sleeping on the injected clock")
        }
        await waitForNoSleepers(on: clock, "deinit cancels polling sleeper")
        #expect(clock.sleeperCount == 0, "Detector deinit must immediately cancel its polling task")
        clock.advance(by: .seconds(5))
        await waitForNoSleepers(on: clock, "post-deinit advance leaves no sleepers")
        #expect(drainedAfterDeinit.isEmpty)
    }

    // MARK: A goodbye that finished before voice.ending (look-back, 1.5 s)

    /// Live, then `heard` ms of goodbye audio, then `quietBefore` ms of quiet, then voice.ending.
    private func goodbye(heard: Int = 600, quietBefore: Int, _ h: DrainHarness) async {
        await h.start()
        h.currentPeer.level = 0.4
        await h.advance(milliseconds: heard)
        h.currentPeer.level = 0
        await h.advance(milliseconds: quietBefore)
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()
    }

    /// The desktop's case: "Bye!" finished ~1 s before voice.ending arrived. Drained once, 400 ms after arming.
    @Test func aGoodbyeFinishedAboutASecondBeforeEndingDrainsPromptly() async {
        let h = DrainHarness()
        await goodbye(quietBefore: 1_000, h)
        #expect(h.controller.isHangingUp, "the call shows Hanging up… until voice.ended")
        await h.advance(milliseconds: 350)
        #expect(h.drainBeats.isEmpty, "the quiet window starts at arming")
        await h.advance(milliseconds: 100)
        #expect(h.drainBeats == [.init(hostID: "host-a", sessionID: "mock-session-1", seq: 2, playbackDrained: true)])
        await h.advance(milliseconds: 3_000)
        #expect(h.drainBeats.count == 1)
        // voice.ended ends it at once, as before.
        h.controller.handle(.ended(.hangup, sessionID: "mock-session-1"), hostID: "host-a")
        await h.settle()
        #expect(h.controller.phase == .ended(.hangup) && h.currentPeer.closed)
        await h.start()
        #expect(!h.controller.isHangingUp, "a new call starts without it")
        h.controller.end()
    }

    /// Finishing just as the event arrives (still audible within the last sample) counts the same.
    @Test func aGoodbyeEndingJustAsTheEventArrivesDrains() async {
        let h = DrainHarness()
        await goodbye(quietBefore: 0, h)
        await h.advance(milliseconds: 500)
        #expect(h.drainBeats.count == 1)
        h.controller.end()
    }

    /// Audio that ended 2 s before voice.ending is outside the look-back: no drain from it (the host's cap ends it).
    @Test func audioThatEndedTwoSecondsBeforeEndingIsNotTheGoodbye() async {
        let h = DrainHarness()
        await goodbye(quietBefore: 2_000, h)
        await h.advance(milliseconds: 5_000)
        #expect(h.drainBeats.isEmpty)
        h.controller.end()
    }

    /// Audio that starts only after voice.ending: drained 400 ms after it goes quiet (the original path).
    @Test func audioStartingAfterEndingDrainsAfterItGoesQuiet() async {
        let h = DrainHarness()
        await goodbye(heard: 0, quietBefore: 3_000, h)
        await h.advance(milliseconds: 600)
        #expect(h.drainBeats.isEmpty, "nothing heard yet")
        h.currentPeer.level = 0.4
        await h.advance(milliseconds: 800)
        #expect(h.drainBeats.isEmpty)
        h.currentPeer.level = 0
        await h.advance(milliseconds: 500)
        #expect(h.drainBeats.count == 1)
        h.controller.end()
    }

    /// A goodbye heard before the event, then more audio after it: drained only once that goes quiet too.
    @Test func moreAudioAfterArmingWaitsForItsQuiet() async {
        let h = DrainHarness()
        await goodbye(quietBefore: 500, h)
        await h.advance(milliseconds: 200)
        h.currentPeer.level = 0.4
        await h.advance(milliseconds: 1_000)
        #expect(h.drainBeats.isEmpty)
        h.currentPeer.level = 0
        await h.advance(milliseconds: 500)
        #expect(h.drainBeats.count == 1)
        h.controller.end()
    }

    /// Audio that never goes quiet never drains.
    @Test func audioThatNeverGoesQuietNeverDrains() async {
        let h = DrainHarness()
        await h.start()
        h.currentPeer.level = 0.4
        await h.advance(milliseconds: 600)
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.advance(milliseconds: 8_000)
        #expect(h.drainBeats.isEmpty)
        h.controller.end()
    }

    /// A transcript delta after arming restarts the quiet window, look-back or not.
    @Test func aTranscriptDeltaAfterArmingRestartsTheQuietWindow() async {
        let h = DrainHarness()
        await goodbye(quietBefore: 800, h)
        await h.advance(milliseconds: 300)
        h.controller.handle(.transcript(speaker: .voice, text: "Okay, I'll hang up now.", itemID: "g1", isFinal: false,
                                        sessionID: "mock-session-1"), hostID: "host-a")
        await h.advance(milliseconds: 300)
        #expect(h.drainBeats.isEmpty, "the delta restarted the window")
        await h.advance(milliseconds: 200)
        #expect(h.drainBeats.count == 1)
        h.controller.end()
    }

    /// Audio heard before a hold isn't the goodbye; nothing drains while on hold either.
    @Test func audioHeardBeforeAHoldDoesNotCount() async {
        let h = DrainHarness()
        await h.start()
        h.currentPeer.level = 0.4
        await h.advance(milliseconds: 600)
        h.audio.send(.interruptionBegan)
        h.currentPeer.level = 0
        await h.settle()
        #expect(h.controller.isInterrupted)
        // Ending while on hold: no drain.
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.advance(milliseconds: 1_000)
        #expect(h.drainBeats.isEmpty)
        // Back from hold, still quiet: the pre-hold audio doesn't count.
        h.controller.resumeAfterInterruption()
        await h.advance(milliseconds: 2_000)
        #expect(h.drainBeats.isEmpty)
        h.controller.end()
    }

    /// The monitor doesn't record output while on hold.
    @Test func outputDuringAHoldIsNotHeard() async {
        let h = DrainHarness()
        await h.start()
        h.audio.send(.interruptionBegan)
        await h.settle()
        h.currentPeer.level = 0.4
        await h.advance(milliseconds: 600)
        h.currentPeer.level = 0
        h.controller.resumeAfterInterruption()
        await h.settle()
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.advance(milliseconds: 2_000)
        #expect(h.drainBeats.isEmpty)
        h.controller.end()
    }

    /// A duplicate voice.ending after a look-back drain never sends a second frame.
    @Test func aDuplicateEndingAfterALookBackDrainSendsNothingMore() async {
        let h = DrainHarness()
        await goodbye(quietBefore: 1_000, h)
        await h.advance(milliseconds: 450)
        #expect(h.drainBeats.count == 1)
        h.controller.handle(.ending(sessionID: "mock-session-1"), hostID: "host-a")
        await h.advance(milliseconds: 1_000)
        #expect(h.drainBeats.count == 1)
        h.controller.end()
    }

    /// A new session (startHeartbeat resets the detector) starts with nothing heard; stopping the monitor leaves
    /// no sleeper behind.
    @Test func aResetForgetsWhatTheMonitorHeardAndStopLeavesNoSleeper() async {
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        let level = MutableLevel(0.4)
        var drained: [String] = []
        let detector = CompanionVoicePlaybackDrainDetector(clock: clock.clock, readLevel: { level.value }, onDrain: { drained.append($0) })
        func tick(_ ms: Int) async {
            await waitForDetector(detector, on: clock, "standalone pre-tick")
            for _ in 0..<(ms / 50) {
                clock.advance(by: .milliseconds(50))
                await waitForDetector(detector, on: clock, "standalone post-tick")
            }
        }
        detector.startMonitoring()
        await tick(400)
        #expect(detector.lastAudibleAt != nil)
        level.value = 0
        detector.reset()
        #expect(detector.lastAudibleAt == nil)
        detector.arm(sessionID: "s2")
        await tick(1_000)
        #expect(drained.isEmpty)
        detector.reset()
        detector.stopMonitoring()
        await waitForDetector(detector, on: clock, "standalone monitor stopped")
        #expect(clock.sleeperCount == 0)
    }
}
