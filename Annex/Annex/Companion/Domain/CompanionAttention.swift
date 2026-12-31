import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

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
        let id: String
        let isConnecting: Bool
    }

    let unavailableHosts: [UnavailableHost]
    let emptyTitle: String
    let emptyDetail: String
    let emptySystemImage: String

    init(hosts: [CompanionHost]) {
        // The connection banner owns desktop labels, last-seen text and retry targets.
        unavailableHosts = hosts.compactMap { host in
            host.showsCurrentWork ? nil : UnavailableHost(id: host.id, isConnecting: host.connection.isRecovering)
        }
        if hosts.isEmpty {
            (emptyTitle, emptyDetail, emptySystemImage) = ("No computers paired", "Pair a computer to see what needs you.", "desktopcomputer")
        } else if !unavailableHosts.isEmpty {
            (emptyTitle, emptyDetail, emptySystemImage) = ("No requests to show", "Pending items may be missing while a computer is unavailable.", "wifi.slash")
        } else if hosts.contains(where: { !$0.hasLoadedCatalog || $0.isFreshening }) {
            (emptyTitle, emptyDetail, emptySystemImage) = ("No requests to show", "Computer information is still loading. Pending items may be missing.", "arrow.triangle.2.circlepath")
        } else {
            let working = CompanionHomeSummary(hosts: hosts, needsYou: 0).working
            (emptyTitle, emptyDetail, emptySystemImage) = ("All caught up",
                working == 0 ? "Nothing is waiting on you." : "\(working) agents are working. They'll show up here when they need you.",
                "checkmark.circle")
        }
    }

    /// Quiet availability line for the Needs you header (or first scrolling row at accessibility text sizes).
    static func connectionSummary(in hosts: [CompanionHost]) -> String? {
        let unavailable = hosts.filter { !$0.showsCurrentWork }
        if unavailable.count == 1 {
            let host = unavailable[0]
            return "\(host.name) \(host.connection.label.lowercased())"
        }
        if !unavailable.isEmpty {
            return "\(unavailable.count) computers not connected"
        }
        if hosts.contains(where: { !$0.hasLoadedCatalog || $0.isFreshening }) {
            return CompanionHomeSummary.fresheningLabel
        }
        return nil
    }

    /// The Needs you navigation subtitle text for `requestCount` and `connectionSummary`.
    /// At accessibility sizes, availability moves to the first scrolling row so the native subtitle does not clip.
    static func subtitleText(requestCount: Int, connectionSummary: String?, isAccessibilitySize: Bool = false) -> String {
        let count = "\(requestCount) \(requestCount == 1 ? "request" : "requests")"
        let connection = isAccessibilitySize ? nil : connectionSummary
        return [count, connection].compactMap { $0 }.joined(separator: " · ")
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
        switch kind {
        case .helperRequest(let request): request.requestedAt
        case .grantRequest(let request): request.requestedAt
        case .dispatcherHelperPermission(let permission): permission.approval.requestedAt
        default: agent.detail?.since
        }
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
        case .approval(let approval): Self.approvalPrompt(approval)
        case .dispatcherHelperPermission(let permission): Self.approvalPrompt(permission.approval)
        case .question(let question): question.prompts.first?.text
        case .helperRequest(let request): request.task
        // The card shows the request's detail, arguments and reason itself.
        case .grantRequest, .failure, .unreviewed: nil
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
        let name: String? = switch kind {
        case .approval(let approval): approval.toolName
        case .dispatcherHelperPermission(let permission): permission.approval.toolName
        case .unreviewed where agent.status == .approval: agent.detail?.toolName
        default: nil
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

    /// A plain message bookmark can only belong to a message. Strip its prefix once per scan.
    /// A "#" may belong to the ID itself or introduce a slice, so keep the full matching rules there.
    static func lastIndex(of entryID: String, in rows: [Self]) -> Int? {
        let prefix = CompanionTimelineItem.messagePrefix.utf8
        if entryID.utf8.starts(with: prefix), !entryID.utf8.contains(UInt8(ascii: "#")) {
            let id = String(decoding: entryID.utf8.dropFirst(prefix.count), as: UTF8.self)
            return rows.lastIndex { row in
                guard case .item(.message(let message)) = row else { return false }
                return message.id == id
            }
        }
        return rows.lastIndex { $0.contains(entryID: entryID) }
    }

    func contains(entryID: String) -> Bool {
        switch self {
        case .item(.message(let message)):
            let messageID = id
            return messageID == entryID || (message.role != .user && entryID.hasPrefix(messageID + "#"))
        case .activity(let parts) where !parts.isEmpty:
            guard entryID.hasPrefix("activity:") else { return false }
            return parts.contains { "activity:\($0.id)" == entryID }
        case .desktopQuestions(let group):
            return group.contains(entryID: entryID)
        default:
            return id == entryID
        }
    }

    /// Preserves raw UTF-8 file-target distinctions for tools, tool groups, activities, and messages (#1229).
    func hasRawEqualFileInputs(to other: Self) -> Bool {
        switch (self, other) {
        case (.item(let a), .item(let b)): a.hasRawEqualFileInputs(to: b)
        case (.tools(let a), .tools(let b)):
            a.count == b.count && zip(a, b).allSatisfy { $0.hasRawEqualFileInputs(to: $1) }
        case (.activity(let a), .activity(let b)):
            a.count == b.count && zip(a, b).allSatisfy { $0.hasRawEqualFileInputs(to: $1) }
        case (.routed(let a, let ia), .routed(let b, let ib)):
            ia == ib && a.hasRawEqualFileInputs(to: b)
        case (.desktopQuestions, .desktopQuestions):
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
        var tools = 0, messages = 0, images = 0
        var running = false
        for part in parts {
            switch part {
            case .tool(let tool):
                tools += 1
                images += tool.images.count
                if tool.state == .running { running = true }
            case .routed(let message, let index):
                messages += 1
                if index == 0 { images += message.images.count }
            case .empty: break
            }
        }
        var labels: [String] = []
        if tools > 0 { labels.append("\(tools) tool \(tools == 1 ? "call" : "calls")") }
        if messages > 0 { labels.append("\(messages) \(messages == 1 ? "message" : "messages")") }
        if images > 0 { labels.append("\(images) \(images == 1 ? "attachment" : "attachments")") }
        if running { labels.append("Running…") }
        return labels.joined(separator: " · ")
    }
}

extension CompanionTool {
    var isFailure: Bool { state == .failed || (exitCode.map { $0 != 0 } ?? false) }
    var requiresAttention: Bool { isFailure || awaitsApproval }
    /// Only the last nonblank line and the existence of a seventh matter to a failure card.
    /// As with split(separator: "\n"), a CRLF pair is one Character and doesn't split a line.
    private func outputLine(fromEnd offset: Int) -> Substring? {
        guard let output else { return nil }
        let whitespace = CharacterSet.whitespacesAndNewlines
        var remaining = offset
        let scalars = output.unicodeScalars
        var end = scalars.endIndex
        var i = end
        var hasText = false
        while i > scalars.startIndex {
            let next = i
            scalars.formIndex(before: &i)
            let scalar = scalars[i]
            if scalar == "\n", i == scalars.startIndex || scalars[scalars.index(before: i)] != "\r" {
                if hasText {
                    remaining -= 1
                    if remaining == 0 { return output[next..<end] }
                }
                hasText = false
                end = i
            } else if !hasText && !whitespace.contains(scalar) {
                hasText = true
            }
        }
        return hasText && remaining == 1 ? output[..<end] : nil
    }

    var outputOpenByDefault: Bool { awaitsApproval || (isFailure && outputLine(fromEnd: 7) == nil) }
    var outputPreview: String { outputLine(fromEnd: 1).map(String.init) ?? "" }
}

/// The desktop's folding (`buildStreamBlocks`, `exploreLabel` in `view-model.ts`).
enum CompanionTimelineFolding {
    /// Routine tools fold together; routed messages remain readable in chronological order.
    static func rows(for items: [CompanionTimelineItem], collapseDesktopQuestions: Bool = false) -> [CompanionTimelineRow] {
        let desktopQuestions = collapseDesktopQuestions ? CompanionDesktopQuestions(items: items) : nil
        // Match by ID, including repeated requests, without searching the group for each question.
        let desktopIDs = desktopQuestions.map { Set($0.questions.lazy.map(\.id)) }
        var waitingToolIDs: Set<String> = []
        for case .approval(let approval) in items {
            if let id = approval.toolCallID, [.pending, .submitting, .uncertain].contains(approval.resolution) {
                waitingToolIDs.insert(id)
            }
        }
        var rows: [CompanionTimelineRow] = []
        var run: [CompanionActivityPart] = []
        // Empty replies only join a run if another routine tool from the same helper follows.
        var carried: [CompanionMessage] = []
        var runSubagentID: String?
        func flush() {
            guard !run.isEmpty else { return }
            rows.append(.activity(run))
            run = []
            runSubagentID = nil
            for message in carried { rows.append(.item(.message(message))) }
            carried = []
        }
        for item in items {
            switch item {
            case .question(let question) where desktopIDs?.contains(question.id) == true:
                flush()
                if let desktopQuestions, question.id == desktopQuestions.questions.first?.id {
                    rows.append(.desktopQuestions(desktopQuestions))
                }
            case .tool(var tool) where waitingToolIDs.contains(tool.id):
                flush()
                tool.awaitsApproval = true
                rows.append(.item(.tool(tool)))
            case .tool(let tool) where !tool.requiresAttention && tool.images.isEmpty:
                if runSubagentID != tool.subagentID {
                    flush()
                    runSubagentID = tool.subagentID
                }
                if !carried.isEmpty {
                    for message in carried { run.append(.empty(message)) }
                    carried = []
                }
                run.append(.tool(tool))
            case .message(let message) where message.role == .assistant && message.text.isEmpty && !message.isStreaming
                && !run.isEmpty && runSubagentID == message.subagentID:
                carried.append(message)
            case .message(let message) where message.role == .user && message.delivery == .confirmed && (message.queueState == nil || message.queueState == .delivered || message.queueState == .removed):
                flush()
                if case .others(let parts) = message.display {
                    for index in parts.indices { rows.append(.routed(message, index)) }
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
    var allAgents: [CompanionAgent] { CompanionHost.listedAgents(in: hosts) }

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
    /// offline desktop's agents are left to its reconnect card; one only freshening keeps its own, not yet answerable. Observes decision changes rather than chat chunks.
    func attentionItems(now: Date = Date()) -> [CompanionAttentionItem] {
        attentionItems(now: now, includesDispatcherHelpers: true)
    }

    /// Same attention semantics, observing only decision changes instead of all chat chunks. Home lists agents, so
    /// requests that belong to no listed agent, such as Dispatcher helpers', stay in Needs you.
    func homeAttentionItems(now: Date = Date()) -> [CompanionAttentionItem] {
        attentionItems(now: now, includesDispatcherHelpers: false)
    }

    private func attentionItems(now: Date, includesDispatcherHelpers: Bool) -> [CompanionAttentionItem] {
        let decisions = homeDecisionItems
        var items: [CompanionAttentionItem] = []
        for host in hosts where host.showsCurrentWork {
            func appendRequest(_ target: CompanionTarget, kind: CompanionAttentionItem.Kind) {
                guard let agent = host.agent(for: target), let place = projectName(for: agent.id) else { return }
                items.append(.init(agent: agent, hostName: host.name, projectName: place, kind: kind))
            }
            if includesDispatcherHelpers {
                for permission in host.dispatcherHelperPermissions {
                    items.append(.init(agent: permission.agent, hostName: host.name, projectName: CompanionDispatcher.name,
                                       kind: .dispatcherHelperPermission(permission)))
                }
            }
            for request in helperRequests(on: host, now: now) { appendRequest(request.agentTarget, kind: .helperRequest(request)) }
            for request in grantRequests(on: host, now: now) {
                if !request.showsWithoutAgent {
                    appendRequest(request.agentTarget, kind: .grantRequest(request))
                } else if includesDispatcherHelpers {
                    items.append(.init(agent: request.standInAgent, hostName: host.name, projectName: request.originName ?? "Clubhouse",
                                       kind: .grantRequest(request)))
                }
            }
            // The Dispatcher is listed with its own name in place of a project's.
            let places = host.projects.map { ($0.name, $0.agents) } + (host.dispatcherAgent.map { [(CompanionDispatcher.name, [$0])] } ?? [])
            for (place, agents) in places {
                for agent in agents where agent.status.needsYou {
                    let conversationItems = decisions[agent.id] ?? []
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
        // Keep the existing missing-date sentinel. Ties stay in desktop order.
        guard items.count > 1 else { return items }
        let dates = items.map { ($0.since ?? .distantPast).timeIntervalSinceReferenceDate }
        if dates.indices.dropFirst().allSatisfy({ dates[$0 - 1] <= dates[$0] }) { return items }
        return items.indices.sorted { dates[$0] < dates[$1] }.map { items[$0] }
    }

    private func activeRequests<T>(_ requests: [T], on host: CompanionHost, target: (T) -> CompanionTarget, expired: (T) -> Bool) -> [T] {
        guard host.canControl, !requests.isEmpty else { return [] }
        // Look for one target directly. For a batch, index just the listed IDs once.
        let dispatcher = host.dispatcher?.liveAgent?.id
        if requests.count == 1 {
            let id = target(requests[0])
            let listed = id == dispatcher || host.projects.contains { project in
                project.agents.contains { $0.id == id }
            }
            return listed && !expired(requests[0]) ? requests : []
        }
        let size = host.projects.reduce(0) { $0 + $1.agents.count }
        var listed = Set<CompanionTarget>(minimumCapacity: size + 1)
        for project in host.projects {
            for agent in project.agents { listed.insert(agent.id) }
        }
        if let dispatcher { listed.insert(dispatcher) }
        return requests.filter { listed.contains(target($0)) && !expired($0) }
    }

    /// A desktop's waiting grant requests, when it can take answers: unexpired ones whose agent is listed, then those
    /// that show without one. A request relayed from a computer this device also controls is left to that computer.
    func grantRequests(on host: CompanionHost, now: Date = Date()) -> [CompanionGrantRequest] {
        let agentless = host.grantRequests.filter(\.showsWithoutAgent)
        guard !agentless.isEmpty else { return activeRequests(host.grantRequests, on: host, target: \.agentTarget) { $0.isExpired(at: now) } }
        guard host.canControl else { return [] }
        let owned = activeRequests(host.grantRequests.filter { !$0.showsWithoutAgent }, on: host, target: \.agentTarget) { $0.isExpired(at: now) }
        return owned + agentless.filter { request in
            !request.isExpired(at: now) && !hosts.contains { $0.id == request.originMachine && $0.showsCurrentWork && $0.canControl }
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
        activeRequests(host.helperRequests, on: host, target: \.agentTarget) { $0.isExpired(at: now) }
    }

    /// An agent's latest activity: the desktop's `lastActivityAt`, or a newer message in its loaded conversation.
    func lastActivity(of agent: CompanionAgent) -> Date? {
        guard let latest = conversationState(for: agent.id).latestMessageAt else { return agent.lastActivity }
        guard let recorded = agent.lastActivity else { return latest }
        return recorded < latest ? latest : recorded
    }

    /// Every agent, those waiting on you first, then by last activity, then in desktop order.
    func agentsNeedsYouFirst() -> [CompanionAgent] {
        let agents = allAgents
        let activity = Dictionary(agents.map { ($0.id, lastActivity(of: $0)) }, uniquingKeysWith: { first, _ in first })
        return CompanionProjectOrdering.newestFirst(agents) { ($0.status.needsYou, activity[$0.id] ?? nil) }
    }
}
