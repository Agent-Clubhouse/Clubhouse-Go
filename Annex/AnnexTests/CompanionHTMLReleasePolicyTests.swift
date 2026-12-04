#if !DEBUG
import XCTest
@testable import ClubhouseGo

@MainActor final class CompanionHTMLReleasePolicyTests: XCTestCase {
    func testReleaseHasNoDebugPrerequisiteOrRemoteOverride() throws {
        XCTAssertFalse(ProcessInfo.processInfo.arguments.contains("--companion-preview"))
        XCTAssertFalse(ProcessInfo.processInfo.arguments.contains("--companion-preview-html-sandbox"))
        XCTAssertTrue(CompanionHTMLPreviewPolicy.enabled)
        XCTAssertFalse(CompanionHTMLPreviewPolicy.remoteContentEnabled)
        for remote in [false, true] {
            XCTAssertTrue(CompanionHTMLPreviewPolicy.csp(remote: remote).contains("connect-src 'none'"))
            XCTAssertFalse(CompanionHTMLPreviewPolicy.csp(remote: remote).contains("https:"))
        }
    }
}
#endif
