import Foundation

struct CompanionDecisionNotice: Identifiable, Equatable, Sendable {
    enum Cause: Equatable, Sendable {
        case reconnecting
        case updateInFlight
        case precondition
    }
    enum Action: Hashable, Sendable {
        case requestUpdate
        case cancelUpdate(String?)
        case grant(String, epoch: String?)
        case helper(String)
        case approval(String)
        case question(String)
    }
    struct ID: Hashable, Sendable {
        var hostID: String
        var target: CompanionTarget?
        var action: Action
    }
    var hostID: String
    var target: CompanionTarget?
    var action: Action
    var cause: Cause
    var epoch: String?
    var sessionID: String?
    var label: String
    var detail: String
    var id: ID { .init(hostID: hostID, target: target, action: action) }
    var message: String { "Not sent — \(label) \(detail)" }
}

/// What Needs you cannot currently know. Cached requests from these desktops stay out of the action list.
struct CompanionAttentionAvailability {
    struct UnavailableHost: Identifiable, Equatable {
        var id: String
        var name: String
        var title: String
        var isConnecting: Bool
        var retryHostID: String? { isConnecting ? nil : id }
        static let detail = "Pending items are unknown until this computer is ready."
    }

    var unavailableHosts: [UnavailableHost]
    var emptyTitle: String
    var emptyDetail: String
    var emptySystemImage: String

    init(hosts: [CompanionHost]) {
        unavailableHosts = hosts.filter { !$0.connection.canOperate }.map { host in
            let isConnecting: Bool
            switch host.connection {
            case .connecting, .reconnecting, .synchronizing: isConnecting = true
            default: isConnecting = false
            }
            return .init(id: host.id, name: host.name, title: host.connection.sentence(hostName: host.name), isConnecting: isConnecting)
        }
        if hosts.isEmpty {
            emptyTitle = "No computers paired"
            emptyDetail = "Pair a computer to see what needs you."
            emptySystemImage = "desktopcomputer"
        } else if !unavailableHosts.isEmpty {
            emptyTitle = "No requests to show"
            emptyDetail = "Pending items may be missing while a computer is unavailable."
            emptySystemImage = "wifi.slash"
        } else if hosts.contains(where: { !$0.hasLoadedCatalog }) {
            emptyTitle = "No requests to show"
            emptyDetail = "Computer information is still loading. Pending items may be missing."
            emptySystemImage = "arrow.triangle.2.circlepath"
        } else {
            emptyTitle = "All caught up"
            emptySystemImage = "checkmark.circle"
            let working = hosts.flatMap(\.allAgents).filter { $0.status == .working }.count
            emptyDetail = working == 0 ? "Nothing is waiting on you." : "\(working) agents are working. They'll show up here when they need you."
        }
    }
}

/// One entry in Needs you: something an agent is waiting on, across every paired desktop.
struct CompanionAttentionItem: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case approval(CompanionApproval)
        case question(CompanionQuestion)
        case failure
        /// The agent says it needs you but its conversation hasn't loaded yet.
        case unreviewed
        /// An orchestrator asked to start a helper (on the orchestrator) or dispose one (on the helper).
        case helperRequest(CompanionHelperRequest)
        /// A Clubhouse permission request: an Ask-first call or the agent's `request_grant` ask. Answered with `grant.answer`.
        case grantRequest(CompanionGrantRequest)
        /// A Dispatcher helper's permission request. The helper has no chat; `agent` stands in only to name it.
        case dispatcherHelperPermission(CompanionDispatcherHelperPermission)
    }
    var agent: CompanionAgent
    var hostName: String
    /// The agent's project, or "Dispatcher" for the desktop's Dispatcher, which has none.
    var projectName: String
    var kind: Kind
    /// An agent's own wait, or one helper or grant request: an agent can have several.
    var id: String {
        if case .helperRequest(let request) = kind { return "helper:\(request.slot)" }
        if case .grantRequest(let request) = kind { return "grant:\(request.slot)" }
        if case .dispatcherHelperPermission(let permission) = kind { return "helper-permission:\(permission.slot)" }
        return "agent:\(agent.id.hostID):\(agent.id.projectID):\(agent.id.agentID)"
    }
    var helperRequest: CompanionHelperRequest? { if case .helperRequest(let request) = kind { request } else { nil } }
    var grantRequest: CompanionGrantRequest? { if case .grantRequest(let request) = kind { request } else { nil } }
    var dispatcherHelperPermission: CompanionDispatcherHelperPermission? {
        if case .dispatcherHelperPermission(let permission) = kind { permission } else { nil }
    }

    /// When the agent began waiting, from the desktop's `detailedStatus.timestamp`, or when the helper request came.
    var since: Date? {
        if let helperRequest { return helperRequest.requestedAt }
        if let grantRequest { return grantRequest.requestedAt }
        if let dispatcherHelperPermission { return dispatcherHelperPermission.approval.requestedAt }
        return agent.detail?.since
    }

    /// One line saying why the agent needs you, in the desktop's words (`treeModel.ts` selectNeedsAttention).
    var detail: String {
        switch kind {
        case .approval(let approval): Self.permissionLine(toolName: approval.toolName)
        case .dispatcherHelperPermission(let permission): Self.permissionLine(toolName: permission.approval.toolName)
        case .question: Self.questionLine
        case .failure: failureLine
        case .helperRequest(let request): request.summary
        case .grantRequest(let request): request.summary
        case .unreviewed:
            switch agent.status {
            case .approval: Self.permissionLine(toolName: agent.detail?.toolName)
            case .waiting: Self.questionLine
            default: failureLine
            }
        }
    }

    /// What is being asked, under the line above: the request's title or description, or the question.
    var prompt: String? {
        switch kind {
        case .approval(let approval): return Self.approvalPrompt(approval)
        case .dispatcherHelperPermission(let permission): return Self.approvalPrompt(permission.approval)
        case .question(let question): return question.prompts.first?.text
        case .helperRequest(let request): return request.task
        // The card shows the request's detail, arguments and reason itself.
        case .grantRequest, .failure, .unreviewed: return nil
        }
    }

    private static func approvalPrompt(_ approval: CompanionApproval) -> String? {
        if let title = approval.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        let summary = approval.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return summary.isEmpty || summary == "Review the requested action" ? nil : summary
    }

    /// Cards lead with the requested action or question, rather than repeating the permission state.
    var cardHeadline: String {
        switch kind {
        case .approval, .dispatcherHelperPermission: prompt ?? "Review permission request"
        case .question: prompt ?? "Answer in chat"
        case .unreviewed where agent.status == .approval: "Review permission request"
        case .unreviewed where agent.status == .waiting: "Answer in chat"
        default: detail
        }
    }
    var cardSupportingText: String? {
        switch kind {
        case .approval, .question, .dispatcherHelperPermission: nil
        default: prompt
        }
    }
    var cardToolName: String? {
        let name: String?
        switch kind {
        case .approval(let approval): name = approval.toolName
        case .dispatcherHelperPermission(let permission): name = permission.approval.toolName
        case .unreviewed where agent.status == .approval: name = agent.detail?.toolName
        default: name = nil
        }
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Self.shortToolName(name)
    }

    static let questionLine = "Has a question for you"
    private static let permissionToolPrefix = "Needs permission to use"
    static func permissionLine(toolName: String?) -> String {
        guard let toolName, !toolName.isEmpty else { return "Needs permission" }
        return "\(permissionToolPrefix) \(shortToolName(toolName))"
    }

    /// A permission sentence already has a state word; list rows only need its live tool.
    /// Keep generation and normalization together so their wording cannot drift.
    static func taskFromPermissionLine(_ detail: String) -> String? {
        guard detail == permissionToolPrefix || detail.hasPrefix(permissionToolPrefix + " ") else { return detail }
        let tool = String(detail.dropFirst(permissionToolPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return tool.isEmpty ? nil : tool
    }
    /// A failed tool is named as a failure, never just the tool, so it isn't read as a permission prompt.
    private var failureLine: String {
        guard agent.detail?.state == "tool_error" else { return "Stopped with an error" }
        if let tool = agent.detail?.toolName, !tool.isEmpty { return "Tool call failed (\(Self.shortToolName(tool)))" }
        return agent.detail?.message.flatMap { $0.isEmpty ? nil : $0 } ?? "Tool call failed"
    }
    /// A tool's own name, without an MCP server prefix (`mcp__clubhouse__message_parent` → `message_parent`).
    static func shortToolName(_ name: String) -> String {
        guard name.hasPrefix("mcp__"), let range = name.range(of: "__", options: .backwards) else { return name }
        let short = name[range.upperBound...]
        return short.isEmpty ? name : String(short)
    }
}

struct CompanionAttentionProject: Identifiable, Equatable, Sendable {
    var id: CompanionProjectTarget
    var name: String
    var items: [CompanionAttentionItem]
}

/// A row in the conversation: either one timeline item or a run of read-only tool calls folded together.
enum CompanionTimelineRow: Identifiable, Sendable, Equatable {
    case item(CompanionTimelineItem)
    case tools([CompanionTool])
    case activity([CompanionActivityPart])
    case routed(CompanionMessage, Int)
    case desktopQuestions(CompanionDesktopQuestions)

    var id: String {
        switch self {
        case .item(let item): item.id
        case .desktopQuestions(let group): group.id
        case .tools(let tools): "tools:\(tools.first?.id ?? "")"
        case .activity(let parts): "activity:\(parts.first?.id ?? "")"
        case .routed(let message, let index): "routed:\(message.id):\(index)"
        }
    }
    func contains(entryID: String) -> Bool {
        if id == entryID { return true }
        if case .desktopQuestions(let group) = self { return group.contains(entryID: entryID) }
        if case .item(.message(let message)) = self, message.role != .user, entryID.hasPrefix(id + "#") { return true }
        if case .activity(let parts) = self { return parts.contains { "activity:\($0.id)" == entryID } }
        return false
    }

    /// Preserves raw UTF-8 file-target distinctions for tools, tool groups, activities, and messages (#1229).
    func hasRawEqualFileInputs(to other: Self) -> Bool {
        switch (self, other) {
        case (.item(.tool(let a)), .item(.tool(let b))): a.hasRawEqualFileInputs(to: b)
        case (.item(.message(let a)), .item(.message(let b))): a.hasRawEqualFileInputs(to: b)
        case (.tools(let a), .tools(let b)):
            a.count == b.count && zip(a, b).allSatisfy { $0.hasRawEqualFileInputs(to: $1) }
        case (.activity(let a), .activity(let b)):
            a.count == b.count && zip(a, b).allSatisfy { $0.hasRawEqualFileInputs(to: $1) }
        case (.routed(let a, let ia), .routed(let b, let ib)):
            ia == ib && a.hasRawEqualFileInputs(to: b)
        case (.item, .item), (.desktopQuestions, .desktopQuestions):
            true
        default: false
        }
    }

}

/// Ordered fragments retain message/part identity even when one delivery crosses a visible notice boundary.
enum CompanionActivityPart: Identifiable, Sendable, Equatable {
    case tool(CompanionTool)
    case routed(CompanionMessage, Int)
    case empty(CompanionMessage)

    var id: String {
        switch self {
        case .tool(let tool): "tool:\(tool.id)"
        case .routed(let message, let index): "routed:\(message.id):\(index)"
        case .empty(let message): "message:\(message.id)"
        }
    }
    var subagentID: String? {
        switch self {
        case .tool(let tool): tool.subagentID
        case .routed(let message, _), .empty(let message): message.subagentID
        }
    }

    /// Preserves raw UTF-8 file-target distinctions across activity parts (#1229).
    func hasRawEqualFileInputs(to other: Self) -> Bool {
        switch (self, other) {
        case (.tool(let a), .tool(let b)): a.hasRawEqualFileInputs(to: b)
        case (.routed(let a, let ia), .routed(let b, let ib)): ia == ib && a.hasRawEqualFileInputs(to: b)
        case (.empty(let a), .empty(let b)): a.hasRawEqualFileInputs(to: b)
        default: false
        }
    }
    var sender: String {
        switch self {
        case .tool(let tool): return tool.subagentID.map { "Helper \($0)" } ?? "Tools"
        case .empty: return ""
        case .routed(let message, let index):
            if case .others(let parts) = message.display { return parts[index].sender?.name ?? (message.source == "group_project" ? "Group project" : "Another agent") }
            return "Another agent"
        }
    }
    var isRunning: Bool { if case .tool(let tool) = self { tool.state == .running } else { false } }
    var attachmentCount: Int {
        switch self {
        case .tool(let tool): tool.images.count
        case .empty: 0
        case .routed(let message, let index): index == 0 ? message.images.count : 0
        }
    }
    struct Avatar: Identifiable, Equatable {
        let id: String
        let identity: CompanionSenderIdentity
    }
    /// Summary identity only: never prepares routed text, Markdown or content links.
    static func avatars(_ parts: [Self], resolver: CompanionSenderResolver) -> [Avatar] {
        var seen: Set<String> = []
        return parts.compactMap { part in
            guard case .routed(let message, let index) = part, case .others(let routed) = message.display,
                  routed.indices.contains(index), let identity = resolver.avatarIdentity(for: routed[index].sender),
                  seen.insert(identity.id).inserted else { return nil }
            return Avatar(id: "companion-sender-avatar-\(message.id)-\(index)", identity: identity)
        }
    }
    static func summary(_ parts: [Self]) -> String {
        let tools = parts.filter { if case .tool = $0 { true } else { false } }.count
        let messages = parts.filter { if case .routed = $0 { true } else { false } }.count
        let images = parts.reduce(0) { $0 + $1.attachmentCount }
        var labels: [String] = []
        if tools > 0 { labels.append("\(tools) tool \(tools == 1 ? "call" : "calls")") }
        if messages > 0 { labels.append("\(messages) \(messages == 1 ? "message" : "messages")") }
        if images > 0 { labels.append("\(images) \(images == 1 ? "attachment" : "attachments")") }
        if parts.contains(where: \.isRunning) { labels.append("Running…") }
        return labels.joined(separator: " · ")
    }
}

extension CompanionTool {
    var isFailure: Bool { state == .failed || (exitCode.map { $0 != 0 } ?? false) }
    var requiresAttention: Bool { isFailure || awaitsApproval }
    private var nonemptyOutputLines: [Substring] {
        (output ?? "").split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    var outputOpenByDefault: Bool { awaitsApproval || (isFailure && nonemptyOutputLines.count <= 6) }
    var outputPreview: String { nonemptyOutputLines.last.map(String.init) ?? "" }
}

/// The desktop's folding (`buildStreamBlocks`, `exploreLabel` in `view-model.ts`).
enum CompanionTimelineFolding {
    /// Routine tools fold together; routed messages remain readable in chronological order.
    static func rows(for items: [CompanionTimelineItem], collapseDesktopQuestions: Bool = false) -> [CompanionTimelineRow] {
        let desktopQuestions = collapseDesktopQuestions ? CompanionDesktopQuestions(items: items) : nil
        let waitingToolIDs = Set(items.compactMap { item -> String? in
            guard case .approval(let approval) = item,
                  [.pending, .submitting, .uncertain].contains(approval.resolution) else { return nil }
            return approval.toolCallID
        })
        var rows: [CompanionTimelineRow] = []
        var run: [CompanionActivityPart] = []
        var carried: [CompanionMessage] = []
        var runSubagentID: String?
        func flush() {
            if !run.isEmpty { rows.append(.activity(run)); run = [] }
            rows += carried.map { .item(.message($0)) }
            carried = []
            runSubagentID = nil
        }
        func begin(subagentID: String?) {
            if !run.isEmpty && runSubagentID != subagentID { flush() }
            if run.isEmpty { runSubagentID = subagentID }
        }
        func append(_ part: CompanionActivityPart) {
            if run.isEmpty { runSubagentID = part.subagentID }
            if !carried.isEmpty {
                run += carried.map { .empty($0) }
                carried = []
            }
            run.append(part)
        }
        for item in items {
            switch item {
            case .question(let question) where desktopQuestions?.contains(entryID: item.id) == true:
                flush()
                if let desktopQuestions, question.id == desktopQuestions.questions.first?.id {
                    rows.append(.desktopQuestions(desktopQuestions))
                }
            case .tool(var tool) where waitingToolIDs.contains(tool.id):
                flush()
                tool.awaitsApproval = true
                rows.append(.item(.tool(tool)))
            case .tool(let tool) where !tool.requiresAttention && tool.images.isEmpty:
                begin(subagentID: tool.subagentID)
                append(.tool(tool))
            case .message(let message) where message.role == .assistant && message.text.isEmpty && !message.isStreaming && !run.isEmpty:
                begin(subagentID: message.subagentID)
                if run.isEmpty { rows.append(.item(item)) } else { carried.append(message) }
            case .message(let message) where message.role == .user && message.delivery == .confirmed && (message.queueState == nil || message.queueState == .delivered || message.queueState == .removed):
                flush()
                if case .others(let parts) = message.display {
                    rows += parts.indices.map { .routed(message, $0) }
                } else { rows.append(.item(item)) }
            default: flush(); rows.append(.item(item))
            }
        }
        flush()
        return rows
    }

    /// Only explicit long-message toggles may hide routed text. Clubhouse notices and helper questions stay visible.
    static func canCollapse(_ part: CompanionRoutedMessagePart) -> Bool { !part.fromClubhouse && !part.text.hasPrefix("[QUESTION FROM HELPER:") }

    /// "Explored 3 files, 2 searches", or "Exploring…" while one of them runs.
    static func exploreLabel(_ tools: [CompanionTool]) -> String {
        var files = 0, searches = 0, other = 0
        for tool in tools {
            switch tool.kind {
            case .read: files += 1
            case .search: searches += 1
            default: other += 1
            }
        }
        func count(_ n: Int, _ one: String, _ many: String) -> String? { n == 0 ? nil : "\(n) \(n == 1 ? one : many)" }
        let parts = [count(files, "file", "files"), count(searches, "search", "searches"), count(other, "lookup", "lookups")].compactMap { $0 }
        return "\(tools.contains { $0.state == .running } ? "Exploring" : "Explored") \(parts.joined(separator: ", "))"
    }
}

extension CompanionStore {
    /// Keep the queue's first occurrence order, so the project with the first item stays first.
    func attentionProjects(_ items: [CompanionAttentionItem]) -> [CompanionAttentionProject] {
        let catalog = projectCatalog
        var groups: [CompanionAttentionProject] = []
        var positions: [CompanionProjectTarget: Int] = [:]
        for item in items {
            let target = CompanionProjectTarget(hostID: item.agent.id.hostID, projectID: item.agent.id.projectID)
            let entry = catalog.entry(containing: target)
            let id = entry?.id ?? target
            if let index = positions[id] { groups[index].items.append(item) }
            else {
                positions[id] = groups.count
                groups.append(.init(id: id, name: entry?.project.name ?? item.projectName, items: [item]))
            }
        }
        return groups
    }

    /// Every agent on every desktop, the Dispatchers included.
    var allAgents: [CompanionAgent] { hosts.flatMap(\.allAgents) }

    /// The approval to pin above the composer: the oldest pending one the agent can answer from here.
    func pinnedApproval(for target: CompanionTarget) -> CompanionApproval? {
        Self.pinnedApproval(in: conversationDecisions(for: target).decisionItems)
    }

    private static func pinnedApproval(in items: [CompanionTimelineItem]) -> CompanionApproval? {
        items.lazy.compactMap { item -> CompanionApproval? in
            guard case .approval(let approval) = item, approval.resolution == .pending,
                  approval.options.contains(where: { $0.kind == .allowOnce || $0.kind == .rejectOnce }) else { return nil }
            return approval
        }.first
    }

    /// Needs you, as the desktop lists it: questions, permission requests, failed tools and errored agents on
    /// connected desktops, and helper and Clubhouse grant requests from desktops that send them, oldest first. An
    /// offline desktop's agents are left to its reconnect card. Observes decision changes rather than chat chunks.
    func attentionItems(now: Date = Date()) -> [CompanionAttentionItem] {
        attentionItems(now: now, decisions: homeDecisionItems)
    }

    /// Same attention semantics, observing only decision changes instead of all chat chunks. Home lists agents, so
    /// Dispatcher helpers' requests, which belong to no listed agent, stay in Needs you.
    func homeAttentionItems(now: Date = Date()) -> [CompanionAttentionItem] {
        attentionItems(now: now, decisions: homeDecisionItems, includesDispatcherHelpers: false)
    }

    private func attentionItems(now: Date, decisions: [CompanionTarget: [CompanionTimelineItem]]?,
                                includesDispatcherHelpers: Bool = true) -> [CompanionAttentionItem] {
        var items: [CompanionAttentionItem] = []
        for host in hosts where host.connection.canOperate {
            if includesDispatcherHelpers {
                for permission in host.dispatcherHelperPermissions {
                    items.append(.init(agent: permission.agent, hostName: host.name, projectName: CompanionDispatcher.name,
                                       kind: .dispatcherHelperPermission(permission)))
                }
            }
            for request in helperRequests(on: host, now: now) {
                guard let agent = host.agent(for: request.agentTarget), let place = projectName(for: agent.id) else { continue }
                items.append(.init(agent: agent, hostName: host.name, projectName: place, kind: .helperRequest(request)))
            }
            for request in grantRequests(on: host, now: now) {
                guard let agent = host.agent(for: request.agentTarget), let place = projectName(for: agent.id) else { continue }
                items.append(.init(agent: agent, hostName: host.name, projectName: place, kind: .grantRequest(request)))
            }
            // The Dispatcher is listed with its own name in place of a project's.
            let places = host.projects.map { ($0.name, $0.agents) } + (host.dispatcherAgent.map { [(CompanionDispatcher.name, [$0])] } ?? [])
            for (place, agents) in places {
                for agent in agents where agent.status.needsYou {
                    let conversationItems = decisions.map { $0[agent.id] ?? [] } ?? conversation(for: agent.id).items
                    let pendingQuestion = conversationItems.lazy.compactMap { item -> CompanionQuestion? in
                        if case .question(let question) = item, question.resolution == .pending { return question }; return nil
                    }.first
                    let kind: CompanionAttentionItem.Kind
                    if let approval = Self.pinnedApproval(in: conversationItems) { kind = .approval(approval) }
                    else if let pendingQuestion { kind = .question(pendingQuestion) }
                    else if agent.status == .failed { kind = .failure }
                    else { kind = .unreviewed }
                    items.append(.init(agent: agent, hostName: host.name, projectName: projectName(for: agent.id) ?? place, kind: kind))
                }
            }
        }
        return items.enumerated().sorted { lhs, rhs in
            let left = lhs.element, right = rhs.element
            // Oldest first; an agent with no start time sorts as the oldest, as on the desktop.
            let leftSince = left.since ?? .distantPast, rightSince = right.since ?? .distantPast
            return leftSince == rightSince ? lhs.offset < rhs.offset : leftSince < rightSince
        }.map(\.element)
    }

    /// The Needs you badge: agents waiting on you on a connected desktop, helper and grant requests, and Dispatcher
    /// helpers' permission requests.
    var needsYouCount: Int { needsYouCount(now: clock.now()) }

    func needsYouCount(now: Date) -> Int {
        let operable = hosts.filter(\.connection.canOperate)
        return operable.flatMap(\.allAgents).filter { $0.status.needsYou }.count
            + operable.reduce(0) { $0 + helperRequests(on: $1, now: now).count + grantRequests(on: $1, now: now).count + $1.dispatcherHelperPermissions.count }
    }

    /// A desktop's waiting grant requests, when it can take answers: unexpired ones whose agent is listed.
    func grantRequests(on host: CompanionHost, now: Date = Date()) -> [CompanionGrantRequest] {
        guard host.canAnswerGrantRequests else { return [] }
        let listed = Set(host.allAgents.map(\.id))
        return host.grantRequests.filter {
            listed.contains($0.agentTarget) && !$0.isExpired(at: now) && (!$0.isAppUpdate || host.canUpdateApp)
        }
    }

    /// Chat shows the same waiting rows as Needs you, scoped to this agent's full desktop/project identity.
    func grantRequests(for target: CompanionTarget, now: Date? = nil) -> [CompanionGrantRequest] {
        let state = agentState(for: target)
        _ = state.grantRequests
        let currentNow = now ?? clock.now()
        return state.allGrantRequests.filter { !$0.isExpired(at: currentNow) }
    }

    /// A desktop's waiting helper requests, when it can take answers: unexpired ones whose agent is listed.
    func helperRequests(on host: CompanionHost, now: Date = Date()) -> [CompanionHelperRequest] {
        guard host.canAnswerHelperRequests else { return [] }
        let listed = Set(host.allAgents.map(\.id))
        return host.helperRequests.filter { request in
            listed.contains(request.agentTarget) && (request.expiresAt.map { $0 > now } ?? true)
        }
    }

    /// An agent's latest activity: the desktop's `lastActivityAt`, or a newer message in its loaded conversation.
    func lastActivity(of agent: CompanionAgent) -> Date? {
        [agent.lastActivity, conversationState(for: agent.id).latestMessageAt].compactMap { $0 }.max()
    }

    /// The latest activity of any agent in the project.
    func lastActivity(for project: CompanionProjectTarget) -> Date? {
        host(for: .init(hostID: project.hostID, projectID: project.projectID, agentID: ""))?
            .projects.first { $0.id == project.projectID }?.agents.compactMap { lastActivity(of: $0) }.max()
    }

    /// Every agent, those waiting on you first, then by last activity, then in desktop order.
    func agentsNeedsYouFirst() -> [CompanionAgent] {
        let activity = Dictionary(allAgents.map { ($0.id, lastActivity(of: $0)) }, uniquingKeysWith: { first, _ in first })
        return allAgents.enumerated().sorted { lhs, rhs in
            let left = lhs.element, right = rhs.element
            if left.status.needsYou != right.status.needsYou { return left.status.needsYou }
            switch (activity[left.id] ?? nil, activity[right.id] ?? nil) {
            case let (a?, b?) where a != b: return a > b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }
}
