import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@Suite(.serialized) struct CompanionDeferredMarkdownTests: Sendable {
    @Test func fallbackStreamsRespectTheCumulativeWorkBudgetAndFinishExactly() async throws {
        // Large fallback parses + oracle checks are synchronous CPU work; keep them off the cooperative pool (#1234).
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue(label: "CompanionDeferredMarkdownTests.budget", qos: .utility).async {
                continuation.resume(with: Result {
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
                })
            }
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

    @Test @MainActor func wireProjectorThroughStorePreservesAppendWitnessAndVisibleProgress() throws {
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        var projector = CompanionChatProjector()
        projector.sessionID = "wire-session"
        store.apply(.timeline(target, items: [], sequence: 0, reset: true, sessionID: projector.sessionID))
        let chunks = (0..<32).map { index in
            "Wire paragraph \(index): **bold** café e\u{301} text. " + String(repeating: "x", count: 80) + (index == 20 ? "\r\n" : "\n\n")
        }
        let counter = DeferredWorkCounter()
        var queue = CompanionDeferredMarkdown.Queue(budget: .init(burst: 0, bytesPerSecond: 65_536, interval: .zero))
        var generations: Set<UUID> = []
        var retained = 0, published = 0, now = Duration.zero
        var expected = ""
        for (index, delta) in chunks.enumerated() {
            let event = AnnexJSON.object([
                "sessionId": .string("wire-session"), "seq": .integer(Int64(index + 1)),
                "type": .string("agent_message_chunk"), "ts": .integer(Int64(1_000 + index)),
                "data": .object(["messageId": .string("wire"), "text": .string(delta),
                                 "subagentId": index == 0 ? .string("helper") : .null])
            ])
            counter.measure {
                projector.apply(event)
                // This is exactly the update shape emitted by CompanionLiveService.
                store.apply(projector.liveUpdate(for: event, target: target, previousSessionID: "wire-session"))
            }
            guard case .message(let message) = store.conversation(for: target).items.first else { Issue.record("Missing projected message"); return }
            expected += delta
            generations.insert(message.streamRevision.generation)
            #expect(message.text.utf8.elementsEqual(expected.utf8))
            #expect(message.timestamp == Date(timeIntervalSince1970: 1))
            #expect(message.subagentID == "helper")
            queue.submit([.init(id: "message:wire", message: message)], sequence: UInt64(index + 1))
            if index > 0, queue.snapshots["message:wire"] != nil { retained += 1 }
            if index == 0 || (index + 1).isMultiple(of: 8) {
                if let delay = queue.delay(at: now) { now += delay }
                let rendered = queue.renderNext(at: now)
                let snapshot = try #require(rendered)
                try check(snapshot)
                #expect(snapshot.text.utf8.elementsEqual(expected.utf8))
                published += 1
            }
        }
        #expect(generations.count == 1)
        #expect(counter.scanned == expected.utf8.count)
        #expect(retained == chunks.count - 1)
        #expect(published > 1)
        let finalEvent = AnnexJSON.object([
            "sessionId": .string("wire-session"), "seq": .integer(33), "type": .string("agent_message"),
            "ts": .integer(9_999), "data": .object(["messageId": .string("wire"), "text": .string("Authoritative replacement")])
        ])
        projector.apply(finalEvent)
        store.apply(projector.liveUpdate(for: finalEvent, target: target, previousSessionID: "wire-session"))
        guard case .message(let finalMessage) = store.conversation(for: target).items.first else { Issue.record("Missing final"); return }
        #expect(!finalMessage.isStreaming && finalMessage.text == "Authoritative replacement")
        #expect(!generations.contains(finalMessage.streamRevision.generation))
        #expect(finalMessage.timestamp == Date(timeIntervalSince1970: 1) && finalMessage.subagentID == "helper")
        print("WIRE_APPEND_PROOF chunks=\(chunks.count) generations=\(generations.count) scanned=\(counter.scanned) L=\(expected.utf8.count) retained=\(retained) published=\(published)")
    }

    @Test @MainActor func finalBeforeWorkerStartupOrPublicationNeverParsesOnTheUIBoundary() throws {
        let id = "message:startup"
        let intent = CompanionStreamRenderIntent()
        let scope = CompanionStreamRenderIntent.Scope(target: .init(hostID: "h", projectID: "p", agentID: "a"), sessionID: "s")
        let initial = CompanionMessage(id: "startup", role: .assistant, text: "Initial **prefix**.", isStreaming: true)
        let final = CompanionMessage(id: "startup", role: .assistant, text: "Final **complete** reply.", isStreaming: false)
        let uiWork = DeferredWorkCounter()
        // Hold startup: there is no actor acknowledgment or published requestedIDs.
        intent.beginFrame(scope: scope)
        let firstWindow = uiWork.measure {
            CompanionTimelineWindow(rows: [.item(.message(initial))], limit: 10, deferred: .init(), intent: intent)
        }
        let initialRequests = intent.endFrame()
        #expect(initialRequests.count == 1)
        #expect(firstWindow.entries.first?.id == id)
        intent.beginFrame(scope: scope)
        let finalWindow = uiWork.measure {
            CompanionTimelineWindow(rows: [.item(.message(final))], limit: 10, deferred: .init(), intent: intent)
        }
        let finalRequests = intent.endFrame()
        #expect(uiWork.parsed == 0)
        guard case .slice(_, let pending) = finalWindow.entries.last else { Issue.record("Missing pending final"); return }
        #expect(pending.blocks.isEmpty && pending.awaitingUpdate && pending.isLast)
        #expect(finalRequests.count == 1)
        let finalRequest = try #require(finalRequests.first)
        #expect(finalRequest.key.source == final.streamRevision && !finalRequest.key.streaming)
        // Start the captured initial job late, and hold its publication until after the
        // final upsert. Its acknowledgment cannot release the synchronous reservation.
        var worker = CompanionDeferredMarkdown.Queue()
        worker.submit(initialRequests, sequence: 1)
        let initialRender = worker.renderNext(at: .zero)
        _ = try #require(initialRender)
        intent.beginFrame(scope: scope)
        let lateInitialWindow = uiWork.measure {
            CompanionTimelineWindow(rows: [.item(.message(final))], limit: 10, deferred: worker.presentation, intent: intent)
        }
        let stillFinal = intent.endFrame()
        #expect(uiWork.parsed == 0)
        guard case .slice(_, let stillPending) = lateInitialWindow.entries.last else { Issue.record("Missing final reservation"); return }
        #expect(stillPending.blocks.isEmpty && stillPending.awaitingUpdate)
        #expect(stillFinal.first?.key == finalRequest.key)
        worker.submit(stillFinal, sequence: 2)
        let finalRender = worker.renderNext(at: .seconds(1))
        let receipt = try #require(finalRender)
        try check(receipt)
        intent.beginFrame(scope: scope)
        let completed = uiWork.measure {
            CompanionTimelineWindow(rows: [.item(.message(final))], limit: 10, deferred: worker.presentation, intent: intent)
        }
        _ = intent.endFrame()
        #expect(uiWork.parsed == 0)
        guard case .slice(_, let complete) = completed.entries.last else { Issue.record("Missing completed final"); return }
        #expect(!complete.awaitingUpdate && complete.blocks == receipt.slices.last?.blocks)
    }

    @Test @MainActor func synchronousIntentIsScopedAndDropsRowsNoLongerPrepared() {
        let intent = CompanionStreamRenderIntent()
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let scope = CompanionStreamRenderIntent.Scope(target: target, sessionID: "s")
        var message = CompanionMessage(id: "m", role: .assistant, text: "stream", isStreaming: true)
        intent.beginFrame(scope: scope)
        #expect(intent.reserve(id: "m", message: message))
        #expect(intent.endFrame().count == 1)
        message.isStreaming = false
        intent.beginFrame(scope: scope)
        #expect(intent.reserve(id: "m", message: message), "A final keeps its reservation without an acknowledgment")
        #expect(intent.endFrame().first?.key.streaming == false)
        intent.beginFrame(scope: scope)
        #expect(intent.endFrame().isEmpty)
        intent.beginFrame(scope: scope)
        #expect(!intent.reserve(id: "m", message: message), "Hidden rows no longer retain deferred source values")
        _ = intent.endFrame()
        message.isStreaming = true
        intent.beginFrame(scope: scope)
        #expect(intent.reserve(id: "m", message: message))
        _ = intent.endFrame()
        message.isStreaming = false
        intent.beginFrame(scope: .init(target: target, sessionID: "next-session"))
        #expect(!intent.reserve(id: "m", message: message))
        _ = intent.endFrame()
    }

    @Test @MainActor func newSessionFinalSettlesWithOnlyThePreviousSessionsRequestedPresentation() throws {
        let id = "message:session-reuse"
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let s1 = CompanionStreamRenderIntent.Scope(target: target, sessionID: "S1")
        let s2 = CompanionStreamRenderIntent.Scope(target: target, sessionID: "S2")
        let intent = CompanionStreamRenderIntent()
        let first = CompanionMessage(id: "session-reuse", role: .assistant, text: "S1 partial", isStreaming: true)
        let final = CompanionMessage(id: "session-reuse", role: .assistant, text: "S2 **complete** reply.", isStreaming: false)
        #expect(first.streamRevision.generation != final.streamRevision.generation)
        intent.beginFrame(scope: s1)
        _ = CompanionTimelineWindow(rows: [.item(.message(first))], limit: 10, deferred: .init(), intent: intent)
        let firstRequests = intent.endFrame()
        var oldWorker = CompanionDeferredMarkdown.Queue()
        oldWorker.submit(firstRequests, sequence: 1)
        #expect(oldWorker.presentation.requestedIDs.contains(id))
        // Carry the REAL requested presentation into S2. No S2 input is streaming,
        // and its empty worker never publishes an update. The binding remains S1.
        let unchangedBinding = CompanionDeferredMarkdown.ScopedPresentation(scope: s1, value: oldWorker.presentation)
        for _ in 0..<2 {
            let consumed = intent.beginFrame(scope: s2, receipt: unchangedBinding)
            let window = CompanionTimelineWindow(rows: [.item(.message(final))], limit: 10, deferred: consumed, intent: intent)
            let requests = intent.endFrame()
            #expect(consumed.requestedIDs.isEmpty && consumed.snapshots.isEmpty)
            #expect(requests.isEmpty)
            guard case .slice(_, let settled) = window.entries.last else { Issue.record("Missing S2 final row"); return }
            #expect(!settled.awaitingUpdate)
            #expect(settled.blocks == CompanionMarkdown.parse(final.text).blocks)
            #expect(try streamingBlockBytes(settled.blocks) == streamingBlockBytes(CompanionMarkdown.parse(final.text).blocks))
        }
        // A late S1 publication is also fenced even if it contains a parsed snapshot.
        let oldRender = oldWorker.renderNext(at: .zero)
        let oldSnapshot = try #require(oldRender)
        let late = CompanionDeferredMarkdown.ScopedPresentation(scope: s1, value: oldWorker.presentation)
        let consumed = intent.beginFrame(scope: s2, receipt: late)
        let window = CompanionTimelineWindow(rows: [.item(.message(final))], limit: 10, deferred: consumed, intent: intent)
        #expect(intent.endFrame().isEmpty)
        guard case .slice(_, let settled) = window.entries.last else { Issue.record("Missing S2 after late S1"); return }
        #expect(!settled.awaitingUpdate && settled.blocks == CompanionMarkdown.parse(final.text).blocks)
        // The fence must also keep a matching receipt: dropping all presentations would
        // otherwise pass the cross-session checks while stalling every live stream.
        let matching = intent.beginFrame(scope: s1, receipt: late)
        let uiWork = DeferredWorkCounter()
        let matchingWindow = uiWork.measure {
            CompanionTimelineWindow(rows: [.item(.message(first))], limit: 10, deferred: matching, intent: intent)
        }
        _ = intent.endFrame()
        guard case .slice(_, let visible) = matchingWindow.entries.last else { Issue.record("Missing matching receipt"); return }
        #expect(uiWork.parsed == 0)
        #expect(!visible.awaitingUpdate && visible.blocks == oldSnapshot.slices.last?.blocks)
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
