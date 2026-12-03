import Foundation
import Testing
@testable import ClubhouseTransport

@Suite struct ContentPermissionScopeTests {
    private func host(port: UInt16 = 7432, pin: String = String(repeating: "ab", count: 32)) throws -> TrustedAnnexHost {
        try .init(endpoint: AnnexEndpoint(host: "127.0.0.1", port: port),
                  verifiedHostID: Array(repeating: "aa", count: 16).joined(separator: ":"),
                  verifiedCertificatePin: AnnexCertificatePin(sha256: pin))
    }
    private var network: AnnexNetworkState {
        .init(pairing: .init(id: "phone-pair", joinedAt: "2026-11-08T10:00:00.000Z"),
              serverPairing: .init(id: "desktop-pair", joinedAt: "2026-11-08T10:00:00.000Z"),
              member: nil, learned: false, removals: [], needsIntroduction: false)
    }
    @Test func samePairingSurvivesAddressChangesButNotCertificateOrPairingChanges() throws {
        let scope = try #require(AnnexTransportRegistry.contentPermissionScope(host: host(), network: network))
        #expect(scope.count == 64 && scope.allSatisfy(\.isHexDigit))
        #expect(try AnnexTransportRegistry.contentPermissionScope(host: host(port: 7433), network: network) == scope)
        #expect(try AnnexTransportRegistry.contentPermissionScope(host: host(pin: String(repeating: "cd", count: 32)), network: network) != scope)
        var replacement = network
        replacement.pairing = .init(id: "new-phone-pair", joinedAt: network.pairing.joinedAt)
        #expect(try AnnexTransportRegistry.contentPermissionScope(host: host(), network: replacement) != scope)
        replacement = network
        replacement.serverPairing = .init(id: "desktop-pair", joinedAt: "2026-11-09T10:00:00.000Z")
        #expect(try AnnexTransportRegistry.contentPermissionScope(host: host(), network: replacement) != scope)
    }
    @Test func unprovenSessionAndMalformedPairingCannotRememberContentPermissions() throws {
        #expect(try AnnexTransportRegistry.contentPermissionScope(host: host(), network: nil) == nil)
        var invalid = network; invalid.serverPairing = nil
        #expect(try AnnexTransportRegistry.contentPermissionScope(host: host(), network: invalid) == nil)
        invalid = network; invalid.pairing = .init(id: "", joinedAt: network.pairing.joinedAt)
        #expect(try AnnexTransportRegistry.contentPermissionScope(host: host(), network: invalid) == nil)
        invalid = network; invalid.serverPairing = .init(id: "desktop-pair", joinedAt: "not-a-date")
        #expect(try AnnexTransportRegistry.contentPermissionScope(host: host(), network: invalid) == nil)
    }
}
