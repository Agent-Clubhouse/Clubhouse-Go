import XCTest
import SwiftUI
import Observation
@testable import ClubhouseGo
import ClubhouseTransport

/// #1204: Typing draft writes to `UserDefaults.standard` and background host/status updates must not
/// re-evaluate `CompanionAppRoot` or `CompanionVoiceHost`, while real preference toggles keep exact
/// stored keys and defaults (Voice on by default, explicit off stays off).
@MainActor final class CompanionAppRootIsolationTests: XCTestCase {
    private var suiteName = ""
    private var isolatedDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "app-root-isolation-\(UUID().uuidString)"
        isolatedDefaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        isolatedDefaults?.removePersistentDomain(forName: suiteName)
        isolatedDefaults = nil
        super.tearDown()
    }

    func testRootSettingsPreservesExactStoredKeysAndPreSeededDefaults() async throws {
        let notifications = NotificationCenter()

        // 1. Fresh defaults: Voice default ON, Group calls OFF, Shake ON, Shake screenshot ON, Welcome OFF.
        let fresh = CompanionRootSettings(defaults: isolatedDefaults, notifications: notifications)
        defer { fresh.stop() }
        XCTAssertTrue(fresh.voiceEnabled, "Voice must default to on when unset")
        XCTAssertFalse(fresh.voiceGroupEnabled, "Group calls must default to off")
        XCTAssertTrue(fresh.shakeFeedbackEnabled)
        XCTAssertTrue(fresh.shakeAttachesScreenshot)
        XCTAssertFalse(fresh.welcomeDone)

        // 2. Unrelated UserDefaults writes must produce zero Observation invalidations.
        var observedChanges = 0
        withObservationTracking {
            _ = (fresh.voiceEnabled, fresh.voiceGroupEnabled, fresh.shakeFeedbackEnabled, fresh.shakeAttachesScreenshot, fresh.welcomeDone)
        } onChange: {
            observedChanges += 1
        }
        isolatedDefaults.set(Data("draft".utf8), forKey: "clubhouse.companion.draft-edit.v1.unrelated")
        notifications.post(name: UserDefaults.didChangeNotification, object: isolatedDefaults)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(observedChanges, 0, "Unrelated UserDefaults writes must not invalidate root settings")

        // 3. Real toggle of an owned key updates immediately and notifies observers.
        isolatedDefaults.set(false, forKey: CompanionVoiceSetting.key)
        notifications.post(name: UserDefaults.didChangeNotification, object: isolatedDefaults)
        for _ in 0..<40 where fresh.voiceEnabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(fresh.voiceEnabled, "Explicit Voice off must take effect")
        XCTAssertEqual(observedChanges, 1)

        // 4. Pre-seeded values survive reconstruction (explicit off stays off; exact stored keys).
        isolatedDefaults.set(false, forKey: CompanionVoiceSetting.key)
        isolatedDefaults.set(true, forKey: CompanionVoiceGroupSetting.key)
        isolatedDefaults.set(false, forKey: CompanionFeedback.shakePreferenceKey)
        isolatedDefaults.set(false, forKey: CompanionFeedback.shakeScreenshotPreferenceKey)
        isolatedDefaults.set(true, forKey: CompanionRootSettings.welcomeDoneKey)

        let seeded = CompanionRootSettings(defaults: isolatedDefaults, notifications: notifications)
        defer { seeded.stop() }
        XCTAssertFalse(seeded.voiceEnabled, "Explicit off stored under companion.voice.prototype must stay off")
        XCTAssertTrue(seeded.voiceGroupEnabled)
        XCTAssertFalse(seeded.shakeFeedbackEnabled)
        XCTAssertFalse(seeded.shakeAttachesScreenshot)
        XCTAssertTrue(seeded.welcomeDone)

        // 5. markWelcomeDone writes the exact stored key.
        isolatedDefaults.removeObject(forKey: CompanionRootSettings.welcomeDoneKey)
        isolatedDefaults.set(false, forKey: CompanionVoiceGroupSetting.key)
        let welcomeReader = CompanionRootSettings(defaults: isolatedDefaults, notifications: notifications)
        defer { welcomeReader.stop() }
        XCTAssertFalse(welcomeReader.welcomeDone)
        welcomeReader.markWelcomeDone()
        XCTAssertTrue(welcomeReader.welcomeDone)
        XCTAssertTrue(isolatedDefaults.bool(forKey: "companion.welcomeDone"))

        // 6. stop() unsubscribes from future notifications.
        welcomeReader.stop()
        isolatedDefaults.set(true, forKey: CompanionVoiceGroupSetting.key)
        notifications.post(name: UserDefaults.didChangeNotification, object: isolatedDefaults)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(welcomeReader.voiceGroupEnabled)
    }

    func testDraftEditsAndHostStatusUpdatesDoNotRebuildAppRootOrVoiceHost() async throws {
        let standard = UserDefaults.standard
        let savedVoice = standard.object(forKey: CompanionVoiceSetting.key)
        let savedWelcome = standard.object(forKey: CompanionRootSettings.welcomeDoneKey)
        let savedDrafts = standard.object(forKey: "clubhouse.companion.drafts.v1")
        let savedLastTab = standard.object(forKey: "companion.lastTab")
        let savedDesktops = standard.object(forKey: "companion.dispatcherDesktops")
        let savedLastHost = standard.object(forKey: "companion.lastHostID")
        let savedLastDisp = standard.object(forKey: "companion.lastDispatcherHostID")
        let target = CompanionPreviewService.dispatcherTarget
        let beforeJournalKeys = Set(standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("clubhouse.companion.draft-edit.v1.") })

        let previousMake = CompanionSceneTestSupport.makeStoreAndPreferences
        let previousRestore = CompanionSceneTestSupport.restoreRegistrations
        let oldRootProbe = CompanionAppRootBuildProbe.recordRootBody
        let oldVoiceProbe = CompanionAppRootBuildProbe.recordVoiceHostBody

        var mountedWindow: UIWindow?
        var previousKeyWindow: UIWindow?
        var storeToShutdown: CompanionStore?

        defer {
            CompanionAppRootBuildProbe.recordRootBody = oldRootProbe
            CompanionAppRootBuildProbe.recordVoiceHostBody = oldVoiceProbe
            CompanionSceneTestSupport.makeStoreAndPreferences = previousMake
            CompanionSceneTestSupport.restoreRegistrations = previousRestore
            if let mountedWindow {
                mountedWindow.isHidden = true
                mountedWindow.rootViewController = nil
            }
            previousKeyWindow?.makeKeyAndVisible()
            storeToShutdown?.shutdown()
            if let savedVoice { standard.set(savedVoice, forKey: CompanionVoiceSetting.key) } else { standard.removeObject(forKey: CompanionVoiceSetting.key) }
            if let savedWelcome { standard.set(savedWelcome, forKey: CompanionRootSettings.welcomeDoneKey) } else { standard.removeObject(forKey: CompanionRootSettings.welcomeDoneKey) }
            if let savedDrafts { standard.set(savedDrafts, forKey: "clubhouse.companion.drafts.v1") } else { standard.removeObject(forKey: "clubhouse.companion.drafts.v1") }
            if let savedLastTab { standard.set(savedLastTab, forKey: "companion.lastTab") } else { standard.removeObject(forKey: "companion.lastTab") }
            if let savedDesktops { standard.set(savedDesktops, forKey: "companion.dispatcherDesktops") } else { standard.removeObject(forKey: "companion.dispatcherDesktops") }
            if let savedLastHost { standard.set(savedLastHost, forKey: "companion.lastHostID") } else { standard.removeObject(forKey: "companion.lastHostID") }
            if let savedLastDisp { standard.set(savedLastDisp, forKey: "companion.lastDispatcherHostID") } else { standard.removeObject(forKey: "companion.lastDispatcherHostID") }
            for key in standard.dictionaryRepresentation().keys where key.hasPrefix("clubhouse.companion.draft-edit.v1.") && !beforeJournalKeys.contains(key) {
                standard.removeObject(forKey: key)
            }
        }

        standard.set(true, forKey: CompanionRootSettings.welcomeDoneKey)
        standard.set(true, forKey: CompanionVoiceSetting.key)

        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service, draftPersistence: CompanionLocalDrafts(defaults: standard))
        storeToShutdown = store
        store.apply(.hosts(hosts))
        await store.load(target)

        let preferences = CompanionPreferences(defaults: standard)
        CompanionSceneTestSupport.makeStoreAndPreferences = { (store, preferences) }
        CompanionSceneTestSupport.restoreRegistrations = { [] }

        let lifetime = CompanionStateLifetime {
            CompanionRuntime(registry: AnnexTransportRegistry(), persistsDrafts: false)
        }
        let runtime = lifetime.value

        var rootBodies = 0
        var voiceHostBodies = 0
        CompanionAppRootBuildProbe.recordRootBody = { rootBodies += 1 }
        CompanionAppRootBuildProbe.recordVoiceHostBody = { voiceHostBodies += 1 }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        mountedWindow = window
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: CompanionAppRoot(runtimeLifetime: lifetime))
        window.makeKeyAndVisible()

        func settle() async throws {
            var last = (-1, -1)
            var quiet = 0
            for _ in 0..<150 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                let current = (rootBodies, voiceHostBodies)
                if current == last { quiet += 1 } else { quiet = 0 }
                last = current
                if quiet >= 10 { return }
            }
            XCTFail("Mounted CompanionAppRoot never reached a quiet rendering boundary")
        }

        try await settle()
        XCTAssertGreaterThan(rootBodies, 0, "CompanionAppRoot must have mounted")
        XCTAssertGreaterThan(voiceHostBodies, 0, "CompanionVoiceHost must have mounted")

        // Phase 1: 20 draft edits writing real journal keys + snapshot to UserDefaults.standard.
        rootBodies = 0
        voiceHostBodies = 0
        for i in 1...20 {
            store.setDraft(String(repeating: "a", count: i), for: target)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
        store.flushDrafts()
        try await settle()
        XCTAssertEqual(rootBodies, 0, "Draft persistence writes to UserDefaults.standard must not rebuild CompanionAppRoot")
        XCTAssertEqual(voiceHostBodies, 0, "Draft persistence writes to UserDefaults.standard must not rebuild CompanionVoiceHost")

        // Phase 2: 5 host/agent status updates while host presence remains non-empty.
        rootBodies = 0
        voiceHostBodies = 0
        for tick in 0..<5 {
            for p in hosts[0].projects.indices {
                for a in hosts[0].projects[p].agents.indices {
                    hosts[0].projects[p].agents[a].status = tick.isMultiple(of: 2) ? .working : .idle
                    hosts[0].projects[p].agents[a].lastActivity = Date().addingTimeInterval(Double(tick))
                }
            }
            store.apply(.hosts(hosts))
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        try await settle()
        XCTAssertEqual(rootBodies, 0, "Host/agent status updates must not rebuild CompanionAppRoot while hasHosts is unchanged")
        XCTAssertEqual(voiceHostBodies, 0, "Host/agent status updates must not rebuild CompanionVoiceHost")

        // Phase 3 (positive control): toggling an actual root setting DOES update AppRoot and VoiceHost.
        rootBodies = 0
        voiceHostBodies = 0
        standard.set(false, forKey: CompanionVoiceSetting.key)
        for _ in 0..<50 where rootBodies == 0 || voiceHostBodies == 0 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(rootBodies, 0, "Changing Voice setting must still update CompanionAppRoot")
        XCTAssertGreaterThan(voiceHostBodies, 0, "Changing Voice setting must still update CompanionVoiceHost")
        XCTAssertFalse(runtime.rootSettings.voiceEnabled)
    }
}
