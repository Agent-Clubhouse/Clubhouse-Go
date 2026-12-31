import Foundation
import Observation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Desktop message-routing.ts. Compute at the message boundary, never from a SwiftUI body.
nonisolated enum CompanionMessageDisplay: Sendable, Equatable {
    case you(String)
    case others([CompanionRoutedMessagePart])
}

nonisolated enum CompanionMessageRouting {
    private static let sectionHeader = pattern(#"^(\d+) updates, oldest first:\n\n"#)
    private static let clubhouse = pattern(#"^\[Clubhouse\] "#)
    private static let helper = pattern(#"^\[FROM HELPER:([^\]]+?) \(([^)\]]+)\)\] "#)
    private static let question = pattern(#"^\[QUESTION FROM HELPER:([^\]]+?) \(([^)\]]+)\)\] .*? is waiting for your answer\. Answer with answer_helper_question, requestId "[^"]*"\. If the user should decide, call it with escalate: true instead\.\n?"#)
    private static let from = pattern(#"^(?:\[TASK:[^\]]+\] )?\[FROM:([^\]]+)\] "#)
    // ICU $ also accepts a final newline; \z matches JavaScript's actual end-of-input anchor.
    private static let replyFooter = pattern(#"\n\n---\nReply to [^\n]* via tool "[^"\n]*" with task_id="[^"\n]*"\. Prefix your response with TASK_RESULT:\S*\.\z"#)
    private static let missionFooter = pattern(#"\n\n---\nYou are a helper agent started by [^\n]*\. Use the message_parent tool to send [^\n]* your progress, questions and results\.(?:\n\n\[FROM:[^\]]+\] )?"#)
    private static let fileNotice = pattern(#"^File delivered: ([^\n]*) — read this file for content from [^\n]*\.\z"#)
    private static let tap = pattern(#"^Group Project notification — shoulder tap from "([^"\n]*)" in "[^"\n]*"\n([\s\S]*?)\n\n---\nRESPONSE INSTRUCTIONS:\n[\s\S]*\z"#)
    private static let taskMarker = pattern(#"^TASK_(?:RESULT|ACK):[^\s:]+(?::\s*|\s+|\z)"#)

    private static func pattern(_ text: String) -> NSRegularExpression { try! NSRegularExpression(pattern: text) }
    private static func match(_ pattern: NSRegularExpression, _ text: String) -> NSTextCheckingResult? {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }
    private static func group(_ result: NSTextCheckingResult, _ index: Int, _ text: String) -> String {
        String(text[Range(result.range(at: index), in: text)!])
    }
    private static func replacing(_ pattern: NSRegularExpression, in text: String, with replacement: String) -> String {
        guard let result = match(pattern, text), let range = Range(result.range, in: text) else { return text }
        return text.replacingCharacters(in: range, with: replacement)
    }
    private static func nameFromLabel(_ label: String) -> String {
        guard let at = label.lastIndex(of: "@"), at > label.startIndex else { return label }
        return String(label[..<at])
    }
    static func stripTaskMarker(_ text: String) -> String { replacing(taskMarker, in: text, with: "") }
    static func isLongMessage(_ text: String) -> Bool {
        // Count LF code units: Swift treats CRLF as one Character, but JavaScript splits on its LF.
        text.utf16.count > 800 || text.utf16.reduce(1) { $1 == 10 ? $0 + 1 : $0 } > 14
    }

    private static func splitCoalesced(_ text: String) -> [String] {
        guard let header = match(sectionHeader, text), let count = Int(group(header, 1, text)) else { return [text] }
        var rest = String(text[Range(header.range, in: text)!.upperBound...])
        var sections: [String] = []
        guard count > 0 else { return sections }
        for index in 1...count {
            let label = "--- \(index) of \(count) ---\n"
            guard rest.hasPrefix(label) else { return [text] }
            rest.removeFirst(label.count)
            if index == count { sections.append(rest) }
            else {
                guard let next = rest.range(of: "\n\n--- \(index + 1) of \(count) ---\n") else { return [text] }
                sections.append(String(rest[..<next.lowerBound]))
                rest = String(rest[rest.index(next.lowerBound, offsetBy: 2)...])
            }
        }
        return sections
    }
    private static func parseSection(_ text: String) -> CompanionRoutedMessagePart {
        if match(clubhouse, text) != nil { return .init(fromClubhouse: true, text: replacing(clubhouse, in: text, with: "")) }
        if let helper = match(helper, text) ?? match(question, text) {
            return .init(sender: .init(agentID: group(helper, 2, text), name: group(helper, 1, text)),
                         text: String(text[Range(helper.range, in: text)!.upperBound...]))
        }
        if let from = match(from, text) {
            var body = String(text[Range(from.range, in: text)!.upperBound...])
            body = replacing(replyFooter, in: body, with: "")
            if let footer = match(missionFooter, body) {
                body = replacing(missionFooter, in: body, with: group(footer, 0, body).hasSuffix("] ") ? "\n\n" : "")
            }
            if let file = match(fileNotice, body) { body = "File delivered: \(group(file, 1, body))" }
            return .init(sender: .init(name: nameFromLabel(group(from, 1, text))), text: body)
        }
        return .init(text: text)
    }
    static func parseRoutedText(_ text: String) -> [CompanionRoutedMessagePart] { splitCoalesced(text).map(parseSection) }
    static func display(source: String?, text: String, routed: [CompanionRoutedMessagePart] = []) -> CompanionMessageDisplay {
        // What the person typed or spoke aloud is theirs. Display only: it grants nothing.
        if source == nil || source == "user" || source == "annex" || source == "voice" { return .you(text) }
        if !routed.isEmpty { return .others(routed.map(shown)) }
        if source == "system" { return .others([.init(fromClubhouse: true, text: text)]) }
        if source == "group_project" { return .others([.init(text: text)]) }
        if source == "shoulder_tap" {
            guard let tap = match(tap, text) else { return .others([.init(text: text)]) }
            let name = group(tap, 1, text), body = group(tap, 2, text)
            return name == "user" ? .you(body) : .others([.init(sender: .init(name: nameFromLabel(name)), text: body)])
        }
        let parts = parseRoutedText(text).map(shown)
        if source == "mission" && !parts.contains(where: { $0.sender != nil || $0.fromClubhouse }) { return .you(text) }
        return .others(parts)
    }
    private static func shown(_ part: CompanionRoutedMessagePart) -> CompanionRoutedMessagePart {
        var part = part; part.text = part.displayText; return part
    }
}

/// Only the identity a sender row draws. Runtime status and streaming metadata cannot invalidate the lookup.
struct CompanionSenderIdentity: Sendable, Equatable {
    var id: String
    var name: String
    var color: String? = nil
    var emoji: String? = nil
    var icon: CompanionIconReference? = nil
    var isQuick = false

    var face: CompanionAgentFace {
        .content(name: name, emoji: emoji, hasIcon: icon != nil, isQuick: isQuick)
    }
}

extension CompanionSenderIdentity {
    init(agent: CompanionAgent) {
        self.init(id: agent.id.agentID, name: agent.displayName, color: agent.color, emoji: agent.emoji, icon: agent.icon, isQuick: agent.isQuick)
    }
}

/// An equatable value supplied by transcript parents; only other-sender rows subscribe to it.
/// A sender id can be an address, `agentId@machine` (#339): an agent on another machine of the network, relayed
/// here. It's looked up on that machine when this phone has it, and always named with its machine.
struct CompanionSenderResolver: Sendable, Equatable {
    private var byID: [String: CompanionSenderIdentity] = [:]
    private var uniqueNames: [String: CompanionSenderIdentity] = [:]
    /// This chat's machine: its identity fingerprint. Nil: every address is read as this machine's.
    private var hostID: String?
    /// Other machines' agents by address, already named with their machine.
    private var remote: [String: CompanionSenderIdentity] = [:]
    private var machineNames: [String: String] = [:]
    init(agents: [CompanionAgent]) {
        self.init(local: agents.map { CompanionSenderIdentity(agent: $0) })
    }
    private init(local: [CompanionSenderIdentity]) {
        // IDs keep the last match. A name resolves only if it occurs exactly once.
        var ambiguous: Set<String> = []
        for identity in local {
            byID[identity.id] = identity
            if uniqueNames.updateValue(identity, forKey: identity.name) != nil {
                ambiguous.insert(identity.name)
            }
        }
        for name in ambiguous { uniqueNames.removeValue(forKey: name) }
    }
    init(host: CompanionHost?, hosts: [CompanionHost]) {
        self.init(directory: host.map { CompanionSenderDirectoryFingerprint(host: $0, hosts: hosts) })
    }
    init(directory: CompanionSenderDirectoryFingerprint?) {
        self.init(local: directory?.localAgents ?? [])
        guard let directory else { return }
        hostID = directory.hostID
        for other in directory.remoteHosts {
            machineNames[other.hostID] = other.hostName
            for var identity in other.agents {
                identity.id = AnnexAgentAddress(agentID: identity.id, machine: other.hostID).formatted
                identity.name = Self.name(identity.name, on: other.hostName)
                remote[identity.id] = identity
            }
        }
    }
    func resolve(_ sender: CompanionRoutedMessagePart.Sender?) -> CompanionSenderIdentity? {
        guard let sender else { return nil }
        if let id = sender.agentID, !id.isEmpty {
            let address = AnnexAgentAddress(parsing: id)
            if let hostID, address.isElsewhere(than: hostID) { return remote[address.formatted] }
            return byID[address.agentID]
        }
        return uniqueNames[sender.name]
    }
    func avatarIdentity(for sender: CompanionRoutedMessagePart.Sender?) -> CompanionSenderIdentity? {
        guard let sender else { return nil }
        return resolve(sender) ?? .init(id: sender.agentID ?? sender.name, name: fallbackName(sender))
    }
    /// The name the message carries. The desktop names a sender on another machine with its machine; when it's one
    /// of this phone's desktops and the name doesn't say so, it's added.
    private func fallbackName(_ sender: CompanionRoutedMessagePart.Sender) -> String {
        guard let hostID, let id = sender.agentID, case let address = AnnexAgentAddress(parsing: id), address.isElsewhere(than: hostID),
              let machine = address.machine, let machineName = machineNames[machine] else { return sender.name }
        return Self.name(sender.name, on: machineName)
    }
    /// Projects this resolver to only the sender IDs and names actually referenced by settled rows so
    /// unrelated bystander or helper updates in `store.hosts` do not rebuild the settled hosting controller.
    func scoped(agentIDs: Set<String>, names: Set<String>) -> CompanionSenderResolver {
        guard !agentIDs.isEmpty || !names.isEmpty else { return CompanionSenderResolver(agents: []) }
        var result = CompanionSenderResolver(agents: [])
        result.hostID = hostID
        for rawID in agentIDs where !rawID.isEmpty {
            let address = AnnexAgentAddress(parsing: rawID)
            if let hostID, address.isElsewhere(than: hostID) {
                if let entry = remote[address.formatted] { result.remote[address.formatted] = entry }
                if let machine = address.machine, let name = machineNames[machine] { result.machineNames[machine] = name }
            } else if let entry = byID[address.agentID] {
                result.byID[address.agentID] = entry
            }
        }
        for name in names {
            if let entry = uniqueNames[name] { result.uniqueNames[name] = entry }
        }
        return result
    }
    private static func name(_ name: String, on machine: String) -> String {
        machine.isEmpty || name.hasSuffix(" on \(machine)") ? name : "\(name) on \(machine)"
    }
}

/// Owned above the transcript and outside snapshots. Only the part being toggled observes its open value.
@MainActor final class CompanionTranscriptExpansion {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    private var parts: [String: CompanionPartExpansion] = [:]
    private(set) var layoutVersion: UInt64 = 0
    func part(messageID: String, index: Int) -> CompanionPartExpansion {
        state(key: "\(messageID):sent:\(index)")
    }
    func state(key: String) -> CompanionPartExpansion {
        if let part = parts[key] { return part }
        let part = CompanionPartExpansion(owner: self); parts[key] = part; return part
    }
    func recordLayoutChange() {
        layoutVersion &+= 1
    }
}

@MainActor @Observable final class CompanionPartExpansion {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    @ObservationIgnored private weak var owner: CompanionTranscriptExpansion? = nil
    var open: Bool? = nil {
        didSet {
            if open != oldValue { owner?.recordLayoutChange() }
        }
    }
    init(owner: CompanionTranscriptExpansion? = nil) {
        self.owner = owner
    }
    /// Replies start readable; a deliberate collapse survives scrolling and refreshed snapshots.
    func isOpen(for text: String) -> Bool { open ?? true }
}
