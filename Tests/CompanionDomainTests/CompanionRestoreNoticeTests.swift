import Testing
@testable import CompanionDomain

/// #1010: the cold-launch "Restoring computers…" capsule shows only when nothing cached is on screen.
struct CompanionRestoreNoticeTests {
    @Test(arguments: [CompanionTab.home, .needsYou, .search])
    func showsOnTabsWithoutCachedComputers(tab: CompanionTab) {
        #expect(CompanionRestoreNotice.shows(isRestoring: true, hasHosts: false, tab: tab, hasCachedDispatcher: true),
                "\(tab) has nothing cached to show, even with a cached Dispatcher on another tab")
        #expect(CompanionRestoreNotice.shows(isRestoring: true, hasHosts: false, tab: tab, hasCachedDispatcher: false))
    }

    @Test func hiddenOverTheCachedDispatcher() {
        #expect(!CompanionRestoreNotice.shows(isRestoring: true, hasHosts: false, tab: .dispatcher, hasCachedDispatcher: true))
        #expect(CompanionRestoreNotice.shows(isRestoring: true, hasHosts: false, tab: .dispatcher, hasCachedDispatcher: false),
                "A Dispatch tab with nothing cached still shows it")
    }

    @Test(arguments: CompanionTab.allCases)
    func hiddenOnceComputersAreKnownOrRestored(tab: CompanionTab) {
        #expect(!CompanionRestoreNotice.shows(isRestoring: true, hasHosts: true, tab: tab, hasCachedDispatcher: false))
        #expect(!CompanionRestoreNotice.shows(isRestoring: false, hasHosts: false, tab: tab, hasCachedDispatcher: false))
    }
}
