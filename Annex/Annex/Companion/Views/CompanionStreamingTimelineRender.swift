import SwiftUI

/// Lifecycle stays on the transcript, outside the composer. This modifier receives only
/// visible entries; hidden history remains unprepared. Cancellation retires the worker
/// and its source values when the transcript disappears or changes target.
struct CompanionStreamingTimelineRender: ViewModifier {
    let scope: CompanionStreamRenderIntent.Scope
    let inputs: [CompanionDeferredMarkdown.Input]
    @Binding var snapshots: CompanionDeferredMarkdown.ScopedPresentation
    @State private var session: CompanionStreamRenderSession?
    @State private var latestInputs: [CompanionDeferredMarkdown.Input]?
    @State private var latestScope: CompanionStreamRenderIntent.Scope?
    @State private var sequence: UInt64 = 0

    private struct RequestKey: Equatable {
        var scope: CompanionStreamRenderIntent.Scope
        var inputs: [CompanionDeferredMarkdown.Input.Key]
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: RequestKey(scope: scope, inputs: inputs.map(\.key)), initial: true) { _, _ in
                sequence += 1; latestInputs = inputs; latestScope = scope
                session?.submit(inputs, sequence: sequence)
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
