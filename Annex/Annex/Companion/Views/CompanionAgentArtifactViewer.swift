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
            if fullScreen {
                Button("Exit full screen", systemImage: "arrow.down.right.and.arrow.up.left") { fullScreen = false }
                    .labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
                    .background(.regularMaterial, in: Circle()).padding(10)
                    .accessibilityIdentifier("artifact-exit-fullscreen")
            }
        }
        .privacySensitive()
        .toolbar(.hidden, for: .navigationBar)
        .interactiveDismissDisabled(isZoomed)
        .task(id: loadID) { await load(loadID) }
        .task {
            for await change in store.agentArtifactChanges(scope) {
                selection.receive(change)
                if selection.deleted { snapshot = nil; fullScreen = false; isZoomed = false; capture = nil; link = nil }
                if change.action == .published || change.action == .deleted {
                    if let fresh = try? await store.agentArtifacts(scope) { items = fresh }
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
                        if item.id != selection.id { selection = CompanionAgentArtifactSelection(item); reload() }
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
            Menu {
                Button("Reload", systemImage: "arrow.clockwise", action: reload)
                Button("Reset zoom", systemImage: "1.magnifyingglass") { zoomReset &+= 1 }
                Button("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullScreen = true }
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
               changes: { store.agentArtifactChanges(scope) }, ready: { if loadID == owner { ready = true } },
               zoomed: { isZoomed = $0 }, external: { link = $0 }, remote: { remote = true },
               failed: { if owner == loadID { failed = true; ready = false; self.snapshot = nil; capture = nil } })
                .id(owner)
                .ignoresSafeArea(.container, edges: .bottom)
        } else { ProgressView("Opening artifact…") }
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
            if owner == loadID, !Task.isCancelled { failed = true }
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
