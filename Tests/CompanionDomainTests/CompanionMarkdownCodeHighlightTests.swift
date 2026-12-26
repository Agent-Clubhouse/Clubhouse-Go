import Foundation
import Testing
@testable import CompanionDomain

@Suite(.serialized) struct CompanionMarkdownCodeHighlightTests {
    @Test func extractsExpectedTokenKindsAndExactSubstrings() {
        CompanionMarkdownCodeHighlight.resetCacheForTesting()
        let source = "// Café 🚀\r\nlet value = \"tab\\t\" + 42\r\n"
        let spans = CompanionMarkdownCodeHighlight.spans(for: source, language: "swift", budget: .inline)
        let nsSource = source as NSString
        let tokens = spans.map { ($0.kind, nsSource.substring(with: $0.nsRange)) }
        #expect(tokens.map(\.0) == [.comment, .keyword, .string, .number])
        #expect(tokens.map(\.1) == ["// Café 🚀", "let", "\"tab\\t\"", "42"])
    }

    @Test func preservesExactUTF8BytesForEmojiCombiningMarksAndCRLF() {
        CompanionMarkdownCodeHighlight.resetCacheForTesting()
        let samples = [
            "// 🚀 👨‍👩‍👧‍👦 🇺🇸\r\nlet name = \"e\u{0301} vs é\"\r\nreturn 123.45\r\n",
            "const msg = 'café\\n'; /* block 🚀 comment */\nexport const ok = true;",
            "SELECT 'e\u{0301}', 42 -- note 🇯🇵\r\nFROM items WHERE count = 0;",
            ""
        ]
        for source in samples {
            let spans = CompanionMarkdownCodeHighlight.spans(for: source, language: "typescript", budget: .inline)
            var styledRanges = 0
            let attributed = CompanionMarkdownCodeHighlight.attributedString(for: source, spans: spans) { kind, text in
                styledRanges += 1
                text.foregroundColor = nil
                switch kind {
                case .string: text.inlinePresentationIntent = .emphasized
                case .comment: text.inlinePresentationIntent = .strikethrough
                case .keyword: text.inlinePresentationIntent = .stronglyEmphasized
                case .number: text.inlinePresentationIntent = .code
                case .diffAddition, .diffDeletion, .diffHunk, .diffMeta: Issue.record("Unexpected diff token kind: \(kind)")
                }
            }
            #expect(Array(String(attributed.characters).utf8) == Array(source.utf8))
            if !source.isEmpty {
                #expect(styledRanges == spans.count)
                #expect(styledRanges > 0)
            }
        }
    }

    @Test func validSpansRejectMalformedOverlappingAndSurrogateSplittingRanges() {
        let source = "a🚀b let x = 1"
        let utf16Count = source.utf16.count
        let tokens: [CompanionSyntaxPreview.Token] = [
            // Valid keyword "let" after "a" (1) + "🚀" (2) + "b" (1) + " " (1) = UTF-16 offset 5
            .init(range: NSRange(location: 5, length: 3), kind: .keyword),
            // Split high surrogate inside 🚀 (UTF-16 indices 1..<2)
            .init(range: NSRange(location: 1, length: 1), kind: .string),
            // Split low surrogate inside 🚀 (UTF-16 indices 2..<3)
            .init(range: NSRange(location: 2, length: 1), kind: .string),
            // Overlapping "let"
            .init(range: NSRange(location: 6, length: 2), kind: .comment),
            // Negative location
            .init(range: NSRange(location: -1, length: 2), kind: .number),
            // Zero length
            .init(range: NSRange(location: 0, length: 0), kind: .number),
            // Out of bounds
            .init(range: NSRange(location: utf16Count - 1, length: 5), kind: .number),
            // Valid trailing number "1"
            .init(range: NSRange(location: utf16Count - 1, length: 1), kind: .number)
        ]
        let valid = CompanionMarkdownCodeHighlight.validSpans(from: tokens, in: source)
        let nsSource = source as NSString
        #expect(valid.map { nsSource.substring(with: $0.nsRange) } == ["let", "1"])
        #expect(valid.map(\.kind) == [.keyword, .number])

        let attributed = CompanionMarkdownCodeHighlight.attributedString(for: source, spans: valid) { _, _ in }
        #expect(Array(String(attributed.characters).utf8) == Array(source.utf8))
    }

    @Test func cachesSpansPerBudgetAndDistinguishesCanonicallyEqualNFCAndNFD() throws {
        CompanionMarkdownCodeHighlight.resetCacheForTesting()
        let nfc = "let s = \"é\" + 1"
        let nfd = "let s = \"e\u{0301}\" + 1"
        #expect(nfc == nfd)
        #expect(nfc.utf16.count != nfd.utf16.count)

        #expect(CompanionMarkdownCodeHighlight.cachedSpans(for: nfc, language: "swift", budget: .inline) == nil)
        let nfcInline = CompanionMarkdownCodeHighlight.spans(for: nfc, language: "swift", budget: .inline)
        #expect(CompanionMarkdownCodeHighlight.cachedSpans(for: nfc, language: "swift", budget: .inline) == nfcInline)
        #expect(CompanionMarkdownCodeHighlight.cachedSpans(for: nfc, language: "swift", budget: .fullScreen) == nil)

        // NFD must not hit NFC's cache entry because UTF-16 token ranges differ.
        #expect(CompanionMarkdownCodeHighlight.cachedSpans(for: nfd, language: "swift", budget: .inline) == nil)
        let nfdInline = CompanionMarkdownCodeHighlight.spans(for: nfd, language: "swift", budget: .inline)
        #expect(nfcInline != nfdInline)
        #expect((nfc as NSString).substring(with: try #require(nfcInline.last?.nsRange)) == "1")
        #expect((nfd as NSString).substring(with: try #require(nfdInline.last?.nsRange)) == "1")
        #expect(CompanionMarkdownCodeHighlight.cachedSpans(for: nfd, language: "swift", budget: .inline) == nfdInline)
    }

    @Test func fallsBackGracefullyForOversizedBlocksAndPlainTextLanguages() {
        CompanionMarkdownCodeHighlight.resetCacheForTesting()
        #expect(CompanionMarkdownCodeHighlight.inlineMaximumBytes == 16 * 1024)
        #expect(CompanionMarkdownCodeHighlight.inlineMaximumSpans == 1_000)
        #expect(CompanionMarkdownCodeHighlight.eagerFullScreenBytes == 4 * 1024)

        let justOverInline = "let x = 1\n" + String(repeating: "a", count: CompanionMarkdownCodeHighlight.inlineMaximumBytes)
        #expect(justOverInline.utf8.count > CompanionMarkdownCodeHighlight.inlineMaximumBytes)
        #expect(CompanionMarkdownCodeHighlight.spans(for: justOverInline, language: "swift", budget: .inline).isEmpty)

        // At the exact 16 KiB boundary, inline highlighting remains allowed.
        let prefix = "let x = 1 // "
        let exactInline = prefix + String(repeating: "a", count: CompanionMarkdownCodeHighlight.inlineMaximumBytes - prefix.utf8.count)
        #expect(exactInline.utf8.count == CompanionMarkdownCodeHighlight.inlineMaximumBytes)
        #expect(!CompanionMarkdownCodeHighlight.spans(for: exactInline, language: "swift", budget: .inline).isEmpty)

        let overFullScreen = String(repeating: "a", count: CompanionMarkdownCodeHighlight.fullScreenMaximumBytes + 1)
        #expect(CompanionMarkdownCodeHighlight.spans(for: overFullScreen, language: "swift", budget: .fullScreen).isEmpty)

        for plain in ["text", "TXT", "plain", "plaintext", "diff", "patch", "log", "txt title=out"] {
            #expect(!CompanionMarkdownCodeHighlight.shouldHighlight(language: plain))
            #expect(CompanionMarkdownCodeHighlight.spans(for: "let x = 1", language: plain, budget: .inline).isEmpty)
        }
        for codeLang in [nil, "", "   ", "swift", "typescript", "python", "rust", "json"] {
            #expect(CompanionMarkdownCodeHighlight.shouldHighlight(language: codeLang))
        }
    }

    @Test func inlineCapsExcessiveSpanCountsAndCachesRenderedAttributedString() {
        CompanionMarkdownCodeHighlight.resetCacheForTesting()
        // Within 16 KiB but over 1,000 numeric tokens: inline falls back cleanly to plain text and caches it.
        let denseInline = Array(repeating: "1", count: CompanionMarkdownCodeHighlight.inlineMaximumSpans + 50).joined(separator: " ")
        #expect(denseInline.utf8.count <= CompanionMarkdownCodeHighlight.inlineMaximumBytes)
        #expect(CompanionMarkdownCodeHighlight.spans(for: denseInline, language: "swift", budget: .inline).isEmpty)
        #expect(CompanionMarkdownCodeHighlight.cachedSpans(for: denseInline, language: "swift", budget: .inline) == [])

        // 24,000-byte numeric list (12,000 tokens): inline falls back to plain text; fullScreen caches the built AttributedString.
        let denseFull = Array(repeating: "1", count: 12_000).joined(separator: " ")
        #expect(denseFull.utf8.count == 23_999)
        #expect(CompanionMarkdownCodeHighlight.spans(for: denseFull, language: "swift", budget: .inline).isEmpty)
        let fullSpans = CompanionMarkdownCodeHighlight.spans(for: denseFull, language: "swift", budget: .fullScreen)
        #expect(fullSpans.count == 12_000)

        #if canImport(SwiftUI)
        let inlineCached = CompanionMarkdownCodeHighlight.cachedAttributedString(for: denseInline, language: "swift", budget: .inline)
        #expect(inlineCached.map { Array(String($0.characters).utf8) } == Array(denseInline.utf8))
        #expect(inlineCached?.runs.count == 1)

        let clock = ContinuousClock()
        let start = clock.now
        let fullCached = CompanionMarkdownCodeHighlight.cachedAttributedString(for: denseFull, language: "swift", budget: .fullScreen)
        let elapsed = start.duration(to: clock.now)
        #expect(fullCached.map { Array(String($0.characters).utf8) } == Array(denseFull.utf8))
        #expect(elapsed < .milliseconds(50), "Warm AttributedString cache hit must avoid rebuilding 24k runs")
        #endif
    }

    @Test func htmlZoomBoundsThresholdsAndFormatting() {
        #expect(CompanionHTMLZoom.minimumScale == 1.0)
        #expect(CompanionHTMLZoom.maximumScale == 8.0)

        #expect(CompanionHTMLZoom.clamped(0.2) == 1.0)
        #expect(CompanionHTMLZoom.clamped(1.0) == 1.0)
        #expect(CompanionHTMLZoom.clamped(2.5) == 2.5)
        #expect(CompanionHTMLZoom.clamped(12.0) == 8.0)
        #expect(CompanionHTMLZoom.clamped(.nan) == 1.0)
        #expect(CompanionHTMLZoom.clamped(.infinity) == 1.0)
        #expect(CompanionHTMLZoom.clamped(-.infinity) == 1.0)

        #expect(!CompanionHTMLZoom.shouldShowResetPill(1.0))
        #expect(!CompanionHTMLZoom.shouldShowResetPill(1.049))
        #expect(CompanionHTMLZoom.shouldShowResetPill(1.05))
        #expect(CompanionHTMLZoom.shouldShowResetPill(2.5))
        #expect(CompanionHTMLZoom.shouldShowResetPill(8.0))
        #expect(!CompanionHTMLZoom.shouldShowResetPill(.nan))

        #expect(!CompanionHTMLZoom.shouldDisableInteractiveDismiss(1.0))
        #expect(!CompanionHTMLZoom.shouldDisableInteractiveDismiss(1.01))
        #expect(CompanionHTMLZoom.shouldDisableInteractiveDismiss(1.011))
        #expect(CompanionHTMLZoom.shouldDisableInteractiveDismiss(1.05))
        #expect(CompanionHTMLZoom.shouldDisableInteractiveDismiss(8.0))
        #expect(!CompanionHTMLZoom.shouldDisableInteractiveDismiss(.nan))

        #expect(CompanionHTMLZoom.formattedLabel(1.0) == "1.0×")
        #expect(CompanionHTMLZoom.formattedLabel(2.5) == "2.5×")
        #expect(CompanionHTMLZoom.formattedLabel(8.0) == "8.0×")
        #expect(CompanionHTMLZoom.formattedLabel(20.0) == "8.0×")
        #expect(CompanionHTMLZoom.formattedLabel(0.5) == "1.0×")
        #expect(CompanionHTMLZoom.formattedLabel(.nan) == "1.0×")
    }
}
