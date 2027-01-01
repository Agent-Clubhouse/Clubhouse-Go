import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

struct CompanionHTMLSiblingPathTests {
    private let origin = CompanionHTMLSiblingOrigin()
    private func path(_ relative: String) -> String? {
        URL(string: origin.folderURL + relative).flatMap(origin.relativePath)
    }

    @Test func testPlainSiblingsResolveDecodedWithoutQueryOrFragment() {
        #expect(path("shots/open.png") == "shots/open.png")
        #expect(path("my%20shots/caf%C3%A9.png?v=2#top") == "my shots/café.png")
        #expect(path("100%25.png") == "100%.png")
        #expect(path("..hidden/a..b.png") == "..hidden/a..b.png")
    }

    @Test(arguments: [
        "", "/x.png", "//host/x.png", "a//b.png", "a/", "./x.png", "%2e/x.png", "../x.png", "a/../../x.png", "%2e%2e/x.png", "%2E%2e%2fx.png",
        "%252e%252e/x.png", "%25252e%25252e%25252fx.png", "a%2F..%2F..%2Fx.png", "%2Fetc/x.png", "a%5Cb.png", "a%255Cb.png", "..%5Cx.png",
        "%00.png", "a%2500.png", "a%0Ab.png", "a%0D%0Ab.png", "a%7Fb.png", "C:/x.png", "C%3A/x.png", "C%253A%255Cx.png", "x.png:12", "a%FFb.png",
        "%252e%252e/100%25.png", "a%255c100%25.png", "document", "document?again", "document#section",
        // A combining mark after a separator hides it from Character comparisons.
        "..%2F%CC%81x.png", "a/..%2F%CC%81/x.png", "a%5C%CC%81b.png", "scripts%2Fapp.js", "scripts%252Fapp.js", "%2564ocument"
    ])
    func testTraversalAbsoluteAndAmbiguousPathsAreRefused(_ relative: String) {
        #expect(path(relative) == nil)
    }

    @Test func testDeepPercentEncodingAndLongPathsAreRefused() {
        #expect(path("%2525252525252e%2525252525252e/x.png") == nil)
        #expect(path(String(repeating: "a", count: 1025)) == nil)
    }

    @Test func testOtherOriginsAndTheFolderPrefixAreRefused() {
        let other = CompanionHTMLSiblingOrigin()
        for text in [other.folderURL + "x.png", origin.value + "/x.png", origin.value + "/pagex/x.png", origin.value + ".evil/page/x.png",
                     "https://example.invalid/page/x.png", "file:///page/x.png", origin.folderURL.replacingOccurrences(of: "://", with: "://user@") + "x.png"] {
            #expect(URL(string: text).flatMap(origin.relativePath) == nil, "\(text)")
        }
    }

    @Test func testContainmentNeedsTheRealFolderAndExcludesThePageItself() throws {
        let folder = try #require(CompanionHTMLSiblingFolder(document: "/Users/a/site/index.html", windows: false))
        #expect(folder.path(of: "shots/x.png") == "/Users/a/site/shots/x.png")
        #expect(folder.contains("/Users/a/site/shots/x.png"))
        for outside in ["/Users/a/site", "/Users/a/site/", "/Users/a/site/index.html", "/Users/a/site-private/x.png", "/Users/a/x.png", "/etc/passwd",
                        "/Users/a/site/../x.png", "/Users/a/site/./x.png", "/Users/a/site//x.png", "/users/a/site/x.png", "x.png", "",
                        "/Users/a/site/a\\b.png", "/Users/a/site/a\nb.png", "/Users/a/site/..\u{2F}\u{301}x.png",
                        // The desktop would read these as another name than the one it checked.
                        "/Users/a/site/x.png:12", "/Users/a/site/x.png:1:2", "/Users/a/site/x.png ", "/Users/a/site/x.png\u{FEFF}"] {
            #expect(!folder.contains(outside), "\(outside)")
        }
    }

    @Test func testContainmentComparesBytesNotCanonicalText() throws {
        let folder = try #require(CompanionHTMLSiblingFolder(document: "/Users/caf\u{E9}/index.html", windows: false))
        #expect(folder.contains("/Users/caf\u{E9}/x.png"))
        #expect(!folder.contains("/Users/cafe\u{301}/x.png"))
    }

    @Test func testWindowsFolders() throws {
        let folder = try #require(CompanionHTMLSiblingFolder(document: #"C:\Users\a\site\index.html"#, windows: true))
        #expect(folder.path(of: "shots/x.png") == #"C:\Users\a\site\shots\x.png"#)
        #expect(folder.contains(#"C:\Users\a\site\shots\x.png"#))
        for outside in [#"C:\Users\a\site"#, #"C:\Users\a\site2\x.png"#, #"C:\Users\a\site\..\x.png"#, #"C:\Users\a\site\a/../../x.png"#, #"D:\Users\a\site\x.png"#] {
            #expect(!folder.contains(outside), "\(outside)")
        }
    }

    @Test(arguments: [("/index.html", false), ("index.html", false), ("//host/share/index.html", false), ("~/site/index.html", false), ("/a/../b/index.html", false),
                      ("/a/index.html:3", false), (#"C:\a\index.html"#, false), (#"C:\index.html"#, true), (#"\\host\share\index.html"#, true)])
    func testUnusableHTMLFoldersAreRefused(_ document: String, _ windows: Bool) {
        #expect(CompanionHTMLSiblingFolder(document: document, windows: windows) == nil)
    }
}

struct CompanionHTMLSiblingPolicyTests {
    @Test func testSiblingPolicyOnlyOpensAssetDirectivesToTheExactOrigin() {
        let origin = CompanionHTMLSiblingOrigin()
        #expect(CompanionHTMLPreviewPolicy.csp(siblings: nil) == CompanionHTMLPreviewPolicy.csp)
        let before = CompanionHTMLPreviewPolicy.csp.components(separatedBy: "; ")
        let after = CompanionHTMLPreviewPolicy.csp(siblings: origin).components(separatedBy: "; ")
        #expect(before.count == after.count)
        for (old, new) in zip(before, after) {
            let asset = ["script-src", "style-src", "img-src", "font-src", "media-src"].contains(old.components(separatedBy: " ")[0])
            #expect(new == (asset ? old + " " + origin.value : old))
        }
        #expect(before.contains("script-src 'unsafe-inline'"))
        #expect(after.contains("script-src 'unsafe-inline' " + origin.value))
        for denied in ["default-src", "connect-src", "frame-src", "child-src", "worker-src", "object-src", "base-uri", "form-action"] {
            #expect(after.contains("\(denied) 'none'"))
        }
        #expect(after.contains("sandbox allow-scripts"))
    }

    @Test func testSiblingRulesAddOneTypedExceptionAndDefaultsStayExact() throws {
        let origin = CompanionHTMLSiblingOrigin()
        func rules(_ siblings: CompanionHTMLSiblingOrigin?) throws -> [[String: Any]] {
            try #require(JSONSerialization.jsonObject(with: Data(CompanionHTMLPreviewPolicy.rules(documentURL: origin.documentURL, siblings: siblings).utf8)) as? [[String: Any]])
        }
        let plain = try rules(nil), open = try rules(origin)
        #expect(plain.count == 4 && open.count == 5)
        #expect(NSArray(array: Array(open.prefix(4))) == NSArray(array: plain))
        let trigger = try #require(open[4]["trigger"] as? [String: Any])
        #expect(trigger["resource-type"] as? [String] == ["image", "media", "font", "style-sheet", "script"])
        #expect(!plain.contains { (($0["trigger"] as? [String: Any])?["resource-type"] as? [String])?.contains("script") == true })
        let pattern = try NSRegularExpression(pattern: #require(trigger["url-filter"] as? String))
        func matches(_ text: String) -> Bool { pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
        #expect(matches(origin.folderURL + "x.png"))
        #expect(!matches(origin.value + "/x.png") && !matches(CompanionHTMLSiblingOrigin().folderURL + "x.png") && !matches("https://x.invalid/" + origin.folderURL))
    }
}

@MainActor struct CompanionHTMLSiblingAssetTests {
    private func asset(_ kind: String, _ name: String, _ type: String?, text: String? = nil) throws -> CompanionHTMLSiblingAsset {
        try .init(.init(kind: kind, name: name, mimeType: type, bytes: text == nil ? Data([1, 2, 3]) : nil, text: text))
    }

    @Test func testOnlyAllowedTypesBecomeAssets() throws {
        for (kind, name, type) in [("image", "a.png", "image/png"), ("image", "avatar", "image/png"), ("image", "animation.apng", "image/png"),
                                   ("image", "a.svg", "image/svg+xml"), ("video", "a.webm", "video/webm"),
                                   ("audio", "a.mp3", "audio/mpeg"), ("font", "a.woff2", "font/woff2"), ("other", "a.woff2", "font/woff2")] {
            #expect(try asset(kind, name, type).mimeType == type)
        }
        #expect(try asset("text", "a.CSS", nil, text: "a{}").mimeType == "text/css; charset=utf-8")
        for (kind, name, type, text) in [("text", "a.html", "text/html", "<p>"), ("text", "a.txt", "text/css", "x"),
                                         ("text", "data.json", "text/javascript", "1"), ("text", ".env", nil, "x"), ("script", "a.txt", "text/javascript", "1"),
                                         ("image", "module.js", "image/png", nil), ("other", "a.mjs", "application/javascript", nil), ("image", "a.html", "image/png", nil),
                                         ("image", ".env", "image/png", nil),
                                         ("text", "a.png", "image/png", "x"), ("image", "a.png", "text/html", nil), ("image", "a.png", nil, nil),
                                         ("video", "a.webm", "image/png\r\nX: y", nil), ("other", "a.png", "image/png", nil), ("pdf", "a.pdf", "application/pdf", nil)] as [(String, String, String?, String?)] {
            #expect(throws: CompanionHTMLSiblingError.refused) { try asset(kind, name, type, text: text) }
        }
        for content in [CompanionContent(kind: "image", name: "a.png", mimeType: "image/png", bytes: Data([1]), tooLarge: true),
                        CompanionContent(kind: "text", name: "a.css", text: "a{}", truncated: true),
                        CompanionContent(kind: "text", name: "a.css", size: 6, text: "a{}"),
                        CompanionContent(kind: "other", name: "font.woff2"),
                        CompanionContent(kind: "other", name: "font.woff2", mimeType: "font/ttf", bytes: Data([1])),
                        CompanionContent(kind: "other", name: "font.bin", mimeType: "font/woff2", bytes: Data([1])),
                        CompanionContent(kind: "other", name: "font.woff2", mimeType: "font/woff2", bytes: Data(repeating: 0, count: CompanionHTMLSiblingLimits.fontBytes + 1)),
                        CompanionContent(kind: "image", name: "a.png", mimeType: "image/png", bytes: Data())] {
            #expect(throws: CompanionHTMLSiblingError.refused) { try CompanionHTMLSiblingAsset(content) }
        }
    }

    @Test func testScriptKindsDeliverCompleteUTF8WithCanonicalMIME() throws {
        let source = "export const city = 'Montréal';"
        let bytes = Data(source.utf8)
        for content in [CompanionContent(kind: "text", name: "a.JS", mimeType: "text/plain", text: source),
                        CompanionContent(kind: "script", name: "a.mjs", bytes: bytes),
                        CompanionContent(kind: "script", name: "a.js", text: source)] {
            let response = try CompanionHTMLSiblingAsset(content).response(range: "bytes=0-1")
            #expect(response.status == 200 && response.body == bytes)
            #expect(response.headers["Content-Range"] == nil)
            #expect(response.headers["Content-Type"] == "text/javascript; charset=utf-8")
            #expect(response.headers["X-Content-Type-Options"] == "nosniff")
            #expect(response.headers["Access-Control-Allow-Origin"] == "*")
            #expect(response.headers["Access-Control-Allow-Credentials"] == nil)
        }
        let limit = CompanionContent.maximumPreviewBytes
        let maximum = Data(repeating: 0x20, count: limit)
        #expect(try CompanionHTMLSiblingAsset(.init(kind: "script", name: "max.mjs", bytes: maximum)).bytes.count == limit)
        for content in [CompanionContent(kind: "text", name: "a.js", text: source, truncated: true),
                        CompanionContent(kind: "text", name: "a.js", size: bytes.count + 1, text: source),
                        CompanionContent(kind: "script", name: "a.mjs", size: bytes.count + 1, bytes: bytes),
                        CompanionContent(kind: "script", name: "a.mjs", bytes: bytes, tooLarge: true),
                        CompanionContent(kind: "script", name: "a.mjs", size: limit + 1, bytes: bytes),
                        CompanionContent(kind: "script", name: "a.mjs", bytes: maximum + Data([0x20])),
                        CompanionContent(kind: "script", name: "a.mjs", bytes: Data([0xff, 0xfe])),
                        CompanionContent(kind: "text", name: "a.js")] {
            #expect(throws: CompanionHTMLSiblingError.refused) { try CompanionHTMLSiblingAsset(content) }
        }
    }

    @Test(arguments: [("bytes=0-1", 0..<2), ("bytes=4-", 4..<10), ("bytes=-3", 7..<10), ("bytes=-99", 0..<10), ("Bytes=0-999", 0..<10), ("bytes=9-9", 9..<10),
                      ("bytes=0-99999999999999999999999", 0..<10)])
    func testSatisfiableRanges(_ header: String, _ expected: Range<Int>) {
        #expect(CompanionHTMLSiblingAsset.byteRange(header, count: 10) == expected)
    }

    @Test(arguments: ["bytes=10-", "bytes=10-12", "bytes=5-4", "bytes=-0", "bytes=-", "bytes=", "bytes=0-1,3-4", "items=0-1", "bytes=a-b", "bytes=+1-2", "bytes=0-1-2",
                      "bytes=99999999999999999999999-", ""])
    func testBadRangesAreNotSatisfiable(_ header: String) throws {
        #expect(CompanionHTMLSiblingAsset.byteRange(header, count: 10) == nil)
        let answer = try asset("video", "a.webm", "video/webm").response(range: header)
        #expect(answer.status == 416 && answer.body.isEmpty && answer.headers["Content-Range"] == "bytes */3")
    }

    @Test func testResponsesCarryExactRangeAndSafetyHeaders() throws {
        // A slice keeps its own indices, so a range must count from its start.
        let bytes = Data([9, 9, 0, 1, 2, 3, 4]).dropFirst(2)
        let asset = try CompanionHTMLSiblingAsset(.init(kind: "video", name: "a.webm", mimeType: "video/webm", bytes: bytes))
        let part = asset.response(range: "bytes=1-3")
        #expect(part.status == 206 && Array(part.body) == [1, 2, 3])
        #expect(part.headers["Content-Range"] == "bytes 1-3/5" && part.headers["Content-Length"] == "3")
        let whole = asset.response(range: nil)
        #expect(whole.status == 200 && whole.body.count == 5 && whole.headers["Content-Range"] == nil && whole.headers["Accept-Ranges"] == "bytes")
        for headers in [part.headers, whole.headers] {
            #expect(headers["X-Content-Type-Options"] == "nosniff" && headers["Referrer-Policy"] == "no-referrer" && headers["Cache-Control"] == "no-store")
            #expect(headers["Access-Control-Allow-Origin"] == nil)
        }
        let font = try self.asset("other", "a.woff2", "font/woff2").response(range: nil)
        #expect(font.headers["Content-Type"] == "font/woff2" && font.headers["Access-Control-Allow-Origin"] == "*")
        #expect(font.headers["Access-Control-Allow-Credentials"] == nil)
    }
}

/// A desktop that answers `/link` and `/content`, records both, and can hold reads open.
@MainActor private final class SiblingDesktop {
    var links: [String: CompanionLinkTarget] = ["index.html": .file(path: "/site/index.html", name: "index.html", kind: "text", size: 1)]
    var resolved: [String] = [], read: [String] = []
    var held: [CheckedContinuation<Void, Never>] = []
    var hold = false
    var size = 10
    var content: [String: CompanionContent] = [:]
    func add(_ name: String, real: String? = nil, kind: String = "image", size: Int? = 10) {
        let real = real ?? "/site/" + name
        links["/site/" + name] = .file(path: real, name: (real as NSString).lastPathComponent, kind: kind, size: size)
    }
    func release() { let waiting = held; held = []; waiting.forEach { $0.resume() } }
    var source: CompanionHTMLSiblingSource {
        .init(document: "index.html", windows: false, resolve: { self.resolved.append($0); return self.links[$0] ?? .missing }, read: { href, admit in
            self.resolved.append(href)
            let target = self.links[href] ?? .missing
            try admit(target)
            guard case .file(let path, let name, let kind, _) = target else { throw CompanionHTMLSiblingError.refused }
            self.read.append(path)
            if self.hold { await withCheckedContinuation { self.held.append($0) } }
            return self.content[path] ?? .init(kind: kind, name: name, mimeType: "image/png", bytes: Data(repeating: 1, count: self.size))
        })
    }
}

@MainActor struct CompanionHTMLSiblingLoaderTests {
    private func load(_ loader: CompanionHTMLSiblingLoader, _ path: String) async -> Result<CompanionHTMLSiblingAsset, any Error> {
        await withCheckedContinuation { continuation in loader.load(path, id: UUID()) { continuation.resume(returning: $0) } }
    }
    private func settle(_ done: () -> Bool) async { for _ in 0..<2000 where !done() { await Task.yield() } }

    @Test func testEscapingSymlinksAndUnsafeKindsAreNeverRead() async {
        let desktop = SiblingDesktop()
        desktop.add("ok.png")
        desktop.add("inner.png", real: "/site/deep/real.png")
        desktop.add("cover.png", real: "/site/deep/cover")
        desktop.add("animation.apng")
        desktop.add("escape.png", real: "/etc/secret.png")
        desktop.add("neighbour.png", real: "/site-private/x.png")
        desktop.add("self.png", real: "/site/index.html", kind: "text")
        desktop.add("escape.js", real: "/site-private/app.js", kind: "text")
        desktop.add("aliased.mjs", real: "/site/data.txt", kind: "text")
        desktop.add("module.js") // PNG bytes in a .js file.
        desktop.add("notes.txt", kind: "text"); desktop.add("blob.bin", kind: "other")
        desktop.add("huge.png", size: CompanionContent.maximumPreviewBytes + 1)
        desktop.links["/site/folder"] = .directory(.init(path: "/site/folder", name: "folder", entries: [], truncated: false))
        desktop.links["/site/private"] = .notAllowed
        let loader = CompanionHTMLSiblingLoader(desktop.source)
        #expect(desktop.resolved.isEmpty, "A page that asks for nothing costs the desktop nothing")
        for name in ["escape.png", "neighbour.png", "self.png", "escape.js", "aliased.mjs", "module.js", "notes.txt", "blob.bin", "huge.png", "folder", "private", "missing.png"] {
            guard case .failure(let error) = await load(loader, name) else { Issue.record("\(name) loaded"); continue }
            #expect(error as? CompanionHTMLSiblingError == .refused, "\(name)")
        }
        #expect(desktop.read.isEmpty, "Nothing refused may be read")
        for name in ["ok.png", "inner.png", "cover.png", "animation.apng"] { #expect((try? await load(loader, name).get()) != nil, "\(name)") }
        #expect(desktop.read == ["/site/ok.png", "/site/deep/real.png", "/site/deep/cover", "/site/animation.apng"], "Reads use the path that was checked")
        #expect(desktop.resolved.filter { $0 == "index.html" }.count == 1)
    }

    @Test func testReadRechecksScriptKindAndCompletenessAfterResolution() async throws {
        let desktop = SiblingDesktop()
        for name in ["app.js", "module.mjs", "changed.js", "short.js", "renamed.js"] { desktop.add(name, kind: "text") }
        desktop.content["/site/app.js"] = .init(kind: "text", name: "app.js", text: "globalThis.loaded = true;")
        desktop.content["/site/module.mjs"] = .init(kind: "script", name: "module.mjs", bytes: Data("export const n = 1;".utf8))
        desktop.content["/site/changed.js"] = .init(kind: "image", name: "changed.js", mimeType: "image/png", bytes: Data([1]))
        desktop.content["/site/short.js"] = .init(kind: "text", name: "short.js", text: "1", truncated: true)
        desktop.content["/site/renamed.js"] = .init(kind: "text", name: "renamed.css", text: "1")
        let loader = CompanionHTMLSiblingLoader(desktop.source)
        for name in ["app.js", "module.mjs"] {
            #expect(try await load(loader, name).get().mimeType == "text/javascript; charset=utf-8")
        }
        for name in ["changed.js", "short.js", "renamed.js"] {
            await #expect(throws: CompanionHTMLSiblingError.refused) { try await load(loader, name).get() }
        }
    }

    @Test func testDesktopOtherKindRequiresADecodedFontPayload() async throws {
        let desktop = SiblingDesktop()
        let bytes = Data("wOF2".utf8)
        for name in ["report.woff2", "legacy.woff2", "fake.bin"] { desktop.add(name, kind: "other", size: bytes.count) }
        desktop.add("large.woff2", kind: "other", size: CompanionHTMLSiblingLimits.fontBytes + 1)
        desktop.content["/site/report.woff2"] = .init(kind: "other", name: "report.woff2", mimeType: "font/woff2", size: bytes.count, bytes: bytes)
        desktop.content["/site/legacy.woff2"] = .init(kind: "other", name: "legacy.woff2", size: bytes.count)
        let loader = CompanionHTMLSiblingLoader(desktop.source)
        #expect(try await load(loader, "report.woff2").get().bytes == bytes)
        for name in ["legacy.woff2", "fake.bin", "large.woff2"] {
            await #expect(throws: CompanionHTMLSiblingError.refused) { try await load(loader, name).get() }
        }
        #expect(desktop.read == ["/site/report.woff2", "/site/legacy.woff2"])
    }

    @Test func testReadsAreBoundedSharedAndCached() async {
        let desktop = SiblingDesktop(); desktop.hold = true
        for index in 0..<12 { desktop.add("\(index).png") }
        let loader = CompanionHTMLSiblingLoader(desktop.source)
        var answers = 0
        for index in 0..<12 { for _ in 0..<2 { loader.load("\(index).png", id: UUID()) { if case .success = $0 { answers += 1 } } } }
        await settle { desktop.held.count == 5 }
        for _ in 0..<50 { await Task.yield() }
        #expect(desktop.held.count == 5 && loader.running == 5)
        desktop.hold = false; desktop.release()
        await settle { answers == 24 }
        #expect(answers == 24 && desktop.read.count == 12 && loader.running == 0)
        _ = await load(loader, "3.png")
        #expect(desktop.read.count == 12)
    }

    @Test func testTheCacheEvictsOldestAndThePageBudgetEnds() async {
        let desktop = SiblingDesktop()
        for name in ["a.png", "b.png", "c.png", "d.png", "e.png"] { desktop.add(name) }
        let loader = CompanionHTMLSiblingLoader(desktop.source, cachedBytes: 20, reads: 5)
        for name in ["a.png", "b.png", "a.png", "c.png"] { _ = await load(loader, name) }
        #expect(loader.cachedBytes == 20 && desktop.read.count == 3)
        _ = await load(loader, "a.png")
        #expect(desktop.read.count == 3, "The recently used file stays")
        _ = await load(loader, "b.png"); _ = await load(loader, "d.png")
        guard case .failure(let error) = await load(loader, "e.png") else { Issue.record("The read limit must hold"); return }
        #expect(error as? CompanionHTMLSiblingError == .limit)
        let small = CompanionHTMLSiblingLoader(desktop.source, cachedBytes: 0, readBytes: 15)
        _ = await load(small, "a.png"); _ = await load(small, "b.png")
        guard case .failure = await load(small, "c.png") else { Issue.record("The byte limit must hold"); return }
    }

    @Test func testCancelAndRetireNeverAnswerAndFreeTheirSlots() async {
        let desktop = SiblingDesktop(); desktop.hold = true
        for index in 0..<8 { desktop.add("\(index).png") }
        let loader = CompanionHTMLSiblingLoader(desktop.source)
        var answered: [Int] = []
        let ids = (0..<8).map { _ in UUID() }
        for index in 0..<8 { loader.load("\(index).png", id: ids[index]) { _ in answered.append(index) } }
        await settle { desktop.held.count == 5 }
        loader.cancel(ids[0]); loader.cancel(ids[7])
        desktop.release()
        await settle { desktop.held.count == 2 }
        #expect(answered.sorted() == [1, 2, 3, 4] && desktop.read.count == 7)
        loader.retire(); desktop.release()
        await settle { loader.running == 0 }
        #expect(answered.sorted() == [1, 2, 3, 4] && loader.cachedBytes == 0)
        guard case .failure = await load(loader, "1.png") else { Issue.record("A retired page loads nothing"); return }
    }

    @Test func testAFailedFolderLookupIsTriedAgain() async {
        let desktop = SiblingDesktop(); desktop.add("a.png")
        let index = desktop.links.removeValue(forKey: "index.html")
        let loader = CompanionHTMLSiblingLoader(desktop.source)
        guard case .failure = await load(loader, "a.png") else { Issue.record("No folder, no file"); return }
        desktop.links["index.html"] = index
        #expect((try? await load(loader, "a.png").get()) != nil)
    }

    @Test func testTappedLinksResolveAnyContainedFileButNothingElse() async throws {
        let desktop = SiblingDesktop()
        desktop.add("verification.txt", kind: "text"); desktop.add("sample.jsonl", kind: "text")
        desktop.add("escape.txt", real: "/etc/passwd", kind: "text"); desktop.add("self.html", real: "/site/index.html", kind: "text")
        desktop.links["/site/folder"] = .directory(.init(path: "/site/folder", name: "folder", entries: [], truncated: false))
        let loader = CompanionHTMLSiblingLoader(desktop.source)
        #expect(try await loader.file("verification.txt") == "/site/verification.txt")
        #expect(try await loader.file("sample.jsonl") == "/site/sample.jsonl")
        for name in ["escape.txt", "self.html", "folder"] {
            await #expect(throws: CompanionHTMLSiblingError.refused) { try await loader.file(name) }
        }
        await #expect(throws: CompanionLinkError.self) { try await loader.file("gone.txt") }
        #expect(desktop.read.isEmpty)
    }

    private func stylesheetDesktop(_ texts: [String: String]) -> SiblingDesktop {
        let desktop = SiblingDesktop()
        for (name, text) in texts {
            desktop.add(name, kind: "text", size: text.utf8.count)
            desktop.content["/site/" + name] = .init(kind: "text", name: (name as NSString).lastPathComponent, size: text.utf8.count, text: text)
        }
        return desktop
    }

    @Test func testCardsReadOnlyContainedStylesheets() async throws {
        let desktop = stylesheetDesktop(["show.css": "p{color:red}", "app.js": "1", "mod.mjs": "1", "data.json": "{}", "frame.html": "<p>"])
        desktop.add("shot.png"); desktop.add("clip.mp4", kind: "video"); desktop.add("face.woff2", kind: "font"); desktop.add(".env", kind: "text")
        desktop.add("escape.css", real: "/site-private/escape.css", kind: "text")
        desktop.add("alias.css", real: "/site/app.js", kind: "text")
        desktop.add("picture.css") // PNG bytes in a .css file.
        let loader = CompanionHTMLSiblingLoader(stylesheetsFrom: desktop.source)
        for name in ["app.js", "mod.mjs", "data.json", "frame.html", "shot.png", "clip.mp4", "face.woff2", ".env", "../show.css", "/show.css", "%2e%2e/show.css"] {
            let fresh = CompanionHTMLSiblingLoader(stylesheetsFrom: desktop.source)
            guard case .failure(let error) = await load(fresh, name) else { Issue.record("\(name) loaded"); continue }
            #expect(error as? CompanionHTMLSiblingError == .refused, "\(name)")
        }
        #expect(desktop.resolved.isEmpty, "Another kind of file never reaches the desktop")
        let asset = try await load(loader, "show.css").get()
        let headers = asset.response(range: nil).headers
        #expect(headers["Content-Type"] == "text/css; charset=utf-8" && headers["X-Content-Type-Options"] == "nosniff")
        #expect(headers["Access-Control-Allow-Origin"] == nil)
        for name in ["escape.css", "alias.css", "picture.css"] {
            await #expect(throws: CompanionHTMLSiblingError.refused) { try await load(loader, name).get() }
        }
        #expect(desktop.read == ["/site/show.css"])
    }

    @Test func testCardStylesheetsStayWithinTheirCountAndByteTotal() async {
        let half = String(repeating: "a", count: CompanionHTMLSiblingLimits.stylesheetBytes / 2)
        let desktop = stylesheetDesktop(["1.css": half, "2.css": half, "3.css": "b", "4.css": "b", "5.css": "b",
                                         "large.css": String(repeating: "a", count: CompanionHTMLSiblingLimits.stylesheetBytes + 1)])
        let many = await CompanionHTMLStylesheets.load(["3.css", "4.css", "5.css", "1.css", "2.css"], from: desktop.source, within: .seconds(60))
        #expect(desktop.read.count == 4 && !desktop.read.contains("/site/2.css"))
        #expect(many.assets.count == 4 && !many.isIncomplete)
        desktop.read = []
        let over = await CompanionHTMLStylesheets.load(["1.css", "2.css", "3.css"], from: desktop.source, within: .seconds(60))
        #expect(over.assets.values.reduce(0) { $0 + $1.bytes.count } <= CompanionHTMLSiblingLimits.stylesheetBytes)
        #expect(over.assets.count == 2 && !over.isIncomplete, "Too large is final, not worth asking again")
        desktop.read = []
        let large = await CompanionHTMLStylesheets.load(["large.css"], from: desktop.source, within: .seconds(60))
        #expect(large.assets.isEmpty && desktop.read.isEmpty)
        // The desktop may leave the size out and send more than it should.
        desktop.add("unsized.css", kind: "text", size: nil)
        desktop.content["/site/unsized.css"] = .init(kind: "text", name: "unsized.css", text: half + half + "a")
        let unsized = await CompanionHTMLStylesheets.load(["unsized.css"], from: desktop.source, within: .seconds(60))
        #expect(unsized.assets.isEmpty)
    }

    @Test func testCardStylesheetsGiveUpAfterAShortWaitAndSayTheyAreIncomplete() async {
        let desktop = stylesheetDesktop(["show.css": "p{}"]); desktop.hold = true
        let clock = ContinuousClock(), start = clock.now
        let late = await CompanionHTMLStylesheets.load(["show.css"], from: desktop.source, within: .milliseconds(100))
        #expect(late.assets.isEmpty && late.isIncomplete)
        #expect(start.duration(to: clock.now) < .seconds(5))
        desktop.hold = false; desktop.release()
        let missing = await CompanionHTMLStylesheets.load(["gone.css"], from: desktop.source, within: .seconds(60))
        #expect(missing.assets.isEmpty && !missing.isIncomplete)
    }
}
