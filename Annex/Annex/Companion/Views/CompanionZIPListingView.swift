import SwiftUI

struct CompanionZIPListingView: View {
    enum Sort: String, CaseIterable { case path = "Path", size = "Size" }
    let listing: CompanionZIPListing
    @State private var sort = Sort.path
    private var entries: [CompanionZIPListing.Entry] {
        listing.entries.sorted {
            if sort == .size, $0.uncompressedSize != $1.uncompressedSize { return $0.uncompressedSize > $1.uncompressedSize }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id < $1.id
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Archive contents • listing only; files cannot be opened or extracted here.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Sort entries", selection: $sort) {
                ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).accessibilityIdentifier("companion-zip-sort")
            if listing.truncated {
                Text("Partial listing: \(listing.entries.count) of \(listing.entryCount) entries. Open the archive on your computer for the rest.")
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("companion-zip-truncated")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: entry.isDirectory ? "folder" : "doc").accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: entry.name).font(.callout.monospaced()).textSelection(.enabled)
                                Text("\(ByteCountFormatter.string(fromByteCount: entry.uncompressedSize, countStyle: .file)) • \(ByteCountFormatter.string(fromByteCount: entry.compressedSize, countStyle: .file)) compressed")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.leading, CGFloat(entry.depth) * 12).padding(.vertical, 8)
                        .accessibilityElement(children: .ignore).accessibilityLabel(entry.name)
                        .accessibilityValue("Listing only; cannot be opened. \(entry.uncompressedSize) bytes, \(entry.compressedSize) compressed bytes")
                        .accessibilityIdentifier("companion-zip-entry")
                        Divider()
                    }
                    if entries.isEmpty { Text("Empty archive") }
                }
            }.accessibilityIdentifier("companion-zip-listing")
        }.frame(maxHeight: .infinity, alignment: .top)
    }
}
