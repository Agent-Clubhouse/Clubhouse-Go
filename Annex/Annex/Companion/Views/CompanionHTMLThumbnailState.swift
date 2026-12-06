import Foundation
import os

/// Value-only ownership fences. An old completion cannot remove or publish over its replacement.
struct CompanionHTMLThumbnailState {
    struct Result {
        enum Status { case rendered, overCap, failed, rejected }
        var status: Status
        var hash: String?
        var snapshot: Data?
    }
    nonisolated struct Operation: Equatable, Sendable {
        let key: String
        let generation: UUID
        let id = UUID()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }
    private var scope: AnyHashable?
    private var generation = UUID()
    private var results: [String: Result] = [:]
    private var order: [String] = []
    private var pending: [String: Operation] = [:]
    private(set) var revision = 0
    var ready: Set<String> { Set(results.keys) }
    func accepts(_ candidate: AnyHashable) -> Bool { scope == candidate }
    mutating func activate(_ next: AnyHashable?) {
        guard scope != next else { return }
        scope = next; reset()
    }
    mutating func reset() {
        generation = UUID(); results.removeAll(); order.removeAll(); pending.removeAll(); revision += 1
    }
    mutating func cached(_ key: String) -> Result? {
        guard let result = results[key] else { return nil }
        order.removeAll { $0 == key }; order.append(key)
        return result
    }
    mutating func begin(_ key: String) -> Operation? {
        // SwiftUI can replace a cancelled task before its held await unwinds.
        if let previous = pending[key], !previous.cancelled.withLock({ $0 }) { return nil }
        let operation = Operation(key: key, generation: generation)
        pending[key] = operation
        return operation
    }
    func owns(_ operation: Operation) -> Bool {
        operation.generation == generation && pending[operation.key] == operation
    }
    mutating func abandon(_ operation: Operation) {
        guard owns(operation) else { return }
        pending.removeValue(forKey: operation.key)
    }
    @discardableResult mutating func finish(_ operation: Operation, result: Result) -> Bool {
        guard owns(operation) else { return false }
        pending.removeValue(forKey: operation.key)
        order.removeAll { $0 == operation.key }; order.append(operation.key)
        while order.count > 24 { results.removeValue(forKey: order.removeFirst()) }
        results[operation.key] = result
        return true
    }
    mutating func invalidate(_ keys: [String]) {
        for key in keys { results.removeValue(forKey: key) }
        // Every chip task observes the global revision. Release every cancelled request's lease,
        // including unrelated held reads/renders, before replacement tasks can begin.
        pending.removeAll()
        order.removeAll { keys.contains($0) }; revision += 1
    }
    static func completedPaths(in items: [CompanionTimelineItem]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for item in items {
            guard case .tool(let tool) = item, tool.state == .completed else { continue }
            let paths = CompanionContentReference.references(in: item).compactMap { reference -> String? in
                guard case .file(let path) = reference else { return nil }
                return path
            }
            if !paths.isEmpty { result[tool.id] = paths }
        }
        return result
    }
}
