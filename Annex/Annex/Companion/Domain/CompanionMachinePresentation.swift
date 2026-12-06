#if canImport(Darwin)
import Foundation

// RelativeDateTimeFormatter is a Darwin Foundation presentation API. These unchanged
// UI-facing methods stay with that implementation; portable state/decoding is separate.
extension CompanionMachineState {
    func presentation(lastSeen: Date? = nil, linkBlocked: Bool = false, now: Date = Date()) -> CompanionMachineStatePresentation {
        var text = label
        if self == .offline, let lastSeen {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            text += " · last seen \(formatter.localizedString(for: min(lastSeen, now), relativeTo: now))"
        }
        return .init(label: text, symbol: symbol,
                     detail: linkBlocked ? "\(text)\n\(CompanionMachineStatePresentation.unreachableFromPhone)" : text)
    }
}

extension CompanionConnection {
    func presentation(lastSeen: Date? = nil, linkBlocked: Bool = false, now: Date = Date()) -> CompanionMachineStatePresentation {
        machineState.presentation(lastSeen: lastSeen, linkBlocked: linkBlocked, now: now)
    }
}

extension CompanionDispatcherPresence.Remote {
        func presentation(now: Date = Date()) -> CompanionMachineStatePresentation {
            let seen = lastSeen.flatMap {
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                    ?? (try? Date.ISO8601FormatStyle().parse($0))
            }
            return machineState.presentation(lastSeen: seen, linkBlocked: link.blocksReachability, now: now)
        }
        func stateText(now: Date = Date()) -> String { presentation(now: now).label }
        func detailText(now: Date = Date()) -> String { presentation(now: now).detail }
}

struct CompanionDispatcherSwitcherRow: Identifiable {
    var id: String
    var desktop: CompanionDispatcherDesktop?
    var presence: CompanionDispatcherPresence.Remote?
    var label: String { desktop?.accessibilityLabel ?? presence?.chatLabel ?? CompanionDispatcher.name }
    var detail: String? { presence?.presentation().menuDetail }
    var accessibilityLabel: String { [label, presence?.detailText()].compactMap { $0 }.joined(separator: ", ") }

    static func rows(desktops: [CompanionDispatcherDesktop], hosts: [CompanionHost]) -> [Self] {
        var reports: [String: (remote: CompanionDispatcherPresence.Remote, received: Date, source: String)] = [:]
        for host in hosts {
            guard let received = host.dispatcherPresenceReceivedAt else { continue }
            for remote in host.dispatcherPresence?.remotes ?? [] {
                if let previous = reports[remote.id],
                   previous.received > received || (previous.received == received && previous.source < host.id) { continue }
                reports[remote.id] = (remote, received, host.id)
            }
        }
        var rows = desktops.map { Self(id: $0.id, desktop: $0, presence: reports.removeValue(forKey: $0.id)?.remote) }
        rows += reports.values.map { Self(id: $0.remote.id, presence: $0.remote) }
        return rows.sorted {
            let name = ($0.desktop?.displayName ?? CompanionDispatcher.chatDisplayName($0.presence?.dispatcherName, fromPresence: true))
                .localizedStandardCompare($1.desktop?.displayName ?? CompanionDispatcher.chatDisplayName($1.presence?.dispatcherName, fromPresence: true))
            if name != .orderedSame { return name == .orderedAscending }
            let machine = ($0.presence?.machineName ?? $0.desktop?.name ?? "")
                .localizedStandardCompare($1.presence?.machineName ?? $1.desktop?.name ?? "")
            return machine == .orderedSame ? $0.id < $1.id : machine == .orderedAscending
        }
    }
}

/// Only already-cached assistant arrivals participate. No reads, replay, persisted transcript or remote presence.
struct CompanionDispatcherReplyCheckpoint: Equatable {
    var target: CompanionTarget
    var sessionID: String?
    var latestAssistantID: String?
    init(target: CompanionTarget, chrome: CompanionConversationChrome) {
        self.target = target
        sessionID = chrome.sessionID
        latestAssistantID = chrome.latestAssistantID
    }
    init(target: CompanionTarget, conversation: CompanionConversation) {
        self.target = target
        sessionID = conversation.sessionID
        latestAssistantID = conversation.items.reversed().compactMap { item -> String? in
            guard case .message(let message) = item, message.role == .assistant else { return nil }
            return message.id
        }.first
    }
}

struct CompanionDispatcherReplies {
    private var checkpoints: [String: CompanionDispatcherReplyCheckpoint] = [:]
    private(set) var unreadHostIDs: Set<String> = []

    mutating func update(_ cached: [String: CompanionDispatcherReplyCheckpoint], visibleHostID: String?, followsLatest: Bool) {
        checkpoints = checkpoints.filter { cached[$0.key] != nil }
        unreadHostIDs.formIntersection(cached.keys)
        for (host, next) in cached {
            if let previous = checkpoints[host], previous.target == next.target, previous.sessionID == next.sessionID,
               previous.latestAssistantID != next.latestAssistantID, next.latestAssistantID != nil {
                unreadHostIDs.insert(host)
            } else if checkpoints[host]?.target != next.target || checkpoints[host]?.sessionID != next.sessionID {
                unreadHostIDs.remove(host)
            }
            checkpoints[host] = next
        }
        if followsLatest, let visibleHostID { unreadHostIDs.remove(visibleHostID) }
    }
}

#endif
