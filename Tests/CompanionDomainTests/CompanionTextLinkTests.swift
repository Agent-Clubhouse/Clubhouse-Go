import Foundation
import Testing
@testable import CompanionDomain

@Suite struct CompanionTextLinkTests {
    private func paragraph(_ source: String) throws -> AttributedString {
        let blocks = CompanionMarkdown.parse(source).blocks
        guard case .paragraph(let value) = blocks.first else { throw MissingParagraph() }
        return value
    }
    private struct MissingParagraph: Error {}
    private func urls(_ text: AttributedString) -> [String] {
        text.runs.compactMap { $0.link?.absoluteString }
    }

    @Test func bareDestinationKeepsDoubleHyphensQueryAndFragmentBesideSmartProse() throws {
        let url = "https://github.com/Agent-Clubhouse/Clubhouse-Go/actions/runs/123?check=a--b&mode=one#job-45"
        let text = try paragraph("\"Ready\" -- open \(url). Then done.")
        #expect(urls(text) == [url])
        #expect(String(text.characters) == "“Ready” – open \(url). Then done.")
        let entity = "https://example.com/?value=&copy;&other=2"
        #expect(urls(try paragraph(entity)) == [entity])
    }

    @Test func sentencePunctuationAndBalancedURLParentheses() throws {
        let url = "https://example.com/path_(detail)?a=1&b=2#fragment"
        let source = "Read (\(url)), then https://example.com/second."
        #expect(urls(try paragraph(source)) == [url, "https://example.com/second"])
        let literal = CompanionMarkdown.literal(source)
        #expect(String(literal.characters) == source)
        #expect(urls(literal) == [url, "https://example.com/second"])
    }

    @Test func existingLabeledDestinationWinsOverURLLookingLabel() throws {
        let source = "[https://visible.invalid](https://actual.invalid/a--b?x=1#part)"
        #expect(urls(try paragraph(source)) == ["https://actual.invalid/a--b?x=1#part"])
        let literal = CompanionMarkdown.literal(source)
        #expect(String(literal.characters) == source)
        #expect(urls(literal) == ["https://actual.invalid/a--b?x=1#part"])
    }

    @Test func literalMessagesKeepUTF8CRLFMarkdownAndCode() {
        let url = "https://example.com/a--b?q=%F0%9F%9A%80#section"
        let source = "👩🏽‍💻 Café **as typed**\r\n\(url).\r\n`https://inline.invalid`\r\n\r\n```text\r\nhttps://fenced.invalid\r\n```\r\n\r\n    https://indented.invalid\r\n"
        let value = CompanionMarkdown.literal(source)
        #expect(Array(String(value.characters).utf8) == Array(source.utf8))
        #expect(urls(value) == [url])
        #expect(CompanionMarkdown.literal(source) == value)
    }

    @Test func codeAndHTMLAreNeverAutoLinked() throws {
        let source = "`https://inline.invalid` and https://prose.invalid\n\n```\nhttps://fenced.invalid\n```\n\n<div>https://html.invalid</div>"
        #expect(urls(try paragraph(source)) == ["https://prose.invalid"])
        #expect(try paragraph(source).runs.contains { $0.inlinePresentationIntent == .code && $0.link == nil })
        let blocks = CompanionMarkdown.parse(source).blocks
        #expect(blocks[1] == .code(language: nil, code: "https://fenced.invalid"))
        #expect(blocks[2] == .plain("<div>https://html.invalid</div>"))
        #expect(urls(CompanionMarkdown.literal(source)) == ["https://prose.invalid"])
    }

    @Test func formattedBareURLsKeepTheirWholeDestination() throws {
        #expect(urls(try paragraph("**https://example.com/a--b?q=1#f**")) == ["https://example.com/a--b?q=1#f"])
        #expect(urls(try paragraph("https://example.com/a*b*c?x=1#f")) == ["https://example.com/a*b*c?x=1#f"])
    }

    @Test func compactTableDelimitersAreNotPartOfBareDestinations() {
        let source = "|Run|URL|\n|---|---|\n|one|https://example.com/job--42?x=1#step|"
        guard case .table(let table) = CompanionMarkdown.parse(source).blocks.first else { Issue.record("Missing table"); return }
        #expect(table.rows.first?.count == 2)
        #expect(urls(table.rows[0][1]) == ["https://example.com/job--42?x=1#step"])
    }

    @Test func underscoreEmphasisKeepsDestinationsAndStyleWithoutChangingLiteralText() throws {
        let url = "https://example.com/a--b?q=1#f"
        for (source, style) in [("_\(url)_", InlinePresentationIntent.emphasized), ("__\(url)__", .stronglyEmphasized)] {
            let rich = try paragraph(source)
            #expect(urls(rich) == [url])
            #expect(String(rich.characters) == url)
            #expect(rich.runs.contains { $0.link?.absoluteString == url && $0.inlinePresentationIntent == style })
            let literal = CompanionMarkdown.literal(source)
            #expect(Array(String(literal.characters).utf8) == Array(source.utf8))
            #expect(urls(literal) == [url])
        }
    }

    @Test func underscoreInsideAWordDoesNotStartALink() throws {
        for source in ["prefix_https://example.com/a", "prefix__https://example.com/a__suffix"] {
            #expect(urls(try paragraph(source)).isEmpty)
            let literal = CompanionMarkdown.literal(source)
            #expect(String(literal.characters) == source)
            #expect(urls(literal).isEmpty)
        }
    }

    @Test func trimmingMarkupCannotLeaveAnEmptyHost() throws {
        let source = "**https://**"
        #expect(urls(try paragraph(source)).isEmpty)
        #expect(urls(CompanionMarkdown.literal(source)).isEmpty)
        #expect(String(CompanionMarkdown.literal(source).characters) == source)
    }

    @Test func markdownFileKeepsItsExistingSchemeAndLocalLinkPolicy() {
        let source = "https://example.com/a--b?x=1#f [mail](mailto:hello@example.com) [local](./secret.md) [bad](javascript:alert)"
        let preview = CompanionMarkdownFilePreview(source: source)
        guard case .block(.paragraph(let value)) = preview.elements.first else { Issue.record("Missing paragraph"); return }
        #expect(urls(value) == ["https://example.com/a--b?x=1#f", "mailto:hello@example.com"])
        #expect(preview.source == source)
    }

    /// Compare the UTF-8 text plus the UTF-16 ranges used for each tap target in both
    /// literal (sent/relayed) and rich (received) messages, including block boundaries.
    private func linkRecords(_ value: AttributedString) -> [String] {
        var offset = 0
        var records = [String(value.characters)]
        for run in value.runs {
            let length = String(value.characters[run.range]).utf16.count
            if let url = run.link { records.append("\(offset)+\(length) \(url.absoluteString)") }
            offset += length
        }
        return records
    }

    private func renderRecords(_ source: String) -> [[String]] {
        let literal = linkRecords(CompanionTextLinks.literal(source))
        return [literal] + CompanionMarkdown.parse(source).blocks.map { block -> [String] in
            switch block {
            case .paragraph(let value): return linkRecords(value)
            case .code(_, let text): return [text]
            case .plain(let text): return [text]
            default: return ["unexpected block"]
            }
        }
    }

    // Expected text, ranges and destinations captured from the original renderer.
    @Test func literalAndRichTapRangesMatchTheOriginalRenderer() {
        func check(_ source: String, literal: [String], rich: [[String]]) {
            let actual = renderRecords(source)
            let expected = [[source] + literal] + rich
            #expect(actual == expected)
            // Swift String equality treats canonically equivalent forms as identical.
            let bytes = actual.flatMap { $0 }.map { Array($0.utf8) }
            #expect(bytes == expected.flatMap { $0 }.map { Array($0.utf8) })
        }
        check("👩🏽‍💻 e\u{301} _https://example.com/one_ and **https://example.com/two**.",
              literal: ["12+23 https://example.com/one", "43+23 https://example.com/two"],
              rich: [["👩🏽‍💻 e\u{301} https://example.com/one and https://example.com/two.", "11+23 https://example.com/one", "39+23 https://example.com/two"]])
        check("Go (https://example.com/a_(b)), ‘https://example.com/next’!",
              literal: ["4+25 https://example.com/a_(b)", "33+24 https://example.com/next"],
              rich: [["Go (https://example.com/a_(b)), ‘https://example.com/next’!", "4+25 https://example.com/a_(b)", "33+24 https://example.com/next"]])
        check("[https://visible.invalid](https://example.com/real) <https://example.com/angle>",
              literal: ["0+51 https://example.com/real", "52+27 https://example.com/angle"],
              rich: [["https://visible.invalid https://example.com/angle", "0+23 https://example.com/real", "24+25 https://example.com/angle"]])
        check("`https://inline.invalid` then https://example.com/run--1?q=1&mode=2#ok.",
              literal: ["30+40 https://example.com/run--1?q=1&mode=2#ok"],
              rich: [["https://inline.invalid then https://example.com/run--1?q=1&mode=2#ok.", "28+40 https://example.com/run--1?q=1&mode=2#ok"]])
        check("Before.\r\n\r\n```text\r\nhttps://code.invalid\r\n```\r\n\r\nAfter https://example.com/x!",
              literal: ["55+21 https://example.com/x"],
              rich: [["Before."], ["https://code.invalid"], ["After https://example.com/x!", "6+21 https://example.com/x"]])
        check("<div>https://html.invalid</div>\n\n<span title=\"https://attr.invalid\">text</span> https://example.com/",
              literal: ["80+20 https://example.com/"],
              rich: [["<div>https://html.invalid</div>"], ["<span title=\"https://attr.invalid\">text</span> https://example.com/", "47+20 https://example.com/"]])
        check("![image](https://img.invalid) word_https://no.invalid __https://example.com/ok__",
              literal: ["56+22 https://example.com/ok"],
              rich: [["image word_https://no.invalid https://example.com/ok", "30+22 https://example.com/ok"]])
        check("~~https://example.com/old~~ then **outer _https://example.com/nested_ text**",
              literal: ["2+23 https://example.com/old", "42+26 https://example.com/nested"],
              rich: [["https://example.com/old then outer https://example.com/nested text", "0+23 https://example.com/old", "35+26 https://example.com/nested"]])
        check("Repeated https://example.com/ok `https://example.com/ok` https://example.com/ok.",
              literal: ["9+22 https://example.com/ok", "57+22 https://example.com/ok"],
              rich: [["Repeated https://example.com/ok https://example.com/ok https://example.com/ok.", "9+22 https://example.com/ok", "55+22 https://example.com/ok"]])
        check("Mail [inbox](mailto:hello@example.com) [file](./local.md) and no web address.",
              literal: ["5+33 mailto:hello@example.com", "39+18 ./local.md"],
              rich: [["Mail inbox file and no web address.", "5+5 mailto:hello@example.com", "11+4 ./local.md"]])
        check("HTTP is prose. https://example.com/a*b*c?q=1#f and https://example.com/?a=&copy;&b=2.",
              literal: ["15+31 https://example.com/a*b*c?q=1#f", "51+33 https://example.com/?a=&copy;&b=2"],
              rich: [["HTTP is prose. https://example.com/a*b*c?q=1#f and https://example.com/?a=&copy;&b=2.", "15+31 https://example.com/a*b*c?q=1#f", "51+33 https://example.com/?a=&copy;&b=2"]])
        check("Visit [one][ref] and https://example.com/two.\n\n[ref]: https://example.com/one",
              literal: ["6+10 https://example.com/one", "21+23 https://example.com/two", "54+23 https://example.com/one"],
              rich: [["Visit one and https://example.com/two.", "6+3 https://example.com/one", "14+23 https://example.com/two"]])
    }

    @Test func labeledAndCodeLinksConsumeOnlyOneParse() throws {
        let line = "[Build](https://example.com/run) and `https://example.com/trace`\n\n"
        let source = String(repeating: line, count: 12)
        let meter = CompanionStreamByteMeter()
        let document = CompanionStreamWork.$record.withValue({ meter.record($0) }) {
            CompanionMarkdown.parse(source)
        }
        #expect(document.blocks.count == 12)
        for block in document.blocks {
            guard case .paragraph(let text) = block else { throw MissingParagraph() }
            #expect(urls(text) == ["https://example.com/run"])
            #expect(String(text.characters) == "Build and https://example.com/trace")
        }
        #expect(meter.total == source.utf8.count)

        guard ProcessInfo.processInfo.environment["CLUBHOUSE_PROFILE_LINKS"] == "1" else { return }
        let mixed = line + "**Report** https://example.com/a--b?q=1&mode=two.\n\n"
        for (name, row) in [("labeled", line), ("mixed", mixed), ("plain", "Ordinary text.\n\n")] {
            let input = String(repeating: row, count: 512)
            for _ in 0..<5 {
                let work = CompanionStreamByteMeter()
                let start = ContinuousClock.now
                let result = CompanionStreamWork.$record.withValue({ work.record($0) }) {
                    CompanionMarkdown.parse(input)
                }
                let elapsed = start.duration(to: .now)
                print("LINK_PASS kind=\(name) bytes=\(input.utf8.count) parsed=\(work.total) elapsed=\(elapsed)")
                #expect(result.blocks.count == (name == "mixed" ? 1024 : 512))
            }
        }
    }

    @Test func ordinaryNoLinkMessagesKeepTheirExistingPaths() throws {
        let source = "Ordinary message -- \"no links\".\nSecond line."
        #expect(urls(try paragraph(source)).isEmpty)
        #expect(String(CompanionMarkdown.literal(source).characters) == source)
        #expect(urls(CompanionMarkdown.literal(source)).isEmpty)
        #expect(String(try paragraph(source).characters) == "Ordinary message – “no links”.\nSecond line.")
    }
}
