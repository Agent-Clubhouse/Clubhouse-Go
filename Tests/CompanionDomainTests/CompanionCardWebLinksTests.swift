import Foundation
import Testing
@testable import CompanionDomain

@Suite struct CompanionCardWebLinksTests {
    private func render(_ source: String) -> AttributedString {
        CompanionTextLinks.onlyWebLinks(in: CompanionMarkdown.literal(source))
    }

    private func links(in value: AttributedString) -> [String] {
        value.runs.compactMap { $0.link?.absoluteString }
    }

    private func linkRecords(in value: AttributedString) -> [String] {
        var offset = 0
        var records: [String] = []
        for run in value.runs {
            let text = String(value.characters[run.range])
            if let url = run.link {
                records.append("\(offset)+\(text.utf16.count) \(url.absoluteString)")
            }
            offset += text.utf16.count
        }
        return records
    }

    @Test func bareHTTPAndHTTPSLinksKeepExactCharactersAndDestinations() {
        let httpsURL = "https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/1381?check=a--b&copy;=1#section"
        let httpURL = "http://example.com/path_(detail)"
        let source = "Check (\(httpsURL)), and HTTP://EXAMPLE.COM/upper plus \(httpURL)!"
        let rendered = render(source)
        #expect(Array(String(rendered.characters).utf8) == Array(source.utf8))
        #expect(links(in: rendered) == [httpsURL, "HTTP://EXAMPLE.COM/upper", httpURL])
    }

    @Test func explicitMarkdownAndAutolinkWebDestinationsStayLinkedVerbatim() {
        let source = "See [Issue 1381](https://example.com/a--b?x=1#top), <https://example.com/angle>, and [https://visible.invalid](https://actual.invalid/ok)."
        let rendered = render(source)
        #expect(Array(String(rendered.characters).utf8) == Array(source.utf8))
        #expect(links(in: rendered) == [
            "https://example.com/a--b?x=1#top",
            "https://example.com/angle",
            "https://actual.invalid/ok",
        ])
    }

    @Test func nonWebSchemesLocalPathsAndEmptyHostsNeverStayLinked() {
        let source = [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "mailto:hello@example.com",
            "ftp://example.com/file",
            "[local file](./secret.md)",
            "[repo file](Sources/App.swift)",
            "[file scheme](file:///tmp/secret.txt)",
            "[script](javascript:alert(1))",
            "[https://visible.invalid](javascript:alert(1))",
            "[mail](mailto:hello@example.com)",
            "<file:///tmp/angle.txt>",
            "<mailto:angle@example.com>",
            "https://",
            "[empty](https://)",
            "[nohost](https:///path-only)",
            "[queryonly](https://?a=1)",
            "<https://>",
        ].joined(separator: " ")
        let rendered = render(source)
        #expect(Array(String(rendered.characters).utf8) == Array(source.utf8))
        #expect(links(in: rendered).isEmpty)
        // Confirm base literal() still preserves non-web links for chat messages that gate them in OpenURLRelay.
        #expect(!links(in: CompanionMarkdown.literal("[mail](mailto:hello@example.com) [local](./secret.md)")).isEmpty)
    }

    @Test func codeHTMLAndImageSourcesRemainLiteralNonClickableText() {
        let source = "Run `https://inline.invalid` then check https://prose.invalid/ok.\r\n\r\n```sh\r\ncurl https://fenced.invalid\r\n```\r\n\r\n    https://indented.invalid\r\n\r\n<div>https://html.invalid</div>\r\n\r\n![preview](https://img.invalid)"
        let rendered = render(source)
        #expect(Array(String(rendered.characters).utf8) == Array(source.utf8))
        #expect(links(in: rendered) == ["https://prose.invalid/ok"])
        #expect(linkRecords(in: rendered) == ["40+24 https://prose.invalid/ok"])
    }

    @Test func questionPromptAndApprovalSummaryUseWebLinksWithoutAlteringOptionsOrDetail() {
        let promptURL = "https://example.com/question?step=1"
        let summaryURL = "https://example.com/run/42"
        let question = CompanionQuestion(
            id: "q-1",
            prompts: [
                .init(
                    id: "p-1",
                    text: "Review \(promptURL) or `https://code.invalid` before choosing.",
                    options: [.init(id: "opt-1", label: "Open https://option.invalid", detail: "See https://detail.invalid")],
                    allowsMultiple: false,
                    allowsFreeText: true
                )
            ]
        )
        let approval = CompanionApproval(
            id: "a-1",
            toolName: "Bash",
            summary: "Fetch \(summaryURL) and avoid [file](file:///etc/passwd).",
            detail: "curl https://detail-command.invalid"
        )

        let renderedPrompt = render(question.prompts[0].text)
        #expect(Array(String(renderedPrompt.characters).utf8) == Array(question.prompts[0].text.utf8))
        #expect(links(in: renderedPrompt) == [promptURL])

        let summary = approval.displaySummary ?? ""
        let renderedSummary = render(summary)
        #expect(Array(String(renderedSummary.characters).utf8) == Array(summary.utf8))
        #expect(links(in: renderedSummary) == [summaryURL])
        #expect(approval.detail == "curl https://detail-command.invalid")
        #expect(question.prompts[0].options[0].label == "Open https://option.invalid")
        #expect(question.prompts[0].options[0].detail == "See https://detail.invalid")
    }

    @Test func nfcAndNfdWebURLsPreserveDistinctRawBytesAndTargets() {
        let nfc = "https://example.test/caf\u{00E9}"
        let nfd = "https://example.test/cafe\u{0301}"
        let renderedNFC = render("Open \(nfc)")
        let renderedNFD = render("Open \(nfd)")
        #expect(Array(String(renderedNFC.characters).utf8) == Array("Open \(nfc)".utf8))
        #expect(Array(String(renderedNFD.characters).utf8) == Array("Open \(nfd)".utf8))
        #expect(links(in: renderedNFC) != links(in: renderedNFD))
    }

    @Test func strippingNonWebLinksDoesNotMutateCachedLiteralString() {
        let source = "[mail](mailto:hello@example.com) and https://example.com/ok"
        let cachedBefore = CompanionMarkdown.literal(source)
        let filtered = CompanionTextLinks.onlyWebLinks(in: cachedBefore)
        let cachedAfter = CompanionMarkdown.literal(source)
        #expect(links(in: filtered) == ["https://example.com/ok"])
        #expect(links(in: cachedBefore) == ["mailto:hello@example.com", "https://example.com/ok"])
        #expect(links(in: cachedAfter) == ["mailto:hello@example.com", "https://example.com/ok"])
    }
}
