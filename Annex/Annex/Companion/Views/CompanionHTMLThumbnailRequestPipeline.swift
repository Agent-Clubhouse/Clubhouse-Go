import SwiftUI

/// Shared by the chat presenter and hosted lifecycle proofs; reads retain no source after completion.
@MainActor enum CompanionHTMLThumbnailRequestPipeline {
    static func load(reference: CompanionContentReference, dark: Bool, scope: AnyHashable?,
                     state: Binding<CompanionHTMLThumbnailState>,
                     revision: Int? = nil,
                     keyRevision: CompanionHTMLThumbnailState.KeyRevision? = nil,
                     isCurrent: @MainActor () -> Bool,
                     read: @MainActor () async -> CompanionContent?,
                     didRead: @MainActor (CompanionContent) -> Void = { _ in },
                     siblings: CompanionHTMLSiblingSource? = nil,
                     readStylesheets: @MainActor ([String]) -> Void = { _ in },
                     render: @MainActor (String, String, Bool, CompanionHTMLStylesheets) async -> Data? = {
                         await CompanionHTMLThumbnail.render(path: $0, source: $1, dark: $2, stylesheets: $3)
                     },
                     renderAttempts: Int = 3,
                     retryDelay: Duration = .milliseconds(500),
                     retryWindow: Duration = .seconds(20),
                     foregroundEpoch: @MainActor () -> Int? = { CompanionHTMLThumbnail.idleForegroundEpoch },
                     appEpoch: @MainActor () -> Int? = { CompanionHTMLThumbnail.visibleAppEpoch }
    ) async -> Data? {
        let key = reference.id + ":" + String(dark)
        func revisionMatches() -> Bool {
            if let keyRevision {
                return keyRevision == state.wrappedValue.keyRevision(for: key)
            }
            return revision.map { $0 == state.wrappedValue.revision } ?? true
        }
        guard let scope else { return nil }
        func attempt(visible: Int) async -> Data? {
            // Scope changes publish task identity before any request acquires pending ownership.
            // A request built for an earlier revision is already superseded by a replacement task: it must
            // not take the lease, or its cancellation would strand the replacement (first scope activation).
            guard isCurrent(), state.wrappedValue.accepts(scope),
                  revisionMatches() else { return nil }
            if let result = state.wrappedValue.cached(key) { return result.snapshot }
            var lease = state.wrappedValue.begin(key)
            // A superseded task can still hold this key's lease while its cancelled read unwinds. Returning nil
            // here would strand the visible card: once that lease is abandoned nothing requests it again.
            // Wait, bounded, for the lease to resolve, then reuse its result or take the lease.
            // Polled on ContinuousClock: a released lease has no callback.
            let waitStarted = ContinuousClock.now
            while lease == nil {
                // Covers a holder's wait to reconnect, its retry window and one last queued, cold render.
                guard waitStarted.duration(to: .now) < .seconds(70) else { return nil }
                try? await Task.sleep(for: .milliseconds(50))
                // invalidate() can release every lease and bump the revision before SwiftUI cancels this task.
                guard !Task.isCancelled, isCurrent(), state.wrappedValue.accepts(scope),
                      revisionMatches(), appEpoch() == visible else { return nil }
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
                    let metadata = CompanionHTMLThumbnailMetadata(source)
                    var stylesheets = CompanionHTMLStylesheets()
                    if let siblings, !metadata.localStylesheets.isEmpty {
                        readStylesheets(metadata.localStylesheets)
                        stylesheets = await CompanionHTMLStylesheets.load(metadata.localStylesheets, from: siblings)
                        guard !Task.isCancelled, isCurrent(), state.wrappedValue.owns(operation) else { return nil }
                        result.hash = CompanionHTMLThumbnail.key(path: reference.id, source: source, dark: dark, stylesheets: stylesheets)
                    }
                    if metadata.needsFallback(loadedStylesheets: stylesheets.assets.count) {
                        result.snapshot = CompanionHTMLFallbackCard.snapshot(metadata, name: reference.displayPath.title, dark: dark)
                    } else {
                        // A visible chip's task is not re-run after a timeout, so retry here, a bounded number of
                        // times. Losing the task, the scope, the lease or foreground idleness ends it (#1303).
                        let epoch = foregroundEpoch()
                        func mayRetry() -> Bool {
                            !Task.isCancelled && isCurrent() && state.wrappedValue.owns(operation) &&
                                epoch != nil && foregroundEpoch() == epoch && appEpoch() == visible
                        }
                        let renderStarted = ContinuousClock.now
                        var attempts = 1
                        result.snapshot = await render(reference.id, source, dark, stylesheets)
                        while result.snapshot == nil, attempts < renderAttempts,
                              renderStarted.duration(to: .now) < retryWindow, mayRetry() {
                            do { try await Task.sleep(for: retryDelay) } catch { break }
                            guard mayRetry() else { break }
                            attempts += 1
                            result.snapshot = await render(reference.id, source, dark, stylesheets)
                        }
                    }
                    // Show what there is, but leave no ready record, so the card's next appearance asks for the missing styles again.
                    if stylesheets.isIncomplete {
                        return !Task.isCancelled && isCurrent() && state.wrappedValue.owns(operation) ? result.snapshot : nil
                    }
                    result.status = result.snapshot == nil ? .failed : .rendered
                }
            }
            guard !Task.isCancelled, isCurrent(), state.wrappedValue.owns(operation) else { return nil }
            // Timeout, admission pressure and failed reads are transient. Leave no ready record:
            // once any render retries are spent the task ends quietly, and a later appearance can request again.
            // Over-cap and rejected sources remain cached to avoid fetching them repeatedly.
            guard result.status != .failed else { return nil }
            state.wrappedValue.finish(operation, result: result)
            return result.snapshot
        }
        // A visible card's task is not re-run when the app comes back, so whatever the background cut short is asked for
        // again here. Each repeat needs another trip to the background, and the lease is free while the app is away.
        while true {
            while appEpoch() == nil {
                guard !Task.isCancelled, isCurrent(), state.wrappedValue.accepts(scope), revisionMatches() else { return nil }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return nil }
            }
            guard let visible = appEpoch() else { continue }
            let snapshot = await attempt(visible: visible)
            guard appEpoch() != visible, !Task.isCancelled, isCurrent(), state.wrappedValue.accepts(scope),
                  revisionMatches(), state.wrappedValue.cached(key) == nil else { return snapshot }
        }
    }
}

extension View {
    func companionHTMLThumbnailScope(_ scope: AnyHashable?, state: Binding<CompanionHTMLThumbnailState>) -> some View {
        onChange(of: scope, initial: true) { _, current in state.wrappedValue.activate(current) }
    }
}
