import SwiftUI

/// Lifecycle stays on the transcript, outside the composer. This modifier receives only
/// visible entries; hidden history remains unprepared. Cancellation retires the worker
/// and its source values when the transcript disappears or changes target.
struct CompanionStreamingTimelineRender: ViewModifier {
    let target: CompanionTarget
    let entries: [CompanionTimelineEntry]
    @Binding var snapshots: CompanionDeferredMarkdown.Presentation
    @State private var session: CompanionStreamRenderSession?
    @State private var latestInputs: [CompanionDeferredMarkdown.Input]?
    @State private var sequence: UInt64 = 0

    private var inputs: [CompanionDeferredMarkdown.Input] {
        var seen: Set<String> = []
        return entries.compactMap { entry in
            guard case .slice(let message, _) = entry,
                  message.isStreaming || snapshots.requestedIDs.contains(entry.rowID),
                  seen.insert(entry.rowID).inserted else { return nil }
            return .init(id: entry.rowID, message: message)
        }
    }

    func body(content: Content) -> some View {
        let inputs = inputs
        content
            .onChange(of: inputs.map(\.key), initial: true) { _, _ in
                sequence += 1; latestInputs = inputs
                session?.submit(inputs, sequence: sequence)
            }
            .task(id: target) {
                let local = CompanionStreamRenderSession()
                let updates = await local.updates()
                guard !Task.isCancelled else { await local.close(); return }
                session = local
                sequence += 1
                local.submit(latestInputs ?? inputs, sequence: sequence)
                for await update in updates {
                    guard !Task.isCancelled else { break }
                    snapshots = update
                }
                await local.close()
                if session === local { session = nil }
            }
    }
}
