import Foundation

/// Stable names for known CLIs when a desktop omits labels; server choices and custom names remain authoritative.
nonisolated enum CompanionProviderIdentity {
    static func label(_ id: String, reported: String? = nil, short: Bool = false) -> String {
        if let reported, !reported.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           reported != id, !["other", "unknown"].contains(reported.lowercased()) { return reported }
        switch id {
        case "claude-code": return "Claude Code"
        case "codex-cli": return short ? "Codex" : "Codex CLI"
        case "copilot-cli": return short ? "Copilot" : "Copilot CLI"
        case "antigravity-cli": return short ? "Antigravity" : "Antigravity CLI"
        default: return reported.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? id
        }
    }
}

nonisolated enum CompanionSessionHistorySupport: String, Sendable, Equatable { case supported, unsupported }

extension CompanionAgent {
    var nativeSessionHistoryUnavailable: Bool {
        if let sessionHistory { return sessionHistory == .unsupported }
        // The desktop doesn't send `sessionHistory` for quick agents.
        return orchestrator == "antigravity-cli"
    }
    var nativeSessionHistoryMessage: String? {
        guard nativeSessionHistoryUnavailable else { return nil }
        return "Native session history is unavailable for \(CompanionProviderIdentity.label(orchestrator ?? "this provider")). Clubhouse chat records are shown here instead."
    }
}
