import Foundation
import AnnexTestSupport
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// C1: `voice.heartbeat` keeps a quiet call alive. The host ends a call when both heartbeat and media have been
/// silent for over 60 s (checked every 15 s) and wants a beat at least every 15 s (voice-broker-v1 §7).
@MainActor private struct HeartbeatHarness {
    let broker = CompanionMockVoiceBroker()
    let audio = CompanionMockVoiceAudio()
    let path = CompanionMockVoicePath()
    let disclosure = CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    let controller: CompanionVoiceController
    init() {
        controller = CompanionVoiceController(broker: broker, makePeer: { CompanionMockVoicePeer() }, audio: audio,
                                              pathMonitor: path, disclosure: disclosure, clock: clock.clock)
    }
    func start() async { await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi") }
    /// Waits until every active controller clock loop has finished its current tick and parked in `clock.sleep`
    /// (or exited cleanly). Bounded so a missing or broken loop fails explicitly (#1317).
    func settle(
        _ context: String = "heartbeat clock loops quiescent",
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
    /// Moves time on in 5 s steps. `synced`: before and after each step, wait until every active clock loop is
    /// asleep again, so every step is measured from where the loop really is (no scheduler-dependent drift).
    /// Unsynced steps are for when no loop should exist.
    func pass(seconds: Int, synced: Bool = true, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<(seconds / 5) {
            if synced {
                // Bounded: a loop that never sleeps (missing or broken) fails here instead of hanging the run.
                let minimumLoops = controller.phase == .live ? 2 : 1
                guard controller.hasActiveHeartbeatForTesting,
                      controller.expectedClockSleeperCountForTesting >= minimumLoops else {
                    Issue.record("No heartbeat loop active to advance", sourceLocation: sourceLocation)
                    return
                }
                await settle("pre-step heartbeat barrier", sourceLocation: sourceLocation)
            }
            clock.advance(by: .seconds(5))
            await settle(synced ? "post-step heartbeat barrier" : "unsynced heartbeat barrier", sourceLocation: sourceLocation)
        }
    }
    func seqs(_ session: String) -> [Int] { broker.heartbeats.filter { $0.sessionID == session }.map(\.seq) }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionVoiceHeartbeatTests {
    @Test func theIntervalLeavesRoomUnderTheHostsFifteenSeconds() {
        #expect(CompanionVoiceController.heartbeatInterval <= .seconds(10))
        #expect(CompanionVoiceController.heartbeatSeqLimit == 2_147_483_647)
    }

    /// The first beat follows the start answer; then one every interval, seq 1, 2, 3… for that session, quiet or not.
    @Test func aQuietCallSendsHeartbeatsFromTheStartAnswer() async {
        let h = HeartbeatHarness()
        await h.start()
        await h.settle()
        #expect(h.controller.phase == .live)
        #expect(h.seqs("mock-session-1") == [1], "First beat right after the start answers")
        #expect(h.broker.heartbeats.allSatisfy { $0.hostID == "host-a" })
        // Five quiet minutes, muted and in standby: the call stays and beats keep coming, never more than 15 s apart.
        h.controller.toggleMute()
        h.controller.handle(.mode(standby: true, sessionID: "mock-session-1"), hostID: "host-a")
        var last = 1
        for _ in 0..<20 {
            await h.pass(seconds: 15)
            let now = h.seqs("mock-session-1").last ?? 0
            #expect(now > last, "At least one beat in every 15 s")
            last = now
        }
        #expect(h.seqs("mock-session-1") == Array(1...31), "One every 10 s, seq +1 with no repeats or gaps")
        #expect(h.controller.phase == .live)
        #expect(h.broker.starts.count == 1, "Heartbeats never start, resume or retry anything")
    }

    /// A resume is a new session: its seq starts at 1, and the replaced session gets no more beats.
    @Test func aResumeRestartsSeqAndStopsTheOldSessionsBeats() async {
        let h = HeartbeatHarness()
        await h.start()
        await h.settle()
        await h.pass(seconds: 20)
        let before = h.seqs("mock-session-1")
        #expect(before == [1, 2, 3])
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        await h.settle()
        #expect(h.controller.sessionID == "mock-session-2")
        #expect(h.seqs("mock-session-2") == [1])
        await h.pass(seconds: 30)
        #expect(h.seqs("mock-session-1") == before, "Nothing more for the replaced session")
        #expect(h.seqs("mock-session-2") == [1, 2, 3, 4])
    }

    /// End, a refusal, a re-pair, shutdown or no session at all: no beat after it.
    @Test(arguments: ["end", "pairingReplaced", "shutdown", "settingDisabled", "ended event", "disclosure_required"])
    func beatsStopWhenTheCallEnds(how: String) async {
        let h = HeartbeatHarness()
        await h.start()
        await h.settle()
        await h.pass(seconds: 10)
        #expect(h.seqs("mock-session-1") == [1, 2])
        switch how {
        case "end": h.controller.end()
        case "pairingReplaced": h.controller.pairingReplaced("host-a")
        case "shutdown": h.controller.shutdown()
        case "settingDisabled": h.controller.settingDisabled()
        case "ended event": h.controller.handle(.ended(.hangup, sessionID: "mock-session-1"), hostID: "host-a")
        default:
            h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
            h.broker.startResults = [.fail(.disclosureRequired)]
            await h.controller.reconnect()
            #expect(h.controller.phase == .disclosure)
        }
        await h.settle()
        #expect(h.clock.sleeperCount == 0, "\(how): the heartbeat loop is cancelled at once, not left sleeping")
        let count = h.broker.heartbeats.count
        await h.pass(seconds: 60, synced: false)
        #expect(h.broker.heartbeats.count == count, "\(how): no heartbeat after the call ended")
        #expect(h.clock.sleeperCount == 0, "\(how): the loop is gone")
    }

    @Test func nothingBeatsBeforeASessionExists() async {
        let h = HeartbeatHarness()
        h.broker.holdStart = true
        let starting = Task { await h.start() }
        let holdDeadline = ContinuousClock.now + .seconds(10)
        var attempts = 0
        while h.broker.heldCount == 0 {
            if ContinuousClock.now >= holdDeadline {
                Issue.record("Timed out waiting for held voice start")
                break
            }
            attempts += 1
            if attempts < 50 { await Task.yield() } else { try? await Task.sleep(for: .milliseconds(1)) }
        }
        await h.pass(seconds: 30, synced: false)
        #expect(h.broker.heartbeats.isEmpty, "No session id yet: nothing to beat for")
        h.broker.release()
        await starting.value
        await h.settle()
        #expect(h.seqs("mock-session-1") == [1])
        h.controller.end()
    }

    /// A start refused before any answer never beats.
    @Test func aRefusedStartNeverBeats() async {
        let h = HeartbeatHarness()
        h.broker.startResults = [.fail(.busy)]
        await h.start()
        await h.pass(seconds: 30, synced: false)
        #expect(h.broker.heartbeats.isEmpty)
    }
}
