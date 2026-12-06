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
        let first = try #require(queue.renderNext(at: .zero))
        message.text = "e\u{301}"
        let next = CompanionDeferredMarkdown.Input(id: "same", message: message)
        #expect(old.key.source.generation != next.key.source.generation)
        queue.submit([next], sequence: 3)
        #expect(queue.snapshots.isEmpty)
        queue.submit([old], sequence: 2)
        let second = try #require(queue.renderNext(at: .seconds(1)))
        #expect(second.key == next.key)
        #expect(second.text.utf8.elementsEqual(message.text.utf8))
        try check(first); try check(second)
        queue.submit([], sequence: 4)
        #expect(queue.snapshots.isEmpty)
        #expect(queue.delay(at: .seconds(1)) == nil)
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
