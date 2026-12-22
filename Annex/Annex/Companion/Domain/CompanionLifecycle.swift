import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Inactive is transient (Control Center, permission sheets, foregrounding).
/// With a grace window, background first keeps the connections open for `graceDuration`, so a short app switch
/// costs no reconnect; without one it suspends at once. A return inside the window only runs `onWakeFromGrace`.
/// Suspension pre-empts a pending resume. A new foreground still waits for suspension to finish.
/// The grace window and each suspension run inside a finite background task, begun before `update` returns, so
/// the suspend path, including each socket's 1001 close request, is likely to run before iOS suspends the process.
/// That is best effort: the system may refuse or expire the task, and delivery of the close frame is not
/// guaranteed. Expiry ends the grace window early. The task ends when the suspension finishes, the app returns
/// inside the window or the system expires it, whichever comes first; nothing stays connected after that.
@MainActor final class CompanionLifecycle {
    // ARC-only teardown; transition captures are reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    enum Phase { case active, inactive, background }
    /// iOS gives about 30 s of background time. This leaves the rest for closing every socket.
    nonisolated static let defaultGraceDuration: Duration = .seconds(25)
    /// What the last transitions left behind. Only `up` can be kept alive, and only `up` can skip a full resume.
    private enum ServiceState { case up, resuming, down }
    private struct Grace { let id: UUID; let timer: Task<Void, Never>; let lease: CompanionBackgroundLease? }
    private var wantsActive = true
    private var service: ServiceState = .up
    private var grace: Grace?
    private var pending: Task<Void, Never>?
    private var resume: Task<Void, Never>?
    private var suspension: Task<Void, Never>?
    private let transition: @MainActor (Bool) async -> Void
    private let backgroundTasks: (any CompanionBackgroundTasking)?
    private let graceDuration: Duration
    private let clock: AnnexClock
    private let onGraceStart: (@MainActor () -> Void)?
    private let onWakeFromGrace: (@MainActor () async -> Void)?

    /// `graceDuration` is off unless given; the app passes `defaultGraceDuration`.
    /// `onGraceStart` runs before `update(.background)` returns: pause polling, keep the sockets.
    /// `onWakeFromGrace` runs instead of a resume. Leaving again cancels it, so check for cancellation after a wait.
    init(backgroundTasks: (any CompanionBackgroundTasking)? = nil, graceDuration: Duration = .zero, clock: AnnexClock = .live,
         transition: @escaping @MainActor (Bool) async -> Void,
         onGraceStart: (@MainActor () -> Void)? = nil, onWakeFromGrace: (@MainActor () async -> Void)? = nil) {
        self.backgroundTasks = backgroundTasks
        self.graceDuration = graceDuration
        self.clock = clock
        self.transition = transition
        self.onGraceStart = onGraceStart
        self.onWakeFromGrace = onWakeFromGrace
    }

    func update(_ phase: Phase) {
        guard phase != .inactive else { return }
        let active = phase == .active
        guard active != wantsActive else { return }
        wantsActive = active
        #if DEBUG
        AnnexTelemetry.shared.record(active ? .foreground : .background, event: .transitionQueued)
        #endif
        if active { enterForeground() } else { enterBackground() }
    }

    private func enterBackground() {
        // Preparation may be awaiting slow network/Keychain work. Never put disconnect behind
        // it; cancellation plus the service's generation fences retire its late results.
        resume?.cancel(); resume = nil
        // Nothing is open to keep while a suspension is still running or its resume never started.
        if graceDuration > .zero, service != .down { beginGrace() }
        else { suspend(holding: backgroundTasks.map { CompanionBackgroundLease.begin("companion.suspend", on: $0) }) }
    }

    private func beginGrace() {
        let id = UUID()
        // Synchronously, before this phase change returns to the system.
        let lease = backgroundTasks.map {
            CompanionBackgroundLease.begin("companion.grace", on: $0) { [weak self] in self?.endGrace(id) }
        }
        // Refused: iOS may stop the process at any moment, so close now while there is still a chance to.
        guard lease?.isEnded != true else { return suspend(holding: lease) }
        let timer = Task { [clock, graceDuration] in
            try? await clock.sleep(graceDuration)
            guard !Task.isCancelled else { return }
            endGrace(id)
        }
        grace = Grace(id: id, timer: timer, lease: lease)
        onGraceStart?()
    }

    /// The window ran out or the system wants its time back. A return to the app after this takes a full resume.
    private func endGrace(_ id: UUID) {
        guard let ended = grace, ended.id == id else { return }
        grace = nil
        ended.timer.cancel()
        suspend(holding: ended.lease)
    }

    private func suspend(holding lease: CompanionBackgroundLease?) {
        service = .down
        let previous = suspension
        let transition = transition
        let task = Task {
            defer { lease?.end() }
            #if DEBUG
            AnnexTelemetry.shared.record(.background, event: .transitionWaiting)
            #endif
            await previous?.value
            #if DEBUG
            AnnexTelemetry.shared.record(.background, event: .transitionStarted)
            #endif
            await transition(false)
            #if DEBUG
            AnnexTelemetry.shared.record(.background, event: .transitionCompleted)
            #endif
        }
        suspension = task; pending = task
    }

    private func enterForeground() {
        if let kept = grace {
            grace = nil
            kept.timer.cancel(); kept.lease?.end()
            // Leaving cut a resume short: the window kept only part of it, so finish it properly.
            if service == .up { return wakeFromGrace() }
        }
        let previous = suspension
        let task = Task {
            #if DEBUG
            AnnexTelemetry.shared.record(.foreground, event: .transitionWaiting)
            #endif
            await previous?.value
            guard !Task.isCancelled else { return }
            #if DEBUG
            AnnexTelemetry.shared.record(.foreground, event: .transitionStarted)
            #endif
            service = .resuming
            await transition(true)
            if !Task.isCancelled { service = .up }
            #if DEBUG
            AnnexTelemetry.shared.record(.foreground, event: .transitionCompleted)
            #endif
        }
        resume = task; pending = task
    }

    /// One wake at a time: a cancelled wake may still be finishing when the app returns again.
    private func wakeFromGrace() {
        let previous = pending
        let onWakeFromGrace = onWakeFromGrace
        let task = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await onWakeFromGrace?()
        }
        resume = task; pending = task
    }

    /// Wait for the latest requested phase, not a cancelled resume's uncooperative preparation.
    /// In the background that includes the rest of the grace window.
    func settle() async {
        while let grace { await grace.timer.value }
        await pending?.value
    }
}
