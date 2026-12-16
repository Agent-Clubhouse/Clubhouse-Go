import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Detects when a host-initiated voice goodbye has finished playing (#1062).
///
/// While the call is live, a slow monitor keeps the time of the last audible remote output
/// (`monitorInterval`). After `voice.ending` arrives for the active session, polls the remote audio level
/// on a bounded interval. Playback is considered drained only after remote audio was heard (above
/// `nearSilenceFloor`) — either after `voice.ending`, or within `lookBack` before it (a short goodbye that
/// finished before, or just as, the event arrived) — followed by `quietWindow` (~400 ms) of continuous
/// near-silence after arming, with no new transcript delta and without the call being paused/on hold. Fires
/// `onDrain` at most once per session; if no audio is heard in either window, sends nothing so the host's cap
/// handles it.
@MainActor final class CompanionVoicePlaybackDrainDetector {
    /// Remote audio levels at or below this floor count as near-silence (matches the indicator's silence floor).
    static let defaultNearSilenceFloor: Double = 0.04
    /// Continuous near-silence required after goodbye audio is heard before reporting drain.
    static let defaultQuietWindow: Duration = .milliseconds(400)
    /// Bounded sampling interval while waiting for the goodbye to finish.
    static let defaultPollInterval: Duration = .milliseconds(50)
    /// Sampling interval of the live monitor that keeps the last audible output's time. A goodbye ("Bye!") lasts
    /// at least ~300 ms, so a 200 ms sample can't miss one; one stats read every 200 ms is cheap.
    static let defaultMonitorInterval: Duration = .milliseconds(200)
    /// How far before `voice.ending` audible output still counts as the goodbye. The host sends `voice.ending`
    /// when its goodbye STARTS, and a word-for-word "Bye!" (well under a second) can finish playing on the phone
    /// before, or just as, the event arrives: 1.5 s covers that goodbye plus event latency (desktop owner's
    /// figure). It stays short so an earlier reply that ended well before the hang-up doesn't count. The host
    /// never ends sooner than its drain floor from the goodbye's start (1.5 s, cap 4 s, desktop #5480).
    static let defaultLookBack: Duration = .milliseconds(1_500)

    private nonisolated final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var taskID: UInt64 = 0

        func set(_ newTask: Task<Void, Never>?, id: UInt64) {
            let previous: Task<Void, Never>? = lock.withLock {
                let old = task
                task = newTask
                taskID = id
                return old
            }
            previous?.cancel()
        }

        func clearIfCurrent(id: UInt64) {
            lock.withLock {
                if taskID == id { task = nil }
            }
        }

        var isIdle: Bool { lock.withLock { task == nil } }

        func cancel() {
            let previous: Task<Void, Never>? = lock.withLock {
                let old = task
                task = nil
                return old
            }
            previous?.cancel()
        }

        nonisolated deinit { cancel() }
    }

    // Cancels any active polling task on release without introducing an isolated deinit.
    nonisolated deinit {
        taskBox.cancel()
        monitorBox.cancel()
    }

    let nearSilenceFloor: Double
    let quietWindow: Duration
    let pollInterval: Duration
    let monitorInterval: Duration
    let lookBack: Duration
    #if DEBUG
    /// Negative-control seam: skips the audio-heard gate so tests can prove they fail if drain fires before audio is heard.
    var bypassAudioHeardGateForTesting = false
    /// Whether the live playback-drain monitor task is currently active (clears when stopped or exited).
    var isMonitoringForTesting: Bool { !monitorBox.isIdle }
    /// Whether the armed goodbye drain-poll task is currently active (clears after `onDrain` completes).
    var isPollingForTesting: Bool { !taskBox.isIdle }
    #endif

    private let clock: AnnexClock
    private let readLevel: @MainActor () async -> Double
    private let isPaused: @MainActor () -> Bool
    private let onDrain: @MainActor (String) async -> Void
    private let taskBox = TaskBox()
    private let monitorBox = TaskBox()
    /// Monotonic time of the last audible remote output seen by the live monitor (this session only).
    private(set) var lastAudibleAt: TimeInterval?
    private var monitorGeneration: UInt64 = 0

    private(set) var armedSessionID: String?
    private(set) var audioHeard = false
    private var quietSince: TimeInterval?
    private var firedSessionID: String?
    private var generation: UInt64 = 0
    private var deltaCount: UInt64 = 0

    init(
        clock: AnnexClock = .live,
        nearSilenceFloor: Double = defaultNearSilenceFloor,
        quietWindow: Duration = defaultQuietWindow,
        pollInterval: Duration = defaultPollInterval,
        monitorInterval: Duration = defaultMonitorInterval,
        lookBack: Duration = defaultLookBack,
        readLevel: @escaping @MainActor () async -> Double,
        isPaused: @escaping @MainActor () -> Bool = { false },
        onDrain: @escaping @MainActor (String) async -> Void
    ) {
        self.clock = clock
        self.nearSilenceFloor = nearSilenceFloor
        self.quietWindow = quietWindow
        self.pollInterval = pollInterval
        self.monitorInterval = monitorInterval
        self.lookBack = lookBack
        self.readLevel = readLevel
        self.isPaused = isPaused
        self.onDrain = onDrain
    }

    /// Arms drain detection for the current session after `voice.ending`.
    /// Idempotent for the same session and ignored once that session has already reported drain.
    func arm(sessionID: String) {
        guard !sessionID.isEmpty else { return }
        guard firedSessionID != sessionID else { return }
        if armedSessionID == sessionID { return }

        generation &+= 1
        let current = generation
        armedSessionID = sessionID
        // A goodbye heard just before (or as) the event arrived counts; the quiet window starts at arming either way.
        let heardBefore = lastAudibleAt.map { self.clock.monotonicNow() - $0 <= Self.seconds(lookBack) + 1e-6 } ?? false
        #if DEBUG
        audioHeard = bypassAudioHeardGateForTesting || heardBefore
        #else
        audioHeard = heardBefore
        #endif
        quietSince = nil
        deltaCount = 0

        let clock = clock
        let pollInterval = pollInterval
        let task = Task { [weak self, weak taskBox] in
            defer { taskBox?.clearIfCurrent(id: current) }
            while !Task.isCancelled {
                let shouldContinue: Bool
                if let self, self.generation == current, self.armedSessionID == sessionID {
                    let done = await self.pollOnce(sessionID: sessionID, generation: current)
                    shouldContinue = !done && self.generation == current && self.armedSessionID == sessionID
                } else {
                    shouldContinue = false
                }
                guard shouldContinue, !Task.isCancelled else { return }
                do { try await clock.sleep(pollInterval) } catch { return }
            }
        }
        taskBox.set(task, id: current)
    }

    /// Restarts the quiet window when a new remote transcript delta arrives for the armed session.
    /// Does not count as hearing audio.
    func noteTranscriptDelta(sessionID: String?) {
        guard let armedSessionID else { return }
        if let sessionID, sessionID != armedSessionID { return }
        deltaCount &+= 1
        quietSince = nil
    }

    /// Clears any accumulated quiet window when playback is paused or put on hold. Output heard before the pause
    /// was not heard as the goodbye: it no longer counts.
    func notePaused() {
        quietSince = nil
        lastAudibleAt = nil
    }

    /// The call is live: keep the last audible output's time until `stopMonitoring` (not while paused or armed).
    func startMonitoring() {
        guard monitorBox.isIdle else { return }
        monitorGeneration &+= 1
        let current = monitorGeneration
        let clock = clock
        let interval = monitorInterval
        let task = Task { [weak self, weak monitorBox] in
            defer { monitorBox?.clearIfCurrent(id: current) }
            while !Task.isCancelled {
                guard let self, self.monitorGeneration == current else { return }
                await self.sampleOnce(generation: current)
                do { try await clock.sleep(interval) } catch { return }
            }
        }
        monitorBox.set(task, id: current)
    }

    /// The call left live: no more samples. What was heard is kept for this session until `reset`.
    func stopMonitoring() {
        monitorGeneration &+= 1
        monitorBox.cancel()
    }

    private func sampleOnce(generation expected: UInt64) async {
        // The armed poll reads the level itself; paused output isn't heard.
        guard armedSessionID == nil, !isPaused() else { return }
        let level = await readLevel()
        guard expected == monitorGeneration, !Task.isCancelled, armedSessionID == nil, !isPaused() else { return }
        if level.isFinite, min(1, max(0, level)) > nearSilenceFloor { lastAudibleAt = clock.monotonicNow() }
    }

    /// Cancels active polling and clears armed state while retaining the per-session fired guard.
    func cancel() {
        generation &+= 1
        taskBox.cancel()
        armedSessionID = nil
        audioHeard = false
        quietSince = nil
        deltaCount = 0
    }

    /// Clears all detector state (including the per-session fired guard and what the monitor heard) and cancels
    /// any polling task. The live monitor keeps running if the call is still live.
    func reset() {
        cancel()
        firedSessionID = nil
        lastAudibleAt = nil
    }

    private func pollOnce(sessionID: String, generation expected: UInt64) async -> Bool {
        guard expected == generation, armedSessionID == sessionID, firedSessionID != sessionID else { return true }
        if isPaused() {
            quietSince = nil
            return false
        }
        let deltasBefore = deltaCount
        let rawLevel = await readLevel()
        guard !Task.isCancelled, expected == generation, armedSessionID == sessionID, firedSessionID != sessionID else {
            return true
        }
        if isPaused() {
            quietSince = nil
            return false
        }
        if deltaCount != deltasBefore {
            quietSince = nil
            return false
        }
        let level = rawLevel.isFinite ? min(1, max(0, rawLevel)) : 0
        if level > nearSilenceFloor {
            audioHeard = true
            lastAudibleAt = clock.monotonicNow()
            quietSince = nil
            return false
        }
        guard audioHeard else {
            quietSince = nil
            return false
        }
        let now = clock.monotonicNow()
        if let since = quietSince {
            if now - since >= Self.seconds(quietWindow) - 1e-6 {
                generation &+= 1
                firedSessionID = sessionID
                armedSessionID = nil
                audioHeard = false
                quietSince = nil
                deltaCount = 0
                await onDrain(sessionID)
                return true
            }
        } else {
            quietSince = now
        }
        return false
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
