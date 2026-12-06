import Foundation

/// Read-only reports about other computers, never a source of pairing or command authority.
struct CompanionDispatcherPresence: Decodable, Equatable, Sendable {
    struct Remote: Decodable, Equatable, Sendable, Identifiable {
        struct Link: Decodable, Equatable, Sendable {
            var state: String
            var reason: String?

            /// An active link needs no second state label. Unknown values are not evidence of a block.
            var blocksReachability: Bool {
                switch state {
                case "paused", "unavailable": true
                default: false
                }
            }
            var text: String? { blocksReachability ? CompanionMachineStatePresentation.unreachableFromPhone : nil }
        }

        var machineId: String
        var machineName: String
        var address: String?
        var dispatcherName: String?
        var label: String
        var state: String
        var lastSeen: String?
        var link: Link
        var id: String { machineId }

        var chatLabel: String {
            let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
            // Beta.4 presence published the controller name without the chosen chat name.
            if text.isEmpty || text == "\(CompanionDispatcher.controllerName) on \(machineName)" {
                return "\(CompanionDispatcher.chatDisplayName(dispatcherName, fromPresence: true)) on \(machineName)"
            }
            return text
        }

        var machineState: CompanionMachineState { .init(presenceState: state) }
        func presentation(now: Date = Date()) -> CompanionMachineStatePresentation {
            let seen = lastSeen.flatMap {
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                    ?? (try? Date.ISO8601FormatStyle().parse($0))
            }
            return machineState.presentation(lastSeen: seen, linkBlocked: link.blocksReachability, now: now)
        }
        func stateText(now: Date = Date()) -> String { presentation(now: now).label }
        func detailText(now: Date = Date()) -> String { presentation(now: now).detail }

        /// Compatibility for RootView's two existing nonoptional Label sites. They will adopt presentation.symbol.
        var symbol: String { machineState.symbol ?? "circle" }
    }

    var remotes: [Remote]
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
