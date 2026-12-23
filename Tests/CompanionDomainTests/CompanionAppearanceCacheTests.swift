import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite @MainActor struct CompanionAppearanceCacheTests {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "appearance-\(UUID())")! }

    @Test func coldLaunchRestoresOnlyAppearanceAndSeparatesDesktops() throws {
        let name = "appearance-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let cache = CompanionAppearanceCache(defaults: defaults)
        var theme = CompanionDesktopTheme.clubhouse
        theme.name = "Sample blue"; theme.accent = .init(hex: "#2244dd")!
        let icon = CompanionIconReference.inline(host: "sample-a", kind: .agent, id: "agent", data: Data([1, 2, 3]))
        cache.remember(hostID: "sample-a", theme: theme, icons: .init(agents: ["agent": icon]))
        cache.remember(hostID: "sample-b", theme: .clubhouse, icons: .init())
        let reopened = try #require(UserDefaults(suiteName: name))
        let restored = CompanionAppearanceCache(defaults: reopened).read()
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

    @Test func preferencesRestoreThemeBeforeAnyHostReportAndForgetRemovedPairings() throws {
        let name = "appearance-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let cache = CompanionAppearanceCache(defaults: defaults)
        var theme = CompanionDesktopTheme.clubhouse; theme.id = "sample-cached"
        cache.remember(hostID: "sample", theme: theme, icons: .init())
        let preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
        preferences.lastTab = .dispatcher; preferences.lastDispatcherHostID = "sample"
        #expect(preferences.sharedTheme(hosts: []).id == "sample-cached")
        let relaunched = CompanionPreferences(defaults: try #require(UserDefaults(suiteName: name)), systemDeviceName: "Sample phone")
        #expect(relaunched.sharedTheme(hosts: []).id == "sample-cached")
        relaunched.retainAppearance(on: [])
        #expect(relaunched.cachedAppearances.isEmpty)
        #expect(relaunched.sharedTheme(hosts: []).id == CompanionDesktopTheme.clubhouse.id)
    }

    @Test func coldIconReadUsesDiskWithoutReferencesOrNetwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = CompanionIconStore(directory: directory)
        let snapshot = AnnexEnvelope(type: "snapshot", payload: try ContractFixtures.json("snapshot-icon-refs.json")["value"])
        let catalog = await CompanionIconCatalog().applyingSnapshot(snapshot, host: "sample", store: writer)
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
        await service.register(.init(host: try LiveServiceHarness.trustedHost(), alias: "Sample computer", transport: transport))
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
        try await h.waitUntil {
            cache.read()[hostID]?.theme.accent == CompanionRGB(hex: "#008855")
                && cache.read()[hostID]?.icons.agents.isEmpty == true
                && store.agent(for: h.target)?.icon == nil
        }
        #expect(store.agent(for: h.target)?.icon == nil)
        service.remove(hostID: hostID)
        #expect(cache.read()[hostID] == nil)
    }

    @Test func rePairInvalidatesRetainedNavigationAndHydratedServiceBeforeAnyFreshSnapshot() async throws {
        let name = "appearance-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let cache = CompanionAppearanceCache(defaults: defaults)
        let hostID = LiveServiceHarness.hostID
        var seed = CompanionPreviewService.hosts(now: .now, dispatcher: true)[0]
        seed.id = hostID
        let target = CompanionTarget(hostID: hostID, projectID: CompanionDispatcher.defaultProjectID, agentID: "sample-dispatcher")
        let icon = CompanionIconReference.inline(host: hostID, kind: .agent, id: target.agentID, data: Data([1]))
        seed.dispatcher?.agent?.id = target; seed.dispatcher?.agent?.icon = icon
        seed.dispatcher?.agent?.color = "#224488"; seed.dispatcher?.agent?.emoji = "🌱"
        var theme = CompanionDesktopTheme.clubhouse; theme.id = "discarded-theme"
        let agentIcon = CompanionIconReference.inline(host: hostID, kind: .agent, id: "agent", data: Data([2]))
        cache.remember(hostID: hostID, theme: theme, icons: .init(agents: [target.agentID: icon, "agent": agentIcon]))
        let preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
        let desktop = try #require(CompanionDispatcherDesktop(host: seed))
        var otherSeed = seed; otherSeed.id = "other-desktop"
        otherSeed.dispatcher?.agent?.id = .init(hostID: otherSeed.id, projectID: target.projectID, agentID: target.agentID)
        otherSeed.dispatcher?.agent?.icon = nil
        let other = try #require(CompanionDispatcherDesktop(host: otherSeed))
        cache.remember(hostID: other.id, theme: .clubhouse, icons: .init())
        preferences.refreshAppearanceCache()
        let otherAppearance = preferences.cachedAppearances[other.id]
        preferences.dispatcherDesktops = [desktop, other]
        var navigation = CompanionNavigation(lastTab: .dispatcher, cached: [desktop, other], lastHostID: hostID, lastDispatcherHostID: hostID)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = await ScriptedAnnexTransport()
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: directory), appearanceCache: cache)
        let store = CompanionStore(service: service)
        let harness = LiveServiceHarness(transport: transport, service: service, store: store)
        defer { harness.stop() }
        store.start(); await service.suspend()
        let registration = AnnexTransportRegistry.Registration(host: try LiveServiceHarness.trustedHost(), alias: "Sample computer", transport: transport)
        await service.register(registration)
        try await harness.waitUntil { harness.host?.connection == .offline }
        #expect(harness.host?.theme?.id == "discarded-theme")
        service.clearAppearance(hostID: hostID)
        preferences.clearAppearance(hostID: hostID)
        // Even a stale write arriving before Root's observer cannot resurrect chrome on disk.
        preferences.dispatcherDesktops = navigation.dispatcherDesktops
        #expect(preferences.dispatcherDesktops?.first?.icon == nil)
        navigation.clearAppearance(on: preferences.clearedAppearanceHostIDs)
        await service.register(registration)
        try await harness.waitUntil { harness.host?.connection == .offline }
        navigation.update(hosts: store.hosts)
        preferences.dispatcherDesktops = navigation.dispatcherDesktops
        let current = try #require(navigation.dispatcherDesktops.first { $0.id == hostID })
        #expect(current.target == desktop.target && current.displayName == desktop.displayName)
        #expect(current.icon == nil && current.color == nil && current.emoji == nil)
        #expect(harness.host?.theme == nil)
        let fresh = CompanionPreferences(defaults: try #require(UserDefaults(suiteName: name)), systemDeviceName: "Sample phone")
        #expect(fresh.cachedAppearances[hostID] == nil)
        let reloaded = try #require(fresh.dispatcherDesktops?.first { $0.id == hostID })
        #expect(reloaded.target == desktop.target && reloaded.displayName == desktop.displayName)
        #expect(reloaded.icon == nil && reloaded.color == nil && reloaded.emoji == nil)
        #expect(await transport.connectCount == 0, "The replacement snapshot stays held")
        #expect(navigation.dispatcherDesktops.first { $0.id == other.id } == other)
        #expect(fresh.dispatcherDesktops?.first { $0.id == other.id } == other)
        #expect(fresh.cachedAppearances[other.id] == otherAppearance)
        await service.resume()
        try await harness.waitUntil { harness.host?.connection == .connected }
        #expect(store.agent(for: harness.target)?.icon == nil, "An unknown new icon map must not reuse the previous pairing's catalog")
        // An authoritative report re-enables appearance persistence for this host only.
        await transport.emit(harness.snapshotEvent([
            "theme": .object(["base": .string("#172020"), "text": .string("#ffffff"), "accent": .string("#008855")])
        ]))
        try await harness.waitUntil { cache.read()[hostID]?.theme.accent == CompanionRGB(hex: "#008855") }
        preferences.refreshAppearanceCache()
        #expect(!preferences.clearedAppearanceHostIDs.contains(hostID))
        #expect(preferences.dispatcherDesktops?.first { $0.id == hostID }?.icon == nil)
    }

    @Test func rePairClearsLiveSourceFacesThroughRESTRefreshAndThemeOnlyReport() async throws {
        let defaults = self.defaults()
        let preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = await ScriptedAnnexTransport()
        await transport.setFeature("dispatcher", .object(["version": .integer(1), "enabled": .bool(true), "flagOn": .bool(true), "projectId": .string("__dispatcher__"), "snapshotField": .string("dispatcher")]))
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: directory), appearanceCache: preferences.appearanceCache)
        let store = CompanionStore(service: service)
        let h = LiveServiceHarness(transport: transport, service: service, store: store)
        defer { h.stop() }
        store.start()
        let registration = AnnexTransportRegistry.Registration(host: try LiveServiceHarness.trustedHost(), alias: "Sample computer", transport: transport)
        await service.register(registration)
        try await h.waitUntil { h.host?.connection == .connected }
        let dispatcher: AnnexJSON = .object(["enabled": .bool(true), "flagOn": .bool(true), "projectId": .string("__dispatcher__"), "agent": .object(["id": .string("sample-dispatcher"), "name": .string("Sample Dispatcher"), "status": .string("idle"), "color": .string("cyan"), "emoji": .string("🌱")])])
        await transport.emit(h.snapshotEvent(["dispatcher": dispatcher, "quickAgents": .object(["project": .array([.object(["id": .string("quick"), "name": .string("Sample quick"), "kind": .string("quick"), "status": .string("running"), "color": .string("blue"), "emoji": .string("🌱")])])])]))
        try await h.waitUntil { h.host?.dispatcherAgent?.emoji == "🌱" && h.host?.allAgents.contains(where: { $0.id.agentID == "quick" && $0.emoji == "🌱" }) == true }
        let desktop = try #require(h.host.flatMap(CompanionDispatcherDesktop.init(host:)))
        preferences.dispatcherDesktops = [desktop]
        var navigation = CompanionNavigation(lastTab: .dispatcher, cached: [desktop], lastHostID: desktop.id, lastDispatcherHostID: desktop.id)
        service.clearAppearance(hostID: desktop.id); preferences.clearAppearance(hostID: desktop.id)
        navigation.clearAppearance(on: preferences.clearedAppearanceHostIDs)
        await service.register(registration)
        try await h.refreshCatalog()
        await transport.emit(.message(.init(type: "theme:changed", payload: .object(["base": .string("#172020"), "text": .string("#ffffff"), "accent": .string("#008855")]))))
        try await h.waitUntil { preferences.appearanceCache.read()[desktop.id]?.theme.accent == CompanionRGB(hex: "#008855") }
        preferences.refreshAppearanceCache()
        navigation.update(hosts: store.hosts)
        preferences.dispatcherDesktops = navigation.dispatcherDesktops
        let face = try #require(h.host?.dispatcherAgent)
        let quick = try #require(h.host?.allAgents.first { $0.id.agentID == "quick" })
        #expect(face.color == nil && face.emoji == nil && face.icon == nil)
        #expect(quick.color == nil && quick.emoji == nil && quick.icon == nil)
        #expect(face.id == desktop.target && face.displayName == desktop.displayName)
        #expect(quick.name == "Sample quick")
        #expect(navigation.dispatcherDesktops.first?.emoji == nil)
        let cold = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
        #expect(cold.dispatcherDesktops?.first?.emoji == nil && cold.dispatcherDesktops?.first?.color == nil)
        // A genuinely new identity report, rather than the pre-pair object, is allowed through.
        guard case .object(var fresh) = dispatcher, case .object(var agent)? = fresh["agent"] else { Issue.record("Invalid sample dispatcher"); return }
        agent["color"] = .string("green"); agent["emoji"] = .string("⭐️")
        fresh["agent"] = .object(agent)
        await transport.emit(h.snapshotEvent(["dispatcher": .object(fresh)]))
        try await h.waitUntil { h.host?.dispatcherAgent?.emoji == "⭐️" }
        navigation.update(hosts: store.hosts); preferences.dispatcherDesktops = navigation.dispatcherDesktops
        #expect(CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone").dispatcherDesktops?.first?.emoji == "⭐️")
    }

    @Test func unknownReferenceIconMapsPreserveCacheButExplicitEmptyMapsClearIt() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let icons = CompanionIconStore(directory: directory)
        let key = CompanionIconReference.inline(host: "sample", kind: .agent, id: "agent", data: Data([1]))
        let previous = CompanionIconCatalog(agents: ["agent": key])
        for value: AnnexJSON? in [nil, .null, .string("unavailable")] {
            var fields: [String: AnnexJSON] = [:]; fields["agents"] = value
            let kept = await previous.applyingSnapshot(.init(type: "snapshot", payload: .object(["iconRefs": .object(fields)])), host: "sample", store: icons)
            #expect(kept == previous)
        }
        let cleared = await previous.applyingSnapshot(.init(type: "snapshot", payload: .object(["iconRefs": .object(["agents": .object([:])])])), host: "sample", store: icons)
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
        let crowded = self.defaults()
        crowded.set(try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: (0..<17).map { ("host-\($0)", entry) })), forKey: CompanionAppearanceCache.key)
        #expect(CompanionAppearanceCache(defaults: crowded).read().isEmpty)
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

    @Test func rePairClearsOnlyThatDesktopsAppearanceAndPreservesNavigationIdentity() throws {
        let name = "appearance-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let cache = CompanionAppearanceCache(defaults: defaults)
        var first = CompanionPreviewService.hosts(now: .now, dispatcher: true)[0]
        let target = try #require(first.dispatcherAgent?.id)
        let icon = CompanionIconReference.inline(host: first.id, kind: .agent, id: target.agentID, data: Data([1]))
        first.dispatcher?.agent?.icon = icon
        first.dispatcher?.agent?.color = "#224488"
        first.dispatcher?.agent?.emoji = "🌱"
        var other = first; other.id = "sample-other"
        let otherTarget = CompanionTarget(hostID: other.id, projectID: target.projectID, agentID: target.agentID)
        let otherIcon = CompanionIconReference.inline(host: other.id, kind: .agent, id: target.agentID, data: Data([2]))
        other.dispatcher?.agent?.id = otherTarget; other.dispatcher?.agent?.icon = otherIcon
        cache.remember(hostID: first.id, theme: .clubhouse, icons: .init(agents: [target.agentID: icon]))
        cache.remember(hostID: other.id, theme: .clubhouse, icons: .init(agents: [target.agentID: otherIcon]))
        let preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
        let firstDesktop = try #require(CompanionDispatcherDesktop(host: first))
        let otherDesktop = try #require(CompanionDispatcherDesktop(host: other))
        preferences.dispatcherDesktops = [firstDesktop, otherDesktop]
        let beforeOther = preferences.cachedAppearances[other.id]
        preferences.clearAppearance(hostID: first.id)
        let cleared = try #require(preferences.dispatcherDesktops?.first)
        #expect(cleared.icon == nil && cleared.color == nil && cleared.emoji == nil)
        #expect(cleared.target == firstDesktop.target && cleared.displayName == firstDesktop.displayName)
        #expect(preferences.cachedAppearances[first.id] == nil)
        #expect(preferences.cachedAppearances[other.id] == beforeOther)
        #expect(preferences.dispatcherDesktops?.last == otherDesktop)
        let relaunched = CompanionPreferences(defaults: try #require(UserDefaults(suiteName: name)), systemDeviceName: "Sample phone")
        #expect(relaunched.dispatcherDesktops?.first == cleared)
        #expect(relaunched.dispatcherDesktops?.last == otherDesktop)
        #expect(relaunched.cachedAppearances[first.id] == nil)
        let empty = CompanionPreferences(defaults: self.defaults(), systemDeviceName: "Sample phone")
        empty.clearAppearance(hostID: "unknown")
        #expect(empty.dispatcherDesktops == nil && empty.cachedAppearances.isEmpty)
    }

    @Test func cachedDispatcherIdentityRejectsForeignIconsAndReadsLegacyPreferences() throws {
        var host = CompanionPreviewService.hosts(now: .now, dispatcher: true)[0]
        let target = try #require(host.dispatcherAgent?.id)
        host.dispatcher?.agent?.icon = .inline(host: host.id, kind: .agent, id: target.agentID, data: Data([1]))
        host.dispatcher?.agent?.color = "#224488"; host.dispatcher?.agent?.emoji = "🌱"
        let expected = try #require(CompanionDispatcherDesktop(host: host))
        let roundTrip = try JSONDecoder().decode(CompanionDispatcherDesktop.self, from: JSONEncoder().encode(expected))
        #expect(roundTrip == expected)
        var foreign = expected
        foreign.icon = .inline(host: "different-host", kind: .agent, id: target.agentID, data: Data([1]))
        let rejected = try JSONDecoder().decode(CompanionDispatcherDesktop.self, from: JSONEncoder().encode(foreign))
        #expect(rejected.icon == nil && rejected.target == target)
        let legacy = try JSONDecoder().decode(CompanionDispatcherDesktop.self,
            from: Data(#"{"id":"legacy-host","name":"Sample desktop","displayName":"Sample Dispatcher"}"#.utf8))
        #expect(legacy.displayName == "Sample Dispatcher")
        #expect(legacy.icon == nil && legacy.color == nil && legacy.emoji == nil && legacy.target == nil)
    }

    @Test func boundsHostsAndDisabledSyntheticServicesDoNotPersist() {
        let cache = CompanionAppearanceCache(defaults: defaults())
        for n in 0..<20 { cache.remember(hostID: "sample-\(n)", theme: .clubhouse, icons: .init()) }
        #expect(cache.read().count == CompanionAppearanceCache.hostLimit)
        let disabled = CompanionAppearanceCache()
        disabled.remember(hostID: "sample", theme: .clubhouse, icons: .init())
        #expect(disabled.read().isEmpty)
    }

    @Test func identicalRememberNeitherReadsNorWritesDefaults() throws {
        let name = "appearance-\(UUID())"
        let defaults = try #require(CountingDefaults(suiteName: name))
        let cache = CompanionAppearanceCache(defaults: defaults)
        let icon = CompanionIconReference.inline(host: "a", kind: .agent, id: "agent", data: Data([1]))
        let icons = CompanionIconCatalog(agents: ["agent": icon])
        cache.remember(hostID: "a", theme: .clubhouse, icons: icons)
        #expect(defaults.reads > 0 && defaults.writes == 1)
        defaults.reset()
        cache.remember(hostID: "a", theme: .clubhouse, icons: icons)
        CompanionAppearanceCache(defaults: defaults).remember(hostID: "a", theme: .clubhouse, icons: icons)
        #expect(cache.read()["a"]?.icons == icons)
        #expect(defaults.reads == 0 && defaults.writes == 0)

        // A cold start reads the saved copy once, then repeats of it are just as free.
        let reopened = try #require(CountingDefaults(suiteName: name))
        let cold = CompanionAppearanceCache(defaults: reopened)
        cold.remember(hostID: "a", theme: .clubhouse, icons: icons)
        #expect(reopened.reads > 0 && reopened.writes == 0)
        reopened.reset()
        cold.remember(hostID: "a", theme: .clubhouse, icons: icons)
        #expect(reopened.reads == 0 && reopened.writes == 0)
    }

    @Test func forgottenHostsStayForgottenAcrossLaterWritesAndColdStart() throws {
        let name = "appearance-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.set(Data("broken".utf8), forKey: CompanionAppearanceCache.key)
        let cache = CompanionAppearanceCache(defaults: defaults)
        #expect(cache.read().isEmpty)
        for host in ["a", "b", "c"] { cache.remember(hostID: host, theme: .clubhouse, icons: .init()) }
        func saved() throws -> Set<String> {
            let reopened = try #require(UserDefaults(suiteName: name))
            return Set(CompanionAppearanceCache(defaults: reopened).read().keys)
        }
        #expect(try saved() == ["a", "b", "c"])
        cache.remove(hostID: "a")
        cache.retain(hostIDs: ["b"])
        var theme = CompanionDesktopTheme.clubhouse; theme.id = "changed"
        cache.remember(hostID: "b", theme: theme, icons: .init())
        #expect(Set(cache.read().keys) == ["b"])
        #expect(try saved() == ["b"])
        // A snapshot that arrives after the forget saves that host afresh, as before.
        cache.remember(hostID: "a", theme: .clubhouse, icons: .init())
        #expect(Set(cache.read().keys) == ["a", "b"])
        #expect(try saved() == ["a", "b"])
    }

    @Test func preferencesRefreshNeverDecodesSavedAppearanceAgain() throws {
        let defaults = try #require(CountingDefaults(suiteName: "appearance-\(UUID())"))
        let preferences = CompanionPreferences(defaults: defaults, systemDeviceName: "Sample phone")
        let cache = preferences.appearanceCache
        cache.remember(hostID: "a", theme: .clubhouse, icons: .init())
        defaults.reset()
        preferences.refreshAppearanceCache()
        #expect(preferences.cachedAppearances["a"]?.theme == .clubhouse)
        let revision = cache.revision
        cache.remember(hostID: "a", theme: .clubhouse, icons: .init())
        preferences.refreshAppearanceCache()
        #expect(cache.revision == revision)
        #expect(defaults.reads == 0 && defaults.writes == 0)
        preferences.clearAppearance(hostID: "a")
        #expect(preferences.cachedAppearances.isEmpty)
        #expect(preferences.clearedAppearanceHostIDs == ["a"])
        cache.remember(hostID: "a", theme: .clubhouse, icons: .init())
        preferences.refreshAppearanceCache()
        #expect(preferences.cachedAppearances["a"] != nil)
        #expect(preferences.clearedAppearanceHostIDs.isEmpty)
        #expect(defaults.reads == 0 && defaults.writes == 2)
    }
}

/// Counts access to the appearance key only; other preferences are not under test.
private final class CountingDefaults: UserDefaults, @unchecked Sendable {
    private(set) var reads = 0
    private(set) var writes = 0
    func reset() { reads = 0; writes = 0 }
    override func object(forKey defaultName: String) -> Any? {
        if defaultName == "companion.appearance.v1" { reads += 1 }
        return super.object(forKey: defaultName)
    }
    override func data(forKey defaultName: String) -> Data? {
        if defaultName == "companion.appearance.v1" { reads += 1 }
        return super.data(forKey: defaultName)
    }
    override func set(_ value: Any?, forKey defaultName: String) {
        if defaultName == "companion.appearance.v1" { writes += 1 }
        super.set(value, forKey: defaultName)
    }
    override func removeObject(forKey defaultName: String) {
        if defaultName == "companion.appearance.v1" { writes += 1 }
        super.removeObject(forKey: defaultName)
    }
}
