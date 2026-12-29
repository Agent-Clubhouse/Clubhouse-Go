import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class StubService: CompanionService {
    var responses: [String] = []
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws { responses.append("\(approvalID):\(optionID)") }
}

private func agent(_ id: String, _ status: CompanionAgentStatus, host: String = "mac", project: String = "p1") -> CompanionAgent {
    .init(id: .init(hostID: host, projectID: project, agentID: id), name: id, subtitle: "", status: status, capabilities: [.chat, .approve])
}

private func approval(_ id: String) -> CompanionApproval {
    .init(id: id, toolName: "Edit", summary: "Edit Package.swift",
          options: [.init(id: "allow", label: "Allow once", kind: .allowOnce), .init(id: "deny", label: "Deny", kind: .rejectOnce)])
}

@MainActor private func store(_ agents: [CompanionAgent], projects: [String] = ["p1"]) -> CompanionStore {
    let store = CompanionStore(service: StubService())
    store.apply(.hosts([.init(id: "mac", name: "MacBook", endpoint: "10.0.0.2:7787", connection: .connected,
                              projects: projects.map { project in .init(id: project, name: project.uppercased(), agents: agents.filter { $0.id.projectID == project }) })]))
    return store
}

struct CompanionThemeTests {
    // Colors as the desktop sends them in the snapshot `theme` and in `theme:changed`.
    private let latte = ["base": "#eff1f5", "mantle": "#e6e9ef", "crust": "#dce0e8", "text": "#4c4f69", "subtext0": "#6c6f85",
                         "surface0": "#ccd0da", "surface1": "#bcc0cc", "accent": "#1e66f5", "accent2": "#209fb5",
                         "warning": "#7e5700", "error": "#c4122f", "success": "#347d22"]
    private let mocha = ["base": "#1e1e2e", "mantle": "#181825", "crust": "#11111b", "text": "#cdd6f4", "subtext0": "#a6adc8",
                         "surface0": "#313244", "surface1": "#45475a", "accent": "#89b4fa", "accent2": "#74c7ec",
                         "warning": "#f9e2af", "error": "#f38ba8", "success": "#a6e3a1"]

    @Test func hexRoundTrips() throws {
        let color = try #require(CompanionRGB(hex: "#89b4fa"))
        #expect(color.hex == "#89b4fa")
        #expect(CompanionRGB(hex: "nope") == nil)
    }

    @Test func modeFollowsTheBaseColor() throws {
        #expect(try #require(CompanionDesktopTheme.transported(latte)).mode == .light)
        #expect(try #require(CompanionDesktopTheme.transported(mocha)).mode == .dark)
        #expect(CompanionDesktopTheme.transported(["base": "#000000"]) == nil)
    }

    @Test func accentIsFittedForContrastOnLightCards() throws {
        let palette = CompanionPalette(theme: try #require(CompanionDesktopTheme.transported(latte)), dark: false)
        #expect(palette.usesThemeGrounds)
        #expect(palette.tint.contrast(with: palette.card) >= 4.5)
        #expect(palette.secondaryLabel.contrast(with: palette.card) >= 4.5)
    }

    @Test func darkThemeInLightModeKeepsAccentOnSystemGrounds() throws {
        let palette = CompanionPalette(theme: try #require(CompanionDesktopTheme.transported(mocha)), dark: false)
        #expect(!palette.usesThemeGrounds)
        #expect(palette.card == .white)
        #expect(palette.accentWasAdjusted)
        #expect(palette.tint.contrast(with: .white) >= 4.5)
    }

    /// Glyphs on tinted buttons (the send arrow, Allow) use `onTint`. Dark mode lightens the accent, so white can fail there.
    @Test(arguments: ["#8b7fff", "#89b4fa", "#1e66f5", "#f5c2e7", "#a6e3a1", "#f9e2af", "#ff9f0a", "#7f7f7f", "#00a3c4", "#ff453a"])
    func onTintReadsOnTheTintInBothModes(accent: String) throws {
        for (base, dark) in [("#1e1e2e", true), ("#eff1f5", false), ("#1e1e2e", false), ("#eff1f5", true)] {
            let theme = try #require(CompanionDesktopTheme.transported(["base": base, "accent": accent]))
            let palette = CompanionPalette(theme: theme, dark: dark)
            #expect(palette.onTint.contrast(with: palette.tint) >= 4.5, "\(accent) on \(base), dark: \(dark)")
        }
    }

    @Test(arguments: ["#777777", "#797979", "#7b7b7b"])
    func glyphReachesContrastOnMidGreys(hex: String) throws {
        // Luminance ~0.19: white and near-black both miss 4.5:1 here, black reaches it.
        let fill = try #require(CompanionRGB(hex: hex))
        #expect(CompanionPalette.glyph(on: fill).contrast(with: fill) >= 4.5)
    }

    @Test func glyphKeepsWhiteOnDarkAndNearBlackOnLightFills() {
        #expect(CompanionPalette.glyph(on: .black) == .white)
        #expect(CompanionPalette.glyph(on: .white) != .white)
    }

    @Test func washUsesTheGradientOrTheAccentPair() throws {
        let plain = CompanionPalette(theme: try #require(CompanionDesktopTheme.transported(mocha)), dark: true)
        #expect(plain.washStart == CompanionRGB(hex: "#89b4fa") && plain.washEnd == CompanionRGB(hex: "#74c7ec"))
        let gradient = CompanionPalette(theme: try #require(CompanionDesktopTheme.transported(mocha, gradient: ["#ff7edb", "#36f9f6"])), dark: true)
        #expect(gradient.washStart == CompanionRGB(hex: "#ff7edb") && gradient.washEnd == CompanionRGB(hex: "#36f9f6"))
    }

    @MainActor @Test func liveServiceReadsTheSnapshotTheme() throws {
        var payload = mocha.mapValues(AnnexJSON.string)
        payload["gradients"] = .object(["accent": .string("linear-gradient(135deg, #e8a0bf, #94e2d5)")])
        let theme = try #require(CompanionLiveService.theme(from: .object(payload)))
        #expect(theme.accent == CompanionRGB(hex: "#89b4fa"))
        #expect(theme.gradient == [CompanionRGB(hex: "#e8a0bf"), CompanionRGB(hex: "#94e2d5")].compactMap { $0 })
        #expect(CompanionLiveService.theme(from: .string("nope")) == nil)
    }

    @MainActor @Test func hostWithoutColorsUsesTheDefault() throws {
        let defaults = try #require(UserDefaults(suiteName: "companion-theme-\(UUID().uuidString)"))
        let preferences = CompanionPreferences(defaults: defaults)
        var host = CompanionHost(id: "mac", name: "MacBook", endpoint: "", connection: .connected, projects: [])
        #expect(preferences.theme(forHost: "mac", hosts: [host]).id == "clubhouse")
        host.theme = CompanionDesktopTheme.transported(latte)
        #expect(preferences.sharedTheme(hosts: [host]).mode == .light)
    }
}

@MainActor struct CompanionAttentionTests {
    @Test func oldestRequestFirstAsOnTheDesktop() {
        let now = Date()
        func waiting(_ id: String, _ status: CompanionAgentStatus, since seconds: TimeInterval?) -> CompanionAgent {
            var agent = agent(id, status)
            agent.detail = .init(state: status == .failed ? "tool_error" : "needs_permission", since: seconds.map { now.addingTimeInterval(-$0) })
            return agent
        }
        let store = store([waiting("new", .approval, since: 10), waiting("old", .waiting, since: 600),
                           waiting("mid", .failed, since: 120), waiting("unknown", .approval, since: nil)])
        // A loaded approval keeps its place; an unknown start sorts oldest, like the desktop's 0.
        store.apply(.timeline(.init(hostID: "mac", projectID: "p1", agentID: "new"), items: [.approval(approval("a"))], sequence: 1, reset: true))
        let items = store.attentionItems(now: now)
        #expect(items.map(\.agent.name) == ["unknown", "old", "mid", "new"])
        #expect(items.last?.kind == .approval(approval("a")))
        #expect(items.first { $0.agent.name == "mid" }?.kind == .failure)
        #expect(store.needsYouBadgeCount == 4)
    }

    @Test func equalWaitsKeepDesktopOrderAcrossRequestsAndAgents() {
        let since = Date(timeIntervalSince1970: 100)
        var asked = agent("asked", .waiting), failed = agent("failed", .failed)
        asked.detail = .init(state: "needs_permission", since: since)
        failed.detail = .init(state: "tool_error", since: since)
        let unknown = agent("unknown", .approval)
        let store = store([asked, unknown, failed])
        defer { store.stop() }
        var host = store.hosts[0]
        host.canControl = true
        host.helperRequests = [
            .init(id: "start", hostID: "mac", projectID: "p1", kind: .start, requesterID: "asked",
                  requesterName: "Asked", helperName: "helper", requestedAt: since, summary: "Start helper")
        ]
        host.grantRequests = [
            .init(id: "access", hostID: "mac", projectID: "p1", kind: .grant, agentID: "asked",
                  agentName: "Asked", actionLabels: ["Read"], summary: "Read", requestedAt: since, answers: [.decline])
        ]
        store.apply(.hosts([host]))
        let items = store.attentionItems(now: since)
        #expect(items.map(\.agent.name) == ["unknown", "asked", "asked", "asked", "failed"])
        #expect(items.compactMap(\.helperRequest).map(\.id) == ["start"])
        #expect(items.compactMap(\.grantRequest).map(\.id) == ["access"])
        #expect(items.dropFirst().first?.helperRequest?.id == "start")
        #expect(items.dropFirst(2).first?.grantRequest?.id == "access")
        #expect(store.needsYouBadgeCount == items.count)
    }

    @Test func requestRowsKeepEachUnexpiredMatchInOrderForTheFullTarget() {
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let store = store([agent("a", .idle), agent("b", .idle, project: "p2")], projects: ["p1", "p2"])
        defer { store.stop() }
        var host = store.hosts[0]
        host.canControl = true
        func request(_ id: String, for project: String = "p2") -> CompanionHelperRequest {
            .init(id: id, hostID: "mac", projectID: project, kind: .start, requesterID: "b",
                  requesterName: "B", helperName: "Helper", summary: "Start")
        }
        var other = request("other")
        other.hostID = "different"
        var expired = request("expired")
        expired.expiresAt = now
        host.helperRequests = [expired]
        #expect(store.helperRequests(on: host, now: now).isEmpty)
        host.helperRequests = [other]
        #expect(store.helperRequests(on: host, now: now).isEmpty)
        host.helperRequests = [request("one")]
        #expect(store.helperRequests(on: host, now: now).map(\.id) == ["one"])
        host.helperRequests = [request("first"), request("wrong project", for: "p1"), expired, other, request("last")]
        #expect(store.helperRequests(on: host, now: now).map(\.id) == ["first", "last"])
        host.helperRequests = [expired, request("first"), request("last")]
        #expect(store.helperRequests(on: host, now: now).map(\.id) == ["first", "last"])

        var dispatcher = agent("b", .idle, project: CompanionDispatcher.defaultProjectID)
        dispatcher.isDispatcher = true
        host.dispatcher = .init(enabled: true, agent: dispatcher)
        let start = request("global", for: CompanionDispatcher.defaultProjectID)
        host.helperRequests = [start]
        #expect(store.helperRequests(on: host, now: now).map(\.id) == ["global"])
        host.helperRequests.append(request("local"))
        #expect(store.helperRequests(on: host, now: now).map(\.id) == ["global", "local"])
        host.dispatcher?.enabled = false
        #expect(store.helperRequests(on: host, now: now).map(\.id) == ["local"])
        host.canControl = false
        #expect(store.helperRequests(on: host, now: now).isEmpty)
    }

    @Test func offlineDesktopsAreLeftToTheirReconnectCard() {
        let here = agent("here", .approval), away = agent("away", .waiting, host: "laptop")
        let store = CompanionStore(service: StubService())
        store.apply(.hosts([
            .init(id: "mac", name: "MacBook", endpoint: "", connection: .connected, projects: [.init(id: "p1", name: "P1", agents: [here])]),
            .init(id: "laptop", name: "Laptop", endpoint: "", connection: .offline, projects: [.init(id: "p1", name: "P1", agents: [away])]),
        ]))
        #expect(store.attentionItems().map(\.agent.name) == ["here"])
        #expect(store.needsYouBadgeCount == 1)
        for state in [CompanionConnection.reconnecting, .synchronizing, .failed("lost")] {
            store.apply(.hosts([.init(id: "laptop", name: "Laptop", endpoint: "", connection: state, projects: [.init(id: "p1", name: "P1", agents: [away])])]))
            #expect(store.attentionItems().isEmpty, "\(state)")
        }
    }

    @Test func wordsMatchTheDesktop() {
        func item(_ status: CompanionAgentStatus, _ kind: CompanionAttentionItem.Kind, detail: CompanionAgentDetail? = nil, subtitle: String = "Mission") -> CompanionAttentionItem {
            var agent = agent("a", status); agent.subtitle = subtitle; agent.detail = detail
            return .init(agent: agent, hostName: "Mac", projectName: "P", kind: kind)
        }
        let question = CompanionQuestion(id: "q", prompts: [.init(id: "p", text: "Which branch?", options: [], allowsMultiple: false, allowsFreeText: true)])
        #expect(item(.waiting, .question(question)).detail == "Has a question for you")
        #expect(item(.waiting, .question(question)).prompt == "Which branch?")
        #expect(item(.waiting, .unreviewed).detail == "Has a question for you")
        #expect(item(.approval, .approval(approval("x"))).detail == "Needs permission to use Edit")
        #expect(item(.approval, .approval(approval("x"))).prompt == "Edit Package.swift")
        var mcp = approval("m"); mcp.toolName = "mcp__clubhouse__message_parent"; mcp.summary = "Review the requested action"
        #expect(item(.approval, .approval(mcp)).detail == "Needs permission to use message_parent")
        #expect(item(.approval, .approval(mcp)).prompt == nil)
        mcp.title = "Message the orchestrator"
        #expect(item(.approval, .approval(mcp)).prompt == "Message the orchestrator")
        #expect(item(.approval, .unreviewed, detail: .init(state: "needs_permission", toolName: "Bash")).detail == "Needs permission to use Bash")
        #expect(item(.approval, .unreviewed).detail == "Needs permission")
        #expect(item(.failed, .failure, detail: .init(state: "tool_error", toolName: "mcp__github__create_issue")).detail == "Tool call failed (create_issue)")
        #expect(item(.failed, .failure, detail: .init(state: "tool_error", message: "Exit code 1")).detail == "Exit code 1")
        #expect(item(.failed, .failure, detail: .init(state: "tool_error")).detail == "Tool call failed")
        // An errored agent says so; it never shows its mission as the reason.
        #expect(item(.failed, .failure).detail == "Stopped with an error")
        #expect(CompanionAttentionItem.shortToolName("Read") == "Read")
        #expect(CompanionAttentionItem.shortToolName("mcp__") == "mcp__")
    }

    @Test func approvalWithoutLoadedConversationIsUnreviewed() {
        let waiting = agent("waiting", .approval)
        #expect(store([waiting]).attentionItems().first?.kind == .unreviewed)
    }

    @Test func expiredApprovalIsNotPinned() {
        let waiting = agent("waiting", .approval)
        let store = store([waiting])
        var expired = approval("old"); expired.resolution = .expired
        let question = CompanionQuestion(id: "q", prompts: [.init(id: "p", text: "Which branch?", options: [], allowsMultiple: false, allowsFreeText: true)])
        store.apply(.timeline(waiting.id, items: [.approval(expired), .question(question)], sequence: 1, reset: true))
        #expect(store.pinnedApproval(for: waiting.id) == nil)
        #expect(store.attentionItems().first?.kind == .question(question))
    }

    @Test func searchRanksPriorityBeforeRecencyAndKeepsCatalogTies() {
        let early = Date(timeIntervalSince1970: 10), late = Date(timeIntervalSince1970: 20)
        var first = agent("first", .working), second = agent("second", .sleeping)
        var failed = agent("failed", .failed), approval = agent("approval", .approval)
        first.lastActivity = late
        second.lastActivity = late
        failed.lastActivity = early
        approval.lastActivity = early
        let undated = agent("undated", .idle), waiting = agent("waiting", .waiting)
        let store = store([undated, first, waiting, failed, second, approval])
        defer { store.stop() }
        func names() -> [String] { store.agentsNeedsYouFirst().map(\.name) }
        #expect(names() == ["failed", "approval", "waiting", "first", "second", "undated"])
        store.apply(.upsert(waiting.id, .message(.init(id: "reply", role: .assistant, text: "Ready", timestamp: late)), sequence: 1))
        store.apply(.upsert(first.id, .message(.init(id: "stale", role: .assistant, text: "Earlier", timestamp: early)), sequence: 1))
        #expect(names() == ["waiting", "failed", "approval", "first", "second", "undated"])
    }

    @Test func searchKeepsTheFirstDateForDuplicateTargetsEvenWhenAbsent() {
        let original = agent("same", .working)
        var duplicate = original, dated = agent("dated", .idle)
        duplicate.name = "copy"
        dated.lastActivity = Date(timeIntervalSince1970: 10)
        duplicate.lastActivity = Date(timeIntervalSince1970: 20)
        let store = store([original, dated, duplicate])
        defer { store.stop() }
        #expect(store.agentsNeedsYouFirst().map(\.name) == ["dated", "same", "copy"])
    }

    @Test func recentKeepsAdjacentDatesDistinctAndReadsEachRowOnce() {
        let earlier = Date(timeIntervalSinceReferenceDate: 1)
        let later = Date(timeIntervalSinceReferenceDate: TimeInterval(1).nextUp)
        let agents = ["first", "second", "latest", "unknown"].map { agent($0, .idle) }
        var visits: [String] = []
        func ordered(_ rows: [CompanionAgent]) -> [CompanionAgent] {
            CompanionAgentOrdering.ordered(rows, sort: .recent) { row in
                visits.append(row.name)
                return row.name == "unknown" ? nil : row.name == "latest" ? later : earlier
            }
        }
        let recent = ordered(agents)
        #expect(recent.map(\.name) == ["latest", "first", "second", "unknown"])
        #expect(visits == agents.map(\.name))
        visits.removeAll()
        #expect(ordered(recent) == recent)
        #expect(visits == recent.map(\.name))
    }

    @Test func needsYouAgentsListFirst() {
        let working = agent("working", .working), asking = agent("asking", .waiting)
        #expect(store([working, asking]).agentsNeedsYouFirst().map(\.name) == ["asking", "working"])
    }
}

@MainActor struct CompanionProjectOrderingTests {
    private func entries() -> [CompanionProjectEntry] {
        let host = CompanionHost(id: "mac", name: "MacBook", endpoint: "", connection: .connected,
                                 projects: ["zeta", "Alpha", "mid"].map { .init(id: $0, name: $0, agents: []) })
        return host.projects.map { CompanionProjectEntry(host: host, project: $0) }
    }

    @Test func alphabetical() {
        let ordered = CompanionProjectOrdering.ordered(entries(), sort: .alphabetical, customOrder: [], lastActivity: { _ in nil })
        #expect(ordered.map(\.project.name) == ["Alpha", "mid", "zeta"])
    }

    @Test func recentPutsUnknownActivityLastInDesktopOrder() {
        let now = Date()
        let ordered = CompanionProjectOrdering.ordered(entries(), sort: .recent, customOrder: [], lastActivity: { target in
            target.projectID == "mid" ? now : target.projectID == "Alpha" ? now.addingTimeInterval(-60) : nil
        })
        #expect(ordered.map(\.project.name) == ["mid", "Alpha", "zeta"])
    }

    @Test func customOrderKeepsNewProjectsAtTheEnd() {
        let keys = entries().map(\.orderKey)
        let ordered = CompanionProjectOrdering.ordered(entries(), sort: .custom, customOrder: [keys[2], keys[0]], lastActivity: { _ in nil })
        #expect(ordered.map(\.project.name) == ["mid", "zeta", "Alpha"])
    }

    @Test func savingOrderKeepsHiddenProjects() throws {
        let defaults = try #require(UserDefaults(suiteName: "companion-ordering-\(UUID().uuidString)"))
        let preferences = CompanionPreferences(defaults: defaults)
        preferences.projectOrder = ["a", "offline", "b"]
        preferences.setProjectOrder(["b", "a"])
        #expect(preferences.projectOrder == ["b", "a", "offline"])
        #expect(CompanionPreferences(defaults: defaults).projectOrder == ["b", "a", "offline"])
    }
}

@MainActor struct CompanionDecisionQueueTests {
    private func pending(_ id: String) -> CompanionDecisionQueue.Pending {
        let approval = approval(id)
        return .init(approval: approval, option: approval.options[0], target: .init(hostID: "mac", projectID: "p1", agentID: "a"), agentName: "a", epoch: nil, sessionID: nil)
    }

    @Test func undoStopsTheDecision() async throws {
        var sent: [String] = []
        let queue = CompanionDecisionQueue(delay: .milliseconds(50)) { sent.append($0.approval.id); return .attempted }
        queue.schedule(pending("x"))
        #expect(queue.isPending(pending("x").id))
        queue.undo(pending("x").id)
        try await Task.sleep(for: .milliseconds(150))
        #expect(sent.isEmpty)
        #expect(!queue.isPending(pending("x").id))
    }

    @Test func decisionIsSentAfterTheWindow() async throws {
        var sent: [String] = []
        let queue = CompanionDecisionQueue(delay: .milliseconds(30)) { sent.append($0.approval.id); return .attempted }
        queue.schedule(pending("y"))
        queue.schedule(pending("y"))
        // Wait for the main-actor timer rather than a fixed sleep; parallel suites can starve it on CI.
        let deadline = ContinuousClock.now + .seconds(5)
        while sent.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(sent == ["y"])
        #expect(queue.pending.isEmpty)
    }
}

struct CompanionWireGroundingTests {
    private func event(_ type: String, _ seq: Int64, _ data: [String: AnnexJSON] = [:]) -> AnnexJSON {
        .object(["sessionId": .string("s1"), "seq": .integer(seq), "type": .string(type), "data": .object(data)])
    }

    @Test func runningChatAgentStatusComesFromDetailedStatus() {
        let idle = AnnexJSON.object(["state": .string("idle"), "message": .string("Idle")])
        let permission = AnnexJSON.object(["state": .string("needs_permission"), "message": .string("Needs permission")])
        let question = AnnexJSON.object(["state": .string("needs_permission"), "message": .string("Has a question")])
        #expect(CompanionChatProjector.status("running", detailed: idle) == .idle)
        #expect(CompanionChatProjector.status("running", detailed: permission) == .approval)
        #expect(CompanionChatProjector.status("running", detailed: question) == .waiting)
        #expect(CompanionChatProjector.status("running", detailed: .object(["state": .string("tool_error")])) == .failed)
        #expect(CompanionChatProjector.status("running", detailed: nil) == .working)
        #expect(CompanionChatProjector.status("sleeping", detailed: idle) == .sleeping)
        // A permission request left over from before the agent stopped can't make it look like it needs you.
        #expect(CompanionChatProjector.status("sleeping", detailed: permission) == .sleeping)
        #expect(CompanionChatProjector.status("sleeping", detailed: question) == .sleeping)
    }

    @Test func endingASessionClearsItsLiveState() {
        var projector = CompanionChatProjector()
        projector.apply(event("session_started", 1, ["capabilities": .object(["chat": .bool(true)])]))
        projector.apply(.object(["sessionId": .string("s1"), "seq": .integer(2), "type": .string("turn_started"), "ts": .integer(1_700_000_000_000), "data": .object([:])]))
        #expect(projector.isAwake)
        #expect(projector.turnStartedAt != nil)
        projector.endSession(.sleeping)
        #expect(!projector.isAwake)
        #expect(projector.status == .sleeping)
        #expect(projector.capabilities.isEmpty)
        #expect(projector.turnStartedAt == nil)
    }

    @Test func partialSessionInfoKeepsEarlierCapabilities() {
        var projector = CompanionChatProjector()
        projector.apply(event("session_started", 1, ["capabilities": .object(["steer": .bool(true), "interrupt": .bool(true), "queue": .string("client"), "questions": .bool(true)])]))
        projector.apply(event("session_info", 2, ["capabilities": .object(["questions": .bool(false)])]))
        #expect(projector.capabilities.isSuperset(of: [.chat, .steer, .cancel, .queue, .removeQueued]))
        #expect(!projector.capabilities.contains(.answer))
    }

    @Test func onlyFatalUnretriedErrorsFailTheAgent() {
        var projector = CompanionChatProjector()
        projector.apply(event("turn_started", 1))
        projector.apply(event("error", 2, ["message": .string("Rate limited"), "fatal": .bool(false), "willRetry": .bool(true)]))
        #expect(projector.status == .working)
        projector.apply(event("error", 3, ["message": .string("Crashed"), "fatal": .bool(true)]))
        #expect(projector.status == .failed)
    }

    @Test func idleTimeoutSleepsAndCancellationsAreWithdrawn() {
        var projector = CompanionChatProjector()
        projector.apply(event("permission_request", 1, ["requestId": .string("p"), "options": .array([.object(["optionId": .string("a"), "label": .string("Allow"), "kind": .string("allow_once")])])]))
        projector.apply(event("permission_resolved", 2, ["requestId": .string("p"), "decision": .string("cancelled")]))
        projector.apply(event("question", 3, ["requestId": .string("q"), "questions": .array([.object(["id": .string("1"), "prompt": .string("Which?")])])]))
        projector.apply(event("question_resolved", 4, ["requestId": .string("q"), "cancelled": .bool(true)]))
        projector.apply(event("session_ended", 5, ["reason": .string("idle_timeout")]))
        #expect(projector.status == .sleeping)
        if case .approval(let approval) = projector.items[0] { #expect(approval.resolution == .cancelled) } else { Issue.record("expected approval") }
        if case .question(let question) = projector.items[1] { #expect(question.resolution == .cancelled) } else { Issue.record("expected question") }
    }

    @Test func desktopTimestampsParse() {
        #expect(CompanionLiveService.date(from: .integer(1_000)) == Date(timeIntervalSince1970: 1))
        #expect(CompanionLiveService.date(from: .string("2026-10-25T12:00:00Z")) != nil)
        #expect(CompanionLiveService.date(from: .bool(true)) == nil)
        #expect(CompanionLiveService.date(from: .integer(0)) == nil)
    }

    @Test func terminalAgentsAreFlagged() {
        var agent = CompanionAgent(id: .init(hostID: "h", projectID: "p", agentID: "a"), name: "a", subtitle: "", status: .idle)
        #expect(!agent.runsInTerminal)
        agent.executionMode = "pty"
        #expect(agent.runsInTerminal)
        agent.executionMode = "chat"
        #expect(!agent.runsInTerminal)
    }
}

struct CompanionPairingLinkTests {
    private let id = "aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99"
    private let cert = String(repeating: "ab", count: 32)

    @Test func parsesTheDesktopContract() throws {
        let link = try #require(CompanionPairingLink(string: "clubhousego://pair?v=1&host=192.168.1.20&host=100.64.0.7&port=53123&id=\(id.uppercased())&cert=\(cert.uppercased())&pin=482913&name=Mason%27s%20MacBook%20Pro"))
        #expect(link.hosts == ["192.168.1.20", "100.64.0.7"])
        #expect(link.port == 53123)
        #expect(link.identity == id)
        #expect(link.certificate == cert)
        #expect(link.pin == "482913")
        #expect(link.name == "Mason's MacBook Pro")
    }

    @Test func rejectsAnythingElse() {
        let good = "v=1&host=10.0.0.2&port=1&id=\(id)&cert=\(cert)&pin=1"
        #expect(CompanionPairingLink(string: "clubhousego://pair?\(good)") != nil)
        #expect(CompanionPairingLink(string: "https://pair?\(good)") == nil)
        #expect(CompanionPairingLink(string: "clubhousego://pair?\(good.replacingOccurrences(of: "v=1", with: "v=2"))") == nil)
        #expect(CompanionPairingLink(string: "clubhousego://pair?\(good.replacingOccurrences(of: "host=10.0.0.2&", with: ""))") == nil)
        #expect(CompanionPairingLink(string: "clubhousego://pair?\(good.replacingOccurrences(of: "pin=1", with: "pin=12a"))") == nil)
        #expect(CompanionPairingLink(string: "clubhousego://pair?\(good.replacingOccurrences(of: cert, with: "abc"))") == nil)
    }
}

struct CompanionInstallResetTests {
    private func defaults() throws -> (UserDefaults, String) {
        let name = "companion-install-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: name)), name)
    }

    @Test func freshInstallClearsKeychainLeftoversOnce() throws {
        let (defaults, name) = try defaults()
        var deleted: [String] = []
        #expect(CompanionInstallReset.clearLeftoversIfFreshInstall(defaults: defaults, domain: name) { deleted.append($0) })
        #expect(deleted == CompanionInstallReset.keychainServices)
        deleted = []
        #expect(!CompanionInstallReset.clearLeftoversIfFreshInstall(defaults: defaults, domain: name) { deleted.append($0) })
        #expect(deleted.isEmpty)
    }

    @Test func upgradeKeepsPairings() throws {
        let (defaults, name) = try defaults()
        defaults.set("draft", forKey: "clubhouse.companion.drafts.v1")
        var deleted: [String] = []
        #expect(!CompanionInstallReset.clearLeftoversIfFreshInstall(defaults: defaults, domain: name) { deleted.append($0) })
        #expect(deleted.isEmpty)
        #expect(defaults.bool(forKey: CompanionInstallReset.markerKey))
    }
}

@MainActor struct CompanionWakeEchoTests {
    @Test func desktopCopyOfAWakingMessageReplacesTheLocalOne() async {
        let sleeper = agent("sleeper", .sleeping)
        let store = store([sleeper])
        let local = CompanionMessage(id: "local-1", role: .user, text: "hello", delivery: .accepted, clientCommandID: "cmd-1")
        store.apply(.timeline(sleeper.id, items: [.message(local)], sequence: 1, reset: true))
        store.apply(.upsert(sleeper.id, .message(.init(id: "m-1", role: .user, text: "hello")), sequence: 2))
        #expect(store.conversation(for: sleeper.id).items.map(\.id) == ["message:m-1"])
    }

    @Test func differentTextIsKept() {
        let sleeper = agent("sleeper", .sleeping)
        let store = store([sleeper])
        let local = CompanionMessage(id: "local-1", role: .user, text: "hello", delivery: .accepted, clientCommandID: "cmd-1")
        store.apply(.timeline(sleeper.id, items: [.message(local)], sequence: 1, reset: true))
        store.apply(.upsert(sleeper.id, .message(.init(id: "m-1", role: .user, text: "something else")), sequence: 2))
        #expect(store.conversation(for: sleeper.id).items.count == 2)
    }
}

struct CompanionWakeChoiceTests {
    @Test func resumeOnlyWhenThereIsASession() {
        #expect(CompanionWakeChoice.choices(hasSession: true) == [.resume, .newSession])
        #expect(CompanionWakeChoice.choices(hasSession: false) == [.newSession])
        #expect(CompanionWakeChoice.choices(hasSession: nil) == [.wake])
        #expect(CompanionWakeChoice.resume.label == "Wake & Resume")
        #expect(CompanionWakeChoice.newSession.label == "Start New Session")
        #expect(CompanionWakeChoice.resume.resume && !CompanionWakeChoice.newSession.resume && CompanionWakeChoice.wake.resume)
    }

    @Test func startCommandEncodesResume() throws {
        for resume in [true, false] {
            let data = try AnnexCommand(commandID: "c", epoch: "e", kind: .start(agentID: "a", resume: resume)).encoded()
            let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            #expect(body?["type"] as? String == "agent.start")
            #expect(body?["resume"] as? Bool == resume)
        }
    }

    @MainActor @Test func mayWakeOnlyASleepingDurableOnAConnectedDesktop() {
        var quick = agent("quick", .sleeping); quick.isQuick = true
        let store = store([agent("sleeper", .sleeping), agent("busy", .working), quick])
        #expect(store.mayWake(.init(hostID: "mac", projectID: "p1", agentID: "sleeper")))
        #expect(!store.mayWake(.init(hostID: "mac", projectID: "p1", agentID: "busy")))
        #expect(!store.mayWake(.init(hostID: "mac", projectID: "p1", agentID: "quick")))
    }
}

struct CompanionHostCopyTests {
    @Test func connectionWordsUseTheSharedMachineVocabulary() {
        #expect(CompanionConnection.connecting.label == "Connecting")
        #expect(CompanionConnection.synchronizing.label == "Reconnecting")
        #expect(CompanionConnection.reconnecting.label == "Reconnecting")
        #expect(CompanionConnection.offline.label == "Offline")
        #expect(CompanionConnection.reconnecting.sentence(hostName: "Studio Mac") == "Looking for Studio Mac…")
        #expect(CompanionConnection.offline.sentence(hostName: "Studio Mac") == "Studio Mac is offline")
        #expect(CompanionConnection.offline.detail.contains("Retry"))
    }
}

struct CompanionToolInputTests {
    @Test func toolInputReadsLikeAPerson() {
        #expect(CompanionChatProjector.inputSummary(.object(["command": .string("echo hi"), "description": .string("Print")])) == "$ echo hi")
        #expect(CompanionChatProjector.inputSummary(.object(["file_path": .string("/Users/me/repo/notes.txt"), "content": .string("hi")])) == "notes.txt\nhi")
        #expect(CompanionChatProjector.inputSummary(.object(["description": .string("Search the web")])) == "Search the web")
        #expect(CompanionChatProjector.inputSummary(nil) == nil)
    }
}
