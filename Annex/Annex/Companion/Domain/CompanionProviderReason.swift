enum CompanionProviderReason {
    static func message(_ code: String?) -> String {
        switch code {
        case "agent_running": "Sleep the agent before saving its provider."
        case "agent_stopping": "The computer is still stopping the agent and saving its session."
        case "agent_starting": "Wait for the agent to finish starting, then put it to sleep."
        case "agent_creating": "Wait for the agent to finish being created."
        case "orchestrator_unavailable": "This provider isn't available on the computer."
        case "incompatible_permissions": "The computer cannot preserve the current permission settings with this provider."
        case "incompatible_runtime": "This provider cannot use the selected runtime on the computer."
        case "instructions_not_equivalent": "The providers' native primary instruction files differ or could not be verified."
        case "provider_change_requires_preview": "Use Provider Apply on a computer that supports a checked provider change. A generic settings update cannot switch providers."
        case "session_capture_failed": "The computer could not save the previous session. Resolve that on the computer before changing providers."
        case "stale_state": "The agent or its settings changed. Refresh the preview before saving."
        case "agent_transition_busy": "Another agent operation is in progress. Refresh after it finishes."
        case "resume_unverified", "resume_failed": "Resume is unavailable. No fresh session was started."
        case "agent_not_found": "This agent is no longer available on the computer."
        default: "The computer cannot complete this provider action. Refresh its state or check the computer."
        }
    }
}
