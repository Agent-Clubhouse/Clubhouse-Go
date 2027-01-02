import Foundation

public enum PublicFeedbackCategory: String, Codable, Sendable, CaseIterable {
    case bug, balance, ux, performance, crash, other
}
public enum PublicFeedbackMediaType: String, Codable, Sendable {
    case png = "image/png", jpeg = "image/jpeg"
}
public enum DonatedReplayOutcome: String, Codable, Sendable, CaseIterable {
    case won, lost, abandoned, completed, other
}

/// Identifiers your app also puts on its own Application Insights telemetry.
public struct PublicFeedbackCorrelation: Sendable, Equatable {
    /// 1–64 letters, digits, hyphens or underscores.
    public var sessionId: String?
    /// A version 4 UUID.
    public var matchId: String?
    /// 32 hexadecimal digits: a W3C trace ID or Application Insights operation ID.
    public var traceId: String?
    public init(sessionId: String? = nil, matchId: String? = nil, traceId: String? = nil) {
        self.sessionId = sessionId; self.matchId = matchId; self.traceId = traceId
    }
}
/// A reviewed image of up to 2 MiB. The service removes its metadata.
public struct PublicFeedbackAttachment: Sendable {
    public let type: PublicFeedbackMediaType
    public let data: Data
    public init(type: PublicFeedbackMediaType, data: Data) { self.type = type; self.data = data }
}

public struct PublicFeedbackReceipt: Decodable, Sendable, Equatable {
    public let id: String
    /// `ready`, or `processed` if the owner has already handled this report.
    public let status: String
    public let gameId: String
    /// Only when this call uploaded the image: its size after metadata was removed.
    public let bytes: Int?
    public let metadataStripped: Bool?
    public let expiresAt: String?
}
public struct DonatedReplayReceipt: Decodable, Sendable, Equatable {
    public let id: String
    public let accepted: Bool
    public let gameId: String
    public let events: Int
    /// Nil when the service already had this replay.
    public let bytes: Int?
}

public enum PublicFeedbackError: Error, Equatable, Sendable {
    /// Refused on this device. Nothing was sent.
    case invalidInput(String), mediaTooLarge, replayTooLarge, confirmationRequired
    /// The service stopped accepting feedback for this month's budget.
    case costPaused(retryAfterSeconds: Int?)
    case rateLimited(retryAfterSeconds: Int?)
    case unavailable(retryAfterSeconds: Int?)
    /// Any other refusal, with the service's reason.
    case httpStatus(Int, String)
    /// It may have arrived. Send the same content again with the same `id`, and the same `capturedAt` for feedback.
    case network, cancelled, invalidResponse
}

/// Feedback and donated replays for the public v2 service: no invitation, no stored credential, no telemetry.
/// Nothing is sent until the app calls `submitFeedback` or `donateReplay`. Separate from `Client`.
public struct PublicFeedbackClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> HTTPResponse
    public static let maxMediaBytes = 2 * 1024 * 1024
    public static let maxNotesLength = 2000
    public static let maxReplayBytes = 256 * 1024
    public static let maxReplayEventBytes = 16 * 1024
    public static let maxReplayEvents = 512

    private let endpoint: URL, gameId: String, buildSha: String?
    private let transport: Transport

    /// `endpoint` must be a credential-free `https` URL, or `http` on `localhost` or `127.0.0.1`.
    /// `buildSha` is 7–40 lowercase hexadecimal digits.
    public init(endpoint: URL, gameId: String, buildSha: String? = nil, transport: Transport? = nil) throws {
        let local = endpoint.scheme == "http" && ["localhost", "127.0.0.1"].contains(endpoint.host)
        guard endpoint.scheme == "https" || local, endpoint.host?.isEmpty == false, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil else { throw PublicFeedbackError.invalidInput("Invalid endpoint") }
        guard matches(gameId, "^[a-z0-9-]{1,60}$") else { throw PublicFeedbackError.invalidInput("Invalid game ID") }
        guard buildSha.map({ matches($0, "^[a-f0-9]{7,40}$") }) ?? true else { throw PublicFeedbackError.invalidInput("Invalid build SHA") }
        self.endpoint = endpoint; self.gameId = gameId; self.buildSha = buildSha
        if let transport { self.transport = transport } else {
            let session = URLSessionTransport()
            self.transport = { try await session.send($0) }
        }
    }

    /// Sending the same content again with the same `id` and `capturedAt` never creates a second report.
    /// Credentials, links and addresses are removed from `notes`, which are then cut to 2,000 UTF-16 units.
    public func submitFeedback(category: PublicFeedbackCategory, notes: String = "", correlation: PublicFeedbackCorrelation = .init(),
                               attachment: PublicFeedbackAttachment? = nil, id: UUID = UUID(),
                               capturedAt: Date = Date()) async throws -> PublicFeedbackReceipt {
        var length = 0
        let clean = String(redact(notes).prefix { length += $0.utf16.count; return length <= Self.maxNotesLength })
        guard attachment != nil || !clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PublicFeedbackError.invalidInput("Text-only feedback requires notes")
        }
        if let attachment {
            guard !attachment.data.isEmpty else { throw PublicFeedbackError.invalidInput("Empty image") }
            guard attachment.data.count <= Self.maxMediaBytes else { throw PublicFeedbackError.mediaTooLarge }
        }
        let media = attachment.map { FeedbackBody.Media(type: $0.type, bytes: $0.data.count, sha256: digest($0.data)) }
        let ids = try identifiers(correlation), reportId = try uuid(id)
        let body = try encode(FeedbackBody(id: reportId, gameId: gameId, buildSha: buildSha, category: category, notes: clean,
            capturedAt: timestamp(capturedAt), sessionId: ids.sessionId, matchId: ids.matchId, traceId: ids.traceId, media: media))
        var reply = try await send("v2/feedback", method: "POST", type: "application/json", body: body)
        if let pending = try? JSONDecoder().decode(Reservation.self, from: reply), pending.status == "pending" {
            guard let attachment, pending.id == reportId, matches(pending.ticket, "^[A-Za-z0-9_-]{43}$") else {
                throw PublicFeedbackError.invalidResponse
            }
            reply = try await send("v2/feedback/\(reportId)/media", method: "PUT", type: attachment.type.rawValue,
                                   body: attachment.data, ticket: pending.ticket)
        }
        guard let receipt = try? JSONDecoder().decode(PublicFeedbackReceipt.self, from: reply), receipt.id == reportId,
              receipt.gameId == gameId, ["ready", "processed"].contains(receipt.status) else { throw PublicFeedbackError.invalidResponse }
        return receipt
    }

    /// Call only from the player's own action, such as a Donate button, and never automatically.
    /// Each event must encode as a JSON object of up to 16 KiB, and the whole donation must fit in 256 KiB.
    public func donateReplay<Event: Encodable & Sendable>(events: [Event], startedAt: Date, endedAt: Date,
                                                          outcome: DonatedReplayOutcome? = nil,
                                                          correlation: PublicFeedbackCorrelation = .init(), feedbackId: UUID? = nil,
                                                          userConfirmed: Bool, id: UUID = UUID()) async throws -> DonatedReplayReceipt {
        guard userConfirmed else { throw PublicFeedbackError.confirmationRequired }
        guard (1...Self.maxReplayEvents).contains(events.count) else { throw PublicFeedbackError.invalidInput("A replay needs 1 to 512 events") }
        guard startedAt <= endedAt else { throw PublicFeedbackError.invalidInput("Invalid replay window") }
        // Added up as we go, so an oversize replay stops early.
        var total = 0
        for event in events {
            let data = try encode(event)
            guard data.first == UInt8(ascii: "{") else { throw PublicFeedbackError.invalidInput("Each event must be a JSON object") }
            total += data.count
            guard data.count <= Self.maxReplayEventBytes, total <= Self.maxReplayBytes else { throw PublicFeedbackError.replayTooLarge }
        }
        let ids = try identifiers(correlation), replayId = try uuid(id)
        let body = try encode(DonationBody(id: replayId, gameId: gameId, buildSha: buildSha, startedAt: timestamp(startedAt),
            endedAt: timestamp(endedAt), outcome: outcome, sessionId: ids.sessionId, matchId: ids.matchId, traceId: ids.traceId,
            feedbackId: feedbackId.map(uuid), events: events))
        guard body.count <= Self.maxReplayBytes else { throw PublicFeedbackError.replayTooLarge }
        let reply = try await send("v2/replays/donate", method: "POST", type: "application/json", body: body)
        guard let receipt = try? JSONDecoder().decode(DonatedReplayReceipt.self, from: reply), receipt.id == replayId,
              receipt.gameId == gameId, receipt.accepted else { throw PublicFeedbackError.invalidResponse }
        return receipt
    }

    private struct FeedbackBody: Encodable {
        struct Media: Encodable { let type: PublicFeedbackMediaType, bytes: Int, sha256: String }
        var v = 2
        let id: String, gameId: String, buildSha: String?, category: PublicFeedbackCategory, notes: String, capturedAt: String
        let sessionId: String?, matchId: String?, traceId: String?, media: Media?
    }
    private struct DonationBody<Event: Encodable>: Encodable {
        var v = 2
        let id: String, gameId: String, buildSha: String?
        var userConfirmed = true
        let startedAt: String, endedAt: String, outcome: DonatedReplayOutcome?
        let sessionId: String?, matchId: String?, traceId: String?, feedbackId: String?, events: [Event]
    }
    private struct Reservation: Decodable { let id: String, status: String, ticket: String }
    private struct Refusal: Decodable { let code: String?, error: String? }

    private func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do { return try encoder.encode(value) } catch { throw PublicFeedbackError.invalidInput("Not valid JSON") }
    }
    private func uuid(_ id: UUID) throws -> String { try uuid(id.uuidString) }
    private func uuid(_ value: String) throws -> String {
        let id = value.lowercased()
        guard matches(id, "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$") else {
            throw PublicFeedbackError.invalidInput("A version 4 UUID is required")
        }
        return id
    }
    private func identifiers(_ correlation: PublicFeedbackCorrelation) throws -> PublicFeedbackCorrelation {
        var ids = correlation
        ids.matchId = try ids.matchId.map(uuid)
        ids.traceId = ids.traceId?.lowercased()
        guard ids.sessionId.map({ matches($0, "^[a-zA-Z0-9_-]{1,64}$") }) ?? true else { throw PublicFeedbackError.invalidInput("Invalid session ID") }
        guard ids.traceId.map({ matches($0, "^[0-9a-f]{32}$") && $0.contains { $0 != "0" } }) ?? true else {
            throw PublicFeedbackError.invalidInput("Invalid trace ID")
        }
        return ids
    }
    /// UTC years 0001–9999 as `isoMillis` writes them. Foundation's calendar is Julian before 1582, so year 1 starts
    /// at `Date.distantPast`, and anything earlier is BCE although it prints with a positive year.
    private static let dates = Date(timeIntervalSince1970: -62_135_769_600)...Date(timeIntervalSince1970: 253_402_300_799.999)

    private func timestamp(_ date: Date) throws -> String {
        guard date.timeIntervalSince1970.isFinite, Self.dates.contains(date) else { throw PublicFeedbackError.invalidInput("Invalid date") }
        return isoMillis(date)
    }

    private func send(_ path: String, method: String, type: String, body: Data, ticket: String? = nil) async throws -> Data {
        var request = URLRequest(url: endpoint.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpMethod = method; request.httpBody = body
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        if let ticket { request.setValue(ticket, forHTTPHeaderField: "X-Upload-Ticket") }
        let reply: HTTPResponse
        do {
            try Task.checkCancellation()
            reply = try await transport(request)
        } catch {
            if Task.isCancelled || error is CancellationError { throw PublicFeedbackError.cancelled }
            throw error as? FramebriarError == .invalidResponse ? PublicFeedbackError.invalidResponse : .network
        }
        guard !(200..<300).contains(reply.status) else { return reply.body }
        let refusal = try? JSONDecoder().decode(Refusal.self, from: reply.body)
        let wait = Telemetry.parseRetryAfter(reply.headers["retry-after"], now: Date(), max: 86400).map { Int($0.rounded(.up)) }
        switch reply.status {
        case 503 where refusal?.code == "COST_PAUSED": throw PublicFeedbackError.costPaused(retryAfterSeconds: wait)
        case 429: throw PublicFeedbackError.rateLimited(retryAfterSeconds: wait)
        case 503: throw PublicFeedbackError.unavailable(retryAfterSeconds: wait)
        default: throw PublicFeedbackError.httpStatus(reply.status, refusal?.error ?? "")
        }
    }
}
