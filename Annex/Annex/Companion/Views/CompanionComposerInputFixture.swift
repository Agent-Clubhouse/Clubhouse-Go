#if DEBUG
import Foundation
import ClubhouseTransport

/// Opt-in sample-desktop evidence. Records the real encoder, never contacts a host.
@MainActor enum CompanionComposerInputFixture {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--companion-preview-input-controls") }
    private(set) static var refreshFailures = 0
    private static var hasUpdated = false
    private(set) static var commandJSON = "No Dispatcher updates"

    static func read() throws {
        if enabled, hasUpdated, ProcessInfo.processInfo.arguments.contains("--companion-input-behavior-refresh-fails") {
            refreshFailures += 1
            throw CompanionServiceError.unavailable("Sample Behavior refresh failed.")
        }
    }

    static func record(_ update: AnnexDispatcherUpdate, commandID: String) throws {
        guard enabled else { return }
        let command = AnnexCommand(commandID: commandID, epoch: "sample-only", kind: .updateDispatcher(update))
        commandJSON = String(decoding: try command.encoded(), as: UTF8.self)
        hasUpdated = true
    }
}
#endif
