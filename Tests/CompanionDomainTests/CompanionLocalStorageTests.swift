import AnnexTestSupport
import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

/// The phone's own drafts and finished list in UserDefaults, and the fresh-install reset, each in a private suite.
@MainActor struct CompanionLocalStorageTests {
    private func suite() throws -> (UserDefaults, String) {
        let name = "companion-storage-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: name)), name)
    }
    private let first = CompanionTarget(hostID: "host", projectID: "project", agentID: "a")
    private let second = CompanionTarget(hostID: "host", projectID: "project", agentID: "b")

    @Test func draftsRoundTripAndEmptyOnesAreDropped() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let drafts = CompanionLocalDrafts(defaults: defaults)
        #expect(drafts.load().isEmpty)
        drafts.save([first: "Half a thought", second: ""])
        #expect(CompanionLocalDrafts(defaults: defaults).load() == [first: "Half a thought"])
        drafts.save([:])
        #expect(drafts.load().isEmpty)
    }

    @Test func unreadableDraftsLoadAsNone() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data("not json".utf8), forKey: "clubhouse.companion.drafts.v1")
        #expect(CompanionLocalDrafts(defaults: defaults).load().isEmpty)
        defaults.set("a string, not data", forKey: "clubhouse.companion.drafts.v1")
        #expect(CompanionLocalDrafts(defaults: defaults).load().isEmpty)
    }

    @Test func duplicateDraftEntriesKeepTheLaterOne() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        struct Entry: Encodable { var target: CompanionTarget; var text: String }
        defaults.set(try JSONEncoder().encode([Entry(target: first, text: "old"), Entry(target: first, text: "new")]),
                     forKey: "clubhouse.companion.drafts.v1")
        #expect(CompanionLocalDrafts(defaults: defaults).load() == [first: "new"])
    }

    @Test func reconstructingBeforeDebounceOrCheckpointRecoversEveryEditAndClear() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let persistence = CompanionLocalDrafts(defaults: defaults)
        persistence.save([first: "A", second: "Unrelated draft"])
        let clock = AnnexManualClock()
        let store = CompanionStore(service: CompanionPreviewService(), draftPersistence: persistence, clock: clock.clock)
        defer { store.stop() }
        store.setDraft("AB", for: first)
        // Simulate a crash/restart: no time advance, background, stop, or compaction.
        let restored = CompanionStore(service: CompanionPreviewService(), draftPersistence: CompanionLocalDrafts(defaults: defaults))
        defer { restored.stop() }
        #expect(restored.drafts[first] == "AB")
        #expect(restored.drafts[second] == "Unrelated draft")
        store.setDraft("AB e\u{301} 👩🏽‍💻", for: first)
        #expect(CompanionLocalDrafts(defaults: defaults).load()[first]?.utf8.elementsEqual("AB e\u{301} 👩🏽‍💻".utf8) == true)
        #expect(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("clubhouse.companion.draft-edit.v1.") }.count == 1)
        store.setDraft(nil, for: first)
        #expect(CompanionLocalDrafts(defaults: defaults).load() == [second: "Unrelated draft"], "A clear cannot resurrect the old compacted A")
        store.flushDrafts()
        #expect(CompanionLocalDrafts(defaults: defaults).load() == [second: "Unrelated draft"])
        #expect(!defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("clubhouse.companion.draft-edit.v1.") })
    }

    @Test func journalRecoversWhenTheCompactedSnapshotIsAbsentOrUnreadable() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let persistence = CompanionLocalDrafts(defaults: defaults)
        persistence.record("Latest", for: first)
        #expect(CompanionLocalDrafts(defaults: defaults).load() == [first: "Latest"])
        defaults.set(Data("not JSON".utf8), forKey: "clubhouse.companion.drafts.v1")
        #expect(CompanionLocalDrafts(defaults: defaults).load() == [first: "Latest"])
        persistence.record("Newer", for: first)
        #expect(CompanionLocalDrafts(defaults: defaults).load() == [first: "Newer"])
    }

    @Test func representativeTypingEncodesOnlyTheEditedTargetBeforeOneCompaction() async throws {
        let oldName = "draft-cost-old-\(UUID().uuidString)", newName = "draft-cost-new-\(UUID().uuidString)"
        let oldDefaults = try #require(DraftMeasuringDefaults(suiteName: oldName))
        let newDefaults = try #require(DraftMeasuringDefaults(suiteName: newName))
        defer {
            oldDefaults.removePersistentDomain(forName: oldName)
            newDefaults.removePersistentDomain(forName: newName)
        }
        let before = CompanionLocalDrafts(defaults: oldDefaults), after = CompanionLocalDrafts(defaults: newDefaults)
        var drafts: [CompanionTarget: String] = [first: "A"]
        for index in 1...7 {
            drafts[.init(hostID: "host", projectID: "project", agentID: "long-\(index)")] = String(repeating: "x", count: 8_192)
        }
        before.save(drafts); after.save(drafts)
        oldDefaults.resetMeasurement(); newDefaults.resetMeasurement()
        // The previous production path: a whole-dictionary JSON encode/write on every key.
        for index in 1...50 { drafts[first] = "A" + String(repeating: "B", count: index); before.save(drafts) }
        let clock = AnnexManualClock()
        let store = CompanionStore(service: CompanionPreviewService(), draftPersistence: after, clock: clock.clock)
        defer { store.stop() }
        #expect(newDefaults.measurement.writes == 0, "Loading eight saved drafts must perform zero recovery writes")
        for index in 1...50 { store.setDraft("A" + String(repeating: "B", count: index), for: first) }
        let typing = newDefaults.measurement
        #expect(typing.writes == 50)
        #expect(CompanionLocalDrafts(defaults: newDefaults).load() == drafts, "Every edit is already recoverable before compaction")
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(500))
        for _ in 0..<100 where newDefaults.measurement.writes < 51 { await Task.yield() }
        let legacy = oldDefaults.measurement, compacted = newDefaults.measurement
        #expect(legacy.writes == 50 && compacted.writes == 51)
        #expect(compacted.bytes < legacy.bytes / 20, "Bounded fixture: seven inactive 8 KiB drafts plus 50 edits to one short draft")
        print("DRAFT832_COST legacyWrites=\(legacy.writes) legacyEncodedBytes=\(legacy.bytes) journalWrites=\(typing.writes) journalEncodedBytes=\(typing.bytes) totalWrites=\(compacted.writes) totalEncodedBytes=\(compacted.bytes)")
    }

    @Test func finishedRunsRoundTrip() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = CompanionLocalFinished(defaults: defaults)
        #expect(store.load() == nil)
        var runs = CompanionFinishedRuns()
        var agent = CompanionAgent(id: first, name: "brave-otter", subtitle: "Fix the build", status: .failed, model: nil, capabilities: [],
                                   isQuick: true, hasExited: true, exitCode: 2)
        agent.lastActivity = Date(timeIntervalSince1970: 1_800_000_000)
        let recorded = runs.record(agent, now: Date(timeIntervalSince1970: 1_800_000_100))
        #expect(recorded)
        runs.dismiss(second)
        store.save(runs)
        let loaded = try #require(CompanionLocalFinished(defaults: defaults).load())
        #expect(loaded == runs)
        #expect(loaded.runs.first?.detail == "Exited with code 2")
        #expect(loaded.dismissed == [second])
    }

    @Test func unreadableFinishedRunsLoadAsNone() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data("{\"runs\": 3}".utf8), forKey: "clubhouse.companion.finished.v1")
        #expect(CompanionLocalFinished(defaults: defaults).load() == nil)
    }

    @Test func withoutABundleIdentifierALaunchCountsAsFresh() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        var deleted: [String] = []
        #expect(CompanionInstallReset.clearLeftoversIfFreshInstall(defaults: defaults, domain: nil) { deleted.append($0) })
        #expect(deleted == CompanionInstallReset.keychainServices)
        #expect(defaults.bool(forKey: CompanionInstallReset.markerKey))
    }

    @Test func deletingAMissingKeychainServiceIsHarmless() {
        // A service no app uses: nothing to delete, and nothing thrown.
        CompanionInstallReset.deleteGenericPasswords(service: "com.agentclubhouse.tests.\(UUID().uuidString)")
    }
}

/// Observe actual adapter Data writes, including journal-key bytes; no timing or mock encoder.
private final class DraftMeasuringDefaults: UserDefaults, @unchecked Sendable {
    private let measurementLock = NSLock()
    private var writes = 0
    private var bytes = 0
    var measurement: (writes: Int, bytes: Int) { measurementLock.withLock { (writes, bytes) } }
    func resetMeasurement() { measurementLock.withLock { writes = 0; bytes = 0 } }
    override func set(_ value: Any?, forKey name: String) {
        if let data = value as? Data, name == "clubhouse.companion.drafts.v1" || name.hasPrefix("clubhouse.companion.draft-edit.v1.") {
            measurementLock.withLock { writes += 1; bytes += data.count + name.utf8.count }
        }
        super.set(value, forKey: name)
    }
}
