import SwiftUI

/// Reads the desktop's existing bounded PTY buffer. Refresh is explicit; opening never sends terminal input.
struct CompanionAgentBufferView: View {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: CompanionAgentBufferPresentation?
    @State private var error: String?
    @State private var loading = false
    @State private var refresh = UUID()
    private struct ReadID: Hashable {
        var target: CompanionTarget
        var epoch: String?
        var connected: Bool
        var mode: String?
        var refresh: UUID
    }
    private var readID: ReadID {
        .init(target: target, epoch: store.host(for: target)?.controlEpoch,
              connected: store.host(for: target)?.connection.canOperate == true,
              mode: store.agent(for: target)?.executionMode, refresh: refresh)
    }
    var body: some View {
        Group {
            if embedded { content }
            else {
                NavigationStack {
                    content.toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close", systemImage: "xmark") { dismiss() }.companionToolbarClose()
                        }
                    }
                }
            }
        }
        .task(id: readID) { await load(readID) }
    }
    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Read-only CLI snapshot from your computer. Refresh to see new output.")
                .font(.caption).foregroundStyle(.secondary)
            if loading { CompanionHostLoadingView("Reading terminal…", store: store, hostID: target.hostID) }
            if let error { Text(error).foregroundStyle(.secondary) }
            if let snapshot {
                ScrollView([.vertical, .horizontal]) {
                    Text(snapshot.text.isEmpty ? "The terminal buffer has no output yet." : snapshot.text)
                        .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                        .accessibilityIdentifier("agent-buffer-output")
                }
            }
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .companionBackground()
        .navigationTitle(store.agent(for: target)?.name ?? "CLI screen")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Refresh", systemImage: "arrow.clockwise") { refresh = UUID() }
                    .disabled(loading).accessibilityIdentifier("agent-buffer-refresh")
            }
        }
    }
    private func load(_ id: ReadID) async {
        snapshot = nil; error = nil; loading = true
        defer { if readID == id { loading = false } }
        do {
            let value = try await store.agentBuffer(for: target)
            guard !Task.isCancelled, readID == id else { return }
            snapshot = .init(value)
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, readID == id else { return }
            self.error = error.localizedDescription
        }
    }
}
