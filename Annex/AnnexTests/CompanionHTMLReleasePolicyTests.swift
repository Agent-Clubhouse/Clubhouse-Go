#if !DEBUG
import XCTest
@testable import ClubhouseGo

@MainActor final class CompanionHTMLReleasePolicyTests: XCTestCase {
    func testReleaseHasNoDebugPrerequisiteOrRemoteOverride() throws {
        XCTAssertFalse(ProcessInfo.processInfo.arguments.contains("--companion-preview"))
        XCTAssertFalse(ProcessInfo.processInfo.arguments.contains("--companion-preview-html-sandbox"))
        XCTAssertTrue(CompanionHTMLPreviewPolicy.enabled)
        XCTAssertTrue(CompanionHTMLPreviewPolicy.csp().contains("connect-src 'none'"))
        XCTAssertFalse(CompanionHTMLPreviewPolicy.csp().contains("https:"))
    }
}
#endif
