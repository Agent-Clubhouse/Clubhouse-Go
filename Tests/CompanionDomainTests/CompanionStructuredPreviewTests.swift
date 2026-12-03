import XCTest
@testable import CompanionDomain

final class CompanionStructuredPreviewTests: XCTestCase {
    func testCSVQuotesUnicodeCRLFAndMultilineCells() throws {
        let source = "name,note,empty\r\nCafé,\"line 1\r\nline 2, \"\"quoted\"\"\",\r\n"
        let preview = try CompanionCSVPreview(source)
        XCTAssertEqual(preview.rows, [["name", "note", "empty"], ["Café", "line 1\r\nline 2, \"quoted\"", ""]])
        XCTAssertFalse(preview.limited)
        XCTAssertEqual(try CompanionCSVPreview("=SUM(A1),+cmd,-1,@value").rows[0], ["=SUM(A1)", "+cmd", "-1", "@value"])
    }
    func testCSVRejectsMalformedQuotesAndLimitsDimensions() throws {
        for source in ["\"unterminated", "a\"b", "\"a\"junk,b"] { XCTAssertThrowsError(try CompanionCSVPreview(source)) }
        XCTAssertThrowsError(try CompanionCSVPreview(Array(repeating: "x", count: 129).joined(separator: ",")))
        let preview = try CompanionCSVPreview(Array(repeating: "a,b\n", count: 1002).joined())
        XCTAssertEqual(preview.rows.count, 1000)
        XCTAssertTrue(preview.limited)
        XCTAssertEqual(try CompanionCSVPreview("").rows, [])
        XCTAssertEqual(try CompanionCSVPreview("a,").rows, [["a", ""]])
    }
    func testJSONCollapsibleTreeAndPrettyTextKeepTypes() throws {
        let preview = try CompanionJSONPreview("{\"nested\":[true,false,null,1,\"é\\n\"],\"a\":{}}")
        XCTAssertEqual(preview.root.children?.count, 2)
        let nested = try XCTUnwrap(preview.root.children?.last?.children)
        XCTAssertEqual(nested.map(\.label), ["[0]: true", "[1]: false", "[2]: null", "[3]: 1", "[4]: \"é\\n\""])
        XCTAssertTrue(preview.pretty.contains("\n"))
        XCTAssertNoThrow(try CompanionJSONPreview(preview.pretty))
        XCTAssertEqual(try CompanionJSONPreview("true").root.label, "true")
    }
    func testJSONRejectsPartialMalformedDeepAndHugeTrees() {
        for source in ["{", "[1,]", "NaN", String(repeating: "[", count: 65) + "0" + String(repeating: "]", count: 65),
                       "[" + Array(repeating: "0", count: 10_001).joined(separator: ",") + "]"] {
            XCTAssertThrowsError(try CompanionJSONPreview(source))
        }
        XCTAssertNoThrow(try CompanionJSONPreview("\"[[[[[\\\"\""))
    }
    func testParserLimitsAndCancellation() {
        let oversized = String(repeating: "a", count: 512 * 1024 + 1)
        XCTAssertThrowsError(try CompanionCSVPreview(oversized))
        XCTAssertThrowsError(try CompanionJSONPreview(oversized))
        XCTAssertThrowsError(try CompanionSyntaxPreview.tokens(oversized))
        XCTAssertThrowsError(try CompanionCSVPreview("a,b", checkCancellation: { throw CancellationError() }))
        XCTAssertThrowsError(try CompanionJSONPreview("{}", checkCancellation: { throw CancellationError() }))
        XCTAssertThrowsError(try CompanionSyntaxPreview.tokens("let a = 1", checkCancellation: { throw CancellationError() }))
    }
    func testSyntaxRangesSelectOriginalUTF16WithoutRewriting() throws {
        let source = "// Café 🚀\r\nlet value = \"tab\\t\" + 42\r\n"
        let tokens = try CompanionSyntaxPreview.tokens(source)
        let values = tokens.map { (source as NSString).substring(with: $0.range) }
        XCTAssertEqual(values, ["// Café 🚀", "let", "\"tab\\t\"", "42"])
    }
}
