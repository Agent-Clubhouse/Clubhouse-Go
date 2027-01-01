import SwiftUI
import AVKit
import PDFKit
import Photos
import WebKit
import UniformTypeIdentifiers
import os

/// Opens desktop previews for a conversation or archived session.
/// Equal when what rows show is equal and the actions are the same conversation's, rebuilt with each modifier pass.
/// `actionSource` names everything the actions capture, so a live and a render-only presenter never compare equal.
/// Comparing values keeps that pass (another agent's catalog change re-runs it) from re-running every row's links (#1127).
struct CompanionContentPresenter: Equatable {
    /// What the actions act for: store, target, archive snapshot and whether they may fetch.
    struct ActionSource: Hashable {
        var storeIdentity: ObjectIdentifier? = nil
        var target: CompanionTarget?
        var archiveLinkRules: CompanionFileLinkRules?
        var archiveSessionID: String?
        var renderOnly = false
    }
    var actionSource = ActionSource()
    var richContentAvailable: Bool
    /// The displayed conversation's own snapshot hints, including negotiated any-path support.
    var fileLinkRules = CompanionFileLinkRules()
    var open: @MainActor (CompanionContentReference) -> Void
    var openGallery: (@MainActor (CompanionImageGallery) -> Void)? = nil
    var fileStats = Set<CompanionRawPath>()
    var statScope: CompanionFileStatScope?
    var statRevision: UInt64 = 0
    var requestStats: @MainActor ([String]) async -> Void = { _ in }
    var rawDetails: [CompanionRawPath: CompanionContentChipDetails] = [:]
    var details: [String: CompanionContentChipDetails] {
        Dictionary(rawDetails.map { ($0.key.string, $0.value) }, uniquingKeysWith: { _, newer in newer })
    }
    var loadingDetailReferences = Set<CompanionRawPath>()
    var hasHoistedDetailsLoader = false
    var requestLoadDetails: @MainActor (CompanionContentReference) -> Void = { _ in }
    var loadDetails: @MainActor (CompanionContentReference) async -> Void = { _ in }
    /// Synchronous lookup of an already-rendered HTML thumbnail for zero-flash promotion (Refs #1313).
    var cachedHTMLThumbnail: @MainActor (CompanionContentReference, Bool) -> Data? = { _, _ in nil }
    /// The bytes for an image in a user message, for its inline thumbnail.
    var loadHTMLThumbnail: @MainActor (CompanionContentReference, Bool) async -> Data? = { _, _ in nil }
    var htmlReady = Set<String>()
    var htmlRevision = 0
    var htmlResetRevision = 0
    var htmlKeyRevisions: [String: Int] = [:]
    var usesScopedHTMLKeyRevisions = false
    var computerName: String = "Computer"
    var cachedImage: @MainActor (CompanionMessageImage) -> Data? = { $0.local?.data }
    var loadImage: @MainActor (CompanionMessageImage) async -> Data? = { $0.local?.data }
    var cachedImageBytes: (@MainActor (CompanionMessageImage) -> CompanionImageBytes?)? = nil
    var loadImageBytes: (@MainActor (CompanionMessageImage) async -> CompanionImageBytes?)? = nil

    @MainActor func open(_ reference: CompanionContentReference, gallery: CompanionImageGallery?) {
        if let gallery, let openGallery { openGallery(gallery) }
        else { open(reference) }
    }

    @MainActor func resolvedCachedImage(_ image: CompanionMessageImage) -> (data: Data, box: CompanionImageBytes?)? {
        if let local = image.local { return (local.data, local) }
        if let box = cachedImageBytes?(image) { return (box.data, box) }
        if let data = cachedImage(image) { return (data, nil) }
        return nil
    }

    @MainActor func resolvedLoadImage(_ image: CompanionMessageImage) async -> (data: Data, box: CompanionImageBytes?)? {
        if let local = image.local { return (local.data, local) }
        if let loadImageBytes {
            guard let box = await loadImageBytes(image) else { return nil }
            return (box.data, box)
        }
        guard let data = await loadImage(image) else { return nil }
        return (data, nil)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.actionSource == rhs.actionSource && lhs.richContentAvailable == rhs.richContentAvailable && lhs.fileLinkRules == rhs.fileLinkRules
            && lhs.fileStats == rhs.fileStats && lhs.statScope == rhs.statScope && lhs.statRevision == rhs.statRevision
            && lhs.rawDetails == rhs.rawDetails && lhs.loadingDetailReferences == rhs.loadingDetailReferences
            && lhs.hasHoistedDetailsLoader == rhs.hasHoistedDetailsLoader
            && lhs.htmlReady == rhs.htmlReady && lhs.htmlRevision == rhs.htmlRevision
            && lhs.htmlResetRevision == rhs.htmlResetRevision && lhs.htmlKeyRevisions == rhs.htmlKeyRevisions
            && lhs.usesScopedHTMLKeyRevisions == rhs.usesScopedHTMLKeyRevisions
            && lhs.computerName == rhs.computerName
    }

    /// Task-identity revision for an individual HTML chip. When scoped key revisions are enabled
    /// (live chat & settled host), each chip keys on `htmlResetRevision` + its own key revision so
    /// invalidating key A never cancels or strands a held load on sibling key B.
    func htmlTaskRevision(
        for reference: CompanionContentReference,
        dark: Bool
    ) -> (revision: Int, keyRevision: CompanionHTMLThumbnailState.KeyRevision?) {
        guard usesScopedHTMLKeyRevisions else {
            return (htmlRevision, nil)
        }
        let rawKey = CompanionHTMLThumbnailState.rawKey(reference.id + ":" + String(dark))
        return (0, CompanionHTMLThumbnailState.KeyRevision(reset: htmlResetRevision, key: htmlKeyRevisions[rawKey] ?? 0))
    }

    private static func settledHTMLRevision(reset: Int, keyRevisions: [String: Int]) -> Int {
        guard !keyRevisions.isEmpty else { return reset }
        var hash: UInt64 = 14_695_981_039_346_656_037
        func mix(_ value: UInt64) {
            hash ^= value
            hash = hash &* 1_099_511_628_211
        }
        mix(UInt64(bitPattern: Int64(reset)))
        for key in keyRevisions.keys.sorted() {
            for byte in key.utf8 { mix(UInt64(byte)) }
            mix(0xff)
            mix(UInt64(bitPattern: Int64(keyRevisions[key] ?? 0)))
        }
        return Int(truncatingIfNeeded: hash)
    }

    /// Projects this presenter to only the file/HTML references present in settled rows so a live-tail
    /// tool upsert (new file stats, `statRevision`, unrelated HTML invalidations, or tail chip details)
    /// never rebuilds the settled hosting controller (Refs #1313).
    func scopedForSettled(
        referenceIDs: Set<CompanionRawPath>,
        statPaths: Set<CompanionRawPath>,
        htmlKeys: Set<String>,
        frozenStatRevision: UInt64? = nil
    ) -> Self {
        var copy = self
        copy.fileStats = fileStats.intersection(statPaths)
        // Only forward `statRevision` while settled rows still have unconfirmed paths waiting on stats;
        // while an active turn is live (`frozenStatRevision != nil`), defer tail-only `statRevision`
        // bumps until the turn settles/disconnects/switches so missing settled paths never trigger
        // mid-turn rebuilds while confirmed `fileStats` still propagate immediately.
        if statPaths.isSubset(of: fileStats) {
            copy.statRevision = 0
        } else if let frozenStatRevision {
            copy.statRevision = frozenStatRevision
        }
        copy.rawDetails = rawDetails.filter { referenceIDs.contains($0.key) }
        copy.loadingDetailReferences = loadingDetailReferences.intersection(referenceIDs)
        copy.htmlReady = htmlReady.intersection(htmlKeys)
        if htmlKeys.isEmpty {
            copy.htmlRevision = 0
            copy.htmlResetRevision = 0
            copy.htmlKeyRevisions = [:]
        } else {
            let scopedKeyRevisions = htmlKeyRevisions.filter { htmlKeys.contains($0.key) }
            copy.htmlKeyRevisions = scopedKeyRevisions
            copy.htmlRevision = Self.settledHTMLRevision(reset: htmlResetRevision, keyRevisions: scopedKeyRevisions)
        }
        return copy
    }
}

/// Live rows carry a stable lookup key across streaming deltas. Archives have their
/// own snapshot and must never search the live transcript for a matching path.
nonisolated enum CompanionGallerySource: Equatable, Sendable {
    case live(id: String, generation: UUID)
    case archive(CompanionMessage)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.live(a, x), .live(b, y)): a == b && x == y
        case let (.archive(a), .archive(b)):
            a.id == b.id && a.role == b.role && a.streamRevision == b.streamRevision && a.images == b.images
        default: false
        }
    }
}

/// Value snapshot plus a weak gate. A retained sheet cannot authorize new page
/// reads after the conversation, archive, trust or permission scope changes.
struct CompanionImageGalleryRequest: Sendable {
    let gallery: CompanionImageGallery
    weak var relay: CompanionOpenURLRelay?
    let statScope: CompanionFileStatScope?
    let permission: String?
    let epoch: UUID
}

struct CompanionContentSelection: Identifiable, Sendable {
    let id = UUID()
    let reference: CompanionContentReference
    let gallery: CompanionImageGalleryRequest?
}

/// Root-owned preview request so a sheet opened from Dispatcher chat survives
/// `CompanionDispatcherPresentation`'s child `UIHostingController.rootView` updates (#1058).
struct CompanionRootContentPreviewRequest: Identifiable {
    let id = UUID()
    let reference: CompanionContentReference
    let target: CompanionTarget
    let archiveLinkRules: CompanionFileLinkRules?
    var gallery: CompanionImageGalleryRequest? = nil
    let loaded: @MainActor (CompanionContent) async -> Void
}

struct CompanionRootContentPreviewAction: Equatable {
    let open: @MainActor (CompanionRootContentPreviewRequest) -> Void
    let dismissForTarget: @MainActor (CompanionTarget) -> Void
    private let identity: CompanionActionIdentity

    init(identity: UUID? = nil,
         open: @escaping @MainActor (CompanionRootContentPreviewRequest) -> Void,
         dismissForTarget: @escaping @MainActor (CompanionTarget) -> Void) {
        self.open = open
        self.dismissForTarget = dismissForTarget
        self.identity = identity.map(CompanionActionIdentity.bridged) ?? .instance(UUID())
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity
    }
}

extension EnvironmentValues {
    @Entry var companionContentPresenter: CompanionContentPresenter? = nil
    /// Presents content previews at the root container instead of inside a child hosting controller (#1058).
    /// Modal sheets and covers clear this to nil so they present previews locally over themselves.
    @Entry var companionRootContentPreview: CompanionRootContentPreviewAction? = nil
    /// Stable `OpenURLAction` relay installed by `CompanionStableOpenURLModifier` so child hosting
    /// controllers (settled transcript history) can bridge `\.openURL` without invalidating rows (Refs #1313).
    @Entry var companionOpenURLRelay: CompanionOpenURLRelay? = nil
    @Entry var companionGallerySource: CompanionGallerySource? = nil
    #if DEBUG
    /// Test-only observation of the mounted conversation's content presenter. Absent in Release builds.
    @Entry var companionContentPresenterProbe: (@MainActor (CompanionTarget, CompanionContentPresenter) -> Void)? = nil
    #endif
}

extension View {
    /// Presents previews from here, once, rather than from timeline rows. Streaming updates re-create
    /// and fold rows, and a sheet owned by a row closed or got stuck with it (#134).
    func companionContentPreviews(store: CompanionStore, target: CompanionTarget, fileLinkRules: CompanionFileLinkRules? = nil, sessionID: String? = nil, renderOnly: Bool = false) -> some View {
        modifier(CompanionContentPreviews(store: store, target: target, archiveLinkRules: fileLinkRules, archiveSessionID: sessionID, renderOnly: renderOnly))
    }
}

/// Stable per-scope `OpenURLAction` relay owned by `CompanionContentPreviews` so ancestor rebuilds
/// and live rules/handler updates within the same scope keep `\.openURL` identity-stable, while any
/// scope change (store, host/project/agent, archive session, or live/archive mode) retires the old
/// relay and creates a fresh one (Refs #1264).
///
/// Owns `selection`, `details` and `detailsEpoch` directly so no stored closure captures
/// `CompanionContentPreviews` or a SwiftUI `@State` `Binding`. Fails closed when retired or once
/// its weak `CompanionStore` is released.
@MainActor @Observable final class CompanionOpenURLRelay {
    struct Scope: Hashable, Sendable {
        let storeIdentity: ObjectIdentifier
        let target: CompanionTarget
        let archiveSessionID: String?
        let isArchive: Bool
    }

    @ObservationIgnored let scope: Scope
    @ObservationIgnored let presentationID: UUID = UUID()
    var selection: CompanionContentSelection? = nil
    var selected: CompanionContentReference? { selection?.reference }
    var fullEvent: CompanionEventReference? = nil
    var rawDetails: [CompanionRawPath: CompanionContentChipDetails] = [:]
    var details: [String: CompanionContentChipDetails] {
        Dictionary(rawDetails.map { ($0.key.string, $0.value) }, uniquingKeysWith: { _, newer in newer })
    }
    /// Hoisted in-flight "Load details" references so tail -> settled row promotion never cancels or drops a spinner (Refs #1313).
    var loadingDetailReferences: Set<CompanionRawPath> = []
    var htmlState: CompanionHTMLThumbnailState = CompanionHTMLThumbnailState()
    /// Names of the stylesheets each HTML card asked for, so an edit to one refreshes the card.
    @ObservationIgnored var htmlStylesheets: [String: Set<String>] = [:]
    @ObservationIgnored var detailsEpoch: UUID = UUID()
    @ObservationIgnored var detailsLoading: Bool = false
    @ObservationIgnored private var detailTasks: [CompanionRawPath: Task<Void, Never>] = [:]
    @ObservationIgnored private let retiredLock: OSAllocatedUnfairLock<Bool> = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored private var rules: CompanionFileLinkRules = CompanionFileLinkRules()
    @ObservationIgnored private weak var store: CompanionStore? = nil
    @ObservationIgnored private var archiveLinkRules: CompanionFileLinkRules? = nil
    @ObservationIgnored nonisolated(unsafe) private var openExternalURL: OpenURLAction? = nil
    @ObservationIgnored nonisolated(unsafe) private var rootPreview: CompanionRootContentPreviewAction? = nil
    @ObservationIgnored nonisolated(unsafe) private var actionStorage: OpenURLAction? = nil

    nonisolated var isRetired: Bool {
        retiredLock.withLock { $0 }
    }

    nonisolated func markRetired() {
        retiredLock.withLock { $0 = true }
    }

    var action: OpenURLAction {
        if let actionStorage { return actionStorage }
        let created = OpenURLAction { [weak self] url in
            self?.handle(url) ?? .discarded
        }
        actionStorage = created
        return created
    }

    init(scope: Scope) {
        self.scope = scope
        self.actionStorage = OpenURLAction { [weak self] url in
            self?.handle(url) ?? .discarded
        }
    }

    private var liveStore: CompanionStore? {
        guard !isRetired, let store, ObjectIdentifier(store) == scope.storeIdentity else { return nil }
        return store
    }

    func update(
        store: CompanionStore,
        archiveLinkRules: CompanionFileLinkRules?,
        rules: CompanionFileLinkRules,
        openExternalURL: OpenURLAction,
        rootPreview: CompanionRootContentPreviewAction?
    ) {
        guard !isRetired,
              ObjectIdentifier(store) == scope.storeIdentity,
              (archiveLinkRules != nil) == scope.isArchive else { return }
        self.store = store
        self.archiveLinkRules = archiveLinkRules
        self.rules = rules
        self.openExternalURL = openExternalURL
        self.rootPreview = rootPreview
    }

    func retire() {
        markRetired()
        store = nil
        openExternalURL = nil
        rootPreview = nil
        selection = nil
        fullEvent = nil
        detailsLoading = false
        for task in detailTasks.values { task.cancel() }
        detailTasks.removeAll()
        loadingDetailReferences.removeAll()
        detailsEpoch = UUID()
        rawDetails.removeAll()
        htmlState.reset()
    }

    func clearDetails() {
        detailsEpoch = UUID()
        for task in detailTasks.values { task.cancel() }
        detailTasks.removeAll()
        loadingDetailReferences.removeAll()
        detailsLoading = false
        rawDetails.removeAll()
        htmlState.reset()
    }

    func hasTrackedDetailTask(for key: CompanionRawPath) -> Bool {
        detailTasks[key] != nil
    }

    func startLoadDetails(
        _ reference: CompanionContentReference,
        store: CompanionStore,
        archiveLinkRules: CompanionFileLinkRules?,
        expectedScope: Scope
    ) {
        guard !isRetired, scope == expectedScope else { return }
        let rawKey = CompanionRawPath(reference.id)
        guard !detailsLoading, !loadingDetailReferences.contains(rawKey) else { return }
        detailsLoading = true
        loadingDetailReferences.insert(rawKey)
        let epoch = detailsEpoch
        let task = Task { @MainActor [weak self, weak store] in
            defer {
                if let self, self.detailsEpoch == epoch {
                    self.detailTasks.removeValue(forKey: rawKey)
                    self.loadingDetailReferences.remove(rawKey)
                    if self.loadingDetailReferences.isEmpty { self.detailsLoading = false }
                }
            }
            guard let self, let store, !self.isRetired, self.scope == expectedScope,
                  ObjectIdentifier(store) == expectedScope.storeIdentity else { return }
            do {
                let content = try await store.content(reference, target: expectedScope.target, fileLinkRules: archiveLinkRules)
                await self.remember(
                    content,
                    for: reference,
                    store: store,
                    archiveLinkRules: archiveLinkRules,
                    expectedScope: expectedScope,
                    expectedEpoch: epoch
                )
            } catch {
                guard !Task.isCancelled, !self.isRetired, self.scope == expectedScope,
                      epoch == self.detailsEpoch, store.richContentAvailable(for: expectedScope.target) else { return }
                if self.rawDetails.count >= 24 { self.rawDetails.removeAll() }
                self.rawDetails[rawKey] = .init(type: CompanionContentChipDetails.type(for: reference), status: "Details unavailable. Open to retry.")
            }
        }
        detailTasks[rawKey] = task
    }

    func invalidateDetails() {
        clearDetails()
        selection = nil
    }

    private func statScope(in store: CompanionStore) -> CompanionFileStatScope? {
        store.fileStatScope(for: scope.target, rules: archiveLinkRules, sessionID: scope.archiveSessionID)
    }

    func isCurrent(_ request: CompanionImageGalleryRequest, store: CompanionStore) -> Bool {
        guard request.relay === self, liveStore === store else { return false }
        return statScope(in: store) == request.statScope
            && store.hostMetadata(for: scope.target)?.contentPermissionScope == request.permission
    }

    @discardableResult
    func openPreview(_ reference: CompanionContentReference, expectedScope: Scope? = nil,
                     gallery: CompanionImageGallery? = nil) -> Bool {
        if let expectedScope, expectedScope != scope { return false }
        guard let currentStore = liveStore else { return false }
        let request = gallery.map {
            CompanionImageGalleryRequest(gallery: $0, relay: self, statScope: statScope(in: currentStore),
                permission: currentStore.hostMetadata(for: scope.target)?.contentPermissionScope, epoch: detailsEpoch)
        }
        if let rootPreview {
            let currentArchiveLinkRules = archiveLinkRules
            let expected = scope
            let originEpoch = detailsEpoch
            rootPreview.open(.init(
                reference: reference,
                target: scope.target,
                archiveLinkRules: currentArchiveLinkRules,
                gallery: request,
                loaded: { [weak self, weak currentStore] content in
                    guard let self, let currentStore else { return }
                    await self.remember(
                        content,
                        for: reference,
                        store: currentStore,
                        archiveLinkRules: currentArchiveLinkRules,
                        expectedScope: expected,
                        expectedEpoch: originEpoch
                    )
                }
            ))
        } else {
            selection = .init(reference: reference, gallery: request)
        }
        return true
    }

    func remember(
        _ content: CompanionContent,
        for reference: CompanionContentReference,
        store: CompanionStore,
        archiveLinkRules: CompanionFileLinkRules?,
        expectedScope: Scope? = nil,
        expectedEpoch: UUID? = nil
    ) async {
        if let expectedScope, expectedScope != scope { return }
        let epoch = expectedEpoch ?? detailsEpoch
        guard epoch == detailsEpoch,
              let currentStore = liveStore, ObjectIdentifier(store) == ObjectIdentifier(currentStore) else { return }
        let detail = await CompanionContentChipDetails.make(content)
        guard !Task.isCancelled, !isRetired,
              let stillLiveStore = liveStore, ObjectIdentifier(stillLiveStore) == ObjectIdentifier(store),
              epoch == detailsEpoch, store.richContentAvailable(for: scope.target),
              reference.isOffered(rules: archiveLinkRules ?? store.fileLinkRules(for: scope.target)) else { return }
        // Metadata only plus at most 24 small downsampled thumbnails, never full preview bytes.
        if rawDetails.count >= 24 { rawDetails.removeAll() }
        rawDetails[CompanionRawPath(reference.id)] = detail
    }

    private func message(for source: CompanionGallerySource?) -> CompanionMessage? {
        guard let store = liveStore else { return nil }
        switch source {
        case .live(let id, let generation):
            guard !scope.isArchive, let message = store.transcriptConversation(for: scope.target).lastMessage(withID: id),
                  message.streamRevision.generation == generation else { return nil }
            return message
        case .archive(let message): return scope.isArchive ? message : nil
        case nil: return nil
        }
    }

    /// Called only on a tap. Only assistant prose has file chips. User messages
    /// can also contain explicit Markdown links alongside their attachment tiles.
    private func confirmedLinks(in message: CompanionMessage) -> [CompanionContentReference] {
        guard let store = liveStore, store.richContentAvailable(for: scope.target) else { return [] }
        let paths = store.confirmedRawFilePaths(in: statScope(in: store))
        guard !paths.isEmpty else { return [] }
        let references = message.role == .assistant
            ? CompanionContentReference.references(in: .message(message))
            : CompanionContentReference.files(in: message.text).filter { if case .link = $0 { true } else { false } }
        return references.filter { $0.isOffered(rules: rules) && $0.statConfirmed(confirmedPaths: paths, windows: rules.windows) }
    }

    func attachmentLinks(in source: CompanionGallerySource?) -> [CompanionContentReference] {
        guard let message = message(for: source), message.role == .user else { return [] }
        return confirmedLinks(in: message)
    }

    func handle(_ url: URL, source: CompanionGallerySource? = nil) -> OpenURLAction.Result {
        guard liveStore != nil else { return .discarded }
        let reference = CompanionContentReference.link(url.absoluteString)
        if !CompanionContentReference.linkPaths(url.absoluteString, windows: rules.windows).isEmpty {
            var gallery: CompanionImageGallery?
            if CompanionImageGallery.isImage(reference, windows: rules.windows), let message = message(for: source) {
                gallery = CompanionImageGallery(opening: reference, confirmed: confirmedLinks(in: message),
                    windows: rules.windows, attachments: message.role == .user ? message.images : [],
                    richContentAvailable: liveStore?.richContentAvailable(for: scope.target) == true)
            }
            return openPreview(gallery?.initialReference ?? reference, expectedScope: scope, gallery: gallery) ? .handled : .discarded
        }
        // External web/mail links keep their system behavior. Anchors,
        // network/device paths and other schemes never navigate on iOS.
        guard ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? ""),
              let openExternalURL else { return .discarded }
        openExternalURL(url)
        return .handled
    }

    // Never isolated deinit: iOS 26.0 aborts releasing one inside a task-local scope (#1129).
    nonisolated deinit {
        Task { @MainActor [actionStorage, openExternalURL, rootPreview] in
            withExtendedLifetime((actionStorage, openExternalURL, rootPreview)) {}
        }
    }
}

/// Non-observable `@State` owner that maintains one `CompanionOpenURLRelay` per scope and retires
/// the previous relay synchronously when the scope changes or the enclosing modifier unmounts (Refs #1264).
@MainActor final class CompanionOpenURLRelayBox {
    nonisolated(unsafe) private(set) var current: CompanionOpenURLRelay? = nil

    func relay(for scope: CompanionOpenURLRelay.Scope) -> CompanionOpenURLRelay {
        if let current, !current.isRetired, current.scope == scope {
            return current
        }
        current?.retire()
        let next = CompanionOpenURLRelay(scope: scope)
        current = next
        return next
    }

    // Never isolated deinit: iOS 26.0 aborts releasing one inside a task-local scope (#1129).
    // Synchronously mark the relay retired before deferring MainActor cleanup so retained actions
    // fail closed immediately with no one-turn opening window.
    nonisolated deinit {
        current?.markRetired()
        Task { @MainActor [current] in
            current?.retire()
        }
    }
}

/// Writes `\.openURL` once per `CompanionOpenURLRelay` identity so ancestor rebuilds of
/// `CompanionContentPreviews` do not re-execute `.environment(\.openURL, ...)` with the
/// non-`Equatable` `OpenURLAction` closure struct (Refs #1264).
struct CompanionStableOpenURLModifier: ViewModifier, Equatable {
    let relay: CompanionOpenURLRelay
    var source: CompanionGallerySource? = nil

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        ObjectIdentifier(lhs.relay) == ObjectIdentifier(rhs.relay) && lhs.source == rhs.source
    }

    func body(content: Content) -> some View {
        if let source {
            // Only the message subtree needs a scoped URL action. The outer
            // transcript and the settled host retain the relay's stable action.
            content
                .environment(\.openURL, OpenURLAction { [weak relay] url in
                    relay?.handle(url, source: source) ?? .discarded
                })
                .environment(\.companionGallerySource, source)
        } else {
            content
                .environment(\.openURL, relay.action)
                .environment(\.companionOpenURLRelay, relay)
        }
    }
}

struct CompanionMessageImageLinks: ViewModifier, Equatable {
    let source: CompanionGallerySource?
    @Environment(\.companionOpenURLRelay) private var relay

    init(_ message: CompanionMessage, archived: Bool = false) {
        // Only Markdown destinations can produce confirmed inline links.
        // Keep ordinary rows on the inherited action. Bound the check and
        // never scan a growing reply or change its subtree on every append.
        guard message.isStreaming || message.streamRevision.byteCount > 1_024 || message.text.contains("](") else {
            source = nil
            return
        }
        source = archived ? .archive(message) : .live(id: message.id, generation: message.streamRevision.generation)
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source }

    func body(content: Content) -> some View {
        if let source, let relay {
            content.modifier(CompanionStableOpenURLModifier(relay: relay, source: source))
        } else {
            content
        }
    }
}

private struct CompanionContentPreviews: ViewModifier {
    let store: CompanionStore
    let target: CompanionTarget
    /// Nil for live content; an archive always supplies a value, even before its first page.
    let archiveLinkRules: CompanionFileLinkRules?
    let archiveSessionID: String?
    let renderOnly: Bool
    @Environment(\.openURL) private var openExternalURL
    @Environment(\.companionRootContentPreview) private var rootPreview
    #if DEBUG
    @Environment(\.companionContentPresenterProbe) private var presenterProbe
    #endif
    @State private var relayBox = CompanionOpenURLRelayBox()
    // The presenters are typed static helpers: built inline, `body(content:)` took seconds to type-check,
    // and static construction guarantees presenter closures never capture `self` (`CompanionContentPreviews`)
    // or its `@State` `relayBox` across unmount.
    private static func fullEventPresenter(
        relay: CompanionOpenURLRelay,
        store: CompanionStore,
        target: CompanionTarget
    ) -> CompanionFullEventPresenter {
        let originScope = relay.scope
        return CompanionFullEventPresenter(
            actionSource: .init(presentationID: relay.presentationID, storeIdentity: ObjectIdentifier(store), target: target),
            open: { [weak relay, weak store] (reference: CompanionEventReference) -> Void in
                guard let relay, !relay.isRetired, relay.scope == originScope,
                      let store, ObjectIdentifier(store) == originScope.storeIdentity else { return }
                relay.fullEvent = reference
            },
            canApprove: { [weak relay, weak store] (approval: CompanionApproval) -> Bool in
                guard let relay, !relay.isRetired, relay.scope == originScope,
                      let store, ObjectIdentifier(store) == originScope.storeIdentity else { return false }
                return store.canApprove(approval, target: target)
            },
            reason: { [weak relay, weak store] (approval: CompanionApproval) -> String? in
                guard let relay, !relay.isRetired, relay.scope == originScope,
                      let store, ObjectIdentifier(store) == originScope.storeIdentity else { return nil }
                return store.fullReviewReason(approval, target: target)
            })
    }
    /// Built statically so presenter closures never capture `self` (`CompanionContentPreviews`)
    /// or its `@State` storage boxes (which would retain `relayBox` across unmount).
    private static func contentPresenter(
        relay: CompanionOpenURLRelay,
        store: CompanionStore,
        target: CompanionTarget,
        archiveLinkRules: CompanionFileLinkRules?,
        archiveSessionID: String?,
        renderOnly: Bool,
        rules: CompanionFileLinkRules,
        scope: CompanionFileStatScope?,
        requestRevision: Int
    ) -> CompanionContentPresenter {
        let originScope = relay.scope
        let open: @MainActor (CompanionContentReference) -> Void = { [weak relay] (reference: CompanionContentReference) -> Void in
            guard let relay else { return }
            _ = relay.openPreview(reference, expectedScope: originScope)
        }
        let openGallery: @MainActor (CompanionImageGallery) -> Void = { [weak relay, weak store] gallery in
            guard let relay, let store,
                  store.fileStatScope(for: target, rules: archiveLinkRules, sessionID: archiveSessionID) == scope else { return }
            relay.openPreview(gallery.initialReference, expectedScope: originScope, gallery: gallery)
        }
        let requestStats: @MainActor ([String]) async -> Void = { [weak relay, weak store] (paths: [String]) async -> Void in
            guard !renderOnly, let scope, let relay, !relay.isRetired, relay.scope == originScope,
                  let store, ObjectIdentifier(store) == originScope.storeIdentity else { return }
            await store.requestFileStats(paths, in: scope)
        }
        let requestLoadDetails: @MainActor (CompanionContentReference) -> Void = { [weak relay, weak store] (reference: CompanionContentReference) -> Void in
            guard !renderOnly, let relay, !relay.isRetired, relay.scope == originScope,
                  let store, ObjectIdentifier(store) == originScope.storeIdentity else { return }
            relay.startLoadDetails(reference, store: store, archiveLinkRules: archiveLinkRules, expectedScope: originScope)
        }
        let loadDetails: @MainActor (CompanionContentReference) async -> Void = { [weak relay, weak store] (reference: CompanionContentReference) async -> Void in
            guard !renderOnly, let relay, !relay.detailsLoading, !relay.isRetired, relay.scope == originScope,
                  let store, ObjectIdentifier(store) == originScope.storeIdentity else { return }
            let rawKey = CompanionRawPath(reference.id)
            relay.detailsLoading = true
            relay.loadingDetailReferences.insert(rawKey)
            let epoch = relay.detailsEpoch
            defer {
                if relay.detailsEpoch == epoch {
                    relay.loadingDetailReferences.remove(rawKey)
                    if relay.loadingDetailReferences.isEmpty { relay.detailsLoading = false }
                }
            }
            do {
                await relay.remember(
                    try await store.content(reference, target: originScope.target, fileLinkRules: archiveLinkRules),
                    for: reference,
                    store: store,
                    archiveLinkRules: archiveLinkRules,
                    expectedScope: originScope,
                    expectedEpoch: epoch
                )
            } catch {
                guard !Task.isCancelled, !relay.isRetired, relay.scope == originScope,
                      epoch == relay.detailsEpoch, store.richContentAvailable(for: originScope.target) else { return }
                if relay.rawDetails.count >= 24 { relay.rawDetails.removeAll() }
                relay.rawDetails[rawKey] = .init(type: CompanionContentChipDetails.type(for: reference), status: "Details unavailable. Open to retry.")
            }
        }
        let cachedHTMLThumbnail: @MainActor (CompanionContentReference, Bool) -> Data? = { [weak relay] (reference: CompanionContentReference, dark: Bool) -> Data? in
            guard !renderOnly, let relay, !relay.isRetired, relay.scope == originScope else { return nil }
            return relay.htmlState.cachedSnapshot(for: reference.id + ":" + String(dark))
        }
        let requestResetRevision = relay.htmlState.resetRevision
        let requestKeyRevisions = relay.htmlState.keyRevisions
        let loadHTMLThumbnail: @MainActor (CompanionContentReference, Bool) async -> Data? = { [weak relay, weak store] (reference: CompanionContentReference, dark: Bool) async -> Data? in
            guard !renderOnly, let relay, !relay.isRetired, relay.scope == originScope,
                  let store, ObjectIdentifier(store) == originScope.storeIdentity else { return nil }
            let epoch = relay.detailsEpoch
            let stateBinding = Binding<CompanionHTMLThumbnailState>(
                get: { [weak relay] in relay?.htmlState ?? CompanionHTMLThumbnailState() },
                set: { [weak relay] next in
                    guard let relay, !relay.isRetired, relay.scope == originScope else { return }
                    relay.htmlState = next
                }
            )
            let rawKey = CompanionHTMLThumbnailState.rawKey(reference.id + ":" + String(dark))
            let expectedKeyRevision = CompanionHTMLThumbnailState.KeyRevision(
                reset: requestResetRevision,
                key: requestKeyRevisions[rawKey] ?? 0
            )
            return await CompanionHTMLThumbnailRequestPipeline.load(reference: reference, dark: dark,
                scope: scope.map(AnyHashable.init), state: stateBinding, revision: requestRevision,
                keyRevision: expectedKeyRevision,
                isCurrent: { [weak relay, weak store] in
                    guard let relay, !relay.isRetired, relay.scope == originScope,
                          let store, ObjectIdentifier(store) == originScope.storeIdentity else { return false }
                    return epoch == relay.detailsEpoch && store.richContentAvailable(for: originScope.target) &&
                        store.fileStatScope(for: originScope.target, rules: archiveLinkRules, sessionID: archiveSessionID) == scope
                }, read: { [weak relay, weak store] in
                    try? await CompanionReconnectWait.wait { [weak store] in
                        store?.host(for: originScope.target)?.connection.canOperate != false
                    }
                    guard !Task.isCancelled, let relay, !relay.isRetired, relay.scope == originScope,
                          let store, ObjectIdentifier(store) == originScope.storeIdentity else { return nil }
                    return try? await store.content(reference, target: originScope.target, fileLinkRules: archiveLinkRules, maximumFileBytes: CompanionHTMLThumbnail.maximumSourceBytes)
                }, didRead: { [weak relay] content in
                    guard let relay, !relay.isRetired, relay.scope == originScope, epoch == relay.detailsEpoch else { return }
                    if relay.rawDetails.count >= 24 { relay.rawDetails.removeAll() }
                    relay.rawDetails[CompanionRawPath(reference.id)] = .init(type: content.typeLabel, status: content.sizeLabel)
                }, siblings: reference.htmlDocumentPath.map { document in
                    .init(document: document, windows: rules.windows, resolve: { [weak store] in
                        guard let store else { throw CancellationError() }
                        return try await store.resolveLink($0, target: originScope.target)
                    }, read: { [weak store] in
                        guard let store else { throw CancellationError() }
                        return try await store.linkContent($0, target: originScope.target, maximumFileBytes: CompanionHTMLSiblingLimits.stylesheetBytes, admit: $1)
                    })
                }, readStylesheets: { [weak relay] paths in
                    guard let relay, !relay.isRetired, relay.scope == originScope else { return }
                    if relay.htmlStylesheets.count >= 256 { relay.htmlStylesheets.removeAll() }
                    relay.htmlStylesheets[reference.id + ":" + String(dark)] = Set(paths.map { ($0 as NSString).lastPathComponent })
                })
        }
        let cachedImageBytes: @MainActor (CompanionMessageImage) -> CompanionImageBytes? = { [weak relay, weak store] (image: CompanionMessageImage) -> CompanionImageBytes? in
            if renderOnly { return image.local }
            guard let relay, !relay.isRetired, relay.scope == originScope,
                  let store, ObjectIdentifier(store) == originScope.storeIdentity else { return image.local }
            return store.cachedImageBytes(image, target: originScope.target)
        }
        let loadImageBytes: @MainActor (CompanionMessageImage) async -> CompanionImageBytes? = { [weak relay, weak store] (image: CompanionMessageImage) async -> CompanionImageBytes? in
            if renderOnly { return image.local }
            guard let relay, !relay.isRetired, relay.scope == originScope,
                  let store, ObjectIdentifier(store) == originScope.storeIdentity else { return nil }
            return await store.imageBytes(image, target: originScope.target)
        }
        let cachedImage: @MainActor (CompanionMessageImage) -> Data? = { image in
            cachedImageBytes(image)?.data
        }
        let loadImage: @MainActor (CompanionMessageImage) async -> Data? = { image in
            await loadImageBytes(image)?.data
        }
        let computerName: String = store.hostMetadata(for: target)?.name ?? "Computer"
        let source = CompanionContentPresenter.ActionSource(
            storeIdentity: ObjectIdentifier(store),
            target: target,
            archiveLinkRules: archiveLinkRules,
            archiveSessionID: archiveSessionID,
            renderOnly: renderOnly
        )
        return CompanionContentPresenter(actionSource: source, richContentAvailable: store.richContentAvailable(for: target),
            fileLinkRules: rules, open: open, openGallery: openGallery,
            fileStats: store.confirmedRawFilePaths(in: scope), statScope: scope,
            statRevision: store.fileStatRevision(in: scope), requestStats: requestStats,
            rawDetails: relay.rawDetails, loadingDetailReferences: relay.loadingDetailReferences,
            hasHoistedDetailsLoader: !renderOnly, requestLoadDetails: requestLoadDetails, loadDetails: loadDetails,
            cachedHTMLThumbnail: cachedHTMLThumbnail, loadHTMLThumbnail: loadHTMLThumbnail,
            htmlReady: relay.htmlState.ready, htmlRevision: relay.htmlState.revision,
            htmlResetRevision: relay.htmlState.resetRevision, htmlKeyRevisions: relay.htmlState.keyRevisions,
            usesScopedHTMLKeyRevisions: true,
            computerName: computerName,
            cachedImage: cachedImage, loadImage: loadImage,
            cachedImageBytes: cachedImageBytes, loadImageBytes: loadImageBytes)
    }
    func body(content: Content) -> some View {
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordContentPreviews?(target)
        #endif
        let rules = archiveLinkRules ?? store.fileLinkRules(for: target)
        let scope = store.fileStatScope(for: target, rules: archiveLinkRules, sessionID: archiveSessionID)
        let relayScope = CompanionOpenURLRelay.Scope(
            storeIdentity: ObjectIdentifier(store),
            target: target,
            archiveSessionID: archiveSessionID,
            isArchive: archiveLinkRules != nil
        )
        let activeRelay = relayBox.relay(for: relayScope)
        @Bindable var relay = activeRelay
        activeRelay.update(
            store: store,
            archiveLinkRules: archiveLinkRules,
            rules: rules,
            openExternalURL: openExternalURL,
            rootPreview: rootPreview
        )
        // Chip tasks are keyed by this presenter's htmlRevision; their loads carry the same revision.
        let requestRevision = activeRelay.htmlState.revision
        let fullEventPresenter = Self.fullEventPresenter(relay: activeRelay, store: store, target: target)
        let presenter = Self.contentPresenter(
            relay: activeRelay,
            store: store,
            target: target,
            archiveLinkRules: archiveLinkRules,
            archiveSessionID: archiveSessionID,
            renderOnly: renderOnly,
            rules: rules,
            scope: scope,
            requestRevision: requestRevision
        )
        #if DEBUG
        if !renderOnly { presenterProbe?(target, presenter) }
        #endif
        return content
            .companionMarkdownBlockPreviews()
            .environment(\.companionFullEventPresenter, fullEventPresenter)
            .environment(\.companionContentPresenter, presenter)
            .modifier(CompanionStableOpenURLModifier(relay: activeRelay))
            #if DEBUG
            .overlay(alignment: .topTrailing) {
                if CompanionContentAcceptanceFixture.enabled && ProcessInfo.processInfo.arguments.contains("--companion-preview-file-stat") {
                    Button("Confirm sample file stat") { CompanionContentAcceptanceFixture.statReleased = true }
                        .padding(.top, 64).accessibilityIdentifier("fixture-release-file-stat")
                }
            }
            #endif
            .onChange(of: store.richContentAvailable(for: target)) { _, _ in invalidateDetails() }
            .onChange(of: rules) { _, _ in invalidateDetails() }
            .companionHTMLThumbnailScope(scope.map(AnyHashable.init), state: $relay.htmlState)
            .onChange(of: scope) { previous, current in
                // Navigation keeps cached sessions. Only replacing this snapshot's rules retires it.
                guard let previous, let current, previous.target == current.target,
                      previous.sessionID == current.sessionID, previous.rules != current.rules else { return }
                store.retireFileStatScope(previous)
            }
            .onChange(of: completedHTMLPaths) { previous, current in
                var keys: [String] = []
                for (event, paths) in current.paths where !CompanionConversationState.sameUTF8Paths(previous.paths[event], paths) {
                    let affected = paths + (previous.paths[event] ?? [])
                    for path in affected {
                        let name = (path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
                        if name.lowercased().hasSuffix(".css") {
                            keys += (relayBox.current?.htmlStylesheets ?? [:]).filter { $0.value.contains(name) }.map(\.key)
                        }
                        for reference in [CompanionContentReference.file(path), .link(path)] {
                            let rawID = CompanionRawPath(reference.id)
                            if relayBox.current?.rawDetails[rawID] != nil {
                                relayBox.current?.rawDetails.removeValue(forKey: rawID)
                            }
                            if ["html", "htm"].contains((reference.label as NSString).pathExtension.lowercased()) {
                                for dark in [false, true] {
                                    keys.append(reference.id + ":" + String(dark))
                                }
                            }
                        }
                    }
                }
                if !keys.isEmpty { relayBox.current?.htmlState.invalidate(keys) }
            }
            .onChange(of: target) { _, _ in invalidateDetails() }
            .onChange(of: store.hostMetadata(for: target)?.contentPermissionScope) { _, _ in invalidateDetails() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                relayBox.current?.clearDetails()
            }
            .sheet(item: $relay.fullEvent) { reference in
                CompanionFullEventReview(reference: reference, target: target, store: store)
            }
            .sheet(item: $relay.selection) { selection in
                let reference = selection.reference
                let sheetEpoch = activeRelay.detailsEpoch
                CompanionContentView(
                    reference: reference,
                    store: store,
                    target: target,
                    archiveLinkRules: archiveLinkRules,
                    gallery: selection.gallery,
                    loaded: { await activeRelay.remember($0, for: reference, store: store, archiveLinkRules: archiveLinkRules, expectedScope: relayScope, expectedEpoch: sheetEpoch) }
                ) { activeRelay.selection = nil }
            }
    }
    private struct RawCompletedHTMLPaths: Equatable {
        let paths: [String: [String]]
        static func == (lhs: Self, rhs: Self) -> Bool {
            CompanionConversationState.sameUTF8PathMap(lhs.paths, rhs.paths)
        }
    }
    private var completedHTMLPaths: RawCompletedHTMLPaths {
        RawCompletedHTMLPaths(paths: store.conversationState(for: target).completedToolFilePaths)
    }
    private func invalidateDetails() {
        relayBox.current?.invalidateDetails()
        rootPreview?.dismissForTarget(target)
    }
}

private struct CompanionStatRequest: Hashable {
    var scope: CompanionFileStatScope?
    var paths: [CompanionRawPath]
    var revision: UInt64
}
/// Explicit taps only: no remote URL fetches, filesystem probing or media prefetch.
/// Nothing shows when the desktop can't serve content; the conversation shows one hint instead.
struct CompanionContentLinks: View {
    let references: [CompanionContentReference]
    /// Raw UTF-8 bytes of each reference id so canonically equal but byte-distinct file targets
    /// (e.g. NFC vs NFD) invalidate SwiftUI's field diff instead of short-circuiting on `String.==` (#1229).
    private let rawReferences: [CompanionRawPath]
    @Environment(\.companionContentPresenter) private var presenter
    init(references: [CompanionContentReference]) {
        self.references = references
        self.rawReferences = references.map { CompanionRawPath($0.id) }
    }
    var body: some View {
        #if DEBUG
        let _ = CompanionConversationBuildProbe.recordContentLinks?()
        #endif
        if let presenter {
            let offered = CompanionContentReference.offered(references, richContentAvailable: presenter.richContentAvailable,
                                                                          rules: presenter.fileLinkRules)
            let confirmed = offered.filter { $0.statConfirmed(confirmedPaths: presenter.fileStats, windows: presenter.fileLinkRules.windows) }
            if !offered.isEmpty {
                let paths = offered.flatMap { $0.statPaths(windows: presenter.fileLinkRules.windows) }
                let rawPaths = paths.map(CompanionRawPath.init)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(confirmed, id: \.rawPathKey) { reference in
                        CompanionContentChip(reference: reference, presenter: presenter, confirmed: confirmed)
                    }
                }
                // Only materialized timeline rows request metadata. Pending paths add no AX nodes.
                .accessibilityHidden(confirmed.isEmpty)
                .task(id: CompanionStatRequest(scope: presenter.statScope, paths: rawPaths, revision: presenter.statRevision)) {
                    guard presenter.statScope != nil, !paths.isEmpty else { return }
                    await presenter.requestStats(paths)
                }
            }
        }
    }
}

private extension CompanionContentReference {
    var rawPathKey: CompanionRawPath { CompanionRawPath(id) }
    /// The HTML file whose folder holds its siblings; nil for pictures, which have none.
    var htmlDocumentPath: String? {
        switch markdownLineTarget?.reference ?? self {
        case .file(let path), .link(let path): path
        case .image, .localImage: nil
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

struct CompanionContentView: View {
    let reference: CompanionContentReference
    let store: CompanionStore
    let target: CompanionTarget
    let archiveLinkRules: CompanionFileLinkRules?
    var gallery: CompanionImageGalleryRequest? = nil
    let loaded: @MainActor (CompanionContent) async -> Void
    let close: () -> Void
    var body: some View {
        NavigationStack {
            if let request = gallery {
                CompanionImageGalleryView(request: request, close: close) { page in
                    if request.relay?.isCurrent(request, store: store) == true {
                        let item = request.gallery.references[page.index]
                        CompanionContentPage(source: .reference(item), store: store, target: target,
                            archiveLinkRules: archiveLinkRules, galleryPage: page, loaded: { content in
                                await request.relay?.remember(content, for: item, store: store,
                                    archiveLinkRules: archiveLinkRules, expectedEpoch: request.epoch)
                            }, close: close)
                    } else {
                        ContentUnavailableView("Preview expired", systemImage: "lock",
                            description: Text("Open the image again from the conversation."))
                            .modifier(CompanionPreviewChrome(page: page, title: "Image", zoomed: false, close: close))
                    }
                }
            } else {
                CompanionContentPage(source: .reference(reference), store: store, target: target,
                    archiveLinkRules: archiveLinkRules, loaded: { await loaded($0) }, close: close)
                    .id(reference)
            }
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
    let archiveLinkRules: CompanionFileLinkRules?
    var galleryPage: CompanionGalleryPage? = nil
    /// Shared by an HTML page and the HTML pages opened from it, so each takes over from the last without a warning.
    var htmlOwner: UUID? = nil
    private var currentScope: Bool {
        guard let request = galleryPage?.request else { return true }
        return request.relay?.isCurrent(request, store: store) == true
    }
    let loaded: @MainActor (CompanionContent) async -> Void
    let close: () -> Void
    private var reference: CompanionContentReference {
        switch source { case .reference(let reference): reference; case .entry(let path): .link(path) }
    }
    @State private var content: CompanionContent?
    @State private var image: UIImage?
    @State private var imageMetadata: CompanionImageMetadata?
    @State private var imageZoomScale: Double = CompanionImageZoomMath.minimumZoomScale
    @State private var htmlZoomScale: Double = CompanionHTMLZoom.minimumScale
    @State private var zoomResetToken = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showingImageDetails = false
    @State private var showsCheckerboard = false
    @State private var savingToPhotos = false
    @State private var savedToPhotos = false
    @State private var photoSaveError: String?
    @State private var photoConfirmationTask: Task<Void, Never>?
    @State private var pdf: PDFDocument?
    @State private var error: String?
    @State private var player: AVPlayer?
    /// Owns the player and its protected temporary file until the page itself goes away (#1032).
    @State private var playback = CompanionMediaPlayback()
    @Environment(\.companionMediaLoadProbe) private var probe
    @State private var loading = false
    @State private var linkError: CompanionLinkError?
    @State private var loadID = UUID()
    @State private var loadedSource: Source?
    @State private var pendingSave: PendingSave?
    @State private var activeSheet: PreviewSheet?
    @State private var exportError: String?
    /// A file beside this HTML page, opened from a link in it.
    @State private var openSibling: String?
    @State private var ownHTMLOwner = UUID()

    private enum PendingSave: Sendable {
        case artifact(CompanionArtifactExport)
        case file(CompanionFileExport)

        var filename: String {
            switch self {
            case .artifact(let artifact): artifact.filename
            case .file(let file): file.filename
            }
        }

        var contentType: UTType {
            switch self {
            case .artifact(let artifact): artifact.contentType
            case .file(let file): file.saveContentType
            }
        }
    }

    /// One exporter for the page. Each document still checks its own exact writable type.
    private struct PreviewDocument: FileDocument {
        static var readableContentTypes: [UTType] { CompanionFileExport.supportedContentTypes }
        static var writableContentTypes: [UTType] { CompanionFileExport.supportedContentTypes }
        private let document: any FileDocument

        init(_ save: PendingSave) {
            switch save {
            case .artifact(let artifact): document = CompanionArtifactDocument(artifact: artifact)
            case .file(let file): document = CompanionFileExportDocument(file: file)
            }
        }

        init(configuration: ReadConfiguration) throws {
            document = try CompanionFileExportDocument(configuration: configuration)
        }

        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            try document.fileWrapper(configuration: configuration)
        }
    }

    private enum PreviewSheet: Identifiable {
        case shareArtifact(CompanionArtifactExport)
        case shareFile(CompanionFileExport)
        case quickLook(CompanionFileExport)

        var id: UUID {
            switch self {
            case .shareArtifact(let artifact): artifact.id
            case .shareFile(let file), .quickLook(let file): file.id
            }
        }
    }

    private var compactHTML: Bool {
        guard let content else { return false }
        return content.permitsScriptedHTML && CompanionHTMLPreviewPolicy.enabled && CompanionHTMLPreviewPolicy.isHTML(content)
    }
    private var isSVGPreview: Bool {
        guard let content, !content.tooLarge, content.folder == nil, content.zipListing == nil else { return false }
        return content.kind != "pdf" && content.mimeType == "image/svg+xml" && content.bytes != nil
    }
    private var isVisualPreview: Bool {
        error == nil && (image != nil || isSVGPreview)
    }
    private var imageAccessibilityLabel: String {
        if case .localImage = reference { return "Image you sent" }
        return "Chat image from your computer"
    }
    private var zoomLabel: String? {
        if let label = CompanionImageZoomMath.zoomBadgeLabel(for: imageZoomScale) { return label }
        // Even a slight pinch above 1.01 locks paging. Keep Reset reachable.
        guard galleryPage != nil, imageZoomScale > CompanionImageZoomMath.zoomedThreshold else { return nil }
        return String(format: "%.2f×", imageZoomScale)
    }
    private var originLabel: String {
        "\(store.hostMetadata(for: target)?.name ?? "Computer") • \(store.agent(for: target)?.name ?? target.agentID)"
    }
    private func canExport(_ content: CompanionContent) -> Bool {
        loadedSource == source && !content.tooLarge && !content.truncated && content.bytes != nil
    }
    private func metadataLine(for content: CompanionContent) -> String {
        if player != nil, playback.owner == AnyHashable(source), let payload = try? CompanionMediaPreview.payload(content) {
            return CompanionFilePreview.mediaSummary(payload)
        }
        return "\(content.typeLabel) • \(content.sizeLabel)"
    }
    private var compactGallery: Bool {
        galleryPage != nil && (dynamicTypeSize.isAccessibilitySize || verticalSizeClass == .compact)
    }
    private var imageNotice: String? {
        if image != nil, case .localImage = reference {
            return "This is the processed image you sent. The original photo isn't available here."
        }
        if isSVGPreview { return "SVG preview • scripts and external resources are blocked" }
        return nil
    }
    @ViewBuilder private func visualMetadataBar(for content: CompanionContent, height: CGFloat) -> some View {
        let summary = CompanionImageZoomMath.summaryLine(
            metadata: image != nil ? imageMetadata : nil,
            fallbackType: isSVGPreview ? "SVG" : content.typeLabel,
            sizeLabel: content.sizeLabel
        )
        HStack(alignment: .center, spacing: 8) {
            if compactGallery {
                Button {
                    showingImageDetails.toggle()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("Info", systemImage: "info.circle").fixedSize()
                        Image(systemName: "info.circle")
                    }
                    .font(.caption)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(showingImageDetails ? "Hide image details" : "Show image details")
                .accessibilityIdentifier("companion-gallery-info")
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary)
                        .font(.caption)
                        .accessibilityIdentifier("companion-content-metadata")
                    Text(originLabel)
                        .font(.caption2)
                        .accessibilityIdentifier("companion-content-origin")
                }
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            // Zero-width hidden reference keeps bar height invariant across Dynamic Type sizes when the zoom pill appears or disappears.
            Text("8.0×")
                .font(.caption.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, 5)
                .frame(width: 0)
                .clipped()
                .hidden()
                .accessibilityHidden(true)
            if image != nil || galleryPage != nil, let zoomLabel {
                Button {
                    if galleryPage == nil || reduceMotion || UIAccessibility.isReduceMotionEnabled {
                        imageZoomScale = CompanionImageZoomMath.minimumZoomScale
                    }
                    zoomResetToken &+= 1
                } label: {
                    Text(zoomLabel)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.thinMaterial, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset zoom, \(zoomLabel)")
                .accessibilityIdentifier("companion-image-zoom-reset")
            }
            Button {
                showsCheckerboard.toggle()
            } label: {
                Image(systemName: showsCheckerboard ? "checkerboard.rectangle" : "square")
                    .font(.subheadline)
                    .dynamicTypeSize(...(compactGallery ? DynamicTypeSize.xxxLarge : .accessibility5))
                    .frame(width: 32, height: 32)
                    .background(.thinMaterial, in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showsCheckerboard ? "Checkerboard background" : "Adaptive background")
            .accessibilityHint("Switches between checkerboard and plain background")
            .accessibilityIdentifier("companion-image-backdrop-toggle")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 2)
        if compactGallery, showingImageDetails {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(content.name).fontWeight(.medium)
                    Text(summary).accessibilityIdentifier("companion-content-metadata")
                    Text(originLabel).accessibilityIdentifier("companion-content-origin")
                    if let imageNotice { Text(imageNotice) }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
            }
            .frame(maxHeight: height * 0.4)
            .accessibilityIdentifier("companion-gallery-details")
        }
    }
    @ViewBuilder private func imageActions(_ image: UIImage, content: CompanionContent) -> some View {
        Button {
            if let gif = CompanionAnimatedImage.pasteboardGIF(for: image, original: content.bytes) {
                UIPasteboard.general.setData(gif, forPasteboardType: UTType.gif.identifier)
            } else {
                UIPasteboard.general.image = image
            }
        } label: {
            Label("Copy image", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
        }
        if canExport(content) {
            Button {
                Task { await saveToPhotos(content) }
            } label: {
                Label(savedToPhotos ? "Saved" : "Save to Photos",
                      systemImage: savedToPhotos ? "checkmark" : "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .disabled(savingToPhotos)
            .accessibilityIdentifier("companion-save-to-photos")
        }
    }

    @ViewBuilder private var exportActions: some View {
        Button {
            prepareExport(sharing: false)
        } label: {
            Label("Save to Files", systemImage: "folder.badge.plus").frame(maxWidth: .infinity)
        }
        Button {
            prepareExport(sharing: true)
        } label: {
            Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func visualActionBar(for content: CompanionContent) -> some View {
        let exportable = canExport(content) && content.kind == "image"
        VStack(alignment: .leading, spacing: 8) {
            if galleryPage != nil {
                HStack(spacing: 4) {
                    if let image { imageActions(image, content: content) }
                    if exportable {
                        if image != nil {
                            Button { presentFile(.quickLook) } label: {
                                Label("Quick Look", systemImage: "eye").frame(maxWidth: .infinity)
                            }
                        }
                        exportActions
                    }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(CompanionGalleryActionStyle())
            } else if let image {
                HStack(spacing: 8) { imageActions(image, content: content) }.buttonStyle(.bordered)
                if exportable {
                    HStack(spacing: 8) { exportActions }.buttonStyle(.bordered)
                }
            }
            if !compactGallery, let imageNotice {
                Text(imageNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isSVGPreview, galleryPage == nil, exportable {
                    HStack(spacing: 8) { exportActions }.buttonStyle(.bordered)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }
    /// The same desktop route and access checks as opening this page's own file.
    private var htmlSiblings: CompanionHTMLSiblingSource? {
        let document: String
        switch source {
        case .entry(let path): document = path
        case .reference(let reference):
            guard let path = reference.htmlDocumentPath else { return nil }
            document = path
        }
        return .init(document: document, windows: (archiveLinkRules ?? store.fileLinkRules(for: target)).windows,
                     resolve: { [store, target] in try await store.resolveLink($0, target: target) },
                     read: { [store, target] in try await store.linkContent($0, target: target, htmlSibling: true, admit: $1) })
    }
    @ViewBuilder private func textPreview(_ text: String, for content: CompanionContent) -> some View {
        if CompanionMarkdownFilePreview.isMarkdown(content) {
            CompanionMarkdownFileView(text: text, line: reference.markdownLineTarget?.line, truncated: content.truncated)
        } else if compactHTML {
            CompanionHTMLFileView(content: content, origin: originLabel, onZoomScaleChange: { htmlZoomScale = $0 },
                                  siblings: htmlSiblings, owner: htmlOwner ?? ownHTMLOwner, openSibling: { openSibling = $0 },
                                  covered: openSibling.map { ["html", "htm"].contains(($0 as NSString).pathExtension.lowercased()) } ?? false,
                                  connected: { [weak store, target] in store?.host(for: target)?.connection.canOperate != false })
                .navigationDestination(item: $openSibling) { path in
                    CompanionContentPage(source: .entry(path), store: store, target: target, archiveLinkRules: archiveLinkRules,
                                         htmlOwner: htmlOwner ?? ownHTMLOwner, loaded: { _ in }, close: close)
                        .id(path)
                }
        } else if CompanionSyntaxPreview.isSupportedFileName(content.name) {
            CompanionStructuredFileView(content: content)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                CompanionSourceReader(source: text)
                if content.truncated { Text("Preview truncated by computer.").font(.caption).foregroundStyle(.secondary) }
                Button { UIPasteboard.general.string = text } label: {
                    Label(content.truncated ? "Copy partial source" : "Copy exact source", systemImage: "doc.on.doc")
                        .frame(minHeight: 44)
                }
            }
        }
    }

    // Split out of `body`, which took over a second to type-check as one expression.
    @ViewBuilder private func preview(of content: CompanionContent, width: CGFloat) -> some View {
        if let folder = content.folder {
            ScrollView { CompanionFolderList(listing: folder) { path in
                CompanionContentPage(source: .entry(path), store: store, target: target, archiveLinkRules: archiveLinkRules, loaded: { _ in }, close: close)
                    .id(path)
            } }
        } else if let listing = content.zipListing {
            CompanionZIPListingView(listing: listing)
        } else if content.kind == "folder" {
            Text("This folder can't be listed on this device. Open it on your computer.")
        } else if content.tooLarge {
            Text("This file exceeds a preview size or image-dimension limit. Open it on your computer.")
        } else if let image {
            CompanionZoomableImageView(
                image: image,
                inGallery: galleryPage != nil,
                pixelSize: imageMetadata?.pixelSize,
                showsCheckerboard: showsCheckerboard,
                imageAccessibilityLabel: imageAccessibilityLabel,
                resetToken: zoomResetToken,
                onZoomScaleChange: { scale in imageZoomScale = scale }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottomLeading) {
                if image.companionAnimationOmitted {
                    Label("Not animated", systemImage: "pause.circle")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.thinMaterial, in: Capsule())
                        .padding(12)
                        .accessibilityHidden(true)
                }
            }
            visualActionBar(for: content)
        } else if let pdf {
            CompanionPDFViewer(document: pdf, bytes: content.pdfBytes ?? Data())
                .frame(maxHeight: .infinity)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("companion-pdf-preview")
        } else if content.kind != "pdf", content.mimeType == "image/svg+xml", let bytes = content.bytes {
            // SVG is an image resource, never an executable document.
            if galleryPage != nil {
                CompanionZoomableImageView(image: nil, svg: bytes, inGallery: true, pixelSize: nil,
                    showsCheckerboard: showsCheckerboard, imageAccessibilityLabel: "SVG image preview",
                    resetToken: zoomResetToken, onZoomScaleChange: { imageZoomScale = $0 })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ZStack {
                    if showsCheckerboard {
                        CompanionCheckerboardBackdrop()
                    }
                    CompanionSVGImage(bytes: bytes)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            visualActionBar(for: content)
        } else if content.kind != "pdf", let text = content.text {
            textPreview(text, for: content)
                .toolbar {
                    // Leave the reader's full height available for text, tables and source controls.
                    if CompanionFilePreview.canOfferExport(content, sourceMatches: loadedSource == source) {
                        ToolbarItem(placement: .topBarTrailing) {
                            HStack(spacing: 0) {
                                Menu {
                                    Button("Share", systemImage: "square.and.arrow.up") { presentFile(.share) }
                                    Button("Save to Files", systemImage: "folder.badge.plus") { presentFile(.save) }
                                } label: {
                                    Image(systemName: "square.and.arrow.up")
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel("Export file")
                                .accessibilityIdentifier("companion-file-export")
                            }
                        }
                    }
                }
        } else if let player, playback.owner == AnyHashable(source) {
            VideoPlayer(player: player)
                .background(CompanionMediaRemovalGuard(playback: playback, player: player))
                .frame(maxHeight: content.kind == "audio" ? 160 : .infinity)
                .accessibilityIdentifier("companion-media-player")
            Text("Playback starts only when you press Play.").font(.caption).foregroundStyle(.secondary)
            if CompanionFilePreview.canOfferExport(content, sourceMatches: loadedSource == source) {
                CompanionFileExportBar(perform: presentFile)
            }
        } else if !loading, loadedSource == source {
            CompanionFallbackFileView(content: content, perform: presentFile)
        }
    }
    @ViewBuilder private func exportControls(for content: CompanionContent) -> some View {
        if !isVisualPreview, loadedSource == source, !content.tooLarge, !content.truncated, content.bytes != nil,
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
    private func finishExport(_ result: Result<URL, any Error>) {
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
    }

    @ViewBuilder private func sheetContent(_ sheet: PreviewSheet) -> some View {
        switch sheet {
        case .shareArtifact(let artifact):
            CompanionArtifactShareView(artifact: artifact, completed: finishSharing)
                .companionSheetChrome(kind: .system, size: .compact)
        case .shareFile(let file):
            CompanionFileShareView(file: file, completed: finishSharing)
                .companionSheetChrome(kind: .system, size: .compact)
        case .quickLook(let file):
            NavigationStack {
                CompanionQuickLookController(file: file)
                    .navigationTitle(file.filename)
                    .navigationBarTitleDisplayMode(.inline)
                    .companionSheetChrome(kind: .readOnly)
            }
        }
    }

    private func finishSharing(_ error: String?) {
        activeSheet = nil
        exportError = error
    }

    var body: some View {
        // Typed arguments: left to inference, this modifier chain took over a second to type-check.
        let title: String = content?.name ?? (galleryPage == nil ? "Computer preview" : "Image")
        // SwiftUI may clear the presentation binding before delivering the save result.
        let save = pendingSave
        let document = save.map(PreviewDocument.init)
        let showsExportError = Binding<Bool>(get: { () -> Bool in exportError != nil },
                                             set: { (shown: Bool) -> Void in if !shown { exportError = nil } })
        let exportMessage: String = exportError ?? ""
        let showsPhotoSaveError = Binding<Bool>(get: { () -> Bool in photoSaveError != nil },
                                                set: { (shown: Bool) -> Void in if !shown { photoSaveError = nil } })
        let photoSaveMessage: String = photoSaveError ?? ""
        let edgeToEdge: Bool = compactHTML || isVisualPreview
        return GeometryReader { geometry in
            VStack(alignment: .leading, spacing: isVisualPreview ? 0 : 16) {
                if loading { CompanionHostLoadingView("Loading from your computer…", store: store, hostID: target.hostID) }
                if let linkError {
                    switch linkError {
                    case .missing:
                        ContentUnavailableView(linkError.localizedDescription, systemImage: "questionmark.folder",
                                               description: Text("Your computer has no file at this path. It may have moved or been deleted, or this text wasn't a file name."))
                            .accessibilityIdentifier("companion-link-missing")
                    case .notAllowed:
                        ContentUnavailableView(linkError.localizedDescription, systemImage: "lock",
                                               description: Text("The target may be unreadable, unsupported, or outside shared locations. Open it on your computer to check."))
                            .accessibilityIdentifier("companion-link-not-allowed")
                    }
                }
                if let content, !compactHTML {
                    if isVisualPreview {
                        visualMetadataBar(for: content, height: geometry.size.height)
                    } else {
                        Text(metadataLine(for: content))
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("companion-content-metadata")
                        Text(originLabel)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            .accessibilityIdentifier("companion-content-origin")
                    }
                }
                if let error {
                    ContentUnavailableView("Preview unavailable", systemImage: "doc.questionmark", description: Text(error))
                    Button("Try again") { Task { await load() } }.frame(maxWidth: .infinity)
                }
                if let content, error == nil {
                    preview(of: content, width: geometry.size.width)
                    exportControls(for: content)
                }
            }.padding(edgeToEdge ? 0 : 20).frame(maxWidth: isVisualPreview ? .infinity : 900).frame(maxWidth: .infinity).frame(height: geometry.size.height)
        }
        .privacySensitive()
        .modifier(CompanionPreviewChrome(page: galleryPage, title: title,
            zoomed: CompanionFilePreview.shouldDisableInteractiveDismiss(
                imageZoomScale: imageZoomScale, htmlZoomScale: htmlZoomScale), close: close))
        .task(id: galleryPage?.selected == false ? nil : source) {
            if galleryPage?.selected != false, loadedSource != source { await load() }
        }
        .fileExporter(isPresented: $pendingSave.isPresent(), document: document,
                      contentType: save?.contentType ?? .data, defaultFilename: save?.filename) { result in
            switch save {
            case .artifact:
                finishExport(result)
            case .file:
                if case .failure(let error) = result {
                    exportError = CompanionFileExport.failureMessage(error)
                }
            case nil:
                break
            }
        }
        .sheet(item: $activeSheet, content: sheetContent)
        .alert("Couldn't export this file", isPresented: showsExportError) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: { Text(exportMessage) }
        .alert("Couldn't save to Photos", isPresented: showsPhotoSaveError) {
            Button("OK", role: .cancel) { photoSaveError = nil }
        } message: { Text(photoSaveMessage) }
        .onDisappear {
            // Keep the source mounted while a system presentation covers this page.
            guard pendingSave == nil, !savingToPhotos, activeSheet == nil, openSibling == nil else { return }
            photoConfirmationTask?.cancel()
            photoConfirmationTask = nil
            // A cover (the player's own full screen, a system sheet) also fires onDisappear. Tearing media
            // down here blanked the player and rebuilt it at 0, paused, with a re-fetch (#1032).
            // Mounted-player dismantle explicitly clears matching playback; the owner's deinit is a fallback.
            guard player == nil else { return }
            // A read or decode still running ends stale, so the page must be free to load again when it returns.
            // What it already set goes too: a picture still being decoded would read as a format this device can't
            // show. A finished page keeps its content, because a folder's links are what show the page pushed from it.
            if loading || galleryPage != nil { content = nil }
            if galleryPage != nil { image = nil; imageMetadata = nil }
            loadID = UUID(); loading = false; loadedSource = nil; pdf = nil; clearPlayback()
        }
    }

    private func saveToPhotos(_ content: CompanionContent) async {
        guard !savingToPhotos else { return }
        guard canExport(content), let bytes = content.bytes, !bytes.isEmpty else {
            photoSaveError = "The complete image isn't available to save to Photos."
            return
        }
        let currentLoadID = loadID
        savingToPhotos = true
        defer { savingToPhotos = false }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard loadID == currentLoadID else { return }
        switch status {
        case .authorized, .limited:
            do {
                let artifact = try? CompanionArtifactExport(content: content)
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    if let artifact {
                        options.originalFilename = artifact.filename
                        options.uniformTypeIdentifier = artifact.contentType.identifier
                    }
                    request.addResource(with: .photo, data: bytes, options: options)
                }
                guard loadID == currentLoadID else { return }
                savedToPhotos = true
                photoConfirmationTask?.cancel()
                photoConfirmationTask = Task {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, loadID == currentLoadID else { return }
                    savedToPhotos = false
                }
            } catch {
                guard loadID == currentLoadID else { return }
                photoSaveError = error.localizedDescription
            }
        case .denied:
            photoSaveError = "Allow Photos access for Clubhouse Go in Settings to save images to your library."
        case .restricted:
            photoSaveError = "Saving to Photos is restricted on this device."
        case .notDetermined:
            photoSaveError = "Photos access wasn't granted. Try again to save this image."
        @unknown default:
            photoSaveError = "Photos access isn't available on this device."
        }
    }

    private func presentFile(_ action: CompanionFileAction) {
        guard loadedSource == source, let content else { return }
        do {
            let file = try CompanionFileExport(content: content)
            switch action {
            case .share: activeSheet = .shareFile(file)
            case .save: pendingSave = .file(file)
            case .quickLook: activeSheet = .quickLook(file)
            }
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func prepareExport(sharing: Bool) {
        do {
            guard loadedSource == source, let content else {
                throw CompanionContentError.unavailable("Wait for this file to finish loading before saving or sharing.")
            }
            let artifact = try CompanionArtifactExport(content: content)
            if sharing { activeSheet = .shareArtifact(artifact) } else { pendingSave = .artifact(artifact) }
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func load() async {
        guard (!loading || galleryPage != nil), galleryPage?.selected != false, currentScope else { return }
        let id = UUID(); loadID = id
        loading = true; error = nil; linkError = nil; content = nil; image = nil; imageMetadata = nil
        imageZoomScale = CompanionImageZoomMath.minimumZoomScale; showsCheckerboard = false
        htmlZoomScale = CompanionHTMLZoom.minimumScale
        savingToPhotos = false; savedToPhotos = false; photoSaveError = nil; photoConfirmationTask?.cancel(); photoConfirmationTask = nil
        pdf = nil; loadedSource = nil; clearPlayback()
        pendingSave = nil; activeSheet = nil; exportError = nil
        defer { if loadID == id { loading = false } }
        var ownFile: URL?
        do {
            let value = switch source {
            case .reference(let reference): try await store.content(reference, target: target, fileLinkRules: archiveLinkRules)
            case .entry(let path): try await store.linkContent(path, target: target)
            }
            guard !Task.isCancelled, loadID == id, currentScope else { return }
            if galleryPage != nil {
                // A file can move or change kind between stat and tap. Never spin
                // up another document viewer or player inside an image page.
                guard !value.tooLarge, !value.truncated,
                      max(value.size ?? 0, value.bytes?.count ?? 0) <= CompanionContent.maximumPreviewBytes else {
                    throw CompanionContentError.unavailable("This image exceeds the preview limit. Open it on your computer.")
                }
                guard value.folder == nil, value.zipListing == nil, value.kind != "pdf",
                      value.kind == "image" || value.mimeType == "image/svg+xml",
                      let bytes = value.bytes, !bytes.isEmpty else {
                    throw CompanionContentError.unavailable("This file isn't available as an image.")
                }
            }
            // Publish a gallery page only once its decode has completed. A
            // cancelled swipe back during decode must be able to start again.
            if galleryPage == nil {
                content = value
                loadedSource = source
            }
            await loaded(value)
            guard !Task.isCancelled, loadID == id, currentScope else { return }
            if value.kind == "image", value.mimeType != "image/svg+xml", let bytes = value.bytes {
                let result = await Task.detached(priority: .userInitiated) { () -> (image: UIImage?, metadata: CompanionImageMetadata?) in
                    let metadata = CompanionImageMetadata.extract(from: bytes)
                    let decoded = CompanionImageThumbnail.decode(bytes, maxPixelSize: 4096)
                    return (decoded, metadata)
                }.value
                guard !Task.isCancelled, loadID == id, currentScope else { return }
                guard let decoded = result.image else { throw CompanionServiceError.unavailable("The image cannot be decoded safely.") }
                image = decoded
                imageMetadata = result.metadata
                showsCheckerboard = result.metadata?.hasAlpha ?? false
            } else if value.kind != "pdf", value.mimeType == "image/svg+xml", value.bytes != nil {
                showsCheckerboard = true
            } else if value.kind == "pdf" {
                pdf = try CompanionPDFPreview.document(for: value)
            } else if ["audio", "video"].contains(value.kind) {
                let payload = try CompanionMediaPreview.payload(value)
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("clubhouse-preview-" + UUID().uuidString).appendingPathExtension(payload.fileExtension)
                try payload.bytes.write(to: file, options: [.atomic, .completeFileProtection])
                ownFile = file
                playback.adopt(file: file)
                await probe?.created(file)
                // Only local, complete bytes. No playlists, external references or network fallback.
                let asset = AVURLAsset(url: file, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
                guard try await asset.load(.isPlayable) else {
                    throw CompanionContentError.unavailable("This media codec can't be played on this device. Open it on your computer.")
                }
                // A stale load removes only its own file, never a newer load's.
                guard !Task.isCancelled, loadID == id else { discard(file); probe?.finished(.stale(file)); return }
                let created = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                playback.adopt(player: created, for: source)
                player = created
                probe?.finished(.playable(file))

            }
            if galleryPage != nil {
                content = value
                loadedSource = source
            }
        } catch let error as CompanionLinkError {
            if let ownFile { discard(ownFile) }
            guard !Task.isCancelled, loadID == id else { if let ownFile { probe?.finished(.stale(ownFile)) }; return }
            content = nil; linkError = error
        } catch {
            if let ownFile { discard(ownFile) }
            guard !Task.isCancelled, loadID == id else { if let ownFile { probe?.finished(.stale(ownFile)) }; return }
            clearPlayback()
            self.error = error.localizedDescription
            probe?.finished(.failed(ownFile, error.localizedDescription))
        }
    }
    private func clearPlayback() {
        player = nil
        playback.clear()
    }
    /// Removes one load's temporary file; clears playback only if that file is still the current one.
    private func discard(_ file: URL) {
        if playback.file == file { clearPlayback() } else { try? FileManager.default.removeItem(at: file) }
    }
}

/// Test observation of one preview page's media load (#1032 review): when its temporary file exists, and how the
/// load ended. `created` is awaited, so a test can hold a load after its file is written. Absent in the app.
struct CompanionMediaLoadProbe {
    enum Outcome: Equatable { case playable(URL), failed(URL?, String), stale(URL) }
    var created: @MainActor (URL) async -> Void = { _ in }
    var finished: @MainActor (Outcome) -> Void = { _ in }
}

extension EnvironmentValues {
    @Entry var companionMediaLoadProbe: CompanionMediaLoadProbe? = nil
}

/// SwiftUI may retain State and defer its deinit after removal. Dismantling this player mount
/// explicitly clears matching playback, including branch/source replacement as well as dismissal.
/// Ordinary covers preserve the mount; native AVKit full-screen handoff remains device-unverified.
struct CompanionMediaRemovalGuard: UIViewRepresentable {
    let playback: CompanionMediaPlayback
    let player: AVPlayer
    func makeUIView(context: Context) -> CompanionMediaRemovalView { CompanionMediaRemovalView(playback: playback, player: player) }
    func updateUIView(_ view: CompanionMediaRemovalView, context: Context) { view.player = player }
    static func dismantleUIView(_ view: CompanionMediaRemovalView, coordinator: ()) {
        // An old source's removal must not tear down a newer source's player.
        if view.playback.player === view.player { view.playback.clear() }
        view.markRemoved()
    }
}

final class CompanionMediaRemovalView: UIView {
    let playback: CompanionMediaPlayback
    var player: AVPlayer
    private(set) var removed = false
    init(playback: CompanionMediaPlayback, player: AVPlayer) {
        self.playback = playback; self.player = player; super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    func markRemoved() { removed = true }
}

/// One preview page's media: its AVPlayer and protected temporary file. Cleared on reload, error or
/// source change or matching mounted-player dismantle, with deinit as a fallback.
final class CompanionMediaPlayback {
    private(set) var player: AVPlayer?
    private(set) var file: URL?
    /// The page source this player was created for; the view shows a player only for its own source.
    private(set) var owner: AnyHashable?
    func adopt(file: URL) { self.file = file }
    func adopt(player: AVPlayer, for owner: AnyHashable) { self.player = player; self.owner = owner }
    func clear() {
        Self.release(player, file)
        player = nil; owner = nil; file = nil
    }
    private static func release(_ player: AVPlayer?, _ file: URL?) {
        player?.pause(); player?.replaceCurrentItem(with: nil)
        if let file { try? FileManager.default.removeItem(at: file) }
    }
    // Never isolated deinit: iOS 26.0 aborts releasing one inside a task-local scope (#1129).
    nonisolated deinit {
        Task { @MainActor [player, file, owner] in
            Self.release(player, file)
            withExtendedLifetime(owner) {}
        }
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
        guard let document = PDFDocument(data: bytes) else { throw CompanionServiceError.unavailable("This PDF can't be opened on this device. Open it on your computer.") }
        // A locked document's properties can't be read until it's unlocked; the phone never asks for its password.
        guard !document.isLocked else { throw CompanionServiceError.unavailable("This PDF is password-protected. Open it on your computer.") }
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

struct CompanionSVGImage: UIViewRepresentable {
    let bytes: Data
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView { Self.makeWebView() }
    static func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.accessibilityLabel = "SVG image preview"
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.loadedBytes != bytes else { return }
        context.coordinator.loadedBytes = bytes
        Self.load(bytes, in: view)
    }
    static func load(_ bytes: Data, in view: WKWebView) {
        let html = "<meta name='viewport' content='width=device-width, initial-scale=1.0, minimum-scale=1.0, maximum-scale=8.0, user-scalable=yes'><meta http-equiv='Content-Security-Policy' content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'none'; connect-src 'none'; frame-src 'none'; base-uri 'none'\"><style>html,body{margin:0;padding:0;width:100%;height:100%;background:transparent;display:flex;align-items:center;justify-content:center}img{width:100%;height:100%;object-fit:contain;display:block}</style><img alt='Chat image' src='data:image/svg+xml;base64,\(bytes.base64EncodedString())'>"
        view.loadHTMLString(html, baseURL: nil)
    }
    final class Coordinator {
        var loadedBytes: Data? = nil
        nonisolated deinit {}
    }
}
