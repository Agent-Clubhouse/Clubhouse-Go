import Foundation
import Testing
import CryptoKit
import ClubhouseTransport
@testable import CompanionDomain

@Suite struct CompanionPairingInvitationTests {
    private func link(extra: [URLQueryItem] = []) throws -> CompanionPairingLink {
        var url = URLComponents()
        url.scheme = CompanionPairingLink.scheme; url.host = "pair"
        let identity = AnnexPairingIdentity()
        let certificate = SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        url.queryItems = [URLQueryItem(name: "v", value: "1"), .init(name: "host", value: "127.0.0.1"), .init(name: "port", value: "4321"),
            .init(name: "id", value: try AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64)),
            .init(name: "cert", value: certificate), .init(name: "pin", value: String(UInt32.random(in: 1...UInt32.max)))] + extra
        let invitationURL = try #require(url.url)
        return try #require(CompanionPairingLink(url: invitationURL))
    }
    private func host(_ link: CompanionPairingLink) throws -> TrustedAnnexHost {
        try .init(endpoint: AnnexEndpoint.advertised(host: link.hosts[0], port: link.port), verifiedHostID: link.identity,
                  verifiedCertificatePin: AnnexCertificatePin(sha256: link.certificate))
    }
    @Test func aNewerPairingLinkAsksForAnUpdateAndNothingElseDoes() throws {
        let newer = "clubhousego://pair?v=2&somethingNew=1"
        #expect(CompanionPairingLink(string: newer) == nil)
        #expect(CompanionPairingLink.needsNewerApp(string: newer))
        #expect(CompanionPairingLink.needsNewerApp(string: "  CLUBHOUSEGO://pair?v=12\n"))
        for other in ["clubhousego://pair?v=1", "clubhousego://pair?v=0", "clubhousego://pair?v=two", "clubhousego://pair",
                      "clubhousego://open?v=2", "https://pair?v=2", "not a link"] {
            #expect(!CompanionPairingLink.needsNewerApp(string: other), "\(other)")
        }
        #expect(!CompanionPairingLink.needsNewerApp(string: "clubhousego://pair?v=1&host=127.0.0.1"))
    }
    @Test func cameraReviewKeepsItsOwnOriginAndCanContinue() throws {
        let link = try link()
        var invitation = CompanionPairingInvitation(link: link, origin: .camera)
        #expect(invitation.canPair && invitation.rememberByDefault)
        #expect(invitation.identityFingerprint == link.identity)
        #expect(invitation.certificateFingerprint == link.certificate)
        let decision = try invitation.authorize()
        try decision.check(host(link))
        #expect(throws: AnnexTransportError.trustRequired) { try decision.check(host(link), introduction: true) }
    }
    @Test func externallyOpenedInvitationNeedsComparisonAndStartsWithoutRemembering() throws {
        let link = try link()
        var invitation = CompanionPairingInvitation(link: link, origin: .externalLink)
        #expect(!invitation.canPair && !invitation.rememberByDefault)
        #expect(throws: AnnexTransportError.trustRequired) { try invitation.authorize() }
        invitation.setComparison(true)
        let decision = try invitation.authorize()
        try decision.check(host(link))
        invitation.setComparison(false)
        #expect(!invitation.canPair)
        #expect(throws: AnnexTransportError.trustRequired) { try decision.check(host(link)) }
    }
    @Test func URLFieldsDoNotChooseTheAppRecordedOrigin() throws {
        let link = try link(extra: [.init(name: "origin", value: "camera"), .init(name: "verified", value: "true")])
        var invitation = CompanionPairingInvitation(link: link, origin: .externalLink)
        #expect(invitation.origin == .externalLink && !invitation.canPair)
        #expect(throws: AnnexTransportError.trustRequired) { try invitation.authorize() }
    }
    @Test func cancelAndReplacementDoNotCarryAComparisonForward() throws {
        let link = try link()
        var old = CompanionPairingInvitation(link: link, origin: .externalLink)
        old.setComparison(true)
        let decision = try old.authorize()
        old.cancel()
        let replacement = CompanionPairingInvitation(link: link, origin: .externalLink)
        #expect(old.id != replacement.id && !replacement.canPair && !old.canPair)
        #expect(throws: AnnexTransportError.trustRequired) { try old.authorize() }
        #expect(throws: AnnexTransportError.trustRequired) { try decision.check(host(link)) }
    }
    @Test func decisionCannotMoveToAnotherIdentityCertificateOrAddress() throws {
        let original = try link()
        var invitation = CompanionPairingInvitation(link: original, origin: .camera)
        let decision = try invitation.authorize()
        var changed = original
        changed.port += 1
        #expect(throws: AnnexTransportError.trustRequired) { try decision.check(host(changed)) }
        changed = original; changed.identity = try link().identity
        #expect(throws: AnnexTransportError.trustRequired) { try decision.check(host(changed)) }
        changed = original; changed.certificate = try link().certificate
        #expect(throws: AnnexTransportError.trustRequired) { try decision.check(host(changed)) }
    }
}
