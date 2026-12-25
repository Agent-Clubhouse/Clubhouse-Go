import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Behavioral tests targeting security boundaries in managed-hook decoding, review state machine,
/// and queued approval delivery uncovered by Track M2 mutation testing.
@Suite @MainActor struct CompanionSecurityMutationEfficacyTests {
    private typealias Failure = CompanionManagedHookError
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "durable_1")
    private let digest = String(repeating: "a", count: 64)
    private var pin: CompanionManagedHookPin {
        .init(key: .init(pluginID: "plugin", constituentKey: "guard"), reviewID: "review-1", expectedDigest: digest)
    }

    // MARK: Helpers

    private func encode(_ json: AnnexJSON) throws -> Data {
        try JSONEncoder().encode(json)
    }

    private func replyData(_ branches: [String: AnnexJSON], version: Int64 = 1,
                           capabilities: AnnexJSON = CompanionManagedHookReply.capabilities) throws -> Data {
        try encode(.object(branches.merging(["version": .integer(version), "capabilities": capabilities]) { a, _ in a }))
    }

    private func decodeReply(_ branches: [String: AnnexJSON], version: Int64 = 1,
                             capabilities: AnnexJSON = CompanionManagedHookReply.capabilities) throws -> CompanionManagedHookReply {
        try CompanionManagedHookReply(wire: replyData(branches, version: version, capabilities: capabilities))
    }

    private func mutating(_ json: AnnexJSON, at path: [String], to value: AnnexJSON?) -> AnnexJSON {
        func step(_ node: AnnexJSON, _ rest: ArraySlice<String>) -> AnnexJSON {
            guard let key = rest.first else { return value ?? .null }
            if case .array(var rows) = node, let index = Int(key) {
                rows[index] = step(rows[index], rest.dropFirst())
                return .array(rows)
            }
            guard case .object(var fields) = node else { return node }
            fields[key] = rest.count == 1 ? value : step(fields[key] ?? .null, rest.dropFirst())
            return .object(fields)
        }
        return path.isEmpty ? json : step(json, path[...])
    }

    private func sampleReviewJSON(hookIndex: Int = 0, state: String = "reviewed", reviewID: String? = "review-1",
                                  expiresAt: Date? = nil, edits: [([String], AnnexJSON?)] = []) -> AnnexJSON {
        let sample = CompanionManagedHooksSample()
        var doc = sample.review(sample.hooks[hookIndex])
        doc = mutating(doc, at: ["status", "state"], to: .string(state))
        doc = mutating(doc, at: ["status", "reviewId"], to: reviewID.map(AnnexJSON.string) ?? .null)
        if let expiresAt {
            doc = mutating(doc, at: ["status", "expiresAt"], to: .integer(Int64(expiresAt.timeIntervalSince1970 * 1000)))
        }
        for (path, val) in edits {
            doc = mutating(doc, at: path, to: val)
        }
        return doc
    }

    private func reviewDocument(_ edits: [([String], AnnexJSON?)] = []) throws -> Data {
        try encode(sampleReviewJSON(edits: edits))
    }

    private func assembleAndInspect(reviewJSON: AnnexJSON, pin: CompanionManagedHookPin? = nil,
                                    inspectionExpiresAt: Date? = nil, assembledAt: Date? = nil,
                                    verifiedAt: Date? = nil) throws -> CompanionManagedHookInspected {
        let bytes = try encode(reviewJSON)
        let decodedStatus = try CompanionManagedHookStatus(json: reviewJSON["status"] ?? .null)
        let effectivePin = pin ?? CompanionManagedHookPin(key: decodedStatus.key,
                                                          reviewID: decodedStatus.reviewID ?? "review-1",
                                                          expectedDigest: decodedStatus.planDigest)
        let inspExpiry = inspectionExpiresAt ?? start.addingTimeInterval(600)
        let inspection = CompanionManagedHookInspection(id: "inspection-1", size: bytes.count,
                                                        sha256: CompanionManagedHookDigest.sha256(bytes),
                                                        expiresAt: inspExpiry)
        var assembly = try CompanionManagedHookAssembly(pin: effectivePin, inspection: inspection, now: assembledAt ?? start)
        try assembly.append(.init(offset: 0, data: bytes, nextOffset: bytes.count, isComplete: true, contentProof: "proof-1"),
                            now: assembledAt ?? start)
        return try CompanionManagedHookInspected(assembly, now: verifiedAt ?? start)
    }

    private func sampleMCP(origin: String, route: String) -> AnnexJSON {
        .object([
            "id": .string("mcp-1"), "revision": .integer(1), "origin": .string(origin),
            "serverKey": .string("server-1"), "transport": .string("stdio"),
            "definitionSha256": .string(digest), "envNames": .array([]),
            "selected": .bool(true), "excluded": .bool(false), "route": .string(route)
        ])
    }

    private actor ErrorTransport: AnnexTransporting {
        let error: Error
        init(_ error: Error) { self.error = error }
        func managedHooks(projectID: String, agentID: String, body: Data) async throws -> AnnexHTTPResponse {
            throw error
        }
        func events() async -> AsyncThrowingStream<AnnexTransportEvent, Error> { .init { $0.finish() } }
        func connect() async throws {}
        func disconnect() async {}
        func read(_ route: AnnexReadRoute) async throws -> AnnexJSON { throw AnnexTransportError.disconnected }
        func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt { throw AnnexTransportError.disconnected }
    }

    // MARK: - CompanionManagedHooksDecoding: bounds, identifiers, digests, paths, and contracts

    @Test func arrayIntegerAndTextBoundariesAreInclusiveUpToExactLimit() throws {
        // Array bound (max 128 for envNames/restrictions): 128 passes, 129 fails.
        let okRows = Array(repeating: AnnexJSON.string("ok"), count: 128)
        let overRows = Array(repeating: AnnexJSON.string("ok"), count: 129)
        _ = try CompanionManagedHookReview(wire: reviewDocument([(["restrictions"], .array(okRows))]))
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([(["restrictions"], .array(overRows))]))
        }

        // Integer maximum is inclusive (timeoutSeconds max 60, maximumSafeInteger = 2^53 - 1).
        let maxSafe: Int64 = 9_007_199_254_740_991
        let maxTimeoutReview = try CompanionManagedHookReview(wire: reviewDocument([
            (["timeoutSeconds"], .integer(60)),
            (["finalPlan", "projection", "handlerOrder", "0", "timeoutSeconds"], .integer(60)),
            (["finalPlan", "projection", "instructions", "bytes"], .integer(maxSafe))
        ]))
        #expect(maxTimeoutReview.timeoutSeconds == 60)

        // Zero timeout and maximumSafeInteger + 1 are refused.
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([(["timeoutSeconds"], .integer(0))]))
        }
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([
                (["finalPlan", "projection", "instructions", "bytes"], .integer(maxSafe + 1))
            ]))
        }

        // Text length is counted in UTF-16 code units, inclusive of max (128 for matcher.pattern).
        let exactASCII = String(repeating: "a", count: 128)
        let overASCII = String(repeating: "a", count: 129)
        let exactEmoji = String(repeating: "😀", count: 64)  // 64 Characters, 128 UTF-16 units
        let overEmoji = String(repeating: "😀", count: 65)   // 65 Characters, 130 UTF-16 units

        _ = try CompanionManagedHookReview(wire: reviewDocument([
            (["matcher"], .object(["language": .string("exact"), "pattern": .string(exactASCII)]))
        ]))
        _ = try CompanionManagedHookReview(wire: reviewDocument([
            (["matcher"], .object(["language": .string("exact"), "pattern": .string(exactEmoji)]))
        ]))
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([
                (["matcher"], .object(["language": .string("exact"), "pattern": .string(overASCII)]))
            ]))
        }
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([
                (["matcher"], .object(["language": .string("exact"), "pattern": .string(overEmoji)]))
            ]))
        }
    }

    @Test func identifierDigestAndRequestPinValidationRejectsBoundaryViolations() throws {
        // Exact 128-byte identifier passes; 129-byte identifier fails.
        let maxID = String(repeating: "a", count: 128)
        let overID = String(repeating: "a", count: 129)
        _ = try CompanionManagedHookRequest.propose(.init(pluginID: maxID, constituentKey: "guard")).wireBody()
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookRequest.propose(.init(pluginID: overID, constituentKey: "guard")).wireBody()
        }

        // Identifiers cannot contain '/', start with punctuation, or be prototype/constructor.
        for badID in ["a/b", "-leading", "_leading", ".leading", "prototype", "constructor"] {
            #expect(throws: Failure.invalid) {
                try CompanionManagedHookRequest.propose(.init(pluginID: badID, constituentKey: "guard")).wireBody()
            }
        }

        // Constituent key and review ID are independently validated on outgoing requests.
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookRequest.propose(.init(pluginID: "valid", constituentKey: "../bad")).wireBody()
        }
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookRequest.review(.init(key: pin.key, reviewID: "../bad", expectedDigest: digest)).wireBody()
        }

        // Digests must be exactly 64 lowercase hex characters (no 65-char overruns, no 'g').
        for badDigest in [String(repeating: "a", count: 65), String(repeating: "a", count: 63) + "g"] {
            #expect(throws: Failure.invalid) {
                try CompanionManagedHookRequest.review(.init(key: pin.key, reviewID: "review-1", expectedDigest: badDigest)).wireBody()
            }
        }
    }

    @Test func planDigestVersionAndAlgorithmAreVerified() throws {
        let sample = CompanionManagedHooksSample()
        let baseStatus = sample.status(sample.hooks[0])
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookStatus(json: mutating(baseStatus, at: ["executionPlanDigest", "version"], to: .integer(2)))
        }
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookStatus(json: mutating(baseStatus, at: ["executionPlanDigest", "algorithm"], to: .string("sha512")))
        }
    }

    @Test func planTextPathsEnvironmentNamesAndRepositoryURLsAreEnforced() throws {
        // Environment names may start with '_' or letter, never a digit.
        _ = try CompanionManagedHookReview(wire: reviewDocument([
            (["finalPlan", "projection", "handlerOrder", "0", "envNames"], .array([.string("_OK"), .string("OK_1")]))
        ]))
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([
                (["finalPlan", "projection", "handlerOrder", "0", "envNames"], .array([.string("1BAD")]))
            ]))
        }

        // Plan text rejects control characters, UNC paths, drive paths, and embedded paths after delimiters.
        for badPattern in ["hello\tworld", "hello\nworld", #"\\server\share"#, #"C:\Windows"#, "D:/tools", "run /etc/passwd", "arg=~/secret"] {
            #expect(throws: Failure.invalid) {
                try CompanionManagedHookReview(wire: reviewDocument([
                    (["finalPlan", "projection", "handlerOrder", "0", "matcher"],
                     .object(["language": .string("exact"), "pattern": .string(badPattern)]))
                ]))
            }
        }

        // Relative file paths reject '~' and '\'.
        for badPath in ["dir/foo~bar", #"dir\guard.js"#] {
            #expect(throws: Failure.invalid) {
                try CompanionManagedHookReview(wire: reviewDocument([(["files", "0", "path"], .string(badPath))]))
            }
        }

        // Member paths must be NFC-normalized and no component may end with '.' or ' '.
        _ = try CompanionManagedHookReview(wire: reviewDocument([
            (["finalPlan", "projection", "instructions", "destination"], .string("caf\u{00E9}.md"))
        ]))
        for badMember in ["cafe\u{0301}.md", "CLAUDE.md.", "CLAUDE.md ", "dir./CLAUDE.md", "dir /CLAUDE.md"] {
            #expect(throws: Failure.invalid) {
                try CompanionManagedHookReview(wire: reviewDocument([
                    (["finalPlan", "projection", "instructions", "destination"], .string(badMember))
                ]))
            }
        }

        // Repository URL must use https.
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([
                (["finalPlan", "provenance", "0", "repositoryUrl"], .string("http://example.com/plugins/shell-guard"))
            ]))
        }
    }

    @Test func replySizeVersionInspectionSizeChunkCapacityAndProofIdentifierAreEnforced() throws {
        // Valid JSON reply padded to exact replyBytes succeeds; replyBytes + 1 fails even when valid JSON.
        let minimal = try replyData(["statuses": .array([])])
        let exactLimit = minimal + Data(repeating: 0x20, count: CompanionManagedHookLimits.replyBytes - minimal.count)
        let overLimit = exactLimit + Data([0x20])
        #expect(try CompanionManagedHookReply(wire: exactLimit) == .statuses([]))
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReply(wire: overLimit)
        }

        // Reply version must be 1.
        #expect(throws: Failure.invalid) {
            try decodeReply(["statuses": .array([])], version: 2)
        }

        // Inspection size must be >= 1.
        #expect(throws: Failure.invalid) {
            try decodeReply(["inspection": .object([
                "id": .string("insp-1"), "size": .integer(0),
                "sha256": .string(digest), "expiresAt": .integer(1_800_000_600_000)
            ])])
        }

        // Full-size 48 KiB chunk decodes cleanly.
        let fullRaw = Data(repeating: 0x42, count: CompanionManagedHookLimits.chunkBytes)
        let fullReply = try decodeReply(["chunk": .object([
            "offset": .integer(0), "data": .string(fullRaw.base64EncodedString()),
            "nextOffset": .integer(Int64(fullRaw.count)), "complete": .bool(false)
        ])])
        #expect(fullReply == .chunk(.init(offset: 0, data: fullRaw, nextOffset: fullRaw.count, isComplete: false, contentProof: nil)))

        // Complete chunk contentProof must be a valid identifier, not arbitrary text.
        #expect(throws: Failure.invalid) {
            try decodeReply(["chunk": .object([
                "offset": .integer(0), "data": .string("YWJj"),
                "nextOffset": .integer(3), "complete": .bool(true),
                "contentProof": .string("../not an id")
            ])])
        }
    }

    @Test func planPluginScopeMCPRouteMatcherPatternCompositionAndIsolationCrossChecksAreEnforced() throws {
        // Verified plugin requires non-nil scope.
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([(["finalPlan", "plugins", "0", "scope"], .null)]))
        }

        // MCP route must match origin (bundled -> installation_route_disabled, standalone -> ordinary).
        _ = try CompanionManagedHookReview(wire: reviewDocument([
            (["finalPlan", "projection", "mcps"], .array([
                sampleMCP(origin: "bundled", route: "installation_route_disabled"),
                sampleMCP(origin: "standalone", route: "ordinary")
            ]))
        ]))
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([
                (["finalPlan", "projection", "mcps"], .array([sampleMCP(origin: "bundled", route: "ordinary")]))
            ]))
        }
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([
                (["finalPlan", "projection", "mcps"], .array([sampleMCP(origin: "standalone", route: "installation_route_disabled")]))
            ]))
        }

        // Exact and regex handler matchers require a pattern.
        for language in ["exact", "regex"] {
            #expect(throws: Failure.invalid) {
                try CompanionManagedHookReview(wire: reviewDocument([
                    (["finalPlan", "projection", "handlerOrder", "0", "matcher"], .object(["language": .string(language)]))
                ]))
            }
        }

        // Protected composition provider and native isolation runtime must match target.
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([
                (["finalPlan", "protectedComposition", "provider"], .string("other-provider"))
            ]))
        }
        #expect(throws: Failure.invalid) {
            try CompanionManagedHookReview(wire: reviewDocument([
                (["finalPlan", "nativeIsolation", "effectiveRuntime"], .string("other-runtime"))
            ]))
        }
    }

    @Test func wireSendPreservesCancellationOnReadsAndTreatsApproveAsDecision() async throws {
        // Cancelled read must propagate CancellationError, not degrade to .unavailable.
        let cancelling = ErrorTransport(CancellationError())
        await #expect(throws: CancellationError.self) {
            try await CompanionManagedHooksWire.send(.status, target: target, over: cancelling)
        }

        // Approve is a decision: a transport disconnect leaves the outcome unconfirmed.
        let inspected = try assembleAndInspect(reviewJSON: sampleReviewJSON())
        var state = CompanionManagedHooksState()
        state.accept(inspected)
        let approve = try state.takeApproval(for: inspected.pin.key, now: start)
        #expect(approve.isDecision)
        let disconnected = ErrorTransport(AnnexTransportError.disconnected)
        await #expect(throws: Failure.unconfirmed) {
            try await CompanionManagedHooksWire.send(approve, target: target, over: disconnected)
        }
    }

    // MARK: - CompanionManagedHooks: status predicates, assembly/expiry boundaries, approval guards, text

    @Test func statusEligibilityAndOpenActionPredicatesRequireMatchingCapabilityAndOpenState() {
        let unsupportedWithNeedsPlan = CompanionManagedHookStatus(
            key: pin.key, planDigest: digest, state: .reviewed, registration: .notRegistered,
            lastInvocation: .never, capability: .unsupported, reason: .needsExactPlan,
            reviewID: "review-1", expiresAt: start.addingTimeInterval(600)
        )
        #expect(!unsupportedWithNeedsPlan.isEligible)
        #expect(unsupportedWithNeedsPlan.canReview)
        #expect(unsupportedWithNeedsPlan.canDeny)
        #expect(unsupportedWithNeedsPlan.canCancel)

        for closedState in [CompanionManagedHookStatus.State.unapproved, .approved, .denied, .revoked, .retired, .stale, .expired] {
            var closed = unsupportedWithNeedsPlan
            closed.state = closedState
            #expect(!closed.canReview)
            #expect(!closed.canDeny)
            #expect(!closed.canCancel)
        }
    }

    @Test func assemblyAcceptsExactDeviceLimitAndRejectsBoundaryExpiryOverrunAndProofMismatch() throws {
        // Exact device review size limit is accepted.
        let atLimit = CompanionManagedHookInspection(id: "insp-max", size: CompanionManagedHookLimits.deviceReviewBytes,
                                                     sha256: digest, expiresAt: start.addingTimeInterval(60))
        _ = try CompanionManagedHookAssembly(pin: pin, inspection: atLimit, now: start)

        // Starting assembly at exact expiry instant is rejected.
        let expiring = CompanionManagedHookInspection(id: "insp-exp", size: 100, sha256: digest, expiresAt: start)
        #expect(throws: Failure.expired) {
            try CompanionManagedHookAssembly(pin: pin, inspection: expiring, now: start)
        }

        // Appending chunk at exact expiry instant is rejected.
        let validInspection = CompanionManagedHookInspection(id: "insp-1", size: 100, sha256: digest,
                                                             expiresAt: start.addingTimeInterval(60))
        var expAssembly = try CompanionManagedHookAssembly(pin: pin, inspection: validInspection, now: start)
        #expect(throws: Failure.expired) {
            try expAssembly.append(.init(offset: 0, data: Data(repeating: 1, count: 10), nextOffset: 10,
                                         isComplete: false, contentProof: nil),
                                   now: start.addingTimeInterval(60))
        }

        // Overrunning chunk with isComplete == false and nil proof is still rejected.
        var overrunAssembly = try CompanionManagedHookAssembly(pin: pin, inspection: validInspection, now: start)
        #expect(throws: Failure.contentMismatch) {
            try overrunAssembly.append(.init(offset: 0, data: Data(repeating: 1, count: 101), nextOffset: 101,
                                             isComplete: false, contentProof: nil),
                                       now: start)
        }

        // Completion flag and contentProof presence must agree in both directions.
        var missingProofAssembly = try CompanionManagedHookAssembly(pin: pin, inspection: validInspection, now: start)
        #expect(throws: Failure.contentMismatch) {
            try missingProofAssembly.append(.init(offset: 0, data: Data(repeating: 1, count: 100), nextOffset: 100,
                                                  isComplete: true, contentProof: nil),
                                            now: start)
        }
        var prematureProofAssembly = try CompanionManagedHookAssembly(pin: pin, inspection: validInspection, now: start)
        #expect(throws: Failure.contentMismatch) {
            try prematureProofAssembly.append(.init(offset: 0, data: Data(repeating: 1, count: 10), nextOffset: 10,
                                                    isComplete: false, contentProof: "proof"),
                                              now: start)
        }
    }

    @Test func inspectedVerificationEnforcesExactExpiryPinStateAndEarlierDeadline() throws {
        let validJSON = sampleReviewJSON(expiresAt: start.addingTimeInterval(600))

        // Verification at exact inspection expiry instant fails.
        #expect(throws: Failure.expired) {
            try assembleAndInspect(reviewJSON: validJSON,
                                   inspectionExpiresAt: start.addingTimeInterval(600),
                                   verifiedAt: start.addingTimeInterval(600))
        }

        // Mismatched reviewId (even with matching planDigest) fails as stale.
        let wrongReviewIDPin = CompanionManagedHookPin(
            key: .init(pluginID: "shell-guard", constituentKey: "guard"),
            reviewID: "review-different",
            expectedDigest: CompanionManagedHooksSample().hooks[0].digest
        )
        #expect(throws: Failure.stale) {
            try assembleAndInspect(reviewJSON: validJSON, pin: wrongReviewIDPin)
        }

        // Review whose embedded status is not `.reviewed` fails as stale.
        let proposedJSON = sampleReviewJSON(state: "proposed", expiresAt: start.addingTimeInterval(600))
        #expect(throws: Failure.stale) {
            try assembleAndInspect(reviewJSON: proposedJSON)
        }

        // Inspected deadline is the earlier of inspection.expiresAt and review.status.expiresAt.
        let earlierStatusExpiry = start.addingTimeInterval(120)
        let inspectedEarlierStatus = try assembleAndInspect(
            reviewJSON: sampleReviewJSON(expiresAt: earlierStatusExpiry),
            inspectionExpiresAt: start.addingTimeInterval(600)
        )
        #expect(inspectedEarlierStatus.expiresAt == earlierStatusExpiry)
        #expect(!inspectedEarlierStatus.isExpired(at: earlierStatusExpiry.addingTimeInterval(-1)))
        #expect(inspectedEarlierStatus.isExpired(at: earlierStatusExpiry))

        let earlierInspectionExpiry = start.addingTimeInterval(90)
        let inspectedEarlierInspection = try assembleAndInspect(
            reviewJSON: sampleReviewJSON(expiresAt: start.addingTimeInterval(600)),
            inspectionExpiresAt: earlierInspectionExpiry
        )
        #expect(inspectedEarlierInspection.expiresAt == earlierInspectionExpiry)
        #expect(inspectedEarlierInspection.isExpired(at: earlierInspectionExpiry))
    }

    @Test func stateLookupExpiryDropAndApprovalGuardsPreventCrossHookAndStaleApprovals() throws {
        let inspected = try assembleAndInspect(reviewJSON: sampleReviewJSON(expiresAt: start.addingTimeInterval(300)))
        var state = CompanionManagedHooksState()
        state.accept(inspected)
        let row = inspected.review.status

        // Inspection lookup is strictly scoped to its hook key.
        let otherKey = CompanionManagedHookStatus.Key(pluginID: "other-plugin", constituentKey: "other-hook")
        #expect(state.inspection(for: row.key) == inspected)
        #expect(state.inspection(for: otherKey) == nil)

        // Unsupported capability with needsExactPlan blocks as .unsupported.
        var unsupported = row
        unsupported.capability = .unsupported
        unsupported.reason = .needsExactPlan
        #expect(state.approvalBlock(for: unsupported, now: start) == .unsupported)

        // Non-reviewed status or mismatched pin blocks as .reviewRequired even when key matches.
        var proposed = row
        proposed.state = .proposed
        #expect(state.approvalBlock(for: proposed, now: start) == .reviewRequired)

        var mismatchedPin = row
        mismatchedPin.reviewID = "review-other"
        #expect(state.approvalBlock(for: mismatchedPin, now: start) == .reviewRequired)

        // Exact expiry boundary triggers .expired and dropExpiredInspection returns true and clears state.
        #expect(state.approvalBlock(for: row, now: inspected.expiresAt) == .expired)
        #expect(state.dropExpiredInspection(now: inspected.expiresAt) == true)
        #expect(state.inspected == nil)

        // An inspected ineligible review cannot back an approval even if a caller passes an eligible status row.
        let ineligibleInspected = try assembleAndInspect(reviewJSON: sampleReviewJSON(hookIndex: 1, expiresAt: start.addingTimeInterval(300)))
        var ineligibleState = CompanionManagedHooksState()
        ineligibleState.accept(ineligibleInspected)
        var forgedEligible = ineligibleInspected.review.status
        forgedEligible.capability = .eligible
        forgedEligible.reason = .needsExactPlan
        #expect(ineligibleState.approvalBlock(for: forgedEligible, now: start) == .reviewRequired)
    }

    @Test func inspectorRefusesClosedReviewAndStopsFetchingChunksWhenCancelled() async throws {
        // Closed status with a non-nil pin is refused before sending any request.
        let closedStatus = CompanionManagedHookStatus(
            key: pin.key, planDigest: digest, state: .denied, registration: .notRegistered,
            lastInvocation: .never, capability: .eligible, reason: .needsExactPlan,
            reviewID: "review-1", expiresAt: start.addingTimeInterval(600)
        )
        var sendCount = 0
        await #expect(throws: Failure.stale) {
            try await CompanionManagedHookInspector.inspect(closedStatus, now: { self.start }) { _ in
                sendCount += 1
                throw Failure.invalid
            }
        }
        #expect(sendCount == 0)

        // Cancelling the inspecting task after metadata stops chunk fetches before the first chunk request.
        var initialSample = CompanionManagedHooksSample(chunkBytes: 700)
        guard case .statuses(let rows) = try CompanionManagedHooksWire.decode(
            initialSample.respond(to: try CompanionManagedHookRequest.status.wireBody(), now: start), for: .status
        ), case .status(let proposed) = try CompanionManagedHooksWire.decode(
            initialSample.respond(to: try CompanionManagedHookRequest.propose(rows[0].key).wireBody(), now: start),
            for: .propose(rows[0].key)
        ) else {
            Issue.record("Expected sample status and proposed row")
            return
        }

        let startTime = start
        let seededSample = initialSample
        let result = await Task { @MainActor () -> (threwCancellation: Bool, chunkRequests: Int) in
            var sample = seededSample
            var chunkRequests = 0
            do {
                _ = try await CompanionManagedHookInspector.inspect(proposed, now: { startTime }) { request in
                    if case .chunk = request { chunkRequests += 1 }
                    let reply = try CompanionManagedHooksWire.decode(
                        sample.respond(to: try request.wireBody(), now: startTime), for: request
                    )
                    if case .review = request {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    return reply
                }
                return (false, chunkRequests)
            } catch is CancellationError {
                return (true, chunkRequests)
            } catch {
                Issue.record("Unexpected error: \(error)")
                return (false, chunkRequests)
            }
        }.value
        #expect(result.threwCancellation)
        #expect(result.chunkRequests == 0)
    }

    @Test func hiddenTextRevealsDefaultIgnorableAndPrivateUseScalars() {
        // U+034F (Combining Grapheme Joiner) and U+FE0F (Variation Selector-16) are nonspacingMark + default-ignorable.
        let ignorable = CompanionManagedHookText("a\u{034F}b\u{FE0F}c")
        #expect(ignorable.revealedCount == 2)
        #expect(ignorable.segments.map(\.text) == ["a⟦U+034F⟧b⟦U+FE0F⟧c"])

        // U+E000 is Private Use Area.
        let privateUse = CompanionManagedHookText("x\u{E000}y")
        #expect(privateUse.revealedCount == 1)
        #expect(privateUse.segments.map(\.text) == ["x⟦U+E000⟧y"])
    }

    // MARK: - CompanionDecisionQueue: allows, exact default window, timer cancellation, task cancellation

    private func makePending(allowing: Bool = false) -> CompanionDecisionQueue.Pending {
        let allow = CompanionApprovalOption(id: "allow", label: "Allow once", kind: .allowOnce)
        let deny = CompanionApprovalOption(id: "deny", label: "Deny", kind: .rejectOnce)
        let approval = CompanionApproval(id: "req-1", toolName: "Shell", summary: "Run command", options: [allow, deny])
        return .init(approval: approval, option: allowing ? allow : deny, target: target,
                     agentName: "Agent", epoch: "epoch-1", sessionID: "session-1")
    }

    @Test func pendingAllowsReflectsOptionKind() {
        #expect(makePending(allowing: true).allows == true)
        #expect(makePending(allowing: false).allows == false)
    }

    @Test func defaultUndoWindowWaitsFullThreeSecondsBeforeCommitting() async {
        let clock = AnnexManualClock()
        var committed: [CompanionDecisionQueue.Pending] = []
        let (events, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()

        let queue = CompanionDecisionQueue(clock: clock.clock) { decision in
            committed.append(decision)
            signal.yield(())
            return .attempted
        }
        let decision = makePending()
        queue.schedule(decision)
        await clock.waitForSleepers()

        clock.advance(by: .milliseconds(2999))
        await Task.yield()
        #expect(committed.isEmpty)
        #expect(queue.isPending(decision.id))
        #expect(clock.sleeperCount == 1)

        clock.advance(by: .milliseconds(1))
        _ = await commits.next()
        #expect(committed == [decision])
        #expect(queue.pending.isEmpty)
    }

    @Test func undoCancelsActiveTimerImmediatelyAndDoesNotPrematurelyCommitReschedule() async {
        let clock = AnnexManualClock()
        var committed = 0
        let (events, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        var commits = events.makeAsyncIterator()

        let queue = CompanionDecisionQueue(clock: clock.clock) { _ in
            committed += 1
            signal.yield(())
            return .attempted
        }
        let decision = makePending()
        queue.schedule(decision)
        await clock.waitForSleepers()
        #expect(clock.sleeperCount == 1)

        clock.advance(by: .seconds(2))
        queue.undo(decision.id)
        #expect(clock.sleeperCount == 0, "Undo must cancel the scheduled timer immediately")

        // Re-swiping starts a fresh 3-second window; the cancelled timer's original 3s mark must not fire early.
        queue.schedule(decision)
        await clock.waitForSleepers()
        clock.advance(by: .seconds(1))
        await Task.yield()
        #expect(committed == 0)
        #expect(queue.isPending(decision.id))

        clock.advance(by: .seconds(2))
        _ = await commits.next()
        #expect(committed == 1)
    }

    @Test func sendNowCancelsActiveTimerImmediately() async {
        let clock = AnnexManualClock()
        var committed = 0
        let queue = CompanionDecisionQueue(clock: clock.clock) { _ in
            committed += 1
            return .attempted
        }
        let decision = makePending()
        queue.schedule(decision)
        await clock.waitForSleepers()
        #expect(clock.sleeperCount == 1)

        await queue.send(decision.id)
        #expect(committed == 1)
        #expect(clock.sleeperCount == 0, "send(_:) must cancel the undo timer immediately")

        // When send(_:) receives a retryable refusal mid-window, the original timer must be cancelled
        // so only the new 3-second retry timer remains active.
        var retryAttempts = 0
        let retryQueue = CompanionDecisionQueue(clock: clock.clock) { _ in
            retryAttempts += 1
            return retryAttempts == 1 ? .notSent(.loadingHistory) : .attempted
        }
        retryQueue.schedule(decision)
        await clock.waitForSleepers()
        clock.advance(by: .seconds(2))
        await retryQueue.send(decision.id)
        await clock.waitForSleepers()
        #expect(retryAttempts == 1)
        #expect(clock.sleeperCount == 1, "Old timer must be cancelled when rescheduling after retryable refusal")
        clock.advance(by: .seconds(1))
        await Task.yield()
        #expect(retryAttempts == 1, "Old timer's original 3s deadline must not trigger an early retry")
    }

    @Test func cancelledTaskCallingSendDoesNotCommitDecision() async {
        let clock = AnnexManualClock()
        var committed = 0
        let queue = CompanionDecisionQueue(clock: clock.clock) { _ in
            committed += 1
            return .attempted
        }
        let decision = makePending()
        queue.schedule(decision)
        await clock.waitForSleepers()

        let cancelledSend = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await queue.send(decision.id)
        }
        await cancelledSend.value

        #expect(committed == 0)
        #expect(queue.isPending(decision.id))
        #expect(clock.sleeperCount == 1)
    }
}
