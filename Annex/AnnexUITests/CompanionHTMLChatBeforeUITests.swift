import XCTest
import CryptoKit

/// Pre-HTML product with only identical sample desktop inputs and this capture test overlaid.
@MainActor final class CompanionHTMLChatBeforeUITests: ReliableUITestCase {
    func testMatchingHTMLSourcesOnSampleDesktop() {
        let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-html-chat"], attempts: 1)
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(river.waitForExistence(timeout: 15)); XCTAssertTrue(scrollTo(river, in: app))
        waitAndTap(river, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
        let files = [
            ("a-cdn-chart.html", "0f03634ced5874587f1ed6ccb9a03d261677a400d610b4231e071c6a9b5311a6"),
            ("b-web-font-image.html", "55c2acf93ad3e276dbfa3bb86efb20a9c0546c6c2700b35290339fc4dc43925b"),
            ("c-inline-report.html", "c295632f70320b1dd4db54421035a30acbce72aaf692a31f5323e29ffc550795"),
            ("d-agent-dashboard.html", "27ff53d73b824dc964e09db538144f8e69ccd461f502dee0546629e7df2fc0fc")
        ]
        for (name, digest) in files {
            let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@", name)).firstMatch
            XCTAssertTrue(chip.waitForExistence(timeout: 10)); XCTAssertTrue(scrollTo(chip, in: app))
            waitAndTap(chip, until: app.navigationBars[name])
            let source = app.textViews["companion-file-source"]
            XCTAssertTrue(source.waitForExistence(timeout: 10))
            let received = source.value as? String ?? ""
            XCTAssertEqual(SHA256.hash(data: Data(received.utf8)).map { String(format: "%02x", $0) }.joined(), digest)
            XCTAssertEqual(app.webViews.count, 0)
            XCTAssertEqual(app.staticTexts["companion-content-origin"].label, "Studio Mac • River")
            let capture = XCTAttachment(screenshot: app.screenshot()); capture.name = "Before sample desktop \(name)"; capture.lifetime = .keepAlways; add(capture)
            app.buttons["companion-preview-done"].tap()
        }
    }
}
