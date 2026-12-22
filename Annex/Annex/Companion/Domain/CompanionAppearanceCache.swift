import Foundation

/// On-device chrome only. Never a source of agents, connection status or command authority.
struct CompanionHostAppearance: Codable, Equatable, Sendable {
    var theme: CompanionDesktopTheme
    var icons: CompanionIconCatalog
    var updatedAt: Date
}

/// Small metadata lives in preferences; image bytes remain in the existing validated icon cache.
/// Disabled unless explicitly injected, so synthetic services never modify real preferences.
struct CompanionAppearanceCache {
    static let key = "companion.appearance.v1"
    static let hostLimit = 16
    static let byteLimit = 512 * 1024
    private let defaults: UserDefaults?
    /// Shared by copies of this value. Keyed by the stored bytes, so a write from any instance is seen.
    private final class Decoded {
        // ARC-only teardown: values only; see docs/isolated-deinit.md.
        nonisolated deinit {}
        var last: (data: Data, entries: [String: CompanionHostAppearance])?
        var count = 0
    }
    private let decoded = Decoded()
    var decodeCount: Int { decoded.count }
    init(defaults: UserDefaults? = nil) { self.defaults = defaults }

    var storedData: Data? {
        guard let data = defaults?.data(forKey: Self.key), data.count <= Self.byteLimit else { return nil }
        return data
    }
    func read() -> [String: CompanionHostAppearance] {
        guard let data = storedData else { return [:] }
        if let last = decoded.last, last.data == data { return last.entries }
        decoded.count += 1
        let stored = (try? JSONDecoder().decode([String: CompanionHostAppearance].self, from: data)) ?? [:]
        let entries = stored.count <= Self.hostLimit ? stored.filter { valid($0.value, hostID: $0.key) } : [:]
        decoded.last = (data, entries)
        return entries
    }
    func remember(hostID: String, theme: CompanionDesktopTheme, icons: CompanionIconCatalog) {
        guard defaults != nil else { return }
        let bounded = CompanionIconCatalog(projects: Self.bounded(icons.projects), agents: Self.bounded(icons.agents))
        var entries = read()
        // Stored entries are already valid, so an unchanged report needs no further check.
        if let old = entries[hostID], old.theme == theme, old.icons == bounded { return }
        let next = CompanionHostAppearance(theme: theme, icons: bounded, updatedAt: .now)
        guard valid(next, hostID: hostID) else { return }
        entries[hostID] = next
        while !entries.isEmpty {
            if entries.count <= Self.hostLimit, let data = try? JSONEncoder().encode(entries), data.count <= Self.byteLimit {
                defaults?.set(data, forKey: Self.key); return
            }
            guard let oldest = entries.min(by: { $0.value.updatedAt < $1.value.updatedAt })?.key else { break }
            entries[oldest] = nil
        }
    }
    private static func bounded(_ icons: [String: CompanionIconReference]) -> [String: CompanionIconReference] {
        guard icons.count > 256 else { return icons }
        return Dictionary(uniqueKeysWithValues: icons.sorted { $0.key < $1.key }.prefix(256).map { ($0.key, $0.value) })
    }
    func remove(hostID: String) {
        var entries = read()
        guard entries.removeValue(forKey: hostID) != nil else { return }
        defaults?.set(try? JSONEncoder().encode(entries), forKey: Self.key)
    }
    func retain(hostIDs: Set<String>) {
        let entries = read()
        let retained = entries.filter { hostIDs.contains($0.key) }
        guard entries != retained else { return }
        defaults?.set(try? JSONEncoder().encode(retained), forKey: Self.key)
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
