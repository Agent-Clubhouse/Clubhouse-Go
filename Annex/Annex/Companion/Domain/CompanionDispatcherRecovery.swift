import Foundation

/// Recovery concerns the paired desktop's visible chat, never its hidden work controller.
struct CompanionDispatcherRecovery: Equatable {
    let target: CompanionTarget
    let name: String
    let hostName: String
    let canInterrupt: Bool
    let canStop: Bool
    let canStartNewChat: Bool
    let unavailableReason: String?

    static let controllerUnavailable = "To restart the Dispatcher or see its history, use Clubhouse on that computer. Restarting isn't the same as stopping or starting a chat."
    static let unknownReset = "Couldn't confirm the new chat. Check this Dispatcher on its computer before doing anything else. Refreshing or reopening won't resend it."
}

struct CompanionDispatcherChatPrompt: Equatable, Identifiable {
    enum Action { case interrupt, stop }
    let id = UUID()
    let action: Action
    let target: CompanionTarget
    let epoch: String
    let sessionID: String
    let name: String
    let hostName: String
    var title: String { action == .interrupt ? "Interrupt this chat turn?" : "Stop this chat session?" }
    var button: String { action == .interrupt ? "Interrupt chat turn" : "Stop chat session" }
    var message: String {
        if action == .interrupt {
            return "Interrupt the current turn in \(name) on \(hostName)? Its conversation stays. Background work isn't restarted."
        }
        return "Stop \(name)'s chat on \(hostName)? Its conversation stays. Wait for it to show Sleeping. Background work isn't restarted."
    }
}
