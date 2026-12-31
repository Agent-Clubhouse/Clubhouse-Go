import Foundation
import Testing
@testable import CompanionDomain

@MainActor struct CompanionReadableChatTests {
    private func routed(_ id: String, _ parts: [CompanionRoutedMessagePart], queue: CompanionMessage.QueueState? = nil,
                        delivery: CompanionMessage.Delivery = .confirmed, images: [CompanionMessageImage] = []) -> CompanionTimelineItem {
        .message(.init(id: id, role: .user, text: "raw", delivery: delivery, queueState: queue, source: "mcp", routed: parts, images: images))
    }
    private let short = CompanionRoutedMessagePart(sender: .init(name: "Builder"), text: "Done")
    private func tool(_ id: String, state: CompanionTool.State = .completed, approval: Bool = false) -> CompanionTimelineItem {
        .tool(.init(id: id, name: "Run", summary: "command", state: state, kind: .execute, awaitsApproval: approval))
    }
    @Test func collapsedSummaryRetainsKnownGoneAndQuickSenderIdentityWithoutDuplicateFaces() throws {
        let message = CompanionPreviewService.senderPreview
        guard case .message(let senderMessage) = message else { Issue.record("Missing sender fixture"); return }
        let resolver = CompanionSenderResolver(agents: CompanionPreviewService.hosts(now: .now, dispatcher: true).flatMap(\.allAgents))
        let parts = (0..<4).map { CompanionActivityPart.routed(senderMessage, $0) }
        let avatars = CompanionActivityPart.avatars(parts, resolver: resolver)
        #expect(avatars.map(\.identity.name) == ["Cedar", "Maple", "willow"])
        #expect(avatars.map(\.id) == ["companion-sender-avatar-sender-preview-0", "companion-sender-avatar-sender-preview-1", "companion-sender-avatar-sender-preview-3"])
        #expect(avatars.last?.identity.isQuick == true)
        let gone = CompanionMessage(id: "gone", role: .user, text: "", source: "mcp", routed: [.init(sender: .init(agentID: "removed", name: "Reviewer"), text: "Done")])
        #expect(CompanionActivityPart.avatars([.routed(gone, 0)], resolver: resolver).first?.identity.name == "Reviewer")
    }
    @Test func routedMessagesSeparateToolRunsAndStayInOrder() {
        let rows = CompanionTimelineFolding.rows(for: [tool("a"), routed("b", [short, short]), tool("c", state: .running)])
        #expect(rows.map(\.id) == ["activity:tool:a", "routed:b:0", "routed:b:1", "activity:tool:c"])
        #expect(rows[1...2].allSatisfy { if case .routed = $0 { true } else { false } })
    }
    @Test func longRoutedPartsRemainMessageRows() {
        let rows = CompanionTimelineFolding.rows(for: [routed("b", [.init(sender: .init(name: "Builder"), text: String(repeating: "**long**\n\n", count: 1_000))])])
        let entries = CompanionTimelineEntry.entries(for: rows)
        #expect(entries.count == 1)
        guard case .row(.routed) = entries.first else { Issue.record("Relayed text must remain a message"); return }
    }
    @Test func noticesAndHelperQuestionsKeepTheirOrderedMessageRows() {
        let notice = CompanionRoutedMessagePart(fromClubhouse: true, text: "Helper started")
        let question = CompanionRoutedMessagePart(sender: .init(name: "Builder"), text: "[QUESTION FROM HELPER:Builder] Which branch?")
        let rows = CompanionTimelineFolding.rows(for: [routed("b", [short, notice, short, question, short])])
        #expect(rows.map(\.id) == (0..<5).map { "routed:b:\($0)" })
        #expect(!CompanionTimelineFolding.canCollapse(notice))
        #expect(!CompanionTimelineFolding.canCollapse(question))
    }
    @Test func actionableDeliveriesAndQueuesStayVisible() {
        for queue in [CompanionMessage.QueueState.queued, .dispatching, .failed, .submitted] {
            let rows = CompanionTimelineFolding.rows(for: [tool("a"), routed("b", [short], queue: queue), tool("c")])
            #expect(rows.count == 3)
            #expect(rows[1].id == "message:b")
        }
        for delivery in [CompanionMessage.Delivery.failed("Error"), .uncertain("Unknown"), .sending, .accepted, .uploading(completed: 0, total: 1)] {
            #expect(CompanionTimelineFolding.rows(for: [routed("b", [short], delivery: delivery)])[0].id == "message:b")
        }
    }
    @Test func failureAndPermissionSplitThenRejoinAfterResolution() {
        for item in [tool("b", state: .failed), tool("b", state: .running, approval: true)] {
            let rows = CompanionTimelineFolding.rows(for: [tool("a"), item, tool("c")])
            #expect(rows.count == 3)
            #expect(rows[1].id == "tool:b")
        }
        #expect(CompanionTimelineFolding.rows(for: [tool("a"), tool("b"), tool("c")]).count == 1)
    }
    @Test func attachmentsStayOnTheFirstVisiblePartOfADelivery() {
        let rows = CompanionTimelineFolding.rows(for: [routed("b", [short, short], images: [.init(id: "image")])])
        #expect(rows.map(\.id) == ["routed:b:0", "routed:b:1"])
        guard case .routed(let message, let index) = rows[0] else { Issue.record("Missing message"); return }
        #expect(index == 0 && message.images.count == 1)
    }
    @Test func linkedPendingApprovalKeepsAnOtherwiseRunningToolVisibleAndOpen() {
        for resolution in [CompanionApproval.Resolution.pending, .submitting, .uncertain] {
            let approval = CompanionApproval(id: "permission", toolName: "Run", summary: "Allow?", resolution: resolution, toolCallID: "b")
            let rows = CompanionTimelineFolding.rows(for: [tool("a"), tool("b", state: .running), tool("c"), .approval(approval)])
            guard case .item(.tool(let waiting)) = rows[1] else { Issue.record("Waiting tool was collapsed"); continue }
            #expect(waiting.requiresAttention && waiting.outputOpenByDefault)
            #expect(rows.map(\.id) == ["activity:tool:a", "tool:b", "activity:tool:c", "approval:permission"])
        }
        let resolved = CompanionApproval(id: "permission", toolName: "Run", summary: "Allowed", resolution: .allowed, toolCallID: "b")
        #expect(CompanionTimelineFolding.rows(for: [tool("a"), tool("b"), tool("c"), .approval(resolved)]).count == 2)
        let unlinked = CompanionApproval(id: "permission", toolName: "Run", summary: "Allow?")
        #expect(CompanionTimelineFolding.rows(for: [tool("a"), tool("b"), .approval(unlinked)]).count == 2)
    }
    @Test func finishedEmptyAssistantIsCarriedOnlyBetweenCountableItems() {
        let empty = CompanionTimelineItem.message(.init(id: "empty", role: .assistant, text: ""))
        let rows = CompanionTimelineFolding.rows(for: [tool("a"), empty, tool("b")])
        guard case .activity(let parts) = rows[0] else { Issue.record("Missing activity"); return }
        #expect(parts.map(\.id) == ["tool:a", "message:empty", "tool:b"])
        #expect(CompanionActivityPart.summary(parts) == "2 tool calls")
        #expect(CompanionTimelineFolding.rows(for: [tool("a"), empty]).map(\.id) == ["activity:tool:a", "message:empty"])
        let live = CompanionTimelineItem.message(.init(id: "live", role: .assistant, text: "", isStreaming: true))
        #expect(CompanionTimelineFolding.rows(for: [tool("a"), live, tool("b")]).count == 3)
    }
    @Test func emptyRepliesStayWithTheirHelperOrReturnToTheTimelineInOrder() {
        let a = CompanionTool(id: "a", name: "Run", summary: "", state: .completed, subagentID: "one")
        let b = CompanionTool(id: "b", name: "Run", summary: "", state: .completed, subagentID: "two")
        let c = CompanionTool(id: "c", name: "Run", summary: "", state: .completed, subagentID: "two")
        func blank(_ id: String, _ helper: String) -> CompanionMessage {
            .init(id: id, role: .assistant, text: "", subagentID: helper)
        }
        let first = blank("1", "one"), second = blank("2", "one"), third = blank("3", "two")
        let fourth = blank("4", "two"), fifth = blank("5", "two")
        let rows = CompanionTimelineFolding.rows(for: [
            .tool(a), .message(first), .message(second), .message(third), .tool(b), .message(fourth), .message(fifth), .tool(c)
        ])
        #expect(rows == [
            .activity([.tool(a)]), .item(.message(first)), .item(.message(second)), .item(.message(third)),
            .activity([.tool(b), .empty(fourth), .empty(fifth), .tool(c)])
        ])
    }

    @Test func activitySummaryCountsEachRoutedImageOnlyOnItsFirstPart() {
        let message = CompanionMessage(id: "m", role: .user, text: "", source: "mcp", routed: [short, short], images: [.init(id: "image")])
        let running = CompanionTool(id: "t", name: "Run", summary: "", state: .running, images: [.image("output.png")])
        let parts: [CompanionActivityPart] = [.routed(message, 0), .empty(.init(id: "e", role: .assistant, text: "")), .routed(message, 1), .tool(running)]
        #expect(CompanionActivityPart.summary(parts) == "1 tool call · 2 messages · 2 attachments · Running…")
        #expect(CompanionActivityPart.summary([.routed(message, 1)]) == "1 message")
    }

    @Test func changingSubagentIdentityBreaksToolGroups() {
        let tools = [nil, "a", "a", "b", nil].enumerated().map { index, subagentID in
            CompanionTimelineItem.tool(.init(id: "\(index)", name: "Read", summary: "", state: .completed, subagentID: subagentID))
        }
        let rows = CompanionTimelineFolding.rows(for: tools)
        #expect(rows.map(\.id) == ["activity:tool:0", "activity:tool:1", "activity:tool:3", "activity:tool:4"])
    }
    @Test func helperMessagesNeverJoinTheirOwnToolRun() {
        let message = CompanionMessage(id: "relay", role: .user, text: "raw", source: "mcp", routed: [short, .init(fromClubhouse: true, text: "Helper started"), short], subagentID: "helper")
        let tool = CompanionTool(id: "tool", name: "Read", summary: "", state: .completed, subagentID: "helper")
        let rows = CompanionTimelineFolding.rows(for: [.message(message), .tool(tool)])
        #expect(rows.map(\.id) == ["routed:relay:0", "routed:relay:1", "routed:relay:2", "activity:tool:tool"])
    }
    @Test func failureFoldingCountsOnlyNonblankLinesAndKeepsTheLastSpelling() {
        func failure(_ output: String?) -> CompanionTool {
            CompanionTool(id: "failed", name: "Build", summary: "", output: output, state: .failed)
        }
        for empty: String? in [nil, "", "\n \n\t\n\u{2002}\n\u{00A0}\n"] {
            #expect(failure(empty).outputOpenByDefault)
            #expect(failure(empty).outputPreview.isEmpty)
        }
        let last = "\t  e\u{301} ⚠️  \t"
        let report = String(repeating: "warning\n \n", count: 5) + last + "\n\n\u{2002}\n\n"
        let short = failure(report)
        let long = failure("one more\n" + report)
        #expect(short.outputOpenByDefault)
        #expect(!long.outputOpenByDefault)
        #expect(short.outputPreview.utf8.elementsEqual(last.utf8))
        #expect(long.outputPreview.utf8.elementsEqual(last.utf8))
        #expect(!failure(" \u{301}\n" + report).outputOpenByDefault)
    }

    @Test func toolLogTailMatchesSplittingOnTheLineFeedCharacter() {
        let inputs = ["\n", "\r\n", "\r", " \n\u{2028}\n", "\u{85}", "e\u{301}", "🚧", "\0", "\r\r\n"]
        for separator in inputs {
            for ending in inputs {
                let output = String(repeating: "run" + separator, count: 7) + "last" + ending
                let tool = CompanionTool(id: "exit", name: "Run", summary: "", output: output, state: .completed, exitCode: 1)
                let lines = output.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                #expect(tool.outputOpenByDefault == (lines.count <= 6))
                #expect(tool.outputPreview.utf8.elementsEqual((lines.last ?? "").utf8))
            }
        }
    }

    @Test func failureOutputPolicyKeepsStatusVisibleAndBoundsLongOutput() {
        let short = CompanionTool(id: "short", name: "Run", summary: "", output: "one\ntwo", state: .failed)
        let long = CompanionTool(id: "long", name: "Run", summary: "", output: "1\n2\n3\n4\n5\n6\nFailure", state: .failed)
        #expect(short.requiresAttention && short.outputOpenByDefault)
        #expect(long.requiresAttention && !long.outputOpenByDefault)
        #expect(long.outputPreview == "Failure")
        let spaced = CompanionTool(id: "spaced", name: "Run", summary: "", output: "one\n\n \n\ttwo\n\n \n", state: .failed)
        #expect(spaced.outputOpenByDefault)
        #expect(spaced.outputPreview == "\ttwo", "Blank lines do not hide the final error; indentation is preserved")
        #expect(CompanionTimelineFolding.rows(for: [.tool(long)]) == [.item(.tool(long))])
        #expect(CompanionTool(id: "permission", name: "Run", summary: "", output: long.output, state: .running, awaitsApproval: true).outputOpenByDefault)
    }
    @Test func expansionAndBookmarkSurviveSnapshotRefresh() {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.transcriptExpansion(for: target).state(key: "activity:tool:a").open = true
        store.readingBookmark(for: target).position = .init(followsLatest: false, entryID: "message:a", distanceFromEntry: 10, offset: 400, shownEntries: 300)
        store.apply(.timeline(target, items: [tool("a")], sequence: 2, reset: true, sessionID: "session"))
        #expect(store.transcriptExpansion(for: target).state(key: "activity:tool:a").open == true)
        #expect(store.readingBookmark(for: target).position.offset == 400)
    }
}
