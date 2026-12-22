import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

private let presenceFeature: AnnexJSON = .object([
    "version": .integer(1), "enabled": .bool(true), "flagOn": .bool(true),
    "presence": .object(["version": .integer(1), "snapshotField": .string("dispatcherPresence"), "event": .string("dispatcher:presence")])
])

/// Synthetic data uses only the documented #3349 shape; the pinned snapshot intentionally has no remotes.
private func presenceJSON(_ state: String = "working", machine: String = "remote") -> AnnexJSON {
    .object(["remotes": .array([.object([
        "machineId": .string(machine), "machineName": .string("Office Mac"),
        "address": .string("dispatcher@office"), "dispatcherName": .string("Navi"),
        "label": .string("Navi on Office Mac"), "state": .string(state),
        "lastSeen": state == "offline" ? .string("2026-11-14T08:00:00.000Z") : .null,
        "link": .object(["state": .string("active")])
    ])])])
}

@Suite struct CompanionDispatcherPresenceTests {
    @Test func pinnedCapabilityAndEmptySnapshotDecodeWithoutAddingCommands() throws {
        let caps = try ContractFixtures.body("capabilities.json").decode(AnnexCapabilities.self)
        #expect(caps.supportsDispatcherPresence)
        #expect(caps.dispatcher?.presence?.snapshotField == "dispatcherPresence")
        #expect(caps.dispatcher?.presence?.event == "dispatcher:presence")
        let snapshot = try #require(try ContractFixtures.json("snapshot.json")["frame"]?["payload"])
        #expect(try snapshot["dispatcherPresence"]?.decode(CompanionDispatcherPresence.self).remotes.isEmpty == true)
        #expect(!caps.commands.contains("dispatcher.presence"))
        guard case .object(var feature) = presenceFeature,
              case .object(var raw) = try ContractFixtures.body("capabilities.json") else {
            Issue.record("Expected object fixtures")
            return
        }
        feature["presence"] = .object(["version": .integer(2), "snapshotField": .string("dispatcherPresence"), "event": .string("dispatcher:presence")])
        raw["dispatcher"] = .object(feature)
        #expect(try !AnnexJSON.object(raw).decode(AnnexCapabilities.self).supportsDispatcherPresence)
        raw["dispatcher"] = .null
        #expect(try !AnnexJSON.object(raw).decode(AnnexCapabilities.self).supportsDispatcherPresence)
    }

    @Test func onlyTheMachineAndItsLastSeenTimeAreRead() throws {
        let offline = try presenceJSON("offline").decode(CompanionDispatcherPresence.self)
        #expect(offline.remotes == [.init(machineId: "remote", lastSeen: "2026-11-14T08:00:00.000Z")])
        let working = try presenceJSON("working").decode(CompanionDispatcherPresence.self)
        let asleep = try presenceJSON("asleep").decode(CompanionDispatcherPresence.self)
        #expect(working == asleep, "An agent starting or stopping elsewhere must not redraw this phone")
        #expect(working.remotes == [.init(machineId: "remote", lastSeen: nil)])
    }
}

@MainActor @Suite(.serialized) struct CompanionDispatcherPresenceLiveTests {
    @Test func snapshotsAndEventsReplaceTheEntireReport() async throws {
        let h = try await LiveServiceHarness.start { await $0.setFeature("dispatcher", presenceFeature) }
        defer { h.stop() }
        await h.transport.emit(h.snapshotEvent(["dispatcherPresence": presenceJSON()]))
        try await h.waitUntil { h.host?.dispatcherPresence?.remotes.first?.machineId == "remote" }
        try await h.refreshCatalog()
        #expect(h.host?.dispatcherPresence?.remotes.first?.machineId == "remote", "A REST refresh keeps the report")
        await h.transport.emit(.message(.init(type: "dispatcher:presence", payload: presenceJSON("offline", machine: "replacement"))))
        try await h.waitUntil { h.host?.dispatcherPresence?.remotes.first?.machineId == "replacement" }
        #expect(h.host?.dispatcherPresence?.remotes.count == 1)
        #expect(h.host?.dispatcherPresence?.remotes.first?.lastSeen == "2026-11-14T08:00:00.000Z")
        await h.transport.emit(.message(.init(type: "dispatcher:presence", payload: .object(["remotes": .array([])]))))
        try await h.waitUntil { h.host?.dispatcherPresence?.remotes.isEmpty == true }
        await h.transport.emit(h.snapshotEvent(["dispatcherPresence": presenceJSON("off")]))
        try await h.waitUntil { h.host?.dispatcherPresence?.remotes.first?.machineId == "remote" }
        await h.transport.emit(h.snapshotEvent([:]))
        try await h.waitUntil { h.host?.dispatcherPresence == nil }
    }

    @Test func aReportGivesAnUnreachableComputerItsLastSeenTime() async throws {
        let h = try await LiveServiceHarness.start { await $0.setFeature("dispatcher", presenceFeature) }
        defer { h.stop() }
        let otherID = "fe:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef"
        let silent = await ScriptedAnnexTransport()
        await silent.setConnectSilently()
        let other = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 8444), verifiedHostID: otherID,
                                         verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "02", count: 32)))
        await h.service.register(.init(host: other, alias: "Office Mac", transport: silent))
        defer { h.service.remove(hostID: otherID) }
        func lastSeen() -> Date? { h.store.hosts.first { $0.id == otherID }?.lastSeen }
        #expect(lastSeen() == nil)
        await h.transport.emit(.message(.init(type: "dispatcher:presence", payload: presenceJSON("offline", machine: otherID.uppercased()))))
        try await h.waitUntil { lastSeen() != nil }
        #expect(lastSeen() == CompanionLastSeen.date(presence: "2026-11-14T08:00:00.000Z"))
    }

    @Test func unsupportedPresenceIsIgnoredAndAMalformedReportClearsTheOldOne() async throws {
        let h = try await LiveServiceHarness.start { await $0.setFeature("dispatcher", presenceFeature) }
        defer { h.stop() }
        await h.transport.emit(h.snapshotEvent(["dispatcherPresence": presenceJSON()]))
        try await h.waitUntil { h.host?.dispatcherPresence != nil }
        await h.transport.emit(.message(.init(type: "dispatcher:presence", payload: .object(["remotes": .string("bad")]))))
        try await h.waitUntil { h.host?.dispatcherPresence == nil }
        await h.transport.emit(.message(.init(type: "dispatcher:presence", payload: presenceJSON())))
        try await h.waitUntil { h.host?.dispatcherPresence != nil }
        await h.transport.setFeature("dispatcher", .null)
        try await h.refreshCatalog()
        #expect(h.host?.dispatcherPresence == nil)
        await h.transport.emit(.message(.init(type: "dispatcher:presence", payload: presenceJSON("off"))))
        await h.transport.emit(h.snapshotEvent(["dispatcherPresence": presenceJSON("asleep"),
                                              "idleDays": .integer(42)]))
        try await h.waitUntil { h.host?.idleDays == 42 }
        #expect(h.host?.dispatcherPresence == nil)
    }
}
