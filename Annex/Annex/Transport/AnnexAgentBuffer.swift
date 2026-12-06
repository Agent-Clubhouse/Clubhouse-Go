import Foundation

/// One bounded, read-only PTY snapshot from the desktop's existing /buffer route.
nonisolated public struct AnnexAgentBuffer: Sendable, Equatable {
    public static let maximumBytes = 256 * 1024
    public let text: String
    public let sequence: Int64?
    public let cols: Int?
    public let rows: Int?

    public init(response: AnnexHTTPResponse) throws {
        guard response.data.count <= Self.maximumBytes else { throw AnnexTransportError.responseTooLarge }
        guard (200...299).contains(response.status) else { throw AnnexHTTPValidation.error(response) }
        guard response.contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "text/plain",
              let text = String(data: response.data, encoding: .utf8) else { throw AnnexTransportError.malformedResponse }
        self.text = text
        sequence = response.outputSequence.flatMap { $0 >= 0 ? $0 : nil }
        if let c = response.ptyColumns, let r = response.ptyRows, (1...1000).contains(c), (1...1000).contains(r) {
            cols = c; rows = r
        } else { cols = nil; rows = nil }
    }
}
