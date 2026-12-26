import Foundation
import Testing
@testable import CompanionDomain

@Suite struct CompanionStructuredFileViewerTests {
    // MARK: - CSV / TSV Delimiter & Parsing

    @Test func testCSVAndTSVDelimiterDispatch() {
        #expect(CompanionCSVPreview.delimiter(forExtension: "csv") == .comma)
        #expect(CompanionCSVPreview.delimiter(forExtension: "CSV") == .comma)
        #expect(CompanionCSVPreview.delimiter(forExtension: "tsv") == .tab)
        #expect(CompanionCSVPreview.delimiter(forExtension: "TSV") == .tab)
        #expect(CompanionCSVPreview.delimiter(forExtension: "txt") == nil)
        #expect(CompanionCSVPreview.delimiter(forExtension: "json") == nil)
        #expect(CompanionCSVPreview.delimiter(forExtension: "") == nil)
    }

    @Test func testTSVParsesQuotedTabsCommasCRLFAndMultilineCells() throws {
        let source = "name\tnote\tempty\r\nCafé, Inc.\t\"line 1\r\nline 2\t\"\"quoted\"\"\"\t\r\n"
        let preview = try CompanionCSVPreview(source, delimiter: .tab)
        #expect(preview.delimiter == .tab)
        #expect(preview.rows == [
            ["name", "note", "empty"],
            ["Café, Inc.", "line 1\r\nline 2\t\"quoted\"", ""]
        ])
        #expect(!preview.limited)
    }

    @Test func testTSVPreservesLiteralFormulasTrailingTabsAndLimits() throws {
        let formulas = try CompanionCSVPreview("=SUM(A1)\t+cmd\t-1\t@value", delimiter: .tab)
        #expect(formulas.rows == [["=SUM(A1)", "+cmd", "-1", "@value"]])
        #expect(try CompanionCSVPreview("", delimiter: .tab).rows == [])
        #expect(try CompanionCSVPreview("a\t", delimiter: .tab).rows == [["a", ""]])

        for malformed in ["\"unterminated", "a\"b", "\"a\"junk\tb"] {
            do {
                _ = try CompanionCSVPreview(malformed, delimiter: .tab)
                Issue.record("Expected malformed TSV error for \(malformed)")
            } catch CompanionStructuredPreviewError.malformed(let format) {
                #expect(format == "TSV")
            }
        }

        let tooWide = Array(repeating: "x", count: 129).joined(separator: "\t")
        #expect(throws: CompanionStructuredPreviewError.self) {
            try CompanionCSVPreview(tooWide, delimiter: .tab)
        }

        let manyRows = Array(repeating: "a\tb\n", count: 1002).joined()
        let bounded = try CompanionCSVPreview(manyRows, delimiter: .tab)
        #expect(bounded.rows.count == 1000)
        #expect(bounded.limited)
    }

    // MARK: - Expanded Extensions

    @Test func testExpandedSyntaxExtensionsIncludeNewFormats() {
        let required: Set<String> = [
            "tsv", "diff", "patch", "xml", "plist", "ini", "env",
            "graphql", "proto", "log", "scss", "html", "htm", "vue",
            "svelte", "makefile", "dockerfile"
        ]
        #expect(required.isSubset(of: CompanionSyntaxPreview.extensions))
        #expect(CompanionSyntaxPreview.isDiffExtension("diff"))
        #expect(CompanionSyntaxPreview.isDiffExtension("PATCH"))
        #expect(!CompanionSyntaxPreview.isDiffExtension("swift"))
    }

    // MARK: - Diff & Patch Tokenization

    @Test func testDiffTokenizesMetaHunksAdditionsDeletionsAndEdgeCases() throws {
        let diff = [
            "diff --git a/App.swift b/App.swift",
            "index 1111111..2222222 100644",
            "--- a/App.swift",
            "+++ b/App.swift",
            "@@ -1,5 +1,6 @@ struct App {",
            " context line",
            "-let old = \"Café 🚀\"",
            "+let new = \"Café 🚀\"",
            "----",
            "++++",
            "+",
            "-",
            "",
            "\\ No newline at end of file"
        ].joined(separator: "\r\n")

        for ext in ["diff", "patch", "DIFF"] {
            let tokens = try CompanionSyntaxPreview.tokens(diff, fileExtension: ext)
            let ns = diff as NSString
            let extracted = tokens.map { ($0.kind, ns.substring(with: $0.range)) }
            #expect(extracted.count == 11)
            #expect(extracted[0].0 == .diffMeta && extracted[0].1 == "diff --git a/App.swift b/App.swift")
            #expect(extracted[1].0 == .diffMeta && extracted[1].1 == "index 1111111..2222222 100644")
            #expect(extracted[2].0 == .diffMeta && extracted[2].1 == "--- a/App.swift")
            #expect(extracted[3].0 == .diffMeta && extracted[3].1 == "+++ b/App.swift")
            #expect(extracted[4].0 == .diffHunk && extracted[4].1 == "@@ -1,5 +1,6 @@ struct App {")
            #expect(extracted[5].0 == .diffDeletion && extracted[5].1 == "-let old = \"Café 🚀\"")
            #expect(extracted[6].0 == .diffAddition && extracted[6].1 == "+let new = \"Café 🚀\"")
            #expect(extracted[7].0 == .diffDeletion && extracted[7].1 == "----")
            #expect(extracted[8].0 == .diffAddition && extracted[8].1 == "++++")
            #expect(extracted[9].0 == .diffAddition && extracted[9].1 == "+")
            #expect(extracted[10].0 == .diffDeletion && extracted[10].1 == "-")
        }
    }

    @Test func testDiffTokenizationHandlesTabDelimitedHeadersAndLimits() throws {
        let tabbedHeader = "---\told.txt\n+++\tnew.txt\n@@ -1 +1 @@\n-old\n+new\n"
        let tokens = try CompanionSyntaxPreview.tokens(tabbedHeader, fileExtension: "patch")
        #expect(tokens.map(\.kind) == [.diffMeta, .diffMeta, .diffHunk, .diffDeletion, .diffAddition])

        // 512 KiB limit
        let oversized = String(repeating: "+a\n", count: (512 * 1024) / 3 + 1)
        #expect(throws: CompanionStructuredPreviewError.self) {
            try CompanionSyntaxPreview.tokens(oversized, fileExtension: "diff")
        }

        // 12,000 token cap
        let manyLines = String(repeating: "+x\n", count: 15_000)
        let capped = try CompanionSyntaxPreview.tokens(manyLines, fileExtension: "diff")
        #expect(capped.count == 12_000)
        #expect(capped.allSatisfy { $0.kind == .diffAddition })

        // Zero deadline falls back to empty tokens without error
        #expect(try CompanionSyntaxPreview.tokens("+added\n-removed", fileExtension: "diff", maximumDuration: .zero).isEmpty)

        // Cancellation is propagated
        #expect(throws: CancellationError.self) {
            try CompanionSyntaxPreview.tokens("+added\n-removed", fileExtension: "diff", checkCancellation: { throw CancellationError() })
        }
    }

    @Test func testJSONPrettyPrintTokenizesWithStandardSyntaxHighlighter() throws {
        let preview = try CompanionJSONPreview("{\"enabled\":true,\"count\":42,\"name\":\"Café\"}")
        let tokens = try CompanionSyntaxPreview.tokens(preview.pretty, fileExtension: "json")
        let ns = preview.pretty as NSString
        let kindsByValue = Dictionary(uniqueKeysWithValues: tokens.map { (ns.substring(with: $0.range), $0.kind) })
        #expect(kindsByValue["\"name\""] == .string)
        #expect(kindsByValue["\"Café\""] == .string)
        #expect(kindsByValue["true"] == .keyword)
        #expect(kindsByValue["42"] == .number)
    }

    // MARK: - JSON Node Count

    @Test func testJSONNodeCountTracksExactNodesBuilt() throws {
        #expect(try CompanionJSONPreview("true").nodeCount == 1)
        #expect(try CompanionJSONPreview("{}").nodeCount == 1)
        #expect(try CompanionJSONPreview("[1,2,3]").nodeCount == 4)
        #expect(try CompanionJSONPreview("{\"a\":{\"b\":[1,2]},\"c\":null}").nodeCount == 6)

        let largeArray = "[" + Array(repeating: "0", count: 500).joined(separator: ",") + "]"
        let large = try CompanionJSONPreview(largeArray)
        #expect(large.nodeCount == 501)
        #expect(large.nodeCount > CompanionJSONPreview.maximumFullExpandNodes)
    }

    // MARK: - Font Scale & Gutter Width

    @Test func testSourceFontScaleSteppingClampingAndLabels() {
        #expect(CompanionSourceFontScale.defaultScale == 1.0)
        #expect(CompanionSourceFontScale.minimumScale == 0.75)
        #expect(CompanionSourceFontScale.maximumScale == 1.75)
        #expect(CompanionSourceFontScale.step == 0.125)

        var scale = CompanionSourceFontScale.defaultScale
        #expect(CompanionSourceFontScale.percentLabel(for: scale) == "100%")
        #expect(CompanionSourceFontScale.canZoomIn(from: scale))
        #expect(CompanionSourceFontScale.canZoomOut(from: scale))

        // Step down to minimum
        scale = CompanionSourceFontScale.zoomOut(from: scale)
        #expect(scale == 0.875)
        #expect(CompanionSourceFontScale.percentLabel(for: scale) == "88%")
        scale = CompanionSourceFontScale.zoomOut(from: scale)
        #expect(scale == 0.75)
        #expect(CompanionSourceFontScale.percentLabel(for: scale) == "75%")
        #expect(!CompanionSourceFontScale.canZoomOut(from: scale))
        #expect(CompanionSourceFontScale.zoomOut(from: scale) == 0.75)

        // Step up to maximum
        scale = CompanionSourceFontScale.defaultScale
        for _ in 0..<10 {
            scale = CompanionSourceFontScale.zoomIn(from: scale)
        }
        #expect(scale == 1.75)
        #expect(CompanionSourceFontScale.percentLabel(for: scale) == "175%")
        #expect(!CompanionSourceFontScale.canZoomIn(from: scale))
        #expect(CompanionSourceFontScale.zoomIn(from: scale) == 1.75)

        // Clamping out-of-range and non-finite inputs
        #expect(CompanionSourceFontScale.fontSize(base: 16, scale: 1.25) == 20)
        #expect(CompanionSourceFontScale.fontSize(base: 16, scale: 3.0) == 28)
        #expect(CompanionSourceFontScale.fontSize(base: 16, scale: 0.2) == 12)
        #expect(CompanionSourceFontScale.fontSize(base: 16, scale: .nan) == 16)
    }

    @Test func testGutterWidthWidensForManyLinesAndLargerFonts() {
        let smallFile = CompanionSourceFontScale.gutterWidth(lineCount: 50, fontSize: 16)
        let fiveDigitFile = CompanionSourceFontScale.gutterWidth(lineCount: 10_000, fontSize: 16)
        let sixDigitFile = CompanionSourceFontScale.gutterWidth(lineCount: 100_000, fontSize: 16)
        let zoomedFile = CompanionSourceFontScale.gutterWidth(lineCount: 50, fontSize: 28)
        let zoomedLargeFile = CompanionSourceFontScale.gutterWidth(lineCount: 100_000, fontSize: 28)

        #expect(smallFile == 48)
        #expect(fiveDigitFile > smallFile)
        #expect(sixDigitFile > fiveDigitFile)
        #expect(zoomedFile > smallFile)
        #expect(zoomedLargeFile > sixDigitFile)
        #expect(zoomedLargeFile > zoomedFile)
    }
}
