import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// High-signal behavioral and security tests for `CompanionDispatcherHelperPermission`,
/// `CompanionChatLinks`, `CompanionFileStat`, and `CompanionTerminalLinks`.
@Suite struct CompanionPermissionsFileStatAndLinksMutationEfficacyTests {

    // MARK: - Helpers

    private static func permissionEvent(
        type: String = "permission_request",
        agentID: String = "helper-1",
        requestID: String = "req-1",
        title: String = "Run tests",
        tool: String = "Bash",
        options: [AnnexJSON] = [
            .object(["optionId": .string("allow"), "label": .string("Allow"), "kind": .string("allow_once")]),
            .object(["optionId": .string("deny"), "label": .string("Deny"), "kind": .string("reject_once")]),
        ],
        truncated: Bool = false
    ) -> AnnexJSON {
        var rawInput: [String: AnnexJSON] = ["command": .string("swift test")]
        if truncated {
            rawInput["toolInputTruncated"] = .object(["originalBytes": .integer(1_048_576)])
        }
        return .object([
            "type": .string(type),
            "agentId": .string(agentID),
            "sessionId": .null,
            "ts": .integer(1_765_000_000_000),
            "data": .object([
                "requestId": .string(requestID),
                "title": .string(title),
                "toolName": .string(tool),
                "rawInput": .object(rawInput),
                "options": .array(options),
            ]),
        ])
    }

    private static func agentRow(
        agentID: String = "helper-1",
        controllerHelper: AnnexJSON? = .bool(true),
        label: AnnexJSON? = .string("Build helper"),
        event: AnnexJSON? = nil
    ) -> AnnexJSON {
        var dict: [String: AnnexJSON] = [
            "agentId": .string(agentID),
            "status": .string("running"),
        ]
        if let controllerHelper { dict["controllerHelper"] = controllerHelper }
        if let label { dict["agentLabel"] = label }
        if let event { dict["pendingPermissionEvent"] = event }
        return .object(dict)
    }

    private static func terminalScreen(_ text: String, cols: Int = 120, rows: Int = 24) -> CompanionTerminalScreen {
        var screen = CompanionTerminalScreen(cols: cols, rows: rows)
        screen.feed(text)
        return screen
    }

    // MARK: - CompanionDispatcherHelperPermission

    @Test func helperPermissionSlotIdentityLabelsAndSyntheticAgentContract() {
        let customOptions: [CompanionApprovalOption] = [
            .init(id: "o1", label: "Approve once", kind: .allowOnce),
            .init(id: "o2", label: "Block command", kind: .rejectOnce),
        ]
        let approvalA = CompanionApproval(id: "req-1", toolName: "Bash", summary: "Run", options: customOptions)
        let approvalB = CompanionApproval(id: "req-2", toolName: "Bash", summary: "Run", options: [])

        let hostA = CompanionDispatcherHelperPermission(hostID: "host-a", agentID: "h1", label: "Scout", approval: approvalA)
        let hostB = CompanionDispatcherHelperPermission(hostID: "host-b", agentID: "h1", label: "Scout", approval: approvalA)
        let nextReq = CompanionDispatcherHelperPermission(hostID: "host-a", agentID: "h1", label: "Scout", approval: approvalB)

        // Slot must encode hostID, agentID, and approval.id so cross-host cleanup and sequential requests never collide.
        #expect(hostA.id == hostA.slot)
        #expect(hostA.slot == "host-a:helper-permission:h1:req-1")
        #expect(hostA.slot != hostB.slot)
        #expect(hostB.slot.hasPrefix("host-b:"))
        #expect(hostA.slot != nextReq.slot)
        #expect(nextReq.slot == "host-a:helper-permission:h1:req-2")

        // Option labels use desktop-provided allowOnce/rejectOnce text, falling back to Allow/Deny when absent.
        #expect(hostA.allowLabel == "Approve once")
        #expect(hostA.denyLabel == "Block command")
        #expect(nextReq.allowLabel == "Allow")
        #expect(nextReq.denyLabel == "Deny")

        // Synthetic agent card carries dispatcher project target and .approval status.
        #expect(hostA.agent.id == CompanionTarget(hostID: "host-a", projectID: CompanionDispatcher.defaultProjectID, agentID: "h1"))
        #expect(hostA.agent.name == "Scout")
        #expect(hostA.agent.subtitle.isEmpty)
        #expect(hostA.agent.status == .approval)
    }

    @Test func helperPermissionListEnforcesHelperFlagNonEmptyAgentIDEventTypeAndLabelFallback() throws {
        let validEvent = Self.permissionEvent(agentID: "h-valid", requestID: "req-valid")
        let truncatedEvent = Self.permissionEvent(agentID: "h-cut", requestID: "req-cut", truncated: true)
        let wrongTypeEvent = Self.permissionEvent(type: "question", agentID: "h-wrong-type", requestID: "req-q")
        let ordinaryEvent = Self.permissionEvent(agentID: "ordinary-1", requestID: "req-ord")

        let state: AnnexJSON = .object([
            "agents": .array([
                // Ordinary agent WITH a valid permission_request event must never be admitted as a helper.
                Self.agentRow(agentID: "ordinary-1", controllerHelper: nil, label: .string("Worker"), event: ordinaryEvent),
                Self.agentRow(agentID: "ordinary-2", controllerHelper: .bool(false), label: .string("Worker 2"), event: ordinaryEvent),
                // Empty agentId must be rejected even with controllerHelper == true and a valid event.
                Self.agentRow(agentID: "", controllerHelper: .bool(true), label: .string("Ghost"), event: validEvent),
                // Wrong event type must be rejected even if the event data parses as an approval.
                Self.agentRow(agentID: "h-wrong-type", controllerHelper: .bool(true), label: .string("Helper"), event: wrongTypeEvent),
                // Empty label falls back directly on permission.label (not just downstream voice resolution).
                Self.agentRow(agentID: "h-valid", controllerHelper: .bool(true), label: .string(""), event: validEvent),
                // Missing label also falls back, and toolInputTruncated enforces deny-only.
                Self.agentRow(agentID: "h-cut", controllerHelper: .bool(true), label: nil, event: truncatedEvent),
            ])
        ])

        let rows = CompanionDispatcherHelperPermission.list(from: state, hostID: "studio")
        #expect(rows.map(\.agentID) == ["h-valid", "h-cut"])

        let valid = try #require(rows.first)
        #expect(valid.label == "Dispatcher helper")
        #expect(valid.agent.name == "Dispatcher helper")
        #expect(valid.canAllow)

        let cut = try #require(rows.last)
        #expect(cut.label == "Dispatcher helper")
        #expect(cut.approval.sourceTruncated)
        #expect(!cut.canAllow)
    }

    // MARK: - CompanionChatLinks

    @Test func folderEntryOpensAndListingPathJoiningCoversPOSIXAndWindowsSeparators() {
        #expect(CompanionFolderEntry(name: "a.md", kind: .file, size: 10).opens)
        #expect(CompanionFolderEntry(name: "docs", kind: .directory).opens)
        #expect(CompanionFolderEntry(name: "latest.md", kind: .symlink).opens)
        #expect(!CompanionFolderEntry(name: "fifo", kind: .other).opens)

        let entry = CompanionFolderEntry(name: "notes.md", kind: .file, size: 42)
        // POSIX without and with trailing slash.
        #expect(CompanionFolderListing(path: "/work/app", name: "app", entries: [], truncated: false).path(of: entry) == "/work/app/notes.md")
        #expect(CompanionFolderListing(path: "/work/app/", name: "app", entries: [], truncated: false).path(of: entry) == "/work/app/notes.md")
        #expect(CompanionFolderListing(path: "/", name: "/", entries: [], truncated: false).path(of: entry) == "/notes.md")

        // Windows with no trailing separator, trailing backslash, and trailing forward slash.
        #expect(CompanionFolderListing(path: #"C:\work"#, name: "work", entries: [], truncated: false, windows: true).path(of: entry) == #"C:\work\notes.md"#)
        #expect(CompanionFolderListing(path: #"C:\work\"#, name: "work", entries: [], truncated: false, windows: true).path(of: entry) == #"C:\work\notes.md"#)
        #expect(CompanionFolderListing(path: "C:/work/", name: "work", entries: [], truncated: false, windows: true).path(of: entry) == "C:/work/notes.md")
    }

    @Test func linkTargetRejectsEmptyPathsUnsafeSegmentsAndHonorsExactTruncationBoundaries() throws {
        // Empty paths must be rejected for both files and directories.
        let malformedPayloads: [AnnexJSON] = [
            .object(["version": .integer(1), "type": .string("file"), "path": .string(""), "name": .string("a.md"), "kind": .string("text")]),
            .object(["version": .integer(1), "type": .string("directory"), "path": .string(""), "name": .string("dir"), "entries": .array([])]),
            .object(["version": .integer(1), "type": .string("file"), "path": .string("/a.md"), "name": .string("a.md")]),
        ]
        for payload in malformedPayloads {
            #expect(throws: AnnexTransportError.malformedResponse) {
                try CompanionLinkTarget(json: payload)
            }
        }

        // Unsafe single-segment names ("", ".", bare "..", "/", "\\", NUL) must be dropped;
        // non-file entries must not retain size metadata; desktop truncated=true must be preserved.
        func makeEntry(_ name: String, kind: String = "file", size: Int64? = 12) -> AnnexJSON {
            var dict: [String: AnnexJSON] = ["name": .string(name), "kind": .string(kind)]
            if let size { dict["size"] = .integer(size) }
            return .object(dict)
        }
        let unsafeDir: AnnexJSON = .object([
            "version": .integer(1),
            "type": .string("directory"),
            "path": .string("/work/docs"),
            "name": .string("docs"),
            "truncated": .bool(true),
            "entries": .array([
                makeEntry(""),
                makeEntry("."),
                makeEntry(".."),
                makeEntry("a/b.md"),
                makeEntry(#"a\b.md"#),
                makeEntry("safe\0evil.md"),
                makeEntry("good.md", kind: "file", size: 99),
                makeEntry("sub", kind: "directory", size: 4096),
                makeEntry("link.md", kind: "symlink", size: 24),
            ]),
        ])
        guard case .directory(let filtered) = try CompanionLinkTarget(json: unsafeDir) else {
            Issue.record("Expected directory target")
            return
        }
        #expect(filtered.truncated)
        #expect(filtered.entries == [
            CompanionFolderEntry(name: "good.md", kind: .file, size: 99),
            CompanionFolderEntry(name: "sub", kind: .directory, size: nil),
            CompanionFolderEntry(name: "link.md", kind: .symlink, size: nil),
        ])

        // Exact maximumEntries (500) with truncated=false must NOT be flagged truncated; 501 MUST be capped & flagged.
        let exact500 = (0..<CompanionFolderListing.maximumEntries).map { makeEntry("f\($0).md") }
        let atCapJSON: AnnexJSON = .object([
            "version": .integer(1), "type": .string("directory"), "path": .string("/work"),
            "name": .string("work"), "truncated": .bool(false), "entries": .array(exact500),
        ])
        guard case .directory(let atCap) = try CompanionLinkTarget(json: atCapJSON) else {
            Issue.record("Expected directory at cap")
            return
        }
        #expect(atCap.entries.count == CompanionFolderListing.maximumEntries)
        #expect(!atCap.truncated)

        let over500 = exact500 + [makeEntry("overflow.md")]
        let overCapJSON: AnnexJSON = .object([
            "version": .integer(1), "type": .string("directory"), "path": .string("/work"),
            "name": .string("work"), "truncated": .bool(false), "entries": .array(over500),
        ])
        guard case .directory(let overCap) = try CompanionLinkTarget(json: overCapJSON) else {
            Issue.record("Expected directory over cap")
            return
        }
        #expect(overCap.entries.count == CompanionFolderListing.maximumEntries)
        #expect(overCap.truncated)
    }

    @Test @MainActor func openLinkEnforcesExactMaxBytesAndSizeFallbackSemantics() async throws {
        // Exact maximumFileBytes must load (not tooLarge); maximumFileBytes + 1 must refuse without calling load.
        var loadCalls = 0
        let atLimit = try await CompanionContentReference.open(
            link: "exact.txt",
            hostName: "Mac",
            maximumFileBytes: 1024,
            resolve: { _ in .file(path: "/work/exact.txt", name: "exact.txt", kind: "text", size: 1024) },
            load: { _ in
                loadCalls += 1
                return .init(kind: "text", name: "exact.txt", text: "ok")
            }
        )
        #expect(loadCalls == 1)
        #expect(!atLimit.tooLarge)
        #expect(atLimit.size == 1024)

        let overLimit = try await CompanionContentReference.open(
            link: "over.txt",
            hostName: "Mac",
            maximumFileBytes: 1024,
            resolve: { _ in .file(path: "/work/over.txt", name: "over.txt", kind: "text", size: 1025) },
            load: { _ in
                loadCalls += 1
                return .init(kind: "text", name: "over.txt", text: "should not load")
            }
        )
        #expect(loadCalls == 1)
        #expect(overLimit.tooLarge)
        #expect(overLimit.size == 1025)

        // Zero-byte resolved size is preserved when load omits size; negative resolved size is ignored.
        let emptyFile = try await CompanionContentReference.open(
            link: "empty.txt",
            hostName: "Mac",
            resolve: { _ in .file(path: "/work/empty.txt", name: "empty.txt", kind: "text", size: 0) },
            load: { _ in .init(kind: "text", name: "empty.txt", text: "") }
        )
        #expect(emptyFile.size == 0)

        let negativeSize = try await CompanionContentReference.open(
            link: "neg.txt",
            hostName: "Mac",
            resolve: { _ in .file(path: "/work/neg.txt", name: "neg.txt", kind: "text", size: -1) },
            load: { _ in .init(kind: "text", name: "neg.txt", text: "hi") }
        )
        #expect(negativeSize.size == nil)

        // Size already returned by load must never be overwritten by resolve's declared size.
        let preserved = try await CompanionContentReference.open(
            link: "known.txt",
            hostName: "Mac",
            resolve: { _ in .file(path: "/work/known.txt", name: "known.txt", kind: "text", size: 9999) },
            load: { _ in .init(kind: "text", name: "known.txt", size: 123, text: "abc") }
        )
        #expect(preserved.size == 123)
    }

    // MARK: - CompanionFileStat

    @Test func rawPathHexKeyIsLowercaseASCIIAndSeparatesNFCAndNFD() {
        let nfc = CompanionRawPath("caf\u{00E9}")
        let nfd = CompanionRawPath("cafe\u{0301}")
        #expect(nfc.string == nfd.string)
        #expect(nfc != nfd)
        #expect(nfc.hexKey == "636166c3a9")
        #expect(nfd.hexKey == "63616665cc81")
        #expect(nfc.hexKey != nfd.hexKey)
    }

    @Test func statCacheOwnershipBeginRevisionAdvanceAndInFlightGuards() {
        var cache = CompanionFileStatCache()
        let owner1 = cache.begin()
        #expect(cache.revision == 0)

        // Stale token cannot admit batches or cancel an active owner.
        let bogusToken = UUID()
        #expect(cache.nextBatch(["a.md"], generation: bogusToken, now: 0).isEmpty)

        // Admit a path under owner1; calling begin() while pending is non-empty must advance revision.
        #expect(cache.nextBatch(["inflight.md"], generation: owner1, now: 0) == ["inflight.md"])
        let owner2 = cache.begin()
        #expect(cache.revision == 1)

        // Stale owner1 calling cancel() must NOT disturb owner2's pending lookup or revision.
        #expect(cache.nextBatch(["active.md"], generation: owner2, now: 1) == ["active.md"])
        cache.cancel(generation: owner1)
        #expect(cache.revision == 1)

        // While "active.md" is still pending, advancing revision must NOT re-admit a duplicate in-flight lookup.
        cache.advanceRevision()
        #expect(cache.revision == 2)
        #expect(cache.nextBatch(["active.md"], generation: owner2, now: 2).isEmpty)

        // Owner2 can still complete its unaffected pending lookup.
        cache.complete(["active.md"], confirmed: ["active.md"], generation: owner2)
        #expect(cache.isConfirmed("active.md"))

        // Calling begin() when pending is empty leaves revision unchanged.
        let owner3 = cache.begin()
        #expect(cache.revision == 2)

        // Clearing an in-flight lookup at explicit revision R must not allow a second admission for that same revision R.
        #expect(cache.nextBatch(["once.md"], generation: owner3, revision: 2, now: 3) == ["once.md"])
        let owner4 = cache.begin() // clears pending and advances revision to 3
        #expect(cache.revision == 3)
        #expect(cache.nextBatch(["once.md"], generation: owner4, revision: 2, now: 4).isEmpty)
        #expect(cache.nextBatch(["once.md"], generation: owner4, revision: 3, now: 4) == ["once.md"])
    }

    @Test func statCacheRollingWindowExactBoundaryDeadlineCalculationAndCapacityReAdmission() {
        var cache = CompanionFileStatCache()
        let owner = cache.begin()

        // Exhaust the 3-per-60s budget at staggered timestamps (0, 10, 20) across revisions 1, 2, 3.
        for (revIndex, ts) in [0.0, 10.0, 20.0].enumerated() {
            cache.advanceRevision()
            let batch = cache.nextBatch(["throttled.md"], generation: owner, now: ts)
            #expect(batch == ["throttled.md"], "Attempt \(revIndex + 1)")
            cache.complete(batch, confirmed: [], generation: owner)
        }
        #expect(cache.revision == 3)

        // Already attempted in revision 3 -> no cooldown deadline for revision 3.
        #expect(cache.nextAdmissionDeadline(["throttled.md"], revision: 3, now: 25.0) == nil)
        // New demand revision 4 -> deadline must be oldest attempt + 60 (0 + 60 = 60.0), not newest + 60 (80.0).
        #expect(cache.nextAdmissionDeadline(["throttled.md"], revision: 4, now: 25.0) == 60.0)

        // When the 3rd attempt at revision 3 is cancelled before completion, hasAnswer(revision: 3) is false and
        // pending is empty, yet lastAttemptRevision == 3 must still suppress a cooldown timer for revision 3.
        var cancelledCache = CompanionFileStatCache()
        let cOwner = cancelledCache.begin()
        for ts in [0.0, 10.0] {
            cancelledCache.advanceRevision()
            let batch = cancelledCache.nextBatch(["cancelled-at-cap.md"], generation: cOwner, now: ts)
            #expect(batch == ["cancelled-at-cap.md"])
            cancelledCache.complete(batch, confirmed: [], generation: cOwner)
        }
        cancelledCache.advanceRevision()
        #expect(cancelledCache.nextBatch(["cancelled-at-cap.md"], generation: cOwner, now: 20.0) == ["cancelled-at-cap.md"])
        cancelledCache.cancel(generation: cOwner)
        #expect(!cancelledCache.hasAnswer("cancelled-at-cap.md", revision: 3))
        #expect(cancelledCache.nextAdmissionDeadline(["cancelled-at-cap.md"], revision: 3, now: 25.0) == nil)
        #expect(cancelledCache.nextAdmissionDeadline(["cancelled-at-cap.md"], revision: 4, now: 25.0) == 60.0)

        // Exact 60.0s boundary: blocked at 59.999, re-admitted at exact 60.0.
        cache.advanceRevision()
        #expect(cache.nextBatch(["throttled.md"], generation: owner, now: 59.999).isEmpty)
        let admittedAt60 = cache.nextBatch(["throttled.md"], generation: owner, now: 60.0)
        #expect(admittedAt60 == ["throttled.md"])
        cache.complete(admittedAt60, confirmed: [], generation: owner)

        // Fill a fresh cache to exact capacity (2,000) distinct paths; existing tracked paths must still re-admit on new revision.
        var fullCache = CompanionFileStatCache()
        let fullOwner = fullCache.begin()
        let allTracked = (0..<CompanionFileStatCache.capacity).map { "tracked-\($0).md" }
        var totalAdmitted = 0
        while true {
            let batch = fullCache.nextBatch(allTracked, generation: fullOwner, now: 0)
            if batch.isEmpty { break }
            totalAdmitted += batch.count
            fullCache.complete(batch, confirmed: [], generation: fullOwner)
        }
        #expect(totalAdmitted == CompanionFileStatCache.capacity)

        fullCache.advanceRevision()
        let reAdmitted = fullCache.nextBatch(["tracked-0.md", "brand-new-over-cap.md"], generation: fullOwner, now: 1)
        #expect(reAdmitted == ["tracked-0.md"])
    }

    @Test func statPathsStripsLocationAndResponseValidates200RowCapAndStrictBooleanExists() throws {
        // Direct .file reference with :line:col location must strip the suffix in statPaths().
        #expect(CompanionContentReference.file("Sources/App/Main.swift:42:7").statPaths() == ["Sources/App/Main.swift"])
        #expect(CompanionContentReference.file("Sources/App/Main.swift:12").statPaths() == ["Sources/App/Main.swift"])
        #expect(CompanionContentReference.image("abc.png").statPaths().isEmpty)
        #expect(CompanionContentReference.image("abc.png").statConfirmed(in: .init()))

        // Exact 200-row response must be accepted (only >200 is malformed).
        let paths200 = (0..<200).map { "f\($0).md" }
        let rows200: [AnnexJSON] = paths200.map { .object(["path": .string($0), "exists": .bool(true)]) }
        let response200: AnnexJSON = .object(["version": .integer(1), "paths": .array(rows200)])
        let confirmed200 = try CompanionFileStatResponse.confirmed(response200, requested: paths200)
        #expect(confirmed200.count == 200)

        // Only explicit .bool(true) authorizes a path; missing, null, string, and integer values must not confirm.
        let strictExists: AnnexJSON = .object([
            "version": .integer(1),
            "paths": .array([
                .object(["path": .string("missing-flag.md")]),
                .object(["path": .string("null-flag.md"), "exists": .null]),
                .object(["path": .string("string-true.md"), "exists": .string("true")]),
                .object(["path": .string("int-one.md"), "exists": .integer(1)]),
                .object(["path": .string("real-true.md"), "exists": .bool(true)]),
            ]),
        ])
        let requested = ["missing-flag.md", "null-flag.md", "string-true.md", "int-one.md", "real-true.md"]
        #expect(try CompanionFileStatResponse.confirmed(strictExists, requested: requested) == ["real-true.md"])
    }

    // MARK: - CompanionTerminalLinks

    @Test func terminalLinkInitializerValidatesHostSchemesAndScalarBoundaries() throws {
        // Plain http and https with host succeed, including ASCII boundary '!' (0x21) and '~' (0x7E).
        let httpLink = try #require(CompanionTerminalLink("http://plain.example.test:8080/health"))
        #expect(httpLink.host == "plain.example.test")
        #expect(httpLink.id == httpLink.text)

        let bangLink = try #require(CompanionTerminalLink("https://docs.example.test/a!b~c"))
        #expect(bangLink.host == "docs.example.test")

        let upperScheme = try #require(CompanionTerminalLink("HTTPS://UPPER.EXAMPLE.TEST/Path"))
        #expect(upperScheme.host.lowercased() == "upper.example.test")

        // Non-http(s) schemes must be rejected directly by CompanionTerminalLink.init?.
        for disallowedScheme in [
            "ftp://files.example.test/archive.tgz",
            "file:///etc/hosts",
            "javascript://example.test/%0aalert(1)",
            "ssh://git.example.test/repo",
            "mailto:user@example.test",
        ] {
            #expect(CompanionTerminalLink(disallowedScheme) == nil, "Should reject \(disallowedScheme)")
        }

        // Hostless http/https URLs must be rejected.
        for hostless in ["http:///etc/passwd", "https:///path", "http://", "https://"] {
            #expect(CompanionTerminalLink(hostless) == nil, "Should reject hostless \(hostless)")
        }

        // Space (0x20), C0 controls, DEL (0x7F), and C1 controls (0x80..0x9F) must all be rejected.
        for controlURL in [
            "https://example.test/has space",
            "https://example.test/has\tTab",
            "https://example.test/has\u{007F}del",
            "https://example.test/has\u{0085}nel",
            "https://example.test/has\u{009B}csi",
        ] {
            #expect(CompanionTerminalLink(controlURL) == nil, "Should reject control char in \(controlURL.debugDescription)")
        }
    }

    @Test func terminalScreenLinksHandleCaseInsensitiveSchemesLookbehindAndFrameDelimiters() {
        // Case-insensitive HTTP/HTTPS and plain http:// in terminal text.
        let schemes = Self.terminalScreen("Try HTTP://alpha.example.test/1 and HTTPS://beta.example.test/2 and http://gamma.example.test/3")
        #expect(schemes.links().map(\.text) == [
            "http://gamma.example.test/3",
            "HTTPS://beta.example.test/2",
            "HTTP://alpha.example.test/1",
        ])

        // Alphanumeric lookbehind: URLs glued to a preceding letter or digit must not match.
        let glued = Self.terminalScreen("prefixhttps://embedded.example.test/a 9http://num.example.test/b")
        #expect(glued.links().isEmpty)

        // Angle brackets, backticks, and pipes terminate matched URLs cleanly.
        let delimited = Self.terminalScreen("<https://angle.example.test/a> `https://tick.example.test/b` |https://pipe.example.test/c|")
        #expect(delimited.links().map(\.text) == [
            "https://pipe.example.test/c",
            "https://tick.example.test/b",
            "https://angle.example.test/a",
        ])
    }
}
