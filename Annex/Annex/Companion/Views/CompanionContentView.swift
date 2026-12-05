import SwiftUI
import AVKit
import ImageIO
import PDFKit
import WebKit

/// Opens desktop previews for a conversation or archived session.
struct CompanionContentPresenter {
    var richContentAvailable: Bool
    /// The displayed conversation's own snapshot hints, including negotiated any-path support.
    var contentRoots = CompanionContentRoots()
    var open: @MainActor (CompanionContentReference) -> Void
    var fileStats = Set<String>()
    var statScope: CompanionFileStatScope?
    var requestStats: @MainActor ([String]) async -> Void = { _ in }
    var details: [String: CompanionContentChipDetails] = [:]
    var loadDetails: @MainActor (CompanionContentReference) async -> Void = { _ in }
    /// The bytes for an image in a user message, for its inline thumbnail.
    var loadHTMLThumbnail: @MainActor (CompanionContentReference, Bool) async -> Data? = { _, _ in nil }
    var htmlReady = Set<String>()
    var htmlRevision = 0
    var computerName: String = "Desktop"
    var loadImage: @MainActor (CompanionMessageImage) async -> Data? = { $0.local?.data }
}

private struct CompanionContentPresenterKey: EnvironmentKey {
    static let defaultValue: CompanionContentPresenter? = nil
}

extension EnvironmentValues {
    var companionContentPresenter: CompanionContentPresenter? {
        get { self[CompanionContentPresenterKey.self] }
        set { self[CompanionContentPresenterKey.self] = newValue }
    }
}

extension View {
    /// Presents previews from here, once, rather than from timeline rows. Streaming updates re-create
    /// and fold rows, and a sheet owned by a row closed or got stuck with it (#134).
    func companionContentPreviews(store: CompanionStore, target: CompanionTarget, contentRoots: CompanionContentRoots? = nil, sessionID: String? = nil) -> some View {
        modifier(CompanionContentPreviews(store: store, target: target, archiveRoots: contentRoots, archiveSessionID: sessionID))
    }
}

private struct CompanionContentPreviews: ViewModifier {
    let store: CompanionStore
    let target: CompanionTarget
    /// Nil for live content; an archive always supplies a value, even before its first page.
    let archiveRoots: CompanionContentRoots?
    let archiveSessionID: String?
    @Environment(\.openURL) private var openExternalURL
    @State private var selected: CompanionContentReference?
    @State private var details: [String: CompanionContentChipDetails] = [:]
    private struct HTMLResult {
        enum Status { case rendered, overCap, failed, rejected }
        var status: Status
        var hash: String?
        var snapshot: Data?
    }
    @State private var htmlResults: [String: HTMLResult] = [:]
    @State private var htmlOrder: [String] = []
    @State private var htmlPending = Set<String>()
    @State private var htmlRevision = 0
    @State private var detailsLoading = false
    @State private var detailsEpoch = UUID()
    @State private var fullEvent: CompanionEventReference?
    func body(content: Content) -> some View {
        let roots = archiveRoots ?? store.contentRoots(for: target)
        let scope = store.fileStatScope(for: target, roots: archiveRoots, sessionID: archiveSessionID)
        content
            .companionMarkdownBlockPreviews()
            .environment(\.companionFullEventPresenter, .init(open: { fullEvent = $0 },
                canApprove: { store.canApprove($0, target: target) }, reason: { store.fullReviewReason($0, target: target) }))
            .environment(\.openURL, OpenURLAction { url in
                let reference = CompanionContentReference.link(url.absoluteString)
                if !CompanionContentReference.linkPaths(url.absoluteString, windows: roots.windows).isEmpty {
                    selected = reference
                    return .handled
                }
                // External web/mail links keep their system behavior. Anchors,
                // network/device paths and other schemes never navigate on iOS.
                guard ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return .discarded }
                openExternalURL(url)
                return .handled
            })
            .environment(\.companionContentPresenter, .init(richContentAvailable: store.richContentAvailable(for: target),
                                                             contentRoots: roots, open: { selected = $0 },
                                                             fileStats: store.confirmedFilePaths(in: scope), statScope: scope, requestStats: { paths in
                    guard let scope else { return }
                    await store.requestFileStats(paths, in: scope)
                }, details: details, loadDetails: { reference in
                    guard !detailsLoading else { return }
                    detailsLoading = true
                    let epoch = detailsEpoch
                    defer { detailsLoading = false }
                    do { await remember(try await store.content(reference, target: target, contentRoots: archiveRoots), for: reference) }
                    catch {
                        guard !Task.isCancelled, epoch == detailsEpoch, store.richContentAvailable(for: target) else { return }
                        if details.count >= 24 { details.removeAll() }
                        details[reference.id] = .init(type: CompanionContentChipDetails.type(for: reference), status: "Details unavailable. Open to retry.") }
                },
                                                             loadHTMLThumbnail: { reference, dark in
                    let key = reference.id + ":" + String(dark)
                    if let result = htmlResults[key] {
                        htmlOrder.removeAll { $0 == key }; htmlOrder.append(key)
                        return result.snapshot
                    }
                    guard htmlPending.insert(key).inserted else { return nil }
                    defer { htmlPending.remove(key) }
                    let epoch = detailsEpoch
                    let revision = htmlRevision
                    let content = try? await store.content(reference, target: target, contentRoots: archiveRoots)
                    guard !Task.isCancelled, epoch == detailsEpoch, revision == htmlRevision else { return nil }
                    var result = HTMLResult(status: .failed)
                    if let content {
                        if details.count >= 24 { details.removeAll() }
                        details[reference.id] = .init(type: content.typeLabel, status: content.sizeLabel)
                        if let source = content.text {
                            result.hash = CompanionHTMLThumbnail.key(path: reference.id, source: source, dark: dark)
                            if (content.size ?? source.utf8.count) > CompanionHTMLThumbnail.maximumSourceBytes || source.utf8.count > CompanionHTMLThumbnail.maximumSourceBytes {
                                result.status = .overCap
                            } else if content.truncated || content.tooLarge || !content.permitsScriptedHTML || !CompanionHTMLPreviewPolicy.isHTML(content) {
                                result.status = .rejected
                            } else {
                                result.snapshot = await CompanionHTMLThumbnail.render(path: reference.id, source: source, dark: dark)
                                result.status = result.snapshot == nil ? .failed : .rendered
                            }
                        }
                    }
                    guard !Task.isCancelled, epoch == detailsEpoch, revision == htmlRevision else { return nil }
                    htmlOrder.removeAll { $0 == key }; htmlOrder.append(key)
                    while htmlOrder.count > 24 { htmlResults.removeValue(forKey: htmlOrder.removeFirst()) }
                    htmlResults[key] = result
                    return result.snapshot
                }, htmlReady: Set(htmlResults.keys), htmlRevision: htmlRevision, computerName: store.host(for: target)?.name ?? "Desktop",
                                                             loadImage: { await store.imageData($0, target: target) }))
            #if DEBUG
            .overlay(alignment: .topTrailing) {
                if CompanionContentAcceptanceFixture.enabled && ProcessInfo.processInfo.arguments.contains("--companion-preview-file-stat") {
                    Button("Confirm sample file stat") { CompanionContentAcceptanceFixture.statReleased = true }
                        .padding(.top, 64).accessibilityIdentifier("fixture-release-file-stat")
                }
            }
            #endif
            .onChange(of: store.richContentAvailable(for: target)) { _, _ in invalidateDetails() }
            .onChange(of: roots) { _, _ in invalidateDetails() }
            .onChange(of: scope) { previous, current in
                // Navigation keeps cached sessions. Only replacing this snapshot's roots retires it.
                guard let previous, let current, previous.target == current.target,
                      previous.sessionID == current.sessionID, previous.roots != current.roots else { return }
                store.retireFileStatScope(previous)
            }
            .onChange(of: completedHTMLPaths) { previous, current in
                for (event, paths) in current where previous[event] != paths {
                    for path in paths {
                        for reference in [CompanionContentReference.file(path), .link(path)] {
                            for dark in [false, true] {
                                let key = reference.id + ":" + String(dark)
                                htmlResults.removeValue(forKey: key)
                                htmlOrder.removeAll { $0 == key }
                            }
                        }
                    }
                }
                htmlRevision += 1
            }
            .onChange(of: target) { _, _ in invalidateDetails() }
            .onChange(of: store.host(for: target)?.contentPermissionScope) { _, _ in invalidateDetails() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                detailsEpoch = UUID(); details.removeAll(); htmlResults.removeAll(); htmlOrder.removeAll(); htmlRevision += 1
            }
            .sheet(item: $fullEvent) { reference in
                CompanionFullEventReview(reference: reference, target: target, store: store)
            }
            .sheet(item: $selected) { reference in
                CompanionContentView(reference: reference, store: store, target: target, archiveRoots: archiveRoots, loaded: { await remember($0, for: reference) }) { selected = nil }
                    .presentationDetents([.large])
                    .interactiveDismissDisabled(false)
            }
    }
    private var completedHTMLPaths: [String: [String]] {
        var result: [String: [String]] = [:]
        for item in store.conversation(for: target).items {
            guard case .tool(let tool) = item, tool.state == .completed else { continue }
            let paths = tool.images.compactMap { reference -> String? in
                guard case .file(let path) = reference else { return nil }
                return path
            }
            if !paths.isEmpty { result[tool.id] = paths }
        }
        return result
    }
    private func invalidateDetails() {
        htmlResults.removeAll(); htmlOrder.removeAll(); htmlRevision += 1
        detailsEpoch = UUID()
        details.removeAll()
        selected = nil
    }
    private func remember(_ content: CompanionContent, for reference: CompanionContentReference) async {
        let epoch = detailsEpoch
        let detail = await CompanionContentChipDetails.make(content)
        guard !Task.isCancelled, epoch == detailsEpoch, store.richContentAvailable(for: target),
              reference.isOffered(roots: archiveRoots ?? store.contentRoots(for: target)) else { return }
        // Metadata only plus at most 24 small downsampled thumbnails, never full preview bytes.
        if details.count >= 24 { details.removeAll() }
        details[reference.id] = detail
    }
}

private struct CompanionStatRequest: Hashable {
    var scope: CompanionFileStatScope?
    var paths: [String]
}
/// Explicit taps only: no remote URL fetches, filesystem probing or media prefetch.
/// Nothing shows when the desktop can't serve content; the conversation shows one hint instead.
struct CompanionContentLinks: View {
    let references: [CompanionContentReference]
    @Environment(\.companionContentPresenter) private var presenter
    var body: some View {
        if let presenter {
            let offered = CompanionContentReference.offered(references, richContentAvailable: presenter.richContentAvailable,
                                                                          roots: presenter.contentRoots)
            let confirmed = offered.filter { $0.statConfirmed(confirmedPaths: presenter.fileStats, windows: presenter.contentRoots.windows) }
            if !offered.isEmpty {
                let paths = offered.flatMap { $0.statPaths(windows: presenter.contentRoots.windows) }
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(confirmed) { reference in
                        CompanionContentChip(reference: reference, presenter: presenter)
                    }
                }
                // Only materialized timeline rows request metadata. Pending paths add no AX nodes.
                .accessibilityHidden(confirmed.isEmpty)
                .task(id: CompanionStatRequest(scope: presenter.statScope, paths: paths)) {
                    guard presenter.statScope != nil, !paths.isEmpty else { return }
                    await presenter.requestStats(paths)
                }
            }
        }
    }
}

/// One status hint replaces image and file chips while desktop rich previews are unavailable.
struct CompanionContentHint: View {
    let message: String
    var body: some View {
        Label(message, systemImage: "photo.on.rectangle.angled")
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("companion-content-hint")
    }
}

private struct CompanionContentView: View {
    let reference: CompanionContentReference
    let store: CompanionStore
    let target: CompanionTarget
    let archiveRoots: CompanionContentRoots?
    let loaded: @MainActor (CompanionContent) async -> Void
    let close: () -> Void
    var body: some View {
        NavigationStack {
            CompanionContentPage(source: .reference(reference), store: store, target: target, archiveRoots: archiveRoots, loaded: loaded, close: close)
                .id(reference)
        }
    }
}

/// One page of the preview sheet: the tapped reference, or an entry of a folder the desktop listed.
private struct CompanionContentPage: View {
    enum Source: Hashable {
        case reference(CompanionContentReference)
        /// A listed entry's desktop path, resolved through the chat-link route again.
        case entry(String)
    }
    let source: Source
    let store: CompanionStore
    let target: CompanionTarget
    let archiveRoots: CompanionContentRoots?
    let loaded: @MainActor (CompanionContent) async -> Void
    let close: () -> Void
    private var reference: CompanionContentReference {
        switch source { case .reference(let reference): reference; case .entry(let path): .link(path) }
    }
    @State private var content: CompanionContent?
    @State private var image: UIImage?
    @State private var pdf: PDFDocument?
    @State private var error: String?
    @State private var player: AVPlayer?
    @State private var temporaryFile: URL?
    @State private var loading = false
    @State private var linkError: CompanionLinkError?
    @State private var loadID = UUID()
    @State private var loadedSource: Source?
    @State private var saveArtifact: CompanionArtifactExport?
    @State private var shareArtifact: CompanionArtifactExport?
    @State private var saving = false
    @State private var exportError: String?

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 16) {
                if loading { ProgressView("Loading from your desktop…") }
                if let linkError {
                    switch linkError {
                    case .missing:
                        ContentUnavailableView(linkError.localizedDescription, systemImage: "questionmark.folder",
                                               description: Text("Your desktop has no file at this path. It may have moved or been deleted, or this text wasn't a file name."))
                            .accessibilityIdentifier("companion-link-missing")
                    case .notAllowed:
                        ContentUnavailableView(linkError.localizedDescription, systemImage: "lock",
                                               description: Text("The target may be unreadable, unsupported, or outside shared locations. Open it on your desktop to check."))
                            .accessibilityIdentifier("companion-link-not-allowed")
                    }
                }
                if let content {
                    Text("\(content.typeLabel) • \(content.sizeLabel)")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("companion-content-metadata")
                    Text("\(store.host(for: target)?.name ?? "Desktop") • \(store.agent(for: target)?.name ?? target.agentID)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        .accessibilityIdentifier("companion-content-origin")
                }
                if let error {
                    ContentUnavailableView("Preview unavailable", systemImage: "doc.questionmark", description: Text(error))
                    Button("Try again") { Task { await load() } }.frame(maxWidth: .infinity)
                }
                if let content, error == nil {
                    if let folder = content.folder {
                        ScrollView { CompanionFolderList(listing: folder) { path in
                            CompanionContentPage(source: .entry(path), store: store, target: target, archiveRoots: archiveRoots, loaded: { _ in }, close: close)
                                .id(path)
                        } }
                    } else if let listing = content.zipListing {
                        CompanionZIPListingView(listing: listing)
                    } else if content.kind == "folder" {
                        Text("This folder can't be listed on this iPhone. Open it on your desktop.")
                    } else if content.tooLarge {
                        Text("This file exceeds a preview size or image-dimension limit. Open it on your desktop.")
                    } else if let image {
                        ScrollView([.vertical, .horizontal]) { Image(uiImage: image).resizable().scaledToFit().frame(width: max(0, geometry.size.width - 40)) }
                            .accessibilityLabel({ if case .localImage = reference { "Image you sent" } else { "Chat image from your desktop" } }())
                        HStack {
                            Button("Copy image", systemImage: "doc.on.doc") { UIPasteboard.general.image = image }
                        }.buttonStyle(.bordered)
                    } else if let pdf {
                        CompanionPDFPreview(document: pdf).frame(maxHeight: .infinity)
                            .accessibilityIdentifier("companion-pdf-preview")
                        Text("PDF preview").font(.caption).foregroundStyle(.secondary)
                    } else if content.kind != "pdf", content.mimeType == "image/svg+xml", let bytes = content.bytes {
                        // SVG is an image resource, never an executable document.
                        CompanionSVGImage(bytes: bytes).frame(maxHeight: .infinity)
                        Text("SVG preview • scripts and external resources are blocked").font(.caption).foregroundStyle(.secondary)
                    } else if content.kind != "pdf", let text = content.text {
                        if CompanionMarkdownFilePreview.isMarkdown(content) {
                            CompanionMarkdownFileView(text: text, line: reference.markdownLineTarget?.line, truncated: content.truncated)
                        } else if content.permitsScriptedHTML, CompanionHTMLPreviewPolicy.enabled, CompanionHTMLPreviewPolicy.isHTML(content) {
                            CompanionHTMLFileView(content: content, identity: store.host(for: target)?.contentPermissionScope.map {
                                .init(hostID: target.hostID, pairingScope: $0, projectID: target.projectID, desktopPath: content.desktopPath)
                            })
                        } else if CompanionSyntaxPreview.extensions.contains((content.name as NSString).pathExtension.lowercased()) || (content.name as NSString).pathExtension.lowercased() == "csv" {
                            CompanionStructuredFileView(content: content)
                        } else {
                            CompanionSourceReader(source: text)
                            if content.truncated { Text("Preview truncated by desktop.").font(.caption).foregroundStyle(.secondary) }
                            Button(content.truncated ? "Copy partial source" : "Copy exact source", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                        }
                    } else if let player {
                        VideoPlayer(player: player).frame(maxHeight: content.kind == "audio" ? 160 : .infinity)
                            .accessibilityIdentifier("companion-media-player")
                        Text("Playback starts only when you press Play.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("This format cannot be previewed on this iPhone. Open it on your desktop.")
                    }
                    if loadedSource == source, !content.tooLarge, !content.truncated, content.bytes != nil,
                       image != nil || pdf != nil || content.kind == "image" && content.mimeType == "image/svg+xml" {
                        HStack {
                            Button("Save to Files", systemImage: "folder.badge.plus") { prepareExport(sharing: false) }
                            Button("Share", systemImage: "square.and.arrow.up") { prepareExport(sharing: true) }
                        }.buttonStyle(.bordered)
                        if case .localImage = reference {
                            Text("This is the processed image you sent. The original photo isn't available here.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }.padding(20).frame(maxWidth: 900).frame(maxWidth: .infinity).frame(height: geometry.size.height)
        }
        .privacySensitive()
        .navigationTitle(content?.name ?? "Desktop preview")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", action: close).accessibilityIdentifier("companion-preview-done") } }
        .task(id: source) { if loadedSource != source { await load() } }
        .fileExporter(isPresented: $saving, document: saveArtifact.map { CompanionArtifactDocument(artifact: $0) },
                      contentType: saveArtifact?.contentType ?? .pdf, defaultFilename: saveArtifact?.filename) { result in
            #if DEBUG
            if case .success(let url) = result {
                do { try CompanionContentAcceptanceFixture.recordSavedExport(url) }
                catch { exportError = error.localizedDescription }
            }
            #endif
            if case .failure(let error) = result {
                let error = error as NSError
                if error.domain != NSCocoaErrorDomain || error.code != NSUserCancelledError {
                    exportError = error.localizedDescription
                }
            }
            saveArtifact = nil
        }
        .onChange(of: saving) { _, presented in if !presented { saveArtifact = nil } }
        .sheet(item: $shareArtifact) { artifact in
            CompanionArtifactShareView(artifact: artifact) { error in
                shareArtifact = nil
                exportError = error
            }
        }
        .alert("Couldn't export this file", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: { Text(exportError ?? "") }
        .onDisappear {
            // System export presentations may cover the preview without ending its lifetime.
            guard !saving, shareArtifact == nil else { return }
            loadID = UUID(); loadedSource = nil; pdf = nil; clearPlayback()
        }
    }

    private func prepareExport(sharing: Bool) {
        do {
            guard loadedSource == source, let content else {
                throw CompanionContentError.unavailable("Wait for this file to finish loading before saving or sharing.")
            }
            let artifact = try CompanionArtifactExport(content: content)
            if sharing { shareArtifact = artifact } else { saveArtifact = artifact; saving = true }
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func load() async {
        guard !loading else { return }
        let id = UUID(); loadID = id
        loading = true; error = nil; linkError = nil; content = nil; image = nil; pdf = nil; loadedSource = nil; clearPlayback()
        saving = false; saveArtifact = nil; shareArtifact = nil; exportError = nil
        defer { loading = false }
        do {
            let value = switch source {
            case .reference(let reference): try await store.content(reference, target: target, contentRoots: archiveRoots)
            case .entry(let path): try await store.linkContent(path, target: target)
            }
            guard !Task.isCancelled, loadID == id else { return }
            content = value
            loadedSource = source
            await loaded(value)
            guard !Task.isCancelled, loadID == id else { return }
            if value.kind == "image", value.mimeType != "image/svg+xml", let bytes = value.bytes {
                guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int,
                      width > 0, height > 0, width <= 64 * 1024 * 1024 / height,
                      let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 2048,
                        kCGImageSourceCreateThumbnailWithTransform: true
                      ] as CFDictionary) else { throw CompanionServiceError.unavailable("The image cannot be decoded safely.") }
                image = UIImage(cgImage: bitmap)
            } else if value.kind == "pdf" {
                pdf = try CompanionPDFPreview.document(for: value)
            } else if ["audio", "video"].contains(value.kind) {
                let payload = try CompanionMediaPreview.payload(value)
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("clubhouse-preview-" + UUID().uuidString).appendingPathExtension(payload.fileExtension)
                try payload.bytes.write(to: file, options: [.atomic, .completeFileProtection])
                temporaryFile = file
                // Only local, complete bytes. No playlists, external references or network fallback.
                let asset = AVURLAsset(url: file, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
                guard try await asset.load(.isPlayable) else {
                    throw CompanionContentError.unavailable("This media codec can't be played on this iPhone. Open it on your desktop.")
                }
                guard !Task.isCancelled, loadID == id else { clearPlayback(); return }
                player = AVPlayer(playerItem: AVPlayerItem(asset: asset))

            }
        } catch let error as CompanionLinkError {
            guard !Task.isCancelled, loadID == id else { return }
            content = nil; linkError = error
        } catch {
            guard !Task.isCancelled, loadID == id else { return }
            clearPlayback()
            self.error = error.localizedDescription
        }
    }
    private func clearPlayback() {
        player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
        if let temporaryFile { try? FileManager.default.removeItem(at: temporaryFile) }
        temporaryFile = nil
    }
}

/// A desktop PDF shown from bounded bytes in memory; saving or sharing requires an explicit action.
/// Uses PDFKit's native scrolling, zoom and text selection. URL-link and remote-document delegate
/// actions are intercepted separately; this is not a claim about every PDF or system-menu action.
struct CompanionPDFPreview: UIViewRepresentable {
    let document: PDFDocument

    /// Nil when this response has no PDF to open: another kind, metadata only, or over the phone limit.
    static func document(for content: CompanionContent) throws -> PDFDocument? {
        guard let bytes = content.pdfBytes else { return nil }
        guard let document = PDFDocument(data: bytes) else { throw CompanionServiceError.unavailable("This PDF can't be opened on this iPhone. Open it on your desktop.") }
        // A locked document's properties can't be read until it's unlocked; the phone never asks for its password.
        guard !document.isLocked else { throw CompanionServiceError.unavailable("This PDF is password-protected. Open it on your desktop.") }
        guard document.pageCount > 0 else { throw CompanionServiceError.unavailable("This PDF has no pages to preview.") }
        return document
    }

    func makeCoordinator() -> LinkGuard { LinkGuard() }
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        // PDFView holds its delegate weakly; SwiftUI keeps the coordinator until dismantleUIView.
        view.delegate = context.coordinator
        view.document = document
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
    /// Nothing stays tappable once the guard can go: the document leaves before the delegate does.
    static func dismantleUIView(_ view: PDFView, coordinator: LinkGuard) {
        view.document = nil
        view.delegate = nil
    }

    final class LinkGuard: NSObject, PDFViewDelegate {
        /// PDFKit URL-link callback: do not request a system URL open.
        nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
        /// Links to another PDF: replaces the default beep. There's no other file to open.
        nonisolated func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo) {}
    }
}

private struct CompanionSVGImage: UIViewRepresentable {
    let bytes: Data
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false; view.backgroundColor = .clear
        view.accessibilityLabel = "SVG image preview"
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        let html = "<meta name='viewport' content='width=device-width'><meta http-equiv='Content-Security-Policy' content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'none'; connect-src 'none'; frame-src 'none'; base-uri 'none'\"><style>body{margin:0}img{max-width:100%;height:auto}</style><img alt='Chat image' src='data:image/svg+xml;base64,\(bytes.base64EncodedString())'>"
        view.loadHTMLString(html, baseURL: nil)
    }
}
