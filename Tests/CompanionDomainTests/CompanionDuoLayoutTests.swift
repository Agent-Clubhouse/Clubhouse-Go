import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import CompanionDomain

@Suite struct CompanionDuoLayoutTests {
    private let bounds = CGRect(x: 21, y: 40, width: 810, height: 680)
    private let hinge = CGRect(x: 377, y: 0, width: 28, height: 760)

    @Test func foldedAndCompactLandscapeUseTheWholeSafeViewport() {
        for size in [CGSize(width: 360, height: 740), CGSize(width: 760, height: 320)] {
            let viewport = CGRect(origin: .zero, size: size)
            let layout = CompanionDuoLayout(safeBounds: viewport)
            #expect(layout.primary == viewport)
            #expect(layout.detail == nil)
        }
    }

    @Test func undividedIPadAndLandscapePhonesKeepNativeTabs() {
        for size in [CGSize(width: 780, height: 370), CGSize(width: 830, height: 370),
                     CGSize(width: 834, height: 1194), CGSize(width: 1366, height: 1024),
                     CGSize(width: 951, height: 669)] {
            let viewport = CGRect(origin: .zero, size: size)
            let layout = CompanionDuoLayout(safeBounds: viewport)
            #expect(layout.primary == viewport)
            #expect(layout.detail == nil)
        }
    }

    @Test func theSameWideWindowOnlySplitsWithAnIntersectingDivision() throws {
        let viewport = CGRect(x: 0, y: 0, width: 951, height: 669)
        let division = CGRect(x: 455.5, y: 0, width: 40, height: 669)
        let outside = division.offsetBy(dx: 600, dy: 0)
        #expect(CompanionDuoLayout(safeBounds: viewport, divisions: [outside]).detail == nil)
        let layout = CompanionDuoLayout(safeBounds: viewport, divisions: [outside, division])
        #expect(layout.primary.maxX == division.minX)
        let detail = try #require(layout.detail)
        #expect(detail.minX == division.maxX)
        #expect(detail.maxX == viewport.maxX)
    }

    @Test func divisionRespectsAsymmetricInsetsAndCamera() throws {
        let camera = CGRect(x: 615, y: 12, width: 64, height: 50)
        let layout = CompanionDuoLayout(safeBounds: bounds, divisions: [hinge], occlusions: [camera])
        let chat = try #require(layout.detail)
        #expect(layout.primary == CGRect(x: 21, y: 40, width: 356, height: 680))
        #expect(chat == CGRect(x: 405, y: 62, width: 426, height: 658))
    }

    @Test func flatAndPartiallyOpenRegionsKeepAtLeastTwelvePointsClear() throws {
        for width in [0, 2, 12, 32] {
            let cut = CGRect(x: 405, y: 0, width: width, height: 800)
            let layout = CompanionDuoLayout(safeBounds: bounds, divisions: [cut])
            let chat = try #require(layout.detail)
            #expect(chat.minX - layout.primary.maxX == max(12, cut.width))
            #expect(chat.minX >= cut.maxX && layout.primary.maxX <= cut.minX)
        }
    }

    @Test func horizontalHingeStacksAndKeyboardCanConsumeOneSide() throws {
        let cut = CGRect(x: 0, y: 365, width: 900, height: 18)
        let layout = CompanionDuoLayout(safeBounds: bounds, divisions: [cut])
        let chat = try #require(layout.detail)
        #expect(layout.primary.maxY == cut.minY)
        #expect(chat.minY == cut.maxY)
        let shortened = CompanionDuoLayout(safeBounds: CGRect(x: 21, y: 40, width: 810, height: 410),
                                           divisions: [cut])
        #expect(shortened.detail == nil)
        #expect(shortened.primary == layout.primary)
    }

    @Test func narrowSideAndVerticalToolbarNeverForceContentAcrossCrease() {
        let bar = CGRect(x: 0, y: 0, width: 100, height: 760)
        let layout = CompanionDuoLayout(safeBounds: bounds, divisions: [hinge], occlusions: [bar])
        #expect(layout.detail == nil)
        #expect(layout.primary.minX == hinge.maxX)
        let compact = CompanionDuoLayout(safeBounds: bounds, occlusions: [bar])
        #expect(compact.primary.minX == bar.maxX)
    }

    @Test func movingWindowStaysClearOfEveryReservation() {
        for x in stride(from: -400, through: 820, by: 10) {
            let viewport = bounds.offsetBy(dx: CGFloat(x), dy: 0)
            let camera = CGRect(x: 725, y: 0, width: 40, height: 64)
            let layout = CompanionDuoLayout(safeBounds: viewport, divisions: [hinge], occlusions: [camera])
            for pane in [layout.primary, layout.detail].compactMap({ $0 }) {
                #expect(viewport.contains(pane))
                #expect(pane.intersection(hinge).isEmpty)
                #expect(pane.intersection(camera).isEmpty)
            }
        }
    }

    @Test func ignoresInvalidAndOffWindowInput() {
        let distant = CGRect(x: -800, y: 0, width: 50, height: 300)
        let viewport = CompanionDuoLayout(safeBounds: bounds,
                                          divisions: [.null, distant], occlusions: [.null])
        #expect(viewport.primary == bounds)
        #expect(CompanionDuoLayout(safeBounds: .null).primary == .zero)
    }
}
