import Foundation
import Testing
@testable import CompanionDomain

@Suite struct CompanionStructuredPreviewTests {
    @Test func testCSVQuotesUnicodeCRLFAndMultilineCells() throws {
        let source = "name,note,empty\r\nCafé,\"line 1\r\nline 2, \"\"quoted\"\"\",\r\n"
        let preview = try CompanionCSVPreview(source)
        #expect(preview.rows == [["name", "note", "empty"], ["Café", "line 1\r\nline 2, \"quoted\"", ""]])
        #expect(!(preview.limited))
        #expect(try CompanionCSVPreview("=SUM(A1),+cmd,-1,@value").rows[0] == ["=SUM(A1)", "+cmd", "-1", "@value"])
    }
    @Test func testCSVRejectsMalformedQuotesAndLimitsDimensions() throws {
        for source in ["\"unterminated", "a\"b", "\"a\"junk,b"] { #expect(throws: (any Error).self) { try CompanionCSVPreview(source) } }
        #expect(throws: (any Error).self) { try CompanionCSVPreview(Array(repeating: "x", count: 129).joined(separator: ",")) }
        let preview = try CompanionCSVPreview(Array(repeating: "a,b\n", count: 1002).joined())
        #expect(preview.rows.count == 1000)
        #expect(preview.limited)
        #expect(try CompanionCSVPreview("").rows == [])
        #expect(try CompanionCSVPreview("a,").rows == [["a", ""]])
    }
    @Test func testJSONCollapsibleTreeAndPrettyTextKeepTypes() throws {
        let preview = try CompanionJSONPreview("{\"nested\":[true,false,null,1,\"é\\n\"],\"a\":{}}")
        #expect(preview.root.children?.count == 2)
        let nested = try #require(preview.root.children?.last?.children)
        #expect(nested.map(\.label) == ["[0]: true", "[1]: false", "[2]: null", "[3]: 1", "[4]: \"é\\n\""])
        #expect(preview.pretty.contains("\n"))
        #expect(throws: Never.self) { try CompanionJSONPreview(preview.pretty) }
        #expect(try CompanionJSONPreview("true").root.label == "true")
        #expect(try CompanionJSONPreview("[\",]\",\",}\",\"a\\\",]\",\"backslash\\\\,]\"]").root.children?.count == 4)
    }
    @Test func testJSONRejectsPartialMalformedDeepAndHugeTrees() {
        for source in ["{", "[1,]", "[1, \r\n ]", "{\"a\":1,}", "{\"a\":[1,]}", "NaN", String(repeating: "[", count: 65) + "0" + String(repeating: "]", count: 65),
                       "[" + Array(repeating: "0", count: 10_001).joined(separator: ",") + "]"] {
            #expect(throws: (any Error).self) { try CompanionJSONPreview(source) }
        }
        #expect(throws: Never.self) { try CompanionJSONPreview("\"[[[[[\\\"\"") }
    }
    @Test func testParserLimitsAndCancellation() {
        let oversized = String(repeating: "a", count: 512 * 1024 + 1)
        #expect(throws: (any Error).self) { try CompanionCSVPreview(oversized) }
        #expect(throws: (any Error).self) { try CompanionJSONPreview(oversized) }
        #expect(throws: (any Error).self) { try CompanionSyntaxPreview.tokens(oversized) }
        #expect(throws: (any Error).self) { try CompanionCSVPreview("a,b", checkCancellation: { throw CancellationError() }) }
        #expect(throws: (any Error).self) { try CompanionJSONPreview("{}", checkCancellation: { throw CancellationError() }) }
        #expect(throws: (any Error).self) { try CompanionSyntaxPreview.tokens("let a = 1", checkCancellation: { throw CancellationError() }) }
    }
    @Test func testSyntaxCanCancelAnUnsuccessfulMatchBeforeAnyToken() {
        // Many open comment prefixes, no terminator and no other tokens. A token-only callback cannot cancel this scan.
        let source = String(repeating: "/* ", count: 20_000)
        var checks = 0
        #expect(throws: CancellationError.self) {
            try CompanionSyntaxPreview.tokens(source, checkCancellation: {
                checks += 1
                if checks > 1 { throw CancellationError() }
            })
        }
        #expect(checks > 1)
    }
    @Test func testSyntaxDeadlineFallsBackToPlainTextWithoutAnError() throws {
        #expect(try CompanionSyntaxPreview.tokens("let value = 42", maximumDuration: .zero).isEmpty)
    }
    @Test func testHostile512KiBCommentInputsReturnWithinWallClockBudget() throws {
        let size = 512 * 1024
        let repeated = String(repeating: "/*", count: size / 2)
        // Spaces prevent adjacent prefixes from forming a closing */ token.
        let unterminated = String(String(repeating: "/* ", count: size / 3 + 1).prefix(size))
        for source in [repeated, unterminated] {
            #expect(source.utf8.count == size)
            let clock = ContinuousClock(), started = ContinuousClock.now
            _ = try CompanionSyntaxPreview.tokens(source)
            #expect(clock.now - started < .seconds(6), "Generous hosted-runner ceiling for the 1.5-second deadline")
        }
    }
    @Test func testSyntaxRangesSelectOriginalUTF16WithoutRewriting() throws {
        let source = "// Café 🚀\r\nlet value = \"tab\\t\" + 42\r\n"
        let tokens = try CompanionSyntaxPreview.tokens(source)
        let values = tokens.map { (source as NSString).substring(with: $0.range) }
        #expect(values == ["// Café 🚀", "let", "\"tab\\t\"", "42"])
    }
}
