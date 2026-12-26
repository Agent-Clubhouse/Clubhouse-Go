import Foundation
#if !SHARE_EXTENSION
import ClubhouseTransport
#endif

/// Only routing and display values cross the App Group boundary. No endpoints, transport or credentials.
nonisolated struct CompanionShareTarget: Identifiable, Codable, Equatable, Sendable {
    struct Route: Codable, Hashable, Sendable {
        let hostID: String
        let dispatcherAgentID: String
        /// The existing opaque, local content-permission scope changes on re-pair.
        var permissionScope: String?
    }
    let id: Route
    let computer: String
    let dispatcher: String
    var online: Bool
}

nonisolated struct CompanionShareDirectory: Codable, Equatable, Sendable {
    var targets: [CompanionShareTarget] = []
    var lastUsed: CompanionShareTarget.Route?
    var preferredHostID: String?

    var selection: CompanionShareTarget? {
        targets.first { $0.id == lastUsed }
            ?? targets.first { $0.online && $0.id.hostID == preferredHostID }
            ?? targets.first { $0.online }
            ?? targets.first { $0.id.hostID == preferredHostID }
            ?? targets.first
    }

    /// Restoration can report an empty or partial catalog. Retain known destinations offline until a
    /// complete desktop report replaces them, or a confirmed unpair removes them.
    mutating func publish(_ current: [CompanionShareTarget], paired: Set<String>, resolved: Set<String>, preferred: String?) {
        let listed = Set(current.map(\.id.hostID))
        let retained = targets.filter {
            paired.contains($0.id.hostID) && !resolved.contains($0.id.hostID) && !listed.contains($0.id.hostID)
        }.map { target in
            var copy = target
            copy.online = false
            return copy
        }
        targets = current.filter { paired.contains($0.id.hostID) } + retained
        if !targets.contains(where: { $0.id == lastUsed }) { lastUsed = nil }
        preferredHostID = preferred
    }
}

nonisolated struct CompanionShareAttachment: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let filename: String
    let mimeType: String
    let bytes: Int

    init(filename: String, mimeType: String, bytes: Int) throws {
        guard bytes >= 0 else { throw CompanionShareIssue.invalidFile }
        guard bytes <= AnnexAttachmentFilename.maximumBytes else { throw CompanionShareIssue.tooLarge }
        self.id = UUID()
        self.filename = AnnexAttachmentFilename.sanitized(filename)
        let normalized = mimeType.lowercased()
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: false)
        self.mimeType = parts.count == 2 && normalized.utf8.count <= 128 && parts.allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || ".+-_".utf8.contains($0) }
        } ? normalized : "application/octet-stream"
        self.bytes = bytes
    }

    var isRaster: Bool {
        bytes > 0 && ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mimeType)
    }
}

nonisolated struct CompanionShareDraft: Sendable {
    /// The extension owns these private temporary copies until enqueue returns.
    struct File: Sendable, Identifiable {
        let attachment: CompanionShareAttachment
        let source: URL
        var id: UUID { attachment.id }
    }
    static let maximumCount = 10
    // Leaves room for command keys and even worst-case JSON escaping under the 1 MiB wire cap.
    static let maximumTextBytes = 128 * 1024
    var text = ""
    var files: [File] = []

    func message(note: String) throws -> String {
        guard files.count <= Self.maximumCount else { throw CompanionShareIssue.tooMany }
        guard Set(files.map(\.id)).count == files.count else { throw CompanionShareIssue.invalidFile }
        let value = [note, text].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !value.isEmpty || !files.isEmpty else { throw CompanionShareIssue.empty }
        guard value.utf8.count <= Self.maximumTextBytes else { throw CompanionShareIssue.textTooLong }
        guard !value.localizedCaseInsensitiveContains("clubhousego://pair"),
              !value.utf8.contains(0) else { throw CompanionShareIssue.privateLink }
        return value
    }
}

nonisolated enum CompanionShareIssue: String, Codable, Error, LocalizedError, Sendable {
    case tooMany, tooLarge, invalidFile, textTooLong, empty, privateLink, storage, destination
    case unsupported, refused, sleeping, unknown, unavailable, notChat

    var errorDescription: String? {
        switch self {
        case .tooMany: "Share up to 10 items at a time."
        case .tooLarge: "Choose a file no larger than 20 MB."
        case .invalidFile: "This file couldn’t be read. Choose a downloaded file and try again."
        case .textTooLong: "Shorten the shared text and note to 128 KB or less."
        case .empty: "Choose some text, a link or a file to share."
        case .privateLink: "Remove private pairing links or unsupported characters before sharing."
        case .storage: "Couldn’t access local shares. Check available storage and reopen Clubhouse Go."
        case .destination: "This Dispatcher is unavailable. Check the pairing in Clubhouse Go."
        case .unsupported: "This computer can’t accept these attachments. Update Clubhouse and retry."
        case .refused: "The computer declined this share. Check Dispatcher Chat before retrying."
        case .sleeping, .notChat: "Dispatcher didn’t wake. Open its chat and retry."
        case .unknown: "Delivery is unconfirmed. Check Dispatcher Chat before removing this share."
        case .unavailable: "Queued locally — will send when connected"
        }
    }
}

nonisolated enum CompanionShareState: Codable, Equatable, Sendable {
    case queued
    case sending
    case failed(CompanionShareIssue)
}

nonisolated struct CompanionShareItem: Codable, Equatable, Identifiable, Sendable {
    /// Stable local identity and original wire commandId, including for existing version 1 records.
    let idempotencyKey: UUID
    var id: UUID { idempotencyKey }
    /// Only a verified rejection permits a new command. All uncertain retries use the original attempt.
    var retryCommandID: UUID?
    var commandID: UUID { retryCommandID ?? idempotencyKey }
    let target: CompanionShareTarget
    let createdAt: Date
    let summary: String
    let attachments: [CompanionShareAttachment]
    var state: CompanionShareState = .queued
    /// Persist the desktop's Retry-After across notifications, app restarts and competing windows.
    var retryAfter: Date?

    /// Durable write-ahead record. Changing the session or re-uploading after a lost reply would
    /// change the desktop's idempotency fingerprint, even with the same commandId.
    struct Attempt: Codable, Equatable, Sendable {
        let epoch: String
        let sessionID: String
        let attachmentIDs: [String]
        let startedAt: Date
        let expiresAt: Date
    }
    var attempt: Attempt?
    var requiresRemovalConfirmation: Bool { attempt != nil }
}

nonisolated struct CompanionShareIndex: Codable, Equatable, Sendable {
    var version = 1
    var directory = CompanionShareDirectory()
    var items: [CompanionShareItem] = []

    /// FIFO per destination. An offline Mac must never divert or stall a different computer's chat.
    mutating func claim(online: Set<CompanionShareTarget.Route>, excluding: Set<UUID>, now: Date)
        -> (item: CompanionShareItem?, retryAfter: Date?) {
        var seen = Set<CompanionShareTarget.Route>()
        var earliest: Date?
        for position in items.indices {
            let item = items[position]
            guard seen.insert(item.target.id).inserted, online.contains(item.target.id), item.state == .queued else { continue }
            if let deadline = item.retryAfter, deadline > now {
                earliest = min(earliest ?? deadline, deadline)
                continue
            }
            guard !excluding.contains(item.id) else { continue }
            items[position].state = .sending
            items[position].retryAfter = nil
            return (items[position], nil)
        }
        return (nil, earliest)
    }
}

#if !SHARE_EXTENSION
/// Small, equality-checked projection so unrelated catalog/status churn cannot trigger more drains.
struct CompanionShareCatalog: Equatable, Sendable {
    var targets: [CompanionShareTarget] = []
    var resolved = Set<String>()
    var ready = Set<CompanionShareTarget.Route>()
    var sleeping = Set<CompanionShareTarget.Route>()

    init(hosts: [CompanionHost] = []) {
        for host in hosts {
            let online = host.connection.canOperate && !host.catalogRefreshFailed
            if online, host.hasLoadedCatalog, host.dispatcher?.isLoading != true { resolved.insert(host.id) }
            guard let agent = host.dispatcherAgent, agent.id.hostID == host.id,
                  !agent.id.agentID.isEmpty, host.isDispatcher(agent.id) else { continue }
            let route = CompanionShareTarget.Route(hostID: host.id, dispatcherAgentID: agent.id.agentID,
                                                   permissionScope: host.contentPermissionScope)
            targets.append(.init(id: route, computer: host.name, dispatcher: host.dispatcherDisplayName, online: online))
            // A busy chat without steer or queue cannot accept a send yet. Its transition to
            // ready should wake the drain without requiring a manual retry or another reconnect.
            let busy = agent.status == .working && agent.capabilities.intersection([.steer, .queue]).isEmpty
            if online, host.canControl, host.dispatcher?.voiceCallActive != true, agent.status != .starting, !busy {
                ready.insert(route)
                if agent.status == .sleeping || agent.status == .stopped { sleeping.insert(route) }
            }
        }
    }
}
#endif
