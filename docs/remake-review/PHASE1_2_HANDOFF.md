# Phase 1.2 handoff

No Phase 1.2 source changes were started. Begin on a fresh branch from current
origin/main. The approved specification is PHASE1.md on go-remake-review/report
(9065606f8), sections 5.2 and 6. Phase 1.1 merged as #962 / b7461ecc8.

- Pin Apple's swift-crypto 3.10.0 as specified. Keep Darwin on CryptoKit and use
  Crypto on Linux; do not change hashing, fingerprint validation, pairing, or
  trust behavior. Keep transport/pairing boundary changes for 1.3/1.4, which
  require ci:full and independent security review.
- Relevant imports: Transport/AnnexEndpoint.swift, Transport/AnnexPairing.swift,
  Companion/Domain/CompanionHTMLPreviewPolicy.swift and
  Companion/Domain/CompanionHTMLTemporaryCopy.swift. Existing SHA256 expressions
  can remain verbatim behind conditional imports. The proposed AnnexCrypto.swift
  re-export helper needs its synchronized-root membership exception checked.
  Companion files compile directly into the app as well as the package.
- Check the test imports too: AnnexContractChatPagesTests,
  CompanionHTMLSharedFixtureTests, CompatHarnessSupport and
  CompanionZIPFixtureTests directly import CryptoKit. Darwin-only image,
  registry, network and UI files can keep their native imports.
- The root package still mixes Darwin services. The shim alone will not make
  the entire package Linux-ready; the protocol boundary and real target split
  follow. Keep scope.json and its Plan guard until Phase 1.6 retires them.
- Package.resolved is generated: let SwiftPM/Xcode resolve it, including origin
  hashes and transitive pins. After 1.1 it contains Markdown/cmark, no OTel or
  Atomics. Do not restore those stale pins.
- Use real digest/signature fixtures and retain #847 oracles. Actual Linux CI is
  the Linux proof; no local Docker/VM runner has been approved. Route every local
  compile/test through /tmp/go-slot (pkg for no simulator, UI for simulator).
  Xcode needs -jobs "$GO_XCODE_JOBS" and OTHER_SWIFT_FLAGS="$GO_SWIFT_FLAGS".
  Desktop has priority. Author and committer email must be me@mason-allen.com.
- Keep telemetry: the OTLP serializer, HTTP exporter, consent/pump and handshake
  were unchanged in 1.1. OTLPExportTests.OTLPWireBytesMatchThePreRemovalGolden
  pins exact canonical JSON bytes. Raw JSON object-key order is unspecified.
  Telemetry capture uses AnnexSpanBuffer and AnnexDiagnosticSpan with generation
  fences and existing caps. FeedbackDiagnostics remains because it has app callers.

Live telemetry acceptance passed on the
go-ui-feedback/telemetry-live-proof branch. Its product source is unchanged from
b7461ecc8; only the disposable desktop collector, UI journey and harness differ.
See TELEMETRY_LIVE_PROOF.md for counts and limits. Private receive evidence and trace IDs accompany the final parent report.
