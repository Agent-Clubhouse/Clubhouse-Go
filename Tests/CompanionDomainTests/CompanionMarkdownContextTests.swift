import XCTest
@testable import CompanionDomain

final class CompanionMarkdownContextTests: XCTestCase {
    func testRelativeTargetsUseOnlyResolvedDesktopDirectory() {
        let context = CompanionMarkdownFileContext(documentPath: "/project/docs/guide.md")
        XCTAssertEqual(context.resolve("images/my%20chart.png"), "/project/docs/images/my%20chart.png")
        XCTAssertEqual(context.resolve("../overview.md#intro"), "/project/docs/../overview.md#intro")
        for href in ["https://example.invalid/a", "file:///private/a", "javascript:alert(1)", "//host/a", "/root/a", "~/a", "#intro", "?a=1", "x\0y"] {
            XCTAssertNil(context.resolve(href), href)
        }
        XCTAssertNil(CompanionMarkdownFileContext(documentPath: "guide.md").resolve("sibling.md"))
        XCTAssertEqual(CompanionMarkdownFileContext(documentPath: "C:\\repo\\guide.md", windows: true).resolve("images\\a.png"), "C:\\repo\\images\\a.png")
    }
    func testNestedImagesRetainAltAndExplicitScopedResource() {
        let context = CompanionMarkdownFileContext(documentPath: "/project/docs/guide.md")
        let preview = CompanionMarkdownFilePreview(source: "- One ![Nested chart](./chart.png)\n\n> ![Quoted image](../quote.png)\n", context: context)
        XCTAssertTrue(preview.elements.contains(.image(alt: "Nested chart", resource: .desktop("/project/docs/./chart.png"))))
        XCTAssertTrue(preview.elements.contains(.image(alt: "Quoted image", resource: .desktop("/project/docs/../quote.png"))))
        XCTAssertTrue(preview.elements.contains { if case .block(.list) = $0 { true } else { false } })
        XCTAssertTrue(preview.elements.contains { if case .block(.quote) = $0 { true } else { false } })
    }
    func testSiblingLinksRequireContextButScriptsNeverDo() {
        let source = "[Sibling](./other.md) [Hostile](javascript:alert)"
        func links(_ preview: CompanionMarkdownFilePreview) -> [String] {
            preview.elements.flatMap { element -> [String] in
                guard case .block(.paragraph(let text)) = element else { return [] }
                return text.runs.compactMap { $0.link?.absoluteString }
            }
        }
        XCTAssertTrue(links(CompanionMarkdownFilePreview(source: source)).isEmpty)
        XCTAssertEqual(links(CompanionMarkdownFilePreview(source: source, context: .init(documentPath: "/project/guide.md"))), ["./other.md"])
    }
}
