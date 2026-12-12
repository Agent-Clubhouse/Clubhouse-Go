import XCTest
@testable import ClubhouseGo

/// Voice is no longer experimental: on unless the person turned it off. Group calls stay experimental and off.
@MainActor final class CompanionVoiceSettingTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "voice-setting-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    func testAPhoneThatNeverTouchedTheSwitchHasVoiceOn() {
        XCTAssertNil(defaults.object(forKey: CompanionVoiceSetting.key))
        XCTAssertTrue(CompanionVoiceSetting.isEnabled(in: defaults))
    }

    func testAnExplicitOffStaysOff() {
        defaults.set(false, forKey: CompanionVoiceSetting.key)
        XCTAssertFalse(CompanionVoiceSetting.isEnabled(in: defaults))
    }

    func testAnExplicitOnStaysOn() {
        defaults.set(true, forKey: CompanionVoiceSetting.key)
        XCTAssertTrue(CompanionVoiceSetting.isEnabled(in: defaults))
    }

    /// The key the experimental switch wrote is the one read now, so an earlier choice carries over.
    func testTheStoredKeyIsUnchanged() {
        XCTAssertEqual(CompanionVoiceSetting.key, "companion.voice.prototype")
        XCTAssertEqual(CompanionVoiceGroupSetting.key, "companion.voice.groupCalls")
    }

    /// The app-wide reading follows the same rule, and Group calls is still off until it is turned on.
    func testTheAppReadsAMissingValueAsOnAndGroupCallsStayOff() {
        let standard = UserDefaults.standard
        let voice = standard.object(forKey: CompanionVoiceSetting.key), group = standard.object(forKey: CompanionVoiceGroupSetting.key)
        defer { standard.set(voice, forKey: CompanionVoiceSetting.key); standard.set(group, forKey: CompanionVoiceGroupSetting.key) }
        standard.removeObject(forKey: CompanionVoiceSetting.key)
        standard.removeObject(forKey: CompanionVoiceGroupSetting.key)
        XCTAssertTrue(CompanionVoiceSetting.isEnabled)
        if !CompanionVoiceGroupMockScenario.isRequested { XCTAssertFalse(CompanionVoiceGroupSetting.isEnabled) }
        standard.set(false, forKey: CompanionVoiceSetting.key)
        if !CompanionVoiceMockScenario.isRequested { XCTAssertFalse(CompanionVoiceSetting.isEnabled) }
    }
}
