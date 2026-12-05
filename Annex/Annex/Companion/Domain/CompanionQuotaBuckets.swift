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
        func remainingText(locale: Locale = .current) -> String {
            guard let used = reading.usedPercent, used.isFinite, (0...100).contains(used) else { return "Unknown" }
            return (100 - used).formatted(.number.precision(.fractionLength(0...1)).locale(locale)) + "% remaining"
        }
        func resetText(locale: Locale = .current, timeZone: TimeZone = .current) -> String {
            guard let date = reading.resetsAt else { return "Reset time unknown" }
            return "Resets " + date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: timeZone))
        }
    }
    struct BucketGroup: Sendable, Equatable {
        var name: String
        var buckets: [Bucket]
    }
    var bucketGroups: [BucketGroup] {
        var groups: [BucketGroup] = []
        for bucket in buckets {
            if let index = groups.firstIndex(where: { $0.name == bucket.groupText }) { groups[index].buckets.append(bucket) }
            else { groups.append(.init(name: bucket.groupText, buckets: [bucket])) }
        }
        return groups
    }
}
