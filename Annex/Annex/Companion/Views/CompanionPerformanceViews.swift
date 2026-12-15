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
    static func setActive(_ active: Bool) {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil; busySince = nil
        guard active else { return }
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            MainActor.assumeIsolated {
                if activity == .afterWaiting { busySince = DispatchTime.now().uptimeNanoseconds; CompanionPerformance.resetActivity() }
                else if let start = busySince {
                    busySince = nil
                    CompanionPerformance.stall(milliseconds: Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000))
                }
                if activity == .beforeWaiting { CompanionPerformanceSampler.armIfNeeded() }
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
                await CompanionPerformance.activate(false)
                try? await CompanionPerformance.persist(batch)
            } else { await CompanionPerformance.activate(true) }
        }
        .onDisappear { CompanionPerformanceSampler.stop(); CompanionPerformanceRunLoop.setActive(false); Task { await CompanionPerformance.activate(false) } }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in CompanionPerformance.keyboardOpen = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in CompanionPerformance.keyboardOpen = false }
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
                if value { CompanionPerformance.visibleTarget = target; CompanionPerformanceScreens.update(token, screen: .chat) }
                else { CompanionPerformanceScreens.update(token, screen: nil); if CompanionPerformance.visibleTarget == target { CompanionPerformance.visibleTarget = nil; CompanionPerformanceSampler.stop() } }
            }
            .onDisappear { CompanionPerformanceScreens.update(token, screen: nil); if CompanionPerformance.visibleTarget == target { CompanionPerformance.visibleTarget = nil; CompanionPerformanceSampler.stop() } }
            .onReceive(NotificationCenter.default.publisher(for: CompanionPerformance.cleared)) { _ in CompanionPerformanceSampler.stop(); counter = nil; generation += 1 }
            .task(id: Admission(active: visible && phase == .active, generation: generation)) {
                guard visible && phase == .active else { counter = nil; return }
                await CompanionPerformance.activate(true)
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
    func companionPerformanceLifecycle(store: CompanionStore) -> some View { modifier(CompanionPerformanceLifecycle(store: store)) }
    func companionPerformanceChat(store: CompanionStore, target: CompanionTarget, visible: Bool, counter: Binding<AnnexPerformanceCounter?>) -> some View { modifier(CompanionPerformanceChat(store: store, target: target, visible: visible, counter: counter)) }
}
