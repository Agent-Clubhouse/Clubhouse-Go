import SwiftUI
import ClubhouseTransport

/// "<name> would like to show you something", above the composer while an agent presents an artifact on its desktop
/// (Clubhouse Go #1606). Open shows that artifact; Open and Dismiss both clear it, here and on the desktop.
struct CompanionArtifactPresentationBar: View, Equatable {
    @Bindable var store: CompanionStore
    let target: CompanionTarget
    @State private var opened: CompanionArtifactPresentation?
    /// Presentations already opened or dismissed here. Open and Dismiss exclude each other, and each acts once.
    @State private var handled: Set<String> = []
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.store === rhs.store && lhs.target == rhs.target }

    var body: some View {
        // The sheet host stays mounted once the bar clears, which Open does at once.
        VStack(spacing: 0) {
            if let presentation = store.artifactPresentation(for: target) { row(presentation) }
        }
        .sheet(item: $opened) { presentation in
            CompanionPresentedArtifactSheet(store: store, presentation: presentation)
        }
        // Once a handled presentation has left the bar, the store keeps it gone, so forget it here. A restarted
        // desktop may reuse the id, and that new presentation must act.
        .onChange(of: store.artifactPresentation(for: target)?.id) { _, current in
            handled = Self.stillHandled(handled, showing: current)
        }
        .onChange(of: store.hostMetadata(for: target)?.controlEpoch) { _, _ in handled.removeAll() }
    }

    /// True for the first Open or Dismiss of this presentation only.
    private func handle(_ presentation: CompanionArtifactPresentation) -> Bool {
        handled.insert(presentation.id).inserted
    }

    /// Only the presentation still on the bar can need guarding against a second tap.
    static func stillHandled(_ handled: Set<String>, showing current: String?) -> Set<String> {
        guard let current else { return [] }
        return handled.contains(current) ? [current] : []
    }

    private func row(_ presentation: CompanionArtifactPresentation) -> some View {
        let prompt = store.artifactPresentationPrompt(presentation)
        let text = VStack(alignment: .leading, spacing: 2) {
            Text(prompt).font(.caption.weight(.semibold))
                .accessibilityIdentifier("companion-artifact-presentation-prompt")
            Text(presentation.title).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        let open = Button {
            guard handle(presentation) else { return }
            opened = presentation
            Task { await store.dismissArtifactPresentation(presentation) }
        } label: {
            Text("Open")
                .font(.subheadline.weight(.semibold))
                .fixedSize()
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Open \(presentation.title)")
        .accessibilityHint("Opens what the computer is showing. Opening clears this request here and on the computer.")
        .accessibilityIdentifier("companion-artifact-presentation-open")
        let dismiss = Button {
            guard handle(presentation) else { return }
            Task { await store.dismissArtifactPresentation(presentation) }
        } label: {
            Image(systemName: "xmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Dismiss")
        .accessibilityHint("Clears this request here and on the computer.")
        .accessibilityIdentifier("companion-artifact-presentation-dismiss")
        // At accessibility sizes the text takes the whole width and the controls sit below it, never cut off.
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    text
                    HStack(spacing: 8) { open; Spacer(minLength: 0); dismiss }
                }
            } else {
                HStack(spacing: 8) { Image(systemName: "square.stack.3d.up").font(.subheadline).foregroundStyle(.tint)
                    .accessibilityHidden(true); text; open; dismiss }
            }
        }
        .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 4)
        .companionFloatingSurface()
        .padding(.horizontal, 16).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-artifact-presentation")
    }
}

/// The presented artifact, read in its owner's scope, opened on the version presented.
struct CompanionPresentedArtifactSheet: View {
    let store: CompanionStore
    let presentation: CompanionArtifactPresentation
    @Environment(\.dismiss) private var dismiss

    private enum LoadState {
        case loading
        /// The desktop's reason when the artifact is gone; nil for a connection failure.
        case failed(String?)
        case ready(CompanionPresentedArtifact)
    }
    @State private var state = LoadState.loading
    @State private var attempt = UUID()

    var body: some View {
        NavigationStack {
            switch state {
            case .ready(let artifact):
                CompanionAgentArtifactViewer(store: store, scope: artifact.scope, items: artifact.items,
                                             initial: artifact.initial, version: artifact.version, backLabel: "Close")
            case .loading:
                ProgressView("Opening \(presentation.title)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .companionSheetChrome(kind: .readOnly, dismissIdentifier: "companion-artifact-presentation-close")
            case .failed(let reason):
                ContentUnavailableView {
                    Label("Couldn’t open \(presentation.title)", systemImage: "square.stack.3d.up")
                } description: {
                    Text(reason ?? "Check the connection to your computer and try again.")
                        .accessibilityIdentifier("companion-artifact-presentation-failure")
                } actions: {
                    Button("Try again") { state = .loading; attempt = UUID() }
                }
                .companionSheetChrome(kind: .readOnly, dismissIdentifier: "companion-artifact-presentation-close")
            }
        }
        .task(id: attempt) {
            do {
                let artifact = try await store.presentedArtifact(presentation)
                guard !Task.isCancelled else { return }
                state = .ready(artifact)
            } catch CompanionServiceError.unavailable(let reason) {
                if !Task.isCancelled { state = .failed(reason) }
            } catch {
                if !Task.isCancelled { state = .failed(nil) }
            }
        }
    }
}
