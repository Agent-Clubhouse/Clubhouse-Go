#if DEBUG
import SwiftUI

struct CompanionReceivedArtifactSampleView: View {
    @State private var selected: CompanionReceivedArtifact?
    var body: some View {
        NavigationStack {
            CompanionReceivedArtifactsInbox(hostID: "sample-desktop", hostName: "Sample desktop",
                capabilityAvailable: !ProcessInfo.processInfo.arguments.contains("--companion-preview-received-off"), load: {
                    try .init(json: CompanionReceivedArtifactSample.value("inbox"), capabilityAvailable: true)
                }, open: { _, artifact in selected = artifact })
        }
        .sheet(item: $selected) { artifact in
            NavigationStack {
                VStack {
                    Text(artifact.name)
                    if let value = try? CompanionReceivedArtifactSample.value("regular"),
                       let preview = try? CompanionReceivedArtifactPreview(json: value, capabilityAvailable: true, zipCapabilityAvailable: true),
                       let listing = preview.content.zipListing {
                        CompanionZIPListingView(listing: listing)
                    }
                }.padding().navigationTitle("Sample received file")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { selected = nil } } }
            }
        }
    }
}
#endif
