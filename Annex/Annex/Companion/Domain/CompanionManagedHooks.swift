import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Bounds of the managed-hook review route. All but `deviceReviewBytes` are the computer's own limits.
nonisolated enum CompanionManagedHookLimits {
    static let requestBytes = 4096
    static let chunkBytes = 48 * 1024
    static let replyBytes = 128 * 1024
    static let reviewBytes = 40 * 1024 * 1024
    /// The largest review this device assembles in memory. A larger one is refused whole, never shown in part.
    static let deviceReviewBytes = 8 * 1024 * 1024
    static let statuses = 1000
}

nonisolated enum CompanionManagedHookError: Error, LocalizedError, Equatable, Sendable {
    /// No such route, agent or project: usually an older computer.
    case unsupported
    case stale, unavailable, invalid
    case expired
    /// Assembled content doesn't match the size or digest the computer announced, or arrived out of order.
    case contentMismatch
    case tooLarge(bytes: Int)
    /// Approval was asked for without a complete, current review.
    case reviewRequired
    case notAllowed
    /// A decision was sent and its result never arrived.
    case unconfirmed

    var errorDescription: String? {
        switch self {
        case .unsupported: "Hook review isn't available for this agent. Update Clubhouse on the computer to review hooks here."
        case .stale: "This hook plan changed, or its review ended. Propose and review it again."
        case .unavailable: "The computer can't provide this hook review right now. Try again shortly."
        case .invalid: "The computer's hook reply couldn't be verified, so nothing from it is shown."
        case .expired: "This review expired. Propose and review the plan again."
        case .contentMismatch: "The hook content didn't match the computer's digest. Nothing from it is shown. Review it again."
        case .tooLarge(let bytes): "This plan is \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)), too large to review completely here. Review it on the computer."
        case .reviewRequired: "Review the complete plan before approving it."
        case .notAllowed: "This device isn't allowed to manage hooks on this computer."
        case .unconfirmed: "The computer didn't confirm this decision. Check the hook's current state before trying again."
        }
    }
}

nonisolated struct CompanionManagedHookStatus: Sendable, Equatable, Identifiable {
    struct Key: Hashable, Sendable { var pluginID: String; var constituentKey: String }
    enum State: String, Sendable, CaseIterable { case unapproved, proposed, reviewed, approved, denied, revoked, retired, stale, expired }
    enum Registration: String, Sendable, CaseIterable { case notRegistered = "not_registered", registered, retired }
    enum Invocation: String, Sendable, CaseIterable {
        case never, notMatched = "not_matched", queued, running, observed, denied, failed, timedOut = "timed_out"
        case malformed, cancelled, cancellationPending = "cancellation_pending"
    }
    enum Capability: String, Sendable, CaseIterable { case unsupported, eligible }
    enum Reason: String, Sendable, CaseIterable {
        case needsExactPlan = "needs_you_exact_plan"
        case confinementEvidenceUnavailable = "provider_confinement_evidence_unavailable"
    }

    var key: Key
    /// SHA-256 of the complete execution plan this row describes.
    var planDigest: String
    var state: State
    var registration: Registration
    var lastInvocation: Invocation
    var capability: Capability
    var reason: Reason
    var reviewID: String?
    var expiresAt: Date?
    var id: Key { key }

    /// Both fields must agree; an eligible row that still reports missing confinement evidence isn't approvable.
    var isEligible: Bool { capability == .eligible && reason == .needsExactPlan }
    var pin: CompanionManagedHookPin? {
        reviewID.map { .init(key: key, reviewID: $0, expectedDigest: planDigest) }
    }
    private var isOpen: Bool { state == .proposed || state == .reviewed }
    var canPropose: Bool { state != .approved }
    var canReview: Bool { isOpen && reviewID != nil }
    var canDeny: Bool { isOpen && reviewID != nil }
    var canCancel: Bool { isOpen && reviewID != nil }
    var canRevoke: Bool { (state == .approved || registration == .registered) && reviewID != nil }
}

/// The exact review and plan a decision is about.
nonisolated struct CompanionManagedHookPin: Hashable, Sendable {
    var key: CompanionManagedHookStatus.Key
    var reviewID: String
    var expectedDigest: String
}

/// Everything `approve` must carry. Only a complete, verified inspection can make one.
nonisolated struct CompanionManagedHookApproval: Equatable, Sendable {
    let pin: CompanionManagedHookPin
    let inspectionID: String
    let contentProof: String
    fileprivate init(pin: CompanionManagedHookPin, inspectionID: String, contentProof: String) {
        self.pin = pin; self.inspectionID = inspectionID; self.contentProof = contentProof
    }
}

nonisolated enum CompanionManagedHookRequest: Equatable, Sendable {
    case status
    case propose(CompanionManagedHookStatus.Key)
    case review(CompanionManagedHookPin)
    case chunk(CompanionManagedHookPin, inspectionID: String, offset: Int)
    case approve(CompanionManagedHookApproval)
    case deny(CompanionManagedHookPin), revoke(CompanionManagedHookPin), cancel(CompanionManagedHookPin)

    /// Changes a review's outcome, so a lost reply leaves the result unknown.
    var isDecision: Bool {
        switch self {
        case .approve, .deny, .revoke, .cancel: true
        case .status, .propose, .review, .chunk: false
        }
    }
    var key: CompanionManagedHookStatus.Key? {
        switch self {
        case .status: nil
        case .propose(let key): key
        case .review(let pin), .chunk(let pin, _, _), .deny(let pin), .revoke(let pin), .cancel(let pin): pin.key
        case .approve(let approval): approval.pin.key
        }
    }
}

/// Opaque facts about a review's content, issued before any of it is sent.
nonisolated struct CompanionManagedHookInspection: Equatable, Sendable {
    var id: String
    var size: Int
    var sha256: String
    var expiresAt: Date
}

nonisolated struct CompanionManagedHookChunk: Equatable, Sendable {
    var offset: Int
    var data: Data
    var nextOffset: Int
    var isComplete: Bool
    var contentProof: String?
}

nonisolated enum CompanionManagedHookReply: Equatable, Sendable {
    case statuses([CompanionManagedHookStatus])
    case status(CompanionManagedHookStatus)
    case inspection(CompanionManagedHookInspection)
    case chunk(CompanionManagedHookChunk)
}

/// The complete final plan. `snapshot` is every field of it as text, for reading only.
nonisolated struct CompanionManagedHookPlan: Equatable, Sendable {
    var provider: String
    var runtime: String
    var platform: String
    var previousDigest: String?
    var proposedDigest: String
    var isBlocked: Bool
    var snapshot: CompanionManagedHookText
}

nonisolated struct CompanionManagedHookMatcher: Equatable, Sendable {
    var language: String
    var dialect: String?
    var pattern: String?
    var summary: String {
        [language == "all" ? "Everything" : "\(language.capitalized): \(pattern ?? "no pattern")", dialect.map { "(\($0))" }]
            .compactMap { $0 }.joined(separator: " ")
    }
}

nonisolated struct CompanionManagedHookFile: Equatable, Sendable, Identifiable {
    enum Content: Equatable, Sendable { case text(CompanionManagedHookText), binary }
    var path: String
    /// The path with hidden characters spelled out.
    var shownPath: String
    var content: Content
    var byteCount: Int
    var sha256: String
    var isExecutable: Bool
    var id: String { path }
}

/// Verified review content, already prepared for display: every string here has its hidden characters spelled out.
nonisolated struct CompanionManagedHookReview: Equatable, Sendable {
    var plan: CompanionManagedHookPlan
    var status: CompanionManagedHookStatus
    var event: String
    var cadence: String
    var matcher: CompanionManagedHookMatcher
    var projectedMatcher: CompanionManagedHookMatcher?
    var nativeMapping: String?
    var sourceContract: String
    var projectedInput: String
    var projectedOutput: String
    var command: CompanionManagedHookText
    var args: [CompanionManagedHookText]
    var interpreter: String
    var timeoutSeconds: Int
    var isAsynchronous: Bool
    var cwd: String
    var envNames: [String]
    var writableBindings: [String]
    var restrictions: [String]
    var files: [CompanionManagedHookFile]
}

/// Joins one review's chunks in order. Any gap, repeat, overrun or expiry ends the inspection.
nonisolated struct CompanionManagedHookAssembly: Sendable {
    let pin: CompanionManagedHookPin
    let inspection: CompanionManagedHookInspection
    private(set) var data = Data()
    fileprivate private(set) var contentProof: String?

    init(pin: CompanionManagedHookPin, inspection: CompanionManagedHookInspection, now: Date) throws {
        guard inspection.size > 0 else { throw CompanionManagedHookError.invalid }
        guard inspection.size <= CompanionManagedHookLimits.deviceReviewBytes else {
            throw CompanionManagedHookError.tooLarge(bytes: inspection.size)
        }
        guard now < inspection.expiresAt else { throw CompanionManagedHookError.expired }
        self.pin = pin
        self.inspection = inspection
    }

    var isComplete: Bool { contentProof != nil }
    var progress: Double { Double(data.count) / Double(inspection.size) }
    /// The only chunk that may come next. Nil once complete.
    var nextRequest: CompanionManagedHookRequest? {
        isComplete ? nil : .chunk(pin, inspectionID: inspection.id, offset: data.count)
    }

    mutating func append(_ chunk: CompanionManagedHookChunk, now: Date) throws {
        guard now < inspection.expiresAt else { throw CompanionManagedHookError.expired }
        guard !isComplete, chunk.offset == data.count, !chunk.data.isEmpty,
              chunk.data.count <= CompanionManagedHookLimits.chunkBytes,
              chunk.nextOffset == chunk.offset + chunk.data.count, chunk.nextOffset <= inspection.size,
              chunk.isComplete == (chunk.nextOffset == inspection.size),
              chunk.isComplete == (chunk.contentProof != nil) else { throw CompanionManagedHookError.contentMismatch }
        data.append(chunk.data)
        contentProof = chunk.contentProof
    }
}

/// A review whose every byte arrived, matched its digest and describes exactly the pinned plan.
nonisolated struct CompanionManagedHookInspected: Equatable, Sendable {
    let pin: CompanionManagedHookPin
    let review: CompanionManagedHookReview
    let expiresAt: Date
    private let inspectionID: String
    private let contentProof: String

    init(_ assembly: CompanionManagedHookAssembly, now: Date) throws {
        guard now < assembly.inspection.expiresAt else { throw CompanionManagedHookError.expired }
        guard let proof = assembly.contentProof, assembly.data.count == assembly.inspection.size,
              CompanionManagedHookDigest.sha256(assembly.data) == assembly.inspection.sha256 else {
            throw CompanionManagedHookError.contentMismatch
        }
        let review = try CompanionManagedHookReview(wire: assembly.data)
        guard review.status.pin == assembly.pin, review.plan.proposedDigest == assembly.pin.expectedDigest,
              review.status.state == .reviewed else { throw CompanionManagedHookError.stale }
        self.pin = assembly.pin
        self.review = review
        self.expiresAt = min(assembly.inspection.expiresAt, review.status.expiresAt ?? assembly.inspection.expiresAt)
        inspectionID = assembly.inspection.id
        contentProof = proof
    }

    func isExpired(at now: Date) -> Bool { now >= expiresAt }
    fileprivate var approval: CompanionManagedHookApproval {
        .init(pin: pin, inspectionID: inspectionID, contentProof: contentProof)
    }
}

/// One agent's hooks as last read, and at most one complete inspection.
nonisolated struct CompanionManagedHooksState: Equatable, Sendable {
    enum ApprovalBlock: Equatable, Sendable {
        case confinementEvidenceUnavailable, unsupported, reviewRequired, expired
        var message: String {
            switch self {
            case .confinementEvidenceUnavailable:
                "Can't be approved: Clubhouse has no verified evidence that this provider confines hooks on this computer."
            case .unsupported: "Can't be approved: this hook isn't supported for this provider and computer."
            case .reviewRequired: "Review the full plan to approve it."
            case .expired: "This review expired. Propose and review the plan again."
            }
        }
    }

    private(set) var statuses: [CompanionManagedHookStatus] = []
    private(set) var inspected: CompanionManagedHookInspected?

    /// A fresh list from the computer. An inspection survives only while its row is still the same open review.
    mutating func replace(_ rows: [CompanionManagedHookStatus]) {
        statuses = rows
        dropRetiredInspection()
    }
    mutating func replace(_ row: CompanionManagedHookStatus) {
        if let index = statuses.firstIndex(where: { $0.key == row.key }) { statuses[index] = row } else { statuses.append(row) }
        dropRetiredInspection()
    }
    mutating func accept(_ inspection: CompanionManagedHookInspected) {
        replace(inspection.review.status)
        inspected = inspection
    }
    mutating func clearInspection() { inspected = nil }
    /// Returns whether an inspection was dropped.
    @discardableResult mutating func dropExpiredInspection(now: Date) -> Bool {
        guard inspected?.isExpired(at: now) == true else { return false }
        inspected = nil
        return true
    }

    func inspection(for key: CompanionManagedHookStatus.Key) -> CompanionManagedHookInspected? {
        inspected.flatMap { $0.pin.key == key ? $0 : nil }
    }

    /// Why Approve is off, or nil when the exact plan on screen can be approved.
    func approvalBlock(for status: CompanionManagedHookStatus, now: Date) -> ApprovalBlock? {
        if status.reason == .confinementEvidenceUnavailable { return .confinementEvidenceUnavailable }
        guard status.isEligible else { return .unsupported }
        guard status.state == .reviewed, let inspected = inspection(for: status.key), inspected.pin == status.pin,
              inspected.review.status.isEligible else { return .reviewRequired }
        return inspected.isExpired(at: now) ? .expired : nil
    }

    /// Takes the inspection's single-use proof. It's gone from here whatever happens to the request.
    mutating func takeApproval(for key: CompanionManagedHookStatus.Key, now: Date) throws -> CompanionManagedHookRequest {
        guard let status = statuses.first(where: { $0.key == key }), let inspected = inspection(for: key) else {
            throw CompanionManagedHookError.reviewRequired
        }
        switch approvalBlock(for: status, now: now) {
        case nil:
            self.inspected = nil
            return .approve(inspected.approval)
        case .expired:
            self.inspected = nil
            throw CompanionManagedHookError.expired
        case .confinementEvidenceUnavailable, .unsupported, .reviewRequired:
            throw CompanionManagedHookError.reviewRequired
        }
    }

    private mutating func dropRetiredInspection() {
        guard let current = inspected else { return }
        guard let row = statuses.first(where: { $0.key == current.pin.key }), row.pin == current.pin, row.state == .reviewed else {
            inspected = nil
            return
        }
    }
}

/// Loads one complete review: metadata, then every chunk in order, then verification off the main actor.
@MainActor enum CompanionManagedHookInspector {
    static func inspect(_ status: CompanionManagedHookStatus, now: () -> Date = { Date() },
                        progress: (Double) -> Void = { _ in },
                        send: @MainActor (CompanionManagedHookRequest) async throws -> CompanionManagedHookReply) async throws -> CompanionManagedHookInspected {
        guard status.canReview, let pin = status.pin else { throw CompanionManagedHookError.stale }
        guard case .inspection(let inspection) = try await send(.review(pin)) else { throw CompanionManagedHookError.invalid }
        var assembly = try CompanionManagedHookAssembly(pin: pin, inspection: inspection, now: now())
        while let request = assembly.nextRequest {
            try Task.checkCancellation()
            guard case .chunk(let chunk) = try await send(request) else { throw CompanionManagedHookError.invalid }
            try assembly.append(chunk, now: now())
            progress(assembly.progress)
        }
        try Task.checkCancellation()
        let complete = assembly, verifiedAt = now()
        return try await Task.detached(priority: .userInitiated) {
            try CompanionManagedHookInspected(complete, now: verifiedAt)
        }.value
    }
}

/// Script text split for lazy rows, with characters that would hide or reorder code spelled out.
nonisolated struct CompanionManagedHookText: Equatable, Sendable {
    struct Segment: Equatable, Sendable, Identifiable {
        let id: Int
        let text: String
        /// The next segment continues this one's last line.
        let continues: Bool
    }
    let segments: [Segment]
    /// How many hidden or control characters were spelled out.
    let revealedCount: Int

    init(_ source: String, targetLength: Int = 2000) {
        var segments: [Segment] = [], current = String.UnicodeScalarView(), revealed = 0, count = 0
        func close(continues: Bool) {
            segments.append(.init(id: segments.count, text: String(current), continues: continues))
            current = .init(); count = 0
        }
        for scalar in source.unicodeScalars {
            // Break at a line end once long enough; only an overlong line is split inside.
            if scalar == "\n", count >= targetLength { close(continues: false); continue }
            if count >= targetLength * 2 { close(continues: true) }
            if Self.isHidden(scalar) {
                revealed += 1
                current.append(contentsOf: "⟦U+\(String(format: "%04X", scalar.value))⟧".unicodeScalars)
            } else {
                current.append(scalar)
            }
            count += 1
        }
        close(continues: false)
        self.segments = segments
        revealedCount = revealed
    }

    /// A short value as one unsplit string.
    static func inline(_ source: String) -> String {
        source.unicodeScalars.contains(where: isHidden) ? Self(source, targetLength: Int.max / 4).segments[0].text : source
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\n" || scalar == "\t" || scalar == " " { return false }
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .privateUse, .unassigned: return true
        default: return false
        }
    }
}

nonisolated enum CompanionManagedHookDigest {
    static func sha256(_ data: Data) -> String { hash(data).lowercaseHex }

    #if canImport(CryptoKit)
    private static func hash(_ data: Data) -> [UInt8] { Array(SHA256.hash(data: data)) }
    #else
    /// FIPS 180-4, for platforms without CryptoKit (the Linux package tests). Not used on Apple platforms.
    private static func hash(_ data: Data) -> [UInt8] {
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var bytes = [UInt8](data)
        let bitCount = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: bitCount >> UInt64(shift))) }
        func rotate(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        var w = [UInt32](repeating: 0, count: 64)
        for block in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let at = block + i * 4
                let high = UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16
                w[i] = high | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
            }
            for i in 16..<64 {
                let s0 = rotate(w[i - 15], 7) ^ rotate(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotate(w[i - 2], 17) ^ rotate(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var v = h
            for i in 0..<64 {
                let s1 = rotate(v[4], 6) ^ rotate(v[4], 11) ^ rotate(v[4], 25)
                let choice = (v[4] & v[5]) ^ (~v[4] & v[6])
                let t1 = v[7] &+ s1 &+ choice &+ k[i] &+ w[i]
                let s0 = rotate(v[0], 2) ^ rotate(v[0], 13) ^ rotate(v[0], 22)
                let majority = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2])
                v = [t1 &+ s0 &+ majority, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
            }
            for i in 0..<8 { h[i] = h[i] &+ v[i] }
        }
        return h.flatMap { word in ([24, 16, 8, 0] as [UInt32]).map { UInt8(truncatingIfNeeded: word >> $0) } }
    }
    #endif
}
