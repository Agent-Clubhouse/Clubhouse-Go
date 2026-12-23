import Foundation

import Testing
import os
@testable import ClubhouseTransport

@Test func clientInfoValidValuesAndPlatforms() {
    #expect(AnnexClientInfo.header(version: "2.0.0+beta-1", build: "125_test", isPad: false) ==
            "app=clubhouse-go; version=2.0.0+beta-1; build=125_test; platform=ios; protocol=1")
    #expect(AnnexClientInfo.header(version: "2", build: nil, isPad: true) ==
            "app=clubhouse-go; version=2; platform=ipados; protocol=1")
}

@Test func clientInfoDropsInvalidAndMissingFields() {
    for invalid in ["", "a b", "a;b", "a=b", "é", "a\r\nb", String(repeating: "a", count: 65)] {
        #expect(AnnexClientInfo.header(version: invalid, build: invalid, isPad: false) ==
                "app=clubhouse-go; platform=ios; protocol=1")
    }
    #expect(AnnexClientInfo.header(version: nil, build: nil, isPad: false, protocolVersion: 0) ==
            "app=clubhouse-go; platform=ios")
    let longest = AnnexClientInfo.header(version: String(repeating: "a", count: 64), build: String(repeating: "b", count: 64), isPad: true, protocolVersion: 1000)
    #expect(longest.contains("version="))
    #expect(longest.utf8.count <= 512)
}

@Test func clientInfoCacheComputesOnlyOnce() {
    let cache = AnnexClientInfoLock(initialState: nil)
    let computations = OSAllocatedUnfairLock(initialState: 0)
    let first = AnnexClientInfo.cachedHeader(using: cache) {
        computations.withLock { $0 += 1 }
        return AnnexClientInfo.header(version: "2", build: "125", isPad: true)
    }
    for _ in 0..<100 {
        let next = AnnexClientInfo.cachedHeader(using: cache) {
            computations.withLock { $0 += 1 }
            return "unexpected recomputation"
        }
        #expect(next == first)
    }
    #expect(computations.withLock { $0 } == 1)
    #expect(first.contains("platform=ipados"))
}

@Test func clientHeaderBuilderMatchesDesktopFixture() throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures/AnnexContract/client-info-v1.json")
    let fixture = try JSONDecoder().decode(AnnexJSON.self, from: Data(contentsOf: path))
    guard case .array(let headers)? = fixture["headers"], case .array(let objects)? = fixture["objects"] else { Issue.record("Missing fixture cases"); return }
    for item in headers where item["name"]?.string == "X-Clubhouse-Client" {
        guard let expected = item["canonical"]?.string else { continue }
        let version = item["parsed"]?["version"]?.string
        // The builder owns app/platform, so only fixture cases with those fixed values apply.
        guard item["parsed"]?["app"]?.string == "clubhouse-go", item["parsed"]?["platform"]?.string == "ios" else { continue }
        let value = AnnexClientInfo.header(version: version, build: item["parsed"]?["build"]?.string, isPad: false,
            protocolVersion: Int(item["parsed"]?["protocol"]?.integer ?? 0))
        #expect(value == expected)
        #expect(value.utf8.count <= 512)
    }
    for item in objects {
        let raw = item["value"]
        let value = AnnexClientInfo.header(version: raw?["version"]?.string, build: raw?["build"]?.string, isPad: false,
            protocolVersion: Int(raw?["protocol"]?.integer ?? 0))
        let parsed = AnnexPeerClientInfo.header(value)
        let expected = item["parsed"]
        #expect(parsed?.version == expected?["version"]?.string)
        #expect(parsed?.build == expected?["build"]?.string)
        #expect(value.utf8.count <= 512)
    }
}

@Test(arguments: [
    (nil, true), ("", true), ("dev", true), ("0", true), ("0.42.0", true), ("0.42.99-beta.3", true),
    ("0.43.0-beta.8", false), ("0.43.0", false), ("0.44.0-beta.3", false), ("0.100.1", false), ("1.0.0", false), ("1.2", false)
] as [(String?, Bool)]) func desktopsBefore043AreTooOld(version: String?, isTooOld: Bool) throws {
    let client = AnnexJSON.object(version.map { ["version": .string($0)] } ?? [:])
    #expect(try client.decode(AnnexPeerClientInfo.self).isDesktopTooOld == isTooOld)
}

@Test func desktopInfoRetainsHeadersAndPrefersCapabilitiesUntilDisconnect() async throws {
    let header = AnnexPeerClientInfo.header("version=1.0; build=10")
    var first = AnnexHTTPResponse(status: 200, data: Data("{}".utf8))
    first.serverClient = header
    let missing = AnnexHTTPResponse(status: 200, data: Data("{}".utf8))
    guard case .object(var body)? = try AnnexContract.json("capabilities.json")["response"]?["body"] else {
        Issue.record("Missing capability fixture"); return
    }
    body["client"] = .object(["version": .string("2.0"), "build": .string("20")])
    let caps = AnnexHTTPResponse(status: 200, data: try AnnexContract.encode(.object(body)))
    var later = first
    later.serverClient = AnnexPeerClientInfo.header("version=3.0; build=30")
    var nextEpoch = body
    nextEpoch["epoch"] = .string("new-epoch")
    nextEpoch["client"] = .object(["version": .string("2.1")])
    let changed = AnnexHTTPResponse(status: 200, data: try AnnexContract.encode(.object(nextEpoch)))
    let transport = try await annexContractTransport(AnnexContractIO([first, missing, caps, later, missing, changed, first]))
    _ = try await transport.read(.identity)
    #expect(await transport.desktopClientInfo() == header)
    _ = try await transport.read(.identity)
    #expect(await transport.desktopClientInfo() == header)
    _ = try await transport.read(.capabilities)
    #expect(await transport.desktopClientInfo()?.version == "2.0")
    _ = try await transport.read(.identity)
    _ = try await transport.read(.identity)
    #expect(await transport.desktopClientInfo()?.version == "2.0")
    _ = try await transport.read(.capabilities)
    _ = try await transport.read(.identity)
    #expect(await transport.desktopClientInfo()?.version == "2.1")
    await transport.disconnect()
    #expect(await transport.desktopClientInfo() == nil)
}
