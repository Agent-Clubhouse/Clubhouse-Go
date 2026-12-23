import Foundation
import Testing
@testable import CompanionDomain

/// Pure settled/tail split, window-hold and viewport rules (Refs #1313). No hosting or layout.
@MainActor struct CompanionTranscriptSplitTests {
    @Test func testSplitRulesHoldMidTurnToolCompletionAndNeverHidePendingApprovals() {
        let settledMsgs: [CompanionTimelineEntry] = (0..<4).map {
            .row(.item(.message(.init(id: "m-\($0)", role: .assistant, text: "Msg \($0)"))))
        }
        let pendingApproval = CompanionTimelineEntry.row(.item(.approval(
            .init(id: "ap-old", toolName: "Bash", summary: "Approve", title: "Run", detail: nil, resolution: .pending, options: [])
        )))
        let runningTool = CompanionTimelineEntry.row(.item(.tool(
            .init(id: "t-live", name: "Bash", summary: "Running", output: nil, state: .running)
        )))
        let completedTool = CompanionTimelineEntry.row(.item(.tool(
            .init(id: "t-live", name: "Bash", summary: "Done", output: "ok", state: .completed)
        )))
        let streamingReply = CompanionTimelineEntry.row(.item(.message(
            .init(id: "m-stream", role: .assistant, text: "Working...", isStreaming: true)
        )))

        let state = CompanionTranscriptSplitState()
        let target = CompanionPreviewService.target

        // 1. Mid-turn with running tool + streaming reply: pending approval stays in settled (never hidden).
        let step1Entries = settledMsgs + [pendingApproval, runningTool, streamingReply]
        let split1 = CompanionTranscriptSplit.split(step1Entries, target: target, state: state)
        #expect(split1.settled.count + split1.tail.count == step1Entries.count)
        #expect(split1.settled.contains { $0.id == pendingApproval.id }, "Pending approval must stay visible in settled history")
        #expect(split1.tail.map(\.id) == [runningTool.id, streamingReply.id])

        // 2. Running tool completes mid-stream: stays in tail so settled does not rebuild mid-turn.
        let step2Entries = settledMsgs + [pendingApproval, completedTool, streamingReply]
        let split2 = CompanionTranscriptSplit.split(step2Entries, target: target, state: state)
        #expect(split2.settled.map(\.id) == split1.settled.map(\.id), "Completing a live-tail tool mid-stream must keep settled prefix identical")
        #expect(split2.tail.map(\.id) == [completedTool.id, streamingReply.id])
    }

    /// Regression for P1: a still-streaming reply followed by >= 5 non-live entries (e.g. coalesced routed parts)
    /// must stay in `tail` (never enter `settled`, which has `liveSnapshots: nil`) and continue rendering live deltas.
    @Test func testStreamingReplyFollowedBySixNonLiveEntriesStaysInTailAndRendersLiveDeltas() {
        let settledBefore: [CompanionTimelineEntry] = (0..<3).map {
            .row(.item(.message(.init(id: "pre-\($0)", role: .assistant, text: "Before \($0)"))))
        }
        let streamingMsg = CompanionMessage(id: "live-far-back", role: .assistant, text: "Initial live text", isStreaming: true)
        let streamingEntry = CompanionTimelineEntry.slice(
            streamingMsg,
            .init(id: "message:live-far-back", index: 0, isLast: true, continuesBlock: false, blocks: [], awaitingUpdate: false)
        ).structuralNormalized
        let trailingNonLive: [CompanionTimelineEntry] = (0..<6).map { index in
            let routedMsg = CompanionMessage(
                id: "routed-after-\(index)",
                role: .user,
                text: "Routed part \(index)",
                source: "agent",
                routed: [.init(sender: .init(name: "Helper \(index)"), text: "Update \(index)")]
            )
            return .row(.routed(routedMsg, 0))
        }

        let entries = settledBefore + [streamingEntry] + trailingNonLive
        let state = CompanionTranscriptSplitState()
        let split = CompanionTranscriptSplit.split(entries, target: CompanionPreviewService.target, state: state)

        #expect(!split.settled.contains(where: { $0.id == streamingEntry.id }), "A still-streaming slice followed by 6 non-live entries must never enter settled")
        #expect(split.tail.contains(where: { $0.id == streamingEntry.id }), "A still-streaming slice followed by 6 non-live entries must stay in tail")
        #expect(!split.settled.contains(where: { CompanionTranscriptSplit.isLiveTailEntry($0) }), "Zero live entries may ever enter the settled host")
    }

    @Test func testWindowHoldEnforcesHardCapAndResetsOnDisconnectOrUncleanTermination() {
        let target = CompanionPreviewService.target
        let state = CompanionTranscriptSplitState()
        let limit = CompanionTimelineWindow.pageSize

        // Seed 160 rows + 1 streaming reply so window starts at row 11.
        var rows: [CompanionTimelineRow] = (0..<160).map {
            .item(.message(.init(id: "cap-\($0)", role: $0.isMultiple(of: 2) ? .user : .assistant, text: "Row \($0)")))
        }
        rows.append(.item(.message(.init(id: "cap-stream", role: .assistant, text: "Live", isStreaming: true))))

        let initialWindow = CompanionTimelineWindow(rows: rows, limit: limit)
        _ = CompanionTranscriptSplit.split(initialWindow.entries, target: target, state: state, allowsWindowHold: true)
        let heldID = state.activeTurnWindowStartID
        #expect(heldID == initialWindow.entries.first?.id)

        // Appending within hard cap keeps the held start (even when > 5 non-live rows follow the live row).
        for index in 0..<10 {
            rows.append(.item(.tool(.init(id: "cap-tool-\(index)", name: "Bash", summary: "Run", output: "done", state: .completed))))
        }
        #expect(state.retainedWindowStartID(in: rows, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: true) == heldID)

        // Disconnect / recovery (`allowsHold == false`) clears the hold immediately even if the turn never ended cleanly.
        #expect(state.retainedWindowStartID(in: rows, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: false) == nil)
        #expect(state.activeTurnWindowStartID == nil, "Disconnect/recovery must clear activeTurnWindowStartID")

        // Re-engage hold and exceed `maxWindowHoldGrowth`: hard cap must trim even while still streaming.
        _ = CompanionTranscriptSplit.split(initialWindow.entries, target: target, state: state, allowsWindowHold: true)
        #expect(state.activeTurnWindowStartID != nil)
        for index in 10..<(CompanionTranscriptSplitState.maxWindowHoldGrowth + 5) {
            rows.append(.item(.tool(.init(id: "cap-tool-\(index)", name: "Bash", summary: "Run", output: nil, state: .running))))
        }
        #expect(state.retainedWindowStartID(in: rows, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: true) == nil, "Exceeding maxWindowHoldGrowth must trim even if a turn never ends cleanly")
        #expect(state.activeTurnWindowStartID == nil)
    }

    /// Verifies the active-turn window-hold hard cap counts expanded **entries** (including multi-slice
    /// assistant messages), not folded rows, so multi-slice rows followed by notices cannot grow the
    /// mounted entry count far past `shownEntries + maxWindowHoldGrowth`.
    @Test func testWindowHoldEnforcesEntryCapWithMultiSliceRows() {
        let target = CompanionPreviewService.target
        let state = CompanionTranscriptSplitState()
        let limit = CompanionTimelineWindow.pageSize

        // Build ~50 assistant messages each expanding into >= 3 slices (~150 entries total) plus 1 live row.
        let paragraph = String(repeating: "Multi-slice paragraph content for window hold entry cap testing. ", count: 14)
        let multiSliceText = (1...5).map { "Section \($0)\n\n\(paragraph)" }.joined(separator: "\n\n")
        let sampleSlices = CompanionMessageSlices.slices(messageID: "sample", text: multiSliceText, streaming: false)
        #expect(sampleSlices.count >= 3, "Each test message must expand into at least 3 slices")

        let rowCountForBudget = max(1, limit / sampleSlices.count)
        var rows: [CompanionTimelineRow] = (0..<rowCountForBudget).map { index in
            .item(.message(.init(id: "ms-\(index)", role: .assistant, text: multiSliceText)))
        }
        rows.append(.item(.message(.init(id: "ms-live", role: .assistant, text: "Live", isStreaming: true))))

        let initialWindow = CompanionTimelineWindow(rows: rows, limit: limit)
        #expect(initialWindow.entries.count >= limit)
        _ = CompanionTranscriptSplit.split(initialWindow.entries, target: target, state: state, allowsWindowHold: true)
        let heldID = state.activeTurnWindowStartID
        #expect(heldID == initialWindow.entries.first?.id)

        // Append 10 one-entry notices: still within `limit + maxWindowHoldGrowth` entries -> hold stays active.
        for index in 0..<10 {
            rows.append(.item(.notice(id: "ms-notice-\(index)", text: "Notice \(index)")))
        }
        let withinCapWindow = state.buildWindow(
            in: rows, target: target, limit: limit,
            followLatest: true, bookmarkEntryID: nil, allowsHold: true
        )
        #expect(withinCapWindow.entries.first?.id == heldID)
        #expect(state.activeTurnWindowStartID == heldID)
        #expect(!withinCapWindow.didExceedRetainedEntryCap)

        // Append 40 more one-entry notices: row count (~101) is STILL well below `limit + 32` (182),
        // but expanded entry count (~201) exceeds `limit + maxWindowHoldGrowth` -> must trim back to `limit`!
        for index in 10..<50 {
            rows.append(.item(.notice(id: "ms-notice-\(index)", text: "Notice \(index)")))
        }
        #expect(rows.count < limit + CompanionTranscriptSplitState.maxWindowHoldGrowth, "Precondition: folded row count must still be below entry cap to prove entry counting")
        let trimmedWindow = state.buildWindow(
            in: rows, target: target, limit: limit,
            followLatest: true, bookmarkEntryID: nil, allowsHold: true
        )
        #expect(trimmedWindow.didExceedRetainedEntryCap, "Exceeding limit + maxWindowHoldGrowth expanded entries with multi-slice rows must trip the entry cap")
        #expect(state.activeTurnWindowStartID == nil, "Tripping the entry cap must clear activeTurnWindowStartID")
        #expect(trimmedWindow.entries.count <= limit + sampleSlices.count, "Trimmed window must return to the shownEntries budget without splitting a row")
        #expect(trimmedWindow.entries.first?.id != heldID)
    }

    /// Regression: held-window version of `finalBeforeWorkerStartupOrPublicationNeverParsesOnTheUIBoundary`.
    /// When a streaming reply's final text arrives before the deferred Markdown worker has started or
    /// published while an active-turn window hold is engaged, enforcing the entry cap must use the exact
    /// same `deferred` + `intent` view as `CompanionTimelineWindow` and perform 0 main-thread Markdown parses.
    @Test func testHeldWindowFinalBeforeWorkerStartupOrPublicationNeverParsesOnUIBoundary() throws {
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let scope = CompanionStreamRenderIntent.Scope(target: target, sessionID: "held-final-ui-boundary")
        let intent = CompanionStreamRenderIntent()
        let state = CompanionTranscriptSplitState()
        let limit = 10

        let baseRows: [CompanionTimelineRow] = (0..<12).map { index in
            .item(.notice(id: "held-n-\(index)", text: "Settled notice \(index)"))
        }
        let runningTool = CompanionTimelineRow.item(.tool(.init(id: "held-tool", name: "Bash", summary: "run", output: nil, state: .running)))
        let initial = CompanionMessage(id: "held-startup", role: .assistant, text: "Initial **prefix**.", isStreaming: true)
        let final = CompanionMessage(id: "held-startup", role: .assistant, text: String(repeating: "Final **complete** reply with markdown. ", count: 25), isStreaming: false)

        let meter = ParsedByteMeter()

        // Frame 1: streaming turn engages `activeTurnWindowStartID` while worker has not started yet.
        let frame1Rows = baseRows + [runningTool, .item(.message(initial))]
        let frame1Deferred = intent.beginFrame(scope: scope, receipt: .init())
        let frame1Window = meter.measure {
            state.buildWindow(
                in: frame1Rows, target: target, limit: limit,
                followLatest: true, bookmarkEntryID: nil, allowsHold: true,
                deferred: frame1Deferred, intent: intent
            )
        }
        let initialRequests = intent.endFrame()
        #expect(initialRequests.count == 1)
        _ = CompanionTranscriptSplit.split(frame1Window.entries, target: target, state: state, allowsWindowHold: true)
        #expect(state.activeTurnWindowStartID != nil, "Precondition: active turn must engage activeTurnWindowStartID")

        // Frame 2: final non-streaming reply arrives before worker startup/publication while the running
        // tool keeps the turn live (window hold is actively checked).
        meter.reset()
        let frame2Rows = baseRows + [runningTool, .item(.message(final))]
        let frame2Deferred = intent.beginFrame(scope: scope, receipt: .init())
        let frame2Window = meter.measure {
            state.buildWindow(
                in: frame2Rows, target: target, limit: limit,
                followLatest: true, bookmarkEntryID: nil, allowsHold: true,
                deferred: frame2Deferred, intent: intent
            )
        }
        let finalRequests = intent.endFrame()
        #expect(meter.total == 0, "Held-window entry-cap check must never parse a reserved final message on the UI thread before worker publication")
        #expect(finalRequests.count == 1)
        guard case .slice(_, let pending) = frame2Window.entries.last else {
            Issue.record("Expected pending reserved final slice")
            return
        }
        #expect(pending.blocks.isEmpty && pending.awaitingUpdate && pending.isLast)

        // Frame 3: scrolled-up reader (`followLatest == false`) with no live rows still holds the window
        // start while the final reply awaits worker publication — must also perform 0 UI-thread parses.
        meter.reset()
        let frame3Rows = baseRows + [.item(.message(final))]
        let frame3Deferred = intent.beginFrame(scope: scope, receipt: .init())
        let frame3Window = meter.measure {
            state.buildWindow(
                in: frame3Rows, target: target, limit: limit,
                followLatest: false, bookmarkEntryID: nil, allowsHold: true,
                deferred: frame3Deferred, intent: intent
            )
        }
        _ = intent.endFrame()
        #expect(meter.total == 0, "Scrolled-up held window must also never parse a reserved final message on the UI thread")
        guard case .slice(_, let scrolledPending) = frame3Window.entries.last else {
            Issue.record("Expected pending reserved final slice while scrolled up")
            return
        }
        #expect(scrolledPending.blocks.isEmpty && scrolledPending.awaitingUpdate)
    }

    /// Regression: a paused reader whose bookmark equals the held window start (or sits later than a
    /// capped hold) must never lose their bookmarked row when multi-slice rows push the expanded entry
    /// count over `limit + maxWindowHoldGrowth` while folded row count stays under it, and must build in
    /// one pass with zero duplicate `CompanionStreamRenderIntent` requests.
    @Test func testPausedReaderBookmarkEqualToOrAfterHeldEntrySurvivesMultiSliceCapInSinglePass() throws {
        let target = CompanionTarget(hostID: "h", projectID: "p", agentID: "a")
        let scope = CompanionStreamRenderIntent.Scope(target: target, sessionID: "paused-bookmark-cap")
        let limit = CompanionTimelineWindow.pageSize

        let paragraph = String(repeating: "Multi-slice paused bookmark regression text for entry cap testing. ", count: 14)
        let multiSliceText = (1...5).map { "Section \($0)\n\n\(paragraph)" }.joined(separator: "\n\n")
        let sampleSlices = CompanionMessageSlices.slices(messageID: "sample-pb", text: multiSliceText, streaming: false)
        #expect(sampleSlices.count >= 3)

        let rowCountForBudget = max(1, limit / sampleSlices.count)
        let rows: [CompanionTimelineRow] = (0..<rowCountForBudget).map { index in
            .item(.message(.init(id: "pb-\(index)", role: .assistant, text: multiSliceText)))
        }
        let liveFinal = CompanionMessage(id: "pb-live", role: .assistant, text: "Final **reply** awaiting worker.", isStreaming: false)
        let liveStreaming = CompanionMessage(id: "pb-live", role: .assistant, text: "Streaming...", isStreaming: true)

        // Case A: bookmark == held entry, multi-slice rows + notices exceed entry cap while row count < cap.
        let stateA = CompanionTranscriptSplitState()
        let intentA = CompanionStreamRenderIntent()
        let initialRowsA = rows + [.item(.message(liveStreaming))]
        let initialWindowA = CompanionTimelineWindow(rows: initialRowsA, limit: limit)
        _ = CompanionTranscriptSplit.split(initialWindowA.entries, target: target, state: stateA, allowsWindowHold: true)
        let heldID = try #require(stateA.activeTurnWindowStartID)
        #expect(heldID == initialWindowA.entries.first?.id)

        // Reserve streaming message on intentA, then replace with final before worker publication + 50 notices.
        let d0 = intentA.beginFrame(scope: scope, receipt: .init())
        _ = stateA.buildWindow(in: initialRowsA, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: true, deferred: d0, intent: intentA)
        _ = intentA.endFrame()

        let overCapRowsA = rows + (0..<50).map { CompanionTimelineRow.item(.notice(id: "pb-n-\($0)", text: "Notice \($0)")) } + [.item(.message(liveFinal))]
        #expect(overCapRowsA.count < limit + CompanionTranscriptSplitState.maxWindowHoldGrowth, "Precondition: folded row count must stay below cap")
        let meterA = ParsedByteMeter()
        let d1 = intentA.beginFrame(scope: scope, receipt: .init())
        let windowA = meterA.measure {
            stateA.buildWindow(
                in: overCapRowsA, target: target, limit: limit,
                followLatest: false, bookmarkEntryID: heldID, allowsHold: true,
                deferred: d1, intent: intentA
            )
        }
        let requestsA = intentA.endFrame()
        #expect(windowA.entries.contains(where: { $0.id == heldID }), "Paused reader whose bookmark equals heldID must keep the bookmarked row even when multi-slice entries exceed the hold cap")
        #expect(requestsA.count == 1, "Single-pass window must reserve/request the live message at most once")
        #expect(meterA.total == 0, "Reserved final message must not parse on the UI thread")

        // Case B: heldID is EARLIER than bookmarkEntryID (both in settled history), multi-slice rows push
        // heldID past the hold cap -> hold trims away heldID, while bookmarkEntryID stays in the window in 1 pass.
        let stateB = CompanionTranscriptSplitState()
        let intentB = CompanionStreamRenderIntent()
        _ = CompanionTranscriptSplit.split(initialWindowA.entries, target: target, state: stateB, allowsWindowHold: true)
        let bookmarkRowID = "message:pb-5"
        let dB0 = intentB.beginFrame(scope: scope, receipt: .init())
        _ = stateB.buildWindow(in: initialRowsA, target: target, limit: limit, followLatest: true, bookmarkEntryID: nil, allowsHold: true, deferred: dB0, intent: intentB)
        _ = intentB.endFrame()

        let meterB = ParsedByteMeter()
        let dB1 = intentB.beginFrame(scope: scope, receipt: .init())
        let windowB = meterB.measure {
            stateB.buildWindow(
                in: overCapRowsA, target: target, limit: limit,
                followLatest: false, bookmarkEntryID: bookmarkRowID, allowsHold: true,
                deferred: dB1, intent: intentB
            )
        }
        let requestsB = intentB.endFrame()
        #expect(windowB.didExceedRetainedEntryCap)
        #expect(stateB.activeTurnWindowStartID == nil, "Capped active-turn hold must clear")
        #expect(!windowB.entries.contains(where: { $0.id == heldID }), "Held prefix earlier than bookmark must trim when over entry cap")
        #expect(windowB.entries.contains(where: { $0.id == bookmarkRowID }), "Paused reader's own bookmark row must remain in the window when an earlier hold trims")
        #expect(requestsB.count == 1, "Single-pass fallbackRetaining trim must never double-request in CompanionStreamRenderIntent")
        #expect(meterB.total == 0, "Reserved final message must not parse on the UI thread")
    }

    /// Guardrail #2: verifies frozen `statRevision` catches up immediately on quiet settle, disconnect,
    /// error/scope replacement, and chat switch.
    @Test func testFrozenStatRevisionCatchesUpOnDisconnectErrorAndChatSwitch() {
        let targetA = CompanionPreviewService.target
        let targetB = CompanionTarget(hostID: targetA.hostID, projectID: targetA.projectID, agentID: "other-agent")
        let scopeA = CompanionFileStatScope(target: targetA, sessionID: "s1", roots: .init(), epoch: "e1", trust: UUID(), context: .init())
        let scopeReconnect = CompanionFileStatScope(target: targetA, sessionID: "s2", roots: .init(), epoch: "e2", trust: UUID(), context: .init())
        let state = CompanionTranscriptSplitState()

        // While live, statRevision is frozen at its turn-start value (3) even as live revision advances to 7.
        #expect(state.effectiveSettledStatRevision(for: scopeA, current: 3, freeze: true) == 3)
        #expect(state.effectiveSettledStatRevision(for: scopeA, current: 7, freeze: true) == 3)

        // Quiet settle releases the freeze -> returns nil so scopedForSettled forwards live revision (7).
        state.releaseForQuietSettle()
        #expect(state.effectiveSettledStatRevision(for: scopeA, current: 7, freeze: false) == nil)

        // Re-freeze, then simulate disconnect/recovery (`freeze: false`) -> immediate catch-up.
        #expect(state.effectiveSettledStatRevision(for: scopeA, current: 7, freeze: true) == 7)
        #expect(state.effectiveSettledStatRevision(for: scopeA, current: 9, freeze: false) == nil)
        #expect(state.frozenStatRevision == nil)

        // Re-freeze, then simulate reconnect/error with a new statScope -> immediately adopts new scope's revision.
        #expect(state.effectiveSettledStatRevision(for: scopeA, current: 9, freeze: true) == 9)
        #expect(state.effectiveSettledStatRevision(for: scopeReconnect, current: 12, freeze: true) == 12)

        // Chat switch resets splitState -> frozenStatRevision cleared.
        state.reset(for: targetB)
        #expect(state.frozenStatRevision == nil)
        #expect(state.frozenStatScope == nil)
    }

    @Test func onlyRowsMoreThanAScreenAwayDropTheirDrawing() {
        let visibility = CompanionTranscriptViewportVisibility()
        var frames = Dictionary(uniqueKeysWithValues: (0..<10).map { ("row-\($0)", Double($0) * 1_000...Double($0) * 1_000 + 900) })
        func far() -> [Int] { (0..<10).filter { visibility.token(for: "row-\($0)").isFar } }
        func visible() -> [Int] { (0..<10).filter { visibility.token(for: "row-\($0)").isVisible } }
        func scroll(to offset: Double, topInset: Double = 0, bottomInset: Double = 0) {
            visibility.update(frames: frames, metrics: .init(offset: offset, contentHeight: 9_900, containerHeight: 800,
                                                             topInset: topInset, bottomInset: bottomInset))
        }
        #expect(far().isEmpty, "Rows are drawn until they have been measured")

        // The scroll view shows 5,000...5,800, so rows reaching into 4,200...6,600 stay drawn.
        scroll(to: 5_000)
        #expect(far() == [0, 1, 2, 3, 7, 8, 9])
        #expect(visibility.token(for: "group-card").isFar == false, "A row without its own frame stays drawn")

        // Rows 0 and 1 come back when the reader jumps to the top.
        scroll(to: 0)
        #expect(far() == [2, 3, 4, 5, 6, 7, 8, 9])
        #expect(visible() == [0])

        // Rows behind the bars and the keyboard still count as on screen, even with no room left between them.
        scroll(to: 5_000, topInset: 100, bottomInset: 500)
        #expect(far() == [0, 1, 2, 3, 7, 8, 9])
        #expect(visible() == [5])
        scroll(to: 0, topInset: 400, bottomInset: 400)
        #expect(far() == [2, 3, 4, 5, 6, 7, 8, 9])
        #expect(visible() == [5], "With no room to read in, what you were reading stays marked")

        // A layout meanwhile still passes the last position that had room, which is no longer where the transcript is.
        visibility.coveredMetrics = .init(offset: 0, contentHeight: 9_900, containerHeight: 800, topInset: 400, bottomInset: 400)
        scroll(to: 5_000)
        #expect(far() == [2, 3, 4, 5, 6, 7, 8, 9])
        #expect(visible() == [5])
        visibility.coveredMetrics = nil
        scroll(to: 5_000)
        #expect(far() == [0, 1, 2, 3, 7, 8, 9])

        // A row that lost its frame, and every row after a reset, is drawn again.
        frames["row-9"] = nil
        scroll(to: 0)
        #expect(far() == [2, 3, 4, 5, 6, 7, 8])
        visibility.reset()
        #expect(far().isEmpty)
    }
}

private final class ParsedByteMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    var total: Int { lock.withLock { bytes } }
    func reset() { lock.withLock { bytes = 0 } }
    func measure<T>(_ body: () throws -> T) rethrows -> T {
        try CompanionStreamWork.$record.withValue({ event in
            if case .parsedBytes(let count) = event { self.lock.withLock { self.bytes += count } }
        }, operation: body)
    }
}
