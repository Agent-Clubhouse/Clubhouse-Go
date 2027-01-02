import Foundation
import CoreFoundation

public actor Client {
    public nonisolated let configuration: Configuration
    /// Synchronous, thread-safe view of the enrollment for telemetry gating. Never holds a credential.
    public nonisolated let enrollmentSignal = EnrollmentSignal()
    private let transport: any HTTPTransport
    private let enrollmentStore: any EnrollmentStore
    private let feedbackStore: any FeedbackStore
    private let storageScope: String
    private let now: @Sendable () -> Date
    private var enrollment: EnrollmentRecord
    private var queue: [QueuedFeedback]
    private var accessToken: String?
    private var accessExpiry: Date?
    private var correlationSupported = false
    private var paused = true
    private var busy = false
    private var generation = 0
    private var lastReceivedID: UUID?
    private var receivedIDs: [UUID] = []
    private var lastDeliveryResult: String?
    private var lastFaults: [UUID: FramebriarError] = [:]
    private var lastAttempt: (invitation: String, id: String, at: Date)?
    private var accessBackoff: Date = .distantPast

    public init(configuration: Configuration, transport: any HTTPTransport = URLSessionTransport(),
                enrollmentStore: any EnrollmentStore, feedbackStore: any FeedbackStore,
                now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.configuration = configuration; self.transport = transport
        self.enrollmentStore = enrollmentStore; self.feedbackStore = feedbackStore
        self.storageScope = configuration.storageScope; self.now = now
        do {
            let enrollment = try enrollmentStore.load(scope: storageScope)
            let queue = try feedbackStore.load(scope: storageScope)
            guard queue.count <= ClientStatus.maxItems,
                  queue.reduce(0, { $0 + ($1.feedback.screenshotPNG?.count ?? 0) }) <= ClientStatus.maxBytes,
                  Set(queue.map { $0.feedback.id }).count == queue.count,
                  enrollment.enrolled == (enrollment.expiresAt != nil),
                  enrollment.expiresAt.map({ $0.timeIntervalSince1970.isFinite && $0.timeIntervalSince(now()) <= 365 * 86400 + Self.clockSkew }) ?? true,
                  enrollment.refreshToken.map({ enrollment.enrolled && matches($0, "^[A-Za-z0-9_-]{43}$") }) ?? true,
                  enrollment.enrollmentRef.map({ enrollment.enrolled && !$0.isEmpty && $0 != Self.unbound }) ?? true,
                  enrollment.responseRejection.map({ ["invalid-response", "wrong-game", "invalid-token", "invalid-deadline"].contains($0) }) ?? true
            else { throw FramebriarError.storage }
            // Older SDKs' reports get today's redaction, and a clock set back doesn't lengthen a backoff past
            // its one-day maximum. Anything else that doesn't validate is corrupt.
            let latestAttempt = now().addingTimeInterval(Self.maxBackoff)
            var repaired = false
            let loaded = try queue.map { source -> QueuedFeedback in
                let feedback = source.feedback.reredacted()
                try feedback.validate(for: configuration)
                guard (0...32).contains(source.attempts), source.nextAttemptAt.timeIntervalSince1970.isFinite,
                      source.nextAttemptAt < .distantFuture else { throw FramebriarError.storage }
                let next = min(source.nextAttemptAt, latestAttempt)
                if feedback.notes != source.feedback.notes || feedback.diagnostics != source.feedback.diagnostics
                    || next != source.nextAttemptAt { repaired = true }
                return QueuedFeedback(feedback: feedback, attempts: source.attempts, nextAttemptAt: next, blocked: source.blocked,
                                      enrollmentRef: source.enrollmentRef, heldForEnrollment: source.heldForEnrollment)
            }
            // A record from before refs existed gets one, kept from now on.
            var settled = enrollment
            if settled.enrollmentRef == nil, settled.enrolled {
                settled.enrollmentRef = UUID().uuidString.lowercased()
                try enrollmentStore.save(settled, scope: storageScope)
            }
            self.enrollment = settled; self.queue = loaded
            // Fence on load too, so a downgrade right after this launch can't send a held report.
            let fenced = Self.settled(loaded, enrollment: settled, seen: true)
            if repaired || !Self.sameBindings(fenced, loaded) {
                try feedbackStore.save(fenced, scope: storageScope)
                self.queue = fenced
            }
        } catch { throw FramebriarError.storage }
        enrollmentSignal.update(self.enrollment)
    }

    private static let unbound = "unbound"
    /// The longest a report ever waits between attempts.
    private static let maxBackoff: TimeInterval = 86400
    /// Reports from an older SDK can't be told apart: bind them once to the enrollment present now, or
    /// persist `unbound` so a later enrollment can never claim them. `seen` is false during a change: a
    /// report first seen then never belonged to the new enrollment. Then fence held reports with
    /// `blocked`, which older SDKs skip and keep. Attempts are unchanged.
    private static func settled(_ items: [QueuedFeedback], enrollment: EnrollmentRecord, seen: Bool) -> [QueuedFeedback] {
        items.map { source in
            var item = source
            if item.enrollmentRef == nil {
                // A blocked report with no ref may be one an older SDK re-encoded: it keeps `blocked`.
                item.enrollmentRef = seen && enrollment.refreshToken != nil ? enrollment.enrollmentRef : unbound
            }
            if !item.blocked, item.heldForEnrollment || item.enrollmentRef != enrollment.enrollmentRef {
                item.heldForEnrollment = true; item.blocked = true; item.nextAttemptAt = .distantPast
            }
            return item
        }
    }
    private static func sameBindings(_ a: [QueuedFeedback], _ b: [QueuedFeedback]) -> Bool {
        zip(a, b).allSatisfy { $0.enrollmentRef == $1.enrollmentRef && $0.heldForEnrollment == $1.heldForEnrollment && $0.blocked == $1.blocked }
    }
    private func isHeld(_ item: QueuedFeedback) -> Bool { item.heldForEnrollment || (!item.blocked && item.enrollmentRef != enrollment.enrollmentRef) }
    private func held() -> [QueuedFeedback] { queue.filter(isHeld) }
    private static func heldToken(prefix: String, ref: String, sortedIDs: [String]) -> String {
        digest(Data(([prefix, ref] + sortedIDs).joined(separator: "\n").utf8))
    }
    /// Changes with the current enrollment or the set of held reports; can't be reversed to the ref.
    private func releaseToken(_ items: [QueuedFeedback]) -> String? {
        guard !items.isEmpty, let ref = enrollment.enrollmentRef, hasActiveEnrollment else { return nil }
        return Self.heldToken(prefix: "framebriar-release-v1", ref: ref, sortedIDs: items.map { $0.feedback.id.uuidString.lowercased() }.sorted())
    }
    private func clearToken(_ items: [QueuedFeedback]) -> String? {
        guard !items.isEmpty else { return nil }
        return Self.heldToken(prefix: "framebriar-clear-v1", ref: enrollment.enrollmentRef ?? "", sortedIDs: items.map { $0.feedback.id.uuidString.lowercased() }.sorted())
    }
    private var hasActiveEnrollment: Bool {
        enrollment.refreshToken != nil && enrollment.expiresAt.map { $0 > now() } == true
    }

    public func status() -> ClientStatus {
        let currentNow = now()
        let expired = enrollment.enrolled && enrollment.expiresAt.map { $0 <= currentNow } == true
        let accessLive = accessExpiry.map { $0 > currentNow } == true
        let activeEnrollment = enrollment.refreshToken != nil && enrollment.expiresAt.map { $0 > currentNow } == true
        let state: AccessState = expired ? .expired : paused ? .paused :
            accessLive ? .connected : (enrollment.notice == .connected ? .offline : enrollment.notice)
        let countCorrelation = !(correlationSupported && accessLive)
        var queuedBytes = 0, blocked = 0, correlationWaiting = 0, heldCount = 0, heldBytes = 0
        var heldIDs: [String] = []
        for item in queue {
            let mediaBytes = item.feedback.screenshotPNG?.count ?? 0
            queuedBytes += mediaBytes
            if isHeld(item) {
                heldCount += 1
                heldBytes += mediaBytes
                heldIDs.append(item.feedback.id.uuidString.lowercased())
            } else {
                if item.blocked { blocked += 1 }
                if countCorrelation && item.feedback.incident != nil { correlationWaiting += 1 }
            }
        }
        heldIDs.sort()
        let release: String? = (!heldIDs.isEmpty && activeEnrollment)
            ? enrollment.enrollmentRef.map { Self.heldToken(prefix: "framebriar-release-v1", ref: $0, sortedIDs: heldIDs) }
            : nil
        let clear: String? = heldIDs.isEmpty
            ? nil
            : Self.heldToken(prefix: "framebriar-clear-v1", ref: enrollment.enrollmentRef ?? "", sortedIDs: heldIDs)
        return ClientStatus(access: state, canSubmit: enrollment.enrolled, enrollmentExpiresAt: enrollment.expiresAt,
                            queued: queue.count, queuedBytes: queuedBytes, blocked: blocked, lastReceivedID: lastReceivedID,
                            correlationWaiting: correlationWaiting, lastDeliveryResult: lastDeliveryResult,
                            heldForEnrollment: heldCount, heldBytes: heldBytes,
                            releaseToken: release, clearToken: clear,
                            notice: enrollment.responseRejection == nil ? nil : "enrollment-response-rejected",
                            noticeReason: enrollment.responseRejection)
    }

    /// Lifecycle pause stops subsequent requests. Already transmitted bytes cannot be recalled.
    /// A late result never starts media upload or removes a retained report.
    public func pause() { paused = true; generation += 1; accessToken = nil; accessExpiry = nil; correlationSupported = false }
    public func resume() { paused = false }

    /// Explicit user action only. On uncertainty, repeating the same invite in this process uses
    /// the same idempotency attempt for 14 minutes. Neither invite nor attempt is written to disk.
    public func connect(invitation: String) async throws {
        guard !busy else { throw FramebriarError.busy }
        guard !paused else { throw FramebriarError.paused }
        guard matches(invitation, "^[A-Za-z0-9_-]{43}$") else { throw FramebriarError.invalidInput }
        busy = true; defer { busy = false }
        let ticket = generation
        if lastAttempt?.invitation != invitation || now().timeIntervalSince(lastAttempt!.at) > 14 * 60 {
            lastAttempt = (invitation, UUID().uuidString, now())
        }
        let body: [String: Any] = ["v": 1, "invitation": invitation, "gameId": configuration.gameID,
                                  "buildSha": configuration.buildSHA as Any? ?? NSNull(), "scopeVersion": 2, "attemptId": lastAttempt!.id]
        if enrollment.responseRejection != nil {
            var record = enrollment; record.responseRejection = nil
            try saveEnrollment(record)
        }
        let value = try await request("v1/access/redeem", json: body, generation: ticket)
        if let reason = rejection(value) {
            var record = enrollment; record.responseRejection = reason
            try saveEnrollment(record)
            throw FramebriarError.invalidResponse
        }
        try accept(value, previous: nil)
        lastAttempt = nil; accessBackoff = .distantPast
    }

    /// Silent renewal; never redeems an invitation. Safe to call on foreground/online events.
    public func refreshAccess() async throws {
        guard !busy else { throw FramebriarError.busy }
        busy = true; defer { busy = false }
        _ = try await token(generation)
    }

    /// Current enrollment access token for `Telemetry` (or another in-process exporter). Never persisted
    /// or logged. Nil when not enrolled, paused, expired, revoked, or when no token can be issued now;
    /// callers back off and retry. `refresh: true` discards the cached token first (after an HTTP 401).
    /// While a feedback pass holds the client busy only a still-valid cached token is returned.
    public func telemetryToken(refresh: Bool = false) async -> String? {
        guard !paused, enrollment.refreshToken != nil else { return nil }
        if refresh { accessToken = nil; accessExpiry = nil }
        if let accessToken, let expiry = accessExpiry, expiry.timeIntervalSince(now()) > 300 { return accessToken }
        guard !busy else { return nil }
        busy = true; defer { busy = false }
        return try? await token(generation)
    }

    /// Commits locally before returning, bound to the enrollment the draft was opened under. A different
    /// or nil ref saves nothing and throws `enrollmentChanged`. The same report under the same enrollment
    /// is idempotent.
    @discardableResult public func enqueue(_ feedback: ReviewedFeedback, enrollmentRef: String?) throws -> UUID {
        guard enrollment.enrolled else { throw FramebriarError.accessRequired }
        guard let enrollmentRef, enrollmentRef == enrollment.enrollmentRef else { throw FramebriarError.enrollmentChanged }
        return try commit(feedback, enrollmentRef: enrollmentRef)
    }

    /// Binds to the enrollment at this call, for a report built just now with no open draft. Use
    /// `enqueue(_:enrollmentRef:)` for anything captured earlier.
    @available(*, deprecated, message: "Use enqueue(_:enrollmentRef:) with the ref recorded when the report was opened.")
    @discardableResult public func enqueue(_ feedback: ReviewedFeedback) throws -> UUID {
        guard enrollment.enrolled else { throw FramebriarError.accessRequired }
        return try commit(feedback, enrollmentRef: enrollment.enrollmentRef ?? Self.unbound)
    }

    private func commit(_ feedback: ReviewedFeedback, enrollmentRef: String) throws -> UUID {
        try feedback.validate(for: configuration)
        if let existing = queue.first(where: { $0.feedback.id == feedback.id }) {
            guard existing.feedback == feedback else { throw FramebriarError.conflict }
            return feedback.id
        }
        guard queue.count < ClientStatus.maxItems,
              queue.reduce(0, { $0 + ($1.feedback.screenshotPNG?.count ?? 0) }) + (feedback.screenshotPNG?.count ?? 0) <= ClientStatus.maxBytes else { throw FramebriarError.capacity }
        try persist(queue + [QueuedFeedback(feedback: feedback, enrollmentRef: enrollmentRef)])
        // A receipt covers the bytes it was for. These get their own, from their own attempt.
        receivedIDs.removeAll { $0 == feedback.id }
        return feedback.id
    }

    /// The only way a held report gets a new enrollment. Pass the `releaseToken` from the status the user
    /// saw: if the enrollment or the held set has changed since, nothing rebinds. Each report rebinds
    /// durably or stays held. Report bytes don't change. Delivery follows on the next `flush()`, so
    /// `released` doesn't mean delivered.
    @discardableResult public func releaseHeldReports(releaseToken supplied: String?) -> HeldReleaseResult {
        let items = held()
        guard hasActiveEnrollment, let ref = enrollment.enrollmentRef else {
            return HeldReleaseResult(released: 0, remaining: items.count, failed: 0, code: "not-enrolled")
        }
        guard let supplied, supplied == releaseToken(items) else {
            return HeldReleaseResult(released: 0, remaining: items.count, failed: 0, code: "stale-release")
        }
        var released = 0, failed = 0
        for item in items {
            var updated = queue
            guard let index = updated.firstIndex(where: { $0.feedback.id == item.feedback.id }) else { continue }
            updated[index].enrollmentRef = ref; updated[index].heldForEnrollment = false; updated[index].blocked = false
            updated[index].nextAttemptAt = .distantPast
            do { try persist(updated); released += 1 } catch { failed += 1 }
        }
        return HeldReleaseResult(released: released, remaining: items.count - released, failed: failed)
    }

    /// Discards held reports only, and only the ones the user confirmed. Pass the `clearToken` from the
    /// status they saw: if the enrollment or the held set has changed since, nothing is removed and
    /// `status()` has the new count and token, so the host can ask again. The check and the removal are
    /// one actor turn. Takes no access token and sends nothing, so it works while unenrolled.
    @discardableResult public func clearHeldReports(clearToken supplied: String?) -> HeldClearResult {
        let items = held()
        guard let supplied, supplied == clearToken(items) else {
            return HeldClearResult(cleared: 0, remaining: items.count, failed: 0, code: "stale-release")
        }
        var cleared = 0, failed = 0
        for item in items {
            do { try persist(queue.filter { $0.feedback.id != item.feedback.id }); cleared += 1 } catch { failed += 1 }
        }
        return HeldClearResult(cleared: cleared, remaining: items.count - cleared, failed: failed)
    }

    /// One bounded pass, at most ten reports. The host schedules future foreground passes.
    /// Persisted backoff is respected even when manually called or after process restart.
    public func flush() async throws {
        guard !paused else { throw FramebriarError.paused }
        guard !busy else { return }
        busy = true; defer { busy = false }
        var todo = Array(queue.reversed())
        try await pass(&todo, ticket: generation)
    }

    /// Attempts one committed report now, for an immediate result after Send. Other queued reports
    /// wait for the next `flush()`. Never throws and never removes an undelivered report. An older
    /// pass still running after `waitLimit` seconds leaves this report queued for the next one.
    public func deliver(_ id: UUID, waitLimit: TimeInterval = 10) async -> FeedbackDeliveryOutcome {
        var waited: TimeInterval = 0
        while busy, waited < waitLimit {
            try? await Task.sleep(nanoseconds: 50_000_000); waited += 0.05
        }
        guard !busy else { return .saved(.serviceBusy) }
        if !paused, let item = queue.first(where: { $0.feedback.id == id }), !item.blocked, !isHeld(item), item.nextAttemptAt <= now() {
            busy = true; defer { busy = false }
            var todo = [item]
            try? await pass(&todo, ticket: generation)
        }
        return outcome(of: id)
    }

    private func outcome(of id: UUID) -> FeedbackDeliveryOutcome {
        if receivedIDs.contains(id) { return .sent }
        guard let item = queue.first(where: { $0.feedback.id == id }) else { return .needsAttention(.removed) }
        if isHeld(item) { return .needsAttention(.heldForEnrollment) }
        if item.blocked { return .needsAttention(.rejected) }
        if enrollment.refreshToken == nil || enrollment.expiresAt.map({ $0 <= now() }) == true { return .needsAttention(.accessRequired) }
        if paused { return .saved(.paused) }
        switch lastFaults[id] {
        case .storage?: return .needsAttention(.deliveryUnconfirmed)
        case .network?: return .saved(.offline)
        case .some: return .saved(.serviceBusy)
        case nil: return item.feedback.incident != nil && !correlationSupported ? .saved(.waitingForService) : .saved(.serviceBusy)
        }
    }

    private func pass(_ todo: inout [QueuedFeedback], ticket: Int) async throws {
        while let item = todo.popLast() {
            try check(ticket)
            guard !item.blocked, item.nextAttemptAt <= now() else { continue }
            // Before any token, and read again from the queue: a release may have run during an await.
            guard let current = queue.first(where: { $0.feedback.id == item.feedback.id }), !isHeld(current) else { continue }
            do {
                let bearer = try await token(ticket)
                // A token only exists for the current enrollment. Refuse if it moved during that await.
                guard current.enrollmentRef == enrollment.enrollmentRef else { continue }
                let report = item.feedback
                // An old service silently drops unknown report fields. Retain this report
                // unchanged until refreshed access explicitly advertises schema support.
                guard report.incident == nil || correlationSupported else { continue }
                var ack = try await request("v1/reports", data: report.wire(), bearer: bearer, generation: ticket)
                let reportID = report.id.uuidString.lowercased()
                guard ack["id"] as? String == reportID else { throw FramebriarError.invalidResponse }
                if ack["status"] as? String == "pending" {
                    guard ack["gameId"] == nil || ack["gameId"] as? String == configuration.gameID,
                          let media = report.screenshotPNG, let uploadTicket = ack["ticket"] as? String,
                          matches(uploadTicket, "^[A-Za-z0-9_-]{43}$") else { throw FramebriarError.invalidResponse }
                    ack = try await request("v1/reports/\(reportID)/media", data: media,
                                            method: "PUT", type: "image/png", bearer: bearer,
                                            uploadTicket: uploadTicket, generation: ticket)
                }
                let hasAcknowledgedGame = ack["gameId"] != nil
                let acknowledgedGame = ack["gameId"] as? String
                guard ack["id"] as? String == reportID,
                      ["ready", "processed"].contains(ack["status"] as? String ?? ""),
                      !hasAcknowledgedGame || acknowledgedGame == configuration.gameID else { throw FramebriarError.invalidResponse }
                try check(ticket)
                try persist(queue.filter { $0.feedback.id != report.id })
                lastReceivedID = report.id
                receivedIDs.append(report.id)
                let maxReceived = ClientStatus.maxItems * 2
                if receivedIDs.count > maxReceived { receivedIDs.removeFirst(receivedIDs.count - maxReceived) }
                lastDeliveryResult = "ok"; lastFaults[report.id] = nil
            } catch {
                try check(ticket)
                // The enrollment moved during this attempt: the report is held now. No retry is spent.
                if current.enrollmentRef != enrollment.enrollmentRef { continue }
                lastFaults[item.feedback.id] = error as? FramebriarError ?? .network
                lastDeliveryResult = failureName(error as? FramebriarError ?? .network)
                if error as? FramebriarError == .storage { throw FramebriarError.storage }
                var updated = queue
                guard let index = updated.firstIndex(where: { $0.feedback.id == item.feedback.id }) else { continue }
                updated[index].attempts = min(32, updated[index].attempts + 1)
                let fault = error as? FramebriarError ?? .network
                let permanent = fault == .conflict || fault == .rejected || fault == .invalidInput
                updated[index].blocked = permanent
                var delay = min(300, 2 * pow(2, Double(min(updated[index].attempts, 8)) ))
                if case .unavailable(let retryAfter) = fault { delay = max(delay, retryAfter) }
                if fault == .accessRequired || fault == .expired { delay = max(delay, 300); accessToken = nil; accessExpiry = nil; correlationSupported = false }
                updated[index].nextAttemptAt = now().addingTimeInterval(min(Self.maxBackoff, delay))
                try persist(updated)
                // An access outage or service pause should not fan out into ten requests.
                if fault == .accessRequired || fault == .expired || fault == .network { break }
                if case .unavailable = fault { break }
            }
        }
    }

    /// Explicit destructive local action. Enrollment is unchanged; no remote deletion.
    public func clearQueuedFeedback() throws { generation += 1; try persist([]) }

    /// Forget locally first; reports remain. False means remote revocation is unconfirmed.
    @discardableResult public func disconnect() async throws -> Bool {
        generation += 1; let ticket = generation
        let old = enrollment.refreshToken
        enrollmentSignal.update(EnrollmentRecord()) // telemetry stops even if the local save fails
        try saveEnrollment(EnrollmentRecord())
        fenceHeldReports()
        accessToken = nil; accessExpiry = nil; correlationSupported = false; lastAttempt = nil
        guard let old else { return true }
        do {
            let reply = try await request("v1/access/disconnect", json: ["v": 1, "refreshToken": old], generation: ticket, allowPaused: true)
            guard Self.isVersionOne(reply["v"]), let flag = reply["disconnected"] as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
            return flag.boolValue
        } catch { return false }
    }

    private func failureName(_ fault: FramebriarError) -> String {
        switch fault {
        case .network: "offline"
        case .unavailable: "server"
        case .accessRequired, .expired: "auth"
        case .rejected, .conflict, .invalidInput, .invalidResponse: "protocol"
        case .storage, .capacity: "storage"
        case .busy: "busy"
        case .paused: "cancelled"
        case .enrollmentChanged: "auth"
        case .invalidConfiguration: "unknown"
        }
    }
    private func check(_ ticket: Int, allowPaused: Bool = false) throws {
        guard generation == ticket, allowPaused || !paused else { throw FramebriarError.paused }
        try Task.checkCancellation()
    }
    /// Best effort. If this save fails the next launch retries, and this code still won't send them.
    private func fenceHeldReports() {
        try? persist(Self.settled(queue, enrollment: enrollment, seen: false))
    }
    /// A store can replace its file and then fail. A failed save still counts when reading the store back
    /// finds exactly `items`, because that's what a relaunch would load. Anything else is a failure, and
    /// memory isn't touched: what's on disk is never adopted. Every caller builds `items` from `queue` in
    /// this actor turn, so this can't bring back or lose anything a successful save wouldn't.
    private func persist(_ items: [QueuedFeedback]) throws {
        do { try feedbackStore.save(items, scope: storageScope) }
        catch {
            guard let stored = try? feedbackStore.load(scope: storageScope), Self.sameContents(stored, items) else { throw FramebriarError.storage }
        }
        queue = items
    }
    private static func sameContents(_ a: [QueuedFeedback], _ b: [QueuedFeedback]) -> Bool {
        guard a.count == b.count else { return false }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        // Compare the PNG bytes below before encoding. Keep the sorted JSON comparison for
        // every other field, without allocating two more Base64 copies during error recovery.
        encoder.dataEncodingStrategy = .custom { data, encoder in
            var value = encoder.singleValueContainer()
            if encoder.codingPath.map(\.stringValue) == ["feedback", "screenshotPNG"] {
                try value.encodeNil()
            } else {
                try value.encode(data.base64EncodedString())
            }
        }
        for i in 0..<a.count {
            let l = a[i], r = b[i]
            guard l.attempts == r.attempts, l.nextAttemptAt == r.nextAttemptAt,
                  l.blocked == r.blocked, l.heldForEnrollment == r.heldForEnrollment,
                  l.feedback.screenshotPNG == r.feedback.screenshotPNG,
                  let la = try? encoder.encode(l), let rb = try? encoder.encode(r),
                  la == rb else { return false }
        }
        return true
    }
    private func saveEnrollment(_ record: EnrollmentRecord) throws {
        do { try enrollmentStore.save(record, scope: storageScope); enrollment = record }
        catch { throw FramebriarError.storage }
        enrollmentSignal.update(record)
    }
    private func token(_ ticket: Int) async throws -> String {
        try check(ticket)
        if let end = enrollment.expiresAt, end <= now() {
            var record = enrollment; record.refreshToken = nil; record.notice = .expired
            try saveEnrollment(record); accessToken = nil; accessExpiry = nil; correlationSupported = false
            throw FramebriarError.expired
        }
        if let accessToken, let expiry = accessExpiry, expiry.timeIntervalSince(now()) > 300 { return accessToken }
        guard let refresh = enrollment.refreshToken else { throw FramebriarError.accessRequired }
        guard now() >= accessBackoff else { throw FramebriarError.unavailable(retryAfter: accessBackoff.timeIntervalSince(now())) }
        do {
            let previous = enrollment
            let value = try await request("v1/access/refresh", json: ["v": 1, "refreshToken": refresh, "scopeVersion": 2], generation: ticket)
            try accept(value, previous: previous)
            return accessToken!
        } catch {
            try check(ticket)
            accessToken = nil; accessExpiry = nil; correlationSupported = false
            if error as? FramebriarError == .storage { throw FramebriarError.storage }
            var record = enrollment
            if error as? FramebriarError == .accessRequired { record.refreshToken = nil; record.notice = .accessRequired }
            else { record.notice = .offline }
            try saveEnrollment(record)
            var delay: TimeInterval = 60
            if case .unavailable(let seconds) = error as? FramebriarError { delay = max(delay, seconds) }
            accessBackoff = now().addingTimeInterval(delay)
            throw error
        }
    }
    /// Tolerated on upper bounds only: a device clock behind the issuer's sees its deadlines as further away.
    private static let clockSkew: TimeInterval = 300
    // JSONSerialization bridges both JSON true and JSON 1 to NSNumber.
    private static func isVersionOne(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) != CFBooleanGetTypeID() && number == 1
    }
    /// Why a parsed reply can't be used, or nil. Only the reason leaves here, never the reply's values.
    private func rejection(_ value: [String: Any]) -> String? {
        guard Self.isVersionOne(value["v"]), value["scopeVersion"] as? Int == 2 else { return "invalid-response" }
        guard value["gameId"] as? String == configuration.gameID else { return "wrong-game" }
        guard let token = value["token"] as? String, matches(token, "^[A-Za-z0-9_-]{43}$"),
              let refresh = value["refreshToken"] as? String, matches(refresh, "^[A-Za-z0-9_-]{43}$") else { return "invalid-token" }
        guard let expiry = (value["expiresAt"] as? String).flatMap(parseDeadline),
              let end = (value["refreshExpiresAt"] as? String).flatMap(parseDeadline),
              expiry > now(), expiry.timeIntervalSince(now()) <= 3600 + Self.clockSkew, end >= expiry,
              end.timeIntervalSince(now()) <= 365 * 86400 + Self.clockSkew else { return "invalid-deadline" }
        return nil
    }
    private func accept(_ value: [String: Any], previous: EnrollmentRecord?) throws {
        guard rejection(value) == nil,
              let token = value["token"] as? String, let refresh = value["refreshToken"] as? String,
              let expiry = (value["expiresAt"] as? String).flatMap(parseDeadline),
              let end = (value["refreshExpiresAt"] as? String).flatMap(parseDeadline),
              previous == nil || (previous?.refreshToken == refresh && previous?.expiresAt == end) else { throw FramebriarError.invalidResponse }
        // A redemption is a new enrollment, even under the same invitation. A refresh is not.
        let ref = previous == nil ? UUID().uuidString.lowercased() : previous?.enrollmentRef
        try saveEnrollment(EnrollmentRecord(refreshToken: refresh, expiresAt: end, enrolled: true, notice: .connected, enrollmentRef: ref,
                                            responseRejection: previous?.responseRejection))
        // In the same actor turn, before the new token can be used for anything.
        if previous == nil { fenceHeldReports() }
        accessToken = token; accessExpiry = expiry
        correlationSupported = Self.isVersionOne(value["feedbackCorrelationVersion"])
    }
    private func request(_ path: String, json: [String: Any], generation: Int, allowPaused: Bool = false) async throws -> [String: Any] {
        try await request(path, data: JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), generation: generation, allowPaused: allowPaused)
    }
    private func request(_ path: String, data: Data, method: String = "POST", type: String = "application/json",
                         bearer: String? = nil, uploadTicket: String? = nil, generation: Int, allowPaused: Bool = false) async throws -> [String: Any] {
        try check(generation, allowPaused: allowPaused)
        var request = URLRequest(url: configuration.endpoint.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpMethod = method; request.httpBody = data
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if let uploadTicket { request.setValue(uploadTicket, forHTTPHeaderField: "x-upload-ticket") }
        let reply: HTTPResponse
        do { reply = try await transport.send(request) }
        catch { try check(generation, allowPaused: allowPaused); throw FramebriarError.network }
        try check(generation, allowPaused: allowPaused)
        switch reply.status {
        case 200..<300: break
        case 401, 403: throw FramebriarError.accessRequired
        case 409: throw FramebriarError.conflict
        case 408, 429, 500...599:
            // A quota reply always waits at least a minute. An absent or unusable Retry-After is the floor.
            let floor: TimeInterval = reply.status == 429 ? 60 : 0
            let wait = Telemetry.parseRetryAfter(reply.headers["retry-after"], now: now(), min: floor, max: 86400)
            throw FramebriarError.unavailable(retryAfter: wait ?? floor)
        case 400..<500: throw FramebriarError.rejected
        default: throw FramebriarError.invalidResponse
        }
        guard reply.body.count <= 4096, reply.headers["content-type"]?.split(separator: ";").first == "application/json",
              let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any] else { throw FramebriarError.invalidResponse }
        return object
    }
}
