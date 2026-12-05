import Foundation

/// Drafts contain no connection credentials. This storage is local to the app;
/// no iCloud defaults or external synchronization is used.
@MainActor final class CompanionLocalDrafts: CompanionDraftPersistence {
    // ARC-only teardown; reviewed in docs/isolated-deinit.md.
    nonisolated deinit {}
    private struct Entry: Codable { var target: CompanionTarget; var text: String }
    private let defaults: UserDefaults
    private let key = "clubhouse.companion.drafts.v1"
    private let journalPrefix = "clubhouse.companion.draft-edit.v1."
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    func load() -> [CompanionTarget: String] {
        let entries = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        var drafts = Dictionary(entries.map { ($0.target, $0.text) }, uniquingKeysWith: { _, newer in newer })
        // Each target has one overwritten journal key, so recovery does not depend on enumeration order.
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(journalPrefix) {
            guard let data = value as? Data, let entry = try? JSONDecoder().decode(Entry.self, from: data),
                  journalKey(for: entry.target) == key else { continue }
            drafts[entry.target] = entry.text.isEmpty ? nil : entry.text
        }
        return drafts
    }
    func record(_ text: String?, for target: CompanionTarget) {
        guard let key = journalKey(for: target),
              let data = try? JSONEncoder().encode(Entry(target: target, text: text ?? "")) else { return }
        defaults.set(data, forKey: key)
    }
    private func journalKey(for target: CompanionTarget) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(target) else { return nil }
        return journalPrefix + data.base64EncodedString()
    }
    func save(_ drafts: [CompanionTarget: String]) {
        let entries = drafts.filter { !$0.value.isEmpty }.map { Entry(target: $0.key, text: $0.value) }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
        // MainActor serialization prevents a new edit between this snapshot and retirement.
        // A crash before retirement replays equivalent records over the newly written snapshot.
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(journalPrefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
