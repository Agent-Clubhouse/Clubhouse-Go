import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Test(arguments: [
    (CompanionContentReference.file("file:///Users/masonallen/source/wrapped-2026/reports/comps/index.html"),
     "index.html", "…/reports/comps" as String?),
    (.link("file://localhost/Users/masonallen/Reports/My%20report.html"), "My report.html", "Reports"),
    (.file("FILE://LOCALHOST/Users/masonallen/report.html"), "report.html", nil),
    (.file("file:///tmp/%E2%9C%93.html"), "✓.html", "tmp"),
    (.file("file:///tmp/%FF%ZZ.html"), "%FF%ZZ.html", "tmp"),
    (.file("/.config/clubhouse/session-store.db"), "session-store.db", ".config/clubhouse"),
    (.file(#"C:\Users\river\reports\index.html"#), "index.html", "…/river/reports"),
    (.link("file:///C:/work/reports/index.html#L10-L20"), "index.html#L10-L20", "…/work/reports"),
    (.file(#"\\server\share\reports\"#), "reports/", "server/share"),
    (.file("Sources/Companion/Conversation.swift:42"), "Conversation.swift:42", "Sources/Companion"),
    (.link("./Sources/Conversation.swift#L10-L20"), "Conversation.swift#L10-L20", "Sources"),
    (.file("c-inline-report.html"), "c-inline-report.html", nil),
    (.file("literal%20filename.txt"), "literal%20filename.txt", nil),
    (.file("/tmp/archive/"), "archive/", "tmp"),
    (.file("/"), "/", nil),
    (.file(""), "File", nil),
    (.link("file://"), "File", nil),
    (.image("remote.png"), "View image", nil),
    (.localImage("local"), "View image", nil)
])
func contentChipDisplayPath(reference: CompanionContentReference, title: String, directory: String?) {
    let display = reference.displayPath
    #expect(display.title == title)
    #expect(display.directory == directory)
}

@Test func manualEndpointSupportsIPHostnameIPv6AndExplicitHTTPS() throws {
    for address in ["192.168.1.20:4321", "https://192.168.1.20:4321/"] {
        let endpoint = try AnnexEndpoint.manual(address: address, port: "")
        #expect(endpoint.host == "192.168.1.20" && endpoint.port == 4321)
    }
    #expect(try AnnexEndpoint.manual(address: "desktop.local", port: "4321").host == "desktop.local")
    #expect(try AnnexEndpoint.manual(address: "[fd00::1]:4321", port: "").host == "fd00::1")
    #expect(try AnnexEndpoint.manual(address: "desktop.tail.ts.net", port: "4321").route == .tailscale)
}
@Test func manualEndpointRejectsCredentialsPathsQueriesAndAmbiguousPorts() {
    for address in ["http://desktop:4321", "https://user:secret@desktop:4321", "desktop:4321/path", "desktop:4321?token=x", "desktop:4321#x", "desktop:0", "desktop:99999", "desktop", "", "desktop%2elocal:4321"] {
        #expect(throws: (any Error).self) { try AnnexEndpoint.manual(address: address, port: "") }
    }
    #expect(throws: (any Error).self) { try AnnexEndpoint.manual(address: "desktop:4321", port: "9876") }
    #expect(throws: (any Error).self) { try AnnexEndpoint.manual(address: "desktop:99999", port: "4321") }
}
@Test func discoveredNamesAndTXTDoNotCreateTrust() throws {
    let host = try AnnexDiscoveredHost(id: "hint", name: "Untrusted desktop", host: "desktop.local.", port: 4321,
                                     txt: ["fingerprint": Data("forged".utf8), "pairingPort": Data("9999".utf8)])
    #expect(host.endpoint.port == 4321)
    #expect(host.identityFingerprintHint == "forged")
    #expect(throws: (any Error).self) { try TrustedAnnexHost(endpoint: host.endpoint, verifiedHostID: host.identityFingerprintHint!, verifiedCertificatePin: .init(sha256: String(repeating: "a", count: 64))) }
}
@Test func contentCandidatesNeverTurnRemoteURLsIntoAutomaticLoads() {
    let files = CompanionContentReference.files(in: "`src/a.swift` [image](https://evil.test/x.png) `//evil/share` [file](src/b.txt) `src/a.swift`")
    #expect(files == [.file("src/a.swift"), .link("src/b.txt")])
    #expect(CompanionContentReference.files(in: "`README.md`") == [.file("README.md")])
    #expect(!CompanionContentReference.validMediaReference("../../secret.png"))
    #expect(CompanionContentReference.validMediaReference(String(repeating: "a", count: 64) + ".png"))
}
@Test(arguments: ["v0.43.0-beta.10", "v1.2.3", "0.43.0", "1.2.3-rc.1+build.5", "notes.10", "#4316", "a1b2c3d4e5f6", "9f1e2678a996aacc71bf88fd2cfad6d07978b8a9"])
func versionsTagsIssueRefsAndHashesInCodeSpansNeverBecomeFileChips(text: String) {
    // A bare code span with no path separator is a file candidate only when its extension names a file type.
    #expect(CompanionContentReference.files(in: "Released `\(text)` today") == [])
}
@Test func realFileNamesInCodeSpansStillBecomeChips() {
    #expect(CompanionContentReference.files(in: "`file.md` `notes.txt` `archive.tar.gz` `data.v2` `src/v1.2/config.json`")
        == [.file("file.md"), .file("notes.txt"), .file("archive.tar.gz"), .file("data.v2"), .file("src/v1.2/config.json")])
}
@Test func imageReferencesSurvivePartialToolUpdatesButRejectUntrustedPaths() {
    var projector = CompanionChatProjector()
    let ref = String(repeating: "a", count: 64) + ".png"
    func event(_ seq: Int64, _ data: [String: AnnexJSON]) -> AnnexJSON {
        .object(["sessionId": .string("session"), "seq": .integer(seq), "type": .string("tool_call_update"), "data": .object(data)])
    }
    projector.apply(event(1, ["toolCallId": .string("tool"), "media": .array([.object(["mediaRef": .string(ref)]), .object(["mediaRef": .string("/secret")]), .object(["uri": .string("https://example.test/pixel")])])]))
    projector.apply(event(2, ["toolCallId": .string("tool"), "status": .string("completed")]))
    guard case .tool(let tool) = projector.items.first else { Issue.record("Missing tool"); return }
    #expect(tool.images == [.image(ref)])
    #expect(tool.state == .completed)
}

@Test func sharedDesktopFileDetectionCandidates() throws {
    for row in try ContractFixtures.cases("chat-file-detection.json") {
        let input = try #require(row["input"]?.string)
        let expected = row["chips"].arrayValue.compactMap(\.string)
        let actual = CompanionContentReference.files(in: input).map { reference in
            reference.markdownLineTarget?.reference.label ?? reference.label
        }
        #expect(actual == expected, "Desktop detection parity: \(input)")
        if !input.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "\\" }) {
            #expect(CompanionContentReference.files(in: "`\(input)`").map(\.label) == expected,
                    "Bare filename rules also apply to code spans: \(input)")
        }
    }
}
