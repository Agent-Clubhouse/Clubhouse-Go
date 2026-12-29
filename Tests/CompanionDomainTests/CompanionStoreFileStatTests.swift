import Foundation
import AnnexTestSupport
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite @MainActor struct CompanionStoreFileStatTests {
    /// Single-lease tests hold the reply itself when they need a race. Advance a private
    /// clock for each batch, yielding once so cancellation can still reach the worker.
    private static func batchClock() -> AnnexClock {
        let time = AnnexManualClock()
        return AnnexClock(now: time.clock.now, sleep: { @concurrent delay in
            await Task.yield()
            try Task.checkCancellation()
            #expect(delay == .milliseconds(150))
            time.advance(by: delay)
        }, monotonicNow: time.clock.monotonicNow)
    }

    private func fixture(clock: AnnexClock = batchClock()) async -> (CompanionStore, StatService, CompanionTarget) {
        let service = StatService()
        let store = CompanionStore(service: service, clock: clock)
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        let target = CompanionPreviewService.target
        await store.load(target)
        return (store, service, target)
    }

    @Test(arguments: ["Write", "apply_patch", "NotebookEdit"])
    func completedWriteRechecksAnEarlierMissingPathOnItsLaterMention(_ toolName: String) async throws {
        let (store, service, target) = await fixture()
        let path = "/Volumes/Sample/Workspace/.clubhouse/agents/Sample-Helper/sample-page.html"
        service.rules = .init(anyPath: true)
        await store.load(target, force: true)
        let scope = try #require(store.fileStatScope(for: target))
        var write = CompanionTool(id: "write", name: toolName, summary: "Create sample page", output: nil, state: .running,
                                  images: [.file(path)], kind: .edit)
        store.apply(.upsert(target, .tool(write), sequence: nil))
        service.missingPaths.insert(path)
        await store.requestFileStats([path, "sample.md"], in: scope)
        #expect(!store.confirmedFilePaths(in: scope).contains(path))
        #expect(store.confirmedFilePaths(in: scope).contains("sample.md"))
        service.missingPaths.remove(path)
        write.state = .completed
        store.apply(.upsert(target, .tool(write), sequence: nil))
        let message = CompanionMessage(id: "later", role: .assistant, text: "Here is the file:\n\n\(path)")
        store.apply(.upsert(target, .message(message), sequence: nil))
        let references = CompanionContentReference.references(in: .message(message))
        await store.requestFileStats(references.flatMap { $0.statPaths() }, in: scope)
        #expect(store.confirmedFilePaths(in: scope).contains(path))
        #expect(service.requests.count == 2)
        #expect(service.requests.last == [path], "Already confirmed files must not be fetched again")
        await store.requestFileStats([path], in: scope)
        #expect(service.requests.count == 2, "Re-rendering and scrolling must still reuse answers")
        store.shutdown()
    }

    @Test(arguments: ["history", "timeline", "reset", "reset-without-tool"], [false, true])
    func authoritativeRecoveryRechecksPendingWriteWithoutItsCompletionEvent(_ recovery: String, _ missingPredatesTool: Bool) async throws {
        let (store, service, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        let path = "created-after-stat.md"
        var tool = CompanionTool(id: "lost-completion", name: "apply_patch", summary: "Create file", output: nil,
                                 state: .running, images: [.file(path)])
        service.missingPaths.insert(path)
        if missingPredatesTool { await store.requestFileStats([path], in: scope) }
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        await store.requestFileStats([path], in: scope)
        #expect(!store.confirmedFilePaths(in: scope).contains(path))
        await store.requestFileStats([path], in: scope)
        let beforeRecovery = missingPredatesTool ? 2 : 1
        #expect(service.requests.count == beforeRecovery, "A running write changes the generation once; re-rendering does not retry")
        service.missingPaths.remove(path)
        tool.state = .completed
        let mention = CompanionTimelineItem.message(.init(id: "later", role: .assistant, text: path))
        let items: [CompanionTimelineItem] = recovery == "reset-without-tool" && !missingPredatesTool ? [mention] : [.tool(tool), mention]
        // Deliberately never deliver a completed-tool upsert.
        if recovery == "history" {
            service.items = items
            await store.load(target, force: true)
        } else {
            store.apply(.timeline(target, items: items, sequence: 10, reset: recovery.hasPrefix("reset"), sessionID: service.sessionID))
        }
        #expect(store.fileStatScope(for: target) == scope, "Recovery must exercise the same-session cache")
        await store.requestFileStats([path], in: scope)
        #expect(store.confirmedFilePaths(in: scope).contains(path), "Authoritative recovery must retire the pre-write missing result")
        #expect(service.requests.count == beforeRecovery + 1)
        store.shutdown()
    }

    @Test(arguments: ["history", "timeline", "reset"], [false, true])
    func authoritativeRecoveryFencesHeldPreWriteMissWhenTheToolDisappears(_ recovery: String, _ toolStartsAfterLookup: Bool) async throws {
        let (store, service, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        let path = "created-after-held-stat.md", other = "existing.md", oldMissing = "missing.md"
        await store.requestFileStats([oldMissing, "already-confirmed.md"], in: scope)
        let tool = CompanionTool(id: "dropped-write", name: "apply_patch", summary: "Create file", output: nil,
                                 state: .running, images: [.file(path)])
        if !toolStartsAfterLookup { store.apply(.upsert(target, .tool(tool), sequence: nil)) }
        service.suspended = true
        let mountedRows = Task { await store.requestFileStats([path, other], in: scope) }
        await service.waitForHeldRequest()
        if toolStartsAfterLookup { store.apply(.upsert(target, .tool(tool), sequence: nil)) }
        let mentions: [CompanionTimelineItem] = [.message(.init(id: "retained-row", role: .assistant, text: path + " " + other))]
        // The authoritative replacement omits the tool entirely; no completion is delivered.
        if recovery == "history" {
            service.items = mentions
            await store.load(target, force: true)
        } else {
            store.apply(.timeline(target, items: mentions, sequence: 10, reset: recovery == "reset", sessionID: service.sessionID))
        }
        #expect(store.fileStatScope(for: target) == scope)
        service.suspended = false
        service.reply?.resume(returning: [other]); service.reply = nil
        await mountedRows.value
        #expect(store.confirmedFilePaths(in: scope) == [path, other, "already-confirmed.md"], "The mounted lease must progress without a second request or remount")
        #expect(service.requests.filter { $0.contains(path) }.count == 2, "The pre-write miss must be fenced and freshly checked")
        #expect(service.requests.filter { $0.contains(other) }.count == 1, "A retired positive reply is good news and must not be fetched again")
        await store.requestFileStats([oldMissing, "already-confirmed.md"], in: scope)
        #expect(service.requests.filter { $0.contains(oldMissing) }.count == 2, "An older miss is rechecked once in the new generation")
        await store.requestFileStats([oldMissing], in: scope)
        #expect(service.requests.filter { $0.contains(oldMissing) }.count == 2, "The same generation never retries a missing answer")
        #expect(service.requests.filter { $0.contains("already-confirmed.md") }.count == 1, "Confirmed positives survive replacement without another stat")
        store.shutdown()
    }

    @Test(arguments: ["live-upsert", "timeline"], [false, true])
    func liveToolProgressDoesNotRetireHeldStatsOrStarveConfirmedFiles(_ route: String, _ missingWhileRunning: Bool) async throws {
        let (store, service, target) = await fixture()
        var projector = CompanionChatProjector()
        let path = "progress.md"
        func event(_ type: String, _ seq: Int64, _ data: [String: AnnexJSON]) -> AnnexJSON {
            .object(["sessionId": .string(service.sessionID), "seq": .integer(seq), "type": .string(type), "data": .object(data)])
        }
        let start = event("tool_call", 1, ["toolCallId": .string("working"), "toolName": .string("Write"), "status": .string("in_progress"), "rawOutput": .string("`" + path + "`"), "locations": .array([.object(["path": .string(path)])])])
        projector.apply(start)
        #expect(projector.items.flatMap { CompanionContentReference.references(in: $0) }.contains(.file(path)), "The projected tool must itself reference the file")
        if route == "timeline" {
            store.apply(.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: false, sessionID: projector.sessionID))
        } else {
            let liveStart = projector.liveUpdate(for: start, target: target, previousSessionID: service.sessionID)
            if case .upsert(_, .tool, _, _) = liveStart {} else { Issue.record("Live tool_call must exercise the .upsert path") }
            store.apply(liveStart)
        }
        let scope = try #require(store.fileStatScope(for: target))
        service.suspended = true
        var mountedFinished = false
        let mounted = Task { await store.requestFileStats([path], in: scope); mountedFinished = true }
        await service.waitForHeldRequest()
        #expect(store.confirmedFilePaths(in: scope).isEmpty)
        for wave in 0..<3 {
            for update in 0..<3 {
                let seq = Int64(2 + wave * 3 + update)
                let progress = event("tool_call_update", seq, ["toolCallId": .string("working"), "status": .string("in_progress"), "title": .string("Progress \(seq)")])
                projector.apply(progress)
                if route == "timeline" {
                    store.apply(.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: false, sessionID: projector.sessionID))
                } else {
                    let liveUpdate = projector.liveUpdate(for: progress, target: target, previousSessionID: service.sessionID)
                    if case .upsert(_, .tool, _, _) = liveUpdate {} else { Issue.record("Live tool_call_update must exercise the .upsert path") }
                    store.apply(liveUpdate)
                }
            }
            service.reply?.resume(returning: missingWhileRunning ? [] : [path]); service.reply = nil
            while service.reply == nil && !mountedFinished { await Task.yield() }
            if mountedFinished { break }
        }
        service.suspended = false
        service.reply?.resume(returning: [path]); service.reply = nil
        await mounted.value
        #expect(service.requests.count == 1, "Progress updates must not cause one stat per round trip")
        if missingWhileRunning {
            #expect(!store.confirmedFilePaths(in: scope).contains(path))
            let completed = event("tool_call_update", 20, ["toolCallId": .string("working"), "status": .string("completed")])
            projector.apply(completed)
            if route == "timeline" {
                store.apply(.timeline(target, items: projector.items, sequence: projector.lastSequence, reset: false, sessionID: projector.sessionID))
            } else {
                let liveCompleted = projector.liveUpdate(for: completed, target: target, previousSessionID: service.sessionID)
                if case .upsert(_, .tool, _, _) = liveCompleted {} else { Issue.record("Live tool completion must exercise the .upsert path") }
                store.apply(liveCompleted)
            }
            await store.requestFileStats([path], in: scope)
            #expect(service.requests.count == 2, "Only completion permits the missing path's one fresh lookup")
        }
        #expect(store.confirmedFilePaths(in: scope).contains(path), "Live progress cannot starve good news")
        store.shutdown()
    }

    @Test func repeatedReplacementsAndMissingRepliesHaveABoundedRequestBudget() async throws {
        let (store, service, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        let path = "repeated-missing.md"
        service.suspended = true
        var finished = false
        let mounted = Task { await store.requestFileStats([path], in: scope); finished = true }
        await service.waitForHeldRequest()
        for sequence in 1...8 {
            store.apply(.timeline(target, items: [.message(.init(id: "replacement-\(sequence)", role: .assistant, text: path))],
                                  sequence: sequence, reset: true, sessionID: service.sessionID))
            service.reply?.resume(returning: []); service.reply = nil
            while service.reply == nil && !finished && service.requests.count < 3 { await Task.yield() }
            if finished || service.requests.count >= 3 { break }
        }
        mounted.cancel() // capped demand remains mounted until its wake or explicit cancellation
        service.suspended = false
        service.reply?.resume(returning: []); service.reply = nil
        await mounted.value
        #expect(service.requests.count == 3, "Replacement/missing interleaving must not create round-trip-rate stats")
        #expect(store.confirmedFilePaths(in: scope).isEmpty)
        store.shutdown()
    }

    @Test func referenceLossThenAuthoritativeDropCannotMakeAHeldMissDurable() async throws {
        let (store, service, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        let path = "lost-reference.md"
        var tool = CompanionTool(id: "reference-loss", name: "Write", summary: "Working", output: "`" + path + "`", state: .running)
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        service.suspended = true
        let mounted = Task { await store.requestFileStats([path], in: scope) }
        await service.waitForHeldRequest()
        tool.output = "Writing is still in progress"
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        service.suspended = false
        service.missingPaths.insert(path)
        service.reply?.resume(returning: []); service.reply = nil
        await mounted.value
        #expect(!store.confirmedFilePaths(in: scope).contains(path))
        service.missingPaths.remove(path)
        store.apply(.timeline(target, items: [.message(.init(id: "later-after-drop", role: .assistant, text: path))],
                              sequence: 20, reset: true, sessionID: service.sessionID))
        await store.requestFileStats([path], in: scope)
        #expect(store.confirmedFilePaths(in: scope).contains(path), "A lost running-tool reference cannot leave a durable missing result")
        #expect(service.requests.count <= 3)
        store.shutdown()
    }

    @Test(arguments: [false, true])
    func cappedMountedDemandWakesWithoutAnotherGenerationOrRequest(_ cancelBeforeWake: Bool) async throws {
        let time = AnnexManualClock()
        let (store, service, target) = await fixture(clock: time.clock)
        defer { store.shutdown() }
        let scope = try #require(store.fileStatScope(for: target))
        let path = "cooldown.md"
        service.missingPaths.insert(path)
        for generation in 1...3 {
            store.apply(.timeline(target, items: [], sequence: generation, reset: true, sessionID: service.sessionID))
            let read = Task { await store.requestFileStats([path], in: scope) }
            await time.waitForSleepers(1)
            time.advance(by: .milliseconds(149))
            #expect(time.sleeperCount == 1)
            #expect(service.requests.count == generation - 1)
            time.advance(by: .milliseconds(1))
            try #require(time.sleeperCount == 0)
            await read.value
        }
        #expect(service.requests.count == 3)
        store.apply(.timeline(target, items: [], sequence: 4, reset: true, sessionID: service.sessionID))
        service.missingPaths.remove(path)
        let mounted = Task { await store.requestFileStats([path], in: scope) }
        await time.waitForSleepers(1); time.advance(by: .milliseconds(150))
        await time.waitForSleepers(1) // the one monotonic cooldown wake
        #expect(service.requests.count == 3)
        if cancelBeforeWake { mounted.cancel(); await mounted.value }
        time.advance(by: .seconds(60)) // no new generation and no second request call
        await mounted.value
        #expect(service.requests.count == (cancelBeforeWake ? 3 : 4))
        #expect(store.confirmedFilePaths(in: scope).contains(path) == !cancelBeforeWake)
        #expect(time.sleeperCount == 0)
    }

    @Test func projectedFinalMessageReplacementInvalidatesMissButStreamingAppendDoesNot() async throws {
        let (store, service, target) = await fixture()
        var projector = CompanionChatProjector()
        let path = "replaced.md"
        func message(_ seq: Int64, _ text: String) -> AnnexJSON {
            .object(["sessionId": .string(service.sessionID), "seq": .integer(seq), "type": .string("agent_message"),
                     "data": .object(["messageId": .string("final"), "text": .string(text)])])
        }
        for (seq, text) in [(Int64(1), "First `" + path + "`"), (Int64(2), "First `" + path + "` plus more")] {
            let event = message(seq, text); projector.apply(event)
            store.apply(projector.liveUpdate(for: event, target: target, previousSessionID: service.sessionID))
            let scope = try #require(store.fileStatScope(for: target))
            service.missingPaths.insert(path)
            await store.requestFileStats([path], in: scope)
        }
        #expect(service.requests.count == 1, "Streaming appends retain the same missing generation")
        let replacement = message(3, "Replacement: `" + path + "`")
        projector.apply(replacement)
        store.apply(projector.liveUpdate(for: replacement, target: target, previousSessionID: service.sessionID))
        service.missingPaths.remove(path)
        let scope = try #require(store.fileStatScope(for: target))
        await store.requestFileStats([path], in: scope)
        #expect(service.requests.count == 2)
        #expect(store.confirmedFilePaths(in: scope).contains(path))
        store.shutdown()
    }

    @Test(arguments: [false, true])
    func toolCompletionDoesNotAbandonAnotherVisibleRowsHeldStat(_ cachedMissing: Bool) async throws {
        let (store, service, target) = await fixture(clock: .live)
        let scope = try #require(store.fileStatScope(for: target))
        let path = "created.md", other = "existing.md"
        var tool = CompanionTool(id: "write", name: "apply_patch", summary: "Create file", output: nil,
                                 state: .running, images: [.file(path)])
        if cachedMissing {
            service.missingPaths.insert(path)
            await store.requestFileStats([path], in: scope)
            service.missingPaths.remove(path)
        }
        // This durable negative predates the running tool; a pending write's
        // own negative is provisional and covered by the recovery regression.
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        service.suspended = true
        let writingRow = cachedMissing ? nil : Task { await store.requestFileStats([path], in: scope) }
        let unchangedRow = Task { await store.requestFileStats([other], in: scope) }
        await service.waitForHeldRequest()
        #expect(service.requests.last?.contains(other) == true)
        tool.state = .completed
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        service.suspended = false
        service.reply?.resume(returning: [other]); service.reply = nil
        await unchangedRow.value
        await writingRow?.value
        #expect(store.confirmedFilePaths(in: scope).contains(other), "B's existing view lease must finish without another request or remount")
        #expect(service.requests.filter { $0.contains(other) }.count == 1)
        store.shutdown()
    }

    @Test func completionFencesAnEarlierInflightMissingReply() async throws {
        let (store, service, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        var tool = CompanionTool(id: "patch", name: "apply_patch", summary: "Create sample", output: nil,
                                 state: .running, images: [.file("sample.md")])
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        service.suspended = true
        let earlier = Task { await store.requestFileStats(["sample.md"], in: scope) }
        await service.waitForHeldRequest()
        tool.state = .completed
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        service.suspended = false
        service.reply?.resume(returning: []); service.reply = nil
        await earlier.value
        #expect(store.confirmedFilePaths(in: scope) == ["sample.md"], "The pre-write reply cannot replace the fresh result")
        let count = service.requests.count
        store.apply(.upsert(target, .tool(tool), sequence: nil))
        await store.requestFileStats(["sample.md"], in: scope)
        #expect(service.requests.count == count, "Repeated completion must not re-stat confirmed files")
        store.shutdown()
    }

    @Test func returningToConversationReusesConfirmedAndMissingResults() async throws {
        let (store, service, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        #expect(store.confirmedFilePaths(in: scope).isEmpty) // pending is plain text
        await store.requestFileStats(["sample.md", "missing.md"], in: scope)
        #expect(store.confirmedFilePaths(in: scope) == ["sample.md"])
        let requests = service.requests
        await store.requestFileStats(["sample.md", "missing.md"], in: scope)
        #expect(service.requests == requests) // no request/debounce on navigation return
        store.apply(.upsert(target, .message(.init(id: "stream", role: .assistant, text: "First chunk")), sequence: nil))
        store.apply(.textDelta(target, messageID: "stream", text: " and another chunk", sequence: nil))
        #expect(store.fileStatScope(for: target) == scope)
        await store.requestFileStats(["sample.md"], in: scope)
        #expect(service.requests == requests) // stream chunks never republish/retire stat metadata
        store.shutdown()
    }

    @Test func batchesDeduplicateAndBoundMetadata() async throws {
        let (store, service, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        let paths = (0..<2_010).map { "sample\($0).md" }
        await store.requestFileStats(paths + paths, in: scope)
        #expect(service.requests.count == 10)
        #expect(service.requests.allSatisfy { $0.count <= 200 && Set($0).count == $0.count })
        #expect(service.requests.flatMap { $0 }.count == 2_000)
        store.shutdown()
    }

    @Test(arguments: ["removal", "pairing", "epoch", "rules", "session"])
    func trustChangesInvalidateConfirmedAndInflightResults(_ change: String) async throws {
        let (store, service, target) = await fixture()
        let old = try #require(store.fileStatScope(for: target))
        await store.requestFileStats(["sample.md"], in: old)
        #expect(store.confirmedFilePaths(in: old) == ["sample.md"])
        service.suspended = true
        let pending = Task { await store.requestFileStats(["late.md"], in: old) }
        await service.waitForHeldRequest()
        switch change {
        case "removal":
            let hosts = store.hosts
            store.apply(.hosts([])); store.apply(.hosts(hosts))
        case "pairing": store.invalidateFileStatsForPairing(hostID: target.hostID)
        case "epoch":
            var hosts = store.hosts; hosts[0].controlEpoch = "new-epoch"
            store.apply(.hosts(hosts))
        case "rules": service.rules = .init(anyPath: true); await store.load(target, force: true)
        default: service.sessionID = "different-session"; await store.load(target, force: true)
        }
        service.reply?.resume(returning: ["late.md"]); service.reply = nil
        await pending.value
        service.suspended = false
        #expect(store.confirmedFilePaths(in: old).isEmpty)
        let count = service.requests.count
        await store.requestFileStats(["sample.md"], in: old)
        #expect(service.requests.count == count) // a retired view cannot revive its authority
        let fresh = try #require(store.fileStatScope(for: target))
        #expect(fresh != old)
        await store.requestFileStats(["sample.md"], in: fresh)
        #expect(service.requests.count == count + 1)
        store.shutdown()
    }

    @Test func archivedScopesAreSeparateAndBounded() async throws {
        let (store, _, target) = await fixture()
        let first = try #require(store.fileStatScope(for: target, rules: .init(anyPath: true), sessionID: "a"))
        await store.requestFileStats(["sample.md"], in: first)
        let otherRules = try #require(store.fileStatScope(for: target, rules: .init(windows: true, anyPath: true), sessionID: "a"))
        let otherSession = try #require(store.fileStatScope(for: target, rules: .init(anyPath: true), sessionID: "b"))
        #expect(store.confirmedFilePaths(in: otherRules).isEmpty)
        #expect(store.confirmedFilePaths(in: otherSession).isEmpty)
        for n in 0..<9 {
            let scope = try #require(store.fileStatScope(for: target, rules: .init(), sessionID: "archive\(n)"))
            await store.requestFileStats(["sample.md"], in: scope)
        }
        #expect(store.confirmedFilePaths(in: first).isEmpty) // global scope budget is eight
        store.shutdown()
    }

    @Test func simultaneousRowsShareABatchAndOneCancellationKeepsTheOtherLease() async throws {
        let (store, service, target) = await fixture(clock: .live)
        service.suspended = true
        let scope = try #require(store.fileStatScope(for: target))
        let first = Task { await store.requestFileStats(["aa.md", "bb.md"], in: scope) }
        let second = Task { await store.requestFileStats(["bb.md", "cc.md"], in: scope) }
        await service.waitForHeldRequest()
        #expect(service.requests.count == 1)
        #expect(Set(service.requests[0]) == ["aa.md", "bb.md", "cc.md"])
        first.cancel()
        service.reply?.resume(returning: ["aa.md", "bb.md", "cc.md"]); service.reply = nil
        await first.value; await second.value
        #expect(store.confirmedFilePaths(in: scope).isSuperset(of: ["bb.md", "cc.md"]))
        store.shutdown()
    }

    @Test func hostAndAgentBoundariesCannotReuseConfirmation() async throws {
        let (store, _, target) = await fixture()
        let scope = try #require(store.fileStatScope(for: target))
        await store.requestFileStats(["sample.md"], in: scope)
        var host = store.hosts[0]; host.id = "other-host"
        store.apply(.hosts(store.hosts + [host]))
        for other in [CompanionTarget(hostID: target.hostID, projectID: target.projectID, agentID: "other-agent"),
                      CompanionTarget(hostID: host.id, projectID: target.projectID, agentID: target.agentID)] {
            let otherScope = try #require(store.fileStatScope(for: other))
            #expect(store.confirmedFilePaths(in: otherScope).isEmpty)
        }
        store.shutdown()
    }

    @Test func pairingSuspendsAdmissionAndOtherHostsKeepTheirConfirmation() async throws {
        let (store, service, target) = await fixture()
        let original = try #require(store.fileStatScope(for: target))
        await store.requestFileStats(["sample.md"], in: original)
        var other = store.hosts[0]; other.id = "other-host"
        store.apply(.hosts(store.hosts + [other]))
        store.invalidateFileStatsForPairing(hostID: other.id, inProgress: true)
        #expect(store.confirmedFilePaths(in: original) == ["sample.md"])
        store.invalidateFileStatsForPairing(hostID: target.hostID, inProgress: true)
        #expect(store.fileStatScope(for: target) == nil)
        let requests = service.requests
        await store.requestFileStats(["sample.md"], in: original)
        #expect(service.requests == requests)
        store.invalidateFileStatsForPairing(hostID: target.hostID)
        let fresh = try #require(store.fileStatScope(for: target))
        #expect(fresh != original)
        #expect(store.confirmedFilePaths(in: fresh).isEmpty)
        store.shutdown()
    }

    @Test func canceledViewCannotPublishALateResponse() async throws {
        let (store, service, target) = await fixture()
        service.suspended = true
        let scope = try #require(store.fileStatScope(for: target))
        let request = Task { await store.requestFileStats(["sample.md"], in: scope) }
        await service.waitForHeldRequest()
        request.cancel()
        // Deliberately non-cooperative transport: cancellation must still reject this result.
        service.reply?.resume(returning: ["sample.md"]); service.reply = nil
        await request.value
        #expect(store.confirmedFilePaths(in: scope).isEmpty)
        service.suspended = false
        await store.requestFileStats(["sample.md"], in: scope)
        #expect(store.confirmedFilePaths(in: scope) == ["sample.md"])
        store.shutdown()
    }
}

@MainActor private final class StatService: CompanionService {
    var rules = CompanionFileLinkRules()
    var sessionID = "sample-session"
    var items: [CompanionTimelineItem] = []
    var requests: [[String]] = []
    var suspended = false
    var missingPaths = Set<String>()
    var reply: CheckedContinuation<Set<String>, Never>?
    // The first suspended request can arrive before or after the test starts waiting for it.
    private var waiter: CheckedContinuation<Void, Never>?
    func waitForHeldRequest() async {
        if reply == nil { await withCheckedContinuation { waiter = $0 } }
    }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { .init(items: items, sessionID: sessionID, fileLinkRules: rules) }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> {
        requests.append(paths)
        if suspended {
            return await withCheckedContinuation {
                reply = $0
                waiter?.resume()
                waiter = nil
            }
        }
        return Set(paths.filter { $0 != "missing.md" && !missingPaths.contains($0) })
    }
}
