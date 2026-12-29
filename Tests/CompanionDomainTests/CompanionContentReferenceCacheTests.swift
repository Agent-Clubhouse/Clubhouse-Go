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
        "Paths with spaces: `docs/my notes/file name.md:12`, `src/Final Report (v2).pdf`, and [design notes](docs/my%20notes/file%20name.md#L5).",
        "Odd schemes: a:foo, C:relative.txt, `C:relative.txt`, foo_bar:123, `foo_bar:123`, café:foo/bar.txt, `café:foo/bar.txt`, cafe\u{0301}:foo/bar.txt, `docs/cafe\u{0301}/file.md`.",
        "Over-1024-char backtick span: `" + String(repeating: "a/", count: 520) + "file.swift` and valid `src/short.swift`.",
        "Over-1024-char bare token: " + String(repeating: "seg/", count: 270) + "end.swift and valid src/after_long.swift.",
        "Past 64 KiB cap: `src/before_cap.swift` " + String(repeating: "plain prose padding ", count: 3500) + " `src/after_cap.swift`",
        """
        Summary of changes across the repository:
        - Fixed `Annex/Annex/Companion/Views/CompanionAppRoot.swift:200` and `Annex/AnnexTests/CompanionAppRootIsolationTests.swift:97-155`.
        - Verified `scripts/ci/hosted_shards.py`, `scripts/ci/linux_scope_dependencies.py`, and `docs/isolated-deinit.md#L206`.
        - Ignored `v1.2.3-beta.4`, `https://github.com/Agent-Clubhouse/Clubhouse-Go/pull/1214`, and ratios like `30/30` or `2842/2842`.
        - Checked relative `./Annex/Annex/Companion/Adapters/CompanionLiveService.swift` and home `~/Documents/notes.mdx#L12`.
        """,
    ]

    @Test func fileScanCountsFilteredTokensAndStopsAfterTheLastAllowedMatch() {
        let filler = String(repeating: "word ", count: 4_094)
        let text = "First.md " + filler + "Last.md Extra.md"
        #expect(CompanionContentReference.files(in: text) == [.file("First.md"), .file("Last.md")])
        let skipped = String(repeating: "word ", count: 4_096)
        #expect(CompanionContentReference.files(in: skipped + "Outside.md").isEmpty)
    }

    @Test func fileScanUsesACharacterLimitAndPreservesDecoratedTokens() {
        let file = "README.md"
        let marker = "e\u{301}"
        let count = 65_536 - file.count - 1
        let prefix = String(repeating: marker, count: count)
        let title = String(repeating: "*", count: 1_024) + file + "**!"
        #expect(CompanionContentReference.files(in: title) == [.file(file)])
        let text = prefix + " " + file
        #expect(text.count == 65_536)
        #expect(CompanionContentReference.files(in: text) == [.file(file)])
        #expect(CompanionContentReference.files(in: " " + text).isEmpty)
    }

    @Test func byteMarkersDoNotChangeUnicodeLinkEligibility() {
        let target = "\u{301}file"
        let source = "[x](" + target + ")" + String(repeating: " ", count: 65_536)
        // The combining mark joins the opening parenthesis. The legacy guard
        // only admits this link when another delimiter occurs in the message.
        #expect(CompanionContentReference.files(in: source).isEmpty)
        #expect(CompanionContentReference.files(in: source + ".") == [.link(target)])
        #expect(CompanionContentReference.files(in: "[build](Makefile)") == [.link("Makefile")])
    }

    @Test func candidateDeduplicationIncludesSyntaxAndExactBytes() {
        // The bare token fails, but the same code span and Markdown target both qualify.
        let mixed = "a/b `a/b` [x](a/b) `a/b`"
        #expect(CompanionContentReference.files(in: mixed) == [.file("a/b"), .link("a/b")])

        // Only the decomposed name starts with an ASCII letter.
        let decomposed = "e\u{301}x.md"
        let names = CompanionContentReference.files(in: "éx.md " + decomposed)
        #expect(names.count == 1)
        #expect(names.first?.id.utf8.elementsEqual(("file:" + decomposed).utf8) == true)
    }

    @Test func precompiledRegexesMatchLegacyScannerExactlyAcrossCorpus() {
        for (index, sample) in Self.corpus.enumerated() {
            let legacy = LegacyScanner.files(in: sample)
            let actual = CompanionContentReference.files(in: sample)
            #expect(actual == legacy, "Mismatch on corpus sample #\(index): \(sample.prefix(80))")
        }
    }

    @Test func cacheHitsSettledMessagesInvalidatesOnSameIDOrRawUTF8ChangeAndRespectsBounds() {
        let cache = CompanionContentReferenceCache()
        let settled = CompanionMessage(id: "m-1", role: .assistant, text: "Check `src/App.swift` and `README.md:5`.", timestamp: .now, isStreaming: false)
        let first = CompanionContentReference.references(in: .message(settled), cache: cache)
        #expect(cache.stats.misses == 1 && cache.stats.hits == 0)

        // Second lookup with the same message hits the private cache.
        let second = CompanionContentReference.references(in: .message(settled), cache: cache)
        #expect(second == first)
        #expect(cache.stats.hits == 1 && cache.stats.misses == 1)

        // Same ID with different text must recompute and never return stale references.
        let updated = CompanionMessage(id: "m-1", role: .assistant, text: "Now look at `docs/NewGuide.md:10`.", timestamp: .now, isStreaming: false)
        let third = CompanionContentReference.references(in: .message(updated), cache: cache)
        #expect(third == [.file("docs/NewGuide.md:10")])
        #expect(cache.stats.misses == 2)

        // Exact raw UTF-8 comparison: NFC vs NFD canonically equivalent paths under the same ID must not alias.
        let nfc = CompanionMessage(id: "m-utf8", role: .assistant, text: "See `docs/caf\u{00E9}.md`.", timestamp: .now, isStreaming: false)
        let nfd = CompanionMessage(id: "m-utf8", role: .assistant, text: "See `docs/cafe\u{0301}.md`.", timestamp: .now, isStreaming: false)
        let nfcRefs = CompanionContentReference.references(in: .message(nfc), cache: cache)
        let missesAfterNFC = cache.stats.misses
        let nfdRefs = CompanionContentReference.references(in: .message(nfd), cache: cache)
        #expect(cache.stats.misses == missesAfterNFC + 1, "Canonically equivalent NFD text must miss and recompute raw UTF-8 path")
        #expect(nfcRefs.first?.id.utf8.elementsEqual("file:docs/caf\u{00E9}.md".utf8) == true)
        #expect(nfdRefs.first?.id.utf8.elementsEqual("file:docs/cafe\u{0301}.md".utf8) == true)

        // Tool items include images and recompute if images or output change.
        let img = CompanionContentReference.image(String(repeating: "a", count: 64) + ".png")
        let tool1 = CompanionTool(id: "t-1", name: "Bash", summary: "", output: "Wrote `out/result.txt`", state: .completed, images: [])
        let tool2 = CompanionTool(id: "t-1", name: "Bash", summary: "", output: "Wrote `out/result.txt`", state: .completed, images: [img])
        #expect(CompanionContentReference.references(in: .tool(tool1), cache: cache) == [.file("out/result.txt")])
        #expect(CompanionContentReference.references(in: .tool(tool2), cache: cache) == [.file("out/result.txt"), img])
    }

    @Test func cacheLRUStreamingTransitionMaxBytesAndOversizedRejection() {
        // 1. Streaming protection + streaming -> settled transition on a cache hit unpins the entry.
        let lru = CompanionContentReferenceCache(maxBytes: 16_384, maxEntries: 3)
        _ = lru.references(key: "stream", text: "live `src/a.swift`", images: [], streaming: true) { [.file("src/a.swift")] }
        for i in 0..<5 {
            _ = lru.references(key: "settled-\(i)", text: "msg \(i) `src/f\(i).swift`", images: [], streaming: false) { [.file("src/f\(i).swift")] }
        }
        #expect(lru.stats.entries == 3)
        // Touch `stream` with identical text and `streaming: false` -> must be a cache HIT and unpin it.
        let hitsBeforeFinish = lru.stats.hits
        _ = lru.references(key: "stream", text: "live `src/a.swift`", images: [], streaming: false) {
            Issue.record("Finishing streaming with identical text must hit the cache")
            return [.file("src/a.swift")]
        }
        #expect(lru.stats.hits == hitsBeforeFinish + 1)

        // 2. Real LRU order: insert 3 settled entries; touch the oldest (`settled-a`), then insert a 4th (`settled-d`).
        //    `settled-b` (least recently used) must be evicted, while `settled-a` survives.
        let realLRU = CompanionContentReferenceCache(maxBytes: 16_384, maxEntries: 3)
        _ = realLRU.references(key: "settled-a", text: "a `src/a.swift`", images: [], streaming: false) { [.file("src/a.swift")] }
        _ = realLRU.references(key: "settled-b", text: "b `src/b.swift`", images: [], streaming: false) { [.file("src/b.swift")] }
        _ = realLRU.references(key: "settled-c", text: "c `src/c.swift`", images: [], streaming: false) { [.file("src/c.swift")] }
        // Refresh `settled-a` via a cache hit.
        _ = realLRU.references(key: "settled-a", text: "a `src/a.swift`", images: [], streaming: false) { [.file("src/a.swift")] }
        // Insert `settled-d` -> must evict `settled-b`, keeping `settled-a`.
        _ = realLRU.references(key: "settled-d", text: "d `src/d.swift`", images: [], streaming: false) { [.file("src/d.swift")] }
        let hitsBeforeA = realLRU.stats.hits
        _ = realLRU.references(key: "settled-a", text: "a `src/a.swift`", images: [], streaming: false) { [.file("src/a.swift")] }
        #expect(realLRU.stats.hits == hitsBeforeA + 1, "LRU hit on settled-a must keep it ahead of untouched settled-b")
        let missesBeforeB = realLRU.stats.misses
        _ = realLRU.references(key: "settled-b", text: "b `src/b.swift`", images: [], streaming: false) { [.file("src/b.swift")] }
        #expect(realLRU.stats.misses == missesBeforeB + 1, "Untouched settled-b must have been evicted as LRU")

        // Unpinned `stream` from `lru` above can now be evicted once newer settled entries arrive.
        for i in 10..<14 {
            _ = lru.references(key: "settled-\(i)", text: "msg \(i) `src/f\(i).swift`", images: [], streaming: false) { [.file("src/f\(i).swift")] }
        }
        let missesBeforeStreamRecheck = lru.stats.misses
        _ = lru.references(key: "stream", text: "live `src/a.swift`", images: [], streaming: false) { [.file("src/a.swift")] }
        #expect(lru.stats.misses == missesBeforeStreamRecheck + 1,
                "Entry transitioned from streaming to settled on hit must become evictable")

        // 3. `maxBytes` eviction (actual UTF-8 byte accounting, well below `maxEntries`) and oversized entry rejection.
        let byteBounded = CompanionContentReferenceCache(maxBytes: 120, maxEntries: 50)
        // Entry 1: key(2) + text(50) + ref(10) = 62 bytes.
        let text1 = String(repeating: "x", count: 50)
        _ = byteBounded.references(key: "k1", text: text1, images: [], streaming: false) { [.file("0123456789")] }
        #expect(byteBounded.stats.entries == 1 && byteBounded.stats.bytes == 62)

        // Entry 2: key(2) + text(50) + ref(10) = 62 bytes -> 62 + 62 = 124 > 120 -> must evict k1 by maxBytes!
        let text2 = String(repeating: "y", count: 50)
        _ = byteBounded.references(key: "k2", text: text2, images: [], streaming: false) { [.file("abcdefghij")] }
        #expect(byteBounded.stats.entries == 1 && byteBounded.stats.bytes == 62,
                "maxBytes limit must evict k1 even when maxEntries has ample headroom")

        // Oversized entry: cost > 120 -> must be rejected without evicting k2, and still return computed refs.
        let hugeText = String(repeating: "z", count: 200)
        let hugeResult = byteBounded.references(key: "huge", text: hugeText, images: [], streaming: false) { [.file("huge/file.swift")] }
        #expect(hugeResult == [.file("huge/file.swift")])
        #expect(byteBounded.stats.entries == 1 && byteBounded.stats.bytes == 62,
                "Oversized entry must be rejected without evicting valid cached entries")
        let hitsBeforeK2 = byteBounded.stats.hits
        _ = byteBounded.references(key: "k2", text: text2, images: [], streaming: false) { [.file("abcdefghij")] }
        #expect(byteBounded.stats.hits == hitsBeforeK2 + 1, "k2 must remain cached after oversized entry rejection")
    }

    @Test func evictionProtectsStreamsUntilOnlyStreamsRemain() {
        let cache = CompanionContentReferenceCache(maxEntries: 3)
        func read(_ key: String, streaming: Bool = true) -> Bool {
            let hits = cache.stats.hits
            _ = cache.references(key: key, text: key, images: [], streaming: streaming) { [] }
            return cache.stats.hits > hits
        }

        for key in ["a", "b", "c"] { #expect(!read(key)) }
        #expect(read("a"))
        #expect(!read("d", streaming: false)) // Evict b, the oldest stream.
        #expect(read("c"))
        #expect(!read("e")) // Evict d even though a is older.
        #expect(read("a"))
        #expect(read("e"))
        #expect(!read("b"))
        #expect(!read("d"))
    }

    @Test func replacingAReferenceRespectsChargeSpellingAndMovedSlots() {
        let cache = CompanionContentReferenceCache(maxBytes: 19, maxEntries: 3)
        func read(_ key: String, _ text: String, live: Bool = false) -> Bool {
            let hits = cache.stats.hits
            let result = cache.references(key: key, text: text, images: [], streaming: live) { [.file(text)] }
            #expect(result.first?.id.utf8.elementsEqual(("file:" + text).utf8) == true)
            return cache.stats.hits > hits
        }

        // 4 + 3 + 3 bytes. A miss on an equivalent key changes both key and payload lengths.
        #expect(!read("\u{e9}", "x"))
        #expect(!read("b", "b", live: true))
        #expect(!read("c", "c"))
        #expect(cache.stats.bytes == 10)
        #expect(!read("e\u{301}", "12345"))
        #expect(cache.stats.bytes == 19)
        #expect(read("c", "c", live: true))
        #expect(read("b", "b", live: true))
        #expect(!read("d", "d"))
        #expect(cache.stats.bytes == 9)
        #expect(read("c", "c"))
        // An oversized update removes its old entry without evicting a neighbour.
        #expect(!read("d", "1234567890"))
        #expect(cache.stats.bytes == 6)
        #expect(read("b", "b"))
        #expect(read("c", "c"))
        cache.clear()
        #expect(cache.stats.entries == 0 && cache.stats.bytes == 0)
        #expect(!read("b", "b"))
        #expect(cache.stats.hits == 0 && cache.stats.misses == 1)
    }

    @Test func hintLookupAgreesWithFullReferenceScan() {
        let fallback = CompanionTimelineRow.item(.message(.init(id: "earlier", role: .assistant, text: "See docs/README.md")))
        let samples = Self.corpus + [
            "All done. Nothing else to report.", "Read [notes](Makefile)", "See `dir/subdir/target`",
            "Look at README.MD.", "See `x\\notes.txt`", "A file:\n`docs/café/notes.md`", "Output: /tmp/build.log",
            "Read [extensionless](%66oo)", "See a.b2", "See e\u{301}.swift", "See a.\u{301}txt", "文档/file.swift",
            String(repeating: "a", count: 1024) + " src/end.swift"
        ]
        for (index, text) in samples.enumerated() {
            let message = CompanionMessage(id: "same", role: .assistant, text: text, isStreaming: index.isMultiple(of: 2))
            let tool = CompanionTool(id: "tool", name: "Read", summary: "", output: text, state: .completed)
            let candidates: [CompanionTimelineRow] = [.item(.message(message)), .item(.tool(tool)), .tools([tool])]
            for row in candidates {
                let references = CompanionContentReference.references(in: row)
                let eligible = !CompanionContentReference.offered(references, richContentAvailable: true).isEmpty
                let hint = CompanionContentReference.hintRowID(in: [fallback, row], richContentAvailable: false)
                #expect(hint == (eligible ? row.id : fallback.id), "Sample #\(index) for \(row.id)")
            }
        }
    }

    @Test func transcriptStreamingBenchmarkShowsColdAndCachedSpeedup() async {
        // Multi-second synchronous regex benchmark: run on a `.utility` Dispatch thread so
        // small cooperative pools keep servicing concurrent async tests (#1234).
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue(label: "CompanionContentReferenceCacheTests.benchmark", qos: .utility).async {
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

                // 3. New precompiled regexes + isolated bounded per-item cache (realistic 30 streaming frames over 150 settled + 1 live tail).
                let privateCache = CompanionContentReferenceCache()
                let cachedStart = ContinuousClock.now
                var cachedTotal = 0
                for pass in 0..<passes {
                    for msg in settledMessages {
                        cachedTotal += CompanionContentReference.references(in: .message(msg), cache: privateCache).count
                    }
                    let live = CompanionMessage(id: "bench-live", role: .assistant, text: "\(baseSample) chunk \(pass) `src/Live.swift`", timestamp: .now, isStreaming: true)
                    cachedTotal += CompanionContentReference.references(in: .message(live), cache: privateCache).count
                }
                let cachedMs = (ContinuousClock.now - cachedStart).milliseconds
                let stats = privateCache.stats

                print(String(format: "CONTENT_REF_BENCH legacyMs=%.2f coldRegexMs=%.2f cachedMs=%.2f hits=%d misses=%d",
                             legacyMs, coldMs, cachedMs, stats.hits, stats.misses))
                #expect(coldTotal == legacyTotal)
                #expect(cachedTotal == legacyTotal)
                #expect(stats.hits == 150 * (passes - 1), "Every settled message hits cache after pass 0")
                #expect(stats.misses == 150 + passes, "150 initial settled scans + 1 live scan per streaming pass")
                continuation.resume()
            }
        }
    }
}

private extension Duration {
    var milliseconds: Double {
        Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }
}
