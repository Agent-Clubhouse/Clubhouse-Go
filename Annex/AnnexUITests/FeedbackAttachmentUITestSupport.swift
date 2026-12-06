import XCTest

extension ReliableUITestCase {
    /// Build rows on both sides of an absent attachment before querying the lazy form.
    /// An editable capture is a button; a left-out capture is an image. Neither may escape an absence check.
    @MainActor func materializeFeedbackAttachmentRegion(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let forms = app.collectionViews
        guard forms.firstMatch.waitForExistence(timeout: 5) else {
            XCTFail("Feedback form must be present", file: file, line: line)
            return
        }
        let form = forms.element(boundBy: forms.count - 1)
        let add = app.buttons["Add screenshot"], meaning = app.buttons["What this means"]
        for _ in 0..<12 {
            if add.exists && meaning.exists { break }
            let start = form.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -80)))
        }
        XCTAssertTrue(add.exists && meaning.exists, "Build both rows surrounding the attachment before asserting absence", file: file, line: line)
    }
}
