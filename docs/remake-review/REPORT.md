# Clubhouse Go — Strategic Architecture & Remake Review

> **Date:** 2026-12-05 · **Baseline:** `origin/main` `47d947bda` · **Status:** Read-only review & proposal (no product code changed, no PR opened)
> **Interactive UI Comps (Current vs. Proposed):** [`docs/remake-review/comps.html`](./comps.html) (self-contained, offline, Dark & Light Liquid Glass, sample data only)

---

## Executive Summary

**Recommendation: Choose Option (c) — Hybrid ("Platform-Free Core Extraction + Strangler UI Rewrite"), paired with disciplined mobile scope pruning.** Do **not** do a full ground-up rewrite from scratch (too much mTLS/Keychain/protocol regression risk for minimal extra gain over the hybrid), and do **not** rely solely on #804's incremental in-place refactor (the codebase grew **+4,250 product SLOC / +9.8%** in the 48 hours between Dec 3 and Dec 5 — faster than wave-by-wave cleanup can shrink it).
- **The bottleneck is architectural, not hardware:** At `47d947bda`, Go is **47,650 product SLOC** (10.2% inside `#if DEBUG`), **72,268 test SLOC**, **533 XCUITests** (~8.2h inventory), and **256k total repo lines**. Live Dec 5–6 CI shows Mac runner starvation: PR runs take **48–132 min** (up to 85 min queue wait), rolling runs **164–444 min**, and nightlies **620–781 min (failing)** — while Linux CI finishes in **1.0 min** with a 1s queue, but runs only **7 of 231** product files.
- **Linux unlock is already 85% there:** Static symbol-graph analysis proves **113 of 139 SwiftPM files (21,358 SLOC, 84.5%)** and **2,091 of 2,261 package tests (92.5%)** are platform-free once decoupled from **20 Darwin files behind 4 narrow protocols**.
- **Challenging #804's 18–25% ceiling:** #804 is right that incremental refactoring caps at **18–25%** and that **50% is impossible at 100% desktop parity**. However, clean-core + view rewrite hits **32–38% at full parity** (~30–32k SLOC), and **56–62% (~18–21k SLOC)** with disciplined mobile scope pruning — while cutting **total repo lines by 55–65%** and **Mac CI cost per merge by ~78–85%** (333 → ~45–70 Mac runner-min/merge, <6 min Linux verdict, <15 min Mac gate).
- **Zero-regression safety:** Reusing the battle-tested Keychain/mTLS/pinning transport (486 tests) and preserving exact Keychain/UserDefaults keys protects every existing user pairing, draft, and legacy transcript while replacing the cluttered SwiftUI chrome screen-by-screen.

---

## 1. Building on — and Challenging — Prior Audits

Three major read-only audits already exist. This review builds on their measurements, updates them to `origin/main` (`47d947bda`, Dec 5), and stress-tests their conclusions against what actually happened in the repo and live CI since Dec 1–4.

### 1.1 Status of Prior Epics at `47d947bda`

| Epic | Scope | Status at `47d947bda` | Key Reality Check |
|---|---|---|---|
| **#743** (Dec 2) | Liquid Glass consistency & desktop parity (`#744–#763`) | **9 closed, 11 open** (closed: `#744–746`, `#754`, `#756–760`) | Core glass fixes and Context/ExecutionPolicy parity landed, **but added +4k SLOC** and still left `#747–753`, `#755`, `#761–763` plus new clutter issues (`#932–934`) open. |
| **#804** (Dec 3–4) | Deep pass: architecture, LOC, bugs, testability (`#805–#879`) | **8 closed, 66 open** (6 high bugs + 2 flakes closed; **0 structural issues closed**) | High-impact bugs (`#820`, `#821`, `#832`, `#855–857`) were fixed quickly, proving targeted fixes work — **but none of the god-file splits (`#815`, `#826`, `#834–837`, `#841`, `#862`) have landed**, and product SLOC grew +9.8% in 48 hours. |
| **#653** (Nov 30 / Dec 1) | CI throughput on 5 Mac runners (`ci-plan-2026-11-30/`) | Workflows landed (`ci-rolling`, `ci-nightly`, `ci-fast`, `ci-linux`), **but `#666` (UI test cut) & real `#673` Linux port did not** | **Critical failure mode:** Adding `ci-rolling` + `ci-nightly` on the same 5 Mac slots *before* shrinking the 533 XCUITests or moving package tests to Linux saturated all 5 slots (live Dec 5–6 runs below). |

### 1.2 The Accretion Trend (48-Hour Delta: Dec 3 → Dec 5)

| Metric | Dec 1 (#653) | Dec 3 (#804, `61b157056`) | Dec 5 (`47d947bda`) | Trend |
|---|---:|---:|---:|---|
| Product Swift SLOC (excl. Vendor) | 41,464 | ≈ 43,400 | **47,650** | **+14.9% in 4 days (+4,250 in 48h)** |
| Test Swift SLOC | — | ≈ 66,500 | **72,268** | **+8.7% in 48h** |
| Total Swift SLOC (incl. Framebriar) | — | 119,333 | **128,189** | **+8,856 SLOC in 48h** |
| `#if DEBUG` SLOC inside product targets | — | 4,436 | **4,842 (10.2%)** | Growing with every feature |
| Launch-flag / UI-test hooks in product | — | 191 | **216 sites (32 files)** | Tightly couples app to XCUITest |
| `CompanionLiveService.swift` SLOC | — | 2,534 | **2,843** (3,105 raw) | +309 SLOC in 48h |
| `CompanionStore.swift` SLOC | — | 2,230 | **2,392** (2,677 raw) | +162 SLOC in 48h |
| XCUITest methods | 467 | 473 | **533** | **+66 tests (~+62 min inventory)** |
| Package tests (`swift test`) | 1,903 | ≈ 1,900 | **2,261** | Still 99% trapped on macOS |
| Hosted simulator tests | 321 | ≈ 320 | **348** | Job grew 13.7m → **26.7m** live |

**Strategic Takeaway:** Incremental cleanup is currently **losing a race against feature accretion**. Every desktop parity PR (`#880`, `#891`, `#919`, HTML previews) pours hundreds more lines into `CompanionLiveService`, `CompanionStore`, `CompanionRootView`, `CompanionPreviewService`, and `AnnexUITests` because the architecture forces features to be implemented twice (live + preview), guarded by capability flags, and verified via 56-second UI tests.

### 1.3 Challenging #804's Headline Conclusion ("50% Cut Is Impossible; 18–25% Is Realistic")

We stress-tested #804's conclusion against a 100%-accounted-for audit of all 231 product Swift files at `47d947bda`.

**Verdict: #804 is HALF RIGHT and HALF TOO CONSERVATIVE.**

1. **Where #804 is RIGHT:**
   - Under an **incremental in-place refactor** (preserving `CompanionStore` as a 300-line facade, preserving the existing SwiftUI view tree, migrating PR-by-PR), **18–25% product SLOC reduction is the real ceiling**.
   - **A 50% product Swift cut is genuinely impossible at 100% desktop feature parity.** Even a greenfield Swift 6.2 implementation has an irreducible full-parity floor of **~23,000–27,500 SLOC** (mTLS/pinning/Keychain transport + full Domain/projection/markdown + VT100 terminal + rich HTML/PDF/JSON/ZIP previews + Framebriar feedback + 12+ native iOS screens).

2. **Where #804 is TOO CONSERVATIVE (what it missed or undercounted):**
   - **Product-embedded test harnesses (`#if DEBUG` = 4,842 SLOC = 10.2% of product):** #804 treated ~2,700 SLOC as "moved, not deleted" and missed new fixture files (`CompanionZIPFixtureSample.swift` 88 KB, `CompanionHTMLFixtureSample.swift` 29 KB, `CompanionHeaderReflowRecorder.swift` 237 SLOC, `CompanionSceneTestSupport.swift` 233 SLOC, `CompanionContentAcceptanceFixture.swift` 228 SLOC, etc.). Replacing `CompanionPreviewService` (1,786 SLOC) + test fixtures with a 150-SLOC JSON `FixtureTransport` deletes **~4,500–5,500 SLOC** from product targets with **zero user-visible loss**.
   - **Facade & compatibility tax:** Keeping `CompanionStore` as a compatibility facade preserves ~1,200–1,800 SLOC of glue, redundant mirror structs, and SwiftUI view-state plumbing. A clean unidirectional Core + rewritten Views reaches **32–38% product SLOC reduction (~15–18k SLOC removed, landing at ~30–32k SLOC)** with **100% feature parity** — meaningfully better than #804's 18–25%.
   - **Mobile scope discipline unlocks >55% product cut:** Pruning desktop-admin and low-ROI mobile features (Section 4.2) cuts another **~7,000–11,000 SLOC**, landing at **~18,000–21,000 product SLOC (56–62% smaller than today's 47,650 SLOC)**.
   - **Total repo estate drops 55–65% even at full parity:** Product Swift is only **18.6%** of the repository (`47.6k` of `256k` lines). Eliminating redundant XCUITests, unloaded JSON fixtures (`96.6k` lines), vendored Framebriar tests/harness, and duplicated per-lane CI scripts (`23.7k` lines) cuts **~140,000–165,000 lines** across the repo.

---

## 2. Three-Way Comparison: (a) Ground-Up Remake vs. (b) Incremental Refactor vs. (c) Hybrid

| Goal / Dimension | (a) Ground-Up Remake | (b) Incremental Refactor (#804 + #743 + #653) | (c) Hybrid: Platform-Free Core + Strangler UI Rewrite *(Recommended)* |
|---|---|---|---|
| **1. UI: Consistent, Simple, Uncluttered** | **Best visual ceiling (9.5/10).** Clean iOS 26 Liquid Glass design system from line 1; zero legacy sheet/scroll/height debt. | **Slow & uneven (6/10).** Patching 91 view files (420 `@State`, 87 `.onChange`, 33 `.sheet`) keeps visual debt alive for months; regressions recur during partial migrations. | **Matches ground-up UI (9/10).** Rewrites the 6 core screens cleanly on one Liquid Glass token kit while swapping them in behind a clean Core. |
| **2. Much Less Code** *(estimates)* | **Full parity:** ~27–31k SLOC (**−35–43%**)<br>**Pruned mobile scope:** ~17–20k SLOC (**−58–64%**) | **Full parity:** ~36–39k SLOC (**−18–25%**)<br>**Pruned mobile scope:** ~30–33k SLOC (**−31–37%**) *(risk: accretion erodes gains)* | **Full parity:** ~29–33k SLOC (**−31–39%**)<br>**Pruned mobile scope:** ~18–21k SLOC (**−56–62%**) |
| **3. Faster CI & Linux Logic** *(estimates)* | **~85–90% of logic on Linux.** PR verdict **<4 min Linux + ~10–12 min Mac** (~40–55 Mac min/merge). | **Slowest to unlock Linux.** Monolithic `Package.swift` stays blocked until Wave 2–3; Mac queue stays saturated until `#847` + `#673` finish (~120–200 Mac min/merge mid-flight). | **Fastest Linux unlock (Week 1–2!).** Splits `Package.swift` *first* → **85%+ of logic & >92% of package tests on Linux immediately**; PR verdict **<5 min Linux + ~12–14 min Mac** (~45–70 Mac min/merge). |
| **4. Easier Maintenance** | **Cleanest boundaries (9.5/10)** once finished, zero legacy baggage. | **Moderate (6.5/10).** Compatibility facades and gradual renames leave hybrid patterns for 2–3+ months. | **High (9/10).** Enforced SPM module boundaries (`Protocol` → `Core` → `Darwin` → `UI`); strict dependency rules from Week 1. |
| **Security, Pairing & Data Risk** | **HIGH.** Rewriting mTLS pinning, Keychain archive, command ledger, replay cursor, and lenient projector risks subtle security & data-loss regressions. | **LOW.** Transport & persistence stay untouched behind 486 tests. | **LOW.** Reuses proven `TransportSecurity` (Keychain, mTLS, pinning, replay, command ledger) & `ChatProjector` verbatim while replacing fragile upper layers. |
| **Time to First Value & Ship Risk** | **HIGH (Big-Bang Freeze).** 6–10 weeks before parity/TestFlight; desktop keeps shipping features, creating a moving target (Second-System Effect). | **LOW upfront, HIGH fatigue.** 60+ PRs across 4 waves; risk of stalling halfway with half-migrated architecture. | **LOW.** Delivers Linux CI relief in Week 1–2, bug/god-file elimination in Weeks 2–4, and clean UI screen-by-screen in Weeks 4–8 with continuous TestFlight shippability. |
| **Estimated Effort** *(estimate)* | **8–12 agent-weeks** (high integration tail to re-verify 486 transport/security edge cases + App Review). | **10–14 agent-weeks** (66 open `#804` + 11 open `#743` issues, high rebase/facade overhead). | **6–9 agent-weeks** (fewer PRs, zero facade throwaway work, zero transport rewrite). |

### Why (a) Ground-Up Remake Loses to (c) Hybrid
A ground-up remake is tempting because the UI (`22,299 SLOC`, 420 `@State`, 10 scroll owners, 7 height calculators) and god-objects (`CompanionStore` + `CompanionLiveService` = `5,235 SLOC`) feel suffocating. **But the bottom 25% of the app is actually extraordinarily good:**
- `Transport/`'s mTLS certificate pinning, atomic Keychain persistence (`AnnexPairingStore`), session-only vs persistent revocation, Bonjour/Tailscale rediscovery (`AnnexRediscovery`), sequence-boundary replay (`AnnexReplay`), command idempotency ledger (`receiptVersion=1`), and lenient `CompanionChatProjector` are hardened by **486 tests** (including adversarial TLS/pinning and Node fixture tests) and months of real-world edge-case fixes.
- Rewriting that layer from scratch adds **zero user-visible UI improvement** while re-introducing the exact class of security, reconnect, and data-loss bugs that took months to eliminate.
- Conversely, **the top 75% (Store, LiveService orchestration, PreviewService, Views, and XCUITests)** is where 90% of the clutter, lag, flakiness, and CI pain live — and rewriting *that* cleanly on top of a split, platform-free Core gives **95% of a ground-up remake's benefits at half the risk and faster time-to-relief**.

---

## 3. Goal 1 — Better UI: Consistent, Simple, Uncluttered

> **Open [`docs/remake-review/comps.html`](./comps.html) in any browser** to compare all 6 screens side-by-side (**Current vs. Proposed**), switch between **Dark** and **Light** iOS 26 Liquid Glass themes, and filter by individual screen.

### 3.1 Structural UI Principles (Enforced by One Design System)
1. **One Liquid Glass recipe, zero glass-on-glass:** A single `GlassSurface` token in `ClubhouseUI` owns corner radii (24pt outer composer, 20pt stacked trays, 16pt banners, capsule pills), theme scrims for guaranteed ≥4.5:1 contrast, and `GlassEffectContainer` grouping. Controls sitting *on* glass always use solid/tinted/bordered fills, never nested glass.
2. **One consistent chrome across every root tab:** Top-left Settings gear **never moves or hides** (`#806`, `#872`). Bottom-right floating Liquid Glass **Dispatcher button** zooms full-screen from every root tab (`#805`).
3. **One vocabulary matching desktop (`#864–#873`):** "Computers" (never desktop/Mac/machine/host), "This device" (never "This phone" on iPad), "Waiting on you" everywhere, one canonical connection state enum (`Connected`, `Connecting`, `Reconnecting`, `Offline`, `Needs attention`).
4. **Zero multi-frame layout or scroll fights:**
   - **One `UICollectionView` + `UIHostingConfiguration` scroll owner** (`#834`) backed by a pure `ReadingState` (`.following | .paused(entryID, offset)`) in Linux-tested `ClubhouseCore`.
   - **One `ComposerLayoutAllocator`** (`#835`) in `ClubhouseCore` allocating available height in strict priority order (action row → 1-line editor → tray → extra editor lines), using a fixed compact "Review" bar whenever keyboard is up or text is at Accessibility size (so action buttons *never* clip).
   - **One `HomeProjection`** (`#837`) publishing `Equatable` sections on store mutation — deleting `CompanionHomeRenderSnapshot`, `CompanionHomeBuildProbe`, and all Back-navigation hitches.

### 3.2 Screen-by-Screen Concept Summary (Detailed in [`comps.html`](./comps.html))

| Screen | Current Pain Points (Measured) | Proposed Design | Code/Complexity Impact |
|---|---|---|---|
| **1. Home** | 4-tab bar crowds Dispatch; look-alike desktop filter pills (`#806`); sharp dark update box (`#800`); duplicates Needs You cards; rebuilds on every chunk + frozen-snapshot hack (`#837`). | **3-tab bar** (Home · Needs you · Search) + bottom-right **Dispatcher FAB** (`#805`); explicit `"Showing: All ⌄"` filter menu; one compact `"N waiting on you"` pill; inline Retry on offline computers; uniform rounded glass notices. | Deletes `CompanionHomeRenderSnapshot`, `CompanionHomeBuildProbe`, `CompanionDesktopChips` duplication (**~600 SLOC**). |
| **2. Needs you** | Missing Settings gear (`#872`); redundant "Review all" full-screen pager (R6); 5 wordings for waiting (`#865`); swipe queue silently drops on expiry (`#822`). | Consistent top-left Settings gear + bottom-right Dispatcher FAB; clean computer/project sections; inline Allow/Deny and binary Question buttons + swipe with non-glass Undo in one glass capsule; fixed relayed host attribution (`#874`). | Deletes `CompanionReviewView` pager (**~200 SLOC**) + simplifies attention views (**~350 SLOC**). |
| **3. Chat & Composer** | 10 scroll owners (`#834`); 7 height calculators (`#835`); context-window string (`200k · High`) cluttering input (`#933`); add-image inside text box (`#932`); un-fitted transcript greys (`#749`); full Markdown re-parse every chunk (`#828`). | Serene fitted-contrast transcript; compact header pill combining **identity + live working timer** (eliminating composer activity jitter!); clean 2-button left group (`＋` attach, `≡` controls) + Interrupt/Send right group; single concentric glass surface for trays/slash menu. | Deletes **~1,500 SLOC** of scroll/footer observers & layout hacks; unlocks 60/120fps streaming. |
| **4. Dispatcher** | Cramped middle tab + **3 morphing switcher states** (`#806`: pill row idle, avatar stack swallowing Settings while working, none for 1 computer); transcript jumps on turn edges; raw provider effort list (`#934`). | **Full-screen Liquid Glass zoom cover** from bottom-right FAB (`#805`); **one constant header switcher pill** (`Nova · Studio Mac ⌄`) with unread dot — identical height idle or working; **3 Behavior choices** (Quick / Balanced / Deep, `#934`). | Deletes `CompanionDispatcherChips` collapse/avatar-stack logic (**~250 SLOC** + 16 UI tests). |
| **5. Agent Details & Settings** | **3 overlapping surfaces** (`#872`): "Agent details" sheet, separate "Agent settings" sheet (same title!), and "Conversation details" in chat menu; 1,119-line `CompanionAgentSettingsSheet.swift`. | **One unified Agent Sheet**: identity + Wake/Sleep bar, 3-tile summary strip (CLI · Context · MCP), editable Controls & Codex Execution Policy (`#760`, `#877`) when durable, and collapsible Workspace/MCP/Git rows. | Merges 2 sheets + removes menu dupe; moves form state to Core (**~500 SLOC** saved). |
| **6. App Settings** | Missing from Needs you & Search (`#872`); "Desktops" & "This phone" on iPad (`#867`); cluttered with Helper Presets editor, OTLP collector, Diagnostics share, and static Direct Connection page. | Always top-left gear; **"Computers"** & **"This device"** vocabulary; at-a-glance per-CLI Usage & Plan Limits (`#919`); Dispatchers summary; clean Computer detail page (connection, unpair `#876`, groups); OTLP & verbose diagnostics pruned. | Deletes OTLP/Diagnostics/Preset-editor views (**~1,000+ SLOC**). |

---

## 4. Goal 2 — Much Less Code: Measured Footprint & Scope Matrix

### 4.1 Exact Current Codebase Footprint (`47d947bda`, Dec 5, 2026)

| Module / Estate | Files | Raw Lines | Non-Blank, Non-Comment SLOC | `#if DEBUG` SLOC | Share of Swift |
|---|---:|---:|---:|---:|---:|
| `Annex/Annex/*.swift` (App shell) | 1 | 88 | **78** | 48 | 0.1% |
| `Annex/Annex/Transport` (SPM) | 37 | 6,817 | **6,039** | 19 | 4.7% |
| `Annex/Annex/Companion/Domain` (SPM) | 77 | 14,532 | **12,214** | 99 | 9.5% |
| `Annex/Annex/Companion/Adapters` (SPM) | 25 | 7,685 | **7,020** | 962 | 5.5% |
| `Annex/Annex/Companion/Views` (iOS app) | 91 | 24,774 | **22,299** | 3,637 | 17.4% |
| **Product Swift Subtotal** | **231** | **53,896** | **47,650** | **4,842 (10.2%)** | **37.2%** |
| `Vendor/Framebriar` (Sources 3,285 + Harness 1,148 + Tests 3,824) | 36 | 9,471 | **8,271** | — | 6.5% |
| `Tests/CompanionDomainTests` (1,775 tests) | 157 | 33,840 | **30,693** | — | 23.9% |
| `Tests/ClubhouseTransportTests` (486 tests) | 60 | 10,757 | **9,792** | — | 7.6% |
| `Annex/AnnexTests` (hosted, 348 tests) | 70 | 14,140 | **13,131** | — | 10.2% |
| `Annex/AnnexUITests` (XCUITest, 533 tests) | 101 | 20,655 | **18,652** | — | 14.6% |
| **Test Swift Subtotal** | **388** | **79,392** | **72,268** | — | **56.4%** |
| **Total Swift** | **655** | **142,759** | **128,189** | — | **100%** |
| *Non-Swift Estate* | | | | | |
| JSON/HTML test fixtures (`Tests/` + `AnnexTests/` + `Vendor/`) | 184 | ~101,472 | — | — | *(~24k unloaded)* |
| `scripts/` + `.github/workflows/` | 116 | 26,584 | — | — | *(CI scripts: 23.7k)* |
| `docs/` (62 files + evidence images) | 62 | 6,157 | — | — | *(+10.9 MB images)* |
| **Grand Total Repository** | **1,017** | **~277,000** | — | — | |

### 4.2 Feature-by-Feature Product SLOC & Keep / Simplify / Drop Decisions

Every one of the 47,650 product SLOC maps to a concrete functional area. Below is the exact breakdown and what each strategy keeps, simplifies, or drops:

| Feature / Subsystem | Current SLOC | Share | Parity Mode (Zero Feature Loss) | Pruned Mobile Mode *(Recommended)* | Est. SLOC Saved (Pruned) |
|---|---:|---:|---|---|---:|
| **Preview / Demo / `#if DEBUG` Harnesses** (`CompanionPreviewService`, `ZIP/HTML` fixtures, probes, 216 launch flags) | **~5,500** *(incl. `#if DEBUG` across views)* | 11.5% | **Simplify:** 150-line JSON `FixtureTransport` + 1 demo JSON; move test probes to test target | Same as parity (demo kept via 1 JSON file) | **−4,900** |
| **Chat Transcript, Scroll, Markdown, Reading** | 6,409 | 13.5% | **Simplify:** Single `UICollectionView` owner (`#834`), incremental Markdown (`#828`), fitted colors (`#749`) | Same + drop redundant Conversation Details | **−2,400** |
| **Store / LiveService / Models / Decoders / Capabilities** (god-files + 852 capability/fallback refs) | 6,327 + ~3,000 | 19.5% | **Simplify:** Single "desktop too old" gate (`#812`), delete v1/MCP-off/fallbacks (`#810–814`), typed `Codable` (`#816`), single `CommandExecutor` & `HostState` (`#826`, `#862`) | Same | **−4,600** |
| **Agent Lifecycle, Spawn, Settings, Providers, Quota** | 6,030 | 12.7% | **Simplify:** Merge Details + Settings sheets (`#872`), Domain form models (`#841`), keep all controls | **Simplify + Prune:** Keep Spawn, Context, Access, Sandbox/Approval, Wake/Sleep, read-only Usage/Quota; **drop** phone-side CLI provider switching (R10), desktop self-update (R11), Helper Presets editor (R12), unreachable `ChangesView` (R3) | **−3,600** |
| **Home, Projects, Desktops, Root Shell** | 4,312 | 9.0% | **Simplify:** `HomeProjection` (`#837`), delete frozen snapshots & probes, 3 tabs + FAB (`#805`) | Same | **−1,700** |
| **Transport Core & Pairing / mTLS / Keychain** | 5,115 | 10.7% | **Keep & Split:** Pure `ClubhouseProtocol` (Linux) + thin `ClubhouseDarwin` mTLS/Keychain; drop bearer cred (`#819`) | Same | **−700** |
| **Needs You, Approvals, Questions, Review** | 2,154 | 4.5% | **Simplify:** Single `DecisionStore`, unified copy (`#865`), fixed relayed approvals (`#874`) | **Drop** redundant Review pager (R6) | **−700** |
| **Terminal (VT100 Emulator + PTY View)** | 2,042 | 4.3% | **Keep** or swap VT100 core for `SwiftTerm` package (~1,200 SLOC saved) | **Replace with `SwiftTerm` or defer** (keeps PTY if wanted at ~350 SLOC adapter) | **−1,650** |
| **File Previews (HTML, PDF, JSON/CSV, ZIP, Images)** | 1,907 | 4.0% | **Keep** (HTML sandbox + policy + Markdown + image paste) | **Simplify (R13):** Keep Markdown + Image paste/viewer + **system Quick Look** (`QLPreviewController`) for PDF/ZIP/CSV/JSON; keep sandboxed HTML only if user confirms `#764` is must-have on phone | **−1,100** *(or −300 if HTML kept)* |
| **Chat Composer, Slash, Paste, Footer** | 1,439 | 3.0% | **Simplify:** Single `ComposerLayoutAllocator` (`#835`), declutter (`#932–933`) | Same + fixed compact Review-only tray when keyboard up / AX (R7) | **−550** |
| **Dispatcher (Switcher, Recovery, Settings)** | 1,230 | 2.6% | **Simplify:** Single header pill (`#806`), 3 Behaviors (`#934`), zoom cover (`#805`) | Same | **−450** |
| **Telemetry / OpenTelemetry SDK / Diagnostics** | 1,206 | 2.5% | **Simplify (`#817`):** Drop `opentelemetry-swift-core` SDK, report diagnostics, Framebriar mirrors | **Drop** OTLP collector export (R4) & Diagnostics share screen (R5) | **−1,050** |
| **Feedback / Drawing / Framebriar** | 1,064 (+8.3k Vendor) | 2.2% | **Keep** thin feedback presenter; depend on tagged Framebriar SPM package (`#853`) instead of vendoring tests/harness | Same | **−350** *(+8.3k Vendor out of repo)* |
| **Remote Workflows / Handoffs / Groups** | 919 | 1.9% | **Keep** (freshly shipped in `#891`), move state into Core | Keep read/accept handoffs & group view | **−150** |
| **Design System / Tokens / Shared UI** | ~725 | 1.5% | **Consolidate** (`#747`, `#748`, `#752`, `#844`) — 1 glass modifier, 1 chip, 1 sheet chrome | Same | **−200** |
| **ESTIMATED RESULT (Product Swift)** | **47,650** | **100%** | **~29,500–33,000 SLOC (−31–38%)** | **~18,500–21,500 SLOC (−55–61%)** | **−26,100 to −29,100** |

> **Honest Check on the 50% Goal:** You **can** beat 50% product code reduction (**−55 to −61%**) *only* by making explicit product-scope decisions on the desktop-admin/heavy-viewer features (VT100 → library/defer, custom file viewers → Quick Look, OTLP/Diagnostics drop, Helper Presets/Provider switch/Desktop update stay on desktop). If you keep every single one of those features, the clean architectural floor is **~29.5–33k SLOC (−31–38%)** — still substantially leaner than #804's incremental 18–25%.

---

## 5. Goal 3 — Much Faster CI & Far More Logic on Linux

### 5.1 Live CI Autopsy (Measured Dec 1 vs. Live Dec 5–6)

Epic #653 measured Nov 10 – Dec 1 (`333 Mac runner-min/merge`, 16% green, 26% timeouts, 56s mean per XCUITest). Since then, `ci-rolling.yml`, `ci-nightly.yml`, `ci-fast.yml`, and `ci-linux.yml` landed — **and live Dec 5–6 GitHub Actions runs reveal a severe regression in Mac queue contention:**

| Workflow (Live Dec 5–6 Runs) | Observed Wall-Clock | Observed Queue Wait | Outcome | Root Cause |
|---|---:|---:|---|---|
| **`ci.yml` (PR runs)** | **48 – 132 min** *(run `47578648589`: 132.0m)* | **34 – 85 min** *(Build waited 84.8m to run 4.8m!)* | Last 25: **16 queued/active, 6 cancelled, 3 failed, 0 green** | Hosted unit job grew from 13.7m → **26.7m**; `Swift packages` still runs on Mac (7.2m); rolling + nightly compete for the same 5 Mac slots. |
| **`ci-rolling.yml` (main)** | **164 – 444 min (2.7–7.4h)** *(target was 35m!)* | **100 – 250+ min** | 5 success / 4 failure / 1 cancelled | Multi-job Mac fan-out (`build`, `swift`, `hosted`, `UI`, `release`) serializes behind PRs on 5 slots. |
| **`ci-nightly.yml` (full suite)** | **199 – 781 min (3.3–13.0h)** | Multi-hour waves | **Last 3 all FAILED** | 533 XCUITests (~8.2h raw test time at 56s mean!) overwhelm 5 Mac runners. |
| **`ci-linux.yml` (Ubuntu `swift:6.2-noble`)** | **1.0 – 1.2 min** *(run `47586936249`: 60s)* | **1 second** | **100% green** | **Zero Mac slot cost**, free on public repo — **but tests only 7 of 231 product files (6 test files)!** |

**The single sharpest proof in this entire report:** On Dec 5, an Ubuntu Linux runner picked up a job in **1 second** and finished Swift 6.2 compile + test in **60 seconds**, while a macOS job waited **84.8 minutes** in queue just to run a **4.8-minute** Xcode build.

### 5.2 Exact Linux Portability Boundary (Measured Symbol-Graph Audit)

Why did the #673 probe (`run 46578301280`) compile **0 tests** on Linux, forcing `ci-linux.yml` to copy just 7 standalone files?
**Not because the logic is Darwin-dependent — because `Package.swift` puts all 37 `Transport` files in one target and all 102 `Domain`+`Adapters` files in a second target that imports it.** The moment `AnnexClientIdentity.swift` hits `import Security`, the entire package aborts on Linux.

Our file-by-file and symbol-level audit across all **139 SwiftPM source files (`25,273 SLOC`)** and **217 SwiftPM test files (`40,485 SLOC`, `2,261 tests`)** proves:

| Current SPM Folder | Pure Swift Right Now | Trivial Port (`swift-crypto` / drop OTel) | Must Stay Darwin (`Security` / `UIKit` / `ImageIO` / `URLSessionWS`) | Linux-Ready Share |
|---|---:|---:|---:|---:|
| `Transport` (37 files, 6,039 SLOC) | 23 files (3,556 SLOC) | 5 files (1,002 SLOC: SHA256, OTel drop) | **9 files (1,481 SLOC)** | **75.5% SLOC** |
| `Companion/Domain` (77 files, 12,214 SLOC) | 68 files (11,170 SLOC) | 1 file (152 SLOC: SHA256) | **8 files (892 SLOC)** | **92.7% SLOC** |
| `Companion/Adapters` (25 files, 7,020 SLOC) | 22 files (6,632 SLOC) | 0 files | **3 files (388 SLOC)** *(228 is DEBUG fixture!)* | **94.5% SLOC** |
| **Total Package Source (139 files)** | **113 files (21,358 SLOC)** | **6 files (1,154 SLOC)** | **20 files (2,761 SLOC)** | **89.1% of package SLOC** |
| `Tests/ClubhouseTransportTests` (486) | 399 tests | 42 tests | **45 tests** (mTLS/Node TLS/Keychain) | **90.7% of tests** |
| `Tests/CompanionDomainTests` (1,775) | 1,611 tests | 39 tests | **125 tests** (ImageIO/UTType/CG/Node) | **93.0% of tests** |
| **Total Package Tests (2,261)** | **2,010 tests** | **81 tests** | **170 tests** | **92.5% (2,091 / 2,261)** |

**Even better — symbol-seam proof:** Out of the **113 pure files**, **89 have ZERO references to any Darwin file**. The other 24 pure files touch only **4 actual platform services** (`AnnexTransportRegistry` / `AnnexIO`, `CompanionIconStore`, `CompanionImageProcessor`, and `AnnexOTLPExporter` which is being deleted!) — every other cross-reference is just a plain data struct (`AnnexNetwork.Group`, `AnnexPairing.Request`, `CompanionImageProcessor.Failure`) that happened to live in a Darwin file.

#### What Moves to Linux vs. What Must Stay on Mac

| Runs on Linux (`ubuntu-latest`, `swift:6.2`, 60 concurrent slots, free on public repo) | Must Stay on macOS (`macos-26`, 5 concurrent slots) |
|---|---|
| • **Wire protocol & typed `Codable` models** (snapshots, commands, receipts, events, replay cursor, epoch, capability gate)<br>• **State machines & reducers** (`AppStore`, `HostState`, `CommandExecutor` + ledger, `ConversationReducer`, `DecisionStore`, `DispatcherStore`, `NavigationState`)<br>• **Lenient `ChatProjector` & incremental Markdown AST** (`swift-markdown` builds on Linux!)<br>• **View/presentation models** (`HomeProjection`, `ReadingState`, `ComposerLayoutAllocator`, Spawn/AgentSettings/Pairing form models — moved *out* of Views!)<br>• **Contract fixture verification** (all `Tests/Fixtures/AnnexContract` JSON tests)<br>• **Crypto hashing** (via Apple's official cross-platform `swift-crypto`)<br>• **CI planner, scripts, copy lint, timing fold, flake triage**<br>**Target volume:** **~2,400–2,700 tests** (2,091 existing + ~350–600 migrated from Hosted/UI!) | • **Darwin Security & Transport:** `KeychainAnnexPairingStore`, `SecTrust` leaf DER SHA-256 pinning, RSA/Ed25519 identity (`AnnexClientIdentity`), `URLSessionWebSocketTask`, Bonjour (`AnnexDiscovery`), Node TLS fixture tests (**~45–60 tests**, no simulator needed — runs via `swift test` in ~45s)<br>• **Apple Media/WebKit adapters:** `ImageIO` thumbnailing, `WebKit` HTML sandbox & navigation guard, `QuickLook`, `AVFoundation`<br>• **Hosted SwiftUI/UIKit render & contrast tests:** parameterized 5-appearance pixel/contrast/Dynamic Type checks (**~100–140 fast hosted tests**, ~3–4 min)<br>• **Native XCUITest journeys:** true OS-boundary flows only (hardware keyboard Unicode/Enter, real iOS 26 Liquid Glass / zoom transition, SpringBoard quick actions, voiceover focus, permission confirmation, HTML WebKit sandbox) — **~45–60 tests** (down from **533**!)<br>• **Release archive & TestFlight build** |

### 5.3 Estimated CI Wall-Clock & Runner-Minutes: Before vs. After *(Estimates)*

Modelled directly from `#653`'s measured costs (`scripts/ci/fast/timings.json`, `ci-plan-2026-11-30/REPORT.md`) and live Dec 5–6 job runs:

| CI Stage / Metric | Today Measured (Dec 1 / Live Dec 5–6) | Option (b) Incremental (Mid-Transition / End) *(Estimate)* | Option (c) Hybrid / (a) Remake *(Estimate)* |
|---|---|---|---|
| **Linux PR gate (every push)** | **1.0 min** (7 files only; non-gating) | 3–5 min *(only after Wave 4 `#673`)* | **3.5 – 5.5 min** *(~2,500 logic + contract + layout tests; 0 Mac slots!)* |
| **Mac PR gate (ready PRs)** | **37–132 min wall** (51–95 Mac min/push; 333–460 Mac min/merge) | 18–25 min wall (~120–180 Mac min/merge) | **11 – 14 min wall** in 1 Mac job (build 4m + Darwin security `swift test` 1m + ~15 targeted hosted/smoke UI 6–8m; **~20–30 Mac min/PR**) |
| **Mac rolling run on `main`** | **164 – 444 min wall** (~90–140 Mac min/cycle) | 35–55 min wall (~80–110 Mac min/cycle) | **18 – 24 min wall** (~35–45 Mac min/cycle: full hosted + Darwin security + Release + ~25 UI) |
| **Full UI inventory (nightly)** | **533 tests = ~495 min raw** (fails at 10–13h wall) | ~210–270 tests (~200–250 min raw; ~2.5h wall) | **45 – 60 tests = ~40 – 55 min raw** (**1 single Mac job, <55 min wall, 100% green!**) |
| **Total Mac runner-min per merge** | **333 – 460 Mac min/merge** | ~120 – 160 Mac min/merge | **~45 – 70 Mac min/merge (−80 to −85%!)** |
| **Throughput on 5 Mac slots (at 70% = 210 min/h)** | **~0.6 merges/h** *(saturated at 2+/h)* | **~1.3 – 1.7 merges/h** *(5/h only at zero headroom)* | **~3.0 – 4.5 merges/h with comfortable headroom** *(and 6–8/h peak!)* |
| **Linux runner-min/h at 5 merges/h** | ~5 min/h | ~150–300 min/h | **~100 – 160 min/h** *(free on public repo; 60 concurrent slots; note: re-cost if repo ever goes private)* |

**Why this fixes the 5-Mac-runner wall permanently:** Epic #653 proved that on 5 Mac runners, *no* CI scheduling trick can carry 5 merges/h with headroom while 533 XCUITests exist and `Hosted unit tests` take 27 minutes. Moving presentation logic + layout allocation + Home/Reading/Form models into Linux `ClubhouseCore` collapses the XCUITest inventory by **~90% (533 → ~50 tests)** and shrinks the hosted bundle by **~65%**, cutting Mac runner demand by **~5×**.

---

## 6. Goal 4 — Easier Maintenance: Module Boundaries, Dependency Rules & Test Strategy

### 6.1 Target 4-Package Architecture (Enforced by SwiftPM)

```
┌─────────────────────────────────────────────────────────────────────────┐
│  1. ClubhouseProtocol  (Pure Swift 6.2 · Linux + Darwin)                │
│     • Typed Codable wire structs (snapshot, commands, receipts, events) │
│     • Lenient AnnexJSON (ONLY for legacy ChatProjector)                 │
│     • AnnexReplay cursor, epoch, Single CapabilityGate ("too old")      │
│     • CommandLedger & CommandExecutor (receiptVersion=1, idempotency)   │
│     • Protocol seams: TransportWire, PairingStore, CryptoHasher         │
│     • Deps: Foundation, swift-crypto  (ZERO Apple frameworks, NO OTel)  │
└───────────────────────────────────┬─────────────────────────────────────┘
                                    │
┌───────────────────────────────────▼─────────────────────────────────────┐
│  2. ClubhouseCore  (Pure Swift 6.2 · Linux + Darwin)                    │
│     • Feature stores: Catalog, ConversationReducer, DecisionStore,      │
│       ComposerStore, DispatcherStore, AgentFormModels, NavigationState  │
│     • Lenient ChatProjector + incremental Markdown AST (swift-markdown) │
│     • Pure UI models: HomeProjection, ReadingState,                     │
│       ComposerLayoutAllocator, CopyCatalog (single vocabulary!)         │
│     • FixtureTransport (150-line JSON replay for Demo & tests)          │
│     • Deps: ClubhouseProtocol, swift-markdown, Observation              │
└──────────────────┬───────────────────────────────────┬──────────────────┘
                   │                                   │
┌──────────────────▼──────────────────┐  ┌─────────────▼──────────────────┐
│  3. ClubhouseDarwin  (macOS + iOS)  │  │  4. ClubhouseUI  (iOS 26 app)  │
│     • KeychainAnnexPairingStore     │  │     • Thin SwiftUI views (<400 │
│     • SecTrust leaf DER pinning     │  │       SLOC/file, zero business │
│     • AnnexClientIdentity (RSA/Ed)  │  │       logic, minimal @State)   │
│     • URLSessionWebSocketTask + IO  │  │     • 1 UICollectionView list  │
│     • Bonjour Discovery/Rediscovery │  │     • 1 Liquid Glass DesignKit │
│     • ImageIO / QuickLook / WebKit  │  │     • 6 clean screens (comps)  │
│     • UserDefaults drafts/prefs     │  │     • ZERO #if DEBUG fixtures  │
│     • Deps: Security, Network, etc. │  │     • Deps: Core + Darwin      │
└─────────────────────────────────────┘  └────────────────────────────────┘
```

### 6.2 Non-Negotiable Maintenance & Dependency Rules
1. **Linux CI is the architectural firewall:** `ClubhouseProtocol` and `ClubhouseCore` compile and run on `ubuntu-latest` (`swift:6.2`) on every push. Any accidental `import UIKit`, `import SwiftUI`, `import Security`, or `import ImageIO` fails compilation in <90 seconds.
2. **Zero `#if DEBUG` harnesses or launch-flag sprawl in product targets:** Replace 216 `ProcessInfo` launch-flag reads and `CompanionPreviewService` (1,786 SLOC) with **one** typed `LaunchScenario` argument feeding `FixtureTransport` (150 SLOC) running through the *real* `Core` pipeline.
3. **Hard file & state caps:** No product file >600 SLOC (today's top 4 are 2,843 / 2,392 / 1,893 / 1,786 SLOC). Business logic, form validation, swipe eligibility, and layout allocation are forbidden inside `SwiftUI.View` `@State`.
4. **Inverted Test Pyramid (90 / 8 / 2):**
   - **~90% Linux `swift test` (~0.05–0.13s/test):** All protocol, state machines, command ledger, replay, contract fixtures, projection, markdown, Home/Reading/Composer layout models, form models, copy lint.
   - **~8% Mac Darwin + Hosted (~0.5–2.5s/test):** Protected security/mTLS/Keychain tests (`swift test` on Mac, no simulator) + parameterized 5-appearance contrast/Dynamic Type hosted renders.
   - **~2% XCUITest (~45–60 tests, ~45s/test):** Real iOS 26 OS boundaries only (hardware keyboard Unicode/Enter, zoom transitions, VoiceOver navigation, SpringBoard quick actions, WebKit sandbox, elevated permission confirmation).
5. **Preserve `#847` guard rails unconditionally:** Transport security (`PinnedWebSocketTests`, `PinnedIOTests`, `AdversarialTests`, `PinnedCommandRefusalTests`, `RegistryTests`), privacy, permission-approval safety, data-loss (`CompanionLocalDrafts`, `CompanionQueueLifecycleTests`, `FirstSnapshotGapTests`), and contract suites stay untouched or stricter.

---

## 7. Migration Path, Risks & Effort Estimates

### 7.1 Phased Migration Path for Recommended Option (c) Hybrid *(Estimates)*

Total estimated effort: **6–9 agent-weeks** across 4 clean, independently shippable phases (main stays green and TestFlight-ready after every phase):

| Phase | Duration *(Est.)* | Deliverables | Immediate Payoff |
|---|---|---|---|
| **Phase 0: Immediate Triage & Scope Lock** | **2–3 days** | User confirms mobile scope cuts (Section 8); land `#845` (delete ~30k unloaded test/fixture lines) & `#817` (drop OTel SDK); pause redundant `ci-nightly` until UI count drops. | Instant Mac runner relief + clean baseline. |
| **Phase 1: Split `Package.swift` & Unlock Linux CI** | **1–1.5 weeks** | Separate 20 Darwin files into `ClubhouseDarwin` behind 4 protocols; move 119 pure files + `swift-crypto` into `ClubhouseProtocol` + `ClubhouseCore`; make `ci-linux.yml` run **~2,090 real tests in <5 min**; drop Mac `swift-packages` on pure-logic PRs (keep Darwin security gate when touched). | **~85% of package logic & 92.5% of package tests off Mac runners immediately!** |
| **Phase 2: Clean Core & Kill PreviewService** | **2–2.5 weeks** | Collapse ~60 capability flags into one "Computer too old" gate (`#812`); delete v1/MCP-off/fallbacks (`#810–814`); build clean `HostState`, `CommandExecutor`, `HomeProjection`, `ReadingState`, `ComposerLayoutAllocator`, `AgentFormModels`, and 150-line `FixtureTransport` (`#815`, `#826`, `#862`); delete `CompanionPreviewService` & 4.8k `#if DEBUG` harnesses. | Deletes ~10–12k SLOC; eliminates root causes of `#822–837` and flake classes (`#848`). |
| **Phase 3: Strangler UI Rewrite (6 Screens)** | **2.5–3.5 weeks** | Build `ClubhouseUI` DesignKit (1 Liquid Glass recipe, 1 vocabulary) and replace screens cleanly behind feature-switched root: (1) Root 3-tab + Dispatcher FAB + full-screen Dispatcher (`#805–806`, `#934`), (2) Home (`HomeProjection`), (3) Needs You (`DecisionStore`), (4) Chat + `UICollectionView` + `ComposerLayoutAllocator` (`#834–835`, `#932–933`), (5) Unified Agent Sheet (`#872`, `#760`, `#877`), (6) Unified App Settings (`#867`). | Ships the exact clean UI in [`comps.html`](./comps.html); deletes ~10–14k legacy View SLOC. |
| **Phase 4: Test Pyramid Collapse & CI Finalization** | **1 week** | Retire ~470 redundant XCUITests replaced by Phase 1–3 Linux/hosted tests (retaining ~45–60 native journeys + all `#847` security/privacy/data-loss guard rails); unify `scripts/ci/` into one planner/reducer (`#851`); externalize Framebriar (`#853`). | Mac PR gate **11–14 min**, nightly **<55 min**, **~45–70 Mac min/merge** (3–4.5 merges/h on 5 slots). |

### 7.2 Parity, Pairing, Protocol & Data-Migration Risks

| Risk Area | Exact On-Disk / Wire Contract (Verified in Source) | Failure Mode if Mishandled | Mitigation in Hybrid Plan |
|---|---|---|---|
| **1. Keychain Pairings & Fresh-Install Wipe Hazard** | `KeychainAnnexPairingStore` (`AnnexPairingStore.swift:57`): `kSecClassGenericPassword`, service `"com.agentclubhouse.go.pairings.v1"`, account = `hostID`, `WhenUnlockedThisDeviceOnly`, atomic `AnnexSavedPairing.Archive` (`version: 1`). **AND** `CompanionInstallReset.swift:9`: checks `"companion.installMarker.v1"` in `UserDefaults.standard` and **deletes all Keychain services** if defaults look empty! | Changing the bundle ID orphans every pairing. Worse: keeping the bundle ID while renaming/clearing `UserDefaults` triggers `CompanionInstallReset` and **silently wipes every saved pairing on upgrade**. | Keep exact bundle ID, exact `AnnexSavedPairing.Archive` v1 decoder, exact Keychain service name, and preserve `"companion.installMarker.v1"` untouched. Add explicit upgrade-persistence test in `ClubhouseDarwin`. |
| **2. Saved Drafts & Finished Sessions** | `CompanionLocalDrafts.swift:10–11`: `"clubhouse.companion.drafts.v1"` + crash-safe per-target WAL keys `"clubhouse.companion.draft-edit.v1.<base64(sortedJSON(CompanionTarget))>"`. `CompanionLocalFinished.swift:9`: `"clubhouse.companion.finished.v1"`. `CompanionPreferences.swift`: device name, idle days, last host/tab, HTML consent grants. | Users lose unsent messages or UI preferences after upgrading. | Keep `CompanionLocalDrafts`, `CompanionLocalFinished`, and `CompanionPreferences` key contracts verbatim in `ClubhouseDarwin` (with one clean read-migration test covering WAL replay). |
| **3. v2 Protocol with mTLS & Command Ledger** | `TRANSPORT_CONTRACT.md`: leaf DER SHA-256 pinning, RSA client cert/key, Ed25519 host identity, `sessionOnly` vs `persistent` pairing + online DELETE revocation, `mobile:replay` global seq/epoch, `receiptVersion=1` + `command-receipt` recovery, `commandOutcomeUnknown` fail-closed (no auto-retry). | Rewriting mTLS/pinning/ledger risks silent MITM regressions, duplicate destructive commands, or reconnect loops (`#734`, `#738`, `#855–857`). | **Do not rewrite.** Extract unchanged `ClubhouseDarwin` security/mTLS files + pure `ClubhouseProtocol` state machine verbatim, guarded by all 486 existing transport tests. |
| **4. Latest-Desktop-Only Rule** | Desktop `annex-server.ts` advertises capabilities unconditionally on current builds (`#812`). Go still carries ~60 `supports*`/`can*` flags and 852 fallback refs. | Dropping flags without a clear version gate would cause cryptic errors if a user forgets to update one desktop. | Replace all ~60 feature flags with **one explicit minimum-version gate** at connect showing one clear screen: *"Update Clubhouse on `<computer>` to connect."* Keep only genuinely toggleable runtime flags (Dispatcher on/off, `network`, `richContent`, `receivedArtifacts`). |
| **5. Older Transcripts Must Still Render** | `CompanionChatProjector.swift:40–90`: lenient `AnnexJSON` decoding, independent per-part parsing, best-effort sender attribution, unknown event types/fields ignored. | Switching *everything* to strict `Codable` breaks historical transcripts stored on desktops from earlier Clubhouse versions. | Use strict typed `Codable` **only** for live control payloads, snapshots, settings, and commands (`#816`). Keep `CompanionChatProjector` **intentionally lenient** and validated against historical transcript fixtures on Linux. |
| **6. `UICollectionView` + iOS 26 Liquid Glass (`#834`)** | Replacing SwiftUI `ScrollView` with `UICollectionView` + `UIHostingConfiguration` cells. | Self-sizing cells during streaming could jitter or break iOS 26 `scrollEdgeEffect` under glass bars. | Gate behind a 2-day device spike in Phase 3 before deleting the SwiftUI transcript list; keep `ReadingState` pure in `ClubhouseCore` either way. |

---

## 8. Recommendation & Decisions Needed From the User

### Recommendation
Approve **Option (c) — Hybrid: Platform-Free Core Extraction + Strangler UI Rewrite**, with **Phase 1 (Package split + real Linux CI)** executed first so every subsequent PR gets **<5-minute Linux feedback** and stops burning 5-slot Mac queue time while the clean Core and 6-screen UI rewrite land.

### Concrete Decisions Needed Before Any Implementation Starts

| # | Decision | Impact on Code Size & Maintenance | Recommended Default |
|---|---|---|---|
| **D1** | **Approve Option (c) Hybrid** (vs. (a) full ground-up remake or (b) incremental #804) | Determines migration safety and Phase 1–4 execution | **Option (c) Hybrid** |
| **D2** | **Mobile scope pruning (R3–R13)** — confirm which desktop-admin / heavy features to drop or delegate on phone: • Drop OTLP collector & Diagnostics share (R4, R5: **−1,050 SLOC**, drops `opentelemetry-swift-core`) • Drop redundant Review pager (R6: **−200 SLOC**) & unreachable Changes view (R3: **−266 SLOC**) • Keep Helper Presets & CLI Provider switching desktop-only; keep Usage/Quota read-only (R10, R12: **−2,300 SLOC**) • Keep Desktop self-update on desktop (R11: **−400 SLOC**) • Replace hand-written VT100 with `SwiftTerm` or defer (R9: **−1,650 SLOC**) • Use system Quick Look + Markdown for files, or keep full HTML/JSON/CSV/ZIP previewers (R13: **−1,100 SLOC**) | Determines whether product Swift lands at **~30–32k SLOC (−34%)** or **~18–21k SLOC (−58%)** | **Prune R3, R4, R5, R6, R10, R11, R12; swap VT100 for `SwiftTerm`; confirm HTML preview (`#764`) vs Quick Look** |
| **D3** | **Confirm UI comps ([`comps.html`](./comps.html)):** 3-tab bar + bottom-right Dispatcher FAB (`#805`), constant Dispatcher header pill (`#806`), unified Agent Sheet (`#872`), "Computers" / "This device" wording (`#867`), fixed compact Review tray when keyboard is up (R7). | Locks Phase 3 UI target before writing views | **Approve all 6 screen concepts** |
| **D4** | **Dispatcher button inside agent chat (`#805`)** | 1-tap vs 2-tap access to Dispatcher while inside an agent chat | **Keep chat header clean** (2 taps via Back → FAB) |
| **D5** | **CI policy during migration:** pause `ci-nightly.yml` (currently failing at 10–13h and starving PRs) until Phase 4 drops XCUITests from 533 to ~50? | Immediately reclaims ~12h/day of Mac runner capacity during the rewrite | **Pause nightly full-UI waves until Phase 4** |

---

*Prepared from read-only inspection of `Agent-Clubhouse/Clubhouse-Go` (`47d947bda`), Epics `#653`, `#743`, `#804`, `ci-plan-2026-11-30/`, `scripts/ci/`, and live Dec 5–6 GitHub Actions run telemetry. Zero product files were modified.*
