import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@Suite(.serialized) struct CompanionHTMLPreviewPolicyTests {
    #if !DEBUG
    @Test func testReleaseEnablesLocalHTMLWithRemoteContentUnconditionallyOff() throws {
        #expect(CompanionHTMLPreviewPolicy.enabled)
        #expect(!CompanionHTMLPreviewPolicy.csp.contains("https:"))
        #expect(CompanionHTMLPreviewPolicy.csp.contains("connect-src 'none'"))
        let url = URL(string: "clubhouse-html-preview://release-test/document")!
        let rules = try JSONSerialization.jsonObject(with: Data(CompanionHTMLPreviewPolicy.rules(documentURL: url).utf8)) as! [[String: Any]]
        #expect(rules.count == 4)
        #expect(!rules.contains { (($0["trigger"] as? [String: Any])?["url-filter"] as? String) == "^https?://" })
    }
    #endif
    @Test func testCSPKeepsSandboxAndInteractionGuards() {
        let blocked = CompanionHTMLPreviewPolicy.csp
        #expect(blocked.contains("script-src 'unsafe-inline'"))
        #expect(blocked.contains("style-src 'unsafe-inline'"))
        #expect(blocked.contains("connect-src 'none'"))
        let csp = CompanionHTMLPreviewPolicy.csp
        for directive in ["sandbox allow-scripts", "frame-src 'none'", "worker-src 'none'", "object-src 'none'", "base-uri 'none'", "form-action 'none'"] { #expect(csp.contains(directive)) }
        for denied in ["allow-same-origin", "unsafe-eval", "ws:", "wss:", "file:"] { #expect(!(csp.contains(denied))) }
    }
    @Test func testRuleListsBlockAllBeforeSpecificOwnedAndResourceExceptions() throws {
        let url = URL(string: "clubhouse-html-preview://sample/document")!
        let rules = try JSONSerialization.jsonObject(with: Data(CompanionHTMLPreviewPolicy.rules(documentURL: url).utf8)) as! [[String: Any]]
        #expect((rules[0]["trigger"] as? [String: String])?["url-filter"] == ".*")
        #expect((rules[0]["action"] as? [String: String])?["type"] == "block")
        #expect(rules.count == 4) // deny all; exact owned document; separate embedded data and blob rules
        #expect(!rules.contains { (($0["trigger"] as? [String: Any])?["url-filter"] as? String) == "^https?://" })
        #expect(!CompanionHTMLPreviewPolicy.csp.contains("https:"))
    }
    @Test func testDocumentFilterPreservesScriptDataButRemovesIdentityAndHints() throws {
        let source = "<base href='https://bad.invalid/'><meta http-equiv='refresh' content='0;url=https://bad.invalid'><link rel='dns-prefetch' href='https://bad.invalid'><script>const x = '<base href=\"literal\">';document.body.dataset.ok='yes';</script><h1>Café</h1>"
        let rendered = String(decoding: try CompanionHTMLPreviewPolicy.document(source), as: UTF8.self)
        #expect(!(rendered.contains("https://bad.invalid")))
        #expect(rendered.contains("const x = '<base href=\"literal\">'"))
        #expect(rendered.contains("<h1>Café</h1>"))
        #expect(throws: (any Error).self) { try CompanionHTMLPreviewPolicy.document(String(repeating: "x", count: 512 * 1024 + 1)) }
        #expect(CompanionHTMLPreviewPolicy.watchdogSeconds == 5)
    }
    @Test func testRawScriptAndStyleClosingNamesUseHTMLDelimiters() throws {
        let source = "<script>const literal = '</scripture><base href=bad>';const escaped='ok';</ScRiPt ><style>/* </stylesheet><base href=bad> */</STYLE><base href=blocked><h1>Kept</h1>"
        let rendered = String(decoding: try CompanionHTMLPreviewPolicy.document(source), as: UTF8.self)
        #expect(rendered.contains("</scripture><base href=bad>"))
        #expect(rendered.contains("</stylesheet><base href=bad>"))
        #expect(!rendered.contains("href=blocked"))
        #expect(rendered.hasSuffix("<h1>Kept</h1>"))
    }
    @Test func testManyRawElementsAtTheSourceLimitRemainBoundedAndExact() throws {
        let element = "<script>const x='Café';</script><style>/* literal */</style>"
        let source = String(repeating: element, count: CompanionHTMLPreviewPolicy.maximumSourceBytes / element.utf8.count)
        let clock = ContinuousClock(), start = clock.now
        let rendered = try CompanionHTMLPreviewPolicy.document(source)
        #expect(start.duration(to: clock.now) < .seconds(6))
        #expect(rendered.suffix(source.utf8.count) == Data(source.utf8))
    }
    @Test func testFullViewCopiesArePrivateAndNeverDeleteEditsOrLinks() throws {
        let copy = try CompanionHTMLTemporaryCopy.create("<h1>Sample</h1>")
        #expect(copy.removeIfUnchanged())
        let edited = try CompanionHTMLTemporaryCopy.create("<h1>Sample</h1>")
        try Data("edited".utf8).write(to: edited.url)
        #expect(!(edited.removeIfUnchanged()))
        #expect(FileManager.default.fileExists(atPath: edited.url.path))
        try FileManager.default.removeItem(at: edited.url)
        try? FileManager.default.removeItem(at: edited.url.appendingPathExtension("owner"))
        let replaced = try CompanionHTMLTemporaryCopy.create("<h1>Sample</h1>")
        try FileManager.default.removeItem(at: replaced.url)
        try FileManager.default.createSymbolicLink(at: replaced.url, withDestinationURL: URL(fileURLWithPath: "/tmp/never-follow-html-link"))
        #expect(!(replaced.removeIfUnchanged()))
        try FileManager.default.removeItem(at: replaced.url)
        try? FileManager.default.removeItem(at: replaced.url.appendingPathExtension("owner"))
    }
    @Test func testFullViewExpirySweepsOnlyUnchangedOwnedCopies() throws {
        let copy = try CompanionHTMLTemporaryCopy.create("<h1>Expired</h1>")
        CompanionHTMLTemporaryCopy.sweepExpired(now: Date().addingTimeInterval(1000))
        #expect(!(FileManager.default.fileExists(atPath: copy.url.path)))
    }

    @Test func testHTMLSelectionUsesTheDesktopKindAndFilenameRatherThanMIMEHints() {
        for name in ["report.html", "report.HTM", "report.HTML"] {
            #expect(CompanionHTMLPreviewPolicy.isHTML(.init(kind: "text", name: name, mimeType: "text/plain")))
        }
        for content in [
            CompanionContent(kind: "image", name: "claimed.html", mimeType: "image/png"),
            CompanionContent(kind: "pdf", name: "claimed.htm", mimeType: "application/pdf"),
            CompanionContent(kind: "text", name: "report.txt", mimeType: "text/html")
        ] {
            #expect(!CompanionHTMLPreviewPolicy.isHTML(content))
        }
    }

    @Test func testOwnedDocumentRuleIsExactEvenWhenTheURLContainsRegexMetacharacters() throws {
        let url = try #require(URL(string: "clubhouse-html-preview://owned/report.v1?item=a+b"))
        let data = Data(try CompanionHTMLPreviewPolicy.rules(documentURL: url).utf8)
        let rules = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let trigger = try #require(rules[1]["trigger"] as? [String: Any])
        let pattern = try #require(trigger["url-filter"] as? String)
        let exact = try NSRegularExpression(pattern: pattern)
        func matches(_ value: String) -> Bool {
            exact.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
        #expect(matches(url.absoluteString))
        #expect(!matches(url.absoluteString + "&other=1"))
        #expect(!matches(url.absoluteString.replacingOccurrences(of: "report.v1", with: "reportXv1")))
        #expect(!matches("https://outside.invalid/" + url.absoluteString))
        for rule in rules.dropFirst(2) {
            let resourceTypes = (rule["trigger"] as? [String: Any])?["resource-type"] as? [String]
            #expect(resourceTypes == ["image", "font", "media"])
        }
    }

    @Test func testDocumentRemovesSpeculativeLoadsWithoutChangingInlineScriptOrStyleData() throws {
        let hints = "<link rel='preconnect' href='https://outside.invalid'><link rel='modulepreload' href='/code.js'><script type='speculationrules'>{\"prefetch\":[{\"urls\":[\"https://outside.invalid\"]}]}</script>"
        let kept = "<style>.label:before{content:'<meta>'}</style><script>const literal='<link rel=preconnect>';const value=2>1;</script><p title='a > b'>Café</p>"
        let rendered = String(decoding: try CompanionHTMLPreviewPolicy.document(hints + kept), as: UTF8.self)
        #expect(rendered.hasSuffix(kept))
        #expect(!rendered.contains("outside.invalid"))
        #expect(!rendered.contains("/code.js"))
        #expect(!rendered.contains("speculationrules"))
    }

    @Test func testUnterminatedRawElementsKeepOrdinarySourceButSuppressSpeculationRules() throws {
        let ordinary = "<script>const literal='<base href=example>';"
        #expect(String(decoding: try CompanionHTMLPreviewPolicy.document(ordinary), as: UTF8.self).hasSuffix(ordinary))
        let suppressed = "<script type='speculationrules'>{\"prerender\":[\"https://outside.invalid\"]}"
        let rendered = String(decoding: try CompanionHTMLPreviewPolicy.document("<h1>Kept</h1>" + suppressed), as: UTF8.self)
        #expect(rendered.hasSuffix("<h1>Kept</h1>"))
        #expect(!rendered.contains("outside.invalid"))
        #expect(String(decoding: try CompanionHTMLPreviewPolicy.document("<p title='unfinished"), as: UTF8.self).hasSuffix("<p title='unfinished"))
    }

    @Test func testUTF8SourceBudgetAndFullViewSnapshotUseBytesAndPreserveExactSource() throws {
        let source = String(repeating: "é", count: CompanionHTMLPreviewPolicy.maximumSourceBytes / 2)
        #expect(try CompanionHTMLPreviewPolicy.document(source).suffix(source.utf8.count) == Data(source.utf8))
        let copy = try CompanionHTMLTemporaryCopy.create(source)
        defer { copy.removeIfUnchanged() }
        #expect(try Data(contentsOf: copy.url) == Data(source.utf8))
        let permissions = try FileManager.default.attributesOfItem(atPath: copy.url.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
        #expect(throws: CompanionStructuredPreviewError.self) { try CompanionHTMLPreviewPolicy.document(source + "é") }
        #expect(throws: CompanionStructuredPreviewError.self) { try CompanionHTMLTemporaryCopy.create(source + "é") }
    }

    @Test func testFullViewCleanupPreservesAReplacementWithIdenticalBytes() throws {
        let copy = try CompanionHTMLTemporaryCopy.create("<h1>Owned snapshot</h1>")
        let original = copy.url.appendingPathExtension("saved")
        let owner = copy.url.appendingPathExtension("owner")
        defer {
            for url in [copy.url, original, owner] { try? FileManager.default.removeItem(at: url) }
        }
        // Keep the old inode alive so the replacement cannot accidentally reuse it.
        try FileManager.default.moveItem(at: copy.url, to: original)
        try Data(contentsOf: original).write(to: copy.url)
        #expect(!copy.removeIfUnchanged())
        #expect(try Data(contentsOf: copy.url) == Data(contentsOf: original))
        #expect(FileManager.default.fileExists(atPath: owner.path))
    }

    @Test func testFullViewCleanupDoesNotFollowAnOwnerSymlinkOrDeleteItsTarget() throws {
        let copy = try CompanionHTMLTemporaryCopy.create("<h1>Owned snapshot</h1>")
        let owner = copy.url.appendingPathExtension("owner")
        let target = copy.url.appendingPathExtension("unrelated")
        defer {
            for url in [copy.url, owner, target] { try? FileManager.default.removeItem(at: url) }
        }
        let originalOwner = try Data(contentsOf: owner)
        try originalOwner.write(to: target)
        try FileManager.default.removeItem(at: owner)
        try FileManager.default.createSymbolicLink(at: owner, withDestinationURL: target)
        #expect(copy.removeIfUnchanged())
        #expect(try Data(contentsOf: target) == originalOwner)
        #expect(try owner.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
        #expect(!copy.removeIfUnchanged())
    }

    @Test func testExpirySweepPreservesFreshCopiesAndEditedExpiredSnapshots() throws {
        let fresh = try CompanionHTMLTemporaryCopy.create("<h1>Fresh</h1>")
        let edited = try CompanionHTMLTemporaryCopy.create("<h1>Expired</h1>")
        defer {
            for copy in [fresh, edited] {
                try? FileManager.default.removeItem(at: copy.url)
                try? FileManager.default.removeItem(at: copy.url.appendingPathExtension("owner"))
            }
        }
        let ownerURL = edited.url.appendingPathExtension("owner")
        var owner = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: ownerURL)) as? [String: Any])
        owner["expiresAt"] = Date.distantPast.timeIntervalSinceReferenceDate
        try JSONSerialization.data(withJSONObject: owner).write(to: ownerURL)
        try Data("<h1>User edit</h1>".utf8).write(to: edited.url)
        CompanionHTMLTemporaryCopy.sweepExpired()
        #expect(try String(contentsOf: fresh.url, encoding: .utf8) == "<h1>Fresh</h1>")
        #expect(try String(contentsOf: edited.url, encoding: .utf8) == "<h1>User edit</h1>")
        #expect(FileManager.default.fileExists(atPath: ownerURL.path))
    }

    @Test @MainActor func testNormalPreviewServiceServesExactHTMLOnlyForItsSampleTarget() async throws {
        let service = CompanionPreviewService()
        for (name, source) in CompanionHTMLSamplePages.sources {
            let content = try await service.content(.file("/synthetic/" + name), target: CompanionPreviewService.target)
            #expect(content.name == name)
            #expect(content.kind == "text")
            #expect(content.mimeType == "text/html")
            #expect(content.size == source.utf8.count)
            #expect(content.text == source)
            #expect(content.permitsScriptedHTML)
            #expect(CompanionHTMLPreviewPolicy.isHTML(content))
        }
        let unrelated = try await service.content(.file("a-cdn-chart.html"), target: CompanionPreviewService.sleepingTarget)
        #expect(unrelated.mimeType == "text/plain")
        #expect(unrelated.text != CompanionHTMLSamplePages.sources["a-cdn-chart.html"])
    }
}

struct CompanionHTMLThumbnailMetadataTests {
    private typealias Metadata = CompanionHTMLThumbnailMetadata
    /// The shape of the page that showed as tiny unstyled text on white.
    private static let shell = """
    <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="theme-color" content="#04070d"><meta name="color-scheme" content="dark">
    <title>Agents Wrapped 2026</title><link rel="stylesheet" href="show.css"></head>
    <body><span>Agents / 2026</span><button>Chapters</button><div>15.95B</div><script src="app.js"></script></body></html>
    """

    @Test func testExternalShellIsReadWithoutRunningIt() {
        let page = Metadata(Self.shell)
        #expect(page.title == "Agents Wrapped 2026" && page.colorScheme == .dark)
        #expect(page.themeColor(dark: true) == .init("#04070d") && page.themeColor(dark: false) == .init("#04070d"))
        #expect(page.localStylesheets == ["show.css"] && !page.hasUnavailableStylesheet)
        #expect(page.hasExternalScript && !page.hasInlineStyle && !page.isBodyEmpty)
        #expect(page.needsFallback(loadedStylesheets: 0) && !page.needsFallback(loadedStylesheets: 1))
    }

    @Test(arguments: [
        // (source, falls back with no sheets, falls back with one)
        ("<style>p{color:red}</style><link rel=stylesheet href=a.css><script src=a.js></script><p>Styled</p>", false, false),
        ("<p>Plain page, nothing missing</p>", false, false),
        ("<p>Plain page</p><script>let a = 1</script>", false, false),
        ("<div id='root'></div><script src='app.js'></script>", true, true),
        ("<div id='app'> </div><noscript>Enable JavaScript</noscript><script>boot()</script>", true, true),
        ("<link rel=stylesheet href=a.css><div id=root></div><script type=module src=app.js></script>", true, true),
        ("<link rel=stylesheet href='https://cdn.invalid/a.css'><h1>Remote</h1>", true, false),
        ("<link rel=stylesheet href='../a.css'><h1>Outside</h1>", true, false),
        ("<h1>Styled by script</h1><script src='https://cdn.invalid/t.js'></script>", true, false),
        ("<style>@import url(https://cdn.invalid/a.css);</style><link rel=stylesheet href=a.css><h1>Imports</h1>", true, false),
        ("<div id=root></div><script type='application/ld+json'>{}</script>", false, false),
        ("<!-- <style>p{}</style> --><template><style>p{}</style><p>x</p></template><div></div><script src=a.js></script>", true, true)
    ])
    func testFallbackIsOnlyForPagesWithoutAUsableLook(_ source: String, _ alone: Bool, _ styled: Bool) {
        let page = Metadata(source)
        #expect(page.needsFallback(loadedStylesheets: 0) == alone, "\(source)")
        #expect(page.needsFallback(loadedStylesheets: 1) == styled, "\(source)")
    }

    @Test func testColorSchemeAndThemeColorAreStrictAllowlists() {
        for scheme in Metadata.ColorScheme.allCases {
            #expect(Metadata("<META NAME='Color-Scheme' CONTENT=' \(scheme.rawValue.uppercased()) '>").colorScheme == scheme)
        }
        for bad in ["", "normal", "dark;background:red", "dark\"><script>", "dark light dark", "url(https://x.invalid)", "dark&quot;&gt;&lt;script&gt;"] {
            #expect(Metadata("<meta name=color-scheme content='\(bad)'>").colorScheme == nil, "\(bad)")
        }
        #expect(Metadata.ThemeColor("#abc") == Metadata.ThemeColor("#AABBCC"))
        for bad in ["", "#", "#12", "#1234", "#12345", "#1234567", "#12345g", "#+12345", "red", "rgb(0,0,0)", "04070d", "#04070d;", "url(#123456)", "#１２３"] {
            #expect(Metadata.ThemeColor(bad) == nil, "\(bad)")
        }
        #expect(Metadata.ThemeColor("#04070d")?.isDark == true && Metadata.ThemeColor("#ffd400")?.isDark == false)
        let paired = Metadata("<meta name=theme-color content=#fff media='(prefers-color-scheme: light)'><meta name=theme-color content=#000 media='(prefers-color-scheme:dark)'><meta name=theme-color content=#f00 media='print'>")
        #expect(paired.themeColor(dark: true) == .init("#000") && paired.themeColor(dark: false) == .init("#fff"))
    }

    @Test func testTextInsideCodeCommentsAndQuotesIsNeverMetadata() {
        let hidden = """
        <script>const a = '<meta name=color-scheme content=dark><title>Script</title><link rel=stylesheet href=a.css>'</script>
        <style>/* <meta name=theme-color content=#000> */</style><!-- <title>Comment</title><meta name=color-scheme content=dark> -->
        <template><title>Template</title></template><p title="<meta name=color-scheme content=dark>">x</p><svg><title>Icon</title></svg><textarea><title>Field</title></textarea>
        """
        let page = Metadata(hidden)
        #expect(page.title == nil && page.colorScheme == nil && page.themeColor(dark: true) == nil && page.localStylesheets.isEmpty && !page.hasInlineStyle)
        #expect(Metadata(hidden + "<title>Real</title>").title == "Real")
    }

    @Test func testTitleIsBoundedPlainText() {
        #expect(Metadata("<title>\n  Q1 &amp; Q2 \t&#8211; caf&#xE9; &amp;lt; </title>").title == "Q1 & Q2 – café &lt;")
        #expect(Metadata("<title>a\u{202E}b\u{0}\u{7}\u{2066}c</title>").title == "abc")
        #expect(Metadata("<title><img src=x onerror=alert(1)></title>").title == "<img src=x onerror=alert(1)>", "Shown as text, never as markup")
        #expect(Metadata("<title>&#0;&#xD800;&#99999999;&bogus; &</title>").title?.contains("&bogus; &") == true)
        #expect(Metadata("<title> \n </title>").title == nil)
        let long = Metadata("<title>" + String(repeating: "long ", count: 5000) + "</title>").title
        #expect((long?.count ?? 0) <= Metadata.titleLength && long?.hasSuffix("…") == true)
        let marks = Metadata("<title>a" + String(repeating: "\u{301}", count: 5000) + "</title>").title
        #expect((marks?.unicodeScalars.count ?? .max) <= Metadata.titleLength * 4)
    }

    @Test func testStylesheetLinksKeepOnlyNearbyCSS() {
        let page = Metadata("""
        <link rel="Preload StyleSheet" href="a.css?v=2#x"><link rel=stylesheet href="css/my%20b.css"><link rel=stylesheet href=a.css>
        <link rel="alternate stylesheet" href=alt.css><link rel=stylesheet media=print href=print.css><link rel=icon href=i.css>
        """)
        #expect(page.localStylesheets == ["a.css", "css/my b.css"] && !page.hasUnavailableStylesheet)
        for href in ["../a.css", "/a.css", "//h/a.css", "https://h.invalid/a.css", "file:///a.css", "data:text/css,p{}", "a.js", "a.css.html", "%2e%2e/a.css", "a%2fb.css", "document", "a.css:12"] {
            let refused = Metadata("<link rel=stylesheet href='\(href)'>")
            #expect(refused.localStylesheets.isEmpty && refused.hasUnavailableStylesheet, "\(href)")
        }
        let many = Metadata((0..<50).map { "<link rel=stylesheet href=\($0).css>" }.joined())
        #expect(many.localStylesheets == ["0.css", "1.css", "2.css", "3.css"])
    }

    @Test func testMalformedAndHostileSourcesEndQuickly() {
        let size = CompanionHTMLPreviewPolicy.maximumSourceBytes
        let clock = ContinuousClock(), start = clock.now
        for unit in ["<", "<!--", "</", "<meta ", "<meta content='", "<title>", "</title", "<a b=", "<svg>", "&", "<title>&", "<template>", "<style>{", "=\"'", "<meta name=theme-color content=#000>"] {
            _ = Metadata(String(repeating: unit, count: size / unit.utf8.count))
        }
        #expect(start.duration(to: clock.now) < .seconds(30))
        #expect(Metadata(String(repeating: "x", count: size + 1)) == Metadata(""))
        for cut in Self.shell.indices { _ = Metadata(String(Self.shell[..<cut])) }
    }

    @Test func testDocumentRestoresOnlyTheAllowlistedColorScheme() throws {
        func rendered(_ source: String) throws -> String { String(decoding: try CompanionHTMLPreviewPolicy.document(source), as: UTF8.self) }
        let page = try rendered(Self.shell)
        #expect(page.contains("<meta name=\"color-scheme\" content=\"dark\">"))
        #expect(!page.contains("theme-color") && !page.contains("minimum-scale"))
        let hostile = try rendered("""
        <meta http-equiv=refresh content='0;url=https://bad.invalid'><meta http-equiv=Content-Security-Policy content="script-src *"><base href=https://bad.invalid>
        <meta name=color-scheme content='dark" http-equiv="refresh'><meta name=color-scheme http-equiv=refresh content='light'><p>x</p>
        """)
        #expect(!hostile.contains("http-equiv") && !hostile.contains("bad.invalid") && !hostile.contains("script-src"))
        #expect(hostile.contains("<meta name=\"color-scheme\" content=\"light\">"))
    }

    @Test func testCardPolicyHasNoScriptsAndOnlyItsOwnStylesheets() throws {
        let origin = CompanionHTMLSiblingOrigin()
        for (csp, styles, sandbox) in [(CompanionHTMLPreviewPolicy.thumbnailCSP(stylesheets: nil), "style-src 'unsafe-inline'", "sandbox allow-scripts"),
                              (CompanionHTMLPreviewPolicy.thumbnailCSP(stylesheets: origin), "style-src 'unsafe-inline' " + origin.value, "sandbox")] {
            #expect(csp.components(separatedBy: "; ") == [
                "default-src 'none'", "script-src 'none'", styles, "img-src data: blob:", "font-src data: blob:", "media-src data: blob:", "connect-src 'none'",
                "frame-src 'none'", "child-src 'none'", "worker-src 'none'", "object-src 'none'", "base-uri 'none'", "form-action 'none'", sandbox])
        }
        let data = Data(try CompanionHTMLPreviewPolicy.rules(documentURL: origin.documentURL, siblings: origin, scope: .stylesheetsOnly).utf8)
        let rules = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(rules.count == 5 && (rules[0]["action"] as? [String: String])?["type"] == "block")
        #expect((rules[4]["trigger"] as? [String: Any])?["resource-type"] as? [String] == ["style-sheet"])
        #expect(!String(decoding: data, as: UTF8.self).contains("script"))
    }
}
