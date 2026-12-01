import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

struct AnnexClientInfoContractTests {
    private func encoded(_ info: AnnexPeerClientInfo?) throws -> AnnexJSON {
        guard let info else { return .null }
        let value = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(info))
        return value == .object([:]) ? .null : value
    }
    @Test func fixtureHeadersAndObjects() throws {
        let fixture = try ContractFixtures.json("client-info-v1.json")
        for item in fixture["headers"].arrayValue {
            #expect(try encoded(AnnexPeerClientInfo.header(item["value"]?.string)) == item["parsed"], "\(item["case"]?.string ?? "")")
        }
        for item in fixture["objects"].arrayValue {
            #expect(try encoded(item["value"]?.decode(AnnexPeerClientInfo.self)) == item["parsed"])
        }
    }
    @Test func optionalClientRecords() throws {
        let caps = try ContractFixtures.body("capabilities.json")
        let network = try ContractFixtures.body("network-list.json", "member")
        for client in [AnnexJSON.null, .string("invalid"), .array([]), .object(["version": .string("bad version"), "protocol": .integer(1001)]), .object(["version": .string("2.1"), "build": .string("17"), "future": .bool(true)])] {
            guard case .object(var c) = caps, case .object(var n) = network,
                  case .array(var members)? = n["members"], case .object(var member) = members.first else { Issue.record("Fixture shape"); return }
            c["client"] = client; member["client"] = client; members[0] = .object(member); n["members"] = .array(members)
            let expected = try encoded(client.decode(AnnexPeerClientInfo.self))
            #expect(try encoded(AnnexJSON.object(c).decode(AnnexCapabilities.self).client) == expected)
            #expect(try encoded(AnnexJSON.object(n).decode(AnnexNetworkSnapshot.self).members.first?.client) == expected)
            c["client"] = nil; member["client"] = nil; members[0] = .object(member); n["members"] = .array(members)
            #expect(try AnnexJSON.object(c).decode(AnnexCapabilities.self).client == nil)
            #expect(try AnnexJSON.object(n).decode(AnnexNetworkSnapshot.self).members.first?.client == nil)
        }
    }
    @MainActor @Test func liveServicePublishesDesktopVersion() async throws {
        let harness = try await LiveServiceHarness.start(configure: { transport in
            await transport.setFeature("client", .object(["version": .string("2.1"), "build": .string("17"), "future": .bool(true)]))
        })
        try await harness.waitUntil { harness.host?.desktopVersionDisplay == "Version: 2.1 · Build: 17" }
    }
    @Test func settingsDisplay() throws {
        var host = CompanionHost(id: "test", name: "Desktop", endpoint: "local", connection: .connected, projects: [])
        #expect(host.desktopVersionDisplay == "Version: unknown · Build: unknown")
        host.desktopClient = try AnnexJSON.object(["version": .string("2.1"), "build": .string("17")]).decode(AnnexPeerClientInfo.self)
        #expect(host.desktopVersionDisplay == "Version: 2.1 · Build: 17")
    }
}
