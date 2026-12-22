import Foundation

/// On-device chrome only. Never a source of agents, connection status or command authority.
struct CompanionHostAppearance: Codable, Equatable, Sendable {
    var theme: CompanionDesktopTheme
    var icons: CompanionIconCatalog
    var updatedAt: Date
}

/// Small metadata lives in preferences; image bytes remain in the existing validated icon cache.
/// Disabled unless explicitly injected, so synthetic services never modify real preferences.
@MainActor struct CompanionAppearanceCache {
    static let key = "companion.appearance.v1"
    static let hostLimit = 16
    static let byteLimit = 512 * 1024
    private let memory: CompanionAppearanceMemory?
    /// Nonisolated because callers build default arguments outside the main actor.
    nonisolated init(defaults: UserDefaults? = nil) { memory = defaults.map { CompanionAppearanceMemory.shared(for: $0) } }

    /// Changes on every save through any cache over the same `UserDefaults` instance, so a holder can tell without
    /// reading.
    var revision: Int { memory?.revision ?? 0 }
    var storedData: Data? {
        guard let data = memory?.defaults.data(forKey: Self.key), data.count <= Self.byteLimit else { return nil }
        return data
    }
    /// Reads and decodes the saved data once; later calls return the copy in memory.
    func read() -> [String: CompanionHostAppearance] {
        guard let memory else { return [:] }
        if let entries = memory.entries { return entries }
        let entries = decodeStored()
        memory.entries = entries
        return entries
    }
    private func decodeStored() -> [String: CompanionHostAppearance] {
        guard let data = storedData,
              let entries = try? JSONDecoder().decode([String: CompanionHostAppearance].self, from: data),
              entries.count <= Self.hostLimit else { return [:] }
        return entries.filter { valid($0.value, hostID: $0.key) }
    }
    func remember(hostID: String, theme: CompanionDesktopTheme, icons: CompanionIconCatalog) {
        guard let memory else { return }
        // Most snapshots repeat what is already held; skip the sorting and validation too.
        if icons.projects.count <= 256, icons.agents.count <= 256,
           let old = memory.entries?[hostID], old.theme == theme, old.icons == icons { return }
        let bounded = CompanionIconCatalog(
            projects: Dictionary(uniqueKeysWithValues: icons.projects.sorted { $0.key < $1.key }.prefix(256).map { ($0.key, $0.value) }),
            agents: Dictionary(uniqueKeysWithValues: icons.agents.sorted { $0.key < $1.key }.prefix(256).map { ($0.key, $0.value) }))
        let next = CompanionHostAppearance(theme: theme, icons: bounded, updatedAt: .now)
        guard valid(next, hostID: hostID) else { return }
        var entries = read()
        if let old = entries[hostID], old.theme == theme, old.icons == bounded { return }
        entries[hostID] = next
        while !entries.isEmpty {
            if entries.count <= Self.hostLimit, let data = try? JSONEncoder().encode(entries), data.count <= Self.byteLimit {
                memory.save(entries, data: data); return
            }
            guard let oldest = entries.min(by: { $0.value.updatedAt < $1.value.updatedAt })?.key else { break }
            entries[oldest] = nil
        }
    }
    func remove(hostID: String) {
        var entries = read()
        guard entries.removeValue(forKey: hostID) != nil else { return }
        memory?.save(entries, data: try? JSONEncoder().encode(entries))
    }
    func retain(hostIDs: Set<String>) {
        let entries = read()
        let retained = entries.filter { hostIDs.contains($0.key) }
        guard entries != retained else { return }
        memory?.save(retained, data: try? JSONEncoder().encode(retained))
    }
    private func valid(_ entry: CompanionHostAppearance, hostID: String) -> Bool {
        guard !hostID.isEmpty, hostID.utf8.count <= 256, entry.icons.references.count <= 512,
              entry.theme.gradient.count <= 16, entry.theme.appearanceColors.values.allSatisfy({ $0.count <= 128 }),
              (entry.theme.terminalSource?.count ?? 0) <= 128 else { return false }
        guard entry.icons.agents.allSatisfy({ $0.key == $0.value.id && $0.value.kind == .agent }),
              entry.icons.projects.allSatisfy({ $0.key == $0.value.id && $0.value.kind == .project }) else { return false }
        let t = entry.theme
        guard [t.id, t.name, t.source].allSatisfy({ $0.utf8.count <= 1024 }) else { return false }
        let colors = [t.base, t.mantle, t.crust, t.text, t.subtext, t.surface0, t.surface1, t.accent,
                      t.warning, t.error, t.success, t.info] + t.gradient + (t.accent2.map { [$0] } ?? [])
        guard colors.allSatisfy({ [$0.red, $0.green, $0.blue].allSatisfy { $0.isFinite && (0...1).contains($0) } }) else { return false }
        return entry.icons.references.allSatisfy { key in
            guard key.host == hostID, !key.id.isEmpty, key.id.utf8.count <= 256,
                  CompanionIconMetadata.validVersion(key.version) else { return false }
            guard let m = key.metadata else { return true }
            return CompanionIconMetadata.types.contains(m.type) && (1...73728).contains(m.bytes)
                && (1...256).contains(m.width) && (1...256).contains(m.height)
        }
    }
}

/// One decoded copy per `UserDefaults` instance, shared by every cache over that instance. Two instances opened on
/// the same suite hold independent copies. The app writes the key only through one instance, so after the first read
/// its copy is authoritative and the defaults are only written.
@MainActor final class CompanionAppearanceMemory {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    private nonisolated struct Holder { weak var memory: CompanionAppearanceMemory? }
    /// Guarded by `lock`, so a cache can be built from any isolation.
    private nonisolated(unsafe) static var holders: [ObjectIdentifier: Holder] = [:]
    private nonisolated static let lock = NSLock()

    /// Thread-safe and never reassigned; the SDK just does not mark it Sendable.
    nonisolated(unsafe) let defaults: UserDefaults
    /// Nil until the first read.
    var entries: [String: CompanionHostAppearance]?
    private(set) var revision: Int = 0

    private nonisolated init(defaults: UserDefaults) { self.defaults = defaults }

    nonisolated static func shared(for defaults: UserDefaults) -> CompanionAppearanceMemory {
        lock.lock()
        defer { lock.unlock() }
        // A live holder retains its defaults, so its identifier cannot have been reused.
        if let memory = holders[ObjectIdentifier(defaults)]?.memory { return memory }
        holders = holders.filter { $0.value.memory != nil }
        let memory = CompanionAppearanceMemory(defaults: defaults)
        holders[ObjectIdentifier(defaults)] = Holder(memory: memory)
        return memory
    }

    func save(_ entries: [String: CompanionHostAppearance], data: Data?) {
        self.entries = entries
        defaults.set(data, forKey: CompanionAppearanceCache.key)
        revision += 1
    }
}
