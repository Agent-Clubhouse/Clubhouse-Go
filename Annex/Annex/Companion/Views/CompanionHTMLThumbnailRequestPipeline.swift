import SwiftUI

/// Shared by the chat presenter and hosted lifecycle proofs; reads retain no source after completion.
@MainActor enum CompanionHTMLThumbnailRequestPipeline {
    /// A render that times out or is refused admission records nothing, and the visible card's task then ends, so the
    /// card stayed plain until it scrolled away and back. Renders are serialized, so on a slow device it is the later
    /// visible cards that run out of budget (#1051). Retry the render a few times, a pause apart, with the source this
    /// request already read. A read failure or a refusal is not retried. Cancelling the task (scrolling away) ends the
    /// retries during a pause, and the lease stays with this request throughout, so nothing else re-reads the source.
    static let transientRenderRetries = 2
    static let transientRenderRetryDelay: Duration = .seconds(1)
    static func load(reference: CompanionContentReference, dark: Bool, scope: AnyHashable?,
                     state: Binding<CompanionHTMLThumbnailState>,
                     revision: Int? = nil,
                     keyRevision: CompanionHTMLThumbnailState.KeyRevision? = nil,
                     renderRetries: Int = transientRenderRetries,
                     renderRetryDelay: Duration = transientRenderRetryDelay,
                     isCurrent: @MainActor () -> Bool,
                     read: @MainActor () async -> CompanionContent?,
                     didRead: @MainActor (CompanionContent) -> Void = { _ in },
                     render: @MainActor (String, String, Bool) async -> Data? = {
                         await CompanionHTMLThumbnail.render(path: $0, source: $1, dark: $2)
                     }) async -> Data? {
        let key = reference.id + ":" + String(dark)
        func revisionMatches() -> Bool {
            if let keyRevision {
                return keyRevision == state.wrappedValue.keyRevision(for: key)
            }
            return revision.map { $0 == state.wrappedValue.revision } ?? true
        }
        // Scope changes publish task identity before any request acquires pending ownership.
        // A request built for an earlier revision is already superseded by a replacement task: it must
        // not take the lease, or its cancellation would strand the replacement (first scope activation).
        guard let scope, isCurrent(), state.wrappedValue.accepts(scope),
              revisionMatches() else { return nil }
        if let result = state.wrappedValue.cached(key) { return result.snapshot }
        var lease = state.wrappedValue.begin(key)
        // A superseded task can still hold this key's lease while its cancelled read unwinds. Returning nil
        // here would strand the visible card: once that lease is abandoned nothing requests it again.
        // Wait, bounded, for the lease to resolve, then reuse its result or take the lease.
        // Polled on ContinuousClock: a released lease has no callback.
        let waitStarted = ContinuousClock.now
        while lease == nil {
            guard waitStarted.duration(to: .now) < .seconds(20) else { return nil }
            try? await Task.sleep(for: .milliseconds(50))
            // invalidate() can release every lease and bump the revision before SwiftUI cancels this task.
            guard !Task.isCancelled, isCurrent(), state.wrappedValue.accepts(scope),
                  revisionMatches() else { return nil }
            if let result = state.wrappedValue.cached(key) { return result.snapshot }
            lease = state.wrappedValue.begin(key)
        }
        guard let operation = lease else { return nil }
        defer { state.wrappedValue.abandon(operation) }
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
                // Only the render is retried, with the source already read: read failures and refusals cost one read.
                var retries = 0
                while result.snapshot == nil, retries < renderRetries {
                    do { try await Task.sleep(for: renderRetryDelay) } catch { return nil }
                    guard isCurrent(), state.wrappedValue.owns(operation) else { return nil }
                    retries += 1
                    result.snapshot = await render(reference.id, source, dark)
                }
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
    }
}

extension View {
    func companionHTMLThumbnailScope(_ scope: AnyHashable?, state: Binding<CompanionHTMLThumbnailState>) -> some View {
        onChange(of: scope, initial: true) { _, current in state.wrappedValue.activate(current) }
    }
}
