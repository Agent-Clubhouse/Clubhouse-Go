import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A verified-by-user OTLP/HTTP JSON traces route. This is independent of
/// Framebriar feedback and can target a collector forwarding to App Insights.
nonisolated public struct AnnexOTLPConfiguration: Codable, Sendable, Equatable {
    public let endpoint: URL
    public let backendReference: UUID
    public init(address: String, backendReference: UUID = UUID()) throws {
        guard address.utf8.count <= 2048, let url = URL(string: address), url.scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.path.hasSuffix("/v1/traces"),
              AnnexTelemetryHandshake.canonicalUUID(backendReference.uuidString.lowercased()) != nil else {
            throw AnnexTransportError.invalidEndpoint
        }
        endpoint = url; self.backendReference = backendReference
    }
    private enum CodingKeys: String, CodingKey { case endpoint, backendReference }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(address: values.decode(String.self, forKey: .endpoint), backendReference: values.decode(UUID.self, forKey: .backendReference))
    }
}

/// Serializes only records already filtered by our SDK exporter. No raw SpanData
/// or user-controlled resource maps can reach the wire. Millisecond clock precision.
nonisolated public enum AnnexOTLPJSON {
    public static func encode(_ records: [AnnexDiagnosticRecord]) throws -> Data {
        guard records.count <= 64 else { throw AnnexTransportError.responseTooLarge }
        for record in records {
            guard record.serviceName == "clubhouse-go",
                  AnnexTelemetryHandshake.canonicalUUID(record.serviceInstanceID) != nil,
                  AnnexTraceContext(traceparent: "00-\(record.traceID)-\(record.id)-01") != nil,
                  record.parentID == nil || AnnexTraceContext(traceparent: "00-\(record.traceID)-\(record.parentID!)-01") != nil,
                  record.startedAt.timeIntervalSince1970.isFinite,
                  (0...9_000_000_000).contains(record.startedAt.timeIntervalSince1970),
                  record.durationMs.isFinite, (0...600_000).contains(record.durationMs) else { throw AnnexTransportError.malformedResponse }
        }
        func attribute(_ key: String, _ value: AnnexJSON) -> AnnexJSON { .object(["key": .string(key), "value": value]) }
        let groups = Dictionary(grouping: records, by: \.serviceInstanceID)
        let resources: [AnnexJSON] = groups.keys.sorted().map { instance in
            let spans: [AnnexJSON] = (groups[instance] ?? []).map { record in
                let start = Int64(record.startedAt.timeIntervalSince1970 * 1000) * 1_000_000
                let end = start + Int64(record.durationMs * 1_000_000)
                var attrs = record.measurements.keys.sorted().compactMap { key -> AnnexJSON? in
                    guard AnnexDiagnosticNumber(rawValue: key) != nil, let value = record.measurements[key], value.isFinite else { return nil }
                    return attribute(key, .object(["doubleValue": .number(min(1_000_000_000, max(0, value)))]))
                }
                attrs += record.identifiers.keys.sorted().compactMap { key -> AnnexJSON? in
                    guard AnnexDiagnosticIdentifier(rawValue: key) != nil, let value = record.identifiers[key], AnnexTelemetryHandshake.canonicalUUID(value) != nil else { return nil }
                    return attribute(key, .object(["stringValue": .string(value)]))
                }
                if record.failure != .none { attrs.append(attribute("failure", .object(["stringValue": .string(record.failure.rawValue)]))) }
                var span: [String: AnnexJSON] = ["traceId": .string(record.traceID), "spanId": .string(record.id),
                    "name": .string(record.operation.rawValue), "kind": .integer(Int64([1, 3, 5].contains(record.spanKind) ? record.spanKind : 1)),
                    "startTimeUnixNano": .string(String(start)), "endTimeUnixNano": .string(String(end)),
                    "attributes": .array(attrs), "flags": .integer(1), "status": .object(["code": .integer(record.failure == .none ? 1 : 2)])]
                if let parent = record.parentID { span["parentSpanId"] = .string(parent) }
                // Local summary events have no retained timestamps; never invent OTLP event times.
                return .object(span)
            }
            return .object(["resource": .object(["attributes": .array([
                attribute("service.name", .object(["stringValue": .string("clubhouse-go")])),
                attribute("service.instance.id", .object(["stringValue": .string(instance)]))])]),
                "scopeSpans": .array([.object(["scope": .object(["name": .string("clubhouse.annex"), "version": .string("1")]), "spans": .array(spans)])])])
        }
        let result = try JSONEncoder().encode(AnnexJSON.object(["resourceSpans": .array(resources)]))
        guard result.count <= 256 * 1024 else { throw AnnexTransportError.responseTooLarge }
        return result
    }
}
nonisolated public struct AnnexOTLPResponse: Sendable {
    public let status: Int
    public let rejectedSpans: Int
    public let retryAfter: TimeInterval
    public init(status: Int, rejectedSpans: Int = 0, retryAfter: TimeInterval = 0) {
        self.status = status; self.rejectedSpans = max(0, rejectedSpans)
        self.retryAfter = retryAfter.isFinite ? max(0, min(86400, retryAfter)) : 0
    }
}
nonisolated public protocol AnnexOTLPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> AnnexOTLPResponse
}
