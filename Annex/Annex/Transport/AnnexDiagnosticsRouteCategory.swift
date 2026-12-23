import Foundation

extension AnnexReadRoute {
    /// Associated IDs, paths, URLs and user-provided strings are intentionally
    /// never bound or inspected. Only this flat allowlisted category is admitted.
    var localPerformanceEndpoint: AnnexDetailedPerformanceRecord.Endpoint {
        switch self {
        case .projects, .agents: .catalog
        case .chat, .chatSessions, .chatHistory, .chatTail, .sessions, .transcript: .history
        case .agentState: .agentState
        default: .other
        }
    }
}
