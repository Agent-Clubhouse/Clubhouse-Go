import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite @MainActor struct CompanionAppearanceCacheTests {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "appearance-\(UUID())")! }

    @Test func coldLaunchRestoresOnlyAppearanceAndSeparatesDesktops() throws {
        let defaults = self.defaults()
        let cache = CompanionAppearanceCache(defaults: defaults)
        var theme = CompanionDesktopTheme.clubhouse
        theme.name = "Sample blue"; theme.accent = .init(hex: "#2244dd")!
        let icon = CompanionIconReference.inline(host: "sample-a", kind: .agent, id: "agent", data: Data([1, 2, 3]))
        cache.remember(hostID: "sample-a", theme: theme, icons: .init(agents: ["agent": icon]))
        cache.remember(hostID: "sample-b", theme: .clubhouse, icons: .init())
        let restored = CompanionAppearanceCache(defaults: defaults).read()
        #expect(restored["sample-a"]?.theme == theme)
        #expect(restored["sample-a"]?.icons.agents["agent"] == icon)
        #expect(restored["sample-b"]?.icons.agents.isEmpty == true)
        let encoded = try #require(defaults.data(forKey: CompanionAppearanceCache.key))
        let text = String(decoding: encoded, as: UTF8.self)
        for field in ["messages", "transcript", "sessionID", "capabilities", "token", "connection"] { #expect(!text.contains("\"\(field)\"")) }
    }

    @Test func removalAndExplicitEmptyIconsReplaceOldAppearance() {
        let cache = CompanionAppearanceCache(defaults: defaults())
        let icon = CompanionIconReference.inline(host: "sample", kind: .agent, id: "a", data: Data([1]))
        cache.remember(hostID: "sample", theme: .clubhouse, icons: .init(agents: ["a": icon]))
        cache.remember(hostID: "sample", theme: .clubhouse, icons: .init())
        #expect(cache.read()["sample"]?.icons.agents.isEmpty == true)
        cache.remove(hostID: "sample")
        #expect(cache.read().isEmpty)
    }

    @Test func corruptDataAndForeignIconReferencesCannotRestore() {
        let defaults = self.defaults(); defaults.set(Data("broken".utf8), forKey: CompanionAppearanceCache.key)
        let cache = CompanionAppearanceCache(defaults: defaults)
        #expect(cache.read().isEmpty)
        let foreign = CompanionIconReference.inline(host: "other", kind: .agent, id: "a", data: Data([1]))
        cache.remember(hostID: "sample", theme: .clubhouse, icons: .init(agents: ["a": foreign]))
        #expect(cache.read().isEmpty)
    }

    @Test func preferencesRestoreThemeBeforeAnyHostReportAndForgetRemovedPairings() {
        let defaults = self.defaults()
        let cache = CompanionAppearanceCache(defaults: defaults)
        var theme = CompanionDesktopTheme.clubhouse; theme.id = "sample-cached"
        cache.remember(hostID: "sample", theme: theme, icons: .init())
        let preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
        preferences.lastTab = .dispatcher; preferences.lastDispatcherHostID = "sample"
        #expect(preferences.sharedTheme(hosts: []).id == "sample-cached")
        let relaunched = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
        #expect(relaunched.sharedTheme(hosts: []).id == "sample-cached")
        relaunched.retainAppearance(on: [])
        #expect(relaunched.cachedAppearances.isEmpty)
        #expect(relaunched.sharedTheme(hosts: []).id == CompanionDesktopTheme.clubhouse.id)
    }

    @Test func coldIconReadUsesDiskWithoutReferencesOrNetwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = CompanionIconStore(directory: directory)
        let snapshot = AnnexEnvelope(type: "snapshot", payload: try #require(ContractFixtures.json("snapshot-icon-refs.json")["value"]))
        let catalog = await CompanionIconCatalog().applyingSnapshot(snapshot, usesReferences: true, host: "sample", store: writer)
        let key = try #require(catalog.agents["durable_chat"])
        let base64 = try #require(ContractFixtures.json("icon-route.json")["imageBase64"]?.string)
        let data = try #require(Data(base64Encoded: base64))
        #expect(await writer.insert(data, for: key))
        let relaunched = CompanionIconStore(directory: directory)
        await relaunched.setFetcher(for: "sample") { _, _ in
            Issue.record("Cached launch chrome must never fetch")
            throw CompanionServiceError.unavailable("No desktop connected")
        }
        #expect(await relaunched.cachedImage(for: key, points: 32) != nil)
        var missing = key; missing = .init(host: key.host, kind: key.kind, id: "missing", version: key.version, metadata: key.metadata)
        #expect(await relaunched.cachedImage(for: missing, points: 32) == nil)
        #expect(await relaunched.image(for: key, points: 32) == nil, "Normal metadata authorization remains gated on current references")
    }

    @Test func liveServiceHydratesOnlyChromeThenAuthoritativeSnapshotRefreshesAndClears() async throws {
        let cache = CompanionAppearanceCache(defaults: defaults())
        let hostID = LiveServiceHarness.hostID
        var theme = CompanionDesktopTheme.clubhouse; theme.id = "sample-last-theme"
        let key = CompanionIconReference.inline(host: hostID, kind: .agent, id: "agent", data: Data([1]))
        cache.remember(hostID: hostID, theme: theme, icons: .init(agents: ["agent": key]))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = await ScriptedAnnexTransport()
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: directory), appearanceCache: cache)
        let store = CompanionStore(service: service)
        let h = LiveServiceHarness(transport: transport, service: service, store: store)
        defer { h.stop() }
        store.start()
        await service.suspend()
        await service.register(.init(host: try LiveServiceHarness.trustedHost(), alias: "Sample desktop", transport: transport))
        try await h.waitUntil { h.host?.connection == .offline }
        #expect(h.host?.theme?.id == "sample-last-theme")
        #expect(h.host?.projects.isEmpty == true, "Appearance cache must never fabricate an agent/catalog")
        #expect(await transport.connectCount == 0)
        await service.resume()
        try await h.waitUntil { h.host?.connection == .connected }
        #expect(store.agent(for: h.target)?.icon == key, "First live catalog reuses the restored icon associations")
        await transport.emit(h.snapshotEvent([
            "theme": .object(["base": .string("#172020"), "text": .string("#ffffff"), "accent": .string("#008855")]),
            "iconRefs": .object(["agents": .object([:]), "projects": .object([:])])
        ]))
        try await h.waitUntil { cache.read()[hostID]?.theme.accent == CompanionRGB(hex: "#008855") && cache.read()[hostID]?.icons.agents.isEmpty == true }
        #expect(store.agent(for: h.target)?.icon == nil)
        service.remove(hostID: hostID)
        #expect(cache.read()[hostID] == nil)
    }

    @Test func unknownReferenceIconMapsPreserveCacheButExplicitEmptyMapsClearIt() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let icons = CompanionIconStore(directory: directory)
        let key = CompanionIconReference.inline(host: "sample", kind: .agent, id: "agent", data: Data([1]))
        let previous = CompanionIconCatalog(agents: ["agent": key])
        for value: AnnexJSON? in [nil, .null, .string("unavailable")] {
            var fields: [String: AnnexJSON] = [:]; fields["agents"] = value
            let kept = await previous.applyingSnapshot(.init(type: "snapshot", payload: .object(["iconRefs": .object(fields)])), usesReferences: true, host: "sample", store: icons)
            #expect(kept == previous)
        }
        let cleared = await previous.applyingSnapshot(.init(type: "snapshot", payload: .object(["iconRefs": .object(["agents": .object([:])])])), usesReferences: true, host: "sample", store: icons)
        #expect(cleared.agents.isEmpty)
    }

    @Test func unchangedAppearanceDoesNotRewriteDataAndPruningKeepsOtherHosts() {
        let defaults = self.defaults(), cache = CompanionAppearanceCache(defaults: self.defaults())
        let ownCache = CompanionAppearanceCache(defaults: defaults)
        ownCache.remember(hostID: "a", theme: .clubhouse, icons: .init())
        let before = defaults.data(forKey: CompanionAppearanceCache.key)
        ownCache.remember(hostID: "a", theme: .clubhouse, icons: .init())
        #expect(defaults.data(forKey: CompanionAppearanceCache.key) == before)
        ownCache.remove(hostID: "missing")
        ownCache.retain(hostIDs: ["a"])
        #expect(defaults.data(forKey: CompanionAppearanceCache.key) == before)
        cache.remember(hostID: "a", theme: .clubhouse, icons: .init())
        cache.remember(hostID: "b", theme: .clubhouse, icons: .init())
        cache.retain(hostIDs: ["b"])
        #expect(Set(cache.read().keys) == ["b"])
    }

    @Test func oversizedOrInvalidCachedPayloadsAreIgnored() throws {
        let defaults = self.defaults(), cache = CompanionAppearanceCache(defaults: self.defaults())
        let ownCache = CompanionAppearanceCache(defaults: defaults)
        defaults.set(Data(repeating: 0, count: CompanionAppearanceCache.byteLimit + 1), forKey: CompanionAppearanceCache.key)
        #expect(ownCache.storedData == nil && ownCache.read().isEmpty)
        let entry = CompanionHostAppearance(theme: .clubhouse, icons: .init(), updatedAt: .now)
        defaults.set(try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: (0..<17).map { ("host-\($0)", entry) })), forKey: CompanionAppearanceCache.key)
        #expect(ownCache.read().isEmpty)
        for invalid in ["", String(repeating: "a", count: 257)] { cache.remember(hostID: invalid, theme: .clubhouse, icons: .init()) }
        var theme = CompanionDesktopTheme.clubhouse
        theme.gradient = Array(repeating: .white, count: 17)
        cache.remember(hostID: "gradient", theme: theme, icons: .init())
        theme = .clubhouse; theme.name = String(repeating: "x", count: 1025)
        cache.remember(hostID: "name", theme: theme, icons: .init())
        theme = .clubhouse; theme.base.red = .infinity
        cache.remember(hostID: "nonfinite", theme: theme, icons: .init())
        #expect(cache.read().isEmpty)
    }

    @Test func iconBudgetAndMetadataValidationStayBounded() throws {
        let cache = CompanionAppearanceCache(defaults: defaults())
        let agents = Dictionary(uniqueKeysWithValues: (0..<300).map { n in
            let id = "agent-\(n)"
            return (id, CompanionIconReference.inline(host: "sample", kind: .agent, id: id, data: Data([1])))
        })
        cache.remember(hostID: "sample", theme: .clubhouse, icons: .init(agents: agents))
        #expect(cache.read()["sample"]?.icons.agents.count == 256)
        let invalid = try JSONDecoder().decode(CompanionIconMetadata.self, from: Data(#"{"type":"image/png","bytes":0,"width":1,"height":1}"#.utf8))
        let key = CompanionIconReference(host: "sample", kind: .agent, id: "a", version: String(repeating: "a", count: 64), metadata: invalid)
        for catalog in [CompanionIconCatalog(agents: ["a": key]), .init(projects: ["a": key]), .init(agents: ["wrong": key])] {
            cache.remember(hostID: "sample", theme: .clubhouse, icons: catalog)
            #expect(cache.read()["sample"]?.icons.agents.count == 256)
        }
    }

    @Test func boundsHostsAndDisabledSyntheticServicesDoNotPersist() {
        let cache = CompanionAppearanceCache(defaults: defaults())
        for n in 0..<20 { cache.remember(hostID: "sample-\(n)", theme: .clubhouse, icons: .init()) }
        #expect(cache.read().count == CompanionAppearanceCache.hostLimit)
        let disabled = CompanionAppearanceCache()
        disabled.remember(hostID: "sample", theme: .clubhouse, icons: .init())
        #expect(disabled.read().isEmpty)
    }
}
