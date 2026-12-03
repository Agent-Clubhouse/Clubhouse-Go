import Testing
@testable import CompanionDomain

@Suite struct WakeFirstMessageChoiceTests {
    @Test func freshFirstMessagesRemainAvailableWhenSessionPresenceIsUnknown() {
        #expect(CompanionWakeChoice.firstMessageChoices(hasSession: true) == [.resume, .newSession])
        #expect(CompanionWakeChoice.firstMessageChoices(hasSession: false) == [.newSession])
        #expect(CompanionWakeChoice.firstMessageChoices(hasSession: nil) == [.wake, .newSession])
        #expect(CompanionWakeChoice.newSession.messageLabel == "New session")
    }
}
