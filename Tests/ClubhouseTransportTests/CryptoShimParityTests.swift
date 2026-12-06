import Foundation
import Testing
@testable import ClubhouseTransport

/// Cross-backend parity tests for the AnnexCrypto shim (Apple CryptoKit on Darwin,
/// swift-crypto Crypto on Linux). Runs unchanged on both platforms against fixed
/// FIPS 180-4 and RFC 8032 vectors so any divergence in SPKI encoding, digests,
/// fingerprints, or Ed25519 signatures fails on the exact backend that drifted.
@Suite struct CryptoShimParityTests {
    private static func hexData(_ hex: String) throws -> Data {
        precondition(hex.count.isMultiple(of: 2))
        var bytes = Data()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            let byte = try #require(UInt8(hex[index..<next], radix: 16))
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    @Test func activeCryptoBackendMatchesPlatform() {
        #if canImport(CryptoKit)
        let backend = "CryptoKit"
        #elseif canImport(Crypto)
        let backend = "Crypto"
        #else
        let backend = "none"
        #endif
        #if os(macOS) || os(iOS)
        #expect(backend == "CryptoKit")
        #else
        #expect(backend == "Crypto")
        #endif
    }

    @Test func sha256AndCertificatePinMatchFIPS180_4Vectors() throws {
        // Exercises the @_exported CryptoKit/Crypto shim via ClubhouseTransport and AnnexCertificatePin.
        let vectors: [(Data, String)] = [
            (Data(), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            (Data("abc".utf8), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            (Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8),
             "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
            (try Self.hexData("3082001000ff01fe636c7562686f7573652d616e6e65782d70696e"),
             "6897ac8975668b513362921bdb892253b15de4a3994f00eecdc8c9f9e6227daa"),
        ]
        for (input, expected) in vectors {
            let direct = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
            #expect(direct == expected)
            #expect(AnnexCertificatePin.digest(input) == expected)

            let pin = try AnnexCertificatePin(sha256: expected.uppercased())
            #expect(pin.sha256 == expected)
            #expect(pin.matches(certificateDER: input))

            var mutated = input
            if mutated.isEmpty {
                mutated.append(0x00)
            } else {
                mutated[mutated.startIndex] ^= 0x01
            }
            #expect(!pin.matches(certificateDER: mutated))
        }
    }

    @Test func ed25519SPKIFingerprintsAndSignaturesMatchRFC8032Vectors() throws {
        struct Vector {
            let seedHex: String
            let publicKeyHex: String
            let spkiBase64: String
            let fingerprint: String
            let messageHex: String
            let rfc8032SignatureHex: String
            let cryptoKitHedgedSignatureHex: String
        }
        // RFC 8032 Section 7.1 TEST 1, TEST 2, TEST 3 with independently computed SPKI DER & SHA-256[:16] fingerprints,
        // plus Apple CryptoKit hedged signatures verified independently with OpenSSL for cross-backend verification.
        let vectors: [Vector] = [
            Vector(
                seedHex: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
                publicKeyHex: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
                spkiBase64: "MCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=",
                fingerprint: "06:e3:fd:8f:da:29:bb:60:ab:59:55:7d:e6:1e:db:0a",
                messageHex: "",
                rfc8032SignatureHex: "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b",
                cryptoKitHedgedSignatureHex: "1a55dbfbf6f85a33af80fb43998b4114213d09b09aba79d64a95de9f9edd85b02a0553ba16930350593a71748cc6823597cf5054dd1bff5a77469eeb04ecfb06"
            ),
            Vector(
                seedHex: "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
                publicKeyHex: "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
                spkiBase64: "MCowBQYDK2VwAyEAPUAXw+hDiVqStwqnTRt+vJyYLM8uxJaMwM1V8Sr0Zgw=",
                fingerprint: "de:b2:de:d3:9d:c2:6f:ce:0e:60:85:b6:fc:34:bf:6b",
                messageHex: "72",
                rfc8032SignatureHex: "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00",
                cryptoKitHedgedSignatureHex: "705be9696a16616fd7a7e135f2815403daf673a6e1c3aa20e189c36490e465bbecb4e371e6111df7395fa791b0f75740f86737d24a09dee4c7bfa7bfd8c90d0b"
            ),
            Vector(
                seedHex: "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
                publicKeyHex: "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025",
                spkiBase64: "MCowBQYDK2VwAyEA/FHNjmIYoaONpH7QAjDwWAgW7RO6MwOsXeuRFUiQgCU=",
                fingerprint: "8d:39:ba:50:ab:e5:0f:77:b6:bb:8a:e7:b6:92:7a:ff",
                messageHex: "af82",
                rfc8032SignatureHex: "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a",
                cryptoKitHedgedSignatureHex: "01aa0c62b0331a0f4d16e10fef957619a2f1bbfd03251c7f1805dd85325df358bdb2c38d662248d728829251e1defc7bf5df5cff6313626c6f049651d957560e"
            ),
        ]

        let expectedSPKIPrefix = Data([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00])
        for vector in vectors {
            let seed = try Self.hexData(vector.seedHex)
            let message = try Self.hexData(vector.messageHex)
            let rfc8032Signature = try Self.hexData(vector.rfc8032SignatureHex)
            let hedgedSignature = try Self.hexData(vector.cryptoKitHedgedSignatureHex)

            // Production pairing identity: SPKI Base64, 44-byte DER structure, and 16-byte colon-hex fingerprint.
            let identity = try AnnexPairingIdentity(privateKeyData: seed)
            #expect(identity.privateKeyData == seed)
            #expect(identity.publicKeyBase64 == vector.spkiBase64)
            let spki = try #require(Data(base64Encoded: identity.publicKeyBase64))
            #expect(spki.count == 44)
            #expect(spki.prefix(12) == expectedSPKIPrefix)
            #expect(Self.hexString(Data(spki.dropFirst(12))) == vector.publicKeyHex)

            let fingerprint = try AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64)
            #expect(fingerprint == vector.fingerprint)
            #expect(AnnexPairingIdentity.isValidFingerprint(fingerprint))

            // Curve25519.Signing through AnnexCrypto shim: public key derivation, cross-backend verification,
            // and signing. Apple CryptoKit uses hedged Ed25519 nonces while swift-crypto/BoringSSL is RFC 8032
            // deterministic; both verify each other's signatures identically.
            let signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            #expect(Self.hexString(signingKey.publicKey.rawRepresentation) == vector.publicKeyHex)
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: spki.dropFirst(12))

            #expect(publicKey.isValidSignature(rfc8032Signature, for: message))
            #expect(publicKey.isValidSignature(hedgedSignature, for: message))

            let signature = try signingKey.signature(for: message)
            #expect(signature.count == 64)
            #expect(publicKey.isValidSignature(signature, for: message))
            #if !canImport(Darwin)
            #expect(Self.hexString(signature) == vector.rfc8032SignatureHex)
            #endif

            // Single-bit flip in any signature or message must fail verification.
            for validSig in [rfc8032Signature, hedgedSignature, signature] {
                var badSignature = validSig
                badSignature[0] ^= 0x01
                #expect(!publicKey.isValidSignature(badSignature, for: message))
                #expect(!publicKey.isValidSignature(validSig, for: message + Data([0x00])))
            }
        }
    }

    @Test func pairingIdentityAndTrustedHostRejectMalformedSPKIKeysAndFingerprints() throws {
        let ephemeral = AnnexPairingIdentity()
        let restored = try AnnexPairingIdentity(privateKeyData: ephemeral.privateKeyData)
        #expect(restored.publicKeyBase64 == ephemeral.publicKeyBase64)
        let fingerprint = try AnnexPairingIdentity.fingerprint(publicKeyBase64: ephemeral.publicKeyBase64)
        #expect(try AnnexPairingIdentity.fingerprint(publicKeyBase64: restored.publicKeyBase64) == fingerprint)

        // TrustedAnnexHost normalizes uppercase verified fingerprints and round-trips through Codable.
        let endpoint = try AnnexEndpoint(host: "127.0.0.1", port: 8443)
        let pin = try AnnexCertificatePin(sha256: AnnexCertificatePin.digest(Data("cert".utf8)))
        let host = try TrustedAnnexHost(endpoint: endpoint, verifiedHostID: fingerprint.uppercased(), verifiedCertificatePin: pin)
        #expect(host.hostID == fingerprint)
        let decoded = try JSONDecoder().decode(TrustedAnnexHost.self, from: JSONEncoder().encode(host))
        #expect(decoded == host)

        // Malformed SPKI inputs must fail closed with identityMismatch.
        let validSPKI = try #require(Data(base64Encoded: ephemeral.publicKeyBase64))
        var wrongOID = validSPKI
        wrongOID[8] ^= 0x01
        let invalidKeys = [
            "not-valid-base64!!!",
            Data(validSPKI.dropFirst(12)).base64EncodedString(), // raw 32-byte key missing SPKI prefix
            Data(validSPKI.dropLast()).base64EncodedString(),    // 43 bytes
            (validSPKI + Data([0x00])).base64EncodedString(),    // 45 bytes
            wrongOID.base64EncodedString(),                      // corrupted Ed25519 OID
        ]
        for key in invalidKeys {
            #expect(throws: AnnexTransportError.identityMismatch) {
                try AnnexPairingIdentity.fingerprint(publicKeyBase64: key)
            }
        }

        // Invalid raw private key sizes must throw.
        #expect(throws: (any Error).self) { try AnnexPairingIdentity(privateKeyData: Data(repeating: 0x01, count: 31)) }
        #expect(throws: (any Error).self) { try AnnexPairingIdentity(privateKeyData: Data(repeating: 0x01, count: 33)) }

        // Malformed fingerprints must fail validation and TrustedAnnexHost construction/decoding.
        let badFingerprints = [
            "06:e3:fd:8f:da:29:bb:60:ab:59:55:7d:e6:1e:db",          // 15 bytes
            "06:e3:fd:8f:da:29:bb:60:ab:59:55:7d:e6:1e:db:0a:ff",    // 17 bytes
            "06:e3:fd:8f:da:29:bb:60:ab:59:55:7d:e6:1e:db:gg",       // non-hex
            "06e3fd8fda29bb60ab59557de61edb0a",                       // missing colons
            "06:e3:fd:8f:da:29:bb:60:ab:59:55:7d:e6:1e:db:0a:",      // trailing colon
        ]
        for bad in badFingerprints {
            #expect(!AnnexPairingIdentity.isValidFingerprint(bad))
            #expect(throws: AnnexTransportError.identityMismatch) {
                try TrustedAnnexHost(endpoint: endpoint, verifiedHostID: bad, verifiedCertificatePin: pin)
            }
        }
    }
}
