import Foundation

/// A render result belongs to its captured source, which may be an earlier prefix of the live
/// message. The UI keeps that exact snapshot until the next one is ready; it never labels an
/// old parse as the parse of the newest text.
nonisolated enum CompanionDeferredMarkdown {
    struct Input: Sendable {
        struct Key: Sendable, Equatable {
            let id: String
            let source: CompanionStreamRevision
            let streaming: Bool
        }
        let key: Key
        let text: String
        init(id: String, message: CompanionMessage) {
            key = .init(id: id, source: message.streamRevision, streaming: message.isStreaming)
            text = message.text
        }
    }

    struct Snapshot: Sendable, Equatable {
        let key: Input.Key
        let text: String
        let slices: [CompanionMessageSlice]
    }

    struct Presentation: Sendable, Equatable {
        var snapshots: [String: Snapshot] = [:]
        /// Includes an in-flight final source even when replacement invalidated its old
        /// snapshot. Such a row must not escape the budget through the synchronous path.
        var requestedIDs: Set<String> = []
    }

    /// UI receipts carry the scope of the worker that produced them. An empty new
    /// worker need not publish anything to retire a previous session's receipt.
    struct ScopedPresentation: Sendable, Equatable {
        var scope: CompanionStreamRenderIntent.Scope?
        var value: Presentation = .init()

        func forScope(_ scope: CompanionStreamRenderIntent.Scope) -> Presentation {
            self.scope == scope ? value : .init()
        }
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
        private var available: Double
        private var lastRefill = Duration.zero
        private var lastStart: Duration?
        private(set) var snapshots: [String: Snapshot] = [:]
        private var requestedIDs: Set<String> = []
        var presentation: Presentation { .init(snapshots: snapshots, requestedIDs: requestedIDs) }

        init(budget: Budget = .init()) {
            self.budget = Budget(burst: max(0, budget.burst), bytesPerSecond: max(1, budget.bytesPerSecond),
                                 interval: max(.zero, budget.interval))
            available = Double(max(0, budget.burst))
        }

        mutating func submit(_ inputs: [Input], sequence: UInt64) {
            if let old = self.sequence, sequence < old { return }
            self.sequence = sequence
            let ids = Set(inputs.map { $0.key.id })
            requestedIDs = ids
            snapshots = snapshots.filter { ids.contains($0.key) }
            pending = pending.filter { ids.contains($0.key) }
            order.removeAll { !ids.contains($0) }
            for input in inputs {
                let id = input.key.id
                if snapshots[id]?.key.source.generation != input.key.source.generation {
                    snapshots[id] = nil
                }
                if snapshots[id]?.key == input.key {
                    pending[id] = nil; order.removeAll { $0 == id }; continue
                }
                if pending[id] == nil { order.append(id) }
                pending[id] = input
            }
        }

        /// Actual cmark input, from both parser entry points, debits one shared token bucket.
        /// Any foreign-storage UTF-8 prefix copy is charged too, never free scan work.
        /// Admission requires a nonnegative balance, so one non-cancellable cmark invocation
        /// may overdraw it; the next job waits out that exact debt. Therefore cumulative work
        /// is at most burst + rate × elapsed + the largest single admitted job. The minimum
        /// interval coalesces frequent tiny deltas too. Final renders obey the same budget.
        func delay(at now: Duration) -> Duration? {
            guard !order.isEmpty else { return nil }
            let balance = min(Double(budget.burst), available + seconds(max(.zero, now - lastRefill)) * Double(budget.bytesPerSecond))
            let debt = balance < -0.000_001 ? Duration.nanoseconds(Int64(ceil(-balance / Double(budget.bytesPerSecond) * 1e9))) : .zero
            let interval = lastStart.map { max(.zero, $0 + budget.interval - now) } ?? .zero
            return max(debt, interval)
        }

        mutating func renderNext(at now: Duration) -> Snapshot? {
            guard delay(at: now) == .zero, let id = order.first,
                  let input = pending.removeValue(forKey: id) else { return nil }
            order.removeFirst()
            available = min(Double(budget.burst), available + seconds(max(.zero, now - lastRefill)) * Double(budget.bytesPerSecond))
            lastRefill = max(lastRefill, now); lastStart = now
            let meter = CompanionStreamByteMeter()
            let observer = CompanionStreamWork.record
            let slices = CompanionStreamWork.$record.withValue({ event in
                meter.record(event); observer?(event)
            }) {
                cache.slices(messageID: id, text: input.text, streaming: input.key.streaming,
                             budget: CompanionMessageSlices.defaultBudget, revision: input.key.source)
            }
            available -= Double(meter.total)
            let snapshot = Snapshot(key: input.key, text: input.text, slices: slices)
            snapshots[id] = snapshot
            return snapshot
        }

        private func seconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }
    }
}
