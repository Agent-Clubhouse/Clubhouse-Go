# Clubhouse Go Hybrid Remake — Approved Decisions & Recomputed Impact

> **Date:** 2026-12-06 · **Branch:** `go-remake-review/report` (merged with `origin/main` `c47360237`) · **Status:** Approved constraints recorded (no product code changed)

---

## 1. Recorded User Decisions (Approved 2026-12-06)

- **Strategy:** **Option (c) — Hybrid ("Platform-Free Core Extraction + Strangler UI Rewrite")** approved across all phases in order, reversible at every step. `main` stays shippable after every PR; all pairing, security, mTLS, draft/finished persistence, and `CompanionInstallReset` (`companion.installMarker.v1`) upgrade-safety guards remain intact.
- **KEEP (non-negotiable):**
  - **R4 & R5** — Telemetry export (OTLP collector) and Diagnostics (local capture, inspection, reviewed JSON export).
  - **R9** — Phone Terminal (optional `SwiftTerm` swap in Phase 3 is acceptable as long as the full feature is kept).
  - **R10** — Phone CLI Provider Switching (critical for unblocking an agent when its current provider hits quota max).
  - **R11** — Desktop self-update from the phone.
  - **R13** — Rich, inline file previews with tap-for-full-content across all key types (**HTML, Markdown, Images, PDF, JSON/CSV, ZIP, Code**), designed to feel effortless and content-first (do **not** fall back to bare Quick Look unless a type genuinely matches that quality).
- **CUT:**
  - **R3** — Dead `CompanionChangesView` (**already deleted in PR `#944`**, `739d3cc36`).
  - **R6** — Redundant Review-all pager (`CompanionReviewView`, `CompanionReviewModel`, `CompanionFullReview` — **314 product SLOC** + UI tests).
- **Design Direction (Phase 3 Theme):**
  - **Thinner, more obvious, far fewer words, content-first UI** — spotlighting the user's work: chats, agents, rich inline content, and immediate actions instead of explanatory paragraphs, chrome labels, and nested menus.
- **Unanswered Defaults (Applied & Flagged for Confirmation Before Execution):**
  - **R12 (Helper Presets editor vs. Quota visibility):** Default = **keep read-only Usage / Plan Limits & Auto Quota visibility** (essential alongside R10 so the user can see when a provider is at quota max), **drop the Helper Presets editor** (`CompanionHelperPresetsView.swift`, ~450 SLOC incl. edit commands) so preset configuration stays on desktop. *(Flagged: confirm before Phase 3 deletion.)*
  - **Dispatcher button in agent chat headers:** Note that PR **`#931` (`fd9d3d139`) already landed** a Dispatcher action in agent chat headers on `main`. Per our recommendation ("keep agent chat header clean — Dispatcher is 2 taps via Back → FAB"), our Phase 3 comps show the cleaner header **by default** and explicitly flag `#931` so the user can choose whether to keep or remove the in-chat Dispatcher shortcut before Phase 3 builds the chat header.

---

## 2. Answers to the Three Technical Questions

### (a) Does "unreachable" refer only to the Changes view (R3), not the terminal? ("is this an old one?")

**Yes — "unreachable" referred ONLY to R3 (`CompanionChangesView.swift`, 295 lines), NOT the terminal.**

- **`CompanionChangesView.swift` (R3)** had zero navigation entry points anywhere in the app and was **already deleted in PR `#944` (`739d3cc36`)**.
- **There is NO old or second terminal in Clubhouse Go.** There is only one terminal implementation (**2,046 SLOC** across 9 files: `AnnexTerminal.swift`, `CompanionTerminal.swift`, `CompanionTerminalScreen.swift`, `CompanionTerminalLinks.swift`, `CompanionLiveTerminal.swift`, `CompanionPreviewTerminal.swift`, `CompanionTerminalView.swift`, `CompanionAgentBufferView.swift`, `CompanionAgentBufferPresentation.swift`), and it is **live and reachable** from:
  1. Project page & Home project menu (`.project` shell),
  2. Agent row long-press menu (`.agentShell` worktree shell), and
  3. Terminal-mode agent PTYs (`.agentPTY`) + read-only agent buffer snapshots (`CompanionAgentBufferView`).
- **Why you may have seen a terminal say "unavailable" / "not reachable":** `CompanionTerminalAvailability.of(_:host:)` (`CompanionTerminal.swift:65–85`) disables the button when a computer is offline/reconnecting (`"Reconnect to <host> to open a terminal."`), and open bug `#861` causes a transient `"Update Clubhouse on your computer..."` message if opened mid-reconnect.
- **Terminal path going forward:** Keep the terminal feature 100%. Note that the existing hand-written VT100 parser (`CompanionTerminalScreen.swift`, 455 SLOC) is *already* pure Swift and already runs on Linux in `scope.json`. Swapping the parser + custom renderer (`CompanionTerminalView.swift`, 586 SLOC) to `SwiftTerm` remains an optional Phase 3 maintenance optimization (not required for Phase 1–2).

---

### (b) Can we drop the OpenTelemetry SDK (`#817`) while keeping telemetry export (R4) and diagnostics (R5)? Size, risk, and R4/R5 separation?

**Yes — 100%, with zero loss of OTLP export or Diagnostics functionality.**

#### Code-Verified Discovery
`AnnexOTLPExport.swift` (129 SLOC) and `AnnexOTLPModels.swift` (78 SLOC) **already do NOT import `OpenTelemetryApi` or `OpenTelemetrySdk`!** Go *already* has a complete, hand-written, bounded **OTLP/HTTP JSON exporter** (`AnnexOTLPJSON.encode(_:)` → HTTPS `POST /v1/traces` with `Content-Type: application/json`).

Across the entire repository, `OpenTelemetryApi` and `OpenTelemetrySdk` are imported in **only two files**:
1. **`AnnexTelemetry.swift` (499 SLOC):** Converts typed Swift enums (`AnnexDiagnosticOperation`, `AnnexDiagnosticNumber`, `AnnexDiagnosticFailure`, `AnnexDiagnosticIdentifier`, `AnnexUIAction`) into OTel SDK `Span` string attributes, then *immediately* parses those strings back out in `AnnexLocalSpanExporter.receive(_ spans:)` (lines 170–221) into our own `Codable` `AnnexDiagnosticRecord`!
2. **`AnnexTraceContext.swift` (57 SLOC):** Already parses and validates W3C `traceparent` (`00-<32hex>-<16hex>-<2hex>`) and `tracestate` completely by hand (lines 11–60), using `OpenTelemetryApi.SpanContext` only to hold `traceId` / `spanId` for equality checks.

#### Replacing OTel SDK (Size, Build Impact & Risk)
- **Implementation:** Replace `TracerProviderSdk` + `AnnexLocalSpanProcessor` + `SpanExporter` with a ~60-line native `AnnexDiagnosticSpan` / `AnnexSpanBuffer` that populates `AnnexDiagnosticRecord` directly (zero string-attribute round-trip), plus a 16-byte/8-byte CSPRNG hex generator for `traceID`/`spanID` and a pure-Swift `AnnexTraceContext` value struct.
- **Size saved:**
  - **~100–140 product SLOC** directly in `AnnexTelemetry.swift` + `AnnexTraceContext.swift`.
  - **+~220–260 product SLOC** if `#817`'s other two cleanups (deleting switched-off `AnnexFeedbackDiagnostics.swift` [133 SLOC, gated behind `reportDiagnosticsSendingEnabled = false`] and eliminating Framebriar mirror boilerplate in `AnnexAppTelemetry.swift` / `CompanionTelemetry.swift`) are included → **~320–400 SLOC total**.
  - **1 entire external SwiftPM package removed:** drops `opentelemetry-swift-core` (`2.6.0`, ~60+ Swift source files compiled on every clean Mac & Linux build and linked into the iOS binary). Cuts clean build time by **~15–25 seconds** on Linux and macOS and removes a recurring cross-platform dependency risk.
- **Risk: LOW.** `AnnexDiagnosticRecord`, `AnnexDiagnosticSnapshot` (`schemaVersion: 1`), `AnnexOTLPJSON.encode(_:)` wire format, W3C `traceparent` header format, and `AnnexTelemetryHandshake` stay **byte-for-byte identical**. Existing `TelemetryTests`, `UIActionTelemetryTests`, `TelemetryHandshakeTests`, and `DiagnosticPrivacyTests` verify the exact contract (only 2 test files drop direct `import OpenTelemetry*`).

#### Can R4 and R5 Be Separated?
**Yes — they are already cleanly decoupled in the codebase:**
- **R4 (Opt-in OTLP Collector Export — ~348 SLOC):** `AnnexOTLPModels.swift` (78) + `AnnexOTLPExport.swift` (129) + `CompanionTelemetryPump.swift` (95) + `CompanionTelemetryDestinationView` (46 SLOC inside `CompanionDiagnosticsView.swift`). Targets a user-configured HTTPS `/v1/traces` collector independently of Framebriar.
- **R5 (Local Capture, Inspector & Reviewed JSON Share — ~655 SLOC):** `AnnexTelemetry.swift` (499) + `AnnexDiagnosticSettings.swift` (51) + `CompanionDiagnosticsView` (105). Powers both local troubleshooting ("Review diagnostic export" → ShareLink) and Framebriar developer-feedback telemetry enrollment.
- **Both are kept** per the user's decision, and both become simpler, faster, and 100% Linux-testable (for models, buffering, JSON encoding, and pump logic) once `opentelemetry-swift-core` is removed.

---

### (c) Recomputed Expected Size, CI/Build Time & Maintenance (Baseline: `c47360237`, Dec 6)

#### Updated Baseline (`c47360237`)
Between `47d947bda` (Dec 5) and `c47360237` (Dec 6), several `#804` cleanups (`#907`, `#923`, `#928`, `#929`, `#930`, `#944`, `#945`) AND new features (`#917–918`, `#925`, `#931`, `#937`) + `#941`/`#942` landed:
- **Product Swift:** **48,410 SLOC** (257 files; `#if DEBUG` ≈ 4,850 SLOC / 10.0%)
- **Test Swift:** **74,366 SLOC** (411 files: **2,286** package tests, **387** hosted tests, **554** XCUITests)
- **Vendor/Framebriar:** **8,908 SLOC** (36 files)
- **Linux CI today (`#942`):** **128 source files** (`18,392 SLOC`) + **72 test files** (**585 test declarations**) run on Linux via `scope.json` copy-projection; **1,701 package tests (74.4%)** and **31 package source files (`7,128 SLOC`)** — including `CompanionLiveService` (2,758), `AnnexTransport` (865), `CompanionMarkdown`, `CompanionMessageSlices`, `CompanionTelemetryPump`, `CompanionLiveTerminal` — are still trapped on macOS.

#### Exact SLOC of Kept vs. Cut User-Visible Features (at `c47360237`)

| Item | Decision | Current SLOC | Target SLOC *(Est.)* | Notes |
|---|---|---:|---:|---|
| **R3** Dead Changes view | **CUT** *(done `#944`)* | 0 *(was 295)* | 0 | Already removed in `#944` |
| **R6** Review-all pager | **CUT** | 314 | **0** | Delete `CompanionReviewView`, `CompanionReviewModel`, `CompanionFullReview` |
| **R4/R5** Telemetry & Diagnostics | **KEEP** *(drop OTel SDK)* | 1,706 | **~1,300** | Drop `opentelemetry-swift-core` + dead `AnnexFeedbackDiagnostics` + Framebriar mirrors (`#817`) |
| **R9** Phone Terminal | **KEEP** *(SwiftTerm opt.)* | 2,046 | **~1,900** *(or **~900** w/ SwiftTerm)* | Keep PTY/shells; `CompanionPreviewTerminal` replaced by `FixtureTransport` |
| **R10** Phone Provider Switching | **KEEP** | 624 (+UI) | **~750** | Key quota-unblock flow; stays first-class in unified Agent Sheet |
| **R11** Desktop Self-Update | **KEEP** | 283 | **~250** | Compact glass banner + clean update sheet |
| **R12** Helper Presets / Quota | **DEFAULT: Keep Quota, Cut Presets Editor** *(flagged)* | 943 | **~480** | Keep read-only Usage/Plan Limits & Auto Quota (pairs with R10!); drop `CompanionHelperPresetsView` editor (~450 SLOC) |
| **R13** Rich Inline File Previews | **KEEP & ELEVATE** | 2,089 | **~2,200** | Rich inline cards + tap-for-full-screen across HTML, MD, Image, PDF, JSON/CSV, ZIP, Code |

#### Recomputed Totals & Savings *(Estimates)*

| Metric | Today (`c47360237`) | After Hybrid (Keep Hand VT100) *(Est.)* | After Hybrid (Optional `SwiftTerm`) *(Est.)* | Delta vs. Today |
|---|---:|---:|---:|---|
| **Product Swift SLOC** | **48,410** | **~27,000 – 30,500** | **~25,800 – 29,300** | **−37% to −47%** *(−18k to −22.6k SLOC)* |
| **Vendor/Framebriar in repo** | **8,908** | **0** *(tagged SPM dep, `#853`)* | **0** | **−8,908 SLOC** |
| **Test Swift SLOC** | **74,366** | **~34,000 – 42,000** | **~33,000 – 41,000** | **−44% to −55%** |
| **XCUITest methods** | **554** *(~8.5h raw)* | **~55 – 65** *(~50–60m raw)* | **~55 – 65** | **−88% to −90%** |
| **Linux-executed package tests** | **585** *(25.6% via copy hack)* | **~2,450 – 2,750** *(real SPM targets)* | **~2,450 – 2,750** | **+4.5× Linux coverage** |
| **Linux PR gate wall-clock** | ~1.5 min *(partial)* | **3.5 – 5.5 min** *(drops OTel build!)* | **3.5 – 5.5 min** | 0 Mac slots; real compiler firewall |
| **Mac PR gate wall-clock** | 48–132 min *(queue-starved)* | **11 – 14 min** *(1 Mac job)* | **11 – 14 min** | **−75% to −89% wall-clock** |
| **Mac runner-min per merge** | 333–460 *(pre-`#938`)* | **~50 – 75 Mac min/merge** | **~50 – 75 Mac min/merge** | **−78% to −85% Mac cost** |
| **Throughput on 5 Mac slots (70%)** | ~0.6 merges/h *(saturated)* | **3.0 – 4.5 merges/h** *(6+ peak)* | **3.0 – 4.5 merges/h** | **5–7× throughput** |

#### Why CI & Maintenance Wins Stay Intact Despite Keeping R4/R5/R9/R10/R11/R13
1. **CI speedup is virtually identical (~50–75 vs ~45–70 Mac min/merge):** R4/R5 telemetry, R9 terminal emulation (`CompanionTerminalScreen`), R10 provider switching (`AnnexProviderControlV2` + `CompanionProviderV2Flow`), R11 desktop update state, and R13 preview metadata/policy/markdown/structured/ZIP logic are **all pure Swift that run on Linux**. Keeping them adds only ~5–10 native UI/hosted tests (~5–8 min nightly) — **not** Mac PR bottlenecks.
2. **Product SLOC still drops ~37–47% (vs. original 55–61% aggressively pruned target):** The biggest wins were never feature cuts — they are eliminating `CompanionPreviewService` + `#if DEBUG` harnesses (**−4.7–5.4k SLOC**), splitting/deduping `CompanionStore` + `CompanionLiveService` + capability flags (**−3.6–4.4k SLOC**), and rewriting cluttered, wordy SwiftUI chrome into thin content-first views (**−7.5–9.0k SLOC**).
3. **Maintenance improves dramatically:** Replacing the fragile `scope.json` copy-projection + `#955` regex guard with real SwiftPM target boundaries (`ClubhouseProtocol` → `ClubhouseCore` → `ClubhouseDarwin` → `ClubhouseUI`) makes Linux portability enforced by the Swift compiler itself, removes `opentelemetry-swift-core`, and caps every product file at ≤600 SLOC.
