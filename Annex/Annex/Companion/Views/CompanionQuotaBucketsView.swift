import SwiftUI

/// Public desktop labels and measurements, without a provider or window allowlist.
struct CompanionQuotaBucketsView: View {
    let groups: [CompanionHelperQuota.BucketGroup]
    var showsProgress = false

    var body: some View {
        ForEach(Array(groups.enumerated()), id: \.offset) { groupIndex, group in
            VStack(alignment: .leading, spacing: 8) {
                Text(group.name).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                ForEach(Array(group.buckets.enumerated()), id: \.offset) { bucketIndex, bucket in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(bucket.bucketText) (\(bucket.windowText))").font(.subheadline)
                        Text(bucket.remainingText()).font(.subheadline)
                        if showsProgress, let remaining = bucket.remainingPercent {
                            ProgressView(value: remaining, total: 100)
                                .accessibilityLabel("\(group.name), \(bucket.bucketText), \(bucket.windowText)")
                                .accessibilityValue(bucket.remainingText())
                        }
                        Text(bucket.resetText()).font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("quota-bucket-\(groupIndex)-\(bucketIndex)")
                }
            }
        }
    }
}
