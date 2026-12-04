#if DEBUG
import Foundation
import SwiftUI
import ClubhouseTransport

/// An opt-in, socket-free sample acceptance fixture. Normal demo commands still refuse.
@MainActor enum CompanionChatContextFixture {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--companion-preview-chat-context") }
    static var maximumWidth: CGFloat {
        enabled && ProcessInfo.processInfo.arguments.contains("--companion-chat-controls-se-width") ? 375 : 900
    }
    private static var choices: [CompanionTarget: CompanionSettingsChange.Clearable] = [:]
    private(set) static var commandCount = 0
    private(set) static var commandJSON = "No context updates"
    private(set) static var failedRefreshReads = 0

    static func read(_ settings: CompanionAgentSettings, target: CompanionTarget) throws -> CompanionAgentSettings {
        if commandCount > 0 && ProcessInfo.processInfo.arguments.contains("--companion-chat-context-refresh-fails") {
            failedRefreshReads += 1
            throw CompanionServiceError.unavailable("Sample post-save refresh failed.")
        }
        return applying(to: settings, target: target)
    }

    static func applying(to settings: CompanionAgentSettings, target: CompanionTarget) -> CompanionAgentSettings {
        var settings = settings
        if let choice = choices[target] {
            switch choice {
            case .set(let value): settings.contextWindow?.value = value
            case .clear: settings.contextWindow?.value = nil
            }
        }
        return settings
    }

    static func update(_ change: CompanionSettingsChange, target: CompanionTarget,
                       commandID: String, settings: CompanionAgentSettings) throws -> CompanionAgentSettings {
        var remainder = change
        remainder.contextWindow = nil
        guard enabled, let choice = change.contextWindow, remainder.isEmpty,
              settings.sleeping || target == CompanionPreviewService.dispatcherTarget else {
            throw CompanionServiceError.rejected("Sleep the agent to change context.")
        }
        // Use the real command encoder; UI proof can inspect the exact outgoing field,
        // while the live-service tests verify its actual transport execution.
        let command = AnnexCommand(commandID: commandID, epoch: "sample-only",
                                   kind: .update(.init(agentID: target.agentID, change: change)))
        commandJSON = String(decoding: try command.encoded(), as: UTF8.self)
        commandCount += 1
        // A desktop may normalize a requested choice. Never substitute the tap for
        // this authoritative receipt in the composer, including when refresh fails.
        choices[target] = ProcessInfo.processInfo.arguments.contains("--companion-chat-context-receipt-default") ? .clear : choice
        return applying(to: settings, target: target)
    }
}
#endif
