import Foundation
import CryptoKit
import ClubhouseTransport

nonisolated struct CompanionAgentArtifactPolicy: Sendable {
    static let scheme = "clubhouse-artifact"
    static func token() -> String { UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
    let host = token() + ".invalid"
    let nonce = token()
    var origin: String { "\(Self.scheme)://\(host)/" }
    var entryURL: URL { URL(string: origin + AnnexAgentArtifact.entry)! }

    /// Compare the serialized URL rather than a decoded or standardized path. Never repair an invalid request.
    func resource(_ url: URL, method: String?) -> String? {
        guard method == "GET", url.absoluteString.hasPrefix(origin) else { return nil }
        let name = String(url.absoluteString.dropFirst(origin.count))
        return AnnexAgentArtifact.mimeType(name) == nil ? nil : name
    }

    /// Header allowlist is constructed from scratch. Even if the request carries WebKit headers,
    /// nothing from the request or the authenticated REST response is reflected back to the page.
    func response(for request: URLRequest, snapshot: CompanionAgentArtifactSnapshot,
                  csp: String) -> (HTTPURLResponse, Data)? {
        guard let url = request.url, let name = resource(url, method: request.httpMethod),
              let type = AnnexAgentArtifact.mimeType(name), let bytes = snapshot.files[name],
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": type, "Content-Security-Policy": csp, "Referrer-Policy": "no-referrer",
                               "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff",
                               "X-DNS-Prefetch-Control": "off"]) else { return nil }
        return (response, bytes)
    }

    static func external(_ destination: String) -> URL? {
        guard destination.utf8.count <= 2048, !destination.contains("\\"),
              case .external(let url) = CompanionMarkdownFilePolicy.link(destination),
              url.scheme?.lowercased() == "https", url.host()?.isEmpty == false else { return nil }
        return url
    }

    /// Only the random authority on this load can resolve requests. Even an allowed name
    /// is answered exclusively from the verified manifest, with synthetic headers.
    func rules() throws -> String {
        let allow = "^" + NSRegularExpression.escapedPattern(for: origin)
        let rules: [[String: Any]] = [
            ["trigger": ["url-filter": ".*"], "action": ["type": "block"]],
            ["trigger": ["url-filter": allow], "action": ["type": "ignore-previous-rules"]],
            ["trigger": ["url-filter": "^data:", "resource-type": ["image"]], "action": ["type": "ignore-previous-rules"]],
            ["trigger": ["url-filter": "^blob:", "resource-type": ["image"]], "action": ["type": "ignore-previous-rules"]]
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
    }

    /// Values come from the static entry's inert HTML template before navigation. HTML parsing normalizes CRLF.
    static func csp(scripts: [String], styles: [String], sameOrigin: Bool) throws -> String {
        guard scripts.count + styles.count <= 512 else { throw AnnexTransportError.responseTooLarge }
        func hashes(_ blocks: [String]) -> String {
            var hashes = Set<String>()
            for block in blocks {
                let hash = Data(SHA256.hash(data: Data(block.utf8))).base64EncodedString()
                hashes.insert(" 'sha256-" + hash + "'")
            }
            return hashes.sorted().joined()
        }
        let styles = hashes(styles)
        return "default-src 'none'; script-src 'self'\(hashes(scripts)); script-src-attr 'none'; "
            + "style-src 'self'\(styles); style-src-elem 'self'\(styles); style-src-attr 'unsafe-inline'; "
            + "img-src 'self' data: blob:; font-src 'self'; connect-src 'self'; frame-src 'none'; child-src 'none'; "
            + "worker-src 'none'; frame-ancestors 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; sandbox allow-scripts"
            + (sameOrigin ? " allow-same-origin" : "")
    }

    static func containsRemoteURL(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        // Include CSS url(//...), JS strings, unquoted HTML attributes and literal HTTP(S).
        // Avoid treating //TODO comments or inline SVG namespaces as remote resources.
        let relative = #"(?:^|[\s"'(=\x60])(?=//(?:localhost\b|\[|[a-z0-9_-]+\.[a-z0-9]))"#
        let pattern = #"(?i)(?:https?:|\#(relative))//(?!(?:www\.)?w3\.org/(?:2000/svg|1999/xlink)(?=$|[\s"']))[a-z0-9\[]"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    enum Message: Equatable {
        case remote
        case worksheet(AnnexAgentArtifact.Operation)
        case link(URL)
    }

    func message(_ text: String) throws -> Message {
        guard text.utf8.count <= AnnexAgentArtifact.caps.envelopeBytes,
              case .object(let body) = try AnnexAgentArtifact.Operation.decodeJSON(Data(text.utf8)),
              body.count == 2, body["nonce"] == .string(nonce) else { throw AnnexTransportError.forbidden }
        if body["remote"] == .bool(true) { return .remote }
        if let operation = body["operation"] {
            return .worksheet(try AnnexAgentArtifact.Operation(guest: operation))
        }
        guard let destination = body["link"]?.string, let url = Self.external(destination) else {
            throw AnnexTransportError.forbidden
        }
        return .link(url)
    }
}
