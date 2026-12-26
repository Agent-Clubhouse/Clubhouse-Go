import SwiftUI
import notify

struct CompanionShareQueue: ViewModifier {
    let items: [CompanionShareItem]
    var storageFailed = false
    var initiallyPresented = false
    let retry: (UUID) -> Void
    let cancel: (UUID) -> Void
    @State private var presented = false
    @State private var removing: CompanionShareItem?

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            // The root TabView owns a UIKit navigation bar which can paint through safeAreaInset.
            // Reserve actual layout space, leaving the existing toolbar controls fully tappable.
            if !items.isEmpty || storageFailed {
                Button { presented = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: storageFailed ? "exclamationmark.triangle" : "tray.full")
                        Text(storageFailed ? "Check local shares" : "Pending shares").font(.subheadline.weight(.semibold))
                        if !items.isEmpty {
                            Text(items.count, format: .number).font(.footnote.bold()).monospacedDigit()
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.secondary.opacity(0.15), in: Capsule())
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.bold())
                    }
                    .padding(.horizontal, 16).frame(minHeight: 44).contentShape(Rectangle())
                    .background(.regularMaterial)
                }
                .buttonStyle(.plain).accessibilityIdentifier("share.pending")
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { presented = initiallyPresented }
        .sheet(isPresented: $presented) {
            NavigationStack {
                List {
                    if storageFailed {
                        Label(CompanionShareIssue.storage.localizedDescription, systemImage: "exclamationmark.triangle")
                    }
                    if items.contains(where: { $0.state == .queued }) {
                        Label("Queued locally — will send when connected", systemImage: "clock")
                            .font(.subheadline.weight(.medium))
                            .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                    }
                    ForEach(items) { item in
                        Section { row(item) }
                    }
                }
                .overlay {
                    if items.isEmpty && !storageFailed {
                        ContentUnavailableView("No pending shares", systemImage: "tray")
                    }
                }
                .navigationTitle("Pending shares").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { presented = false } }
                .confirmationDialog("Remove local copy?", isPresented: Binding(get: { removing != nil },
                    set: { if !$0 { removing = nil } }), presenting: removing) { item in
                    Button("Remove local copy", role: .destructive) { cancel(item.id) }
                } message: { _ in
                    Text("Delivery may already have happened. Removing this copy can’t undo a sent message.")
                }
            }
            .presentationDetents([.large]).presentationDragIndicator(.visible)
        }
    }

    private func row(_ item: CompanionShareItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("\(item.target.dispatcher) · \(item.target.computer)", systemImage: "desktopcomputer")
                .font(.headline)
            if !item.summary.isEmpty { Text(item.summary).lineLimit(3) }
            ForEach(item.attachments) { file in
                Label(file.filename, systemImage: file.isRaster ? "photo" : "doc")
                    .font(.subheadline).lineLimit(2).truncationMode(.middle)
            }
            switch item.state {
            case .sending: ProgressView("Sending…")
            case .queued: Text("Queued").font(.subheadline).foregroundStyle(Color.primary.opacity(0.72))
            case .failed(let issue):
                Label(issue.localizedDescription, systemImage: "exclamationmark.circle")
                    .font(.subheadline).foregroundStyle(Color.primary.opacity(0.72))
            }
            if item.state != .sending {
                HStack(spacing: 16) {
                    Button("Retry") { retry(item.id) }.buttonStyle(.bordered)
                    Button(item.requiresRemovalConfirmation ? "Remove" : "Cancel", role: .destructive) {
                        if item.requiresRemovalConfirmation { removing = item } else { cancel(item.id) }
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.regular)
            }
        }
        .padding(.vertical, 6)
    }
}

struct CompanionLiveShareQueue: ViewModifier {
    let runtime: CompanionRuntime
    @Environment(\.scenePhase) private var phase
    @State private var changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    @State private var items: [CompanionShareItem] = []
    @State private var storageFailed = false
    @State private var isActive = false
    @State private var disk: CompanionShareOutboxStore?
    @State private var retryTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .modifier(CompanionShareQueue(items: items, storageFailed: storageFailed, retry: { edit($0, cancel: false) },
                                          cancel: { edit($0, cancel: true) }))
            .onChange(of: runtime.store.shareCatalog) { changes.continuation.yield(()) }
            .onChange(of: runtime.preferences.lastDispatcherHostID) { changes.continuation.yield(()) }
            .onChange(of: runtime.restoredHostIDs) { changes.continuation.yield(()) }
            .onChange(of: phase, initial: true) { _, value in
                isActive = value == .active
                changes.continuation.yield(())
            }
            .task { await watch() }
    }

    private func edit(_ id: UUID, cancel: Bool) {
        guard let disk else { return }
        Task {
            do {
                if cancel { try await disk.remove(id) } else { try await disk.retry(id) }
                changes.continuation.yield(())
            } catch { storageFailed = true }
        }
    }

    /// Recover interrupted sends for display even before pairing restoration finishes. Only
    /// destinations present in both the live catalog and the restored set may perform network IO.
    static func drain(_ flusher: CompanionShareOutboxFlusher, ready: Set<CompanionShareTarget.Route>,
                      paired: Set<String>?, backoff: TimeInterval, display: ([CompanionShareItem]) -> Void) async throws -> TimeInterval? {
        let online = ready.filter { paired?.contains($0.hostID) == true }
        return try await flusher.flush(online: online, backoff: backoff) {
            if let snapshot = try? await flusher.store.snapshot() { display(snapshot.items) }
        }
    }

    /// A payload-free Darwin notification also handles iPad multitasking when the app stays active.
    /// It only requests a reread. The persisted index is authoritative, including after suspension.
    private func watch() async {
        let continuation = changes.continuation
        var token: Int32 = 0
        let registered = notify_register_dispatch(CompanionShareOutboxStore.notification, &token, .main) { _ in
            continuation.yield(())
        } == NOTIFY_STATUS_OK
        defer {
            if registered { notify_cancel(token) }
            retryTask?.cancel()
        }
        continuation.yield(())
        var delay: TimeInterval = 1
        for await _ in changes.stream {
            guard !Task.isCancelled else { break }
            retryTask?.cancel()
            do {
                let store = try disk ?? CompanionShareOutboxStore.sharedContainer()
                disk = store
                let catalog = runtime.store.shareCatalog
                if let paired = runtime.restoredHostIDs {
                    let targets = catalog.targets.map { value in
                        var copy = value
                        if !isActive { copy.online = false }
                        return copy
                    }
                    try await store.publish(targets, paired: paired, resolved: catalog.resolved,
                                            preferred: runtime.preferences.lastDispatcherHostID)
                }
                items = try await store.snapshot().items
                storageFailed = false
                guard isActive, !items.isEmpty else { continue }
                let delivery = CompanionLiveShareDelivery(service: runtime.service, registry: runtime.registry, store: runtime.store)
                let flusher = CompanionShareOutboxFlusher(store: store, delivery: delivery)
                let retry = try await Self.drain(flusher, ready: catalog.ready, paired: runtime.restoredHostIDs,
                                                 backoff: delay) { items = $0 }
                if let retry {
                    retryTask = Task {
                        // Recheck very long hints daily. The persisted deadline still gates transmission.
                        try? await Task.sleep(for: .seconds(min(retry, 86_400)))
                        if !Task.isCancelled { continuation.yield(()) }
                    }
                    delay = min(30, delay * 2)
                } else { delay = 1 }
            } catch {
                storageFailed = true
            }
        }
    }
}

#if DEBUG
/// Deterministic presentation fixture. It has no access to the real App Group or paired computers.
struct CompanionSharePreview: ViewModifier {
    private static let primary = CompanionShareTarget(id: .init(hostID: "studio", dispatcherAgentID: "dispatcher"),
                                                       computer: "Travel MacBook", dispatcher: "Dispatcher", online: false)
    private static let other = CompanionShareTarget(id: .init(hostID: "book", dispatcherAgentID: "dispatcher"),
                                                     computer: "Studio", dispatcher: "Dispatcher", online: true)
    private static let draft = CompanionShareDraft(text: "https://developer.apple.com/design/", files: [
        file("Workshop notes.jpg", "image/jpeg", 1_400_000), file("Design brief.pdf", "application/pdf", 384_000)
    ])
    private static func file(_ name: String, _ mime: String, _ size: Int) -> CompanionShareDraft.File {
        .init(attachment: try! .init(filename: name, mimeType: mime, bytes: size), source: URL(fileURLWithPath: "/dev/null"))
    }
    private static let arguments = ProcessInfo.processInfo.arguments
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var composer = arguments.contains("--share-composer") || arguments.contains("--share-confirmation")
    @State private var items: [CompanionShareItem] = [
        .init(idempotencyKey: UUID(), target: primary, createdAt: Date(), summary: "Review the workshop notes for Friday.",
              attachments: [draft.files[0].attachment]),
        .init(idempotencyKey: UUID(), target: other, createdAt: Date(), summary: "Check the revised brief.",
              attachments: [draft.files[1].attachment], state: .failed(.unsupported))
    ]

    func body(content: Content) -> some View {
        content
            .modifier(CompanionShareQueue(items: items, initiallyPresented: Self.arguments.contains("--share-queue"),
                retry: { id in
                    if let i = items.firstIndex(where: { $0.id == id }) { items[i].state = .queued }
                }, cancel: { id in items.removeAll { $0.id == id } }))
            .sheet(isPresented: $composer) {
                ShareComposerView(draft: Self.draft, directory: .init(targets: [Self.primary, Self.other],
                    lastUsed: Self.arguments.contains("--share-online") ? Self.other.id : Self.primary.id),
                    queued: Self.arguments.contains("--share-confirmation"),
                    submit: { target, note in
                        items.append(.init(idempotencyKey: UUID(), target: target, createdAt: Date(),
                                           summary: try Self.draft.message(note: note), attachments: Self.draft.files.map(\.attachment)))
                    }, cancel: { composer = false }, done: { composer = false })
                .presentationDetents(typeSize >= .xxLarge ? [.large] : [
                    .height(Self.arguments.contains("--share-confirmation") ? 346 : 544), .large
                ]).presentationDragIndicator(.visible)
            }
    }
}
#endif
