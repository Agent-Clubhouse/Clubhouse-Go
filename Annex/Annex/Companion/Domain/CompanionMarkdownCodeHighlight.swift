import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

/// Pure value span describing a UTF-16 syntax token inside an exact code-block string.
nonisolated struct CompanionCodeHighlightSpan: Equatable, Sendable {
    let location: Int
    let length: Int
    let kind: CompanionSyntaxPreview.Kind

    var nsRange: NSRange { NSRange(location: location, length: length) }
}

/// Bounded, cached syntax highlighting for Markdown fenced code blocks.
/// Never modifies the source text: every emitted `AttributedString` retains the exact source UTF-8 bytes.
nonisolated enum CompanionMarkdownCodeHighlight {
    enum Budget: Sendable, Equatable {
        case inline
        case fullScreen

        var maximumBytes: Int {
            switch self {
            case .inline: CompanionMarkdownCodeHighlight.inlineMaximumBytes
            case .fullScreen: CompanionMarkdownCodeHighlight.fullScreenMaximumBytes
            }
        }

        var maximumDuration: Duration {
            switch self {
            case .inline: CompanionMarkdownCodeHighlight.inlineMaximumDuration
            case .fullScreen: CompanionMarkdownCodeHighlight.fullScreenMaximumDuration
            }
        }

        fileprivate var cachePrefix: String {
            switch self {
            case .inline: "i\u{0}"
            case .fullScreen: "f\u{0}"
            }
        }
    }

    static let inlineMaximumBytes = 16 * 1024
    static let inlineMaximumSpans = 1_000
    static let inlineMaximumDuration: Duration = .milliseconds(25)
    static let fullScreenMaximumBytes = 512 * 1024
    static let fullScreenMaximumDuration: Duration = .milliseconds(250)
    /// Small full-screen blocks highlight synchronously on sheet open to avoid a plain-text flash;
    /// larger blocks run off the main actor via `.task`.
    static let eagerFullScreenBytes = 4 * 1024
    static let cacheCountLimit = 128
    static let cacheTotalCostLimit = 2 * 1024 * 1024

    private static let plainTextLanguages: Set<String> = [
        "text", "txt", "plain", "plaintext", "log", "diff", "patch", "output", "console"
    ]

    /// Returns whether a Markdown fence language tag should run syntax tokenization.
    static func shouldHighlight(language: String?) -> Bool {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let tag = raw.prefix(while: { !$0.isWhitespace }).lowercased()
        return !plainTextLanguages.contains(tag)
    }

    /// Returns cached spans for `(budget, source)` without executing the regex, or `nil` on cache miss.
    static func cachedSpans(for source: String, language: String? = nil, budget: Budget = .inline) -> [CompanionCodeHighlightSpan]? {
        guard !source.isEmpty, shouldHighlight(language: language) else { return [] }
        guard source.utf8.count <= budget.maximumBytes else { return [] }
        return cache.object(forKey: cacheKey(source, budget: budget))?.spans
    }

    /// Computes or fetches bounded, non-overlapping UTF-16 syntax spans for `source`.
    /// Oversized inputs, excessive inline span counts, plain-text languages, and time-budget overruns
    /// fall back cleanly to `[]`.
    static func spans(for source: String, language: String? = nil, budget: Budget = .inline) -> [CompanionCodeHighlightSpan] {
        guard !source.isEmpty, shouldHighlight(language: language) else { return [] }
        guard source.utf8.count <= budget.maximumBytes else { return [] }
        return entry(for: source, budget: budget).spans
    }

    private static func entry(for source: String, budget: Budget) -> Box {
        let key = cacheKey(source, budget: budget)
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let tokens = (try? CompanionSyntaxPreview.tokens(source, maximumDuration: budget.maximumDuration)) ?? []
        let spans: [CompanionCodeHighlightSpan]
        if budget == .inline, tokens.count > inlineMaximumSpans {
            spans = []
        } else {
            let validated = validSpans(from: tokens, in: source)
            spans = (budget == .inline && validated.count > inlineMaximumSpans) ? [] : validated
        }
        let cost = max(64, spans.count * 64 + source.utf8.count * 2)
        #if canImport(SwiftUI)
        let attributed = attributedString(for: source, spans: spans)
        let box = Box(spans: spans, attributed: attributed)
        #else
        let box = Box(spans: spans)
        #endif
        cache.setObject(box, forKey: key, cost: cost)
        return box
    }

    /// Validates, sorts only when needed, and deduplicates overlapping or malformed UTF-16 token ranges.
    static func validSpans(from tokens: [CompanionSyntaxPreview.Token], in source: String) -> [CompanionCodeHighlightSpan] {
        guard !tokens.isEmpty else { return [] }
        let utf16 = source.utf16
        let utf16Length = utf16.count
        let ordered: [CompanionSyntaxPreview.Token]
        if isMonotonic(tokens) {
            ordered = tokens
        } else {
            ordered = tokens.sorted {
                $0.range.location == $1.range.location ? $0.range.length > $1.range.length : $0.range.location < $1.range.location
            }
        }
        var result: [CompanionCodeHighlightSpan] = []
        result.reserveCapacity(ordered.count)
        var utf16Cursor = utf16.startIndex
        var utf16Offset = 0
        var lastEnd = 0
        for token in ordered {
            let location = token.range.location
            let length = token.range.length
            guard location >= lastEnd, length > 0, location <= utf16Length, length <= utf16Length - location else {
                continue
            }
            let startUTF16 = utf16.index(utf16Cursor, offsetBy: location - utf16Offset)
            let endUTF16 = utf16.index(startUTF16, offsetBy: length)
            // Require exact Unicode scalar boundaries so a range splitting a UTF-16 surrogate pair is rejected
            // rather than snapped by Range(NSRange, in:).
            guard let lower = startUTF16.samePosition(in: source.unicodeScalars),
                  let upper = endUTF16.samePosition(in: source.unicodeScalars),
                  lower < upper else { continue }
            result.append(CompanionCodeHighlightSpan(location: location, length: length, kind: token.kind))
            utf16Cursor = endUTF16
            utf16Offset = location + length
            lastEnd = utf16Offset
        }
        return result
    }

    /// Builds an `AttributedString` in one linear forward pass, preserving 100% of exact source bytes.
    static func attributedString(
        for source: String,
        spans: [CompanionCodeHighlightSpan],
        applyStyle: (CompanionSyntaxPreview.Kind, inout AttributedString) -> Void
    ) -> AttributedString {
        guard !source.isEmpty, !spans.isEmpty else { return AttributedString(source) }
        let utf16 = source.utf16
        let utf16Count = utf16.count
        let scalars = source.unicodeScalars
        var result = AttributedString()
        var cursor = scalars.startIndex
        var utf16Cursor = utf16.startIndex
        var utf16Offset = 0
        for span in spans {
            guard span.location >= utf16Offset,
                  span.length > 0,
                  span.location <= utf16Count,
                  span.length <= utf16Count - span.location else { continue }
            let startUTF16 = utf16.index(utf16Cursor, offsetBy: span.location - utf16Offset)
            let endUTF16 = utf16.index(startUTF16, offsetBy: span.length)
            guard let lower = startUTF16.samePosition(in: scalars),
                  let upper = endUTF16.samePosition(in: scalars),
                  lower >= cursor,
                  lower < upper else { continue }
            if cursor < lower {
                result.append(AttributedString(String(scalars[cursor..<lower])))
            }
            var tokenText = AttributedString(String(scalars[lower..<upper]))
            applyStyle(span.kind, &tokenText)
            result.append(tokenText)
            cursor = upper
            utf16Cursor = endUTF16
            utf16Offset = span.location + span.length
        }
        if cursor < scalars.endIndex {
            result.append(AttributedString(String(scalars[cursor..<scalars.endIndex])))
        }
        return result
    }

    static func resetCacheForTesting() {
        cache.removeAllObjects()
    }

    private static func isMonotonic(_ tokens: [CompanionSyntaxPreview.Token]) -> Bool {
        var previousLocation = Int.min
        var previousLength = 0
        for token in tokens {
            if token.range.location < previousLocation { return false }
            if token.range.location == previousLocation && token.range.length > previousLength { return false }
            previousLocation = token.range.location
            previousLength = token.range.length
        }
        return true
    }

    private static func cacheKey(_ source: String, budget: Budget) -> NSString {
        (budget.cachePrefix + source) as NSString
    }

    private final class Box: NSObject {
        // ARC-only teardown; reviewed in docs/isolated-deinit.md.
        nonisolated deinit {}
        let spans: [CompanionCodeHighlightSpan]
        #if canImport(SwiftUI)
        let attributed: AttributedString
        init(spans: [CompanionCodeHighlightSpan], attributed: AttributedString) {
            self.spans = spans
            self.attributed = attributed
        }
        #else
        init(spans: [CompanionCodeHighlightSpan]) {
            self.spans = spans
        }
        #endif
    }

    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = cacheCountLimit
        cache.totalCostLimit = cacheTotalCostLimit
        return cache
    }()
}

#if canImport(SwiftUI)
nonisolated extension CompanionMarkdownCodeHighlight {
    static func color(for kind: CompanionSyntaxPreview.Kind) -> Color {
        switch kind {
        case .string: .green
        case .comment: .secondary
        case .keyword: .purple
        case .number: .blue
        case .diffAddition: .green
        case .diffDeletion: .red
        case .diffHunk: .blue
        case .diffMeta: .secondary
        }
    }

    static func cachedAttributedString(for source: String, language: String? = nil, budget: Budget = .inline) -> AttributedString? {
        guard !source.isEmpty, shouldHighlight(language: language) else { return AttributedString(source) }
        guard source.utf8.count <= budget.maximumBytes else { return AttributedString(source) }
        return cache.object(forKey: cacheKey(source, budget: budget))?.attributed
    }

    static func attributedString(for source: String, language: String? = nil, budget: Budget = .inline) -> AttributedString {
        guard !source.isEmpty, shouldHighlight(language: language) else { return AttributedString(source) }
        guard source.utf8.count <= budget.maximumBytes else { return AttributedString(source) }
        return entry(for: source, budget: budget).attributed
    }

    static func attributedString(for source: String, spans: [CompanionCodeHighlightSpan]) -> AttributedString {
        attributedString(for: source, spans: spans) { kind, text in
            text.foregroundColor = color(for: kind)
        }
    }
}
#endif

/// Pure zoom bounds and UI threshold policy for the sandboxed HTML `WKWebView`.
nonisolated enum CompanionHTMLZoom {
    static let minimumScale: Double = 1.0
    static let maximumScale: Double = 8.0
    static let resetPillThreshold: Double = 1.05
    static let interactiveDismissThreshold: Double = 1.01

    static func clamped(_ scale: Double) -> Double {
        guard scale.isFinite else { return minimumScale }
        return min(max(scale, minimumScale), maximumScale)
    }

    static func shouldShowResetPill(_ scale: Double) -> Bool {
        clamped(scale) >= resetPillThreshold
    }

    static func shouldDisableInteractiveDismiss(_ scale: Double) -> Bool {
        clamped(scale) > interactiveDismissThreshold
    }

    static func formattedLabel(_ scale: Double) -> String {
        String(format: "%.1f×", locale: Locale(identifier: "en_US_POSIX"), clamped(scale))
    }
}
