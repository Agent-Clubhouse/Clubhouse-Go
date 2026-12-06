import Foundation
import Testing
@testable import CompanionDomain

@Suite struct CompanionDispatcherDismissalTests {
    private let size = CGSize(width: 390, height: 844)
    @Test func aBackEdgeAndHeaderDownDragCanCommitButTranscriptScrollingCannot() throws {
        let back = try #require(CompanionDispatcherDismissal.drag(start: .init(x: 8, y: 250), translation: .init(width: 120, height: 4), predicted: .init(width: 130, height: 4), size: size))
        #expect(back.shouldClose && back.progress > 0)
        let down = try #require(CompanionDispatcherDismissal.drag(start: .init(x: 180, y: 60), translation: .init(width: 5, height: 220), predicted: .init(width: 5, height: 240), size: size))
        #expect(down.shouldClose)
        #expect(CompanionDispatcherDismissal.drag(start: .init(x: 180, y: 300), translation: .init(width: 0, height: 300), predicted: .init(width: 0, height: 300), size: size) == nil)
    }
    @Test func shortOrReversedDragsCancelAndProgressIsBounded() throws {
        let short = try #require(CompanionDispatcherDismissal.drag(start: .init(x: 10, y: 250), translation: .init(width: 25, height: 0), predicted: .init(width: 30, height: 0), size: size))
        #expect(!short.shouldClose && short.progress < 0.1)
        #expect(CompanionDispatcherDismissal.drag(start: .init(x: 10, y: 250), translation: .init(width: -120, height: 0), predicted: .init(width: -150, height: 0), size: size) == nil)
        let large = try #require(CompanionDispatcherDismissal.drag(start: .init(x: 10, y: 250), translation: .init(width: 2000, height: 0), predicted: .init(width: 2500, height: 0), size: size))
        #expect(large.progress == 0.95 && large.shouldClose)
        #expect(CompanionDispatcherDismissal.drag(start: .zero, translation: .zero, predicted: .zero, size: .zero) == nil)
    }
    @Test func aQuickHeaderFlickUsesItsProjectedEndAndHorizontalTranscriptDragsStayLocal() throws {
        let flick = try #require(CompanionDispatcherDismissal.drag(start: .init(x: 180, y: 60), translation: .init(width: 0, height: 35), predicted: .init(width: 0, height: 400), size: size))
        #expect(flick.shouldClose && flick.progress < 0.1)
        #expect(CompanionDispatcherDismissal.drag(start: .init(x: 180, y: 300), translation: .init(width: 200, height: 0), predicted: .init(width: 240, height: 0), size: size) == nil)
    }

}
