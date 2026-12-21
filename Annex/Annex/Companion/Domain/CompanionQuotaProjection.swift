import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// The computer's burn-rate projection for one plan-limit window (Clubhouse #5044, `quota-pace.ts`).
/// The computer does the projecting; the phone only checks that the reading behind it is recent, and words it
/// exactly as the computer's Settings › Usage does (`usage-format.ts` `projectionText`).
nonisolated struct CompanionQuotaProjection: Sendable, Equatable {
    enum Lookback: String, Sendable, Equatable {
        case twoHours = "2h"
        case day = "24h"
    }
    enum Outcome: Sendable, Equatable {
        /// The limit is reached this long before the window resets.
        case runsOut(early: TimeInterval)
        /// This share of the limit is left when the window resets.
        case left(percent: Int)
    }

    /// The newest reading has to be at least this recent for a rate to mean anything now (`PROJECTION_MAX_AGE_MS`).
    static let maximumAge: TimeInterval = 30 * 60
    /// No real window is anywhere near this long; it keeps a hostile `earlyMs` from trapping the Int rounding in `earlyText`.
    static let maximumEarly: TimeInterval = 10 * 365 * CompanionQuotaBar.daySeconds

    var lookback: Lookback
    /// When the newest reading behind the projection was made, on the computer's clock.
    var newestAt: Date
    var outcome: Outcome

    /// `isProjectionCurrent`: `now` must be the computer's clock (serverNow), never the phone's.
    func isCurrent(now: Date) -> Bool { now.timeIntervalSince(newestAt) <= Self.maximumAge }

    /// "At the last 2 hours’ rate, weekly limit reached ~2 days early".
    func text(limitName: String) -> String {
        let rate = "At the last \(lookback == .twoHours ? "2 hours" : "24 hours")’ rate"
        switch outcome {
        case .left(let percent):
            return "\(rate), projected ~\(100 - percent)% used at reset"
        case .runsOut(let early) where early < 5 * CompanionQuotaBar.minuteSeconds:
            return "\(rate), \(limitName) reached about when it resets"
        case .runsOut(let early):
            return "\(rate), \(limitName) reached \(Self.earlyText(early))"
        }
    }

    /// "~2 days early", "~3 hours early", "~45 minutes early", rounded like the computer (half away from zero).
    static func earlyText(_ seconds: TimeInterval) -> String {
        func plural(_ count: Int, _ unit: String) -> String { "\(count) \(unit)\(count == 1 ? "" : "s")" }
        if seconds >= 36 * CompanionQuotaBar.hourSeconds {
            return "~\(plural(Int((seconds / CompanionQuotaBar.daySeconds).rounded()), "day")) early"
        }
        if seconds >= 90 * CompanionQuotaBar.minuteSeconds {
            return "~\(plural(Int((seconds / CompanionQuotaBar.hourSeconds).rounded()), "hour")) early"
        }
        return "~\(plural(Int((seconds / (5 * CompanionQuotaBar.minuteSeconds)).rounded()) * 5, "minute")) early"
    }
}

extension CompanionQuotaProjection {
    /// One entry of `projections[windowKey]`. Unknown lookbacks or outcomes and malformed values are not projections.
    nonisolated init?(json: AnnexJSON?) {
        guard let json, case .object = json,
              let lookback = json["lookback"]?.string.flatMap(Lookback.init(rawValue:)),
              let newestAtMs = Self.number(json["newestAt"]), newestAtMs >= 0,
              let outcome = json["outcome"]?.string else { return nil }
        switch outcome {
        case "runs_out":
            guard let earlyMs = Self.number(json["earlyMs"]), earlyMs >= 0, earlyMs / 1_000 <= Self.maximumEarly else { return nil }
            self.outcome = .runsOut(early: earlyMs / 1_000)
        case "left":
            // The computer sends a rounded whole percent; anything else is not one it could have said.
            guard let percent = Self.number(json["leftPercent"]), (0...100).contains(percent), percent == percent.rounded() else { return nil }
            self.outcome = .left(percent: Int(percent))
        default:
            return nil
        }
        self.lookback = lookback
        self.newestAt = Date(timeIntervalSince1970: newestAtMs / 1_000)
    }

    /// `projections` keyed by window. Absent, empty or malformed input is no projections.
    nonisolated static func map(json: AnnexJSON?) -> [String: [Self]] {
        guard case .object(let windows)? = json else { return [:] }
        return windows.compactMapValues { raw in
            guard case .array(let values) = raw else { return nil }
            let projections = values.compactMap { Self(json: $0) }
            return projections.isEmpty ? nil : projections
        }
    }

    private nonisolated static func number(_ value: AnnexJSON?) -> Double? {
        let number: Double? = switch value { case .integer(let v)?: Double(v); case .number(let v)?: v; default: nil }
        return number.flatMap { $0.isFinite ? $0 : nil }
    }
}
