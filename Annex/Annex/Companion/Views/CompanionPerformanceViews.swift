import SwiftUI
import UIKit
import ClubhouseTransport

extension EnvironmentValues {
    @Entry var companionPerformanceCounter: AnnexPerformanceCounter? = nil
}

/// Run-loop observation has no polling or display link. A recovered busy span is measured
/// from wake to sleep, excluding the time the main run loop was actually asleep.
@MainActor enum CompanionPerformanceRunLoop {
    private static var observer: CFRunLoopObserver?
    static var isActive: Bool { observer != nil }
    private static var busySince: UInt64?
    private static var busyCPU: UInt64?
    static func setActive(_ active: Bool) {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil; busySince = nil; busyCPU = nil
        guard active else { return }
        // Installation can happen inside an already-awake main-queue turn. Seed that
        // partial turn immediately; waiting for afterWaiting would miss its first stall.
        busySince = DispatchTime.now().uptimeNanoseconds
        busyCPU = CompanionDetailedPerformance.stallCPUTrackingEnabled ? CompanionDetailedPerformance.mainCPU() : nil
        CompanionPerformance.resetActivity()
        let activities = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.beforeTimers.rawValue
            | CFRunLoopActivity.beforeSources.rawValue | CFRunLoopActivity.afterWaiting.rawValue
            | CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            MainActor.assumeIsolated {
                guard UIApplication.shared.applicationState == .active else { busySince = nil; busyCPU = nil; return }
                if activity == .beforeWaiting || activity == .exit {
                    if let start = busySince {
                        let clear = CompanionPerformance.clearBoundaryNanoseconds
                        let cpuStart = clear > start ? CompanionPerformance.clearBoundaryCPU : busyCPU
                        let cpu: UInt64? = CompanionDetailedPerformance.stallCPUTrackingEnabled ? cpuStart.map { previous in
                            let now = CompanionDetailedPerformance.mainCPU(); return now >= previous ? now - previous : 0
                        } : nil
                        busySince = nil; busyCPU = nil
                        CompanionPerformance.stall(milliseconds: Int((DispatchTime.now().uptimeNanoseconds - max(start, clear)) / 1_000_000), mainThreadMicroseconds: cpu)
                    }
                } else if busySince == nil {
                    // A polling turn may process timers/sources without an afterWaiting
                    // callback. These phase callbacks do not add wakeups or a timer.
                    busySince = DispatchTime.now().uptimeNanoseconds
                    busyCPU = CompanionDetailedPerformance.stallCPUTrackingEnabled ? CompanionDetailedPerformance.mainCPU() : nil
                    CompanionPerformance.resetActivity()
                }
                if activity == .beforeWaiting {
                    CompanionDetailedPerformance.observeRedrawActivity()
                    CompanionPerformanceSampler.armIfNeeded(); CompanionDetailedPerformance.armIfNeeded(); CompanionChatPerformance.diagnosticActivity()
                }
            }
        }
        if let observer { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }
}


@MainActor private enum CompanionPerformanceScreens {
    static var entries: [UUID: (order: UInt64, screen: AnnexPerformanceRecord.Screen)] = [:]
    static var order: UInt64 = 0
    static func update(_ token: UUID, screen: AnnexPerformanceRecord.Screen?) {
        if let screen { order &+= 1; entries[token] = (order, screen) }
        else { entries[token] = nil }
        CompanionPerformance.currentScreen = entries.values.max { $0.order < $1.order }?.screen ?? .other
    }
}

struct CompanionPerformanceScreen: ViewModifier {
    let screen: AnnexUIAction.Screen
    @State private var token = UUID()
    private var value: AnnexPerformanceRecord.Screen {
        switch screen {
        case .home: .home
        case .dispatcher: .dispatcher
        case .needsYou: .needsYou
        case .agents: .agents
        case .search: .search
        case .project: .project
        case .conversation: .chat
        case .settings, .desktopSettings, .agentSettings, .providerSettings, .dispatcherSettings, .planLimits, .helperPresets: .settings
        case .feedback, .feedbackPrompt, .feedbackEnrollment: .feedback
        case .connectionDiagnostics, .diagnosticsExport, .telemetryDestination: .diagnostics
        case .terminal: .terminal
        case .content: .content
        default: .other
        }
    }
    func body(content: Content) -> some View {
        content.onAppear { CompanionPerformanceScreens.update(token, screen: value) }
            .onDisappear { CompanionPerformanceScreens.update(token, screen: nil) }
    }
}

/// A single coalesced one-shot, armed by a run-loop callback after real activity.
/// Counter bumps never schedule tasks. Idle chats have no pending timer after capture.
@MainActor enum CompanionPerformanceSampler {
    private static weak var store: CompanionStore?
    private static var timer: Task<Void, Never>?
    private static var generation: UInt64 = 0
    static var interval: Duration = .seconds(10)
    static var tolerance: Duration = .seconds(5)
    static var hasTimer: Bool { timer != nil }
    static func prepare(store: CompanionStore) { self.store = store }
    static func stop() { generation &+= 1; timer?.cancel(); timer = nil }
    static func armIfNeeded() {
        guard timer == nil, CompanionPerformance.foreground, CompanionPerformance.enabled,
              CompanionPerformance.visibleTarget != nil, CompanionPerformance.hasActivity, store != nil else { return }
        generation &+= 1
        let admission = generation, delay = interval, allowedTolerance = tolerance
        let sampledStore = store
        timer = Task { @MainActor [weak sampledStore] in
            defer { if generation == admission { timer = nil } }
            do { try await Task.sleep(for: delay, tolerance: allowedTolerance) } catch { return }
            guard !Task.isCancelled, CompanionPerformance.foreground, CompanionPerformance.visibleTarget != nil, let store = sampledStore else { return }
            let batch = CompanionPerformance.capture(store: store, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                       thermal: ProcessInfo.processInfo.thermalState.rawValue)
            try? await CompanionPerformance.persist(batch)
            guard !Task.isCancelled else { return }
            timer = nil
            armIfNeeded()
        }
    }
}

private struct CompanionPerformanceLifecycle: ViewModifier {
    let store: CompanionStore
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.task(id: phase) {
            let active = phase == .active
            CompanionPerformanceRunLoop.setActive(active)
            CompanionPerformanceSampler.prepare(store: store)
            if !active {
                CompanionPerformanceSampler.stop()
                let batch = CompanionPerformance.capture(store: store, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                         thermal: ProcessInfo.processInfo.thermalState.rawValue)
                CompanionPerformance.pauseImmediately()
                await CompanionDetailedPerformance.activate(false, store: store)
                try? await CompanionPerformance.persist(batch)
            } else {
                await CompanionPerformance.recoverStorageIfNeeded()
                guard !Task.isCancelled else { return }
                await CompanionPerformance.activate(true)
                guard !Task.isCancelled else { return }
                await CompanionDetailedPerformance.configure(store: store)
                guard !Task.isCancelled else { return }
                await CompanionDetailedPerformance.activate(true, store: store)
            }
        }
        .onDisappear { CompanionPerformanceSampler.stop(); CompanionPerformanceRunLoop.setActive(false); CompanionPerformance.pauseImmediately(); Task { await CompanionDetailedPerformance.activate(false, store: store); await CompanionPerformance.activate(false) } }
        .companionPerformanceKeyboard()
    }
}


/// Shared with the mounted measurement harness, so keyboard sampling uses the
/// production notification handlers without installing a second lifecycle owner.
private struct CompanionPerformanceKeyboard: ViewModifier {
    func body(content: Content) -> some View {
        content
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in CompanionDetailedPerformance.keyboard(.keyboardBegin) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in CompanionPerformance.keyboardOpen = true; CompanionDetailedPerformance.keyboard(.keyboardSettled) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in CompanionPerformance.keyboardOpen = false; CompanionDetailedPerformance.keyboard(.keyboardHidden) }
    }
}

private struct CompanionPerformanceChat: ViewModifier {
    let store: CompanionStore
    let target: CompanionTarget
    let visible: Bool
    @Environment(\.scenePhase) private var phase
    @State private var token = UUID()
    @State private var generation = 0
    @Binding var counter: AnnexPerformanceCounter?
    private struct Admission: Hashable { let active: Bool; let generation: Int }
    func body(content: Content) -> some View {
        content.environment(\.companionPerformanceCounter, counter)
            .onChange(of: visible, initial: true) { _, value in
                if value {
                    CompanionDetailedPerformance.willChangeVisibleChat(to: target)
                    CompanionPerformance.visibleTarget = target; CompanionPerformanceScreens.update(token, screen: .chat)
                    CompanionDetailedPerformance.openedVisibleChat(target)
                }
                else { CompanionPerformanceScreens.update(token, screen: nil); if CompanionPerformance.visibleTarget == target { CompanionDetailedPerformance.willChangeVisibleChat(to: nil); CompanionPerformance.visibleTarget = nil; CompanionPerformanceSampler.stop() } }
            }
            .onDisappear { CompanionPerformanceScreens.update(token, screen: nil); if CompanionPerformance.visibleTarget == target { CompanionDetailedPerformance.willChangeVisibleChat(to: nil); CompanionPerformance.visibleTarget = nil; CompanionPerformanceSampler.stop() } }
            .onReceive(NotificationCenter.default.publisher(for: CompanionPerformance.cleared)) { _ in CompanionPerformanceSampler.stop(); counter = nil; generation += 1 }
            .task(id: Admission(active: visible && phase == .active, generation: generation)) {
                guard !Task.isCancelled, visible && phase == .active else { counter = nil; return }
                await CompanionPerformance.activate(true)
                guard !Task.isCancelled else { return }
                let resolved = await CompanionPerformance.open(target)
                guard !Task.isCancelled else { return }
                counter = resolved
                CompanionPerformanceSampler.prepare(store: store)
                CompanionPerformanceSampler.armIfNeeded()
            }
    }
}

struct CompanionPerformanceRow: ViewModifier {
    let target: CompanionTarget
    func body(content: Content) -> some View {
        content.onAppear { CompanionPerformance.mountedRows[target, default: 0] += 1 }
            .onDisappear {
                let count = max(0, (CompanionPerformance.mountedRows[target] ?? 0) - 1)
                CompanionPerformance.mountedRows[target] = count == 0 ? nil : count
            }
    }
}

extension View {
    func companionPerformanceKeyboard() -> some View { modifier(CompanionPerformanceKeyboard()) }
    func companionPerformanceLifecycle(store: CompanionStore) -> some View { modifier(CompanionPerformanceLifecycle(store: store)) }
    func companionPerformanceChat(store: CompanionStore, target: CompanionTarget, visible: Bool, counter: Binding<AnnexPerformanceCounter?>) -> some View { modifier(CompanionPerformanceChat(store: store, target: target, visible: visible, counter: counter)) }
}
