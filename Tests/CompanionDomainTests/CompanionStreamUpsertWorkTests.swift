import Foundation
import Testing
@testable import CompanionDomain

/// Pins #1098: what a live chunk costs the store doesn't depend on how much history or how many chats there are.
@MainActor struct CompanionStreamUpsertWorkTests {
    private struct Work: Equatable { var items = 0, comparisons = 0, scanned = 0, syncs = 0 }
    private final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private var work = Work()
        func record(_ event: CompanionStreamWork.Event) {
            lock.withLock {
                switch event {
                case .historyItemsRead(let count): work.items += count
                case .messageIDComparison: work.comparisons += 1
                case .scannedBytes(let count): work.scanned += count
                case .conversationSync: work.syncs += 1
                case .parsedBytes, .fallback, .completedToolPathScan: break
                }
            }
        }
        var total: Work { lock.withLock { work } }
    }

    private let chunk = "Streaming **reply** chunk. "

    /// 50 chunks into one chat, as the live service publishes them, measuring only the store.
    private func work(history: Int, otherChats: Int) -> Work {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "streaming")
        let items = (1...history).map { CompanionTimelineItem.message(.init(id: "m\($0)", role: .assistant, text: "Reply \($0)")) }
        store.apply(.timeline(target, items: items, sequence: history, reset: true, sessionID: "session"))
        for other in 0..<otherChats {
            let chat = CompanionTarget(hostID: "host", projectID: "project", agentID: "other-\(other)")
            store.apply(.timeline(chat, items: [items[0]], sequence: 1, reset: true, sessionID: "other"))
            _ = store.conversationState(for: chat)
        }
        var reply = CompanionMessage(id: "live", role: .assistant, text: "", isStreaming: true)
        reply.appendStreamingText(chunk)
        store.apply(.upsert(target, .message(reply), sequence: history + 1))
        _ = store.timelineRows(for: target)
        let meter = Meter()
        for step in 1...50 {
            reply.appendStreamingText(chunk)
            CompanionStreamWork.$record.withValue({ meter.record($0) }) {
                store.apply(.upsert(target, .message(reply), sequence: history + 1 + step))
            }
        }
        #expect(store.conversation(for: target).items.count == history + 1)
        #expect(store.conversationChrome(for: target) == CompanionConversationChrome(store.conversation(for: target)))
        return meter.total
    }

    @Test func aStreamedUpsertCostsTheSameWithMoreHistoryAndMoreChats() {
        let small = work(history: 1_000, otherChats: 0)
        #expect(work(history: 5_000, otherChats: 0) == small)
        #expect(work(history: 1_000, otherChats: 20) == small)
        // One indexed read per chunk, no id walk, no text comparison, and two writes (sequence, then message).
        #expect(small == Work(items: 50, comparisons: 0, scanned: 0, syncs: 100))
    }

    @Test func aWriteThatCannotBeNamedAsOneConversationAsksForEveryOne() {
        let a = CompanionTarget(hostID: "host", projectID: "project", agentID: "a")
        let b = CompanionTarget(hostID: "host", projectID: "project", agentID: "b")
        var conversations = CompanionConversations()
        #expect(conversations.soleWrite == nil, "A whole new value names no conversation")
        conversations[a, default: .init()].isLoading = true
        conversations[a]?.isLoaded = true
        #expect(conversations.soleWrite == a)
        conversations[b, default: .init()].isLoading = true
        #expect(conversations.soleWrite == nil)
        conversations.forgetWrites()
        #expect(conversations.soleWrite == nil)
        conversations[b] = nil
        #expect(conversations.soleWrite == b)
    }
}
