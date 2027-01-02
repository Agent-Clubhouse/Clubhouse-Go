import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Identity includes the host and project: desktop-local IDs are not globally unique.
nonisolated struct CompanionTarget: Hashable, Codable, Sendable, Identifiable {
    var hostID: String
    var projectID: String
    var agentID: String
    var id: Self { self }
}

struct CompanionProjectTarget: Hashable, Sendable, Identifiable {
    var hostID: String
    var projectID: String
    var id: Self { self }
}

enum CompanionConnection: Equatable, Sendable {
    case offline
    case connecting
    case reconnecting
    case synchronizing
    case connected
    case failed(String)

    /// The computer runs a Clubhouse from before 0.43 (`AnnexTransportError.desktopTooOld`).
    static let desktopTooOld = Self.failed("Update Clubhouse on this computer to version 0.43 or later. Your device connects by itself after the update.")

    var canOperate: Bool { self == .connected }
    var label: String {
        switch self {
        case .desktopTooOld: "Needs update"
        case .offline, .failed: "Offline"
        // A first connection cannot truthfully be called a reconnection.
        case .connecting: "Connecting"
        case .reconnecting, .synchronizing: "Reconnecting"
        case .connected: "Connected"
        }
    }
    var symbol: String? {
        switch self {
        case .offline, .failed: "wifi.slash"
        case .connecting, .reconnecting, .synchronizing, .connected: nil
        }
    }
    /// The state as a sentence about one desktop, such as "Looking for Mac…".
    func sentence(hostName name: String) -> String {
        switch self {
        case .offline: "\(name) is offline"
        case .connecting, .synchronizing: "Connecting to \(name)…"
        case .reconnecting: "Looking for \(name)…"
        case .connected: "\(name) is connected"
        case .desktopTooOld: "Update Clubhouse on \(name)"
        case .failed: "\(name) has a connection issue"
        }
    }
    var detail: String {
        switch self {
        case .offline: "Your conversation and draft stay here. Retry to continue."
        case .connecting: "Connecting securely to your computer."
        case .reconnecting: "Waiting for your computer. Your draft is safe."
        case .synchronizing: "Refreshing the conversation before you continue."
        case .connected: "Your computer is ready."
        case .failed(let message): message
        }
    }
}

struct CompanionHost: Identifiable, Sendable, Equatable {
    /// Which authenticated pairing this host's content belongs to. A change closes open file previews.
    var contentPermissionScope: String? = nil
    var desktopClient: AnnexPeerClientInfo? = nil
    var desktopVersionDisplay: String { desktopClient?.versionDisplay ?? "Version: unknown · Build: unknown" }
    var id: String
    var name: String
    var endpoint: String
    var connection: CompanionConnection { didSet { catalogRefreshFailed = false } }
    /// The last catalog refresh failed on a live connection. With a loaded catalog the host stays `.connected` on its
    /// last-known rows (#1349); before any has loaded, or when the desktop refused this pairing, it is `.failed`. A retry
    /// is scheduled except after a refusal. A successful refresh or any connection change clears it.
    var catalogRefreshFailed = false
    /// When this computer was last reachable: set as a live connection ends, or from another computer's presence
    /// report while this one is away. Not updated while connected, so it never churns the host's observers.
    var lastSeen: Date?
    var projects: [CompanionProject]
    var projectLinks: AnnexProjectLinks?
    var projectLinksError: String?
    /// Set only after a complete catalog from this desktop. Unknown agents remain loading until then.
    var hasLoadedCatalog = false
    /// The desktop sends the first screen ahead of the rest (`progressiveSnapshot` v1), so a reconnect is over almost at
    /// once and what was loaded keeps showing meanwhile.
    var freshensQuietly = false
    /// What's shown is from before the connection now being restored. Nothing can be sent until it is.
    var isFreshening: Bool { freshensQuietly && hasLoadedCatalog && connection.isRecovering }
    /// Its agents and requests are listed as current: live, or just being checked again.
    var showsCurrentWork: Bool { connection.canOperate || isFreshening }
    /// Set while synchronizing, once this connection's capabilities are read and applied: chat history can be read
    /// before the rest of the catalog arrives. It never permits a command; `connection.canOperate` still gates those.
    var historyReadable = false
    /// The open conversation may reload its history: the host is connected, or it is synchronizing and readable.
    var canReadHistory: Bool { connection.canOperate || (connection == .synchronizing && historyReadable) }
    var snapshotTruncationNotice: String?
    /// Nil when the desktop has not reported a literal rich-content setting. Only true permits reads.
    var richContentAvailable: Bool? = nil
    /// The desktop lets this device control it. Set whenever capabilities are read, and kept while disconnected or in
    /// the background; false before the first read and after a shutdown. `connection.canOperate` still decides whether
    /// anything can be sent now.
    var canControl = false
    var groupProjects: [CompanionGroupProject]?
    var groupProjectsError: String?
    var providerV2Advertised = false
    var providerApplyV2: AnnexProviderApplyV2Capability?
    var providerStartV2: AnnexProviderStartV2Capability?
    var helperRouting: AnnexCapabilities.HelperRouting?
    /// The last Settings > Dispatcher read or result. Re-read on `dispatcher:changed` and when the snapshot's Dispatcher changes; nil while it is off.
    var dispatcherSettings: CompanionDispatcherSettings?
    var helperRoutingRevision: String?
    var helperRoutingLabels: CompanionHelperRouting.Labels = [:]
    /// The desktop's active theme colors, from its snapshot and `theme:changed`.
    var theme: CompanionDesktopTheme?
    var providers: [CompanionProvider] = []
    /// Image upload limits. Nil when the desktop is too old to take images: messages are text only.
    var attachments: CompanionAttachmentLimits?
    /// Helper starts and disposes orchestrators asked the user to decide, oldest first, from the desktop's snapshot.
    var helperRequests: [CompanionHelperRequest] = []
    /// Clubhouse permission requests waiting on the user, oldest first, from the desktop's snapshot. A Manage devices
    /// call that names this device is never listed: only the desktop or another device can answer it.
    var grantRequests: [CompanionGrantRequest] = []
    /// What each agent presents in its desktop sidebar (`artifactPresentations`), at most one per agent.
    var artifactPresentations: [CompanionArtifactPresentation] = []
    /// The desktop offers `agentArtifacts.presentation` v1. Without it no presentation is shown.
    var artifactPresentationsSupported = false
    /// Dispatcher helpers' waiting permission requests, from `agentState`. Kept out of `projects`, so helpers never list as agents.
    var dispatcherHelperPermissions: [CompanionDispatcherHelperPermission] = []
    var controlEpoch: String?
    var appUpdate: AnnexAppUpdate?
    var appUpdateRevision = UUID()
    var appUpdateEventRevision = UUID()
    var appUpdateError: String?
    var appUpdateOutcome: String?
    /// Each project's pins, mark and idle flag from the snapshot. Nil until the desktop sends it (after its one-time migration).
    var projectState: [String: CompanionProjectState]?
    /// Local snapshot identity, never a desktop edit clock or a wire field. Receipts cannot replace a newer snapshot.
    var projectStateRevision: UUID?
    /// The desktop's idle window in days, for display. 0 is never.
    var idleDays: Int?
    /// Each project's "Finished, waiting on you", newest first, from the snapshot. Nil until the desktop sends it (after its one-time migration).
    var finishedQuickAgents: [String: [CompanionFinishedRun]]?
    /// Project and agent terminals (`terminal` v1). Nil when the desktop has none: every terminal entry point is hidden.
    var terminal: CompanionTerminalSupport?
    /// The desktop's app-wide Dispatcher (`dispatcher` v1). Nil on desktops without one. Kept out of `projects`, so it
    /// never sorts, pins, idles or spawns like a project.
    var dispatcher: CompanionDispatcher?
    var dispatcherPresence: CompanionDispatcherPresence?

    /// The snapshot's chosen chat identity, with settings supplying any later rename.
    var dispatcherAgent: CompanionAgent? {
        guard var agent = dispatcher?.liveAgent else { return nil }
        let chosen = dispatcherSettings.flatMap { $0.agentID == agent.id.agentID ? $0.identity.name : nil }
        if let chosen {
            agent.name = chosen
        } else {
            agent.name = agent.displayName
        }
        return agent
    }
    var dispatcherDisplayName: String { dispatcherAgent?.displayName ?? CompanionDispatcher.name }
    /// Every listed agent, including the enabled Dispatcher.
    var allAgents: [CompanionAgent] {
        // A single project can share its array until a Dispatcher needs to be appended.
        if projects.count <= 1 {
            var agents = projects.first?.agents ?? []
            if let dispatcher = dispatcherAgent {
                agents.reserveCapacity(agents.count + 1)
                agents.append(dispatcher)
            }
            return agents
        }
        var agents: [CompanionAgent] = []
        agents.reserveCapacity(agentCapacity)
        appendAgents(to: &agents)
        return agents
    }

    /// Reserve one slot for an enabled Dispatcher even while its record is loading.
    private var agentCapacity: Int {
        projects.reduce(dispatcher?.isVisible == true ? 1 : 0) { $0 + $1.agents.count }
    }

    private func appendAgents(to agents: inout [CompanionAgent]) {
        for project in projects { agents.append(contentsOf: project.agents) }
        if let dispatcher = dispatcherAgent { agents.append(dispatcher) }
    }

    /// Append each desktop directly so the store never has to copy per-desktop lists.
    static func listedAgents(in hosts: [Self]) -> [CompanionAgent] {
        if hosts.count == 1, let host = hosts.first { return host.allAgents }
        var agents: [CompanionAgent] = []
        agents.reserveCapacity(hosts.reduce(0) { $0 + $1.agentCapacity })
        for host in hosts { host.appendAgents(to: &agents) }
        return agents
    }

    /// The agent behind a target: in its project, or the Dispatcher.
    func agent(for target: CompanionTarget) -> CompanionAgent? {
        if let agent = dispatcherAgent, agent.id == target { return agent }
        return projects.first { $0.id == target.projectID }?.agents.first { $0.id == target }
    }
    /// The target is the Dispatcher's, by the project id the desktop gives it.
    func isDispatcher(_ target: CompanionTarget) -> Bool {
        target.hostID == id && dispatcher.map { $0.projectID == target.projectID } == true
    }

}

/// The desktop's app-wide Dispatcher (#2533): one durable agent outside every project that coordinates orchestrators.
/// It shows as a pinned row above the projects while it's on.
struct CompanionDispatcher: Sendable, Equatable {
    static let name = "Dispatcher"
    nonisolated static func chatDisplayName(_ value: String?) -> String {
        let name = value ?? ""
        return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.name : name
    }
    static let defaultProjectID = "__dispatcher__"
    /// The desktop's Settings › Dispatcher notes.
    static let layoutOffNote = "The Dispatcher needs the new layout. Turn off Classic layout in Settings > Display & UI on the computer, then restart Clubhouse."
    static let offNote = "Turning it off stops it. Its folder and notes are kept, so turning it back on carries on where it left off."
    /// Inline composer disabled reason while a live Dispatcher voice call is active (matches Desktop PR #5934).
    static let voiceCallInlineLockReason = "Voice call in progress — end the call to send messages here."
    /// Refusal fallback for HTTP 409 `voice_call_active` when Desktop omits or echoes the code.
    static let voiceCallActiveRefusal = "Dispatcher Chat is paused while a voice call is active. End the voice call to send messages here."
    /// The desktop reports that the Dispatcher is on.
    var enabled: Bool
    var newLayout = true
    /// The project id its agent is listed under, as the desktop sends it.
    var projectID = Self.defaultProjectID
    /// True while a live voice call with the Dispatcher (desktop or paired device) is starting or active.
    var voiceCallActive = false
    var isVisible: Bool { enabled }
    /// Its desktop record.
    var agent: CompanionAgent?
    /// Its agent while on.
    var liveAgent: CompanionAgent? { isVisible ? agent : nil }
    /// Use the same identity as the composer, with a feature-name fallback until its agent is available.
    var displayName: String { liveAgent?.displayName ?? Self.name }
    /// On, but its agent hasn't arrived yet.
    var isLoading: Bool { enabled && agent == nil }
    /// Why it can't be turned on from here, or nil when it can.
    var turnOnBlocker: String? { newLayout ? nil : Self.layoutOffNote }
}

/// A helper start or dispose an orchestrator asked the user to decide (the snapshot's `helperRequests`).
/// The desktop shows it under Needs you: a start on the orchestrator's row, a dispose on the helper's.
struct CompanionHelperRequest: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable { case start, dispose }
    /// What disposing would lose, from the desktop's checks.
    struct Dispose: Sendable, Equatable {
        var uncommittedFiles = 0
        var unpushedCommits = 0
        /// Information only: disposing never deletes a remote branch. Nil when no base branch was found.
        var unmergedCommits: Int?
        /// A check that couldn't run. The helper can't be disposed then, only declined.
        var checkError: String?
        /// The orchestrator asked to force. The desktop refuses that; only the user's own Dispose anyway counts.
        var forceRequested = false
        /// Uncommitted files or unpushed commits: approving is "Dispose anyway".
        var workAtRisk = false
        var canDispose = true
    }
    /// The desktop's request id. A dispose gets a new one when its checks change.
    var id: String
    var hostID: String
    var projectID: String
    var kind: Kind
    var requesterID: String
    var requesterName: String
    /// Nil for a start: the helper has no id until it is approved.
    var helperID: String?
    var helperName: String
    var requestedAt: Date?
    var expiresAt: Date?
    /// The desktop's Needs you line.
    var summary: String
    /// For a start: what the helper is asked to do.
    var task: String?
    var requestedRouting: CompanionRequestedRouting?
    var startWarning: CompanionHelperStartWarning?
    var dispose: Dispose?

    /// The agent whose Needs you row shows it: the helper for a dispose, the orchestrator for a start.
    var agentTarget: CompanionTarget {
        .init(hostID: hostID, projectID: projectID, agentID: kind == .dispose ? (helperID ?? requesterID) : requesterID)
    }
    /// Stays the same when a dispose is reissued with new checks, so its error and progress stay with it.
    var slot: String { kind == .dispose ? "dispose:\(hostID):\(helperID ?? id)" : "start:\(hostID):\(id)" }
    /// Identifies this specific request instance on its host (distinct across reissued disposes) (#1237).
    var requestKey: String { "\(hostID):\(id)" }
    func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }
    /// Approving needs a confirmation first: a dispose deletes the helper's folder and branch.
    var approveLabel: String {
        guard kind == .dispose else { return "Approve" }
        return dispose?.workAtRisk == true ? "Dispose anyway" : "Dispose"
    }
    var canApprove: Bool { kind == .start || dispose?.canDispose == true }
}

/// A Clubhouse permission request (the snapshot's `grantRequests`): an agent's Clubhouse MCP call held for Ask first,
/// or the agent asking for a permission for itself (`request_grant`). Not a CLI permission request and not a helper request.
struct CompanionGrantRequest: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable { case call, grant }
    /// The answers the desktop takes for a request. Offer exactly those the request lists.
    typealias Answer = AnnexCommand.GrantAnswer
    /// The desktop's request id (`grant_…`).
    var id: String
    var hostID: String
    /// The asking agent's project, or the Dispatcher's project id.
    var projectID: String
    var kind: Kind
    var agentID: String
    var agentName: String
    /// What the permission lets it do, in the desktop's words ("Manage devices").
    var actionLabels: [String]
    /// Where: "the app", or a project.
    var whereLabel: String?
    /// The held call's tool, for a `call`.
    var toolName: String?
    /// The desktop's line above the request.
    var summary: String
    /// The host's plain-words line for the call, such as which device it removes.
    var detail: String?
    /// The call's arguments in full, as JSON. Allow once covers exactly these, so they are shown whole.
    var arguments: String?
    /// The agent's reason, in its own words.
    var reason: String?
    /// The desktop's line under the request: what Allow does.
    var allowEffect: String?
    var requestedAt: Date?
    var expiresAt: Date?
    /// What this request takes, in the desktop's order.
    var answers: [Answer]
    var update: AnnexUpdateReview?
    var controlEpoch: String?
    /// The permissions it needs, by the desktop's ids ("connection.manage").
    var actions: [String] = []
    /// The host's whole review text and the call's arguments exactly as sent, empty strings included: the digest covers them.
    var details: String?
    var rawArguments: String?
    /// The desktop couldn't send the whole request, so it can only be allowed there.
    var reviewUnavailable = false
    var reviewUnavailableReason: String?
    /// The computer that holds the request, when another one lists it here.
    var originMachine: String?
    var originName: String?
    var originRequestID: String?
    /// The desktop's structured reviews as sent. CompanionGrantReview.swift reads them.
    var deleteReview: AnnexJSON?
    var remoteCreateReview: AnnexJSON?
    var browserEvaluateReview: AnnexJSON?
    var grantChangeReview: AnnexJSON?
    var importReview: AnnexJSON?
    var agentReview: AnnexJSON?
    var fileOfferReview: AnnexJSON?
    /// How an answered file offer ended. Not a request: it takes no answer.
    var fileOfferOutcome: AnnexJSON?
    var isAppUpdate: Bool { update != nil || toolName == "request_app_update" }

    /// The agent whose Needs you row shows it.
    var agentTarget: CompanionTarget { .init(hostID: hostID, projectID: projectID, agentID: agentID) }
    /// The desktop's id for requests no agent made, such as a file offered by another computer.
    static let appProjectID = "__app__"
    /// Needs you lists it without a chat: its computer made it, or another computer's agent did.
    var showsWithoutAgent: Bool { !isAppUpdate && (projectID == Self.appProjectID || originMachine != nil) }
    /// Names such a request's card. Never added to a host's agents.
    var standInAgent: CompanionAgent {
        .init(id: .init(hostID: hostID, projectID: originMachine ?? projectID, agentID: agentID),
              name: agentName == Self.appProjectID ? "Clubhouse" : agentName, subtitle: "", status: .waiting)
    }
    /// Unique across desktops.
    var slot: String { "\(hostID):\(id)" }
    /// The Allow this request takes: once for a call, lasting for a grant.
    var allowAnswer: Answer? { answers.first(where: \.allows) }
    var canDecline: Bool { answers.contains(.decline) }
    func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }
}

nonisolated extension AnnexCommand.GrantAnswer {
    var label: String {
        switch self {
        case .allowOnce: "Allow once"
        case .allowLasting: "Allow"
        case .decline: "Decline"
        }
    }
    var allows: Bool { self != .decline }
}

/// The desktop's `/mobile/capabilities.attachments`.
struct CompanionAttachmentLimits: Sendable, Equatable {
    var imageTypes: [String]
    var maxImageBytes: Int
    var maxCount: Int
}

struct CompanionProject: Identifiable, Sendable, Equatable {
    var id: String
    var name: String
    var agents: [CompanionAgent]
    /// The desktop's identity for the project: an `AGENT_COLORS` id, an emoji, and its icon image.
    var color: String? = nil
    var emoji: String? = nil
    var icon: CompanionIconReference? = nil
    /// The project root reported by this desktop, not an agent's worktree or an inferred local path.
    var path: String? = nil
}

nonisolated extension CompanionRawPath {
    /// Exact raw UTF-8 byte equality for optional wire identifiers (#1281).
    static func sameUTF8(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case (let a?, let b?): sameUTF8(a, b)
        default: false
        }
    }

    /// Exact raw UTF-8 byte equality for ordered identifier lists (#1281).
    static func sameUTF8(_ lhs: [String], _ rhs: [String]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { sameUTF8($0, $1) }
    }

    /// Exact raw UTF-8 byte hashing matching `sameUTF8(_:_:)` across contiguous and bridged storage (#1281).
    static func hashUTF8(_ value: String, into hasher: inout Hasher) {
        hasher.combine(value.utf8.count)
        let hashed = value.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
            hasher.combine(bytes: UnsafeRawBufferPointer(bytes))
            return true
        }
        if hashed != true {
            Array(value.utf8).withUnsafeBytes { hasher.combine(bytes: $0) }
        }
    }
}

/// Byte-exact `Hashable` identity for wire identifiers (such as slash-command names) without copying bytes (#1281).
nonisolated struct CompanionExactIdentifier: Hashable, Sendable {
    let rawValue: String

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        CompanionRawPath.sameUTF8(lhs.rawValue, rhs.rawValue)
    }

    func hash(into hasher: inout Hasher) {
        CompanionRawPath.hashUTF8(rawValue, into: &hasher)
    }
}

struct CompanionAgent: Identifiable, Sendable, Equatable {
    var id: CompanionTarget
    var name: String
    var subtitle: String
    var status: CompanionAgentStatus
    /// The durable agent's catalog lifecycle, never inferred from a chat turn ending.
    var isSleepingOnDesktop: Bool?
    var model: String?
    /// The catalog's saved next-start model, separate from the live projection's `model`.
    var savedModel: String?
    var capabilities: CompanionCapabilities = []
    /// `chat`, `pty` or `headless` while the agent runs; nil when the desktop doesn't say (a sleeping agent).
    var executionMode: String?
    /// The desktop's last-activity time for this agent, when it sends one.
    var lastActivity: Date?
    /// Quick agents run one task and finish; durable agents sleep and wake.
    var isQuick = false
    /// A quick agent's process has exited (the desktop's `completed`, `failed` or `cancelled`).
    var hasExited = false
    /// Its exit code, from the desktop's `agent:completed`.
    var exitCode: Int?
    /// When the current turn started, from chat events. Nil between turns.
    var turnStartedAt: Date?
    /// Context fill from the latest chat `usage` event that reported it.
    var contextUsage: CompanionContextUsage?
    /// The desktop's identity for the agent: an `AGENT_COLORS` id, an emoji, and its icon image.
    var color: String? = nil
    var emoji: String? = nil
    var icon: CompanionIconReference? = nil
    /// Free Agent Mode bypasses every permission prompt, so nothing reaches Needs you. A safety signal.
    var access: CompanionPermissionLevel?
    /// The desktop's app-wide Dispatcher (`isDispatcher`). It has no project, Changes or helpers settings.
    var isDispatcher = false
    /// Snapshot and settings names are chosen chat identities, even when they match a controller role.
    var displayName: String {
        isDispatcher ? CompanionDispatcher.chatDisplayName(name) : name
    }
    /// The Orchestrate card's policy, from the catalog. Nil from desktops without `orchestration` v1, and for quick agents.
    var orchestration: CompanionOrchestration?
    /// Durable helper identity; quick-agent parent metadata belongs to a different payload.
    var parentAgentID: String?
    var routing: CompanionHelperRoutingDecision?
    /// What the desktop says the agent is doing (`detailedStatus`), for Needs you's wording and order.
    var detail: CompanionAgentDetail?
    /// The desktop has a previous session to resume (`hasSession`). Nil when the desktop doesn't say.
    var hasSession: Bool?
    /// The snapshot's branch and CLI id, for Agent details.
    var branch: String? = nil
    var orchestrator: String? = nil
    var sessionHistory: CompanionSessionHistorySupport? = nil
    /// What the agent's chat session reported about itself. Nil without one.
    var session: CompanionSessionFacts? = nil
    /// Model, effort and permission level, while a live session runs on a desktop that offers them. Nil hides the controls.
    var chatControls: CompanionChatControls?
    /// The composer's `/` menu, while a live session that reports commands runs on a desktop that sends them. Nil: no menu.
    var slashCommands: [CompanionSlashCommand]?
    /// Only chat-runtime agents take messages from the phone. A terminal agent is driven on the desktop.
    var runsInTerminal: Bool { executionMode.map { $0 != "chat" } ?? false }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.name == rhs.name
            && lhs.subtitle == rhs.subtitle
            && lhs.status == rhs.status
            && lhs.isSleepingOnDesktop == rhs.isSleepingOnDesktop
            && CompanionRawPath.sameUTF8(lhs.model, rhs.model)
            && CompanionRawPath.sameUTF8(lhs.savedModel, rhs.savedModel)
            && lhs.capabilities == rhs.capabilities
            && lhs.executionMode == rhs.executionMode
            && lhs.lastActivity == rhs.lastActivity
            && lhs.isQuick == rhs.isQuick
            && lhs.hasExited == rhs.hasExited
            && lhs.exitCode == rhs.exitCode
            && lhs.turnStartedAt == rhs.turnStartedAt
            && lhs.contextUsage == rhs.contextUsage
            && lhs.color == rhs.color
            && lhs.emoji == rhs.emoji
            && lhs.icon == rhs.icon
            && lhs.access == rhs.access
            && lhs.isDispatcher == rhs.isDispatcher
            && lhs.orchestration == rhs.orchestration
            && lhs.parentAgentID == rhs.parentAgentID
            && lhs.routing == rhs.routing
            && lhs.detail == rhs.detail
            && lhs.hasSession == rhs.hasSession
            && lhs.branch == rhs.branch
            && lhs.orchestrator == rhs.orchestrator
            && lhs.sessionHistory == rhs.sessionHistory
            && lhs.session == rhs.session
            && lhs.chatControls == rhs.chatControls
            && lhs.slashCommands == rhs.slashCommands
    }
}

/// How full an agent's context window is (`usage.context`).
nonisolated struct CompanionContextUsage: Sendable, Equatable {
    var used: Int
    var size: Int
    /// The usage event's own time. Older transcripts may omit it; never substitute local receipt or activity time.
    var reportedAt: Date? = nil
    /// Rounded, capped at 100 (`chatUsage`). Nil without a window size.
    var percent: Int? { size > 0 ? min(100, Int((Double(used) / Double(size) * 100).rounded())) : nil }
    /// A short token count, such as "128k".
    static func tokenLabel(_ count: Int) -> String { count.formatted(.number.notation(.compactName)).lowercased() }
}

/// The desktop's `AgentDetailedStatus`: its state (`needs_permission`, `tool_error`…), message, tool and when it began.
struct CompanionAgentDetail: Sendable, Equatable {
    var state: String?
    var message: String?
    var toolName: String?
    var since: Date?
}

/// How to wake a sleeping durable agent, as the desktop's row menu offers it.
enum CompanionWakeChoice: String, Sendable, CaseIterable, Identifiable {
    /// Resume the last session (`agent.start` with `resume: true`).
    case resume
    /// Start a fresh session (`resume: false`).
    case newSession
    /// The desktop doesn't say whether there's a session, so let it decide (`resume: true` falls back to fresh).
    case wake
    var id: Self { self }
    var resume: Bool { self != .newSession }
    var label: String {
        switch self {
        case .resume: "Wake & Resume"
        case .newSession: "Start New Session"
        case .wake: "Wake"
        }
    }
    var messageLabel: String {
        switch self { case .resume: "Resume"; case .newSession: "New session"; case .wake: "Resume if available" }
    }
    static func firstMessageChoices(hasSession: Bool?) -> [Self] {
        if hasSession == false { return [.newSession] }
        return [hasSession == true ? .resume : .wake, .newSession]
    }
    var systemImage: String { self == .newSession ? "plus" : "sun.max" }
    /// Resume only when there's a session to resume; both when there is, as the desktop does.
    static func choices(hasSession: Bool?) -> [Self] {
        switch hasSession {
        case true?: [.resume, .newSession]
        case false?: [.newSession]
        case nil: [.wake]
        }
    }
}

/// A provider the desktop can start agents with, from its snapshot `orchestrators`.
struct CompanionProvider: Identifiable, Sendable, Equatable {
    var id: String
    var name: String
}

nonisolated struct CompanionCapabilities: OptionSet, Sendable, Equatable {
    let rawValue: Int
    static let chat = Self(rawValue: 1 << 0)
    static let steer = Self(rawValue: 1 << 1)
    static let cancel = Self(rawValue: 1 << 2)
    static let approve = Self(rawValue: 1 << 3)
    static let answer = Self(rawValue: 1 << 4)
    static let queue = Self(rawValue: 1 << 5)
    static let removeQueued = Self(rawValue: 1 << 6)
    static let wake = Self(rawValue: 1 << 7)
    /// The running session takes images (`capabilities.images`).
    static let images = Self(rawValue: 1 << 8)
    /// The running session reports slash commands (`capabilities.slashCommands`), so the composer offers a `/` menu.
    static let slashCommands = Self(rawValue: 1 << 9)
}

/// Image bytes held on the phone. Compared by identity, so timeline diffs never compare megabytes.
nonisolated final class CompanionImageBytes: Sendable, Hashable {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    let data: Data
    init(_ data: Data) { self.data = data }
    static func == (lhs: CompanionImageBytes, rhs: CompanionImageBytes) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// An image ready to upload: re-encoded without metadata and within the desktop's limits.
struct CompanionImageAttachment: Identifiable, Sendable, Equatable {
    var id = UUID().uuidString
    var bytes: CompanionImageBytes
    var mimeType: String
    var width: Int
    var height: Int
}

nonisolated enum CompanionImageLimits {
    /// The wire maximum for `chat.send.attachmentIds`, whatever a desktop advertises.
    static let maximumPerMessage = 10
}

/// An image in a user message. The phone keeps its own copy of what it sent; the desktop's echo adds a `mediaRef`.
nonisolated struct CompanionMessageImage: Identifiable, Sendable, Equatable {
    var id: String
    var mimeType: String?
    var mediaRef: String?
    /// A file name only, never a desktop path.
    var name: String?
    var width: Int?
    var height: Int?
    var local: CompanionImageBytes?
}

nonisolated struct CompanionMessage: Identifiable, Sendable, Equatable {
    enum QueueState: Equatable, Sendable {
        case queued, dispatching, delivered, failed
        /// Runtime could not confirm whether a handed-off message reached the agent (`delivery_unknown`).
        /// `durable == false` means the desktop's durable ledger has not yet committed the record.
        case deliveryUnknown(durable: Bool)
        case removed, submitted

        static var deliveryUnknown: Self { .deliveryUnknown(durable: true) }

        var isDeliveryUnknown: Bool {
            if case .deliveryUnknown = self { return true }
            return false
        }

        /// Mirrors Desktop `isFencedAfterDeliveryUnknown` (`src/shared/chat/queue-state.ts`).
        var isFencedAfterDeliveryUnknown: Bool {
            switch self {
            case .removed, .deliveryUnknown: false
            case .queued, .dispatching, .delivered, .failed, .submitted: true
            }
        }

        var isTerminal: Bool {
            switch self {
            case .delivered, .failed, .deliveryUnknown, .removed: true
            case .queued, .dispatching, .submitted: false
            }
        }
    }
    enum Role: String, Sendable { case user, assistant, system }
    enum Delivery: Equatable, Sendable {
        case confirmed, sending, accepted, failed(String), uncertain(String)
        /// Images go up one at a time before the message is sent.
        case uploading(completed: Int, total: Int)
        var label: String? {
            switch self {
            case .confirmed: nil
            case .sending: "Sending…"
            case .uploading(let completed, let total): total == 1 ? "Uploading image…" : "Uploading image \(min(total, completed + 1)) of \(total)…"
            case .accepted: "Accepted by computer"
            case .failed: "Not sent"
            case .uncertain: "Delivery unknown"
            }
        }
    }
    var id: String
    var role: Role
    var subagentID: String?
    var isUserFacingAssistant: Bool { role == .assistant && subagentID == nil }
    var text: String { didSet {
        if !appendingStreamText { streamRevision = .init(text: text) }
        updateDisplay()
    } }
    private(set) var streamRevision: CompanionStreamRevision
    private var appendingStreamText = false

    mutating func appendStreamingText(_ delta: String) {
        appendingStreamText = true
        defer { appendingStreamText = false }
        text += delta
        streamRevision.append(delta)
    }

    /// Compares every semantic field except `text` and `display` in O(1) without scanning `text`.
    /// Shared by `==` and `isSameLineageTextOnlyAppend(to:)` so any rendered/semantic property
    /// participates in both checks and any new property is caught by the schema guard (Refs #1252).
    func hasEqualNonTextFields(to other: Self) -> Bool {
        id == other.id && role == other.role && subagentID == other.subagentID
            && timestamp == other.timestamp && isStreaming == other.isStreaming
            && delivery == other.delivery && clientCommandID == other.clientCommandID
            && queueState == other.queueState && source == other.source && isSteered == other.isSteered
            && routed == other.routed && images == other.images
    }

    // The witness is cache provenance, not message content. Preserve semantic equality for
    // independently decoded copies; render requests compare the witness explicitly.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.hasEqualNonTextFields(to: rhs) && lhs.text == rhs.text && lhs.display == rhs.display
    }

    /// Returns true only when `next` is a same-lineage (`streamRevision.isExtended(by:)`),
    /// strictly longer text-only append of `self` with every non-text field unchanged, in O(1)
    /// without re-scanning `text`. Replacements with a new `streamRevision.generation` or any
    /// changed non-text field count as structural by default (Refs #1252).
    func isSameLineageTextOnlyAppend(to next: Self) -> Bool {
        guard isStreaming, next.isStreaming, role != .user, next.role != .user else {
            return false
        }
        guard case .you = display, case .you = next.display else { return false }
        guard streamRevision.isExtended(by: next.streamRevision),
              next.streamRevision.revision > streamRevision.revision,
              next.streamRevision.byteCount > streamRevision.byteCount else {
            return false
        }
        return hasEqualNonTextFields(to: next)
    }
    var timestamp: Date?
    var isStreaming = false
    var delivery: Delivery = .confirmed
    var clientCommandID: String?
    var queueState: QueueState?
    /// The desktop's `MessageSource` for user messages: `user` (typed), `mission`, `mcp`, `annex`, …
    var source: String? { didSet { updateDisplay() } }
    /// The message joined the running turn instead of starting one.
    var isSteered = false
    /// Structured messages from other agents or Clubhouse. Empty on older transcripts or unusable input.
    var routed: [CompanionRoutedMessagePart] = [] { didSet { updateDisplay() } }
    /// Cached once when routing inputs change, including locally constructed preview messages.
    private(set) var display: CompanionMessageDisplay = .you("")
    var metaLabels: [String] {
        let origin: String? = switch source {
        case "mission": "Mission"
        case "shoulder_tap": "Shoulder tap"
        case "annex": "From Annex"
        case "voice": "Spoken"
        default: nil
        }
        return [origin, isSteered ? "Steered into the running turn" : nil].compactMap { $0 }
    }
    private mutating func updateDisplay() { display = CompanionMessageRouting.display(source: source, text: text, routed: routed) }

    init(id: String, role: Role, text: String, timestamp: Date? = nil, isStreaming: Bool = false,
         delivery: Delivery = .confirmed, clientCommandID: String? = nil, queueState: QueueState? = nil,
         source: String? = nil, isSteered: Bool = false, routed: [CompanionRoutedMessagePart] = [], images: [CompanionMessageImage] = [], subagentID: String? = nil) {
        self.id = id; self.role = role; self.subagentID = subagentID; self.text = text; self.timestamp = timestamp; self.isStreaming = isStreaming
        self.streamRevision = .init(text: text)
        self.delivery = delivery; self.clientCommandID = clientCommandID; self.queueState = queueState
        self.source = source; self.isSteered = isSteered; self.routed = routed; self.images = images
        updateDisplay()
    }
    var images: [CompanionMessageImage] = []

    /// Exact raw UTF-8 comparison of displayed, copied and file-target text so canonically equivalent
    /// but byte-distinct values (e.g. NFC vs NFD) never compare equal across cached/equatable rows
    /// (#1229, #1287). Callers pair it with `==`.
    func hasRawEqualFileInputs(to other: Self) -> Bool {
        guard CompanionRawPath.sameUTF8(text, other.text),
              CompanionRawPath.sameUTF8(subagentID ?? "", other.subagentID ?? ""),
              routed.count == other.routed.count,
              images.count == other.images.count else { return false }
        for (lhs, rhs) in zip(routed, other.routed) {
            guard CompanionRawPath.sameUTF8(lhs.text, rhs.text),
                  CompanionRawPath.sameUTF8(lhs.sender?.name ?? "", rhs.sender?.name ?? "") else { return false }
        }
        for (lhs, rhs) in zip(images, other.images) {
            guard CompanionRawPath.sameUTF8(lhs.name ?? "", rhs.name ?? "") else { return false }
        }
        switch (delivery, other.delivery) {
        case (.failed(let lhs), .failed(let rhs)), (.uncertain(let lhs), .uncertain(let rhs)):
            return CompanionRawPath.sameUTF8(lhs, rhs)
        default:
            return true
        }
    }
}

/// One desktop `RoutedMessagePart`. Each part keeps its own sender, caption and bubble.
nonisolated struct CompanionRoutedMessagePart: Sendable, Equatable {
    struct Sender: Sendable, Equatable {
        var agentID: String?
        var name: String
    }
    var sender: Sender?
    var fromClubhouse = false
    var text: String

    /// Desktop `shown` strips only a leading reply marker; never parse routing tags from structured text.
    var displayText: String {
        CompanionMessageRouting.stripTaskMarker(text)
    }

    /// Desktop SentPart's words, with its source and delivery metadata.
    func caption(source: String?, isSteered: Bool = false, currentName: String? = nil) -> String {
        let name = currentName ?? sender?.name ?? (fromClubhouse ? "Clubhouse" : source == "group_project" ? "Group project" : "Another agent")
        let origin: String? = switch source {
        case "mission": "Mission"
        case "shoulder_tap": "Shoulder tap"
        default: nil
        }
        return [name, origin, isSteered ? "Steered into the running turn" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

nonisolated struct CompanionTool: Identifiable, Sendable, Equatable {
    enum State: String, Sendable { case running, completed, failed }
    /// The desktop's `ToolKind`. Older desktops don't send one.
    enum Kind: String, Sendable {
        case read, edit, delete, move, search, execute, think, fetch
        case switchMode = "switch_mode", other
        /// The desktop's `KIND_VERBS` (`ToolBlocks.tsx`).
        var verb: String {
            switch self {
            case .read: "Read"
            case .edit: "Edit"
            case .delete: "Delete"
            case .move: "Move"
            case .search: "Search"
            case .execute: "Run"
            case .think: "Think"
            case .fetch: "Fetch"
            case .switchMode: "Mode"
            case .other: "Tool"
            }
        }
        /// Kinds that only look around, and fold into "Explored…" (`READ_ONLY_KINDS`).
        var isReadOnly: Bool { [.read, .search, .fetch, .think].contains(self) }
    }
    var id: String
    var name: String
    var summary: String
    var output: String?
    var state: State
    var images: [CompanionContentReference] = []
    var kind: Kind?
    /// The first location the tool touches, shown after its verb.
    var location: String?
    /// The tool returned a diff or terminal output, so it's worth seeing on its own.
    var hasChanges = false
    /// Waiting for your approval, not yet running.
    var awaitsApproval = false

    /// Only structured terminal content supplies this value; output prose never does.
    var exitCode: Int?
    var subagentID: String?
    var cutEvents: [CompanionEventReference] = []

    /// "Read", "Run"…, or nil when the desktop didn't say what kind of tool this is.
    var verb: String? { kind?.verb }
    /// What follows the verb: the file it touches, else its title (`toolTarget`).
    var target: String { location ?? name }
    /// A tool call that only looks around and didn't fail (`isExploreTool`). Images are worth seeing, so they stay out.
    var isExplore: Bool {
        guard let kind, kind.isReadOnly else { return false }
        return state != .failed && !awaitsApproval && !hasChanges && images.isEmpty
    }
    /// Exact raw UTF-8 comparison of displayed and copied text and of fields that can supply raw file
    /// targets (`output` and `images`), avoiding Swift canonical Unicode equivalence (Refs #1241, #1287).
    func hasRawEqualFileInputs(to other: Self) -> Bool {
        guard CompanionRawPath.sameUTF8(output ?? "", other.output ?? ""),
              CompanionRawPath.sameUTF8(summary, other.summary),
              CompanionRawPath.sameUTF8(name, other.name),
              CompanionRawPath.sameUTF8(location ?? "", other.location ?? ""),
              CompanionRawPath.sameUTF8(subagentID ?? "", other.subagentID ?? ""),
              images.count == other.images.count else { return false }
        for (lhs, rhs) in zip(images, other.images) {
            guard CompanionRawPath.sameUTF8(lhs.id, rhs.id) else { return false }
        }
        return true
    }
}

nonisolated struct CompanionApproval: Identifiable, Sendable, Equatable {
    enum Resolution: Equatable, Sendable { case pending, submitting, allowed, denied, expired, cancelled, uncertain }
    var id: String
    var toolName: String
    var summary: String
    /// The request's own title ("Run `npm test`"), when the desktop sends one.
    var title: String?
    var detail: String?
    var resolution: Resolution = .pending
    var options: [CompanionApprovalOption] = []
    /// The pending permission can arrive separately from an in-progress tool update.
    var toolCallID: String? = nil
    var eventReference: CompanionEventReference?
    var requestedAt: Date? = nil
    /// The desktop marked the request's payload as cut. Kept apart from `eventReference`, which an event without a
    /// session or sequence can't have, so a cut request never reads as complete (#512).
    var sourceTruncated = false
    var isIncomplete: Bool { sourceTruncated || eventReference?.truncation != nil || summary.hasPrefix("Incomplete input:") }
    /// Readable label for the tool asking, e.g. `"Clubhouse · message parent"` for MCP identifiers (#1196).
    nonisolated var displayToolName: String {
        let label = CompanionChatActivity.toolLabel(toolName)
        return label.isEmpty ? toolName : label
    }
    /// The request's own title, else a readable label for its tool identifier (#1196).
    nonisolated var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return displayToolName
    }
    /// The summary line to show below `displayTitle`, or `nil` when it only duplicates the title or raw tool identifier (#1196).
    nonisolated var displaySummary: String? {
        summary != displayTitle && summary != toolName ? summary : nil
    }
    /// Exact raw UTF-8 comparison of the request's titles, details and option wording (Refs #1287).
    func hasRawEqualFileInputs(to other: Self) -> Bool {
        guard CompanionRawPath.sameUTF8(toolName, other.toolName),
              CompanionRawPath.sameUTF8(summary, other.summary),
              CompanionRawPath.sameUTF8(title ?? "", other.title ?? ""),
              CompanionRawPath.sameUTF8(detail ?? "", other.detail ?? ""),
              options.count == other.options.count else { return false }
        for (lhs, rhs) in zip(options, other.options) {
            guard CompanionRawPath.sameUTF8(lhs.label, rhs.label),
                  CompanionRawPath.sameUTF8(lhs.scope ?? "", rhs.scope ?? "") else { return false }
        }
        return true
    }
}

nonisolated struct CompanionApprovalOption: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable {
        case allowOnce, rejectOnce, cancelTurn
        /// Lasting changes.
        case allowSession, allowAlways, rejectAlways, other
    }
    var id: String
    var label: String
    var kind: Kind
    /// What an "always" option covers, when the desktop says (`npm install:*`).
    var scope: String?
    /// A decision for this request only. Every desktop takes these from a phone.
    var isOneOff: Bool { kind == .allowOnce || kind == .rejectOnce || kind == .cancelTurn }
    /// Changes the agent's permissions for good ("Allow always"). Sent only to desktops with `permissions.persistentApprovals`.
    var isPersistent: Bool { kind == .allowSession || kind == .allowAlways || kind == .rejectAlways }
    /// Whether the phone can send it: one-off decisions always, lasting ones when the desktop takes them.
    func isAnswerable(persistentApprovals: Bool) -> Bool { isOneOff || (persistentApprovals && isPersistent) }
    /// A lasting allow is confirmed first.
    var needsConfirmation: Bool { kind == .allowAlways || kind == .allowSession }
    var allows: Bool { kind == .allowOnce || kind == .allowSession || kind == .allowAlways }
}

nonisolated struct CompanionQuestion: Identifiable, Sendable, Equatable {
    struct Prompt: Identifiable, Sendable, Equatable {
        struct Option: Identifiable, Sendable, Equatable { var id: String; var label: String; var detail: String? }
        var id: String
        var text: String
        var options: [Option]
        var allowsMultiple: Bool
        var allowsFreeText: Bool
    }
    enum Resolution: Sendable, Equatable { case pending, submitting, answered, cancelled, uncertain }
    var id: String
    var prompts: [Prompt]
    /// The desktop supplied a prompt this client could not read. Never answer a partial list.
    var hasUnreadablePrompts = false
    var canAnswerOnPhone: Bool {
        !hasUnreadablePrompts && !prompts.isEmpty && Set(prompts.map(\.id)).count == prompts.count
            && prompts.allSatisfy { !$0.id.isEmpty && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    var desktopAnswerMessage: String? { canAnswerOnPhone ? nil : "Answer this question on the computer. This device can't show all of its prompts." }
    var resolution: Resolution = .pending
    var requestedAt: Date? = nil
}

enum CompanionAnswer: Sendable, Equatable {
    case text(String)
    case choices([String])
}

/// A voice call's card in the Dispatcher chat: the desktop's `voice_call_summary` notice, display only. One card per call: a
/// later notice for the same call replaces it where it stands (#1033).
nonisolated struct CompanionVoiceCallCard: Sendable, Equatable {
    var callID: String
    var title: String
    /// `pending`, `written` or `unavailable`; anything else reads as pending, as on the desktop.
    var state: String
    var summary: String?

    /// The desktop's wording for each state.
    var text: String {
        if state == "written", let summary, !summary.isEmpty { return summary }
        return state == "unavailable" ? "No summary could be written." : "Summary pending."
    }
    var isWritten: Bool { state == "written" && summary?.isEmpty == false }
}

nonisolated enum CompanionTimelineItem: Identifiable, Sendable, Equatable {
    case message(CompanionMessage)
    case tool(CompanionTool)
    case approval(CompanionApproval)
    case question(CompanionQuestion)
    case notice(id: String, text: String)
    case voiceCall(CompanionVoiceCallCard)

    static let messagePrefix = "message:"
    var id: String {
        switch self {
        case .message(let value): Self.messagePrefix + value.id
        case .tool(let value): "tool:\(value.id)"
        case .approval(let value): "approval:\(value.id)"
        case .question(let value): "question:\(value.id)"
        case .notice(let id, _): "notice:\(id)"
        case .voiceCall(let card): "voice-call:\(card.callID)"
        }
    }

    /// Exact raw UTF-8 comparison of an item's displayed text (Refs #1287). Callers pair it with `==`.
    func hasRawEqualFileInputs(to other: Self) -> Bool {
        switch (self, other) {
        case (.message(let a), .message(let b)): return a.hasRawEqualFileInputs(to: b)
        case (.tool(let a), .tool(let b)): return a.hasRawEqualFileInputs(to: b)
        case (.approval(let a), .approval(let b)): return a.hasRawEqualFileInputs(to: b)
        case (.question(let a), .question(let b)):
            guard a.prompts.count == b.prompts.count else { return false }
            return zip(a.prompts, b.prompts).allSatisfy { lhs, rhs in
                CompanionRawPath.sameUTF8(lhs.text, rhs.text) && lhs.options.count == rhs.options.count
                    && zip(lhs.options, rhs.options).allSatisfy {
                        CompanionRawPath.sameUTF8($0.label, $1.label) && CompanionRawPath.sameUTF8($0.detail ?? "", $1.detail ?? "")
                    }
            }
        case (.notice(_, let a), .notice(_, let b)): return CompanionRawPath.sameUTF8(a, b)
        case (.voiceCall(let a), .voiceCall(let b)):
            return CompanionRawPath.sameUTF8(a.title, b.title) && CompanionRawPath.sameUTF8(a.text, b.text)
        default: return false
        }
    }
}

struct CompanionConversation: Equatable, Sendable {
    /// Revision metadata is deliberately excluded from semantic equality. No old item array is retained.
    var itemsRevision = UUID()
    /// A full history replacement has its own layout boundary; streamed items do not advance it.
    var historyRevision = UUID()
    var items: [CompanionTimelineItem] = [] {
        didSet {
            itemsRevision = UUID()
            if !editingIndexedMessage { rebuildMessageIndices() }
        }
    }
    var isLoading = false
    var isLoaded = false
    var error: String?
    var hasEarlierMessages = false
    /// Where the next older page ends. Nil with `hasEarlierMessages` means the desktop can't page back from here.
    var nextBeforeSequence: Int64?
    /// The older page being read. A reload or another session drops it, and with it that page's answer.
    var earlierLoad: UUID?
    var earlierError: String?
    /// The rows older pages added, and the ones they completed, each with the live sequence when its page joined. An event
    /// up to that sequence was published without the page, though it can arrive after it.
    var earlierRows: [String: Int] = [:], completedRows: [String: Int] = [:]
    var lastSequence: Int?
    var requiresResync = false
    var sessionID: String?
    /// Past this many items the chat stops growing upwards, and the archive has the rest.
    nonisolated static let maximumInlineItems = 2_000
    nonisolated var isLoadingEarlier: Bool { earlierLoad != nil }
    var hasRoomForEarlier: Bool { items.count < Self.maximumInlineItems }
    // Both ends preserve the existing first-match delta / last-match assistant-upsert semantics.
    // This is derived value storage; immutable public snapshots retain their own array and index.
    private var messageIndices: [String: (first: Int, last: Int)] = [:]
    private var toolIndices: [String: (first: Int, last: Int)] = [:]
    private var editingIndexedMessage = false

    init(itemsRevision: UUID = UUID(), historyRevision: UUID = UUID(), items: [CompanionTimelineItem] = [],
         isLoading: Bool = false, isLoaded: Bool = false, error: String? = nil,
         hasEarlierMessages: Bool = false, nextBeforeSequence: Int64? = nil, lastSequence: Int? = nil,
         requiresResync: Bool = false, sessionID: String? = nil) {
        self.itemsRevision = itemsRevision; self.historyRevision = historyRevision; self.items = items
        self.isLoading = isLoading; self.isLoaded = isLoaded; self.error = error
        self.hasEarlierMessages = hasEarlierMessages; self.nextBeforeSequence = nextBeforeSequence
        self.lastSequence = lastSequence
        self.requiresResync = requiresResync; self.sessionID = sessionID
        rebuildMessageIndices()
    }

    private mutating func rebuildMessageIndices() {
        messageIndices = [:]
        toolIndices = [:]
        for index in items.indices {
            switch items[index] {
            case .message(let message):
                CompanionStreamWork.record?(.messageIDComparison)
                let first = messageIndices[message.id]?.first ?? index
                messageIndices[message.id] = (first, index)
            case .tool(let tool):
                let first = toolIndices[tool.id]?.first ?? index
                toolIndices[tool.id] = (first, index)
            default:
                break
            }
        }
    }

    // The row projection and direct lookups must agree on the last matching source item.
    func lastMessageIndex(withID id: String) -> Int? { messageIndices[id]?.last }
    func lastToolIndex(withID id: String) -> Int? { toolIndices[id]?.last }

    /// The latest tool with this id, without scanning unrelated history (Refs #1241).
    func tool(withID id: String) -> CompanionTool? {
        guard let index = lastToolIndex(withID: id), case .tool(let tool) = items[index] else { return nil }
        return tool
    }

    mutating func upsertTool(_ tool: CompanionTool) {
        editingIndexedMessage = true
        defer { editingIndexedMessage = false }
        if let index = toolIndices[tool.id]?.first { items[index] = .tool(tool) }
        else {
            let index = items.count
            items.append(.tool(tool))
            toolIndices[tool.id] = (index, index)
        }
    }

    /// An update to one row from before an older page completed it. The row already has what this says.
    func predatesCompletion(ofRow id: String, _ sequence: Int?) -> Bool {
        guard let sequence, let completedAt = completedRows[id] else { return false }
        return sequence <= completedAt
    }

    /// Every message with this id, without reading unrelated history.
    func messages(withID id: String) -> [CompanionTimelineItem] {
        guard let found = messageIndices[id] else { return [] }
        CompanionStreamWork.record?(.historyItemsRead(found.last - found.first + 1))
        if found.first == found.last { return [items[found.first]] }
        return items[found.first...found.last].filter { if case .message(let message) = $0 { message.id == id } else { false } }
    }
    /// The role of the message `upsertAssistant` would replace.
    func lastRole(ofMessage id: String) -> CompanionMessage.Role? {
        guard let index = lastMessageIndex(withID: id), case .message(let message) = items[index] else { return nil }
        return message.role
    }
    /// The latest message with this id and its index, without reading unrelated history (Refs #1252).
    func lastMessageEntry(withID id: String) -> (index: Int, message: CompanionMessage)? {
        guard let index = lastMessageIndex(withID: id), case .message(let message) = items[index] else { return nil }
        return (index, message)
    }

    /// The latest message with this id, without reading unrelated history (Refs #1252).
    func lastMessage(withID id: String) -> CompanionMessage? {
        lastMessageEntry(withID: id)?.message
    }

    mutating func appendTextDelta(messageID: String, text: String) {
        editingIndexedMessage = true
        defer { editingIndexedMessage = false }
        if let index = messageIndices[messageID]?.first, case .message(var message) = items[index] {
            CompanionStreamWork.record?(.messageIDComparison)
            precondition(message.id == messageID)
            message.appendStreamingText(text); message.isStreaming = true
            items[index] = .message(message)
        } else {
            let index = items.count
            items.append(.message(.init(id: messageID, role: .assistant, text: text, isStreaming: true)))
            messageIndices[messageID] = (index, index)
        }
    }

    mutating func finishStream(messageID: String) {
        guard let index = messageIndices[messageID]?.first, case .message(var message) = items[index] else { return }
        CompanionStreamWork.record?(.messageIDComparison)
        precondition(message.id == messageID)
        editingIndexedMessage = true
        defer { editingIndexedMessage = false }
        message.isStreaming = false
        items[index] = .message(message)
    }

    mutating func upsertAssistant(_ message: CompanionMessage) {
        editingIndexedMessage = true
        defer { editingIndexedMessage = false }
        if let index = messageIndices[message.id]?.last { items[index] = .message(message) }
        else {
            let index = items.count
            items.append(.message(message))
            messageIndices[message.id] = (index, index)
        }
    }
    /// A whole timeline published before an older page joined, with what that page added and completed.
    func keepingEarlier(_ incoming: [CompanionTimelineItem], sequence: Int) -> [CompanionTimelineItem] {
        let added = earlierRows.filter { sequence <= $0.value }, completed = completedRows.filter { sequence <= $0.value }
        guard !added.isEmpty || !completed.isEmpty else { return incoming }
        let ids = Set(incoming.map(\.id))
        var shown: [String: CompanionTimelineItem] = [:], earlier: [CompanionTimelineItem] = []
        for item in items {
            if completed[item.id] != nil { shown[item.id] = item }
            if added[item.id] != nil, !ids.contains(item.id) { earlier.append(item) }
        }
        return earlier + incoming.map { item in
            guard let whole = shown[item.id] else { return item }
            // Text only grows, so a copy at least as long isn't from before the page.
            if case .message(let new) = item, case .message(let old) = whole, new.text.utf8.count >= old.text.utf8.count { return item }
            return whole
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items && lhs.isLoading == rhs.isLoading && lhs.isLoaded == rhs.isLoaded
            && lhs.error == rhs.error && lhs.hasEarlierMessages == rhs.hasEarlierMessages
            && lhs.nextBeforeSequence == rhs.nextBeforeSequence && lhs.earlierLoad == rhs.earlierLoad
            && lhs.earlierError == rhs.earlierError
            && lhs.lastSequence == rhs.lastSequence && lhs.requiresResync == rhs.requiresResync && lhs.sessionID == rhs.sessionID
    }

}

struct CompanionHistory: Sendable {
    var items: [CompanionTimelineItem]
    var hasEarlierMessages = false
    /// Where the next older page ends, when the desktop can page back from this one.
    var nextBeforeSequence: Int64? = nil
    var lastSequence: Int?
    var sessionID: String?
    /// This chat snapshot's strict `contentAnyPath` hint; conservative defaults on omission.
    var fileLinkRules = CompanionFileLinkRules()
    /// What the agent can do now that its chat is read (such as Wake), as the next hosts update will also say.
    /// The store applies it at once, so an action right after loading doesn't depend on when that update lands.
    var capabilities: CompanionCapabilities?
}

/// One older page, as it joins the chat on screen.
struct CompanionEarlierHistory: Sendable {
    /// Rows to put in front, oldest first.
    var items: [CompanionTimelineItem]
    /// Rows already on screen that began on this page, now whole.
    var completed: [CompanionTimelineItem] = []
    var hasEarlierMessages = false
    var nextBeforeSequence: Int64?
    /// The chat's live sequence as the page joined it.
    var lastSequence: Int?
}

/// A page loaded under one pairing must never submit a worksheet write to its replacement.
nonisolated struct CompanionAgentArtifactScope: Equatable, Sendable {
    let target: CompanionTarget
    let transportID: UUID
    let epoch: String
}

enum CompanionEvent: Sendable {
    case agentArtifact(hostID: String, AnnexAgentArtifact.Change)
    case hosts([CompanionHost])
    case helperStartWarning(CompanionHelperStartWarning)
    case timeline(CompanionTarget, items: [CompanionTimelineItem], sequence: Int, reset: Bool, sessionID: String? = nil, diagnostics: AnnexPerformanceReceipt? = nil)
    case upsert(CompanionTarget, CompanionTimelineItem, sequence: Int?, diagnostics: AnnexPerformanceReceipt? = nil)
    case textDelta(CompanionTarget, messageID: String, text: String, sequence: Int?, diagnostics: AnnexPerformanceReceipt? = nil)
    case streamFinished(CompanionTarget, messageID: String, sequence: Int?, diagnostics: AnnexPerformanceReceipt? = nil)
    case resyncRequired(hostID: String)
}

struct CompanionSendRequest: Sendable {
    var target: CompanionTarget
    var text: String
    var clientCommandID: String
    var isSteering: Bool
    var queueIfBusy = false
    /// Uploaded images, in order. Part of the command: a retry with the same id sends the same ids.
    var attachmentIDs: [String] = []
    /// Explicit intent for a sleeping agent's first message; never a chat-session switch.
    var wakeChoice: CompanionWakeChoice? = nil
}

struct CompanionSpawnRequest: Sendable {
    var project: CompanionProjectTarget
    var prompt: String
    var provider: String?
    var model: String?
    var clientCommandID: String
    var contractVersion: Int? = nil
    var access: CompanionPermissionLevel? = nil
    var parentAgentID: String? = nil
}

/// A receipt confirms desktop acceptance, not agent completion.
struct CompanionCommandReceipt: Sendable {
    var clientCommandID: String
    var agentTarget: CompanionTarget?
}

/// The old stop can no longer be queried; fresh catalog state must confirm Sleep instead.
struct CompanionSleepConfirmationExpired: Error, LocalizedError, Sendable {
    var errorDescription: String? { "The original Sleep result can no longer be recovered. Check the computer's current state." }
}

enum CompanionServiceError: Error, LocalizedError, Sendable {
    case unavailable(String)
    case rejected(String)
    /// The desktop requires a fresh, complete review before this request can be allowed.
    case incompleteRepresentation(String)
    /// The desktop refused Dispatcher Chat `chat.send` with HTTP 409 `voice_call_active`.
    case voiceCallActive(String)
    case uncertain(String)
    /// The desktop refused the command with `wrong_machine`: the agent is on another machine.
    case wrongMachine(CompanionWrongMachine)
    /// The connection's capabilities don't let this device control the computer, or haven't arrived.
    static let noControl = Self.unavailable("Your device can't control this computer right now. Reconnect and try again.")
    var errorDescription: String? {
        switch self {
        case .unavailable(let text), .rejected(let text), .incompleteRepresentation(let text), .voiceCallActive(let text), .uncertain(let text): text
        case .wrongMachine(let refusal): refusal.message
        }
    }
}

/// The desktop's `409 chat_read_changed`: the chat changed while it was being read, so no page was built and nothing
/// from that read is applied. `message` is the text any other refused read shows.
struct CompanionHistoryReadChanged: Error, LocalizedError, Sendable, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// A `wrong_machine` refusal, with the machine it names and, when this phone is connected to that machine and
/// knows the agent there, the agent to open instead. Nothing is sent there on its own.
struct CompanionWrongMachine: Sendable, Equatable {
    /// The identity fingerprint the desktop named.
    var machine: String
    /// This phone's name for that machine, when it's one of its desktops.
    var machineName: String?
    var agentName: String?
    /// The agent on that machine.
    var target: CompanionTarget?
    var message: String {
        guard let machineName else {
            return "That agent is on another computer, which isn't connected to this device. Pair it to reach the agent."
        }
        let agent = agentName ?? "That agent"
        return target == nil
            ? "\(agent) is on \(machineName). Open it from \(machineName) to continue."
            : "\(agent) is on \(machineName). Open it there to continue."
    }
}

/// One command on one desktop: command ids are unique per machine, not across the network.
struct CompanionCommandKey: Hashable, Sendable {
    var hostID: String
    var commandID: String
}

extension CompanionTarget {
    /// The agent's network-wide address, `agentId@machine` (`docs/annex-network-phone.md` §Agent addresses).
    var address: AnnexAgentAddress { .init(agentID: agentID, machine: hostID) }
}

/// Image failures with a recovery the store acts on, rather than only text to show.
enum CompanionAttachmentError: Error, LocalizedError, Equatable, Sendable {
    /// An uploaded id expired, or the desktop restarted: upload again and send as a new command.
    case attachmentUnavailable
    /// The agent's session can't take images.
    case imagesNotSupported
    /// The desktop is limiting uploads; `Retry-After` seconds when it said.
    case rateLimited(retryAfter: Int?)
    var errorDescription: String? {
        switch self {
        case .attachmentUnavailable: "The computer no longer has these images. Try sending again."
        case .imagesNotSupported: "This agent can't take images. Send your message as text."
        case .rateLimited(let seconds): seconds.map { "The computer is limiting image uploads. Try again in \($0) seconds." } ?? "The computer is limiting image uploads. Try again shortly."
        }
    }
}

/// Presentation boundary. Wire decoding, credentials and reconnect policy belong to the transport adapter.
@MainActor protocol CompanionService: AnyObject {
    func agentArtifactScope(for target: CompanionTarget) -> CompanionAgentArtifactScope?
    func agentArtifact(_ request: AnnexAgentArtifact.Request, scope: CompanionAgentArtifactScope) async throws -> AnnexAgentArtifact.Reply
    func events() -> AsyncStream<CompanionEvent>
    func history(for target: CompanionTarget) async throws -> CompanionHistory
    /// The page of a chat just before `before`. `whenReady` runs once it's read and before it joins the chat, so a
    /// reader can finish scrolling first; if it throws, the page is dropped.
    func earlierHistory(for target: CompanionTarget, sessionID: String, before: Int64,
                        whenReady: @MainActor () async throws -> Void) async throws -> CompanionEarlierHistory
    func agentBuffer(for target: CompanionTarget) async throws -> AnnexAgentBuffer
    func sessions(for target: CompanionTarget) async throws -> [CompanionSessionSummary]
    func archive(for target: CompanionTarget, sessionID: String) throws -> any CompanionArchiveReading
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt
    /// Uploads one image for a later send and returns its desktop id.
    func upload(_ image: CompanionImageAttachment, target: CompanionTarget) async throws -> String
    func wake(_ target: CompanionTarget, resume: Bool, clientCommandID: String) async throws
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String>
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent
    func htmlSiblingContent(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent
    /// What a chat link names on the desktop (`chatLinks` v1). `href` is the link as the agent wrote it, or a listed folder entry's path.
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws
    func removeQueued(_ messageID: String, target: CompanionTarget, clientCommandID: String) async throws -> Bool
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws
    func respond(to approvalID: String, optionID: String, reviewedDigest: String?, target: CompanionTarget, clientCommandID: String) async throws
    func fullEvent(_ reference: CompanionEventReference, target: CompanionTarget) async throws -> AnnexFullEvent
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt
    func reconnect(hostID: String) async
    func handoffs(for target: CompanionTarget, cursor: String?) async throws -> CompanionHandoffListRead
    func handoffTargets(for target: CompanionTarget, responseID: String?) async throws -> CompanionHandoffChoicesRead
    func performHandoff(_ intent: AnnexHandoffIntent, target: CompanionTarget, list: CompanionHandoffListRead?, choices: CompanionHandoffChoicesRead?, clientCommandID: String) async throws -> CompanionHandoffToolResult
    func checkHandoff(_ target: CompanionTarget, clientCommandID: String) async throws -> CompanionHandoffToolResult
    /// One managed-hook status, review or decision request for an agent.
    func managedHooks(_ request: CompanionManagedHookRequest, target: CompanionTarget) async throws -> CompanionManagedHookReply
    func createGroup(_ request: AnnexGroupCreate, hostID: String, clientCommandID: String) async throws -> CompanionGroupCreateResult
    func checkGroupCreate(hostID: String, clientCommandID: String) async throws -> CompanionGroupCreateResult
    func groupRoles(for target: CompanionGroupTarget) async throws -> CompanionGroupRoleRead
    func changeGroupRole(_ change: AnnexGroupRoleChange, using read: CompanionGroupRoleRead) async throws -> CompanionGroupRoleResult
    func checkGroupRole(_ target: CompanionGroupTarget, operation: String) async throws -> CompanionGroupRoleResult
    func createOptions(for project: CompanionProjectTarget) async throws -> CompanionCreateOptions
    func create(_ request: CompanionCreateRequest) async throws -> CompanionCreateReceipt
    func helperRouting(hostID: String, projectID: String?, agentID: String?) async throws -> CompanionHelperRouting
    /// Nil when this Desktop does not implement usage summaries.
    func usageSummary(hostID: String, days: Int, refreshQuota: Bool) async throws -> CompanionUsageSummary?
    /// The computer's Actions, one action's runs, and its repository imports. All read-only; an older computer is `unavailable`.
    func readActionsCatalog(hostID: String) async throws -> CompanionHostRead<CompanionActionsCatalog>
    func readActionHistory(hostID: String, actionID: String) async throws -> CompanionHostRead<CompanionActionHistory>
    func readProjectImports(hostID: String) async throws -> CompanionHostRead<[CompanionProjectImport]>
    func settings(for target: CompanionTarget) async throws -> CompanionAgentSettings
    func updateSettings(_ change: CompanionSettingsChange, target: CompanionTarget, clientCommandID: String) async throws -> CompanionAgentSettings
    func checkExecutionPolicyUpdate(target: CompanionTarget, clientCommandID: String) async throws -> CompanionAgentSettings
    /// `chat.setModel`. A nil effort leaves it to the desktop: a chosen effort the new model offers is kept.
    func setModel(_ model: String, effort: CompanionEffortChoice?, target: CompanionTarget, clientCommandID: String) async throws
    func setLevel(_ level: CompanionPermissionLevel, target: CompanionTarget, clientCommandID: String) async throws
    /// Approve or decline a helper request. `force` approves a dispose that would lose work.
    func answerHelperRequest(_ request: CompanionHelperRequest, approve: Bool, force: Bool, clientCommandID: String) async throws
    /// `grant.answer`: answers a Clubhouse grant request. A retry with the same `clientCommandID` replays the desktop's receipt.
    func answerGrantRequest(_ request: CompanionGrantRequest, answer: CompanionGrantRequest.Answer, clientCommandID: String) async throws
    func answerGrantRequest(_ request: CompanionGrantRequest, answer: CompanionGrantRequest.Answer, updateMode: AnnexUpdateMode?, clientCommandID: String) async throws
    /// Allow or deny a Dispatcher helper's permission request. A gone request throws `CompanionGrantRequestError.gone`.
    func answerDispatcherHelperPermission(_ permission: CompanionDispatcherHelperPermission, allow: Bool) async throws
    func requestAppUpdate(hostID: String, clientCommandID: String) async throws
    func checkAppUpdate(hostID: String, clientCommandID: String) async throws
    func cancelAppUpdate(hostID: String, requestID: String, clientCommandID: String) async throws
    /// The project root's uncommitted files. Read-only.
    func changes(for project: CompanionProjectTarget) async throws -> CompanionChanges
    /// One uncommitted file's diff.
    func diff(of file: CompanionChangedFile, in project: CompanionProjectTarget) async throws -> CompanionFileDiff
    func setProject(_ project: CompanionProjectTarget, pinned: Bool, clientCommandID: String) async throws -> CompanionProjectState
    func setProject(_ project: CompanionProjectTarget, inactive: Bool, clientCommandID: String) async throws -> CompanionProjectState
    /// Removes one run from the desktop's finished list, and returns the project's list after it.
    func dismissFinishedQuick(_ target: CompanionTarget, clientCommandID: String) async throws -> [CompanionFinishedRun]
    /// Empties a project's finished list on the desktop.
    func clearFinishedQuick(_ project: CompanionProjectTarget, clientCommandID: String) async throws -> [CompanionFinishedRun]
    /// A shell or an agent's terminal on the desktop. Opening and every message are the channel's.
    func terminal(_ scope: CompanionTerminalScope) throws -> any CompanionTerminalChannel
    /// `dispatcher.setEnabled`: turns the desktop's Dispatcher on or off.
    func setDispatcher(enabled: Bool, hostID: String, clientCommandID: String) async throws
    /// Settings > Dispatcher (`dispatcher.settings` v1): read, change, and its two confirmed resets.
    func dispatcherSettings(hostID: String) async throws -> CompanionDispatcherSettings
    func updateDispatcher(_ update: AnnexDispatcherUpdate, hostID: String, clientCommandID: String) async throws -> CompanionDispatcherSettings
    func setDispatcherModels(_ models: AnnexDispatcherModels, hostID: String, clientCommandID: String) async throws -> CompanionDispatcherSettings
    /// Sent once with the prompt's confirmation. Throws `CompanionDispatcherSettingsError.stale` with fresh settings when it went stale.
    func resetDispatcher(_ prompt: CompanionDispatcherResetPrompt, clientCommandID: String) async throws -> CompanionDispatcherResetOutcome
    func sleepAgent(_ target: CompanionTarget, clientCommandID: String) async throws
    func refreshSleepState(_ target: CompanionTarget) async throws
    func sleepAndWait(_ target: CompanionTarget, clientCommandID: String) async throws
    func providerPreviewV2(_ target: CompanionTarget, provider: String) async throws -> CompanionProviderV2Preview
    func providerV2WitnessIsCurrent(_ witness: CompanionProviderV2Preview, starting: Bool) -> Bool
    func applyProviderV2(_ target: CompanionTarget, preview: CompanionProviderV2Preview, clientCommandID: String) async throws -> CompanionProviderV2ApplyOutcome
    func startProviderV2(_ target: CompanionTarget, applied: CompanionProviderV2Applied, witness: CompanionProviderV2Preview, clientCommandID: String) async throws -> CompanionProviderV2StartOutcome
}

@MainActor extension CompanionService {
    func earlierHistory(for target: CompanionTarget, sessionID: String, before: Int64,
                        whenReady: @MainActor () async throws -> Void) async throws -> CompanionEarlierHistory {
        throw CompanionServiceError.unavailable("Earlier messages are in the archive.")
    }
    func agentArtifactScope(for target: CompanionTarget) -> CompanionAgentArtifactScope? { nil }
    func agentArtifact(_ request: AnnexAgentArtifact.Request, scope: CompanionAgentArtifactScope) async throws -> AnnexAgentArtifact.Reply {
        throw AnnexTransportError.unsupportedCapability("agentArtifacts")
    }
    func agentBuffer(for target: CompanionTarget) async throws -> AnnexAgentBuffer {
        throw CompanionServiceError.unavailable("The terminal snapshot is unavailable from this computer.")
    }
    func handoffs(for target: CompanionTarget, cursor: String?) async throws -> CompanionHandoffListRead { throw CompanionServiceError.unavailable("Handoffs are not available on this computer.") }
    func handoffTargets(for target: CompanionTarget, responseID: String?) async throws -> CompanionHandoffChoicesRead { throw CompanionServiceError.unavailable("Handoff choices are not available on this computer.") }
    func performHandoff(_ intent: AnnexHandoffIntent, target: CompanionTarget, list: CompanionHandoffListRead?, choices: CompanionHandoffChoicesRead?, clientCommandID: String) async throws -> CompanionHandoffToolResult { throw CompanionServiceError.unavailable("Handoffs are not available on this computer.") }
    func checkHandoff(_ target: CompanionTarget, clientCommandID: String) async throws -> CompanionHandoffToolResult { throw CompanionServiceError.uncertain("The original handoff result is unavailable. Check the computer.") }
    func managedHooks(_ request: CompanionManagedHookRequest, target: CompanionTarget) async throws -> CompanionManagedHookReply { throw CompanionManagedHookError.unsupported }
    func createGroup(_ request: AnnexGroupCreate, hostID: String, clientCommandID: String) async throws -> CompanionGroupCreateResult { throw CompanionServiceError.unavailable("Group creation is not available on this computer.") }
    func checkGroupCreate(hostID: String, clientCommandID: String) async throws -> CompanionGroupCreateResult { throw CompanionServiceError.uncertain("The original group result is unavailable. Check the computer.") }
    func groupRoles(for target: CompanionGroupTarget) async throws -> CompanionGroupRoleRead { throw CompanionServiceError.unavailable("Group roles are not available on this computer.") }
    func changeGroupRole(_ change: AnnexGroupRoleChange, using read: CompanionGroupRoleRead) async throws -> CompanionGroupRoleResult { throw CompanionServiceError.unavailable("Group roles are not available on this computer.") }
    func checkGroupRole(_ target: CompanionGroupTarget, operation: String) async throws -> CompanionGroupRoleResult { throw CompanionServiceError.uncertain("The original role result is unavailable. Check the computer.") }
    func fullEvent(_ reference: CompanionEventReference, target: CompanionTarget) async throws -> AnnexFullEvent {
        throw CompanionServiceError.unavailable("Reconnect to the latest computer to review this event in full.")
    }
    func respond(to approvalID: String, optionID: String, reviewedDigest: String?, target: CompanionTarget, clientCommandID: String) async throws {
        guard reviewedDigest == nil else { throw CompanionServiceError.rejected("Fetch and review this request again on this device.") }
        try await respond(to: approvalID, optionID: optionID, target: target, clientCommandID: clientCommandID)
    }

    func answerDispatcherHelperPermission(_ permission: CompanionDispatcherHelperPermission, allow: Bool) async throws {
        throw CompanionServiceError.noControl
    }
    func sleepAndWait(_ target: CompanionTarget, clientCommandID: String) async throws { throw CompanionServiceError.unavailable("Update the computer to confirm Sleep.") }
    func providerV2WitnessIsCurrent(_ witness: CompanionProviderV2Preview, starting: Bool) -> Bool { false }
    func providerPreviewV2(_ target: CompanionTarget, provider: String) async throws -> CompanionProviderV2Preview { throw CompanionServiceError.unavailable("This computer does not offer verified provider Apply v2.") }
    func applyProviderV2(_ target: CompanionTarget, preview: CompanionProviderV2Preview, clientCommandID: String) async throws -> CompanionProviderV2ApplyOutcome { throw CompanionServiceError.unavailable("This computer does not offer verified provider Apply v2.") }
    func startProviderV2(_ target: CompanionTarget, applied: CompanionProviderV2Applied, witness: CompanionProviderV2Preview, clientCommandID: String) async throws -> CompanionProviderV2StartOutcome { throw CompanionServiceError.unavailable("This computer does not separately offer verified provider Start v2.") }
    func sleepAgent(_ target: CompanionTarget, clientCommandID: String) async throws {
        throw CompanionServiceError.unavailable("This computer does not offer Sleep for this agent.")
    }
    func refreshSleepState(_ target: CompanionTarget) async throws {
        throw CompanionServiceError.unavailable("Reconnect to the computer to check whether the agent is asleep.")
    }

    func helperRouting(hostID: String, projectID: String?, agentID: String?) async throws -> CompanionHelperRouting {
        throw CompanionServiceError.unavailable("This computer does not offer plan limits or helper routing.")
    }
    func usageSummary(hostID: String, days: Int, refreshQuota: Bool) async throws -> CompanionUsageSummary? {
        guard days == 1 || days == 7 else { throw AnnexTransportError.invalidEndpoint }
        return nil
    }
    func readActionsCatalog(hostID: String) async throws -> CompanionHostRead<CompanionActionsCatalog> { .unavailable(CompanionRemoteCopy.actionsUnavailable) }
    func readActionHistory(hostID: String, actionID: String) async throws -> CompanionHostRead<CompanionActionHistory> { .unavailable(CompanionRemoteCopy.actionsUnavailable) }
    func readProjectImports(hostID: String) async throws -> CompanionHostRead<[CompanionProjectImport]> { .unavailable(CompanionRemoteCopy.importsUnavailable) }
    func setDispatcher(enabled: Bool, hostID: String, clientCommandID: String) async throws {
        throw CompanionServiceError.noControl
    }
    func dispatcherSettings(hostID: String) async throws -> CompanionDispatcherSettings {
        throw CompanionServiceError.noControl
    }
    func updateDispatcher(_ update: AnnexDispatcherUpdate, hostID: String, clientCommandID: String) async throws -> CompanionDispatcherSettings {
        throw CompanionServiceError.noControl
    }
    func setDispatcherModels(_ models: AnnexDispatcherModels, hostID: String, clientCommandID: String) async throws -> CompanionDispatcherSettings {
        throw CompanionServiceError.noControl
    }
    func resetDispatcher(_ prompt: CompanionDispatcherResetPrompt, clientCommandID: String) async throws -> CompanionDispatcherResetOutcome {
        throw CompanionServiceError.noControl
    }
    func terminal(_ scope: CompanionTerminalScope) throws -> any CompanionTerminalChannel {
        throw CompanionServiceError.unavailable(CompanionTerminalAvailability.notOffered)
    }
    func upload(_ image: CompanionImageAttachment, target: CompanionTarget) async throws -> String {
        throw CompanionServiceError.unavailable("This computer can't take images.")
    }
    func wake(_ target: CompanionTarget, resume: Bool, clientCommandID: String) async throws {
        throw CompanionServiceError.unavailable("This computer does not support waking this agent.")
    }
    func statFiles(_ paths: [String], target: CompanionTarget) async throws -> Set<String> { [] }
    func content(_ reference: CompanionContentReference, target: CompanionTarget, maximumBytes: Int) async throws -> CompanionContent {
        throw CompanionServiceError.unavailable("Bounded content reads are unavailable.")
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        throw CompanionServiceError.unavailable("Rich content is unavailable. Enable Rich chat content on your computer and use a compatible Annex version.")
    }
    func htmlSiblingContent(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        try await content(reference, target: target)
    }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        throw CompanionServiceError.noControl
    }
    func removeQueued(_ messageID: String, target: CompanionTarget, clientCommandID: String) async throws -> Bool {
        throw CompanionServiceError.unavailable("This computer does not support removing queued messages.")
    }
    func sessions(for target: CompanionTarget) async throws -> [CompanionSessionSummary] {
        throw CompanionServiceError.unavailable("This computer does not support conversation archives yet.")
    }
    func archive(for target: CompanionTarget, sessionID: String) throws -> any CompanionArchiveReading {
        throw CompanionServiceError.unavailable("This computer does not support conversation archives yet.")
    }
    func answer(_ questionID: String, answers: [String: CompanionAnswer], target: CompanionTarget, clientCommandID: String) async throws {
        throw CompanionServiceError.unavailable("This computer does not support answering questions yet.")
    }
    func createOptions(for project: CompanionProjectTarget) async throws -> CompanionCreateOptions {
        throw CompanionServiceError.noControl
    }
    func create(_ request: CompanionCreateRequest) async throws -> CompanionCreateReceipt {
        throw CompanionServiceError.noControl
    }
    func settings(for target: CompanionTarget) async throws -> CompanionAgentSettings {
        throw CompanionServiceError.noControl
    }
    func checkExecutionPolicyUpdate(target: CompanionTarget, clientCommandID: String) async throws -> CompanionAgentSettings {
        throw CompanionServiceError.uncertain("The policy request is not confirmed. Check the computer before editing it again.")
    }
    func updateSettings(_ change: CompanionSettingsChange, target: CompanionTarget, clientCommandID: String) async throws -> CompanionAgentSettings {
        throw CompanionServiceError.noControl
    }
    func setModel(_ model: String, effort: CompanionEffortChoice?, target: CompanionTarget, clientCommandID: String) async throws {
        throw CompanionServiceError.noControl
    }
    func setLevel(_ level: CompanionPermissionLevel, target: CompanionTarget, clientCommandID: String) async throws {
        throw CompanionServiceError.noControl
    }
    func answerHelperRequest(_ request: CompanionHelperRequest, approve: Bool, force: Bool, clientCommandID: String) async throws {
        throw CompanionServiceError.noControl
    }
    func answerGrantRequest(_ request: CompanionGrantRequest, answer: CompanionGrantRequest.Answer, clientCommandID: String) async throws {
        throw CompanionServiceError.noControl
    }
    func answerGrantRequest(_ request: CompanionGrantRequest, answer: CompanionGrantRequest.Answer, updateMode: AnnexUpdateMode?, clientCommandID: String) async throws {
        guard updateMode == nil else { throw CompanionServiceError.unavailable("This service cannot approve computer updates.") }
        try await answerGrantRequest(request, answer: answer, clientCommandID: clientCommandID)
    }
    func requestAppUpdate(hostID: String, clientCommandID: String) async throws {
        throw CompanionServiceError.unavailable("This computer cannot request updates from your device.")
    }
    func checkAppUpdate(hostID: String, clientCommandID: String) async throws {
        throw CompanionServiceError.unavailable("This computer cannot check for updates from your device.")
    }
    func cancelAppUpdate(hostID: String, requestID: String, clientCommandID: String) async throws {
        throw CompanionServiceError.unavailable("This computer cannot cancel updates from your device.")
    }
    func changes(for project: CompanionProjectTarget) async throws -> CompanionChanges {
        throw CompanionServiceError.unavailable("This computer can't show its changes.")
    }
    func diff(of file: CompanionChangedFile, in project: CompanionProjectTarget) async throws -> CompanionFileDiff {
        throw CompanionServiceError.unavailable("This computer can't show its changes.")
    }
    func setProject(_ project: CompanionProjectTarget, pinned: Bool, clientCommandID: String) async throws -> CompanionProjectState {
        throw CompanionServiceError.noControl
    }
    func setProject(_ project: CompanionProjectTarget, inactive: Bool, clientCommandID: String) async throws -> CompanionProjectState {
        throw CompanionServiceError.noControl
    }
    func dismissFinishedQuick(_ target: CompanionTarget, clientCommandID: String) async throws -> [CompanionFinishedRun] {
        throw CompanionServiceError.noControl
    }
    func clearFinishedQuick(_ project: CompanionProjectTarget, clientCommandID: String) async throws -> [CompanionFinishedRun] {
        throw CompanionServiceError.noControl
    }
}
