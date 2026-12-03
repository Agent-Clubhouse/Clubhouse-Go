import SwiftUI

/// Host-scoped inbox only. An artifact has no conversation/agent association in the v1 contract.
/// Production has no entry point while the desktop implementation/security gate is pending.
struct CompanionReceivedArtifactsInbox: View {
    let hostID: String
    let hostName: String
    let capabilityAvailable: Bool
    let load: @MainActor () async throws -> CompanionReceivedArtifactInbox
    let open: @MainActor (String, CompanionReceivedArtifact) -> Void
    @State private var inbox: CompanionReceivedArtifactInbox?
    @State private var error: String?
    @State private var attempt = 0
    var body: some View {
        List {
            Section {
                Text(hostName).font(.caption).foregroundStyle(.secondary)
                if !capabilityAvailable { Text("Received-file previews aren't available from this desktop.") }
                else if let error {
                    Text(error)
                    Button("Try again") { attempt += 1 }
                } else if let inbox {
                    ForEach(inbox.artifacts) { artifact in
                        if artifact.previewAvailable {
                            Button { open(hostID, artifact) } label: { row(artifact) }
                        } else { row(artifact) }
                    }
                    if inbox.artifacts.isEmpty { Text("No received files") }
                    if inbox.limited { Text("Showing the first 200 received files. Open the desktop inbox for the rest.") }
                } else { ProgressView("Loading received files…") }
            } footer: {
                Text("Previews use files already prepared on your desktop. Viewing this inbox never downloads, saves, accepts or extracts an offer.")
            }
        }
        .navigationTitle("Received files").navigationBarTitleDisplayMode(.inline)
        .privacySensitive()
        .task(id: "\(hostID):\(capabilityAvailable):\(attempt)") {
            inbox = nil; error = nil
            guard capabilityAvailable else { return }
            do {
                let value = try await load(); try Task.checkCancellation(); inbox = value
            } catch is CancellationError { return }
            catch { self.error = error.localizedDescription }
        }
    }
    private func row(_ artifact: CompanionReceivedArtifact) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: artifact.name).font(.headline)
            Text("\(artifact.reportedType) • \(ByteCountFormatter.string(fromByteCount: artifact.size, countStyle: .file))").font(.caption)
            Text(artifact.previewStatus).font(.caption).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine).accessibilityIdentifier("companion-received-file")
    }
}
