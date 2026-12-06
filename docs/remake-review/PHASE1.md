# Phase 1 Implementation Spec — Platform-Free Core & Native Linux CI

> **Target Implementer:** `go-ui-feedback` · **Baseline:** `origin/main` `c47360237` (post `#941`, `#942`, `#944`; accounts for open `#955`)
> **Goal:** Make the **root `Package.swift`** compile and test **>90% of all package logic (~2,080–2,140 of 2,286 tests)** natively on Linux (`swift:6.2-noble`), enforce the Linux/Darwin architectural boundary at compile time, drop `opentelemetry-swift-core` (keeping 100% of R4 OTLP export and R5 Diagnostics), retire the `scope.json` copy-projection + `#955` regex guard, and cut Mac PR `swift-packages` minutes by **~70–85%** — while keeping `main` 100% shippable and zero `Views/` files broken after every PR.

---

## 1. Building on `#941`, `#942`, and `#955` (What Exists Today & What Replaces It)

| Existing Piece | Current Role on `main` (`c47360237`) | Fate in Phase 1 |
|---|---|---|
| **`#941`** (`e1071b18c`) | Makes `ci-linux.yml` required by `CI result`; Mac `swift-packages` waits on Linux preflight; tightens job/step timeouts. | **Keep & Upgrade:** `ci-linux.yml` stays required, upgrades from `portable.py` copy-slice to `swift test --enable-code-coverage` directly on root `Package.swift`. |
| **`#942`** (`c47360237`) | Split pure `*Models.swift` out of `AnnexEndpoint`, `AnnexIO`, `AnnexNetwork`, `AnnexOTLPExport`, `CompanionIconStore`; runs 128 files / **585 tests (25.6%)** via `scope.json` + `portable.py` copy-projection. Still leaves `AnnexTransport`, `CompanionLiveService`, `CompanionLiveTerminal`, `CompanionTelemetryPump`, and **1,701 tests (74.4%)** on Mac. | **Build Directly On:** Keeps every `*Models.swift` split `#942` already did! Extends seams to the remaining 31 files so root `Package.swift` builds natively on Linux, then retires `portable.py` + `Package.swift.template` + `scope.json` in PR 1.6. |
| **`#955`** *(open)* | Adds `scripts/ci/linux_scope_dependencies.py` (135-line regex guard in `Plan`) to catch new Swift files omitted from `scope.json`. | **Transitional → Retired in PR 1.6:** Keep active through PRs 1.1–1.5 while `scope.json` still exists; delete cleanly in PR 1.6 once root `Package.swift` enforces the boundary via the Swift compiler. |
| **Coverage Ratchet (`scripts/coverage.sh`)** | Runs on Mac only; `#941` kept all 2,286 tests running on Mac too ("0 min saved") because LCOV union dropped lines. | **Solved Cleanly Without Union:** Run `llvm-cov export --summary-only` JSON (identical format!) on **Linux** for `ClubhouseProtocol` + `ClubhouseCore`, and on **Mac** for `ClubhouseDarwin`. Zero LCOV union needed, zero coverage lowered! |

---

## 2. Target Package & Xcode Architecture (Zero View-Churn Strategy)

### 2.1 Critical Xcode Constraint Verified in `Annex.xcodeproj/project.pbxproj`
- `Annex/Annex/` is a `PBXFileSystemSynchronizedRootGroup`.
- `Transport/*.swift` is excluded from that group (`membershipExceptions`) because the app links the local SPM library `ClubhouseTransport` (and 45 `Views/` files write `import ClubhouseTransport`).
- `Companion/Domain` and `Companion/Adapters` are compiled **directly into the `ClubhouseGo` app target** via the synchronized group (so `Views/` accesses them as `internal` without `import CompanionDomain`, and `AnnexTests/` uses `@testable import ClubhouseGo`).

**Phase 1 Rule (prevents a 100-file `public`-access explosion):**
1. Keep a **2-line Darwin umbrella target `ClubhouseTransport`** (`@_exported import ClubhouseProtocol` + `@_exported import ClubhouseDarwin`) so **zero `Views/` files change imports in Phase 1**.
2. Keep `Companion/` files under `Annex/Annex/Companion/` (splitting only `DarwinAdapters/` beside `Domain/` and `Adapters/`) so `Annex.xcodeproj` continues compiling `Companion/` directly into `ClubhouseGo` with **zero `public` churn** in Phase 1. (Phase 2/3 can flip `ClubhouseUI` to `import ClubhouseCore` when views are rewritten.)
3. Update `scripts/isolated-deinit-policy.json` in the same PR whenever any file moves path!

### 2.2 Target Dependency Map in Root `Package.swift`

```
ALL PLATFORMS (Linux swift:6.2-noble + macOS/iOS):
  ClubhouseProtocol   [path: Annex/Annex/Transport/Protocol]
      deps: swift-crypto (Crypto)                  <-- ZERO Apple frameworks, NO OpenTelemetry
  ClubhouseCore       [path: Annex/Annex/Companion, sources: ["Domain", "Adapters"]]
      deps: ClubhouseProtocol, swift-markdown (Markdown)
  AnnexTestSupport    [path: Tests/ClubhouseTransportTests/Support]
      deps: ClubhouseProtocol
  ClubhouseProtocolTests  [path: Tests/ClubhouseProtocolTests, resources: [.copy("Fixtures")]]
      deps: ClubhouseProtocol, AnnexTestSupport
  ClubhouseCoreTests      [path: Tests/ClubhouseCoreTests]
      deps: ClubhouseCore, ClubhouseProtocol, AnnexTestSupport

#if os(macOS) || os(iOS)  (Darwin-only — skipped automatically by SPM on Linux):
  ClubhouseDarwin         [path: Annex/Annex/Transport/Darwin + Annex/Annex/Companion/DarwinAdapters]
      deps: ClubhouseProtocol, ClubhouseCore       <-- Security, Keychain, SecTrust, URLSessionWS,
                                                       Bonjour NetService, ImageIO, UTType, UIKit,
                                                       CoreGraphics, AttributedString Markdown bridge
  ClubhouseTransport      [path: Annex/Annex/Transport/Umbrella]   (2-line @_exported re-export!)
      deps: ClubhouseProtocol, ClubhouseDarwin
  ClubhouseDarwinTests    [path: Tests/ClubhouseDarwinTests, resources: [.copy("Fixtures")]]
      deps: ClubhouseTransport, ClubhouseDarwin, ClubhouseCore, AnnexTestSupport
  FramebriarAdoptionTests [path: Tests/FramebriarAdoption/Tests/AdoptionTests]
      deps: Framebriar
```

> **Note on `ClubhouseDarwin` path:** SwiftPM requires one `path` per target. Place Darwin-only Transport files in `Annex/Annex/Transport/Darwin/` (`ClubhouseDarwinTransport` target, `public` API) and Darwin-only Companion files in `Annex/Annex/Companion/DarwinAdapters/` (`ClubhouseDarwinCompanion` target, `internal` inside app target, `public` only where `ClubhouseDarwinTests` needs it) — or put both under a single `Annex/Annex/Darwin/{Transport,Companion}/` folder inside one `ClubhouseDarwin` target! **Recommended: two small Darwin targets (`ClubhouseDarwinTransport` + `ClubhouseDarwinCompanion`)** so `ClubhouseDarwinTransport` stays strictly below `ClubhouseCore` (zero circularity: `ClubhouseProtocol` → `ClubhouseDarwinTransport` for Transport, and `ClubhouseCore` → `ClubhouseDarwinCompanion` for Domain/Adapters!).

Let's verify that DAG — **100% acyclic:**
```
ClubhouseProtocol (Linux + Darwin)
  ├──► ClubhouseCore (Linux + Darwin) ──► ClubhouseDarwinCompanion (Darwin)
  └──► ClubhouseDarwinTransport (Darwin) ──► ClubhouseTransport umbrella (Darwin)
                                                    ▲
                                            ClubhouseGo App (iOS)
```

---

## 3. Exact File Moves & Classification (Every File Accounted For)

### 3.1 `Annex/Annex/Transport/` (44 files at `c47360237`)

| Destination Target | Exact Files | Count | SLOC | Notes |
|---|---|---:|---:|---|
| **`ClubhouseProtocol`** *(Linux + Darwin)* | **All 30 files already in `scope.json` `transport_sources`** (`AnnexAgentAddress`, `AnnexAgentBuffer`, `AnnexAppTelemetry`, `AnnexAppUpdate`, `AnnexClientInfo`, `AnnexClientInfoLock`, `AnnexClock`, `AnnexCommands`, `AnnexDiagnosticSettings`, `AnnexDispatcherSettings`, `AnnexEndpointModels`, `AnnexFeedbackDiagnostics` *(deleted in PR 1.1)*, `AnnexFullEvent`, `AnnexHTTPValidation`, `AnnexHelperRouting`, `AnnexIOModels`, `AnnexNetworkModels`, `AnnexOTLPModels`, `AnnexProviderControl`, `AnnexProviderControlV2`, `AnnexRemoteWorkflows`, `AnnexReplay`, `AnnexStreamDiagnostic`, `AnnexTelemetry`, `AnnexTelemetryHandshake`, `AnnexTerminal`, `AnnexTraceContext`, `AnnexUIAction`, `AnnexWire`, `AnnexZIPListing`) **PLUS 6 newly portable files:**<br>• `AnnexEndpoint.swift` (uses `swift-crypto` `SHA256`)<br>• `AnnexPairing.swift` (uses `swift-crypto` `SHA256` + `Curve25519` + Protocol #1)<br>• `AnnexCredentials.swift` (split `KeychainAnnexCredentialStore` to Darwin; keep `AnnexCredential` + `AnnexCredentialStore` + `MemoryAnnexCredentialStore`)<br>• `AnnexOTLPExporter.swift` (extracted from lines 46–134 of `AnnexOTLPExport.swift` — zero `URLSession`, uses `AnnexOTLPTransport`!)<br>• `AnnexRediscovery.swift` (uses Protocol #2 `AnnexDiscovering` + `AnnexTrustProbing`)<br>• `AnnexTransport.swift` (uses Protocol #1 `AnnexPinnedTransportIO` + `AnnexClientIdentityProtocol`) | **35–36** | **~4,950** | **82% of Transport SLOC runs on Linux!** |
| **`ClubhouseDarwinTransport`** *(Darwin only)* | **9 genuinely Darwin files:**<br>• `AnnexClientIdentity.swift` (`Security` RSA/Ed25519)<br>• `AnnexKeychainStores.swift` (`KeychainAnnexPairingStore` from `AnnexPairingStore.swift` + `KeychainAnnexCredentialStore` from `AnnexCredentials.swift`; keep `AnnexSavedPairing` model in `ClubhouseProtocol` if archive is pure, or keep `AnnexPairingStore.swift` in Darwin)<br>• `AnnexIO.swift` (`Security` `SecTrust` + `URLSessionWebSocketTask`)<br>• `AnnexFullEventIO.swift` (`AnnexPinnedSessionDelegate` + `URLSession`)<br>• `AnnexTrustProbe.swift` (`Security` + `URLSession`)<br>• `AnnexDiscovery.swift` (`NetService` / Bonjour)<br>• `AnnexNetwork.swift` (`SecCertificateCreateWithData`)<br>• `AnnexTransportRegistry.swift` (composes Darwin `AnnexIO` + `AnnexClientIdentity` + `KeychainAnnexPairingStore`)<br>• `AnnexOTLPHTTP.swift` (lines 1–45 of `AnnexOTLPExport.swift` — `URLSession` HTTP transport)<br>*(Note: `AnnexClientInfo.swift` already compiles on Linux via `#if canImport(UIKit)` from `#942`!)* | **9** | **~1,080** | **All `#847` security/mTLS/Keychain/pinning code stays untouched on macOS!** |
| **`ClubhouseTransport`** *(Darwin umbrella)* | `ClubhouseTransportUmbrella.swift` (`@_exported import ClubhouseProtocol` / `@_exported import ClubhouseDarwinTransport`) | **1** | **4** | Zero `Views/` import churn. |

### 3.2 `Annex/Annex/Companion/` (Domain 89 files + Adapters 26 files = 115 files)

| Destination Target | Exact Files | Count | SLOC | Notes |
|---|---|---:|---:|---|
| **`ClubhouseCore`** *(Linux + Darwin)* | **All 75 Domain + 23 Adapters files already in `scope.json`**, **PLUS 7 newly portable files:**<br>• `CompanionDeviceCopy.swift` (10 SLOC — already pure!)<br>• `CompanionDispatcherDismissal.swift` (16 SLOC — already pure!)<br>• `CompanionIconCatalog.swift` (13 SLOC — already pure!)<br>• `CompanionTelemetryPump.swift` (95 SLOC — unlocked once `AnnexOTLPExporter` moves to `ClubhouseProtocol`!)<br>• `CompanionHTMLPreviewPolicy.swift` (152 SLOC — uses `swift-crypto` `SHA256`)<br>• `CompanionHTMLTemporaryCopy.swift` (91 SLOC — uses `swift-crypto` `SHA256` + already has `#if canImport(Glibc)`)<br>• `CompanionLiveTerminal.swift` (249 SLOC — unlocked once `AnnexTransport` moves to `ClubhouseProtocol`!)<br>• `CompanionLiveService.swift` (2,758 SLOC — unlocked via Protocol #3 `CompanionIconStoring` + Protocol #4 `CompanionImageProcessing`!)<br>*(Optional PR 1.7 stretch: split `CompanionMarkdown` pure AST from Darwin `AttributedString` inline-intent renderer to also bring `CompanionMarkdown`, `CompanionMarkdownFilePreview`, `CompanionMessageSlices` [+580 SLOC] to Linux.)* | **106** | **~18,300** | **93.8% of Domain+Adapters SLOC runs on Linux!** |
| **`ClubhouseDarwinCompanion`** *(Darwin only, path `Annex/Annex/Companion/DarwinAdapters/`)* | **9 genuinely Darwin files:**<br>• `CompanionIconStore.swift` (`ImageIO` / `UTType` — conforms to `CompanionIconStoring`)<br>• `CompanionImageProcessor.swift` (`ImageIO` / `UTType` — conforms to `CompanionImageProcessing`)<br>• `CompanionArtifactExport.swift` (`ImageIO` / `UTType`)<br>• `CompanionPastedImages.swift` (`UTType`)<br>• `CompanionInstallReset.swift` (`Security` `SecItemDelete` — **upgrade-safety guard!**)<br>• `CompanionMarkdown.swift`, `CompanionMarkdownFilePreview.swift`, `CompanionMarkdownBlockPreview.swift`, `CompanionMessageSlices.swift` *(Darwin Foundation `InlinePresentationIntent` / `CoreGraphics` — stays here until optional PR 1.7 splits AST vs `AttributedString`)*<br>*(Note: `CompanionPreferences.swift` & `CompanionContentAcceptanceFixture.swift` already compile on Linux via `#if canImport(UIKit)` from `#942`!)* | **9** | **~1,210** | Minimal Apple media/Security/AttributedString surface. |

---

## 4. The 4 Narrow Protocols (Exact Seams)

Every protocol uses `Sendable` and lives in `ClubhouseProtocol` (Protocols 1–2) or `ClubhouseCore` (Protocols 3–4). No behavior changes — Darwin concrete types simply conform to them.

### Protocol 1: `AnnexPinnedIO` + `AnnexClientIdentityProviding` *(in `ClubhouseProtocol`)*
Decouples `AnnexTransport.swift` (865 SLOC) and `AnnexPairing.swift` (86 SLOC) from Darwin `Security` / `URLSessionWebSocketTask`.
```swift
public protocol AnnexClientIdentityProviding: Sendable {
    var publicKeyBase64: String { get }
    var fingerprint: String { get }
    func sign(_ data: Data) throws -> Data
}

public protocol AnnexPinnedIO: Sendable {
    func request(
        endpoint: AnnexEndpoint,
        pin: AnnexCertificatePin,
        identity: (any AnnexClientIdentityProviding)?,
        method: String,
        path: String,
        query: [URLQueryItem],
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval
    ) async throws -> AnnexHTTPResponse

    func openWebSocket(
        endpoint: AnnexEndpoint,
        pin: AnnexCertificatePin,
        identity: any AnnexClientIdentityProviding,
        headers: [String: String]
    ) async throws -> any AnnexWebSocketChannel
}
```
- **Darwin conformers (`ClubhouseDarwinTransport`):** `AnnexClientIdentity` conforms to `AnnexClientIdentityProviding`; `AnnexIO` conforms to `AnnexPinnedIO`.
- **Linux/test conformers (`AnnexTestSupport`):** Existing `ScriptedAnnexTransport` / `MockPinnedIO` drive the real `AnnexTransport` actor natively on Linux!

### Protocol 2: `AnnexDiscovering` + `AnnexTrustProbing` *(in `ClubhouseProtocol`)*
Decouples `AnnexRediscovery.swift` (43 SLOC) from Darwin `NetService` (`AnnexDiscovery`) and `SecTrust` (`AnnexTrustProbe`).
```swift
public protocol AnnexDiscovering: Sendable {
    func states() async -> AsyncStream<[AnnexDiscoveredService]>
    func start() async
    func stop() async
}

public protocol AnnexTrustProbing: Sendable {
    func inspect(endpoint: AnnexEndpoint) async throws -> AnnexCertificatePin
}
```
- **Darwin conformers:** `AnnexDiscovery`, `AnnexTrustProbe`.

### Protocol 3: `CompanionIconStoring` *(in `ClubhouseCore`)*
Decouples `CompanionLiveService.swift` (2,758 SLOC) from `CompanionIconStore` (`ImageIO` / `UTType`).
```swift
@MainActor protocol CompanionIconStoring: AnyObject {
    func hasCached(reference: CompanionIconReference) -> Bool
    func store(data: Data, for reference: CompanionIconReference) throws
    func prune(retaining references: Set<CompanionIconReference>)
}
```
- **Darwin conformer (`ClubhouseDarwinCompanion`):** `CompanionIconStore` (keeps exact disk cache, ImageIO decoding, and SHA-256 verification).
- **Default in `CompanionLiveService.init`:** Accepts `iconStore: (any CompanionIconStoring)? = nil` (app root injects `CompanionIconStore.shared`; Linux tests pass a 15-line `InMemoryIconStore`).

### Protocol 4: `CompanionImageProcessing` *(in `ClubhouseCore`)*
Decouples `CompanionLiveService` / `CompanionStore` attachment upload preparation from `ImageIO` / `UTType` resizing.
```swift
protocol CompanionImageProcessing: Sendable {
    func prepareUpload(data: Data, mimeType: String, limits: CompanionAttachmentLimits) throws -> CompanionPreparedImage
}
```
- **Darwin conformer (`ClubhouseDarwinCompanion`):** `CompanionImageProcessor`.
- **Linux/test conformer:** Pass-through stub validating byte limits (`limits.maxBytes`) without `CGImageSource`.

---

## 5. `swift-crypto` & OpenTelemetry Removal Plan

### 5.1 Drop `opentelemetry-swift-core` First (PR 1.1)
1. Remove `.package(url: "https://github.com/open-telemetry/opentelemetry-swift-core.git", exact: "2.6.0")` from `Package.swift`, `Package.resolved`, and `scripts/ci/linux/Package.swift.template`.
2. In `AnnexTraceContext.swift`: replace `SpanContext` storage with `public let traceID: String` + `public let spanID: String` + `public let flags: String` (all already parsed & validated in `init?(traceparent:tracestate:)`!).
3. In `AnnexTelemetry.swift`: replace `TracerProviderSdk` + `AnnexLocalSpanProcessor` + `SpanExporter` with a direct thread-safe (`NSLock`) ring buffer (`AnnexSpanBuffer`, max 512 records) + native `AnnexDiagnosticSpan` writing typed fields directly into `AnnexDiagnosticRecord`. Generate 16-byte/8-byte random hex `traceID`/`spanID` via `SystemRandomNumberGenerator` (100% portable, CSPRNG on both Darwin & Linux).
4. Keep `AnnexOTLPModels.swift` (`AnnexOTLPJSON.encode`), `AnnexOTLPExport.swift` (`AnnexOTLPExporter`, `AnnexOTLPHTTP`), `CompanionTelemetryPump.swift`, `AnnexTelemetryHandshake.swift`, and `CompanionDiagnosticsView.swift` **100% intact and wire-identical**.
5. Delete switched-off `AnnexFeedbackDiagnostics.swift` (133 SLOC, `reportDiagnosticsSendingEnabled = false`) per `#817` (or keep as a separate micro-PR if preferred).
6. Update `TelemetryTests.swift` and `UIActionTelemetryTests.swift` to drop `import OpenTelemetryApi` / `import OpenTelemetrySdk`.

### 5.2 Add Apple's `swift-crypto` (PR 1.2)
1. Add `.package(url: "https://github.com/apple/swift-crypto.git", exact: "3.10.0")` *(pin exact version matching Swift 6.2)* to `Package.swift` and `Annex.xcodeproj` (linked automatically via `ClubhouseProtocol` / `ClubhouseCore`).
2. Add a 6-line helper file `AnnexCrypto.swift` in `ClubhouseProtocol`:
   ```swift
   #if canImport(CryptoKit)
   @_exported import CryptoKit
   #else
   @_exported import Crypto
   #endif
   ```
   - **Zero runtime risk on iOS/macOS:** On Darwin, `swift-crypto` delegates directly to Apple's OS `CryptoKit` (zero BoringSSL linked into the iOS binary!).
   - **Full Linux parity:** On Ubuntu `swift:6.2-noble`, `Crypto` provides identical `SHA256` and `Curve25519` APIs.
3. Update the 4 files (`AnnexEndpoint.swift`, `AnnexPairing.swift`, `CompanionHTMLPreviewPolicy.swift`, `CompanionHTMLTemporaryCopy.swift`) to use `AnnexCrypto` (or `#if canImport(CryptoKit) import CryptoKit #else import Crypto #endif`).

---

## 6. Exact PR Order (Every PR Shippable & Reversible)

Each PR keeps `main` green, TestFlight-buildable, and passes all `#847` security/privacy/data-loss guard rails.

| PR | Scope & Title | Files Touched | Tests Unlocked on Linux | Mac CI Savings & Verification |
|---|---|---|---|---|
| **PR 1.1** | **Drop `opentelemetry-swift-core` while preserving OTLP JSON export & Diagnostics (`#817`)** | `Package.swift`, `Package.resolved`, `AnnexTelemetry.swift`, `AnnexTraceContext.swift`, `TelemetryTests.swift`, `UIActionTelemetryTests.swift`, `scripts/ci/linux/Package.swift.template` | Keeps 585 Linux tests passing, **−15–25s clean build** on both Linux & Mac | Zero behavior change; `AnnexOTLPJSON` & `TelemetryHandshakeTests` pass unchanged on both platforms. |
| **PR 1.2** | **Add `swift-crypto` shim and port SHA-256 / Curve25519 files** | `Package.swift`, `Package.resolved`, `AnnexCrypto.swift`, `AnnexEndpoint.swift`, `AnnexPairing.swift`, `CompanionHTMLPreviewPolicy.swift`, `CompanionHTMLTemporaryCopy.swift`, `scope.json` | **+~55 tests** (~640 on Linux) | Verified on Linux (`ci-linux.yml`) + Mac (`swift test` + Xcode build). |
| **PR 1.3** | **Introduce Protocols #1–#4 (`AnnexPinnedIO`, `AnnexDiscovering`/`AnnexTrustProbing`, `CompanionIconStoring`, `CompanionImageProcessing`)** | `AnnexTransport.swift`, `AnnexIO.swift`, `AnnexClientIdentity.swift`, `AnnexRediscovery.swift`, `AnnexDiscovery.swift`, `AnnexTrustProbe.swift`, `CompanionLiveService.swift`, `CompanionIconStore.swift`, `CompanionImageProcessor.swift`, `AnnexOTLPExport.swift` (split `AnnexOTLPExporter.swift` + `AnnexOTLPHTTP.swift`), `AnnexCredentials.swift` (split Keychain store) | Pure refactor prep (still builds Mac + existing Linux scope) | All 2,286 Mac tests + Xcode build + `#847` security tests pass unchanged. |
| **PR 1.4** | **Split `Package.swift` into real `ClubhouseProtocol`, `ClubhouseCore`, `ClubhouseDarwin*`, and `ClubhouseTransport` umbrella** | `Package.swift`, `Annex/Annex.xcodeproj/project.pbxproj` (`membershipExceptions` updated for `Transport/Protocol` + `Transport/Darwin`), `scripts/isolated-deinit-policy.json`, move 9 Darwin Transport files to `Transport/Darwin/`, move 9 Darwin Companion files to `Companion/DarwinAdapters/`, split `Tests/` into `ClubhouseProtocolTests`, `ClubhouseCoreTests`, `ClubhouseDarwinTests` | **Root `Package.swift` now builds & tests natively on Linux: ~2,080–2,140 tests (>91% of package suite!)** | `Annex.xcodeproj` links `ClubhouseTransport` umbrella — **zero `Views/` edits!** All Mac tests + Xcode build + Release build green. |
| **PR 1.5** | **Switch `ci-linux.yml` to native root `swift test --enable-code-coverage` + per-target Linux coverage ratchet** | `.github/workflows/ci-linux.yml`, `scripts/coverage.sh` (add `--platform linux\|darwin` reading `llvm-cov export --summary-only` JSON), `coverage-baseline.json` (split baselines for `ClubhouseProtocol`, `ClubhouseCore`, `ClubhouseDarwinTransport`, `ClubhouseDarwinCompanion`) | **~2,100+ tests + coverage ratchet enforced on Linux in ~3.5–5 min!** | Proves exact parity against Mac `swift test` for 2–3 PRs before gating Mac down. |
| **PR 1.6** | **Skip duplicate Mac `swift-packages` on pure-core PRs & retire `scope.json` / `portable.py` / `#955` regex guard** | `.github/workflows/ci.yml`, `scripts/ci/changes.py` (add `darwin_swift=true\|false` rule: triggers Mac `swift test --filter ClubhouseDarwinTests` only when `Transport/Darwin/`, `Companion/DarwinAdapters/`, `ClubhouseDarwinTests/`, or `Vendor/Framebriar/` change; `ci-rolling.yml` keeps full Mac `swift test` on `main`!), delete `scripts/ci/linux/{portable.py,scope.json,Package.swift.template}` and `#955`'s `linux_scope_dependencies.py` | **Compiler-enforced Linux boundary; zero `scope.json` drift forever!** | **Mac `swift-packages` drops from 8.5m on ~70% of PRs → skipped on ~80% of PRs, and ~1.5–2m when Darwin changes!** |
| **PR 1.7 *(Optional)*** | **Split `CompanionMarkdown` AST from Darwin `AttributedString` bridge** | `CompanionMarkdownAST.swift` (Linux `ClubhouseCore`), `CompanionMarkdownAttributed.swift` (`ClubhouseDarwinCompanion`) | **+~60–80 more Markdown/slicing tests on Linux** (~2,180+ total) | Sets up Phase 2 incremental streaming Markdown (`#828`) on Linux! |

---

## 7. CI Changes & Verification Checklist for `go-ui-feedback`

### 7.1 `ci-linux.yml` After PR 1.5
```yaml
jobs:
  linux-core:
    name: Swift Core & Protocol (Linux)
    runs-on: ubuntu-latest
    container: swift:6.2-noble
    timeout-minutes: 10
    steps:
      - uses: actions/checkout@v4
        with: { persist-credentials: false }
      - uses: actions/cache@v4
        with:
          path: |
            .build
            !.build/coverage
            !.build/*/*/codecov
          key: swiftpm-linux-6.2-${{ hashFiles('Package.swift', 'Package.resolved') }}
      - name: Build, test, and verify coverage on root Package.swift
        run: |
          swift test --enable-code-coverage --xunit-output linux-package-results.xml
          scripts/coverage.sh --skip-tests --check --platform linux
```
- Notice: **zero Python file-copying**, **cached `.build`** (`swift-markdown` + `swift-crypto` compile once!), **native `llvm-cov` JSON coverage ratchet** for `ClubhouseProtocol` and `ClubhouseCore`!

### 7.2 `scripts/ci/changes.py` Routing Rules After PR 1.6
- Changes in `Annex/Annex/Transport/Protocol/**`, `Annex/Annex/Companion/{Domain,Adapters}/**`, `Tests/{ClubhouseProtocolTests,ClubhouseCoreTests}/**` → **`linux=true`, `darwin_swift=false`** (plus `app=true` only when product code changed, not test-only PRs!).
- Changes in `Annex/Annex/Transport/Darwin/**`, `Annex/Annex/Companion/DarwinAdapters/**`, `Tests/ClubhouseDarwinTests/**`, `Package.swift`, `Vendor/Framebriar/**` → **`linux=true`, `darwin_swift=true`** (runs all `#847` Keychain/mTLS/pinning/Node TLS tests on Mac in ~1.5–2 min!).
- `ci-rolling.yml` on `main` → **always runs full Mac `swift test`** across all targets (preserving `#653` Rule #5: Linux passing never silently hides a Darwin Foundation quirk).

### 7.3 Phase 1 Acceptance Criteria (Done Definition)
1. `swift test --enable-code-coverage` on `ubuntu-latest` (`swift:6.2-noble`) builds root `Package.swift` directly and executes **≥ 2,050 passing tests** in **≤ 5.5 minutes** (warm cache).
2. `Package.swift` has **zero** `opentelemetry-swift-core` dependency; OTLP JSON export (`AnnexOTLPJSON` + `AnnexOTLPExporter`) and `CompanionDiagnosticsView` pass all existing telemetry/privacy tests.
3. All `#847` security/privacy/data-loss guard-rail suites (`PinnedWebSocketTests`, `PinnedIOTests`, `PinnedCommandRefusalTests`, `AdversarialTests`, `RegistryTests`, `DiagnosticPrivacyTests`, `CompanionLocalDrafts`, `CompanionInstallReset` upgrade test) pass on macOS with zero skipped assertions.
4. `scripts/ci/linux/scope.json`, `portable.py`, `Package.swift.template`, and `#955`'s regex script are deleted; adding an `import UIKit` or `import Security` inside `ClubhouseProtocol` or `ClubhouseCore` fails `ci-linux.yml` at compile time.
5. `Annex.xcodeproj` builds Debug & Release cleanly and boots in TestFlight configuration with zero changes to `Companion/Views/` business behavior.
