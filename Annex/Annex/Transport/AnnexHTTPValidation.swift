import Foundation

nonisolated enum AnnexHTTPValidation {
    static func error(_ response: AnnexHTTPResponse) -> AnnexTransportError {
        switch response.status {
        case 401:
            let code = (try? JSONDecoder().decode(AnnexJSON.self, from: response.data))?["error"]?.string
            return code == "peer_not_paired" ? .rejected(status: 401, code: code) : .unauthorized
        case 403: return .forbidden
        default:
            // Keep a machine code for classification and plain desktop text for the user.
            // Diagnostics classify this error without recording either string.
            let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data)
            let code = response.status == 404 && body?["code"]?.string == "not_found" && body?["error"]?.string == "content_unavailable"
                ? "not_found" : body?["error"]?.string
            let safe = code.flatMap { $0.count <= 80 && $0.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) ? $0 : nil }
            if response.status == 429 { return .rateLimited(code: safe, retryAfterSeconds: response.retryAfter) }
            let message = body?["message"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .rejected(status: response.status, code: safe, message: message.flatMap {
                $0.isEmpty || $0 == code ? nil : String($0.prefix(500))
            })
        }
    }
}
