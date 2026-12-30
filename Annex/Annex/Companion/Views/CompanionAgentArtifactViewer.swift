import SwiftUI
import UniformTypeIdentifiers
import ClubhouseTransport

struct CompanionAgentArtifactViewer: View {
    let store: CompanionStore
    let scope: CompanionAgentArtifactScope
    @Environment(\.dismiss) private var dismiss
    @State private var items: [AnnexAgentArtifact.Summary]
    @State private var selection: CompanionAgentArtifactSelection
    @State private var loadID = UUID()
    @State private var snapshot: CompanionAgentArtifactSnapshot?
    @State private var failed = false
    @State private var ready = false
    @State private var fullScreen = false
    @State private var isZoomed = false
    @State private var zoomReset = 0
    @State private var remote = false
    @State private var link: URL?
    @State private var capture: UUID?
    @State private var sharing = false
    @State private var share: CompanionFileExport?
    @State private var save: CompanionFileExport?
    @State private var exportFailed = false
    @State private var commenting = false
    @State private var card: CommentCard?
    @State private var threads: [CompanionArtifactThread] = []
    @State private var threadsFailed = false

    private enum CommentCard: Equatable {
        /// The draft keeps the artifact version it was placed on, even if another version opens behind it.
        case compose(draft: UUID, artifactID: String, version: Int, anchor: CompanionArtifactAnchor)
        case thread(String)
        case threads
    }
    private var commentsSupported: Bool { !selection.deleted && store.agentArtifactCommentsSupported(for: scope.target) }
    private var isComposing: Bool { if case .compose = card { true } else { false } }

    init(store: CompanionStore, scope: CompanionAgentArtifactScope, items: [AnnexAgentArtifact.Summary], initial: AnnexAgentArtifact.Summary) {
        self.store = store
        self.scope = scope
        _items = State(initialValue: items)
        _selection = State(initialValue: CompanionAgentArtifactSelection(initial))
    }

    var body: some View {
        VStack(spacing: 0) {
            if !fullScreen {
                bar
                Divider()
                if let offer = selection.offer {
                    Button {
                        selection.select(offer)
                        reload()
                    } label: {
                        HStack {
                            Image(systemName: "arrow.up.circle.fill")
                            Text("New version available")
                            Spacer()
                            Text("Open v\(offer)").bold()
                        }
                        .font(.subheadline).padding(.horizontal).frame(minHeight: 44)
                        .background(.tint.opacity(0.09))
                    }
                    .accessibilityIdentifier("artifact-open-latest")
                }
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .bottomTrailing) {
            if fullScreen, card == nil {
                Button("Exit full screen", systemImage: "arrow.down.right.and.arrow.up.left") { fullScreen = false }
                    .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
                    .background(.regularMaterial, in: Circle()).padding(10)
                    .accessibilityIdentifier("artifact-exit-fullscreen")
            }
        }
        .overlay(alignment: .bottom) {
            if commentsSupported { commentOverlay.padding(.horizontal, 10).padding(.vertical, 8) }
        }
        .privacySensitive()
        .toolbar(.hidden, for: .navigationBar)
        .interactiveDismissDisabled(isZoomed)
        .task(id: loadID) { await load(loadID) }
        .task(id: selection.id) { await followThreads(selection.id) }
        .task {
            for await change in store.agentArtifactChanges(scope) {
                selection.receive(change)
                if selection.deleted { snapshot = nil; fullScreen = false; isZoomed = false; capture = nil; link = nil; commenting = false; card = nil }
                if change.action == .published || change.action == .deleted {
                    if let fresh = try? await store.agentArtifacts(scope) { items = AnnexAgentArtifact.Summary.refreshing(items, with: fresh) }
                } else {
                    items = AnnexAgentArtifact.Summary.applying(change, to: items)
                }
            }
        }
        .fileExporter(isPresented: $save.isPresent(), document: save.map { CompanionFileExportDocument(file: $0) },
                      contentType: save?.saveContentType ?? .png, defaultFilename: save?.filename) { result in
            if case .failure(let error) = result { exportFailed = CompanionFileExport.failureMessage(error) != nil }
        }
        .sheet(item: $share) { file in
            CompanionFileShareView(file: file) { error in share = nil; exportFailed = error != nil }
        }
        .alert("Couldn’t export the visible image", isPresented: $exportFailed) { Button("OK", role: .cancel) {} }
        .alert("Open outside Clubhouse?", isPresented: $link.isPresent(), presenting: link) { url in
            Button("Cancel", role: .cancel) {}
            Button("Open") { UIApplication.shared.open(url) }
        } message: { url in Text(url.absoluteString) }
    }

    private var bar: some View {
        HStack(spacing: 0) {
            Button { dismiss() } label: { Image(systemName: "chevron.backward").frame(width: 44, height: 44) }
                .accessibilityLabel("Back to artifacts")
            Menu {
                ForEach(items) { item in
                    Button {
                        if item.id != selection.id {
                            selection = CompanionAgentArtifactSelection(item)
                            card = nil
                            threads = []
                            threadsFailed = false
                            commenting = false
                            reload()
                        }
                    } label: {
                        let title = CompanionAgentArtifactSnapshot.title(item.title)
                        if item.id == selection.id { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(selection.title).font(.headline).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
                }.frame(minHeight: 44)
            }
            .accessibilityIdentifier("artifact-title")
            Spacer(minLength: 4)
            if remote {
                Image(systemName: "network.slash").foregroundStyle(.secondary)
                    .accessibilityLabel("Remote content blocked")
            }
            Menu {
                ForEach(selection.versions, id: \.self) { version in
                    Button {
                        selection.select(version)
                        reload()
                    } label: {
                        if selection.version == version { Label("v\(version)", systemImage: "checkmark") }
                        else { Text("v\(version)") }
                    }
                }
            } label: {
                Text("v\(selection.version)").font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 9).padding(.vertical, 5).background(.quaternary, in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityIdentifier("artifact-versions").disabled(selection.deleted)
            if commentsSupported { commentControls }
            Menu {
                Button("Reload", systemImage: "arrow.clockwise", action: reload)
                Button("Reset zoom", systemImage: "1.magnifyingglass") { zoomReset &+= 1 }
                Button("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullScreen = true; commenting = false }
                    .accessibilityIdentifier("artifact-fullscreen")
                Divider()
                Button("Share visible image", systemImage: "square.and.arrow.up") { sharing = true; capture = UUID() }
                    .disabled(!ready || capture != nil)
                Button("Save visible image", systemImage: "square.and.arrow.down") { sharing = false; capture = UUID() }
                    .disabled(!ready || capture != nil)
                if remote { Label("Remote content blocked", systemImage: "lock.shield") }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Artifact actions").accessibilityIdentifier("artifact-actions").disabled(selection.deleted)
        }
        .foregroundStyle(.primary).padding(.horizontal, 4)
        // With the comment buttons there, larger symbols would leave no room for the title.
        .dynamicTypeSize(...(commentsSupported ? DynamicTypeSize.xxLarge : .accessibility5))
    }

    @ViewBuilder private var content: some View {
        if selection.deleted {
            ContentUnavailableView("Artifact deleted", systemImage: "trash", description: Text("This artifact is no longer published."))
        } else if failed {
            ContentUnavailableView {
                Label("Couldn’t open artifact", systemImage: "doc.questionmark")
            } description: {
                Text("Check your connection or choose another version.")
            } actions: { Button("Try again", action: reload) }
        } else if let snapshot {
            let id = snapshot.manifest.artifactId
            let owner = loadID
            CompanionAgentArtifactSandboxView(snapshot: snapshot, worksheet: { operation in
                guard owner == loadID, !selection.deleted, id == selection.id else { throw AnnexTransportError.forbidden }
                return try await store.agentArtifactData(operation, scope: scope, id: id)
            }, capture: capture, captured: captured, zoomReset: zoomReset,
               commenting: commenting && commentsSupported, marksObservation: isComposing, observed: { if owner == loadID { compose(at: $0) } },
               changes: { store.agentArtifactChanges(scope) }, ready: { if loadID == owner { ready = true } },
               zoomed: { isZoomed = $0 }, external: { link = $0 }, remote: { remote = true },
               failed: { if owner == loadID { failed = true; ready = false; commenting = false; self.snapshot = nil; capture = nil } })
                .id(owner)
                // The card moves above its own keyboard; the page behind it shouldn't resize.
                .ignoresSafeArea(card == nil ? .container : .all, edges: .bottom)
        } else { ProgressView("Opening artifact…") }
    }

    @ViewBuilder private var commentControls: some View {
        Button {
            commenting.toggle()
            if commenting, !isComposing { card = nil }
        } label: {
            Image(systemName: commenting ? "plus.bubble.fill" : "plus.bubble")
                .foregroundStyle(commenting ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Add a comment")
        .accessibilityAddTraits(commenting ? .isSelected : [])
        .accessibilityIdentifier("artifact-comment-mode").disabled(!ready)
        Button {
            guard !isComposing else { return }
            commenting = false
            card = card == .threads ? nil : .threads
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "text.bubble")
                if !threads.isEmpty { Text("\(threads.count)").font(.caption.weight(.semibold)).monospacedDigit() }
            }
            .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(threads.isEmpty ? "Comments" : "Comments, \(threads.count)")
        .accessibilityIdentifier("artifact-threads-button").disabled(isComposing)
    }

    @ViewBuilder private var commentOverlay: some View {
        switch card {
        case .compose(let draft, let artifactID, let version, let anchor):
            CompanionArtifactCommentDraftCard(anchor: anchor, version: version,
                                              candidates: store.agentArtifactMentionCandidates(for: scope.target),
                                              dispatcherName: store.agentArtifactDispatcherName(for: scope.target)) { id, body in
                let thread = try await store.postAgentArtifactComment(
                    .create(id: id, artifactID: artifactID, version: version, anchor: anchor, body: body), scope: scope)
                guard selection.id == artifactID else { return }
                threads = CompanionArtifactThread.merging(thread, into: threads)
                commenting = false
                card = .thread(thread.id)
            } cancel: {
                commenting = false
                card = nil
            }
            .id(draft)
        case .thread(let id):
            if let thread = threads.first(where: { $0.id == id }) {
                CompanionArtifactThreadCard(thread: thread, dispatcherName: store.agentArtifactDispatcherName(for: scope.target),
                                            candidates: store.agentArtifactMentionCandidates(for: scope.target)) { id, body in
                    let updated = try await store.postAgentArtifactComment(
                        .reply(id: id, artifactID: thread.artifactID, threadID: thread.id, body: body), scope: scope)
                    if selection.id == thread.artifactID { threads = CompanionArtifactThread.merging(updated, into: threads) }
                } back: {
                    card = .threads
                } close: {
                    card = nil
                }
                .id(id)
            }
        case .threads:
            CompanionArtifactThreadsCard(threads: threads, failed: threadsFailed) { card = .thread($0) } retry: {
                Task { await loadThreads(selection.id) }
            } close: { card = nil }
        case nil:
            if commenting, ready {
                Text("Tap where you want to comment")
                    .font(.subheadline.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(.separator, lineWidth: 0.5) }
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("artifact-comment-hint")
            }
        }
    }

    /// Another tap moves the open draft instead of starting it over.
    private func compose(at anchor: CompanionArtifactAnchor) {
        guard commenting, commentsSupported else { return }
        if case .compose(let draft, let id, _, _) = card, id == selection.id {
            card = .compose(draft: draft, artifactID: id, version: selection.version, anchor: anchor)
        } else {
            card = .compose(draft: UUID(), artifactID: selection.id, version: selection.version, anchor: anchor)
        }
    }

    private func followThreads(_ id: String) async {
        guard commentsSupported else { return }
        let changes = store.agentArtifactCommentChanges(scope)
        await loadThreads(id)
        for await changed in changes where changed == id { await loadThreads(id) }
    }
    private func loadThreads(_ id: String) async {
        do {
            let loaded = try await store.agentArtifactThreads(scope, artifactID: id)
            guard selection.id == id, !Task.isCancelled else { return }
            threads = loaded
            threadsFailed = false
        } catch {
            if selection.id == id, !Task.isCancelled { threadsFailed = true }
        }
    }

    private func reload() {
        snapshot = nil
        failed = false
        ready = false
        isZoomed = false
        capture = nil
        link = nil
        remote = false
        loadID = UUID()
    }

    private func load(_ owner: UUID) async {
        guard !selection.deleted else { return }
        do {
            let result = try await store.agentArtifactSnapshot(scope, id: selection.id, version: selection.version,
                                                               expectedDigest: selection.digest)
            guard loadID == owner, !selection.deleted, !Task.isCancelled else { return }
            remote = result.declaresRemoteContent
            snapshot = result
        } catch {
            if owner == loadID, !Task.isCancelled { failed = true; commenting = false }
        }
    }

    private func captured(_ id: UUID, _ png: Data?) {
        guard id == capture else { return }
        capture = nil
        let name = "\(selection.title) v\(selection.version).png"
        guard let png, let file = try? CompanionFileExport(content: CompanionContent(kind: "image", name: name, bytes: png))
        else { exportFailed = true; return }
        if sharing { share = file } else { save = file }
    }
}
