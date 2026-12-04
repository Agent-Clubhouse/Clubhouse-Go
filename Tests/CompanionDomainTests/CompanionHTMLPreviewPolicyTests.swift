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
}
