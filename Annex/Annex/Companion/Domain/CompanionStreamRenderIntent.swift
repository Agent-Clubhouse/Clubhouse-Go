import Foundation

/// Synchronous reservation at the UI's row-preparation boundary. Its value-only frame
/// must exist before the asynchronous worker can acknowledge any input.
nonisolated final class CompanionStreamRenderIntent: @unchecked Sendable {
    nonisolated deinit {}
    struct Scope: Sendable, Equatable {
        var target: CompanionTarget
        var sessionID: String?
    }
    func beginFrame(scope: Scope) {}
    func reserve(id: String, message: CompanionMessage) -> Bool { false }
    func endFrame() -> [CompanionDeferredMarkdown.Input] { [] }
}
