import SwiftUI
import os

/// Shared by the chat presenter and hosted lifecycle proofs; reads retain no source after completion.
@MainActor enum CompanionHTMLThumbnailRequestPipeline {
    static func load(reference: CompanionContentReference, dark: Bool, scope: AnyHashable?,
                     revision: Int,
                     state: Binding<CompanionHTMLThumbnailState>,
                     isCurrent: @MainActor () -> Bool,
                     read: @MainActor () async -> CompanionContent?,
                     didRead: @MainActor (CompanionContent) -> Void = { _ in },
                     render: @MainActor (String, String, Bool) async -> Data? = {
                         await CompanionHTMLThumbnail.render(path: $0, source: $1, dark: $2)
                     }) async -> Data? {
        // An old body can start its task after activation, before SwiftUI replaces that task.
        // Only the revision captured alongside its task identity may acquire pending ownership.
        guard !Task.isCancelled, let scope, isCurrent(), state.wrappedValue.accepts(scope),
              revision == state.wrappedValue.revision else { return nil }
        let key = reference.id + ":" + String(dark)
        if let result = state.wrappedValue.cached(key) { return result.snapshot }
        guard let operation = state.wrappedValue.begin(key) else { return nil }
        return await withTaskCancellationHandler {
            defer { state.wrappedValue.abandon(operation) }
            guard !Task.isCancelled else { return nil }
            let content = await read()
            guard !Task.isCancelled, isCurrent(), state.wrappedValue.owns(operation) else { return nil }
            var result = CompanionHTMLThumbnailState.Result(status: .failed)
            if let content {
                didRead(content)
                if let source = content.text {
                    result.hash = CompanionHTMLThumbnail.key(path: reference.id, source: source, dark: dark)
                }
                // Metadata refusals are permanent even when the bounded reader returns no source.
                if (content.size ?? 0) > CompanionHTMLThumbnail.maximumSourceBytes ||
                    (content.text?.utf8.count ?? 0) > CompanionHTMLThumbnail.maximumSourceBytes {
                    result.status = .overCap
                } else if content.truncated || content.tooLarge || !content.permitsScriptedHTML || !CompanionHTMLPreviewPolicy.isHTML(content) {
                    result.status = .rejected
                } else if let source = content.text {
                    result.snapshot = await render(reference.id, source, dark)
                    result.status = result.snapshot == nil ? .failed : .rendered
                }
            }
            guard !Task.isCancelled, isCurrent(), state.wrappedValue.owns(operation) else { return nil }
            // Timeout, admission pressure and failed reads are transient. Leave no ready record:
            // the existing task ends quietly, and a later visibility appearance can request again.
            // Over-cap and rejected sources remain cached to avoid fetching them repeatedly.
            guard result.status != .failed else { return nil }
            state.wrappedValue.finish(operation, result: result)
            return result.snapshot
        } onCancel: { operation.cancelled.withLock { $0 = true } }
    }
}

extension View {
    func companionHTMLThumbnailScope(_ scope: AnyHashable?, state: Binding<CompanionHTMLThumbnailState>) -> some View {
        onChange(of: scope, initial: true) { _, current in state.wrappedValue.activate(current) }
    }
}
