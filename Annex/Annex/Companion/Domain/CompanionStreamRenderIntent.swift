import Foundation

/// Synchronous reservation at the UI's row-preparation boundary. Its value-only frame
/// must exist before the asynchronous worker can acknowledge any input.
nonisolated final class CompanionStreamRenderIntent: @unchecked Sendable {
    nonisolated deinit {}
    struct Scope: Sendable, Equatable {
        var target: CompanionTarget
        var sessionID: String?
    }
    private let lock: NSLock = NSLock()
    private var scope: Scope?
    private var registered: Set<String> = []
    private var inputs: [String: CompanionDeferredMarkdown.Input] = [:]
    private var order: [String] = []

    // The UI serializes complete begin/reserve/end frames. This is non-observable
    // cache storage: registering intent during row preparation publishes no view state.
    @discardableResult
    func beginFrame(scope: Scope, receipt: CompanionDeferredMarkdown.ScopedPresentation = .init()) -> CompanionDeferredMarkdown.Presentation {
        lock.withLock {
            if self.scope != scope { registered = []; self.scope = scope }
            inputs = [:]; order = []
            return receipt.forScope(scope)
        }
    }

    func reserve(id: String, message: CompanionMessage) -> Bool {
        lock.withLock {
            guard message.isStreaming || registered.contains(id) else { return false }
            registered.insert(id)
            if inputs[id] == nil { order.append(id) }
            inputs[id] = .init(id: id, message: message)
            return true
        }
    }

    func endFrame() -> [CompanionDeferredMarkdown.Input] {
        lock.withLock {
            registered.formIntersection(inputs.keys)
            return order.compactMap { inputs[$0] }
        }
    }

    /// Ordered visible row IDs tracked in the latest transcript frame, for direct off-main delta submission (Refs #1252).
    func trackedRowIDs() -> [String] {
        lock.withLock { order }
    }
}
