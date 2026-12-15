import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@Suite(.serialized) struct CompanionHTMLPreviewPolicyTests {
    #if !DEBUG
    @Test func testReleaseEnablesLocalHTMLWithRemoteContentUnconditionallyOff() throws {
        #expect(CompanionHTMLPreviewPolicy.enabled)
        #expect(!CompanionHTMLPreviewPolicy.remoteContentEnabled)
        #expect(!CompanionHTMLPreviewPolicy.csp(remote: true).contains("https:"))
        #expect(CompanionHTMLPreviewPolicy.csp(remote: true).contains("connect-src 'none'"))
        let url = URL(string: "clubhouse-html-preview://release-test/document")!
        let rules = try JSONSerialization.jsonObject(with: Data(CompanionHTMLPreviewPolicy.rules(remote: true, documentURL: url).utf8)) as! [[String: Any]]
        #expect(rules.count == 4)
        #expect(!rules.contains { (($0["trigger"] as? [String: Any])?["url-filter"] as? String) == "^https?://" })
    }
    #endif
    @Test func testDefaultAndRemoteCSPKeepSandboxAndInteractionGuards() {
        let blocked = CompanionHTMLPreviewPolicy.csp(remote: false)
        #expect(blocked.contains("script-src 'unsafe-inline'"))
        #expect(blocked.contains("style-src 'unsafe-inline'"))
        #expect(blocked.contains("connect-src 'none'"))
        for remote in [false, true] {
            let csp = CompanionHTMLPreviewPolicy.csp(remote: remote)
            for directive in ["sandbox allow-scripts", "frame-src 'none'", "worker-src 'none'", "object-src 'none'", "base-uri 'none'", "form-action 'none'"] { #expect(csp.contains(directive)) }
            for denied in ["allow-same-origin", "unsafe-eval", "ws:", "wss:", "file:"] { #expect(!(csp.contains(denied))) }
        }
    }
    @Test func testRuleListsBlockAllBeforeSpecificOwnedAndResourceExceptions() throws {
        let url = URL(string: "clubhouse-html-preview://sample/document")!
        for remote in [false, true] {
            let rules = try JSONSerialization.jsonObject(with: Data(CompanionHTMLPreviewPolicy.rules(remote: remote, documentURL: url).utf8)) as! [[String: Any]]
            #expect((rules[0]["trigger"] as? [String: String])?["url-filter"] == ".*")
            #expect((rules[0]["action"] as? [String: String])?["type"] == "block")
            #expect(!CompanionHTMLPreviewPolicy.remoteContentEnabled)
            #expect(rules.count == 4) // deny all; exact owned document; separate embedded data and blob rules
            #expect(!rules.contains { (($0["trigger"] as? [String: Any])?["url-filter"] as? String) == "^https?://" })
            #expect(!CompanionHTMLPreviewPolicy.csp(remote: remote).contains("https:"))
        }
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
    @Test @MainActor func testRememberedGrantsBindHostProjectCanonicalFileAndRevokeLiveObservation() {
        let suite = "html-consent-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CompanionHTMLConsentStore(defaults: defaults)
        let file = CompanionHTMLIdentity(hostID: "host-a", pairingScope: "pairing-a", projectID: "project-a", desktopPath: "/docs/report.html")
        let otherHost = CompanionHTMLIdentity(hostID: "host-b", pairingScope: "pairing-a", projectID: "project-a", desktopPath: "/docs/report.html")
        let sibling = CompanionHTMLIdentity(hostID: "host-a", pairingScope: "pairing-a", projectID: "project-a", desktopPath: "/docs/other.html")
        #expect(!(store.permits(file))); store.remember(file, scope: .file)
        #expect(store.permits(file)); #expect(!(store.permits(otherHost))); #expect(!(store.permits(sibling)))
        store.remember(file, scope: .project); #expect(store.permits(sibling))
        let restored = CompanionHTMLConsentStore(defaults: defaults)
        #expect(restored.permits(file))
        #expect(!restored.permits(CompanionHTMLIdentity(hostID: "host-a", pairingScope: "replacement-pairing", projectID: "project-a", desktopPath: "/docs/report.html")))
        restored.revoke(file)
        #expect(!(restored.permits(file))); #expect(!(restored.permits(sibling)))
        let persisted = defaults.dictionaryRepresentation().description
        #expect(!(persisted.contains("/docs/"))); #expect(!(persisted.contains("report.html")))
        #expect(CompanionHTMLIdentity(hostID: "host", pairingScope: "pairing-a", projectID: "project", desktopPath: nil).fileID == nil)
    }
    @Test func testHTMLIdentityHashesMatchExactSHA256VectorsAcrossCryptoBackends() {
        let identity = CompanionHTMLIdentity(hostID: "host-a", pairingScope: "pairing-a", projectID: "project-a", desktopPath: "/docs/report.html")
        #expect(identity.projectID == "7b41bf6441a81b7a839275dcf90e964c5c6c99b417aa8e68f0feac4b029ea535")
        #expect(identity.fileID == "b85e834b026d58dceb8e2d865aef899b3770236b32882161854475ff16cbdc5c")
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
        for remote in [false, true] {
            let data = Data(try CompanionHTMLPreviewPolicy.rules(remote: remote, documentURL: url).utf8)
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
        let rawPermissions = try FileManager.default.attributesOfItem(atPath: copy.url.path)[.posixPermissions]
        let permissions = (rawPermissions as? NSNumber)?.intValue ?? (rawPermissions as? Int)
        #expect(permissions == 0o600)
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

    @Test @MainActor func testStoredConsentCannotEnableRemoteLoadsAndForgetPreservesUnrelatedGrants() throws {
        let suite = "html-disabled-consent-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CompanionHTMLConsentStore(defaults: defaults)
        let file = CompanionHTMLIdentity(hostID: "host", pairingScope: "pair", projectID: "project", desktopPath: "/report.html")
        let noFile = CompanionHTMLIdentity(hostID: "host", pairingScope: "pair", projectID: "project", desktopPath: nil)
        store.remember(noFile, scope: .file)
        #expect(store.grants.isEmpty)
        store.remember(file, scope: .file)
        store.remember(file, scope: .file)
        store.remember(file, scope: .project)
        #expect(store.grants.count == 2)
        let grant = try #require(store.grants.first { $0.scope == .file })
        #expect(grant.id == "file:" + (try #require(file.fileID)))
        store.forget(grant)
        #expect(store.grants.map(\.scope) == [.project])
        let restored = CompanionHTMLConsentStore(defaults: defaults)
        #expect(restored.permits(file))
        #expect(!CompanionHTMLPreviewPolicy.remoteContentEnabled)
        #expect(CompanionHTMLPreviewPolicy.csp(remote: restored.permits(file)) == CompanionHTMLPreviewPolicy.csp(remote: false))
    }

    @Test @MainActor func testInvalidStoredGrantsFailClosedAndValidGrantsStayBounded() throws {
        let suite = "html-invalid-consent-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "companion.htmlRemoteGrants.v1"
        defaults.set(Data("not-json".utf8), forKey: key)
        #expect(CompanionHTMLConsentStore(defaults: defaults).grants.isEmpty)
        let invalid = ["/report.html", String(repeating: "g", count: 64)]
        let records = invalid.map { CompanionHTMLConsentStore.Grant(scope: .file, identifier: $0) } + (0..<205).map {
            CompanionHTMLConsentStore.Grant(scope: .project, identifier: String(format: "%064x", $0))
        }
        defaults.set(try JSONEncoder().encode(records), forKey: key)
        let store = CompanionHTMLConsentStore(defaults: defaults)
        #expect(store.grants.count == 200)
        #expect(store.grants == Array(records.dropFirst(invalid.count).prefix(200)))
        let file = CompanionHTMLIdentity(hostID: "other", pairingScope: "pair", projectID: "project", desktopPath: "/report.html")
        store.remember(file, scope: .file)
        #expect(!store.permits(file))
        #expect(store.grants.count == 200)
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
