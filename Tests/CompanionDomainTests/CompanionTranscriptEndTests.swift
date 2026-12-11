import Testing
@testable import CompanionDomain

struct CompanionTranscriptEndTests {
    // Accessibility XL: a 23-point marker plus 40 points scaled to about 94.
    private let full = 117.0

    @Test func shortAccessibilityViewportLimitsTheEndRunToAShare() {
        #expect(CompanionTranscriptEnd.heightLimit(fullHeight: full, viewport: 43, isAccessibilitySize: true) == 10)
        #expect(CompanionTranscriptEnd.heightLimit(fullHeight: full, viewport: 89, isAccessibilitySize: true) == 22)
    }

    @Test func tallViewportKeepsTheFullEndRun() {
        #expect(CompanionTranscriptEnd.heightLimit(fullHeight: full, viewport: 468, isAccessibilitySize: true) == nil)
        #expect(CompanionTranscriptEnd.heightLimit(fullHeight: full, viewport: 600, isAccessibilitySize: true) == nil)
    }

    @Test func otherTextSizesAreNeverLimited() {
        for viewport in [0.0, 21, 60, 600] {
            #expect(CompanionTranscriptEnd.heightLimit(fullHeight: 63, viewport: viewport, isAccessibilitySize: false) == nil)
        }
    }

    @Test func coveredViewportStillKeepsAScrollTarget() {
        #expect(CompanionTranscriptEnd.heightLimit(fullHeight: full, viewport: 0, isAccessibilitySize: true) == 1)
        #expect(CompanionTranscriptEnd.heightLimit(fullHeight: full, viewport: -12, isAccessibilitySize: true) == 1)
    }
}
