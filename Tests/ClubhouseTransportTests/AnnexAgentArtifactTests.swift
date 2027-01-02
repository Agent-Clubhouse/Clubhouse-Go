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
        let expected = ["e", "a", "b", "c", "d"]
        #expect(A.Summary.mostRecentlyEditedFirst(items).map(\.id) == expected)
        #expect(A.Summary.mostRecentlyEditedFirst(items.reversed()).map(\.id) == expected)
    }

    // MARK: Comments

    private static let thread = "11111111-1111-4111-8111-111111111111", answer = "22222222-2222-4222-8222-222222222222"
    private var thread: String { Self.thread }
    private var answer: String { Self.answer }

    private func commentCapabilities(_ change: (inout [String: AnnexJSON]) -> Void = { _ in }) throws -> AnnexHTTPResponse {
        try capabilities { doc in
            guard case .object(var feature) = doc["agentArtifacts"] else { return }
            feature["commentsPath"] = .string(root + "/{artifactId}/comments")
            feature["commentReplyPath"] = .string(root + "/{artifactId}/comments/{threadId}/replies")
            feature["mentionTargetsPath"] = .string(root + "/mention-targets")
            change(&feature)
            doc["agentArtifacts"] = .object(feature)
        }
    }
    private func ok(_ json: String) -> AnnexHTTPResponse { .init(status: 200, data: Data(json.utf8)) }
    private var pin: String {
        ##"{"id":"\##(thread)","version":2,"anchor":{"selector":"#title","textQuote":"High tide","offset":0,"rect":{"x":1,"y":2.5,"width":3,"height":4}},"detached":false,"comment":"Bolder","createdAt":50,"authorName":"Mobile","mentions":["cedar"]}"##
    }
    private var draft: A.CommentDraft {
        .init(comment: "Bolder", version: 2, anchor: .init(selector: "#title", textQuote: "High tide", rect: .init(x: 1, y: 2.5, width: 3, height: 4)),
              mentions: ["cedar"], assignToDispatcher: true, clientRequestId: "request-1")
    }

    @Test func commentsFailClosedBeforeIOWithoutEveryRoute() async throws {
        let requests: [A.Request] = [.mentionTargets, .comments(id: "one"), .createComment(id: "one", draft: draft),
                                     .reply(id: "one", threadID: thread, draft: .init(comment: "Hi"))]
        var documents = [try capabilities(), try capabilities { $0["agentArtifacts"] = nil }]
        for field in ["commentsPath", "commentReplyPath", "mentionTargetsPath"] {
            documents.append(try commentCapabilities { $0[field] = nil })
            documents.append(try commentCapabilities { $0[field] = .string("https://other.invalid/") })
        }
        documents.append(try commentCapabilities { $0["enabled"] = .bool(false) })
        for (index, document) in documents.enumerated() {
            let io = AnnexContractIO([document, ok(#"{"version":1,"artifacts":[]}"#)])
            let transport = try await annexContractTransport(io)
            _ = try await transport.read(.capabilities)
            for request in requests {
                await #expect(throws: AnnexTransportError.unsupportedCapability("agentArtifactComments")) { try await transport.agentArtifact(request) }
            }
            #expect(await io.requests.count == 1)
            // Without comments, the artifacts themselves still work.
            if index != 1, index != documents.count - 1 {
                #expect(try await transport.agentArtifact(.list(agentID: nil, projectID: nil)) == .list([]))
            }
        }
    }

    @Test func commentRoutesSendClosedBodiesAndDecodeReplies() async throws {
        let reply = #"{"id":"\#(answer)","authorKind":"agent","authorId":"cedar","authorName":"Cedar","body":"Done","createdAt":60}"#
        let io = AnnexContractIO([try commentCapabilities(),
            ok(#"{"version":1,"dispatcherName":"Navi","assignToDispatcherLabel":"Assign to Navi","targets":[{"agentId":"navi","name":"Navi","kind":"dispatcher","running":true},{"agentId":"cedar","name":"Cedar","kind":"agent","projectId":"p","projectName":"Clubhouse","running":false}]}"#),
            ok(#"{"version":1,"artifactId":"one","clearGeneration":3,"comments":[\#(pin.dropLast()),"replies":[\#(reply)]},{"id":"\#(answer)","version":1,"anchor":{"selector":":root","textQuote":"","offset":0,"rect":{"x":0,"y":0,"width":0,"height":0}},"detached":true,"comment":"Old"}]}"#),
            ok(#"{"version":1,"artifactId":"one","clearGeneration":3,"comment":\#(pin),"deliveries":[{"agentId":"cedar","name":"Cedar","status":"woken_and_delivered"},{"agentId":"far","name":"Far","status":"refused","reason":"remote_target_refused"}]}"#),
            ok(#"{"version":1,"artifactId":"one","threadId":"\#(thread)","clearGeneration":3,"reply":\#(reply),"deliveries":[]}"#)])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)

        guard case .mentionTargets(let targets) = try await transport.agentArtifact(.mentionTargets) else { Issue.record("Expected targets"); return }
        #expect(targets.dispatcherName == "Navi" && targets.assignToDispatcherLabel == "Assign to Navi")
        #expect(targets.targets.map(\.kind) == [.dispatcher, .agent] && targets.targets.map(\.running) == [true, false])
        guard case .comments(let list) = try await transport.agentArtifact(.comments(id: "one")) else { Issue.record("Expected comments"); return }
        #expect(list.clearGeneration == 3 && list.comments.map(\.id) == [thread, answer])
        #expect(list.comments[0].replies?.first?.authorKind == .agent)
        #expect(list.comments[1].createdAt == nil && list.comments[1].detached)
        guard case .createdComment(let created) = try await transport.agentArtifact(.createComment(id: "one", draft: draft)) else { Issue.record("Expected a comment"); return }
        #expect(created.comment.anchor == draft.anchor)
        #expect(created.deliveries.map(\.status) == [.wokenAndDelivered, .refused])
        guard case .createdReply(let answered) = try await transport.agentArtifact(.reply(id: "one", threadID: thread, draft: .init(comment: "Hi"))) else { Issue.record("Expected a reply"); return }
        #expect(answered.reply.id == answer && answered.threadId == thread)

        let requests = await io.requests.dropFirst()
        #expect(requests.map { $0.url?.path } == [root + "/mention-targets", root + "/one/comments", root + "/one/comments", root + "/one/comments/\(thread)/replies"])
        #expect(requests.map { $0.httpMethod ?? "GET" } == ["GET", "GET", "POST", "POST"])
        #expect(requests.allSatisfy { $0.url?.query == nil && $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token" })
        #expect(try A.Operation.decodeJSON(#require(requests[3].httpBody)) == .object([
            "comment": .string("Bolder"), "version": .integer(2), "mentions": .array([.string("cedar")]), "assignToDispatcher": .bool(true),
            "clientRequestId": .string("request-1"),
            "anchor": .object(["selector": .string("#title"), "textQuote": .string("High tide"), "offset": .integer(0),
                               "rect": .object(["x": .integer(1), "y": .number(2.5), "width": .integer(3), "height": .integer(4)])])]))
        #expect(try A.Operation.decodeJSON(#require(requests[4].httpBody)) == .object(["comment": .string("Hi")]))
    }

    @Test func commentRequestsAreBoundedBeforeIO() throws {
        let place = A.Anchor.Rect(x: 0, y: 0, width: 0, height: 0)
        func create(_ draft: A.CommentDraft) throws { _ = try A.Request.createComment(id: "one", draft: draft).route() }
        // 128 UTF-8 bytes, not characters.
        for id in [String(repeating: "a", count: 128), String(repeating: "é", count: 64)] {
            try create(.init(comment: "Hi", clientRequestId: id))
            #expect(throws: AnnexTransportError.invalidEndpoint) { try create(.init(comment: "Hi", clientRequestId: id + "a")) }
        }
        try create(.init(comment: String(repeating: "é", count: 4096), mentions: Array(repeating: "a", count: 16)))
        for text in ["", " \n", String(repeating: "é", count: 4097)] {
            #expect(throws: AnnexTransportError.commandTooLarge) { try create(.init(comment: text)) }
        }
        let long = String(repeating: "a", count: 513)
        for bad in [A.CommentDraft(comment: "Hi", clientRequestId: " "), .init(comment: "Hi", version: 0), .init(comment: "Hi", mentions: [""]),
                    .init(comment: "Hi", mentions: Array(repeating: "a", count: 17)), .init(comment: "Hi", authorName: long),
                    .init(comment: "Hi", anchor: .init(selector: "", textQuote: "", rect: place)),
                    .init(comment: "Hi", anchor: .init(selector: long, textQuote: "", rect: place)),
                    .init(comment: "Hi", anchor: .init(selector: "a", textQuote: long, rect: place)),
                    .init(comment: "Hi", anchor: .init(selector: "a", textQuote: "", offset: 65_537, rect: place)),
                    .init(comment: "Hi", anchor: .init(selector: "a", textQuote: "", rect: .init(x: .nan, y: 0, width: 0, height: 0)))] {
            #expect(throws: AnnexTransportError.invalidEndpoint) { try create(bad) }
        }
        for id in ["", "not-a-uuid", thread.replacingOccurrences(of: "1", with: "A"), thread + "1", "../" + thread.dropFirst(3)] {
            #expect(throws: AnnexTransportError.invalidEndpoint) { try A.Request.reply(id: "one", threadID: id, draft: .init(comment: "Hi")).route() }
        }
        #expect(throws: AnnexTransportError.invalidEndpoint) { try A.Request.reply(id: "one", threadID: thread, draft: .init(comment: "Hi", version: 1)).route() }
        #expect(throws: AnnexTransportError.invalidEndpoint) { try A.Request.comments(id: "../x").route() }
    }

    @Test func commentRefusalsKeepTheDesktopsCode() {
        let request = A.Request.comments(id: "one")
        func failure(_ status: Int, _ body: String, _ request: A.Request) -> AnnexTransportError? {
            #expect(throws: AnnexTransportError.self) { try request.decode(.init(status: status, data: Data(body.utf8), retryAfter: status == 429 ? 2 : nil)) }
        }
        for (status, name) in [(403, "denied"), (400, "ambiguous"), (409, "version-mismatch"), (409, "agent-waiting"), (400, "comment"),
                               (400, "comment-budget"), (400, "anchor"), (404, "not-found"), (500, "unavailable")] {
            #expect(failure(status, #"{"error":"agent-artifact:\#(name)"}"#, request) == .rejected(status: status, code: "agent-artifact:" + name))
        }
        #expect(failure(429, #"{"error":"agent-artifact:rate"}"#, request) == .rateLimited(code: "agent-artifact:rate", retryAfterSeconds: 2))
        #expect(failure(403, #"{"error":"client_certificate_required"}"#, request) == .forbidden)
        #expect(failure(403, #"{"error":"agent-artifact:denied"}"#, .data(id: "one", operation: .get("k"))) == .forbidden)
        // Nothing but a short lowercase code gets through.
        for body in ["", "{", #"{"error":7}"#, #"{"error":"/Users/someone"}"#, #"{"error":"agent-artifact:A b"}"#] {
            #expect(failure(400, body, request) == .rejected(status: 400, code: nil))
        }
    }

    @Test func malformedCommentRepliesAreRefused() {
        let create = A.Request.createComment(id: "one", draft: draft), reply = A.Request.reply(id: "one", threadID: thread, draft: .init(comment: "Hi"))
        func list(_ pins: String, artifact: String = "one", version: Int = 1) -> String {
            #"{"version":\#(version),"artifactId":"\#(artifact)","clearGeneration":0,"comments":[\#(pins)]}"#
        }
        let bad: [(A.Request, String)] = [
            (.comments(id: "one"), list(pin, artifact: "two")), (.comments(id: "one"), list(pin, version: 2)),
            (.comments(id: "one"), list(pin + "," + pin)),
            (.comments(id: "one"), list(pin.replacingOccurrences(of: thread, with: "../escape"))),
            (.comments(id: "one"), list(pin.replacingOccurrences(of: #""version":2"#, with: #""version":0"#))),
            (create, #"{"version":1,"artifactId":"one","clearGeneration":0,"comment":\#(pin.replacingOccurrences(of: #""version":2"#, with: #""version":1"#)),"deliveries":[]}"#),
            (create, #"{"version":1,"artifactId":"one","clearGeneration":0,"comment":\#(pin),"deliveries":[{"agentId":"a","name":"A","status":"maybe"}]}"#),
            (reply, #"{"version":1,"artifactId":"one","threadId":"\#(answer)","clearGeneration":0,"reply":{"id":"\#(answer)","authorKind":"user","authorName":"A","body":"B","createdAt":1},"deliveries":[]}"#),
            (.mentionTargets, #"{"version":1,"dispatcherName":"N","assignToDispatcherLabel":"L","targets":[{"agentId":"a","name":"A","kind":"robot","running":true}]}"#)
        ]
        for (request, body) in bad {
            #expect(throws: (any Error).self, "\(body)") { try request.decode(ok(body)) }
        }
    }

    @Test func versionDetailsAreOptionalAndRaiseTheEditTime() throws {
        func listing(_ extra: String) -> Data {
            Data(#"{"version":1,"artifacts":[{"artifactId":"one","agentId":"a","projectId":"p","title":"One","versions":[1,2],"latestVersion":2,\#(extra)"latest":{"version":2,"title":"One","createdAt":50,"bytes":3,"fileCount":1,"entryFile":"index.html","digest":"\#(digest)"}}]}"#.utf8)
        }
        let v1 = try #require(A.list(from: listing(""), agentID: nil, projectID: nil).first)
        #expect(v1.versionDetails == nil && v1.lastEditedAt == 50)
        let detailed = try #require(A.list(from: listing(#""versionDetails":[{"version":1,"createdAt":70,"bytes":9},{"version":2,"createdAt":50,"bytes":3}],"#),
                                           agentID: nil, projectID: nil).first)
        #expect(detailed.versionDetails == [.init(version: 1, createdAt: 70, bytes: 9), .init(version: 2, createdAt: 50, bytes: 3)])
        #expect(detailed.lastEditedAt == 70)
        for bad in [#"{"version":3,"createdAt":1,"bytes":1}"#, #"{"version":1,"createdAt":-1,"bytes":1}"#,
                    #"{"version":1,"createdAt":1,"bytes":1},{"version":1,"createdAt":1,"bytes":1}"#] {
            #expect(throws: AnnexTransportError.malformedResponse) { try A.list(from: listing(#""versionDetails":[\#(bad)],"#), agentID: nil, projectID: nil) }
        }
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
        // Comments aren't edits of the artifact.
        #expect(A.Summary.applying(try change("c", "comments"), to: items) == items)
        #expect(A.Summary.refreshing(edited, with: items).map(\.id) == ["c", "a", "b"])
        // A time the desktop reports wins over the local one.
        let fresh = [summary("a", created: 30), summary("c", created: 10, updated: 15)]
        #expect(A.Summary.refreshing(edited, with: fresh).map(\.id) == ["a", "c"])
    }

    // MARK: Presentations (#1606)

    private static let presentationBlock: AnnexJSON = .object([
        "version": .integer(1), "snapshotField": .string("artifactPresentations"), "event": .string("agent-artifact:presented")
    ])

    private func decodedCapabilities(_ change: (inout [String: AnnexJSON]) -> Void = { _ in }) throws -> AnnexCapabilities {
        try JSONDecoder().decode(AnnexCapabilities.self, from: capabilities(change).data)
    }

    private func withPresentation(_ block: AnnexJSON?) -> (inout [String: AnnexJSON]) -> Void {
        { doc in
            guard case .object(var feature) = doc["agentArtifacts"] else { return }
            feature["presentation"] = block
            doc["agentArtifacts"] = .object(feature)
        }
    }

    @Test func presentationCapabilityIsExactAndNeverCostsTheArtifacts() throws {
        let present = try decodedCapabilities(withPresentation(Self.presentationBlock))
        #expect(present.supportsAgentArtifacts && present.supportsArtifactPresentations)
        #expect(present.agentArtifacts?.presentation == .init(version: 1, snapshotField: "artifactPresentations", event: "agent-artifact:presented"))

        let absent = try decodedCapabilities()
        #expect(absent.supportsAgentArtifacts && !absent.supportsArtifactPresentations)
        #expect(absent.agentArtifacts?.presentation == nil)

        // Any other block turns presentations off and leaves the artifacts, and the whole document, readable.
        let extra: [String: AnnexJSON] = ["version": .integer(1), "snapshotField": .string("artifactPresentations"),
                                          "event": .string("agent-artifact:presented"), "future": .bool(true)]
        #expect(try decodedCapabilities(withPresentation(.object(extra))).supportsArtifactPresentations, "Unknown keys are ignored")
        let wrong: [AnnexJSON] = [
            .string("yes"), .null, .array([]), .integer(1),
            .object(["version": .integer(2), "snapshotField": .string("artifactPresentations"), "event": .string("agent-artifact:presented")]),
            .object(["version": .string("1"), "snapshotField": .string("artifactPresentations"), "event": .string("agent-artifact:presented")]),
            .object(["version": .integer(1), "snapshotField": .string("presentations"), "event": .string("agent-artifact:presented")]),
            .object(["version": .integer(1), "snapshotField": .string("artifactPresentations"), "event": .string("agent-artifact:changed")]),
            .object(["version": .integer(1), "snapshotField": .string("artifactPresentations")]),
            .object(["version": .integer(1), "event": .string("agent-artifact:presented")]),
            .object([:]),
        ]
        for block in wrong {
            let caps = try decodedCapabilities(withPresentation(block))
            #expect(caps.supportsAgentArtifacts, "\(block)")
            #expect(!caps.supportsArtifactPresentations, "\(block)")
        }
        // Presentations open artifacts: without those, or without control, there are none.
        let noArtifacts = try decodedCapabilities { doc in
            self.withPresentation(Self.presentationBlock)(&doc)
            if case .object(var feature) = doc["agentArtifacts"] { feature["wsEvent"] = .string("other"); doc["agentArtifacts"] = .object(feature) }
        }
        #expect(!noArtifacts.supportsAgentArtifacts && !noArtifacts.supportsArtifactPresentations)
        let noControl = try decodedCapabilities { doc in
            self.withPresentation(Self.presentationBlock)(&doc)
            doc["controlAvailable"] = .bool(false)
        }
        #expect(!noControl.supportsArtifactPresentations)
    }

    static func presentationEntry(_ fields: [String: AnnexJSON] = [:]) -> AnnexJSON {
        var entry: [String: AnnexJSON] = [
            "agentId": .string("dispatcher"), "projectId": .string("__dispatcher__"), "presentationId": .string("p1"),
            "artifactId": .string("tides"), "ownerAgentId": .string("river"), "ownerProjectId": .string("clubhouse"),
            "version": .integer(2), "title": .string("Tide Almanac"), "presentedAt": .integer(1_798_261_000_000)
        ]
        entry.merge(fields) { _, new in new }
        return .object(entry.filter { $0.value != .string("<absent>") })
    }

    @Test func presentationSnapshotDropsBadEntriesAndKeepsOnePerAgent() throws {
        let good = try #require(A.Presentation.decode(Self.presentationEntry(["future": .object(["x": .integer(1)])])))
        #expect(good == .init(agentId: "dispatcher", projectId: "__dispatcher__", presentationId: "p1", artifactId: "tides",
                              ownerAgentId: "river", ownerProjectId: "clubhouse", version: 2, title: "Tide Almanac",
                              presentedAt: 1_798_261_000_000))
        #expect(A.Presentation.decode(Self.presentationEntry(["version": .null]))?.version == nil)
        #expect(A.Presentation.decode(Self.presentationEntry(["version": .string("<absent>")]))?.version == nil)
        #expect(A.Presentation.decode(Self.presentationEntry(["title": .string("")]))?.title == "")

        let bad: [AnnexJSON] = [
            .string("x"), .null, .array([]),
            Self.presentationEntry(["agentId": .string("<absent>")]), Self.presentationEntry(["agentId": .string("")]),
            Self.presentationEntry(["agentId": .integer(1)]), Self.presentationEntry(["projectId": .string("<absent>")]),
            Self.presentationEntry(["presentationId": .string("<absent>")]), Self.presentationEntry(["presentationId": .string("a\nb")]),
            Self.presentationEntry(["artifactId": .string("<absent>")]), Self.presentationEntry(["artifactId": .string("../x")]),
            Self.presentationEntry(["artifactId": .string("a/b")]), Self.presentationEntry(["ownerAgentId": .string("<absent>")]),
            Self.presentationEntry(["ownerProjectId": .string("")]), Self.presentationEntry(["title": .string("<absent>")]),
            Self.presentationEntry(["title": .integer(3)]), Self.presentationEntry(["title": .string(String(repeating: "x", count: 1025))]),
            Self.presentationEntry(["version": .integer(0)]), Self.presentationEntry(["version": .integer(-1)]),
            Self.presentationEntry(["version": .string("2")]), Self.presentationEntry(["version": .number(1.5)]),
            Self.presentationEntry(["presentedAt": .string("<absent>")]), Self.presentationEntry(["presentedAt": .integer(-1)]),
            Self.presentationEntry(["presentedAt": .string("now")]),
        ]
        for item in bad { #expect(A.Presentation.decode(item) == nil, "\(item)") }

        // A bad entry costs only itself; the later of two from one agent wins; other agents keep theirs.
        let older = Self.presentationEntry(["presentationId": .string("old"), "presentedAt": .integer(1)])
        let newer = Self.presentationEntry(["presentationId": .string("new"), "presentedAt": .integer(2)])
        let river = Self.presentationEntry(["agentId": .string("river"), "projectId": .string("clubhouse"), "presentationId": .string("r1")])
        let list = A.Presentation.list(.array([newer, bad[3], older, .string("junk"), river]))
        #expect(list.map(\.presentationId) == ["new", "r1"])
        #expect(A.Presentation.list(nil).isEmpty)
        #expect(A.Presentation.list(.object([:])).isEmpty)
        #expect(A.Presentation.list(.string("x")).isEmpty)
    }

    @Test func presentationEventsReplaceCloseAndDismiss() throws {
        func payload(_ action: String, _ fields: [String: AnnexJSON] = [:]) -> AnnexJSON {
            guard case .object(var value) = Self.presentationEntry(fields) else { return .null }
            value["action"] = .string(action)
            return .object(value)
        }
        let first = try #require(A.Presentation.decode(Self.presentationEntry()))
        let presented = try #require(A.PresentationChange.decode(payload("presented", ["presentationId": .string("p2"), "version": .null])))
        #expect(presented.action == .presented && presented.entry?.presentationId == "p2" && presented.entry?.version == nil)
        // A new one from the same agent replaces the old one.
        #expect(presented.applied(to: [first]).map(\.presentationId) == ["p2"])

        let closed = try #require(A.PresentationChange.decode(.object(["action": .string("closed"), "agentId": .string("dispatcher"),
                                                                        "projectId": .string("__dispatcher__"), "presentationId": .string("p1")])))
        #expect(closed.entry == nil && closed.applied(to: [first]).isEmpty)
        let dismissed = try #require(A.PresentationChange.decode(payload("dismissed")))
        #expect(dismissed.action == .dismissed && dismissed.applied(to: [first]).isEmpty)
        // A close for an older presentation leaves the newer one.
        let stale = try #require(A.PresentationChange.decode(payload("closed", ["presentationId": .string("old")])))
        #expect(stale.applied(to: [first]) == [first])

        for bad in [payload("opened"), payload("presented", ["artifactId": .string("<absent>")]),
                    payload("closed", ["presentationId": .string("<absent>")]), payload("dismissed", ["agentId": .string("")]),
                    .object(["agentId": .string("a"), "projectId": .string("p"), "presentationId": .string("x")]), .string("presented")] {
            #expect(A.PresentationChange.decode(bad) == nil, "\(bad)")
        }
    }

    @Test func dismissCommandEncodesExactlyItsFields() throws {
        let command = AnnexCommand(commandID: "c", epoch: "e", kind: .dismissArtifactPresentation(agentID: "river", presentationID: "p1"))
        #expect(command.type == "agent.artifactPresentation.dismiss")
        #expect(command.agentReference == "river")
        let body = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(body == .object(["version": .integer(1), "commandId": .string("c"), "epoch": .string("e"),
                                 "type": .string("agent.artifactPresentation.dismiss"), "agentId": .string("river"), "presentationId": .string("p1")]))
        #expect(throws: AnnexTransportError.self) {
            try AnnexCommand(epoch: "e", kind: .dismissArtifactPresentation(agentID: "river", presentationID: "")).encoded()
        }
    }
}
