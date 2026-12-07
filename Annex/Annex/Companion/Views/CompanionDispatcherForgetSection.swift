import SwiftUI
import ClubhouseTransport

/// While off, the settings route offers only this action, without inventing editable settings.
struct CompanionDispatcherForgetSection: View {
    @Bindable var store: CompanionStore
    let hostID: String
    let desktopName: String
    @State private var offered = false
    @State private var readError: String?

    private var connected: Bool { store.hosts.first { $0.id == hostID }?.connection.canOperate == true }
    private var prompt: CompanionDispatcherResetPrompt? {
        store.dispatcherResetPrompt.flatMap { $0.hostID == hostID && $0.reset == .forgetEverything ? $0 : nil }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("The Dispatcher is turned off on \(desktopName).")
                .foregroundStyle(.secondary).accessibilityIdentifier("dispatcher-off-status")
            if offered {
                Button(role: .destructive) {
                    CompanionUIActions.record(.forgetDispatcherMemory, on: .dispatcherSettings)
                    Task { await store.askDispatcherReset(.forgetEverything, hostID: hostID) }
                } label: {
                    Text("Forget everything").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .disabled(!connected || store.dispatcherResetting.contains(hostID))
                .accessibilityIdentifier("dispatcher-forget-everything")
            }
            if let notice = store.dispatcherResetNotices[hostID] ?? readError {
                Text(notice).accessibilityIdentifier("dispatcher-reset-notice")
            }
        }
        .task(id: connected) {
            offered = false; readError = nil
            guard connected else { readError = "Reconnect to your desktop to read its Dispatcher settings."; return }
            do {
                _ = try await store.loadDispatcherSettings(hostID: hostID)
            } catch CompanionDispatcherSettingsError.off(let state) {
                guard !Task.isCancelled else { return }
                offered = state.map { !$0.isEmpty } ?? false
            } catch {
                guard !Task.isCancelled else { return }
                readError = error.localizedDescription
            }
        }
        .onDisappear {
            if prompt != nil { store.cancelDispatcherReset() }
        }
        .alert(prompt?.title ?? "", isPresented: Binding(get: { prompt != nil }, set: { if !$0 { store.cancelDispatcherReset() } }), presenting: prompt) { prompt in
            Button("Forget everything", role: .destructive) {
                CompanionUIActions.record(.confirm, on: .dispatcherSettings)
                if let claim = store.claimDispatcherReset(prompt) {
                    Task { await store.confirmDispatcherReset(claim: claim) }
                }
            }
            Button("Cancel", role: .cancel) {
                CompanionUIActions.record(.cancel, on: .dispatcherSettings)
                store.cancelDispatcherReset()
            }
        } message: { prompt in Text(prompt.message) }
    }
}
