import SwiftUI
import UIKit
import ClubhouseTransport

extension EnvironmentValues {
    @Entry var companionPerformanceTarget: CompanionTarget? = nil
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

private struct CompanionPerformanceLifecycle: ViewModifier {
    let store: CompanionStore
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.task(id: phase) {
            let active = phase == .active
            if !active {
                CompanionPerformanceRunLoop.setActive(false)
                let records = CompanionPerformance.drain(store: store, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                         thermal: ProcessInfo.processInfo.thermalState.rawValue)
                await CompanionPerformance.activate(false)
                if !records.isEmpty { try? await AnnexPerformanceLog.shared.append(records) }
                return
            }
            await CompanionPerformance.activate(active)
            guard !Task.isCancelled else { return }
            CompanionPerformanceRunLoop.setActive(active)
            guard active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10), tolerance: .seconds(2)) } catch { return }
                guard !Task.isCancelled, CompanionPerformance.foreground else { return }
                let records = CompanionPerformance.drain(store: store, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                         thermal: ProcessInfo.processInfo.thermalState.rawValue)
                if !records.isEmpty { try? await AnnexPerformanceLog.shared.append(records) }
            }
        }
        .onDisappear { CompanionPerformanceRunLoop.setActive(false); Task { await CompanionPerformance.activate(false) } }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in CompanionPerformance.keyboardOpen = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in CompanionPerformance.keyboardOpen = false }
    }
}

private struct CompanionPerformanceChat: ViewModifier {
    let target: CompanionTarget
    let visible: Bool
    @State private var token = UUID()
    func body(content: Content) -> some View {
        content.environment(\.companionPerformanceTarget, target)
            .onChange(of: visible, initial: true) { _, value in
                if value { CompanionPerformance.visibleTarget = target; CompanionPerformanceScreens.update(token, screen: .chat) }
                else { CompanionPerformanceScreens.update(token, screen: nil); if CompanionPerformance.visibleTarget == target { CompanionPerformance.visibleTarget = nil } }
            }
            .onDisappear { CompanionPerformanceScreens.update(token, screen: nil); if CompanionPerformance.visibleTarget == target { CompanionPerformance.visibleTarget = nil } }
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
    func companionPerformanceChat(target: CompanionTarget, visible: Bool) -> some View { modifier(CompanionPerformanceChat(target: target, visible: visible)) }
}
