import Foundation
import Testing
@testable import CompanionDomain

/// Parity, cache-bound, and performance tests for precompiled content-reference regexes
/// and bounded per-item caching in `CompanionContentReference` (#1223).
@Suite(.serialized) struct CompanionContentReferenceCacheTests {
    // Exact copy of the pre-#1223 lexical screening rules (using per-call `.regularExpression`)
    // used strictly as a reference oracle for parity and before/after timing.
    private enum LegacyScanner {
        private static let filePattern = try? NSRegularExpression(pattern: #"`([^`\n]{1,1024})`|\]\(([^)\n]{1,1024})\)|([^\s\"'`<>()\[\]{}|,;]+)"#)
        private static let locationPattern = try? NSRegularExpression(pattern: #"^(.+?)(?::[0-9]{1,7}(?:(?::|-)[0-9]{1,7})?|#L[0-9]{1,7}(?:-L?[0-9]{1,7})?)$"#)

        static func files(in text: String) -> [CompanionContentReference] {
            guard text.contains(".") || text.contains("/") || text.contains("\\") || text.contains("`") || text.contains("]("),
                  let regex = filePattern else { return [] }
            let bounded = String(text.prefix(64 * 1024)) as NSString
            var seen = Set<String>(); var result: [CompanionContentReference] = []
            for match in regex.matches(in: bounded as String, range: NSRange(location: 0, length: bounded.length)).prefix(4096) {
                let isLink = match.range(at: 2).location != NSNotFound
                let index = isLink ? 2 : (match.range(at: 1).location != NSNotFound ? 1 : 3)
                var value = bounded.substring(with: match.range(at: index))
                if index == 3 {
                    while value.first == "*" { value.removeFirst() }
                    while let last = value.last, ".,:;!?*".contains(last) { value.removeLast() }
                }
                let reference: CompanionContentReference
                if isLink {
                    guard !CompanionContentReference.linkPaths(value).isEmpty else { continue }
                    reference = .link(value)
                } else {
                    let path = pathWithoutLocation(value)
                    guard isValidFilePath(path),
                          CompanionContentReference.isInsideAgentFolders(path)
                            || CompanionContentReference.isAbsolute(path)
                            || CompanionContentReference.isHomeRelative(path),
                          looksLikePath(path, explicit: index == 1) else { continue }
                    reference = .file(CompanionContentReference.file(value).markdownLineTarget == nil ? path : value)
                }
                guard seen.insert(reference.id).inserted else { continue }
                result.append(reference)
            }
            return result
        }

        private static func hasURLScheme(_ path: String) -> Bool {
            if CompanionContentReference.isAbsolute(path) { return false }
            return path.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil
        }

        private static func isValidFilePath(_ path: String) -> Bool {
            guard !path.isEmpty, path.utf16.count <= 1024, !path.contains("\0"), !path.contains("\r"), !path.contains("\n"),
                  (path.first != "~" || CompanionContentReference.isHomeRelative(path)), !hasURLScheme(path) else { return false }
            let start = path.prefix(2)
            guard !(start.count == 2 && start.allSatisfy { $0 == "/" || $0 == "\\" }) else { return false }
            return true
        }

        private static func looksLikeFileName(_ name: String) -> Bool {
            guard name.contains(".") else { return false }
            let ext = URL(fileURLWithPath: name).pathExtension
            guard let first = ext.first, first.isASCII, first.isLetter, ext.count >= 2, ext.count <= 10,
                  ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return false }
            let version = #"^[vV]?\d+(\.\d+)+([-+][0-9A-Za-z.-]+)?$"#
            return name.range(of: version, options: .regularExpression) == nil
                && name.range(of: #"^[A-Za-z_][\w.-]*[^\/.]\.[A-Za-z][A-Za-z0-9]{1,9}$"#, options: .regularExpression) != nil
        }

        private static func pathWithoutLocation(_ value: String) -> String {
            guard value.contains(":") || value.contains("#L"), let regex = locationPattern,
                  let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                  let range = Range(match.range(at: 1), in: value) else { return value }
            let path = String(value[range])
            return path.count == 1 && path.first?.isLetter == true ? value : path
        }

        private static func looksLikePath(_ path: String, explicit: Bool) -> Bool {
            if explicit { return path.contains("/") || path.contains("\\") || CompanionContentReference.isHomeRelative(path) || looksLikeFileName(path) }
            let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            let extensionPattern = #"[^\\/]\.[A-Za-z][A-Za-z0-9]{0,9}$"#
            if CompanionContentReference.isAbsolute(path) || CompanionContentReference.isHomeRelative(path) || path.hasPrefix("./") || path.hasPrefix("../") {
                return parts.count >= 2 || path.range(of: extensionPattern, options: .regularExpression) != nil
            }
            if parts.count >= 2 {
                return path.contains(where: { $0.isASCII && $0.isLetter })
                    && path.range(of: #"^\d+[\\/]\d+"#, options: .regularExpression) == nil
                    && (parts.count >= 3 || path.range(of: extensionPattern, options: .regularExpression) != nil)
            }
            return looksLikeFileName(path)
        }
    }

    /// Corpus of real-shaped assistant messages covering prose, code spans, Markdown links,
    /// POSIX/Windows/home paths, version tags, URL schemes, numeric ratios, punctuation, and edge cases.
    private static let corpus: [String] = [
        "",
        "Plain prose without any paths or punctuation at all",
        "Updated `Annex/Annex/Companion/Domain/CompanionContent.swift:42` and `README.md#L10-L25`.",
        "See [architecture notes](docs/architecture.md#L42) and [external](https://example.com/a/b.md) and [local file](file:///Users/demo/notes.md).",
        "Versions v0.43.0-beta.10, 1.2.3, V2.0.1-rc.1+build.5, notes.10, and ratios 12/34 or 2026/12/14 should stay prose.",
        "Windows paths: `C:\\Users\\dev\\repo\\src\\main.ts:18:4`, C:\\temp\\report.pdf, and UNC \\\\server\\share\\file.txt.",
        "POSIX absolute `/var/log/system.log`, `/net/automount/file.txt`, `~/notes/todo.md:7`, `./scripts/check.py`, `../README.MD`.",
        "URL schemes: http://host/a.txt https://host/b.swift mailto:a@b.com custom+scheme-1.0:foo/bar.swift ftp://x/y.md.",
        "Punctuation wrapping: **CompanionStore.swift**, `Sources/App/Main.swift`, (src/index.ts:99:12), _private.file_name.json!",
        "Bare files: `Makefile`, `Package.swift`, `foo..bar`, `.hidden`, `a.b`, `a.toolongextensionname`, `123.swift`, `_init.py`.",
        "Two-segment vs three-segment: a/b, a/b.swift, a/b/c, 1/2/3, 1/2/foo.swift, 12/foo.swift, dir/sub/file.",
        "Unicode & emoji: `docs/café/résumé.md:3`, café/notes.txt, 🚀/launch.sh, 日本語.md, plain_word.swift.",
        "Mixed backslashes and slashes: src\\components/Button.tsx:120, `\\\\?\\C:\\file.txt`, `//host/share/a.txt`.",
        "Duplicate references: `src/a.swift` and `src/a.swift:10` and src/a.swift and [link](docs/guide.md) and [again](docs/guide.md).",
        "Commit hashes deadbeef1234567890 and issue refs #1223, PR #1214, Agent-Clubhouse/Clubhouse-Go#1223.",
        """
        Summary of changes across the repository:
        - Fixed `Annex/Annex/Companion/Views/CompanionAppRoot.swift:200` and `Annex/AnnexTests/CompanionAppRootIsolationTests.swift:97-155`.
        - Verified `scripts/ci/hosted_shards.py`, `scripts/ci/linux_scope_dependencies.py`, and `docs/isolated-deinit.md#L206`.
        - Ignored `v1.2.3-beta.4`, `https://github.com/Agent-Clubhouse/Clubhouse-Go/pull/1214`, and ratios like `30/30` or `2842/2842`.
        - Checked relative `./Annex/Annex/Companion/Adapters/CompanionLiveService.swift` and home `~/Documents/notes.mdx#L12`.
        """,
    ]

    @Test func precompiledRegexesMatchLegacyScannerExactlyAcrossCorpus() {
        for (index, sample) in Self.corpus.enumerated() {
            let legacy = LegacyScanner.files(in: sample)
            let actual = CompanionContentReference.files(in: sample)
            #expect(actual == legacy, "Mismatch on corpus sample #\(index): \(sample.prefix(80))")
        }
    }

    @Test func cacheHitsSettledMessagesInvalidatesOnSameIDTextChangeAndRespectsBounds() {
        CompanionContentReference.resetReferenceCache()
        let settled = CompanionMessage(id: "m-1", role: .assistant, text: "Check `src/App.swift` and `README.md:5`.", timestamp: .now, isStreaming: false)
        let first = CompanionContentReference.references(in: .message(settled))
        let statsAfterFirst = CompanionContentReference.referenceCacheStats
        #expect(statsAfterFirst.misses == 1 && statsAfterFirst.hits == 0)

        // Second lookup with the same message hits the cache.
        let second = CompanionContentReference.references(in: .message(settled))
        #expect(second == first)
        let statsAfterSecond = CompanionContentReference.referenceCacheStats
        #expect(statsAfterSecond.hits == 1 && statsAfterSecond.misses == 1)

        // Same ID with different text must recompute and never return stale references.
        let updated = CompanionMessage(id: "m-1", role: .assistant, text: "Now look at `docs/NewGuide.md:10`.", timestamp: .now, isStreaming: false)
        let third = CompanionContentReference.references(in: .message(updated))
        #expect(third == [.file("docs/NewGuide.md:10")])
        #expect(CompanionContentReference.referenceCacheStats.misses == 2)

        // Tool items include images and recompute if images or output change.
        let img = CompanionContentReference.image(String(repeating: "a", count: 64) + ".png")
        let tool1 = CompanionTool(id: "t-1", name: "Bash", summary: "", output: "Wrote `out/result.txt`", state: .completed, images: [])
        let tool2 = CompanionTool(id: "t-1", name: "Bash", summary: "", output: "Wrote `out/result.txt`", state: .completed, images: [img])
        #expect(CompanionContentReference.references(in: .tool(tool1)) == [.file("out/result.txt")])
        #expect(CompanionContentReference.references(in: .tool(tool2)) == [.file("out/result.txt"), img])

        // Explicit cache bounds keep entry count and bytes bounded without evicting a live streaming message.
        let small = CompanionContentReferenceCache(maxBytes: 4096, maxEntries: 3)
        _ = small.references(key: "stream", text: "live `src/a.swift`", images: [], streaming: true) { [.file("src/a.swift")] }
        for i in 0..<10 {
            _ = small.references(key: "settled-\(i)", text: "msg \(i) `src/f\(i).swift`", images: [], streaming: false) { [.file("src/f\(i).swift")] }
        }
        #expect(small.stats.entries <= 3 && small.stats.bytes <= 4096)
        let hitsBefore = small.stats.hits
        _ = small.references(key: "stream", text: "live `src/a.swift`", images: [], streaming: true) { [.file("src/a.swift")] }
        #expect(small.stats.hits == hitsBefore + 1, "Settled insertions must not evict an active streaming entry")
    }

    @Test func transcriptStreamingBenchmarkShowsColdAndCachedSpeedup() {
        let baseSample = Self.corpus.last!
        let settledMessages = (0..<150).map { i in
            CompanionMessage(id: "bench-\(i)", role: .assistant, text: "\(baseSample)\nRef `src/module_\(i)/File\(i).swift:42`", timestamp: .now, isStreaming: false)
        }
        let passes = 30

        // 1. Legacy uncached `.regularExpression` across 150 messages x 30 streaming frames.
        let legacyStart = ContinuousClock.now
        var legacyTotal = 0
        for pass in 0..<passes {
            for msg in settledMessages {
                legacyTotal += LegacyScanner.files(in: msg.text).count
            }
            legacyTotal += LegacyScanner.files(in: "\(baseSample) chunk \(pass) `src/Live.swift`").count
        }
        let legacyMs = (ContinuousClock.now - legacyStart).milliseconds

        // 2. New precompiled regexes (uncached cold scan, 150 messages x 30 frames).
        let coldStart = ContinuousClock.now
        var coldTotal = 0
        for pass in 0..<passes {
            for msg in settledMessages {
                coldTotal += CompanionContentReference.files(in: msg.text).count
            }
            coldTotal += CompanionContentReference.files(in: "\(baseSample) chunk \(pass) `src/Live.swift`").count
        }
        let coldMs = (ContinuousClock.now - coldStart).milliseconds

        // 3. New precompiled regexes + bounded per-item cache (realistic 30 streaming frames over 150 settled + 1 live tail).
        CompanionContentReference.resetReferenceCache()
        let cachedStart = ContinuousClock.now
        var cachedTotal = 0
        for pass in 0..<passes {
            for msg in settledMessages {
                cachedTotal += CompanionContentReference.references(in: .message(msg)).count
            }
            let live = CompanionMessage(id: "bench-live", role: .assistant, text: "\(baseSample) chunk \(pass) `src/Live.swift`", timestamp: .now, isStreaming: true)
            cachedTotal += CompanionContentReference.references(in: .message(live)).count
        }
        let cachedMs = (ContinuousClock.now - cachedStart).milliseconds
        let stats = CompanionContentReference.referenceCacheStats

        print(String(format: "CONTENT_REF_BENCH legacyMs=%.2f coldRegexMs=%.2f cachedMs=%.2f hits=%d misses=%d",
                     legacyMs, coldMs, cachedMs, stats.hits, stats.misses))
        #expect(coldTotal == legacyTotal)
        #expect(cachedTotal == legacyTotal)
        #expect(stats.hits == 150 * (passes - 1), "Every settled message hits cache after pass 0")
        #expect(stats.misses == 150 + passes, "150 initial settled scans + 1 live scan per streaming pass")
    }
}

private extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }
}
