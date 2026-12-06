import Foundation

/// A render result belongs to its captured source, which may be an earlier prefix of the live
/// message. The UI keeps that exact snapshot until the next one is ready; it never labels an
/// old parse as the parse of the newest text.
nonisolated enum CompanionDeferredMarkdown {
    struct Input: Sendable {
        struct Key: Sendable, Equatable {
            var id: String
            var source: CompanionStreamRevision
            var streaming: Bool
        }
        var key: Key
        var text: String
        init(id: String, message: CompanionMessage) {
            key = .init(id: id, source: message.streamRevision, streaming: message.isStreaming)
            text = message.text
        }
    }

    struct Snapshot: Sendable, Equatable {
        var key: Input.Key
        var text: String
        var slices: [CompanionMessageSlice]
    }

    /// Single-owner queue, shared by deterministic work tests and the asynchronous UI driver.
    /// The synchronous cache remains available for archives and exact parser-oracle tests.
    struct Queue {
        struct Budget: Sendable {
            var burst: Int = 64 * 1_024
            var bytesPerSecond: Int = 1_024 * 1_024
            var interval: Duration = .milliseconds(50)
        }
        let budget: Budget
        private let cache = CompanionStreamingRenderCache()
        private var pending: [String: Input] = [:]
        private var order: [String] = []
        private var sequence: UInt64?
        private(set) var snapshots: [String: Snapshot] = [:]

        init(budget: Budget = .init()) { self.budget = budget }

        mutating func submit(_ inputs: [Input], sequence: UInt64) {
            if let old = self.sequence, sequence < old { return }
            self.sequence = sequence
            let ids = Set(inputs.map { $0.key.id })
            snapshots = snapshots.filter { ids.contains($0.key) }
            pending = pending.filter { ids.contains($0.key) }
            order.removeAll { !ids.contains($0) }
            for input in inputs {
                let id = input.key.id
                if snapshots[id]?.key.source.generation != input.key.source.generation {
                    snapshots[id] = nil
                }
                if snapshots[id]?.key == input.key { continue }
                if pending[id] == nil { order.append(id) }
                pending[id] = input
            }
        }

        func delay(at now: Duration) -> Duration? { order.isEmpty ? nil : .zero }

        mutating func renderNext(at now: Duration) -> Snapshot? {
            guard let id = order.first, let input = pending.removeValue(forKey: id) else { return nil }
            order.removeFirst()
            let slices = cache.slices(messageID: id, text: input.text, streaming: input.key.streaming,
                                      budget: CompanionMessageSlices.defaultBudget)
            let snapshot = Snapshot(key: input.key, text: input.text, slices: slices)
            snapshots[id] = snapshot
            return snapshot
        }
    }
}
