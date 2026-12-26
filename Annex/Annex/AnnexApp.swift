import SwiftUI
import ClubhouseTransport

@main
struct ClubhouseGoApp: App {
    @UIApplicationDelegateAdaptor(CompanionLaunchAppDelegate.self) private var launchDelegate
    #if DEBUG
    private static let unitTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    private static let testMode = unitTestHost || ProcessInfo.processInfo.environment["CLUBHOUSE_COMPANION_TEST_INVITATION"] != nil
        || ["--pairing-review-ui-testing", "--scene-runtime-testing", "--companion-root-ui-testing"]
            .contains(where: ProcessInfo.processInfo.arguments.contains)
    #endif
    @Environment(\.scenePhase) private var scenePhase
    /// The process owns clients and transports; reconnecting a scene only mounts another view.
    @State private var runtimeLifetime: CompanionStateLifetime<CompanionRuntime>

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--scene-runtime-testing") {
                CompanionSceneTestRoot(runtimeLifetime: runtimeLifetime)
            } else if Self.unitTestHost {
                // Hosted fixtures mount their own Root/AppRoot. A second live Root would
                // compete for the process inbox; keep only SwiftUI's window ownership here.
                Color.clear
            } else if ProcessInfo.processInfo.arguments.contains("--reading-opening-ui-testing") {
                CompanionReadingOpeningFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--reading-restore-ui-testing") {
                CompanionReadingRestoreFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--reading-prefix-trim-ui-testing") {
                CompanionReadingPrefixTrimFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--diagnostics-ui-testing") {
                NavigationStack { CompanionDiagnosticsView() }
            } else if ProcessInfo.processInfo.arguments.contains("--feedback-renewal-ui-testing") {
                CompanionFeedbackRenewalFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--framebriar-shake-ui-testing") {
                FramebriarShakePreview()
            } else if ProcessInfo.processInfo.arguments.contains("--companion-cold-appearance-fixture") {
                CompanionColdAppearanceFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--companion-component-gallery") {
                CompanionComponentGallery()
            } else if ProcessInfo.processInfo.arguments.contains("--companion-preview")
                        || ProcessInfo.processInfo.arguments.contains("--companion-preview-agent-artifacts")
                        || ProcessInfo.processInfo.arguments.contains("--companion-preview-share-outbox") {
                CompanionPreviewRoot()
            } else if Self.testMode {
                // An isolated test registry must never publish an empty real directory or drain personal shares.
                CompanionAppRoot(runtimeLifetime: runtimeLifetime)
            } else {
                CompanionAppRoot(runtimeLifetime: runtimeLifetime)
                    .modifier(CompanionLiveShareQueue(runtime: runtimeLifetime.value))
            }
            #else
            CompanionAppRoot(runtimeLifetime: runtimeLifetime)
                .modifier(CompanionLiveShareQueue(runtime: runtimeLifetime.value))
            #endif
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active { AnnexTelemetry.shared.record(.foreground) }
            if newPhase == .background { AnnexTelemetry.shared.record(.background) }
        }
    }

    init() {
        // Observe before pairing, settings or any other screen can present the native keyboard.
        _ = CompanionKeyboardVisibility.shared
        AnnexClientInfo.configure()
        #if DEBUG
        // Hosting ClubhouseGoTests (XCTest injected; never set in the app UI tests launch): no Keychain feedback
        // client, telemetry bridge or feedback pump sharing notifications and AnnexTelemetry.shared with the tests (#340).
        let testMode = Self.testMode
        _runtimeLifetime = State(initialValue: CompanionStateLifetime {
            // Lazy: previews/probes never reset the install or construct a feedback client.
            if !testMode { CompanionInstallReset.clearLeftoversIfFreshInstall() }
            return CompanionRuntime(registry: testMode ? AnnexTransportRegistry() : AnnexTransportRegistry(pairings: KeychainAnnexPairingStore()), persistsDrafts: !testMode)
        })
        #else
        _runtimeLifetime = State(initialValue: CompanionStateLifetime {
            CompanionInstallReset.clearLeftoversIfFreshInstall()
            return CompanionRuntime()
        })
        #endif
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--diagnostics-ui-testing") {
            UserDefaults.standard.removeObject(forKey: AnnexDiagnosticSettings.preferenceKey)
        }
        // UI tests wait for the app to go idle after every gesture; UIKit transitions make each wait longer.
        if ProcessInfo.processInfo.arguments.contains("--ui-testing-fast") {
            UIView.setAnimationsEnabled(false)
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-external-dispatch-shortcut") {
            CompanionDispatcherLaunchInbox.shared.handleQuickAction(CompanionDispatcherLaunchInbox.quickActionType)
        }
        #endif
        _ = AnnexDiagnosticSettings.shared
        AnnexTelemetry.shared.record(.appLaunch)
    }
}
