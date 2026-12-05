import Foundation

extension CompanionHelperQuota {
    struct Bucket: Sendable, Equatable {
        var group: String?
        var bucket: String?
        var window: String?
        var reading: Window

        var groupText: String { readable(group) ?? "Unknown group" }
        var bucketText: String { readable(bucket) ?? "Unknown bucket" }
        var windowText: String { readable(window) ?? "Unknown window" }
        private func readable(_ value: String?) -> String? {
            value.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
        }
        var remainingPercent: Double? { reading.remainingPercent }
        func remainingText(locale: Locale = .current) -> String { reading.remainingText(locale: locale) }
        func resetText(locale: Locale = .current, timeZone: TimeZone = .current) -> String {
            reading.resetText(locale: locale, timeZone: timeZone)
        }
    }
    struct BucketGroup: Sendable, Equatable {
        var name: String
        var buckets: [Bucket]
    }
    var bucketGroups: [BucketGroup] {
        var groups: [BucketGroup] = []
        var indices: [String?: Int] = [:]
        for bucket in buckets {
            if let index = indices[bucket.group] { groups[index].buckets.append(bucket) }
            else {
                indices[bucket.group] = groups.count
                groups.append(.init(name: bucket.groupText, buckets: [bucket]))
            }
        }
        return groups
    }
}

extension CompanionHelperQuota.Window {
    var remainingPercent: Double? {
        guard let usedPercent, usedPercent.isFinite, (0...100).contains(usedPercent) else { return nil }
        return 100 - usedPercent
    }
    func remainingText(locale: Locale = .current) -> String {
        guard let remainingPercent else { return "Unknown" }
        return remainingPercent.formatted(.number.precision(.fractionLength(0...1)).locale(locale)) + "% remaining"
    }
    func resetText(locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let resetsAt, resetsAt.timeIntervalSinceReferenceDate.isFinite else { return "Reset time unknown" }
        return "Resets " + resetsAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: timeZone))
    }
}
