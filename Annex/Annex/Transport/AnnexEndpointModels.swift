import Foundation

nonisolated public enum AnnexTransportError: Error, Sendable, Equatable {
    case invalidEndpoint
    case invalidPin
    case trustRequired
    case identityMismatch
    case credentialMissing
    case unauthorized
    case forbidden
    case pairingRevocationOutcomeUnknown
    case unsupportedCapability(String)
    case rejected(status: Int, code: String?, message: String? = nil)
    /// HTTP 429 with the host's machine code and `Retry-After` seconds.
    case rateLimited(code: String?, retryAfterSeconds: Int?)
    case malformedResponse
    case responseTooLarge
    /// The encoded mobile command exceeded the local body limit; nothing was sent.
    case commandTooLarge
    /// DNS/offline/connect failures prove that this POST never reached the desktop.
    case commandNotSent
    case queueOverflow
    case disconnected
    case commandOutcomeUnknown(commandID: String)
    case commandInFlight
    case duplicateCommandConflict
    case persistenceFailed(Int32)
}

/// An address is a route to a host, never that host's identity. Tailscale addresses
/// use the same pinned TLS transport as LAN addresses; no VPN privileges required.
nonisolated public struct AnnexEndpoint: Hashable, Codable, Sendable {
    public enum Route: String, Codable, Sendable { case localNetwork, tailscale, manual, gateway }
    public let host: String
    public let port: UInt16
    public let route: Route

    public init(host: String, port: UInt16, route: Route = .manual) throws {
        var host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard port != 0, !host.isEmpty, !host.contains(where: { $0.isWhitespace }),
              !host.contains(where: { "/\\?#@".contains($0) }),
              !host.contains("://"), !host.contains("%25") else { throw AnnexTransportError.invalidEndpoint }
        self.host = host.lowercased()
        self.port = port
        self.route = route
        guard let url = try? url(path: []), url.host != nil else { throw AnnexTransportError.invalidEndpoint }
    }

    /// Accept a bare IPv4/hostname plus port, host:port, or an exact HTTPS
    /// origin. Never accept credentials, paths, queries, or insecure HTTP.
    public static func manual(address: String, port: String) throws -> AnnexEndpoint {
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let separate = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.contains("\\"), !input.contains("%") else { throw AnnexTransportError.invalidEndpoint }
        let urlText = input.contains("://") ? input : "https://" + input
        guard let components = URLComponents(string: urlText), components.scheme == "https",
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/", let host = components.host,
              !host.isEmpty else { throw AnnexTransportError.invalidEndpoint }
        let embedded = components.port.flatMap(UInt16.init(exactly:))
        let supplied = UInt16(separate)
        guard components.port == nil || embedded != nil,
              separate.isEmpty || supplied != nil,
              embedded == nil || supplied == nil || embedded == supplied,
              let number = supplied ?? embedded, number != 0 else { throw AnnexTransportError.invalidEndpoint }
        return try .init(host: host, port: number, route: host.hasSuffix(".ts.net") ? .tailscale : .manual)
    }

    /// An address the desktop advertised (QR code or capabilities): Tailscale for its
    /// 100.64.0.0/10 range and MagicDNS names, otherwise the local network.
    public static func advertised(host: String, port: UInt16) throws -> AnnexEndpoint {
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        let tailscale = (octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])) || host.lowercased().hasSuffix(".ts.net")
        return try .init(host: host, port: port, route: tailscale ? .tailscale : .localNetwork)
    }

    /// The same address, however it was learned.
    public func sameAddress(as other: AnnexEndpoint) -> Bool { host == other.host && port == other.port }

    /// Path components are individually encoded, including slash, percent and query characters. Query values keep a literal "+".
    /// `encodedQuery`, already percent-encoded, replaces `query`.
    public func url(path: [String], query: [URLQueryItem] = [], encodedQuery: String? = nil, webSocket: Bool = false) throws -> URL {
        var components = URLComponents()
        components.scheme = webSocket ? "wss" : "https"
        components.host = host.contains(":") ? "[\(host)]" : host
        components.port = Int(port)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw AnnexTransportError.invalidEndpoint
        }
        components.percentEncodedPath = "/" + path.map { $0.addingPercentEncoding(withAllowedCharacters: allowed)! }.joined(separator: "/")
        if let encodedQuery {
            components.percentEncodedQuery = encodedQuery
        } else {
            components.queryItems = query.isEmpty ? nil : query
            // URLComponents leaves "+" as is, and the desktop's URLSearchParams reads it as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw AnnexTransportError.invalidEndpoint }
        return url
    }

    /// A query value encoded as JavaScript's `encodeURIComponent` does: everything but `A-Z a-z 0-9 - _ . ! ~ * ' ( )`
    /// is percent-encoded as UTF-8, so `+` is `%2B`, a space `%20`, `/` `%2F` and `%` `%25`.
    public static func uriComponent(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private enum CodingKeys: String, CodingKey { case host, port, route }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(host: c.decode(String.self, forKey: .host), port: c.decode(UInt16.self, forKey: .port), route: c.decode(Route.self, forKey: .route))
    }
}

nonisolated public struct AnnexCertificatePin: Hashable, Codable, Sendable {
    /// Full SHA-256 of leaf certificate DER; distinct from the truncated Ed25519 host fingerprint.
    public let sha256: String
    public init(sha256: String) throws {
        let normalized = sha256.replacingOccurrences(of: ":", with: "").lowercased()
        guard normalized.count == 64, normalized.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw AnnexTransportError.invalidPin
        }
        self.sha256 = normalized
    }
    private enum CodingKeys: String, CodingKey { case sha256 }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(sha256: c.decode(String.self, forKey: .sha256))
    }
}

/// Construct only after the user verifies BOTH fingerprints on the desktop or
/// scans an authenticated pairing invitation. Bonjour TXT is never proof of trust.
nonisolated public struct TrustedAnnexHost: Hashable, Codable, Sendable {
    public let endpoint: AnnexEndpoint
    public let hostID: String
    public let certificatePin: AnnexCertificatePin
    public init(endpoint: AnnexEndpoint, verifiedHostID: String, verifiedCertificatePin: AnnexCertificatePin) throws {
        let id = verifiedHostID.lowercased()
        #if canImport(CryptoKit)
        guard AnnexPairingIdentity.isValidFingerprint(id) else {
            throw AnnexTransportError.identityMismatch
        }
        #else
        let bytes = id.split(separator: ":", omittingEmptySubsequences: false)
        guard bytes.count == 16 && bytes.allSatisfy({ $0.count == 2 && $0.allSatisfy({ $0.isASCII && $0.isHexDigit }) }) else {
            throw AnnexTransportError.identityMismatch
        }
        #endif
        self.endpoint = endpoint
        self.hostID = id
        self.certificatePin = verifiedCertificatePin
    }
    private enum CodingKeys: String, CodingKey { case endpoint, hostID, certificatePin }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(endpoint: c.decode(AnnexEndpoint.self, forKey: .endpoint), verifiedHostID: c.decode(String.self, forKey: .hostID), verifiedCertificatePin: c.decode(AnnexCertificatePin.self, forKey: .certificatePin))
    }
}
