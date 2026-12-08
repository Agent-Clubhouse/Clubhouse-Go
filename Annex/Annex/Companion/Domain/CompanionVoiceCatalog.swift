import Foundation
import Observation

// Voice settings (#1024, experimental): which voice service and which voice the NEXT call uses, plus a
// "Test this voice" intro. The computer owns the list; the phone hardcodes no providers, voices or capabilities.
//
// TODO(contract): shaped on a PROPOSED broker contract that isn't agreed yet:
//   GET /api/v1/mobile/voice/catalog → {providers: [{id, name, available, reason?}], voices: [{id, name, providerId}], defaultVoice}
//   POST /session gains an optional voiceId (behaviour for an unknown voice: TBD).
//   Voice preview is host-side and paid (one at a time, short cap, maybe desktop-only): the phone never asks for one.
// Until there's an exact doc and review, the live source is unavailable. The phone requests no catalog, shows
// no pickers and sends no voiceId. Only the DEBUG mock implements it.

nonisolated struct CompanionVoiceCatalog: Equatable, Sendable {
    struct Provider: Equatable, Sendable, Identifiable {
        let id: String
        let name: String
        let isAvailable: Bool
        /// Why it can't be used right now, in the computer's words.
        let unavailableReason: String?
    }
    struct Voice: Equatable, Sendable, Identifiable {
        let id: String
        let name: String
        let providerID: String
    }
    let providers: [Provider]
    let voices: [Voice]
    let defaultVoiceID: String?

    /// Providers this app never offers, whatever the computer lists. Copilot isn't offered for voice.
    static func isHidden(providerID: String) -> Bool { providerID.lowercased().contains("copilot") }

    var visibleProviders: [Provider] { providers.filter { !Self.isHidden(providerID: $0.id) } }
    func voices(for providerID: String) -> [Voice] {
        guard !Self.isHidden(providerID: providerID) else { return [] }
        return voices.filter { $0.providerID == providerID }
    }
    func voice(_ id: String?) -> Voice? {
        voices.first { $0.id == id && !Self.isHidden(providerID: $0.providerID) }
    }
}

/// Reads the computer's voice catalog over the paired connection.
protocol CompanionVoiceCatalogSource: AnyObject {
    /// False until the contract is agreed and the computer offers it. Nothing is requested while false.
    @MainActor var isAvailable: Bool { get }
    @MainActor func catalog(hostID: String) async throws -> CompanionVoiceCatalog
    /// "Test this voice": a short intro written from the Dispatcher's name and personality. DEBUG mock only;
    /// a real-provider test is a separate, paid, host-side dependency.
    @MainActor func testIntro(hostID: String, voiceID: String, dispatcherName: String, personality: String?) async throws -> String
}

@MainActor final class CompanionUnavailableVoiceCatalogSource: CompanionVoiceCatalogSource {
    nonisolated deinit {}
    var isAvailable: Bool { false }
    func catalog(hostID: String) async throws -> CompanionVoiceCatalog { .init(providers: [], voices: [], defaultVoiceID: nil) }
    func testIntro(hostID: String, voiceID: String, dispatcherName: String, personality: String?) async throws -> String {
        throw CompanionVoiceFailure.updateDesktop
    }
}

/// The experimental voice settings. Choices apply to the next call only, never to one in progress.
@MainActor @Observable final class CompanionVoiceSettingsModel {
    // ARC-only teardown: values plus a source reference; no tasks or observers; see docs/isolated-deinit.md.
    nonisolated deinit {}

    /// Inside the experimental gate's key space.
    static let providerKey = "companion.voice.prototype.provider"
    static let voiceKey = "companion.voice.prototype.voice"

    enum State: Equatable {
        case unavailable
        case loading
        case loaded(CompanionVoiceCatalog)
        case failed
    }
    enum Intro: Equatable { case idle, loading, ready(String), failed }

    private(set) var state: State = .unavailable
    private(set) var intro: Intro = .idle
    private(set) var providerID: String?
    private(set) var voiceID: String?

    private let source: any CompanionVoiceCatalogSource
    private let defaults: UserDefaults
    private var generation = 0

    init(source: any CompanionVoiceCatalogSource, defaults: UserDefaults = .standard) {
        self.source = source; self.defaults = defaults
        providerID = defaults.string(forKey: Self.providerKey)
        voiceID = defaults.string(forKey: Self.voiceKey)
    }

    var isAvailable: Bool { source.isAvailable }
    var catalog: CompanionVoiceCatalog? { if case .loaded(let catalog) = state { catalog } else { nil } }

    func load(hostID: String) async {
        guard source.isAvailable else { state = .unavailable; return }
        generation += 1
        let current = generation
        state = .loading
        do {
            let catalog = try await source.catalog(hostID: hostID)
            guard current == generation else { return }
            state = .loaded(catalog)
            reconcile(catalog)
        } catch {
            guard current == generation else { return }
            state = .failed
        }
    }

    func selectProvider(_ id: String) {
        guard let catalog, let provider = catalog.visibleProviders.first(where: { $0.id == id }), provider.isAvailable else { return }
        providerID = id
        defaults.set(id, forKey: Self.providerKey)
        if catalog.voice(voiceID)?.providerID != id { selectVoice(defaultVoice(for: id, in: catalog)?.id) }
        intro = .idle
    }

    func selectVoice(_ id: String?) {
        guard let catalog else { return }
        guard let id, let voice = catalog.voice(id), voice.providerID == providerID else {
            voiceID = nil; defaults.removeObject(forKey: Self.voiceKey); return
        }
        voiceID = voice.id
        defaults.set(voice.id, forKey: Self.voiceKey)
        intro = .idle
    }

    /// The voice the next call asks for: the chosen one if the computer still lists it, else its default.
    /// TODO(contract): not sent on the wire until POST /session's voiceId is agreed.
    var nextCallVoiceID: String? {
        guard let catalog else { return nil }
        if let chosen = catalog.voice(voiceID), chosen.providerID == providerID { return chosen.id }
        return catalog.voice(catalog.defaultVoiceID)?.id
    }

    func testVoice(hostID: String, dispatcherName: String, personality: String?) async {
        guard source.isAvailable, let voice = nextCallVoiceID else { return }
        let current = generation
        intro = .loading
        do {
            let text = try await source.testIntro(hostID: hostID, voiceID: voice, dispatcherName: dispatcherName, personality: personality)
            guard current == generation else { return }
            intro = .ready(text)
        } catch {
            guard current == generation else { return }
            intro = .failed
        }
    }

    /// Keeps saved choices only while the computer still lists them; never invents one it doesn't offer.
    private func reconcile(_ catalog: CompanionVoiceCatalog) {
        let providers = catalog.visibleProviders.filter(\.isAvailable)
        if !providers.contains(where: { $0.id == providerID }) {
            let fallback = catalog.voice(catalog.defaultVoiceID)?.providerID ?? providers.first?.id
            providerID = providers.contains(where: { $0.id == fallback }) ? fallback : providers.first?.id
        }
        if let chosen = catalog.voice(voiceID), chosen.providerID == providerID { return }
        voiceID = providerID.flatMap { defaultVoice(for: $0, in: catalog)?.id }
    }

    private func defaultVoice(for providerID: String, in catalog: CompanionVoiceCatalog) -> CompanionVoiceCatalog.Voice? {
        if let preferred = catalog.voice(catalog.defaultVoiceID), preferred.providerID == providerID { return preferred }
        return catalog.voices(for: providerID).first
    }
}
