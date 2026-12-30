import Foundation
import Testing
@testable import ClubhouseTransport

@MainActor struct AnnexAgentArtifactTests {
    typealias A = AnnexAgentArtifact
    let digest = String(repeating: "a", count: 64)
    let root = "/api/v1/mobile/agent-artifacts"

    private func capabilities(_ change: (inout [String: AnnexJSON]) -> Void = { _ in }) throws -> AnnexHTTPResponse {
        guard case .object(var fields) = try AnnexContract.json("capabilities.json")["response"]?["body"] else {
            throw AnnexTransportError.malformedResponse
        }
        fields["agentArtifacts"] = .object([
            "version": .integer(1), "enabled": .bool(true), "listPath": .string(root),
            "manifestPath": .string(root + "/{artifactId}/versions/{version}/manifest"),
            "assetPath": .string(root + "/{artifactId}/versions/{version}/files/{path}"),
            "dataPath": .string(root + "/{artifactId}/data"), "wsEvent": .string("agent-artifact:changed"),
            "caps": try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(A.caps))
        ])
        change(&fields)
        return .init(status: 200, data: try AnnexContract.encode(.object(fields)))
    }

    @Test func unavailableCapabilitiesFailClosedBeforeIO() async throws {
        for field in ["absent", "controlAvailable", "enabled", "version", "listPath", "manifestPath", "assetPath", "dataPath", "wsEvent", "caps"] {
            let caps = try capabilities { doc in
                if field == "absent" { doc["agentArtifacts"] = nil }
                else if field == "controlAvailable" { doc[field] = .bool(false) }
                else if case .object(var feature) = doc["agentArtifacts"] {
                    feature[field] = field == "enabled" ? .bool(false) : field == "version" ? .integer(2) : .string("https://other.invalid/")
                    doc["agentArtifacts"] = .object(feature)
                }
            }
            let io = AnnexContractIO([caps])
            let transport = try await annexContractTransport(io)
            _ = try await transport.read(.capabilities)
            await #expect(throws: AnnexTransportError.unsupportedCapability("agentArtifacts")) {
                try await transport.agentArtifact(.list(agentID: nil, projectID: nil))
            }
            #expect(await io.requests.count == 1)
        }
    }

    @Test func exactResourceGrammar() {
        let depth16 = String(repeating: "a/", count: 15) + "x.js"
        let length240 = String(repeating: "-", count: 237) + ".js"
        for valid in [depth16, length240, "index.html", "dir_A/-3.0.min.js", "_dir/test.mjs",
                      "x.css", "x.json", "x.png", "x.jpg", "x.jpeg", "x.gif", "x.webp", "x.ico",
                      "x.woff", "x.woff2", "x.ttf", "x.otf", "com11/path.js", "auxiliary.json"] {
            #expect(A.mimeType(valid) != nil, "\(valid)")
        }
        for invalid in ["", "/", "../x.js", "x/../app.js", "/x.js", "\\bad.js", "x\\x.js", "%2e.js", "z:bad.js",
                        "z\0bad.js", "x.js?z", "x.js#frag", "x//a.js", "foo/./x.js", ".x.js", "x./x.js", "x /x.js", "x .js",
                        "a.js\n", "é.js", "x.js/", "x.txt", "app.wasm", "x.htm", "x.html", "dir/index.html", "X.JS",
                        "con/x.js", "PRN.js", "aux.png", "NuL.3.css", "cOm0.js", "lPt9/x.jpg", "a/"+depth16, "a"+length240] {
            #expect(A.mimeType(invalid) == nil, "\(invalid)")
        }
    }

    @Test func standaloneSVGRejectedBeforeAnyRequest() throws {
        for name in ["chart.svg", "images/logo.svg", "x.SVG", "x.svgz"] {
            #expect(A.mimeType(name) == nil)
            let file = A.Manifest.Entry(name: name, bytes: 1, digest: digest, contentType: "image/svg+xml")
            #expect(throws: AnnexTransportError.invalidEndpoint) {
                try A.Request.asset(id: "a", version: 1, digest: digest, entry: file).route()
            }
        }
    }

    private func manifest(_ files: [A.Manifest.Entry], bytes: Int) -> A.Manifest {
        .init(artifactId: "one", agentId: "a+b", projectId: "p", title: "Field",
              version: 2, createdAt: 12345, digest: digest, bytes: bytes, entryFile: "index.html",
              dataRevision: 1, clearGeneration: 0, entries: files)
    }

    @Test func manifestAdmitsOnlyCompleteBoundedEntrySets() throws {
        let page = A.Manifest.Entry(name: "index.html", bytes: 3, digest: digest, contentType: "text/html")
        let good = manifest([page], bytes: 3)
        try good.validate(id: "one", version: 2)
        #expect(throws: AnnexTransportError.malformedResponse) { try good.validate(id: "two", version: 2) }
        #expect(throws: AnnexTransportError.malformedResponse) { try good.validate(id: "one", version: 1) }
        for bad in [manifest([page, page], bytes: 6), manifest([page], bytes: 2), manifest([page], bytes: 4),
                    manifest([page], bytes: Int.max), manifest([], bytes: 0),
                    manifest([.init(name: "x.js", bytes: 3, digest: digest, contentType: "text/javascript")], bytes: 3),
                    manifest([.init(name: "index.html", bytes: 3, digest: digest, contentType: "text/javascript")], bytes: 3),
                    manifest([.init(name: "index.html", bytes: 3, digest: "bad", contentType: "text/html")], bytes: 3)] {
            #expect(throws: AnnexTransportError.malformedResponse) { try bad.validate(id: "one", version: 2) }
        }
    }

    @Test func exactFileCountDownloadAndEnvelopeCeilings() async throws {
        let page = A.Manifest.Entry(name: "index.html", bytes: A.caps.snapshotBytes, digest: digest, contentType: "text/html")
        let assets = (1...A.caps.files).map { index in
            A.Manifest.Entry(name: "asset-\(index).js", bytes: 0, digest: digest, contentType: "text/javascript")
        }
        let full = manifest([page] + assets.dropLast(), bytes: A.caps.snapshotBytes)
        try full.validate(id: "one", version: 2)
        #expect(throws: AnnexTransportError.malformedResponse) {
            try manifest([page] + assets, bytes: A.caps.snapshotBytes).validate(id: "one", version: 2)
        }
        let request = A.Request.asset(id: "one", version: 2, digest: digest, entry: page)
        #expect(try request.route().maximumBytes == 33_554_432)
        let overflow = A.Manifest.Entry(name: "index.html", bytes: A.caps.snapshotBytes + 1, digest: digest, contentType: "text/html")
        #expect(throws: AnnexTransportError.invalidEndpoint) {
            try A.Request.asset(id: "one", version: 2, digest: digest, entry: overflow).route()
        }
        let io = AnnexContractIO([try capabilities(),
            .init(status: 200, data: Data(repeating: 32, count: A.caps.envelopeBytes + 1)),
            .init(status: 200, data: Data(repeating: 32, count: 1025))])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)
        await #expect(throws: AnnexTransportError.responseTooLarge) {
            try await transport.agentArtifact(.data(id: "one", operation: .get("k")))
        }
        await #expect(throws: AnnexTransportError.responseTooLarge) {
            try await transport.agentArtifact(.asset(id: "one", version: 2, digest: digest, entry: assets[0]))
        }
    }

    @Test func scopedRESTListingManifestAndVerifiedAssets() async throws {
        let page = Data("abc".utf8), js = Data("def".utf8)
        let files: [A.Manifest.Entry] = [
            .init(name: "index.html", bytes: 3, digest: AnnexCertificatePin.digest(page), contentType: "text/html"),
            .init(name: "js/a.js", bytes: 3, digest: AnnexCertificatePin.digest(js), contentType: "text/javascript; charset=utf-8")
        ]
        let snapshot = manifest(files, bytes: 6)
        let summary = A.Summary(artifactId: "one", agentId: "a+b", projectId: "p", title: "Field", versions: [1, 2], latestVersion: 2,
                                latest: .init(version: 2, title: "Field", createdAt: 12345, bytes: 6, fileCount: 2, entryFile: "index.html", digest: digest))
        func response(_ field: String, _ value: some Encodable) throws -> AnnexHTTPResponse {
            let body = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(value))
            return .init(status: 200, data: try AnnexContract.encode(.object(["version": .integer(1), field: body])))
        }
        let listing = try response("artifacts", [summary])
        #expect(throws: AnnexTransportError.malformedResponse) { try A.list(from: listing.data, agentID: "other", projectID: nil) }
        let io = AnnexContractIO([try capabilities(), listing, try response("manifest", snapshot),
            .init(status: 200, data: page, contentType: "text/html; charset=utf-8", etag: "\"entry\""),
            .init(status: 200, data: js, contentType: "text/javascript", etag: "\"js\""),
            .init(status: 304, data: Data()), .init(status: 409, data: Data()), .init(status: 404, data: Data())])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)
        #expect(try await transport.agentArtifact(.list(agentID: "a+b", projectID: "p")) == .list([summary]))
        #expect(try await transport.agentArtifact(.manifest(id: "one", version: 2)) == .manifest(snapshot))
        let entry = A.Request.asset(id: "one", version: 2, digest: digest, entry: files[0])
        let asset = A.Request.asset(id: "one", version: 2, digest: digest, entry: files[1])
        #expect(try await transport.agentArtifact(entry) == .asset(page, etag: "\"entry\""))
        #expect(try await transport.agentArtifact(asset) == .asset(js, etag: "\"js\""))
        let conditional = A.Request.asset(id: "one", version: 2, digest: digest, entry: files[1], ifNoneMatch: "\"js\"")
        #expect(try await transport.agentArtifact(conditional) == .notModified)
        await #expect(throws: AnnexTransportError.rejected(status: 409, code: "agent-artifact:version-mismatch")) { try await transport.agentArtifact(asset) }
        await #expect(throws: AnnexTransportError.rejected(status: 404, code: "agent-artifact:not-found")) { try await transport.agentArtifact(.manifest(id: "one", version: 1)) }
        let requests = await io.requests
        #expect(requests[1].url?.query == "agentId=a%2Bb&projectId=p")
        #expect(requests[2].url?.path == root + "/one/versions/2/manifest")
        #expect(requests[3].url?.path == root + "/one/versions/2/files/index.html")
        #expect(requests[4].url?.path == root + "/one/versions/2/files/js/a.js")
        #expect(requests[4].url?.query == "digest=" + digest)
        #expect(requests[5].value(forHTTPHeaderField: "If-None-Match") == "\"js\"")
        #expect(requests[4].value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
        #expect(!requests[4].httpShouldHandleCookies)
        for (request, bytes, mime) in [(entry, js, "text/html"), (asset, page, "text/javascript"), (entry, page, "image/webp")] {
            #expect(throws: AnnexTransportError.malformedResponse) { try request.decode(.init(status: 200, data: bytes, contentType: mime)) }
        }
        #expect(throws: AnnexTransportError.self) { try entry.decode(.init(status: 304, data: Data())) }
        #expect(throws: AnnexTransportError.invalidEndpoint) {
            try A.Request.asset(id: "one", version: 1, digest: digest, entry: files[0], ifNoneMatch: "a\r\nb").route()
        }
    }

    @Test func typedWorksheetPOSTAndReadOnlyDenial() async throws {
        let wire = #"{"value":null,"exists":false,"revision":0,"dataRevision":1,"clearGeneration":0,"diagnostic":"private"}"#
        let io = AnnexContractIO([try capabilities(), .init(status: 200, data: Data(wire.utf8)), .init(status: 403, data: Data()), .init(status: 403, data: Data())])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)
        guard case .data(let reply) = try await transport.agentArtifact(.data(id: "one", operation: .get("x"))) else { Issue.record("Expected data"); return }
        #expect(reply["diagnostic"] == nil)
        #expect(reply["value"] == .null)
        for operation in [A.Operation.set("x", .null), .delete("x")] {
            await #expect(throws: AnnexTransportError.forbidden) { try await transport.agentArtifact(.data(id: "one", operation: operation)) }
        }
        let requests = await io.requests
        #expect(requests.count == 4)
        #expect(requests[1].url?.path == root + "/one/data")
        #expect(requests[1].httpMethod == "POST")
        #expect(try A.Operation.decodeJSON(#require(requests[2].httpBody))["operation"]?["value"] == .null)
    }

    @Test func worksheetBoundariesAndStrictDecoder() throws {
        let key = String(repeating: "é", count: 128)
        let value = String(repeating: "/", count: A.caps.valueBytes - 2)
        var nested = AnnexJSON.null
        for _ in 0..<32 { nested = .array([nested]) }
        for valid in [A.Operation.get(key), .delete(key), .set(key, .string(value)), .set("a", nested), .list(), .list(prefix: key, cursor: key, limit: 1)] {
            let data = try valid.body()
            let fields = try #require(A.Operation.decodeJSON(data)["operation"])
            #expect(try A.Operation(guest: fields) == valid)
        }
        for invalid in [A.Operation.get(""), .delete(key+"a"), .set(key+"a", .null), .set("a", .array([nested])),
                        .set("a", .string(value+"x")), .list(limit: 0), .list(limit: 129), .list(prefix: key+"a"), .list(cursor: key+"a")] {
            #expect(throws: AnnexTransportError.self) { try invalid.body() }
        }
        for raw in [#"{"op":"set","key":"x"}"#, #"{"op":"get","key":"x","artifactId":"escape"}"#,
                    #"{"op":"list","prefix":"","limit":1.5}"#, #"{"op":"list","prefix":"","cursor":false}"#, #"{"op":"clear"}"#] {
            #expect(throws: AnnexTransportError.self) { try A.Operation(guest: A.Operation.decodeJSON(Data(raw.utf8))) }
        }
        #expect(throws: AnnexTransportError.self) { try A.Operation.decodeJSON(Data(repeating: 91, count: 500)) }
        #expect(throws: AnnexTransportError.self) { try A.Operation.decodeJSON(Data(repeating: 32, count: 524_289)) }
        let list: AnnexJSON = .object(["keys": .array([.object(["key": .string("abc"), "deleted": .bool(true), "revision": .integer(2)])]),
            "cursor": .string("abc"), "dataRevision": .integer(3), "clearGeneration": .integer(1)])
        #expect(try A.Operation.list(prefix: "a").reply(list) == list)
        #expect(throws: AnnexTransportError.self) { try A.Operation.list(prefix: "b").reply(list) }
        #expect(throws: AnnexTransportError.self) { try A.Operation.list(cursor: "abc").reply(list) }
        #expect(throws: AnnexTransportError.self) { try A.Operation.get("a").reply(list) }
    }

    private func summary(_ id: String, created: Int64, updated: Int64? = nil) -> A.Summary {
        .init(artifactId: id, agentId: "a", projectId: "p", title: id, versions: [1], latestVersion: 1,
              latest: .init(version: 1, title: id, createdAt: created, bytes: 1, fileCount: 1, entryFile: "index.html", digest: digest),
              updatedAt: updated)
    }

    @Test func updatedAtIsOptionalOnTheWire() throws {
        func listing(_ extra: String) -> Data {
            Data(#"{"version":1,"artifacts":[{"artifactId":"one","agentId":"a","projectId":"p","title":"One","versions":[1],"latestVersion":1,\#(extra)"latest":{"version":1,"title":"One","createdAt":50,"bytes":3,"fileCount":1,"entryFile":"index.html","digest":"\#(digest)"}}]}"#.utf8)
        }
        let v1 = try #require(A.list(from: listing(""), agentID: nil, projectID: nil).first)
        #expect(v1.updatedAt == nil && v1.lastEditedAt == 50)
        let null = try #require(A.list(from: listing(#""updatedAt":null,"#), agentID: nil, projectID: nil).first)
        #expect(null == v1)
        let edited = try #require(A.list(from: listing(#""updatedAt":90,"#), agentID: nil, projectID: nil).first)
        #expect(edited.updatedAt == 90 && edited.lastEditedAt == 90)
        // An edit time older than the newest version doesn't push the artifact down.
        #expect(summary("x", created: 50, updated: 10).lastEditedAt == 50)
    }

    @Test func mostRecentlyEditedFirstIsDeterministic() {
        let items = [summary("d", created: 10), summary("c", created: 20, updated: 40), summary("b", created: 40),
                     summary("a", created: 20, updated: 40), summary("e", created: 5, updated: 90)]
        let expected = ["e", "b", "a", "c", "d"]
        #expect(A.Summary.mostRecentlyEditedFirst(items).map(\.id) == expected)
        #expect(A.Summary.mostRecentlyEditedFirst(items.reversed()).map(\.id) == expected)
    }

    @Test func worksheetEditsMoveAnArtifactUpAndSurviveAV1Refresh() throws {
        let items = [summary("a", created: 30), summary("b", created: 20), summary("c", created: 10)]
        func change(_ id: String, _ action: String) throws -> A.Change {
            try #require(A.Change.decode(.object([
                "action": .string(action), "artifactId": .string(id), "agentId": .string("a"), "projectId": .string("p"), "title": .string(id),
                "version": .integer(1), "latestVersion": .integer(1), "versions": .array([.integer(1)]), "digest": .string(digest),
                "bytes": .integer(1), "fileCount": .integer(1), "createdAt": .integer(1), "dataRevision": .integer(1), "clearGeneration": .integer(0)])))
        }
        let edited = A.Summary.applying(try change("c", "data"), to: items)
        #expect(edited.map(\.id) == ["c", "a", "b"])
        #expect(A.Summary.applying(try change("b", "cleared"), to: edited).map(\.id) == ["b", "c", "a"])
        #expect(A.Summary.applying(try change("other", "data"), to: items) == items)
        #expect(A.Summary.applying(try change("c", "published"), to: items) == items)
        #expect(A.Summary.refreshing(edited, with: items).map(\.id) == ["c", "a", "b"])
        // A time the desktop reports wins over the local one.
        let fresh = [summary("a", created: 30), summary("c", created: 10, updated: 15)]
        #expect(A.Summary.refreshing(edited, with: fresh).map(\.id) == ["a", "c"])
    }
}
