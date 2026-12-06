import SwiftUI

/// Shared by the chat presenter and hosted lifecycle proofs; reads retain no source after completion.
@MainActor enum CompanionHTMLThumbnailRequestPipeline {
    static func load(reference: CompanionContentReference, dark: Bool, scope: AnyHashable?,
                     state: Binding<CompanionHTMLThumbnailState>,
                     isCurrent: @MainActor () -> Bool,
                     read: @MainActor () async -> CompanionContent?,
                     didRead: @MainActor (CompanionContent) -> Void = { _ in },
                     render: @MainActor (String, String, Bool) async -> Data? = {
                         await CompanionHTMLThumbnail.render(path: $0, source: $1, dark: $2)
                     }) async -> Data? {
        // Scope changes publish task identity before any request acquires pending ownership.
        guard let scope, isCurrent(), state.wrappedValue.accepts(scope) else { return nil }
        let key = reference.id + ":" + String(dark)
        if let result = state.wrappedValue.cached(key) { return result.snapshot }
        guard let operation = state.wrappedValue.begin(key) else { return nil }
        defer { state.wrappedValue.abandon(operation) }
        let content = await read()
        guard !Task.isCancelled, isCurrent(), state.wrappedValue.owns(operation) else { return nil }
        var result = CompanionHTMLThumbnailState.Result(status: .failed)
        if let content {
            didRead(content)
            if let source = content.text {
                result.hash = CompanionHTMLThumbnail.key(path: reference.id, source: source, dark: dark)
                if (content.size ?? source.utf8.count) > CompanionHTMLThumbnail.maximumSourceBytes || source.utf8.count > CompanionHTMLThumbnail.maximumSourceBytes {
                    result.status = .overCap
                } else if content.truncated || content.tooLarge || !content.permitsScriptedHTML || !CompanionHTMLPreviewPolicy.isHTML(content) {
                    result.status = .rejected
                } else {
                    result.snapshot = await render(reference.id, source, dark)
                    result.status = result.snapshot == nil ? .failed : .rendered
                }
            }
        }
        guard !Task.isCancelled, isCurrent(), state.wrappedValue.owns(operation) else { return nil }
        // Timeout, admission pressure and failed reads are transient. Leave no ready record:
        // the existing task ends quietly, and a later visibility appearance can request again.
        // Over-cap and rejected sources remain cached to avoid fetching them repeatedly.
        guard result.status != .failed else { return nil }
        state.wrappedValue.finish(operation, result: result)
        return result.snapshot
    }
}

extension View {
    func companionHTMLThumbnailScope(_ scope: AnyHashable?, state: Binding<CompanionHTMLThumbnailState>) -> some View {
        onChange(of: scope, initial: true) { _, current in state.wrappedValue.activate(current) }
    }
}
