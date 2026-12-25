import CoreGraphics
import AnnexTestSupport
import Foundation
import ImageIO
import UniformTypeIdentifiers
import ClubhouseTransport
import Testing
@testable import CompanionDomain

@MainActor struct CompanionConversationDefectTests {
    private let revision = UUID()

    private let limit = Duration.seconds(CompanionReadingRestoration.maximumDuration)

    @Test func aScrollThatNeverLandsStopsHoldingAfterItsBound() async {
        let viewport = CompanionReadingViewport(), time = AnnexManualClock()
        let hold = viewport.holdForScroll(clock: time.clock)
        viewport.restoreOffset = 40
        #expect(viewport.isRestoring)
        await time.waitForSleeper(due: limit)
        time.advance(by: limit)
        await hold?.value
        #expect(!viewport.isRestoring && viewport.restoreOffset == nil)
        #expect(!viewport.preserveBookmarkUntilUserAction, "Saving and following resume without a touch")
    }

    @Test func anExpiredHoldLeavesALaterRestoreAlone() async {
        let viewport = CompanionReadingViewport(), time = AnnexManualClock()
        let first = viewport.holdForScroll(clock: time.clock)
        // A bounded restoration took over; it has its own deadline.
        viewport.restoration = CompanionReadingRestoration(revision: revision, startedAt: 0)
        await time.waitForSleeper(due: limit)
        time.advance(by: limit)
        await first?.value
        #expect(viewport.isRestoring)
        viewport.finishRestoration(.arrived)

        let earlier = viewport.holdForScroll(clock: time.clock)
        await time.waitForSleeper(due: limit)
        time.advance(by: limit / 2)
        viewport.finishRestoration(.arrived)
        let later = viewport.holdForScroll(clock: time.clock)
        await time.waitForSleeper(due: limit)
        time.advance(by: limit / 2)
        await earlier?.value
        #expect(viewport.isRestoring, "An earlier hold's deadline does not end this one")
        time.advance(by: limit / 2)
        await later?.value
        #expect(!viewport.isRestoring)
    }

    @Test func onlyDecisionsNotYetAnnouncedAreAnnounced() {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        #expect(store.takeDecisionAnnouncement(["a", "b"], for: target) == "a")
        #expect(store.takeDecisionAnnouncement(["a", "b"], for: target) == nil, "A return to the tab says nothing")
        #expect(store.takeDecisionAnnouncement([], for: target) == nil)
        #expect(store.takeDecisionAnnouncement(["a"], for: target) == nil, "A reload does not repeat it")
        #expect(store.takeDecisionAnnouncement(["a", "c"], for: target) == "c")
        var other = target
        other.agentID = "another"
        #expect(store.takeDecisionAnnouncement(["a"], for: other) == "a")
    }

    @Test func theLastScreenToAppearOwnsTheSharedAlert() {
        var owners = CompanionNoticeOwners()
        let inbox = UUID(), chat = UUID()
        owners.claim(inbox)
        owners.claim(chat)
        owners.claim(inbox)
        #expect(owners.current == chat)
        owners.release(chat)
        #expect(owners.current == inbox)
        owners.release(inbox)
        #expect(owners.current == nil)
    }

    @Test func theStoreKeepsOneOwnerPerSharedNotice() {
        let store = CompanionStore(service: CompanionPreviewService())
        let inbox = UUID(), chat = UUID()
        store.claimNoticeAlert(.grantRequestGone, inbox)
        store.claimNoticeAlert(.grantRequestGone, chat)
        #expect(store.noticeAlertOwners[.grantRequestGone]?.current == chat)
        store.claimNoticeAlert(.projectState, inbox)
        #expect(store.noticeAlertOwners[.projectState]?.current == inbox, "Another notice has its own owner")
        store.releaseNoticeAlert(.grantRequestGone, chat)
        #expect(store.noticeAlertOwners[.grantRequestGone]?.current == inbox)
        store.releaseNoticeAlert(.grantRequestGone, inbox)
        #expect(store.noticeAlertOwners[.grantRequestGone] == nil, "Nothing left to present")
        store.releaseNoticeAlert(.grantRequestGone, chat)
    }

    @Test func picturesAreLoadedOneAtATimeAndUnreadableOnesAreCounted() async throws {
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        let limits = CompanionAttachmentLimits(imageTypes: ["image/png"], maxImageBytes: 1_000_000, maxCount: 10)
        var loaded: [Int] = []
        let result = await CompanionImageProcessor.processAll([1, 2, 3, 4], limits: limits) { index in
            loaded.append(index)
            return index == 2 ? nil : index == 3 ? Data("not a picture".utf8) : data as Data
        }
        #expect(loaded == [1, 2, 3, 4])
        #expect(result.images.count == 2)
        #expect(result.problem?.hasPrefix("2 images couldn't be added.") == true)
    }
}
