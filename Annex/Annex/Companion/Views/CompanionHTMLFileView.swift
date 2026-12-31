import SwiftUI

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
    @State private var showingInfo = false
    @State private var sourceMode = false
    @State private var reason: String?
    @State private var retry = 0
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
            } else if let reason {
                Text(reason).foregroundStyle(.secondary).accessibilityIdentifier("companion-html-unavailable")
                Button {
                    self.reason = nil
                    updateZoom(CompanionHTMLZoom.minimumScale)
                    retry += 1
                } label: {
                    Text("Try isolated preview again").frame(minHeight: 44)
                }
                Button { sourceMode = true } label: {
                    Text("Show Source").frame(minHeight: 44)
                }
                Spacer(minLength: 0)
            } else if covered {
                Color.clear
            } else {
                let showsZoomPill = CompanionHTMLZoom.shouldShowResetPill(zoomScale)
                CompanionHTMLSandbox(
                    source: content.text ?? "",
                    stopped: {
                        reason = $0
                        updateZoom(CompanionHTMLZoom.minimumScale)
                    },
                    ownerID: owner ?? ownerID,
                    zoomResetToken: zoomResetToken,
                    onZoomScaleChange: { updateZoom(Double($0)) },
                    siblings: siblings.map { .init(source: $0, open: openLink) }
                )
                .id(retry)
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
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                updateZoom(CompanionHTMLZoom.minimumScale)
                reason = "Page stopped while the app left the foreground. Source remains available."
            }
        }
        .onDisappear { updateZoom(CompanionHTMLZoom.minimumScale) }
    }
}
