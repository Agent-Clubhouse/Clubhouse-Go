import SwiftUI

/// Lifecycle stays on the transcript, outside the composer. This modifier receives only
/// visible entries; hidden history remains unprepared. Cancellation retires the worker
/// and its source values when the transcript disappears or changes target.
struct CompanionStreamingTimelineRender: ViewModifier {
    let store: CompanionStore
    let scope: CompanionStreamRenderIntent.Scope
    let renderIntent: CompanionStreamRenderIntent
    let inputs: [CompanionDeferredMarkdown.Input]
    @Binding var snapshots: CompanionDeferredMarkdown.ScopedPresentation
    @State private var session: CompanionStreamRenderSession?
    @State private var latestInputs: [CompanionDeferredMarkdown.Input]?
    @State private var latestScope: CompanionStreamRenderIntent.Scope?
    @State private var lastSubmittedKey: RequestKey?
    @State private var sequence: UInt64 = 0

    private struct RequestKey: Equatable {
        var scope: CompanionStreamRenderIntent.Scope
        var inputs: [CompanionDeferredMarkdown.Input.Key]
    }

    private func submit(_ nextInputs: [CompanionDeferredMarkdown.Input]) {
        let key = RequestKey(scope: scope, inputs: nextInputs.map(\.key))
        guard key != lastSubmittedKey else { return }
        lastSubmittedKey = key
        sequence += 1
        latestInputs = nextInputs
        latestScope = scope
        session?.submit(nextInputs, sequence: sequence)
    }

    func body(content: Content) -> some View {
        content
            .background {
                CompanionStreamingDeltaFeeder(store: store, scope: scope, renderIntent: renderIntent) { liveInputs in
                    submit(liveInputs)
                }
            }
            .onChange(of: RequestKey(scope: scope, inputs: inputs.map(\.key)), initial: true) { _, _ in
                submit(inputs)
            }
            .task(id: scope) {
                let local = CompanionStreamRenderSession()
                let updates = await local.updates()
                guard !Task.isCancelled else { await local.close(); return }
                session = local
                sequence += 1
                local.submit(latestScope == scope ? latestInputs ?? inputs : inputs, sequence: sequence)
                for await update in updates {
                    guard !Task.isCancelled else { break }
                    snapshots = .init(scope: scope, value: update)
                    #if DEBUG
                    CompanionConversationBuildProbe.recordRenderReceipt?(scope.target, update.snapshots.mapValues(\.key))
                    #endif
                }
                await local.close()
                if session === local { session = nil }
            }
    }
}

/// Observes `liveConversationRevision` in isolation from `CompanionConversationTranscript.body` so
/// in-place streaming text deltas feed the off-main markdown worker directly without running a
/// redundant pre-receipt transcript pass (Refs #1252).
private struct CompanionStreamingDeltaFeeder: View {
    let store: CompanionStore
    let scope: CompanionStreamRenderIntent.Scope
    let renderIntent: CompanionStreamRenderIntent
    let onInputs: ([CompanionDeferredMarkdown.Input]) -> Void

    var body: some View {
        let revision = store.liveConversationRevision(for: scope.target)
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: revision) { _, _ in
                let tracked = renderIntent.trackedRowIDs()
                guard !tracked.isEmpty else { return }
                let conversation = store.conversation(for: scope.target)
                guard conversation.sessionID == scope.sessionID else { return }
                var next: [CompanionDeferredMarkdown.Input] = []
                next.reserveCapacity(tracked.count)
                for rowID in tracked {
                    let messageID = rowID.hasPrefix("message:") ? String(rowID.dropFirst("message:".count)) : rowID
                    if let message = conversation.lastMessage(withID: messageID) {
                        next.append(.init(id: rowID, message: message))
                    }
                }
                if !next.isEmpty { onInputs(next) }
            }
    }
}
