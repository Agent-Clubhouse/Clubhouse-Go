import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

/// Mobile tool folding (named parity exceptions in docs/chat-reading.md); desktop verbs (`view-model.ts` `buildStreamBlocks`, `exploreLabel`) and tool verbs (`ToolBlocks.tsx`).
struct CompanionTimelineFoldingTests {
    private func tool(_ id: String, _ kind: CompanionTool.Kind?, _ state: CompanionTool.State = .completed,
                      location: String? = nil, hasChanges: Bool = false, awaitsApproval: Bool = false,
                      images: [CompanionContentReference] = []) -> CompanionTimelineItem {
        .tool(.init(id: id, name: "Tool \(id)", summary: "", state: state, images: images, kind: kind, location: location,
                    hasChanges: hasChanges, awaitsApproval: awaitsApproval))
    }
    private func folded(_ row: CompanionTimelineRow) -> [String]? {
        if case .activity(let parts) = row { parts.compactMap { if case .tool(let tool) = $0 { tool.id } else { nil } } } else { nil }
    }

    @Test func foldsRunsOfReadOnlyTools() {
        let message = CompanionTimelineItem.message(.init(id: "m", role: .assistant, text: "hi"))
        let rows = CompanionTimelineFolding.rows(for: [tool("1", .read), tool("2", .search), tool("3", .fetch), tool("4", .think), message])
        #expect(rows.count == 2)
        #expect(folded(rows[0]) == ["1", "2", "3", "4"])
        #expect(rows[0].id == "activity:tool:1")
    }

    @Test func runningReadOnlyToolsFoldToo() {
        let rows = CompanionTimelineFolding.rows(for: [tool("1", .read), tool("2", .read, .running)])
        #expect(folded(rows[0]) == ["1", "2"])
        guard case .activity(let parts) = rows[0] else { Issue.record("expected a fold"); return }
        let tools = parts.compactMap { if case .tool(let tool) = $0 { tool } else { nil } }
        #expect(CompanionTimelineFolding.exploreLabel(tools) == "Exploring 2 files")
    }

    @Test func toolsThatActOrFailStayUnfolded() {
        let rows = CompanionTimelineFolding.rows(for: [
            tool("run1", .execute), tool("run2", .execute),
            tool("edit", .edit), tool("read", .read, .failed), tool("ok", .read),
            tool("pending", .read, .running, awaitsApproval: true), tool("search", .search, hasChanges: true)
        ])
        #expect(folded(rows[0]) == ["run1", "run2", "edit"])
        #expect(rows.count == 5)
    }

    @Test func aFailedToolBreaksTheRun() {
        let rows = CompanionTimelineFolding.rows(for: [tool("1", .read), tool("2", .read), tool("x", .read, .failed), tool("3", .read), tool("4", .search)])
        #expect(rows.map(\.id) == ["activity:tool:1", "tool:x", "activity:tool:3"])
    }

    @Test func singleLookupsAndUnknownKindsDontFold() {
        // Mobile also folds unknown kinds, while retaining every tool in order.
        let rows = CompanionTimelineFolding.rows(for: [tool("1", .read), tool("m", nil), tool("n", nil)])
        #expect(rows.map(\.id) == ["activity:tool:1"])
    }

    /// Images are worth seeing, so a lookup that returned some keeps its own card and its preview link.
    @Test func lookupsWithImagesStayOutOfTheFold() {
        let image = CompanionContentReference.image(String(repeating: "a", count: 64) + ".png")
        let rows = CompanionTimelineFolding.rows(for: [tool("1", .read), tool("2", .read, images: [image]), tool("3", .read)])
        #expect(rows.map(\.id) == ["activity:tool:1", "tool:2", "activity:tool:3"])
    }

    /// Folding never drops a call's content links: the fold offers each, so a preview opened from one isn't orphaned.
    @Test func foldKeepsEveryContentLink() {
        let a = CompanionTool(id: "a", name: "Read", summary: "", output: "`a.txt`", state: .completed, kind: .read)
        let b = CompanionTool(id: "b", name: "Read", summary: "", output: "`b.txt`", state: .running, kind: .read)
        let rows = CompanionTimelineFolding.rows(for: [.tool(a), .tool(b)])
        #expect(rows.count == 1)
        #expect(CompanionContentReference.references(in: rows[0]).isEmpty, "Collapsed detail is not scanned for links")
        #expect(CompanionContentReference.hintRowID(in: rows, richContentAvailable: false) == nil)
    }

    @Test func exploreLabelCountsLikeTheDesktop() {
        func label(_ kinds: [CompanionTool.Kind]) -> String {
            CompanionTimelineFolding.exploreLabel(kinds.enumerated().map { .init(id: "\($0.offset)", name: "", summary: "", state: .completed, kind: $0.element) })
        }
        #expect(label([.read, .read, .read, .search, .search]) == "Explored 3 files, 2 searches")
        #expect(label([.read, .search]) == "Explored 1 file, 1 search")
        #expect(label([.fetch, .think]) == "Explored 2 lookups")
        #expect(label([.read, .fetch]) == "Explored 1 file, 1 lookup")
    }

    @Test func toolVerbsMatchTheDesktop() {
        #expect(CompanionTool.Kind.read.verb == "Read")
        #expect(CompanionTool.Kind.edit.verb == "Edit")
        #expect(CompanionTool.Kind.execute.verb == "Run")
        #expect(CompanionTool.Kind.search.verb == "Search")
        #expect(CompanionTool.Kind.switchMode.verb == "Mode")
        let read = CompanionTool(id: "t", name: "Read file", summary: "", state: .completed, kind: .read, location: "Sources/App.swift")
        #expect(read.verb == "Read" && read.target == "Sources/App.swift")
        let legacy = CompanionTool(id: "t", name: "Bash", summary: "", state: .completed)
        #expect(legacy.verb == nil && legacy.target == "Bash")
    }
}

@Suite struct CompanionChatParityProjectorTests {
    private func event(_ type: String, _ seq: Int64, ts: Int64 = 1_700_000_000_000, _ data: [String: AnnexJSON] = [:]) -> AnnexJSON {
        .object(["sessionId": .string("s1"), "seq": .integer(seq), "ts": .integer(ts), "type": .string(type), "data": .object(data)])
    }
    private func tool(_ projector: CompanionChatProjector, _ id: String) -> CompanionTool? {
        projector.items.lazy.compactMap { item -> CompanionTool? in if case .tool(let tool) = item, tool.id == id { tool } else { nil } }.first
    }

    @Test func toolCallsCarryKindLocationAndChanges() {
        var projector = CompanionChatProjector()
        projector.apply(event("tool_call", 1, ["toolCallId": .string("r"), "kind": .string("read"), "title": .string("Read file"), "status": .string("in_progress"),
                                              "locations": .array([.object(["path": .string("Sources/App.swift")])])]))
        projector.apply(event("tool_call", 2, ["toolCallId": .string("e"), "kind": .string("execute"), "title": .string("swift test"), "status": .string("pending")]))
        projector.apply(event("tool_call", 3, ["toolCallId": .string("x"), "kind": .string("brand_new_kind"), "title": .string("Something"), "status": .string("completed")]))
        var read = tool(projector, "r")
        #expect(read?.kind == .read && read?.location == "Sources/App.swift" && read?.state == .running && read?.isExplore == true)
        #expect(tool(projector, "e")?.awaitsApproval == true)
        #expect(tool(projector, "x")?.kind == .other, "Unknown kinds read as Tool")

        // An update without kind or locations keeps them; terminal content marks the call as one that acted.
        projector.apply(event("tool_call_update", 4, ["toolCallId": .string("r"), "status": .string("completed")]))
        read = tool(projector, "r")
        #expect(read?.kind == .read && read?.location == "Sources/App.swift" && read?.state == .completed)
        projector.apply(event("tool_call_update", 5, ["toolCallId": .string("e"), "status": .string("in_progress"),
                                                     "content": .array([.object(["type": .string("terminal"), "output": .string("ok")])])]))
        let run = tool(projector, "e")
        #expect(run?.awaitsApproval == false && run?.hasChanges == true)
        projector.apply(event("tool_call_update", 6, ["toolCallId": .string("e"), "status": .string("completed")]))
        #expect(tool(projector, "e")?.hasChanges == true, "An update without content keeps the earlier output kind")
    }

    @Test func turnStartTracksTheRunningTurn() {
        var projector = CompanionChatProjector()
        projector.apply(event("turn_started", 1, ts: 1_700_000_000_000))
        #expect(projector.turnStartedAt == Date(timeIntervalSince1970: 1_700_000_000))
        projector.apply(event("session_state", 2, ["state": .string("waiting_permission")]))
        #expect(projector.turnStartedAt != nil, "Waiting on an approval is still the same turn")
        projector.apply(event("turn_ended", 3, ["stopReason": .string("end_turn")]))
        #expect(projector.turnStartedAt == nil)
        projector.apply(event("turn_started", 4))
        projector.apply(event("session_ended", 5, ["reason": .string("idle_timeout")]))
        #expect(projector.turnStartedAt == nil)
    }

    @Test func usageEventsCarryContextFill() {
        var projector = CompanionChatProjector()
        projector.apply(event("usage", 1, ["scope": .string("turn"), "tokens": .object(["input": .integer(10)])]))
        #expect(projector.contextUsage == nil, "Token counts alone say nothing about context")
        projector.apply(event("usage", 2, ["scope": .string("session"), "context": .object(["used": .integer(84_000), "size": .integer(200_000)])]))
        #expect(projector.contextUsage?.percent == 42)
        #expect(projector.contextUsage?.reportedAt == Date(timeIntervalSince1970: 1_700_000_000))
        projector.apply(event("usage", 3, ["scope": .string("session"), "limits": .array([])]))
        #expect(projector.contextUsage?.percent == 42, "A usage event without context keeps the last fill")
        #expect(projector.contextUsage?.reportedAt == Date(timeIntervalSince1970: 1_700_000_000), "An unrelated usage report must not redate the context")
        projector.apply(event("usage", 4, ["scope": .string("session"), "context": .object(["used": .integer(10), "size": .integer(0)])]))
        #expect(projector.contextUsage?.percent == 42, "A zero-size window is ignored")
        #expect(CompanionContextUsage(used: 300, size: 200).percent == 100)
    }

    @Test func contextReportTimeUsesOnlyTheMatchingEventAndAllowsOlderTranscripts() throws {
        var projector = CompanionChatProjector()
        let legacy = try JSONDecoder().decode(AnnexJSON.self, from: Data(#"{"sessionId":"s1","seq":1,"type":"usage","data":{"context":{"used":84000,"size":200000}}}"#.utf8))
        projector.apply(legacy)
        #expect(projector.contextUsage == .init(used: 84_000, size: 200_000), "An older transcript without ts still decodes and reports counts")
        projector.apply(event("usage", 2, ts: 1_800_000_000_000, ["context": .object(["used": .integer(90_000), "size": .integer(200_000)])]))
        let dated = projector.contextUsage
        #expect(dated?.reportedAt == Date(timeIntervalSince1970: 1_800_000_000))
        projector.apply(event("usage", 3, ts: 1_900_000_000_000, ["context": .object(["used": .integer(10), "size": .integer(0)])]))
        #expect(projector.contextUsage == dated, "An invalid context does not refresh either the counts or report time")
        projector.apply(.object(["sessionId": .string("s2"), "seq": .integer(1), "type": .string("session_started"), "data": .object([:])]))
        #expect(projector.contextUsage == nil, "A new session retires the old reading and its timestamp together")
    }

    @Test func approvalUsesTheRequestTitle() {
        var projector = CompanionChatProjector()
        projector.apply(event("permission_request", 1, ["requestId": .string("p"), "title": .string("Run swift test"), "toolName": .string("Bash"),
                                                       "options": .array([.object(["optionId": .string("s"), "kind": .string("allow_session"), "label": .string("Allow for session")]),
                                                                          .object(["optionId": .string("r"), "kind": .string("reject_always"), "label": .string("Never"), "scope": .string("rm:*")])])]))
        guard case .approval(let approval) = projector.items.first else { Issue.record("expected approval"); return }
        #expect(approval.title == "Run swift test" && approval.toolName == "Bash")
        #expect(approval.options.map(\.kind) == [.allowSession, .rejectAlways])
        #expect(approval.options[1].scope == "rm:*")
        #expect(approval.options.allSatisfy { !$0.isOneOff && $0.isPersistent })
        #expect(approval.options.allSatisfy { !$0.isAnswerable(persistentApprovals: false) && $0.isAnswerable(persistentApprovals: true) })
    }
}

struct CompanionChatActivityTests {
    private let start = Date(timeIntervalSince1970: 1_000)
    private func approval(_ id: String, title: String?, resolution: CompanionApproval.Resolution = .pending) -> CompanionTimelineItem {
        .approval(.init(id: id, toolName: "Bash", summary: "", title: title, resolution: resolution))
    }

    @Test func workingMirrorsDesktopElapsedAndToolExceptPhoneGapFallback() {
        let items: [CompanionTimelineItem] = [
            .tool(.init(id: "old", name: "Old tool", summary: "", state: .running)),
            .message(.init(id: "u", role: .user, text: "Go")),
            .tool(.init(id: "a", name: "Read file", summary: "", state: .completed)),
            .tool(.init(id: "b", name: "swift test", summary: "", state: .running))
        ]
        #expect(CompanionChatActivity.line(status: .working, turnStartedAt: start, items: items, now: start.addingTimeInterval(65)) == "1:05 · swift test")
        #expect(CompanionChatActivity.line(status: .working, turnStartedAt: nil, items: items) == "swift test")
        // Your latest message ends the search: an older running tool isn't this turn's.
        #expect(CompanionChatActivity.line(status: .working, turnStartedAt: start, items: Array(items.prefix(2)), now: start.addingTimeInterval(5)) == "0:05")
        #expect(CompanionChatActivity.line(status: .working, turnStartedAt: nil, items: []) == "Working")
    }

    @Test func unknownTurnTimingRetainsActivityBetweenToolsUntilTurnEnds() {
        let request = CompanionTimelineItem.message(.init(id: "request", role: .user, text: "Continue"))
        let finishedStates: [CompanionTool.State] = [.completed, .failed]
        for state in finishedStates {
            let items = [request, CompanionTimelineItem.tool(.init(id: "tool", name: "Read file", summary: "", state: state))]
            #expect(CompanionChatActivity.line(status: .working, turnStartedAt: nil, items: items) == "Working")
            #expect(CompanionChatActivity.line(status: .idle, turnStartedAt: nil, items: items) == nil)
        }
        let older = CompanionTimelineItem.tool(.init(id: "older", name: "Older turn", summary: "", state: .running))
        #expect(CompanionChatActivity.line(status: .working, turnStartedAt: nil, items: [older, request]) == "Working")
        let next = CompanionTimelineItem.tool(.init(id: "next", name: "Edit file", summary: "", state: .running))
        #expect(CompanionChatActivity.line(status: .working, turnStartedAt: nil, items: [older, request, next]) == "Edit file")
    }

    @Test(arguments: [
        ("mcp__clubhouse__message_parent", "Clubhouse · message parent"),
        ("mcp__clubhouse__list_group_projects", "Clubhouse · list group projects"),
        ("mcp__claude_ai_Gmail__search_threads", "Gmail · search threads"),
        ("mcp__plugin_data_amplitude__queryEvents", "Data amplitude · query Events"),
        ("mcp__github__repo-search", "Github · repo search"),
        ("mcp__server__tool__with__extra", "Server · tool with extra"),
        ("mcp__lonely", "lonely"),
        ("mcp__", "mcp__"),
        ("Read file", "Read file"),
        ("Bash", "Bash"),
        ("WebSearch", "WebSearch"),
        ("some_unknown_tool", "some_unknown_tool"),
        ("  Run\nswift\ttest  ", "Run swift test"),
        ("mcp__clubhouse__bad\nname", "Clubhouse · bad name"),
        ("", "")
    ]) func toolLabelsAreFriendlyAndSingleLine(identifier: String, label: String) {
        #expect(CompanionChatActivity.toolLabel(identifier) == label)
        #expect(!CompanionChatActivity.toolLabel(identifier).contains { $0.isNewline })
    }

    @Test func workingLineShowsFriendlyToolButKeepsRawForAccessibility() {
        let items: [CompanionTimelineItem] = [
            .message(.init(id: "u", role: .user, text: "Go")),
            .tool(.init(id: "t", name: "mcp__clubhouse__message_parent", summary: "", state: .running))
        ]
        #expect(CompanionChatActivity.line(status: .working, turnStartedAt: start, items: items, now: start.addingTimeInterval(65))
                == "1:05 · Clubhouse · message parent")
        #expect(CompanionChatActivity.line(status: .working, turnStartedAt: start, items: items, now: start.addingTimeInterval(65), friendlyTools: false)
                == "1:05 · mcp__clubhouse__message_parent")
        // An unnameable tool never drops the line.
        let blank: [CompanionTimelineItem] = [.tool(.init(id: "b", name: " \n ", summary: "", state: .running))]
        #expect(CompanionChatActivity.line(status: .working, turnStartedAt: nil, items: blank) == "Working")
    }

    /// The footer is bottom-anchored, so a working turn must always have a line: through every tool
    /// boundary (running, completed, failed, between tools, MCP names) the line is present and one line tall.
    @Test func workingLineIsPresentAndSingleLineAcrossEveryToolBoundary() {
        let request = CompanionTimelineItem.message(.init(id: "request", role: .user, text: "Go"))
        func tool(_ name: String, _ state: CompanionTool.State) -> CompanionTimelineItem {
            .tool(.init(id: name + "\(state)", name: name, summary: "", state: state))
        }
        let sequence: [[CompanionTimelineItem]] = [
            [request],
            [request, tool("Read file", .running)],
            [request, tool("Read file", .completed)],
            [request, tool("Read file", .completed), tool("mcp__clubhouse__message_parent", .running)],
            [request, tool("Read file", .completed), tool("mcp__clubhouse__message_parent", .failed)],
            [request, tool("Read file", .completed), tool("mcp__clubhouse__message_parent", .completed), tool("", .running)]
        ]
        for turnStartedAt in [nil, start] as [Date?] {
            for items in sequence {
                let line = CompanionChatActivity.line(status: .working, turnStartedAt: turnStartedAt, items: items, now: start.addingTimeInterval(9))
                #expect(line?.isEmpty == false)
                #expect(line?.contains { $0.isNewline } == false)
            }
        }
    }

    @Test func waitingStatesSayWhatTheyWaitOn() {
        let items = [approval("done", title: "Old", resolution: .allowed), approval("p", title: "Edit README.md")]
        #expect(CompanionChatActivity.line(status: .approval, turnStartedAt: start, items: items) == "Edit README.md")
        #expect(CompanionChatActivity.line(status: .approval, turnStartedAt: nil, items: []) == "Waiting for approval")
        #expect(CompanionChatActivity.line(status: .waiting, turnStartedAt: nil, items: []) == "Has a question")
        #expect(CompanionChatActivity.line(status: .idle, turnStartedAt: nil, items: items) == nil)
    }

    @Test func queuePositionCountsOnlyWaitingApprovals() {
        let items = [approval("done", title: nil, resolution: .denied), approval("expired", title: nil, resolution: .expired),
                     approval("a", title: nil), approval("b", title: nil)]
        guard case .approval(let first) = items[2], case .approval(let second) = items[3], case .approval(let done) = items[0] else { return }
        #expect(CompanionChatActivity.queuePosition(of: first, in: items) == "1 of 2")
        #expect(CompanionChatActivity.queuePosition(of: second, in: items) == "2 of 2")
        #expect(CompanionChatActivity.queuePosition(of: done, in: items) == nil)
        #expect(CompanionChatActivity.queuePosition(of: first, in: Array(items.prefix(3))) == nil, "One waiting approval has no count")
    }

    @Test func elapsedFormatsLikeTheDesktop() {
        #expect(CompanionChatActivity.elapsed(0) == "0:00")
        #expect(CompanionChatActivity.elapsed(59.9) == "0:59")
        #expect(CompanionChatActivity.elapsed(3_725) == "62:05")
        #expect(CompanionChatActivity.elapsed(-5) == "0:00")
    }

    @Test func approvalDisplayTitleHumanizesMCPToolNamesWhenTitleIsNil() {
        let mcp = CompanionApproval(id: "a1", toolName: "mcp__clubhouse__message_parent", summary: "Send update", title: nil)
        #expect(mcp.displayTitle == "Clubhouse · message parent")
        let blankTitle = CompanionApproval(id: "a2", toolName: "mcp__clubhouse__message_parent", summary: "Send update", title: "   ")
        #expect(blankTitle.displayTitle == "Clubhouse · message parent")
        let explicitTitle = CompanionApproval(id: "a3", toolName: "mcp__clubhouse__message_parent", summary: "Send update", title: "Message parent")
        #expect(explicitTitle.displayTitle == "Message parent")
        let plainTool = CompanionApproval(id: "a4", toolName: "Bash", summary: "Run tests", title: nil)
        #expect(plainTool.displayTitle == "Bash")
        #expect(CompanionChatActivity.line(status: .approval, turnStartedAt: nil, items: [.approval(mcp)], friendlyTools: true)
                == "Clubhouse · message parent")
        #expect(CompanionChatActivity.line(status: .approval, turnStartedAt: nil, items: [.approval(mcp)], friendlyTools: false)
                == "mcp__clubhouse__message_parent")
    }

    @Test func pendingDecisionAndArchiveSummaryHumanizeMCPToolNames() {
        let duplicateRaw = CompanionApproval(id: "t1", toolName: "mcp__clubhouse__message_parent",
                                             summary: "mcp__clubhouse__message_parent", title: nil)
        #expect(duplicateRaw.displayToolName == "Clubhouse · message parent")
        #expect(duplicateRaw.displayTitle == "Clubhouse · message parent")
        #expect(duplicateRaw.displaySummary == nil, "Duplicate raw toolName summary must be suppressed")

        let duplicateFriendly = CompanionApproval(id: "t2", toolName: "mcp__clubhouse__message_parent",
                                                  summary: "Clubhouse · message parent", title: nil)
        #expect(duplicateFriendly.displaySummary == nil, "Summary matching displayTitle must be suppressed")

        let withTitleAndDistinctSummary = CompanionApproval(id: "t3", toolName: "mcp__clubhouse__message_parent",
                                                            summary: "Send status update to parent", title: "Ask parent")
        #expect(withTitleAndDistinctSummary.displayTitle == "Ask parent")
        #expect(withTitleAndDistinctSummary.displayToolName == "Clubhouse · message parent")
        #expect(withTitleAndDistinctSummary.displaySummary == "Send status update to parent")

        let pendingNilTitle = CompanionPendingDecision.approval(duplicateRaw)
        #expect(pendingNilTitle.summary == "Clubhouse · message parent")
        #expect(pendingNilTitle.kindLabel == "Clubhouse · message parent")

        let pendingWithTitle = CompanionPendingDecision.approval(withTitleAndDistinctSummary)
        #expect(pendingWithTitle.summary == "Ask parent")
        #expect(pendingWithTitle.kindLabel == "Clubhouse · message parent")

        let question = CompanionPendingDecision.question(.init(id: "q1", prompts: [
            .init(id: "p1", text: "Which option?", options: [], allowsMultiple: false, allowsFreeText: true),
        ]))
        #expect(question.summary == "Which option?")
        #expect(question.kindLabel == "Question")
    }

    @Test func headerAccessibilityLabelAdvancesElapsedTimeWithIdenticalSnapshot() {
        let toolSnapshot = CompanionChatActivity.Snapshot(items: [
            .message(.init(id: "u", role: .user, text: "Go")),
            .tool(.init(id: "t", name: "mcp__clubhouse__message_parent", summary: "", state: .running))
        ])
        let early = CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .working,
            turnStartedAt: start, activity: toolSnapshot, accessLabel: "Access: Full",
            now: start.addingTimeInterval(5)
        )
        let later = CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .working,
            turnStartedAt: start, activity: toolSnapshot, accessLabel: "Access: Full",
            now: start.addingTimeInterval(65)
        )
        #expect(early == "Navi, Mac / Club, Working, 0:05 · mcp__clubhouse__message_parent, Access: Full")
        #expect(later == "Navi, Mac / Club, Working, 1:05 · mcp__clubhouse__message_parent, Access: Full")

        let noToolSnapshot = CompanionChatActivity.Snapshot(items: [])
        #expect(CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .working,
            turnStartedAt: start, activity: noToolSnapshot, accessLabel: nil,
            now: start.addingTimeInterval(5)
        ) == "Navi, Mac / Club, Working, 0:05")
        #expect(CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .working,
            turnStartedAt: start, activity: noToolSnapshot, accessLabel: nil,
            now: start.addingTimeInterval(65)
        ) == "Navi, Mac / Club, Working, 1:05")
    }

    @Test func headerAccessibilityLabelUpdatesImmediatelyOnToolOrStatusChange() {
        let sameNow = start.addingTimeInterval(12)
        let toolA = CompanionChatActivity.Snapshot(items: [
            .tool(.init(id: "t1", name: "Read file", summary: "", state: .running))
        ])
        let toolB = CompanionChatActivity.Snapshot(items: [
            .tool(.init(id: "t2", name: "mcp__clubhouse__read_settings", summary: "", state: .running))
        ])
        #expect(CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .working,
            turnStartedAt: start, activity: toolA, accessLabel: nil, now: sameNow
        ) == "Navi, Mac / Club, Working, 0:12 · Read file")
        #expect(CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .working,
            turnStartedAt: start, activity: toolB, accessLabel: nil, now: sameNow
        ) == "Navi, Mac / Club, Working, 0:12 · mcp__clubhouse__read_settings")
        #expect(CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .idle,
            turnStartedAt: start, activity: toolB, accessLabel: nil, now: sameNow
        ) == "Navi, Mac / Club, \(CompanionAgentStatus.idle.label)")
    }

    @Test func headerAccessibilityLabelOmitsNonWorkingActivityAndDuplicateWorking() {
        let busySnapshot = CompanionChatActivity.Snapshot(items: [
            .tool(.init(id: "t", name: "mcp__clubhouse__message_parent", summary: "", state: .running)),
            approval("p", title: "Approve edit")
        ])
        let nonWorking: [CompanionAgentStatus] = [.idle, .approval, .waiting, .completed, .failed, .stopped, .sleeping, .starting]
        for status in nonWorking {
            #expect(CompanionChatActivity.headerAccessibilityLabel(
                displayName: "Navi", contextName: "Mac / Club", status: status,
                turnStartedAt: start, activity: busySnapshot, accessLabel: "Access: Limited",
                now: start.addingTimeInterval(65)
            ) == "Navi, Mac / Club, \(status.label), Access: Limited")
        }

        let empty = CompanionChatActivity.Snapshot(items: [])
        #expect(CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .working,
            turnStartedAt: nil, activity: empty, accessLabel: nil, now: start.addingTimeInterval(65)
        ) == "Navi, Mac / Club, Working")

        let emptyTool = CompanionChatActivity.Snapshot(items: [
            .tool(.init(id: "b", name: "", summary: "", state: .running))
        ])
        #expect(CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .working,
            turnStartedAt: nil, activity: emptyTool, accessLabel: nil, now: start.addingTimeInterval(65)
        ) == "Navi, Mac / Club, Working")

        #expect(CompanionChatActivity.headerAccessibilityLabel(
            displayName: "Navi", contextName: "Mac / Club", status: .working,
            turnStartedAt: nil, activity: busySnapshot, accessLabel: nil, now: start.addingTimeInterval(65)
        ) == "Navi, Mac / Club, Working, mcp__clubhouse__message_parent")
    }

    @Test func headerNeedsElapsedTickOnlyWhenWorkingLiveWithTurnStartActiveSceneAndVisibleChat() {
        let allStatuses: [CompanionAgentStatus] = [.idle, .working, .approval, .waiting, .completed, .failed, .stopped, .sleeping, .starting]
        for status in allStatuses {
            for turnStartedAt in [nil, start] as [Date?] {
                for isLive in [false, true] {
                    for isSceneActive in [false, true] {
                        for isChatVisible in [false, true] {
                            let expected = (status == .working && turnStartedAt != nil && isLive && isSceneActive && isChatVisible)
                            #expect(CompanionChatActivity.headerNeedsElapsedTick(
                                status: status, turnStartedAt: turnStartedAt,
                                isLive: isLive, isSceneActive: isSceneActive, isChatVisible: isChatVisible
                            ) == expected)
                        }
                    }
                }
            }
        }
    }
}
