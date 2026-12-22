import Foundation

/// When a paired computer was last reachable, as every calm offline label words it.
enum CompanionLastSeen {
    /// "last seen 4h ago", or nil when no usable time is known. A clock ahead of this device never reads as the future.
    static func text(_ date: Date?, now: Date = Date()) -> String? {
        guard let date, date.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return "last seen \(CompanionFinishedRun.ago(min(date, now), now: now))"
    }

    /// The desktop's ISO 8601 presence time, with or without fractional seconds.
    static func date(presence value: String?) -> Date? {
        guard let value else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
    }
}

extension CompanionConnection {
    /// Work is under way now, so a progress indicator is truthful. A settled `.offline` never is, even while the
    /// transport keeps probing in the background.
    var isRecovering: Bool {
        switch self {
        case .connecting, .reconnecting, .synchronizing: true
        case .offline, .connected, .failed: false
        }
    }
}

extension CompanionHost {
    /// "Offline · last seen 4h ago" once settled, plain "Offline" when the time is unknown; otherwise the state's label.
    func connectionLabel(now: Date = Date()) -> String {
        guard connection == .offline, let seen = CompanionLastSeen.text(lastSeen, now: now) else { return connection.label }
        return "\(connection.label) · \(seen)"
    }

    /// The state as a sentence: "Studio Mac is offline · last seen 4h ago".
    func connectionSentence(now: Date = Date()) -> String {
        let sentence = connection.sentence(hostName: name)
        guard connection == .offline, let seen = CompanionLastSeen.text(lastSeen, now: now) else { return sentence }
        return "\(sentence) · \(seen)"
    }
}

/// Last-seen times across launches, so a computer that is still off after a relaunch keeps its label. A display hint
/// only: never connection state or authority. Disabled unless defaults are injected, as in `CompanionAppearanceCache`.
struct CompanionLastSeenCache {
    static let key = "companion.lastSeen.v1"
    static let hostLimit = 32
    private let defaults: UserDefaults?
    init(defaults: UserDefaults? = nil) { self.defaults = defaults }

    func read() -> [String: Date] {
        guard let stored = defaults?.dictionary(forKey: Self.key) as? [String: Double] else { return [:] }
        return stored.filter { $0.value.isFinite }.mapValues { Date(timeIntervalSince1970: $0) }
    }
    func remember(hostID: String, date: Date) {
        guard let defaults, !hostID.isEmpty, date.timeIntervalSince1970.isFinite else { return }
        var entries = read()
        entries[hostID] = date
        while entries.count > Self.hostLimit, let oldest = entries.min(by: { $0.value < $1.value })?.key { entries[oldest] = nil }
        defaults.set(entries.mapValues(\.timeIntervalSince1970), forKey: Self.key)
    }
    func remove(hostID: String) {
        var entries = read()
        guard entries.removeValue(forKey: hostID) != nil else { return }
        defaults?.set(entries.mapValues(\.timeIntervalSince1970), forKey: Self.key)
    }
}
