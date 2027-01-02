import SwiftUI
import ClubhouseTransport

/// Presents the artifacts sheet outside an enclosing NavigationStack whose root contains a GeometryReader.
/// Bridged instances carry a stable identity so hosted rebuilds do not defeat `CompanionConversationView`'s `.equatable()`.
struct CompanionOpenArtifactsAction: Equatable {
    private let handler: @MainActor (CompanionTarget) -> Void
    private let identity: CompanionActionIdentity

    init(identity: UUID? = nil, _ handler: @escaping @MainActor (CompanionTarget) -> Void) {
        self.handler = handler
        self.identity = identity.map(CompanionActionIdentity.bridged) ?? .instance(UUID())
    }

    @MainActor func callAsFunction(_ target: CompanionTarget) { handler(target) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }
}

private struct CompanionOpenArtifactsActionKey: EnvironmentKey {
    static let defaultValue: CompanionOpenArtifactsAction? = nil
}

extension EnvironmentValues {
    var companionOpenArtifacts: CompanionOpenArtifactsAction? {
        get { self[CompanionOpenArtifactsActionKey.self] }
        set { self[CompanionOpenArtifactsActionKey.self] = newValue }
    }
}

/// Supply close at the root of a sheet or inspector. Pushed lists use the stack's Back button.
struct CompanionAgentArtifactListView: View {
    let store: CompanionStore
    let target: CompanionTarget
    var close: (() -> Void)? = nil

    private enum LoadState {
        case loading, unavailable, retry
        case ready(CompanionAgentArtifactScope, [AnnexAgentArtifact.Summary])
    }
    @State private var state = LoadState.loading
    @State private var attempt = UUID()

    var body: some View {
        Group {
            switch state {
            case .loading:
                ProgressView("Loading artifacts…")
            case .unavailable:
                ContentUnavailableView {
                    Label("Artifacts unavailable", systemImage: "desktopcomputer")
                } description: {
                    Text("Connect to a computer that supports agent artifacts.")
                } actions: { retry }
            case .retry:
                ContentUnavailableView {
                    Label("Couldn’t load artifacts", systemImage: "arrow.clockwise")
                } description: {
                    Text("Check the connection to your computer and try again.")
                } actions: { retry }
            case .ready(let scope, let items):
                if items.isEmpty {
                    ContentUnavailableView {
                        Label("No artifacts yet", systemImage: "square.stack.3d.up")
                    } description: {
                        Text("New work from this agent will appear here.")
                    } actions: { retry }
                } else {
                    List {
                        Section {
                            ForEach(items) { item in
                                NavigationLink {
                                    CompanionAgentArtifactViewer(store: store, scope: scope, items: items, initial: item)
                                } label: { row(item) }
                                .accessibilityIdentifier("artifact-row-\(item.id)")
                            }
                        } header: {
                            if let name = store.agent(for: target)?.name, !name.isEmpty, UUID(uuidString: name) == nil {
                                Text("Published by \(name)")
                            } else { Text("Published artifacts") }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable { attempt = UUID() }
                }
            }
        }
        .navigationTitle("Artifacts")
        .toolbar {
            if let close {
                ToolbarItem(placement: .topBarLeading) {
                    // Keep SwiftUI's sizing when iOS 26 substitutes compact native bar buttons.
                    HStack(spacing: 0) {
                        Button(role: .close, action: close) {
                            Image(systemName: "xmark")
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.extraLarge)
                        .buttonSizing(.flexible)
                        .frame(minWidth: 48, minHeight: 48)
                        .contentShape(Rectangle())
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("artifact-list-close")
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .task(id: attempt) {
            guard let scope = store.agentArtifactScope(for: target) else { state = .unavailable; return }
            let changes = store.agentArtifactChanges(scope)
            await load(scope)
            for await change in changes {
                switch change.action {
                case .published, .deleted: await load(scope, background: true)
                case .comments: break
                case .data, .cleared:
                    if case .ready(let scope, let items) = state { state = .ready(scope, AnnexAgentArtifact.Summary.applying(change, to: items)) }
                }
            }
        }
    }

    private var retry: some View {
        Button("Try again") { state = .loading; attempt = UUID() }
    }

    /// The first load of each task run, including pull-to-refresh, surfaces failure as retry (or unavailable if
    /// the artifact scope is gone). A `background` reload from the changes loop keeps a ready list only while
    /// `scope` is still the target's live scope; a disconnected (`nil`) scope shows unavailable, and a newer live
    /// scope clears the stale list and reloads on the new scope.
    private func load(_ scope: CompanionAgentArtifactScope, background: Bool = false) async {
        do {
            let rows = try await store.agentArtifacts(scope)
            guard !Task.isCancelled else { return }
            if case .ready(let shown, let items) = state, shown == scope {
                state = .ready(scope, AnnexAgentArtifact.Summary.refreshing(items, with: rows))
            } else {
                state = .ready(scope, rows)
            }
        } catch {
            guard !Task.isCancelled else { return }
            let liveScope = store.agentArtifactScope(for: target)
            if background, case .ready(let shown, _) = state, shown == scope, liveScope == scope { return }
            if liveScope == nil {
                state = .unavailable
            } else if background, liveScope != scope {
                state = .loading
                attempt = UUID()
            } else {
                state = .retry
            }
        }
    }

    private func row(_ item: AnnexAgentArtifact.Summary) -> some View {
        let count = item.latest.fileCount
        let size = ByteCountFormatter.string(fromByteCount: Int64(item.latest.bytes), countStyle: .file)
        return HStack(spacing: 14) {
            Image(systemName: count == 1 ? "doc.richtext" : "square.stack.3d.up")
                .font(.title2.weight(.medium)).foregroundStyle(.tint)
                .frame(width: 48, height: 48)
                .background(.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(CompanionAgentArtifactSnapshot.title(item.title)).font(.headline)
                Text("v\(item.latestVersion)  ·  \(count == 1 ? "1 file" : "\(count) files")  ·  \(size)")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 10)
    }
}
