import ClubhouseTransport
import SwiftUI

/// Whether an open HTML page is running, resting or stopped as the app comes and goes.
struct CompanionHTMLPreviewLife: Equatable {
    /// A page that lasted this long after a recovery was healthy, so a later loss may recover again.
    static let healthyInterval = Duration.seconds(60)
    /// However slowly a page keeps crashing, it reloads by itself at most this often before the app is left and reopened.
    static let maximumRecoveries = 3
    /// Why the page stopped. Only the person clears it, by trying again.
    private(set) var reason: String?
    /// Identifies one page. A new value means a new web view, data store and origin.
    private(set) var mount = 0
    /// The app is in the background, where no page runs.
    private(set) var suspended = false
    private(set) var paused = false
    private var recoversWhenActive = false
    private var recoveries = 0
    private var lastRecovery: ContinuousClock.Instant?

    mutating func change(to phase: ScenePhase) {
        paused = phase != .active
        switch phase {
        case .background:
            suspended = true; recoversWhenActive = false
            recoveries = 0; lastRecovery = nil
        case .active:
            if suspended || recoversWhenActive { mount += 1 }
            suspended = false; recoversWhenActive = false
        default: break
        }
    }
    mutating func stop(_ reason: String) { self.reason = reason }
    /// WebKit ended the page's process. iOS does that to save memory, so reload once; a page that soon dies again stays stopped.
    mutating func processEnded(_ reason: String, now: ContinuousClock.Instant = .now) {
        // The background already takes the page away and brings a new one back.
        guard !suspended else { return }
        let settled = lastRecovery.map { $0.duration(to: now) >= Self.healthyInterval } ?? true
        guard settled, recoveries < Self.maximumRecoveries else { stop(reason); return }
        recoveries += 1; lastRecovery = now
        if paused { recoversWhenActive = true } else { mount += 1 }
    }
    mutating func retry() { reason = nil; mount += 1 }
}

/// Coming back to the app, its computers reconnect a moment after the page does.
@MainActor enum CompanionReconnectWait {
    nonisolated static let limit = Duration.seconds(20)
    /// Returns at `deadline` even if still disconnected, so the request then fails with its own message.
    static func wait(until deadline: ContinuousClock.Instant = .now.advanced(by: limit), connected: @MainActor () -> Bool) async throws {
        // Polled: cancellation and the deadline have no callback.
        while !connected(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
    }
}

extension CompanionHTMLSiblingSource {
    /// Holds a new page's file requests until its computer is connected, and repeats one that a reconnect cut off.
    /// One deadline covers the whole page, so its files never wait in turn for a computer that is really offline.
    @MainActor func afterReconnecting(until deadline: ContinuousClock.Instant = .now.advanced(by: CompanionReconnectWait.limit),
                                      connected: @escaping @MainActor () -> Bool) -> Self {
        func run<Value>(_ request: @MainActor () async throws -> Value) async throws -> Value {
            try await CompanionReconnectWait.wait(until: deadline, connected: connected)
            do { return try await request() } catch {
                // A refusal is an answer. Only a lost connection is worth asking again.
                guard !(error is CompanionHTMLSiblingError), !(error is CompanionLinkError), !Task.isCancelled,
                      !connected(), ContinuousClock.now < deadline else { throw error }
                try await CompanionReconnectWait.wait(until: deadline, connected: connected)
                return try await request()
            }
        }
        return .init(document: document, windows: windows,
                     resolve: { [resolve] href in try await run { try await resolve(href) } },
                     read: { [read] path, admit in try await run { try await read(path, admit) } })
    }
}

struct CompanionHTMLFileView: View {
    @Environment(\.scenePhase) private var scenePhase
    let content: CompanionContent
    var origin: String? = nil
    var onZoomScaleChange: ((Double) -> Void)? = nil
    var siblings: CompanionHTMLSiblingSource? = nil
    var owner: UUID? = nil
    /// Opens a tapped link's file, by its real desktop path.
    var openSibling: (String) -> Void = { _ in }
    /// Another HTML file is open on top. Only one page may run at a time, so this one starts again when it returns.
    var covered = false
    /// Whether the computer holding `siblings` can answer now.
    var connected: @MainActor @Sendable () -> Bool = { true }
    @State private var showingInfo = false
    @State private var sourceMode = false
    @State private var life = CompanionHTMLPreviewLife()
    @State private var ownerID = UUID()
    @State private var zoomScale = CompanionHTMLZoom.minimumScale
    @State private var zoomResetToken = 0
    @State private var linkProblem: String?

    private func updateZoom(_ scale: Double) {
        zoomScale = scale
        onZoomScaleChange?(scale)
    }

    private func openLink(_ link: Result<String, any Error>) {
        switch link {
        case .success(let path): openSibling(path)
        case .failure(let error as CompanionHTMLSiblingError):
            linkProblem = error == .refused ? "Only files in the same folder as this page can open from it." : "This page has loaded too many files."
        case .failure(let error): linkProblem = error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Picker("HTML view", selection: $sourceMode) { Text("Preview").tag(false); Text("Source").tag(true) }
                    .pickerStyle(.segmented).accessibilityIdentifier("companion-html-mode")
                Button { showingInfo = true } label: {
                    Image(systemName: "info.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("HTML preview information and actions")
                .accessibilityIdentifier("companion-html-info")
            }
            if sourceMode {
                CompanionSourceReader(source: content.text ?? "")
            } else if let reason = life.reason {
                Text(reason).foregroundStyle(.secondary).accessibilityIdentifier("companion-html-unavailable")
                Button {
                    life.retry()
                    updateZoom(CompanionHTMLZoom.minimumScale)
                } label: {
                    Text("Try isolated preview again").frame(minHeight: 44)
                }
                Button { sourceMode = true } label: {
                    Text("Show Source").frame(minHeight: 44)
                }
                Spacer(minLength: 0)
            } else if covered || life.suspended || scenePhase == .background {
                Color.clear
            } else {
                let showsZoomPill = CompanionHTMLZoom.shouldShowResetPill(zoomScale)
                CompanionHTMLSandbox(
                    source: content.text ?? "",
                    stopped: {
                        life.stop($0)
                        updateZoom(CompanionHTMLZoom.minimumScale)
                    },
                    ownerID: owner ?? ownerID,
                    zoomResetToken: zoomResetToken,
                    onZoomScaleChange: { updateZoom(Double($0)) },
                    siblings: siblings.map { .init(source: $0.afterReconnecting(connected: { [connected] in connected() }), open: openLink) },
                    terminated: {
                        life.processEnded($0)
                        updateZoom(CompanionHTMLZoom.minimumScale)
                    },
                    paused: life.paused || scenePhase != .active
                )
                .id(life.mount)
                .frame(maxHeight: .infinity)
                .overlay(alignment: .bottomTrailing) {
                    if showsZoomPill {
                        let label = CompanionHTMLZoom.formattedLabel(zoomScale)
                        Button {
                            zoomResetToken &+= 1
                        } label: {
                            Text(label)
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.regularMaterial, in: Capsule())
                                .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 0.5))
                                .padding(12)
                                .frame(minWidth: 44, minHeight: 44, alignment: .bottomTrailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Reset zoom, currently \(label)")
                        .accessibilityHint("Resets preview zoom to \(CompanionHTMLZoom.formattedLabel(CompanionHTMLZoom.minimumScale))")
                        .accessibilityIdentifier("companion-html-zoom-reset")
                        .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.15), value: showsZoomPill)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .sheet(isPresented: $showingInfo) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("\(content.typeLabel) • \(content.sizeLabel)")
                            .accessibilityIdentifier("companion-content-metadata")
                        if let origin {
                            Text(origin).accessibilityIdentifier("companion-content-origin")
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Remote content is blocked. Inline scripts and styles run in the preview sandbox.")
                                .font(.caption).foregroundStyle(.secondary)
                            if siblings != nil {
                                Text("Scripts, styles, images, media, and fonts in this file's folder load from your computer.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text("Remote loading is unavailable in this version. Open full view to load remote libraries, fonts, images or data outside the preview sandbox.")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("companion-html-remote-disabled")
                        }
                        if content.truncated { Text("Partial snapshot. Preview, Source and full view contain only the received text.").font(.caption).foregroundStyle(.secondary) }
                        Button(content.truncated ? "Copy partial source" : "Copy exact source", systemImage: "doc.on.doc") { UIPasteboard.general.string = content.text }
                            .accessibilityIdentifier("companion-html-copy")
                        CompanionHTMLFullViewButton(source: content.text ?? "", partial: content.truncated, willOpen: { sourceMode = true })
                    }.padding()
                }
                .navigationTitle("HTML preview")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingInfo = false }
                            .accessibilityIdentifier("companion-html-info-done")
                    }
                }
            }
            .presentationDetents([.large])
        }
        .alert("Couldn't open this link", isPresented: $linkProblem.isPresent()) {
            Button("OK", role: .cancel) { linkProblem = nil }
        } message: { Text(linkProblem ?? "") }
        .onChange(of: sourceMode) { _, isSource in
            if isSource { updateZoom(CompanionHTMLZoom.minimumScale) }
        }
        // A file can finish loading after the app has already left, so the first phase counts too.
        .onChange(of: scenePhase, initial: true) { _, phase in
            life.change(to: phase)
            if phase == .background { updateZoom(CompanionHTMLZoom.minimumScale) }
        }
        .onDisappear { updateZoom(CompanionHTMLZoom.minimumScale) }
    }
}
