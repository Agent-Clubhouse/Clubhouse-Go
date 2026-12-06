import Foundation
import Testing
@testable import CompanionDomain

@Suite(.serialized) struct CompanionDeferredMarkdownTests {
    @Test func fallbackStreamsRespectTheCumulativeWorkBudgetAndFinishExactly() throws {
        let sources: [(String, String)] = [
            ("open-code", "```swift\n" + String(repeating: "let x = [1, 2, 3]\n", count: 1_600)),
            ("list", String(repeating: "- one **item** with a continuation\n\n", count: 850)),
            ("paragraph", String(repeating: "A **long** paragraph with café and e\u{301}. ", count: 850)),
            ("reference", "Use [later].\n\n" + String(repeating: "Paragraph.\n\n", count: 2_500) + "[later]: https://example.com\n"),
            ("crlf", String(repeating: "A **line**.\r\n\r\n", count: 2_000))
        ]
        for (name, source) in sources {
            let counter = DeferredWorkCounter()
            let budget = CompanionDeferredMarkdown.Queue.Budget(burst: 8_192, bytesPerSecond: 65_536, interval: .zero)
            var queue = CompanionDeferredMarkdown.Queue(budget: budget)
            var message = CompanionMessage(id: name, role: .assistant, text: "", isStreaming: true)
            let sourceBytes = Array(source.utf8)
            var offset = 0, sequence: UInt64 = 0, now = Duration.zero
            var rendered = 0, maxJob = 0
            while offset < sourceBytes.count {
                var end = min(offset + 128, sourceBytes.count)
                while end < sourceBytes.count && sourceBytes[end] & 0xc0 == 0x80 { end -= 1 }
                let delta = String(decoding: sourceBytes[offset..<end], as: UTF8.self)
                counter.measure { message.appendStreamingText(delta) }
                offset = end; sequence += 1
                queue.submit([.init(id: name, message: message)], sequence: sequence)
                let before = counter.parsed
                if let snapshot = counter.measure({ queue.renderNext(at: now) }) {
                    try check(snapshot)
                    rendered += 1; maxJob = max(maxJob, counter.parsed - before)
                }
            }
            #expect(counter.parsed <= budget.burst + maxJob)
            let duringStream = counter.parsed
            message.isStreaming = false; sequence += 1
            queue.submit([.init(id: name, message: message)], sequence: sequence)
            if let delay = queue.delay(at: now) { now += delay }
            let before = counter.parsed
            let final = try #require(counter.measure { queue.renderNext(at: now) })
            maxJob = max(maxJob, counter.parsed - before)
            try check(final)
            #expect(final.text.utf8.elementsEqual(source.utf8))
            #expect(!final.key.streaming)
            #expect(queue.delay(at: now) == nil)
            let seconds = Double(now.components.seconds) + Double(now.components.attoseconds) / 1e18
            #expect(counter.parsed <= budget.burst + Int(seconds * Double(budget.bytesPerSecond)) + maxJob + 1)
            #expect(counter.scanned == sourceBytes.count)
            #expect(rendered > 0)
            print("DEFERRED_PARSE_BENCH kind=\(name) L=\(sourceBytes.count) requests=\(sequence) published=\(rendered + 1) streamParsed=\(duringStream) totalParsed=\(counter.parsed) scanned=\(counter.scanned) elapsed=\(seconds)")
        }
    }

    @Test func replacementAndOutOfOrderSubmissionCannotReuseTheOldSource() throws {
        var queue = CompanionDeferredMarkdown.Queue()
        var message = CompanionMessage(id: "same", role: .assistant, text: "é", isStreaming: true)
        let old = CompanionDeferredMarkdown.Input(id: "same", message: message)
        queue.submit([old], sequence: 1)
        let firstRender = queue.renderNext(at: .zero)
        let first = try #require(firstRender)
        message.text = "e\u{301}"
        let next = CompanionDeferredMarkdown.Input(id: "same", message: message)
        #expect(old.key.source.generation != next.key.source.generation)
        queue.submit([next], sequence: 3)
        #expect(queue.snapshots.isEmpty)
        queue.submit([old], sequence: 2)
        let secondRender = queue.renderNext(at: .seconds(1))
        let second = try #require(secondRender)
        #expect(second.key == next.key)
        #expect(second.text.utf8.elementsEqual(message.text.utf8))
        try check(first); try check(second)
        queue.submit([], sequence: 4)
        #expect(queue.snapshots.isEmpty)
        #expect(queue.delay(at: .seconds(1)) == nil)
    }

    @Test func debtCoalescesToTheLatestInputAndStillRendersAfterTypingStops() throws {
        let budget = CompanionDeferredMarkdown.Queue.Budget(burst: 0, bytesPerSecond: 1_024, interval: .milliseconds(50))
        var queue = CompanionDeferredMarkdown.Queue(budget: budget)
        var message = CompanionMessage(id: "debt", role: .assistant, text: "```\n" + String(repeating: "code\n", count: 150), isStreaming: true)
        queue.submit([.init(id: message.id, message: message)], sequence: 1)
        let firstRender = queue.renderNext(at: .zero)
        let first = try #require(firstRender)
        try check(first)
        for sequence in 2...100 {
            message.appendStreamingText(" more")
            queue.submit([.init(id: message.id, message: message)], sequence: UInt64(sequence))
            let deferred = queue.renderNext(at: .zero)
            #expect(deferred == nil)
        }
        let delay = try #require(queue.delay(at: .zero))
        #expect(delay >= .milliseconds(50))
        let latestRender = queue.renderNext(at: delay)
        let latest = try #require(latestRender)
        #expect(latest.key.source == message.streamRevision)
        #expect(latest.text.utf8.elementsEqual(message.text.utf8))
        try check(latest)
        #expect(queue.delay(at: delay) == nil)
        // Repeating a view submission performs no parse and consumes no new time/budget.
        queue.submit([.init(id: message.id, message: message)], sequence: 101)
        let repeated = queue.renderNext(at: delay)
        #expect(repeated == nil)
    }

    @Test func timelineUsesOnlyMatchingSnapshotsAndKeepsRespondingUntilTheFinalParse() throws {
        let id = "message:m"
        var message = CompanionMessage(id: "m", role: .assistant, text: "one", isStreaming: true)
        let rows: [CompanionTimelineRow] = [.item(.message(message))]
        let pending = CompanionTimelineWindow(rows: rows, limit: 10, deferred: .init())
        guard case .slice(_, let placeholder) = pending.entries.first else { Issue.record("Missing pending row"); return }
        #expect(placeholder.id == id && placeholder.blocks.isEmpty)
        var queue = CompanionDeferredMarkdown.Queue()
        queue.submit([.init(id: id, message: message)], sequence: 1)
        let initialRender = queue.renderNext(at: .zero)
        _ = try #require(initialRender)
        message.appendStreamingText(" two"); message.isStreaming = false
        let finalRows: [CompanionTimelineRow] = [.item(.message(message))]
        let waiting = CompanionTimelineWindow(rows: finalRows, limit: 10, deferred: queue.presentation)
        guard case .slice(_, let oldSlice) = waiting.entries.last else { Issue.record("Missing previous prefix"); return }
        #expect(oldSlice.awaitingUpdate)
        queue.submit([.init(id: id, message: message)], sequence: 2)
        let finalRender = queue.renderNext(at: .seconds(1))
        _ = try #require(finalRender)
        let finished = CompanionTimelineWindow(rows: finalRows, limit: 10, deferred: queue.presentation)
        guard case .slice(_, let finalSlice) = finished.entries.last else { Issue.record("Missing final row"); return }
        #expect(!finalSlice.awaitingUpdate)
        #expect(finalSlice.blocks == CompanionMarkdown.parse(message.text).blocks)
        message.text = "replacement"; message.isStreaming = true
        let replaced = CompanionTimelineWindow(rows: [.item(.message(message))], startingAt: id, deferred: queue.presentation)
        guard case .slice(_, let newPlaceholder) = replaced?.entries.first else { Issue.record("Missing replacement row"); return }
        #expect(newPlaceholder.blocks.isEmpty)
        // Desktop can finish with a replacement/upsert instead of streamFinished.
        // Its new generation remains deferred even before it has any matching snapshot.
        message.isStreaming = false
        queue.submit([.init(id: id, message: message)], sequence: 3)
        #expect(queue.snapshots.isEmpty)
        let finalReplacement = CompanionTimelineWindow(rows: [.item(.message(message))], limit: 10, deferred: queue.presentation)
        guard case .slice(_, let replacementPending) = finalReplacement.entries.first else { Issue.record("Missing final pending row"); return }
        #expect(replacementPending.blocks.isEmpty && replacementPending.awaitingUpdate)
        let replacementRender = queue.renderNext(at: .seconds(2))
        _ = try #require(replacementRender)
        let done = CompanionTimelineWindow(rows: [.item(.message(message))], limit: 10, deferred: queue.presentation)
        guard case .slice(_, let replacedFinal) = done.entries.last else { Issue.record("Missing replaced final"); return }
        #expect(!replacedFinal.awaitingUpdate)
        #expect(replacedFinal.blocks == CompanionMarkdown.parse("replacement").blocks)
    }

    @Test func inboxRetainsOnlyTheLatestSubmissionAndRejectsLateOrClosedWriters() {
        let inbox = CompanionStreamRenderInbox()
        var message = CompanionMessage(id: "m", role: .assistant, text: "1", isStreaming: true)
        #expect(inbox.offer([.init(id: "m", message: message)], sequence: 1))
        for sequence in 2...100 {
            message.appendStreamingText("x")
            #expect(!inbox.offer([.init(id: "m", message: message)], sequence: UInt64(sequence)))
        }
        #expect(!inbox.offer([], sequence: 99))
        #expect(!inbox.releaseIfEmpty())
        let submission = inbox.take()
        #expect(submission?.sequence == 100)
        #expect(submission?.inputs.first?.text == message.text)
        #expect(inbox.take() == nil)
        #expect(inbox.releaseIfEmpty())
        #expect(inbox.offer([], sequence: 101))
        inbox.close()
        #expect(!inbox.offer([], sequence: 102))
        #expect(inbox.take() == nil)
    }

    @Test(.timeLimit(.minutes(1))) func sessionPublishesExactPrefixesAndCancelsDeferredWork() async throws {
        let session = CompanionStreamRenderSession(budget: .init(burst: 0, bytesPerSecond: 1_024 * 1_024, interval: .milliseconds(10)))
        let stream = await session.updates()
        var iterator = stream.makeAsyncIterator()
        var message = CompanionMessage(id: "m", role: .assistant, text: "Use [later].\n", isStreaming: true)
        session.submit([.init(id: "m", message: message)], sequence: 1)
        var first: CompanionDeferredMarkdown.Snapshot?
        while first == nil, let batch = await iterator.next() { first = batch.snapshots["m"] }
        try check(try #require(first))
        for sequence in 2...100 {
            message.appendStreamingText("text ")
            session.submit([.init(id: "m", message: message)], sequence: UInt64(sequence))
        }
        message.appendStreamingText("\n\n[later]: https://example.com\n")
        message.isStreaming = false
        let finalInput = CompanionDeferredMarkdown.Input(id: "m", message: message)
        session.submit([finalInput], sequence: 101)
        var receivedFinal = false
        while let batch = await iterator.next() {
            if let snapshot = batch.snapshots["m"] {
                try check(snapshot)
                if snapshot.key == finalInput.key { receivedFinal = true; break }
            }
        }
        #expect(receivedFinal)
        // Closing retires pending work and ends the subscription. Already-published
        // buffered frames are still exact; writers after close cannot restart the worker.
        message.text = "new generation"; message.isStreaming = true
        session.submit([.init(id: "m", message: message)], sequence: 102)
        await session.close()
        while let batch = await iterator.next() {
            if let snapshot = batch.snapshots["m"] { try check(snapshot) }
        }
        session.submit([finalInput], sequence: 103)
        var closed = await session.updates().makeAsyncIterator()
        let closedResult = await closed.next()
        #expect(closedResult == nil)
    }

    private func check(_ snapshot: CompanionDeferredMarkdown.Snapshot) throws {
        let full = CompanionMarkdown.parse(snapshot.text, streaming: snapshot.key.streaming)
        let groups = CompanionMessageSlices.split(full.blocks, budget: CompanionMessageSlices.defaultBudget)
        let expected = groups.enumerated().map { index, group in
            CompanionMessageSlice(id: index == 0 ? snapshot.key.id : "\(snapshot.key.id)#\(index)",
                index: index, isLast: index == groups.count - 1, continuesBlock: group.continuesBlock, blocks: group.blocks)
        }
        #expect(snapshot.slices == expected)
        #expect(try streamingBlockBytes(snapshot.slices.flatMap(\.blocks)) == streamingBlockBytes(expected.flatMap(\.blocks)))
    }
}

private final class DeferredWorkCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts = (parsed: 0, scanned: 0)
    var parsed: Int { lock.withLock { counts.parsed } }
    var scanned: Int { lock.withLock { counts.scanned } }
    func measure<T>(_ body: () throws -> T) rethrows -> T {
        try CompanionStreamWork.$record.withValue({ event in
            self.lock.withLock {
                switch event {
                case .parsedBytes(let count): self.counts.parsed += count
                case .scannedBytes(let count): self.counts.scanned += count
                default: break
                }
            }
        }, operation: body)
    }
}
