import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor struct CompanionAgentArtifactTests {
    typealias Policy = CompanionAgentArtifactPolicy
    typealias Fixture = CompanionAgentArtifactFixture
    typealias A = AnnexAgentArtifact

    @Test func schemePolicyIsExactAndNeverForwardsUnknownPathsOrOrigins() throws {
        let policy = Policy(), other = Policy()
        #expect(policy.host.count == 40)
        #expect(policy.host.hasSuffix(".invalid"))
        #expect(policy.host != other.host)
        #expect(policy.nonce != other.nonce)
        #expect(policy.resource(policy.entryURL, method: "GET") == "index.html")
        #expect(policy.resource(policy.entryURL, method: "POST") == nil)
        #expect(policy.resource(policy.entryURL, method: nil) == nil)
        #expect(policy.resource(other.entryURL, method: "GET") == nil)
        for url in ["https://\(policy.host)/app.js", "file:///index.html", "data:text/html,example",
                    "clubhouse-artifact://user@\(policy.host)/app.js", "clubhouse-artifact://\(policy.host):123/app.js",
                    policy.origin+"app.js?x=1", policy.origin+"%61pp.js", policy.origin+"../app.js",
                    policy.origin+"chart.svg", policy.origin+"other.html", policy.origin+"dir//x.js"] {
            #expect(policy.resource(try #require(URL(string: url)), method: "GET") == nil)
        }
        let script = try #require(URL(string: policy.origin+"bundle/app.js"))
        #expect(policy.resource(script, method: "GET") == "bundle/app.js")
        let rules = try policy.rules()
        #expect(rules.contains("block"))
        #expect(!rules.contains("https:"))
        #expect(!rules.contains("http:"))
    }

    @Test func proxyUsesVerifiedBytesAndSyntheticHeadersOnly() throws {
        let policy = Policy()
        let files = Fixture.files(id: "tides", version: 1)
        let manifest = try Fixture.manifest(id: "tides", version: 1, files: files)
        let snapshot = try CompanionAgentArtifactSnapshot(manifest: manifest, files: files)
        let csp = try Policy.csp(scripts: [], styles: [], sameOrigin: true)
        for file in manifest.entries {
            var request = URLRequest(url: try #require(URL(string: policy.origin + file.name)))
            request.setValue("Bearer fixture-token", forHTTPHeaderField: "Authorization")
            request.setValue("secret=host-cookie", forHTTPHeaderField: "Cookie")
            request.setValue("https://host.invalid/Users/agent/private", forHTTPHeaderField: "Referer")
            let (response, data) = try #require(policy.response(for: request, snapshot: snapshot, csp: csp))
            #expect(response.url == request.url)
            #expect(data == files[file.name])
            #expect(response.value(forHTTPHeaderField: "Content-Type") == file.contentType)
            #expect(response.value(forHTTPHeaderField: "Content-Security-Policy") == csp)
            #expect(response.value(forHTTPHeaderField: "X-Content-Type-Options") == "nosniff")
            #expect(response.value(forHTTPHeaderField: "Referrer-Policy") == "no-referrer")
            #expect(response.value(forHTTPHeaderField: "Cache-Control") == "no-store")
            #expect(response.value(forHTTPHeaderField: "X-DNS-Prefetch-Control") == "off")
            for header in ["Authorization", "Referer", "Cookie", "Set-Cookie", "ETag", "Access-Control-Allow-Origin"] {
                #expect(response.value(forHTTPHeaderField: header) == nil)
            }
            request.httpMethod = "POST"
            #expect(policy.response(for: request, snapshot: snapshot, csp: csp) == nil)
        }
        for path in ["missing.js", "chart.svg", "../app.js"] {
            let request = URLRequest(url: try #require(URL(string: policy.origin + path)))
            #expect(policy.response(for: request, snapshot: snapshot, csp: csp) == nil)
        }
    }

    @Test func nonceAndClosedMessageVocabulary() throws {
        let policy = Policy()
        let get = #"{"op":"get","key":"name"}"#
        func message(_ nonce: String, _ fields: String) -> String { #"{"nonce":"\#(nonce)",\#(fields)}"# }
        let operation = #""operation":\#(get)"#
        #expect(try policy.message(message(policy.nonce, operation)) == .worksheet(.get("name")))
        #expect(throws: AnnexTransportError.self) { try policy.message(message(Policy().nonce, operation)) }
        #expect(throws: AnnexTransportError.self) { try policy.message(message(policy.nonce, operation + #","artifactId":"other""#)) }
        for unsafe in ["javascript:alert(1)", "file:///private", "data:text/html,hey", "blob:https://test.invalid/id",
                       "http://test.invalid", "https://name:password@test.invalid", "https:///missing", "//other.invalid/a"] {
            #expect(Policy.external(unsafe) == nil)
            #expect(throws: AnnexTransportError.self) { try policy.message(message(policy.nonce, #""link":"\#(unsafe)""#)) }
        }
        let safe = try #require(URL(string: "https://example.org/path?q=1"))
        #expect(try policy.message(message(policy.nonce, #""link":"\#(safe.absoluteString)""#)) == .link(safe))
        #expect(try policy.message(message(policy.nonce, #""remote":true"#)) == .remote)
    }

    @Test func strictCSPAndRemoteIndication() throws {
        let csp = try Policy.csp(scripts: ["abc"], styles: ["abc"], sameOrigin: true)
        let hash = "'sha256-ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0='"
        #expect(csp.contains("script-src 'self' \(hash); script-src-attr 'none'"))
        #expect(csp.contains("style-src 'self' \(hash); style-src-elem 'self' \(hash); style-src-attr 'unsafe-inline'"))
        #expect(!csp.contains("unsafe-eval"))
        #expect(csp.components(separatedBy: "'unsafe-inline'").count == 2)
        for directive in ["default-src 'none'", "img-src 'self' data: blob:", "frame-ancestors 'none'", "connect-src 'self'",
                          "font-src 'self'", "child-src 'none'", "worker-src 'none'", "object-src 'none'", "base-uri 'none'",
                          "frame-src 'none'", "form-action 'none'", "sandbox allow-scripts allow-same-origin"] {
            #expect(csp.contains(directive))
        }
        #expect(throws: AnnexTransportError.responseTooLarge) { try Policy.csp(scripts: Array(repeating: "", count: 513), styles: [], sameOrigin: false) }
        for external in ["<img src='https://example.com/a'>", "url(//example.org/p)", "fetch('http://example.org/')", "//host.test/file.js",
                         "fetch('//localhost:4000/list')", "url(//[::1]/a)", "http://intranet", "//127.0.0.1"] {
            #expect(Policy.containsRemoteURL(Data(external.utf8)))
        }
        for local in [#"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">"#,
                      "fetch('./data.json')", "const size=10; // a comment", "//TODO", "  //note: redraw", "data:image/png;base64,AA"] {
            #expect(!Policy.containsRemoteURL(Data(local.utf8)))
        }
    }

    @Test func verifiedSnapshotAndTitleFallback() throws {
        #expect(CompanionAgentArtifactSnapshot.title("  ") == "Untitled Artifact")
        #expect(CompanionAgentArtifactSnapshot.title("  \(UUID().uuidString.lowercased())  ") == "Untitled Artifact")
        #expect(CompanionAgentArtifactSnapshot.title("  Field notes\n") == "Field notes")
        for id in ["tides", "orbit"] {
            let files = Fixture.files(id: id, version: 1)
            let manifest = try Fixture.manifest(id: id, version: 1, files: files)
            let result = try CompanionAgentArtifactSnapshot(manifest: manifest, files: files)
            #expect(!result.declaresRemoteContent)
            #expect(result.files.count == (id == "tides" ? 4 : 1))
            for entry in manifest.entries {
                var poisoned = files
                poisoned[entry.name] = Data(repeating: 0, count: entry.bytes)
                #expect(throws: AnnexTransportError.malformedResponse) {
                    try CompanionAgentArtifactSnapshot(manifest: manifest, files: poisoned)
                }
            }
            var extra = files
            extra["hidden.js"] = Data()
            #expect(throws: AnnexTransportError.malformedResponse) { try CompanionAgentArtifactSnapshot(manifest: manifest, files: extra) }
        }
    }

    @Test func worksheetPreviewPagesRevisionsAndIsolation() async throws {
        let service = CompanionPreviewService()
        let store = CompanionStore(service: service)
        store.start()
        defer { store.shutdown() }
        let target = CompanionPreviewService.target
        let scope = try #require(store.agentArtifactScope(for: target))
        let listing = try await store.agentArtifacts(scope)
        #expect(listing.map(\.id) == ["tides", "orbit"])
        let item = try #require(listing.first)
        let v1 = try await store.agentArtifactSnapshot(scope, id: item.id, version: 1, expectedDigest: nil)
        let v2 = try await store.agentArtifactSnapshot(scope, id: item.id, version: 2, expectedDigest: item.latest.digest)
        #expect(v1.files["data.json"] != v2.files["data.json"])
        await #expect(throws: AnnexTransportError.malformedResponse) {
            try await store.agentArtifactSnapshot(scope, id: item.id, version: 1, expectedDigest: item.latest.digest)
        }
        func data(_ op: A.Operation, id: String = "tides") async throws -> AnnexJSON {
            try await store.agentArtifactData(op, scope: scope, id: id)
        }
        let value: AnnexJSON = .object(["color": .string("indigo"), "count": .integer(5)])
        #expect(try await data(.get("x"))["exists"] == .bool(false))
        #expect(try await data(.set("x", value))["revision"] == .integer(1))
        #expect(try await data(.get("x"))["value"] == value)
        #expect(try await data(.get("x"), id: "orbit")["exists"] == .bool(false))
        #expect(try await data(.set("xy", .null))["exists"] == .bool(true))
        #expect(try await data(.delete("x"))["dataRevision"] == .integer(3))
        let page = try await data(.list(prefix: "x", limit: 1))
        #expect(page["cursor"] == .string("x"))
        #expect(page["keys"] == .array([.object(["key": .string("x"), "revision": .integer(3), "deleted": .bool(true)])]))
        let last = try await data(.list(prefix: "x", cursor: "x", limit: 1))
        #expect(last["cursor"] == .null)
        service.previewArtifactChange("tides", action: .cleared)
        #expect(try await data(.get("xy"))["clearGeneration"] == .integer(1))
        #expect(try await data(.list())["keys"] == .array([]))
        let wrongRegistration = CompanionAgentArtifactScope(target: target, transportID: UUID(), epoch: scope.epoch)
        await #expect(throws: AnnexTransportError.disconnected) { try await store.agentArtifacts(wrongRegistration) }
    }

    @Test func fixtureRejectsExcessKeysAndFiveMiBStoreWithoutCommitting() throws {
        var fixture = Fixture()
        for index in 0..<A.caps.keys {
            _ = try fixture.request(.data(id: "orbit", operation: .set("row-\(index)", .integer(1))))
        }
        #expect(throws: AnnexTransportError.commandTooLarge) {
            try fixture.request(.data(id: "orbit", operation: .set("overflow", .integer(2))))
        }
        _ = try fixture.request(.data(id: "orbit", operation: .set("row-0", .integer(3))))
        let value = AnnexJSON.string(String(repeating: "x", count: A.caps.valueBytes - 2))
        for index in 0..<19 {
            _ = try fixture.request(.data(id: "tides", operation: .set("k\(index)", value)))
        }
        #expect(throws: AnnexTransportError.commandTooLarge) {
            try fixture.request(.data(id: "tides", operation: .set("overflow", value)))
        }
        guard case .data(let row) = try fixture.request(.data(id: "tides", operation: .get("overflow"))).0 else {
            throw AnnexTransportError.malformedResponse
        }
        #expect(row["exists"] == .bool(false))
        #expect(row["dataRevision"] == .integer(19))
    }

    @Test func liveSocketMulticastFiltersAndTerminalDeletion() async throws {
        let root = "/api/v1/mobile/agent-artifacts"
        let block: AnnexJSON = .object(["version": .integer(1), "enabled": .bool(true), "listPath": .string(root),
            "manifestPath": .string(root+"/{artifactId}/versions/{version}/manifest"),
            "assetPath": .string(root+"/{artifactId}/versions/{version}/files/{path}"), "dataPath": .string(root+"/{artifactId}/data"),
            "wsEvent": .string("agent-artifact:changed"), "caps": try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(A.caps))])
        let h = try await LiveServiceHarness.start(configure: { await $0.setCapability("agentArtifacts", block) })
        defer { h.stop() }
        let scope = try #require(h.store.agentArtifactScope(for: h.target))
        let stream = h.store.agentArtifactChanges(scope), second = h.store.agentArtifactChanges(scope)
        var received: [A.Change] = [], other: [A.Change] = []
        let observer = Task { for await change in stream { received.append(change) } }
        let pane = Task { for await change in second { other.append(change) } }
        defer { observer.cancel(); pane.cancel() }
        var fixture = Fixture()
        guard case .list(let rows) = try fixture.request(.list(agentID: nil, projectID: nil)).0 else { throw AnnexTransportError.malformedResponse }
        var selection = CompanionAgentArtifactSelection(try #require(rows.first))
        for action in [A.Change.Action.published, .data, .cleared, .deleted] {
            let change = try fixture.change("tides", action: action)
            guard case .object(var fields) = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(change))
            else { throw AnnexTransportError.malformedResponse }
            // Valid change for a different project/agent and for a different host must both be ignored.
            h.store.apply(.agentArtifact(hostID: "other", change))
            await h.transport.emit(.message(.init(type: "agent-artifact:changed", payload: .object(fields))))
            fields["projectId"] = .string(h.target.projectID)
            fields["agentId"] = .string(h.target.agentID)
            let payload = AnnexJSON.object(fields)
            let valid = try #require(A.Change.decode(payload))
            h.store.apply(.agentArtifact(hostID: "other", valid))
            await h.transport.emit(.message(.init(type: "agent-artifact:changed", payload: payload)))
            try await h.waitUntil { received.last == valid && other.last == valid }
            if action == .published {
                // A late publication may describe a different version's digest.
                fields["version"] = .integer(2)
                selection.receive(try #require(A.Change.decode(.object(fields))))
                #expect(selection.latest == 2 && selection.offer == nil)
            }
            selection.receive(valid)
            if action == .published {
                #expect(selection.version == 2 && selection.offer == 3)
                selection.select(3)
                #expect(selection.version == 3 && selection.offer == nil)
                selection.select(1)
                #expect(selection.version == 1)
            }
            if action == .cleared { #expect(received.last?.dataRevision == 1) }
        }
        #expect(received.map(\.action) == [.published, .data, .cleared, .deleted])
        #expect(other == received)
        #expect(selection.deleted)
        h.service.retireInstalledTransport(hostID: scope.target.hostID)
        await #expect(throws: AnnexTransportError.disconnected) { try await h.store.agentArtifacts(scope) }
    }
}
