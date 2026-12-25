# Testing Clubhouse Go

This guide says which tests exist, how to run each kind, and what they don't prove. What a single test checks belongs
in the test's own name and comments. The story of an investigation belongs in its issue.

## The tiers

| Tier | Where | What it proves | Needs |
| --- | --- | --- | --- |
| Package | `Tests/ClubhouseTransportTests`, `Tests/CompanionDomainTests` | Transport, stores, projections and the desktop contract | macOS, and Node for the pinned-wire tests |
| Hosted unit | `Annex/AnnexTests` (bundle `ClubhouseGoTests`) | Real SwiftUI and UIKit views mounted inside the app | Simulator |
| UI | `Annex/AnnexUITests` (bundle `ClubhouseGoUITests`) | Whole-app journeys on synthetic data | Simulator |
| Live E2E | `scripts/e2e-live.sh` | The app against a real desktop build with a fake CLI | Simulator, Node, network |
| Physical iPhone | By hand | What a simulator can't show | A phone and signing |

Put a test in the lowest tier that can fail for the right reason. Use a UI test only for what needs the running app:
navigation, the native keyboard, gestures, or real layout.

```sh
swift test  # ClubhouseTransportTests, CompanionDomainTests
xcodebuild -project Annex/Annex.xcodeproj -scheme ClubhouseGo \
  -destination 'platform=iOS Simulator,name=<iPhone simulator>' \
  -derivedDataPath /tmp/clubhouse-go-dd CODE_SIGNING_ALLOWED=NO test
```

Add `--filter <name>` to `swift test`, or `-only-testing:ClubhouseGoTests/<Class>` to `xcodebuild`, to run part of a
tier. Before a pull request, run the whole package suite, not only a filter.

The app links the local `ClubhouseTransport` package, so the transport isn't compiled a second time under the app's
default MainActor isolation. When you add a transport source file, add its synchronized-group membership exception in
`Annex/Annex.xcodeproj/project.pbxproj` too.

## What CI runs

`CI result` is the one required check.

| When | Runs |
| --- | --- |
| Pull requests and merge groups | Package tests (macOS, plus a portable subset on Linux) and the Debug build |
| Pull requests that aren't drafts | Also the two hosted unit shards, as advice: `CI result` waits for them, then warns instead of failing. Read a red shard before you approve or merge. |
| Pushes to `main` | Also a small set of UI tests, iPad tests and the Release build where the change needs them, and the coverage ratchet. Hosted tests gate from here on. |
| The daily run | Every lane, with the fast UI core and one rotating slice |
| Manual runs, `ci:full`, and pushes to `main` with several commits | Every lane and every UI test |

- Pull requests, merge groups and single-commit pushes run only the lanes their files need (`scripts/ci/changes.py`,
  `scripts/ci/ui_scope.py`). A green push to `main` is therefore not proof that every UI test passed.
- A merge group plans from the files between the commit it was queued on and its head, and runs nothing beyond that
  fast gate.
- After adding the `ci:full` label, push a commit or use Re-run all jobs, not Re-run failed jobs.
- The Release build runs for release-sensitive changes.
- Check the coverage ratchet with `scripts/coverage.sh --check` before landing a change that could move it.
- The scheduled run takes a fast core every day plus one rotating slice, so each UI test runs at least once every seven
  days (`scripts/ci/ui_tiers.py`).
- The iPad lane has two jobs on a new iPad Pro 11-inch (M4): the whole hosted bundle, and a small UI smoke. Neither may
  pass on a retry.

More detail: [`ci-caches.md`](ci-caches.md), [`ci-flake-repeat.md`](ci-flake-repeat.md),
[`isolated-deinit.md`](isolated-deinit.md), `scripts/ci/flake_quarantine.md` and `scripts/ci/nightly/README.md`.

## Adding a desktop contract fixture

Desktop recordings live in `Tests/Fixtures/AnnexContract`, pinned by `SOURCE.json`. `scripts/sync-annex-fixtures.sh`
refreshes and checks them.

- `AnnexContractFixtureUsageTests` requires an explicit test reference for every indexed fixture. The generic
  decode-everything loop doesn't count.
- New desktop files are included by default. To leave one out, add it to
  `scripts/fixtures/annex-contract-exclusions.json` with the phone surface that isn't built and its issue.
- `python3 scripts/audit-test-artifacts.py` reports unused fixtures, tests outside the declared roots, and opt-in flags
  that nothing sets. It runs in the package lane.

## Writing hosted tests

- The app shows an empty entry point under hosted XCTest. Mount the root or view you are testing yourself; a second
  automatic root would share the same launch inbox.
- Wait for a condition, never a fixed delay: a view appearing, a stable frame, or an exact value.
- Hold a fake reply and release it in a chosen order to test races. Release every held reply in teardown.
- A `#if DEBUG` test seam may expose a view's own state and call its real action. It must not add behavior, and it must
  be absent from Release builds.
- Signed builds have a Keychain and unsigned CI builds don't. A test that touches it must handle both.

## Writing UI tests

UI tests launch the app in DEBUG fixture modes, such as `--companion-preview`, that never restore or contact a real
paired desktop. Most flags are read in `Annex/Annex/AnnexApp.swift` and the preview service, and some beside the feature
they set up. Search for the flag to find it.

GitHub's macOS runners can take 15–20 s for each element lookup and 90 s for a launch, and sometimes drop a tap or long
press. Subclass `ReliableUITestCase` (`Annex/AnnexUITests/UITestSupport.swift`):

- `launchApp(_:)` launches in portrait with animations off (`--ui-testing-fast`) and relaunches after a launch timeout.
- `waitAndTap(_:until:)` and `waitAndTap(_:untilGone:)` tap again only if the expected change didn't happen.
  `longPressUntilMenu(_:shows:)` does the same for context menus.
- `scrollTo`, `scrollUntilExists` and `expandFold` stop as soon as the target is there. Don't write
  `for _ in 0..<n where !condition { swipe }`: `where` doesn't end the loop, so the slow lookup runs every time.
- Each step fails with a message 30 s before the test's time allowance. A test killed by the allowance restarts the
  runner and isn't retried.

Rules that keep a pass meaningful:

- Retry a gesture only when repeating it can't change the result. Never repeat adding an attachment or flipping a
  toggle.
- Don't loosen an assertion, a timeout or a retry limit to get a pass. Find out what was slow or wrong.
- Require exact text where bytes matter. Don't accept a prefix or a replacement character.
- Drag inside the transcript's visible viewport, not at a fraction of the screen. The scroll view extends under the
  composer and the keyboard.
- On iPad, confirmation dialogs are popovers and the top tabs aren't inside `app.tabBars`.
- Targets are at least 44 pt. Check text at accessibility sizes, in light, dark and at least one desktop theme.

CI marks QuickPath's first-use introduction as seen after it boots a simulator. On a new local simulator, do the same,
or the introduction can replace the keyboard:

```sh
xcrun simctl spawn <simulator UUID> defaults write com.apple.keyboard.preferences \
  DidShowContinuousPathIntroduction -bool YES
```

## Reading a failure

- `scripts/verify-xcresult.py <result.xcresult> [TITLE] --no-retries-in <bundle>` fails if the result is empty, failed,
  or needed a retry. A pass on retry doesn't erase the first failure.
- `xcrun xcresulttool get test-results activities` shows the steps. `xcrun xcresulttool export diagnostics` holds the
  app's own output in `StandardOutputAndStandardError-com.Agent-Clubhouse.Go.txt`.
- When a rerun creates two artifacts with the same name, download by artifact ID. `gh run download` can pick the newer
  one.
- Export attachments of repeated tests with an explicit test identifier. `--only-failures` can export nothing.
- DEBUG trace output is lossy by design, so it never blocks the app. A missing line proves nothing.

## Coverage we gave up on purpose

These native screens were removed to save time. Each repeated the layout checks of a light or accessibility test that
stays, but its own themed screen is no longer checked anywhere. `CompanionThemeContrastVisualTests` renders synthetic
cards only, so it doesn't replace them.

- Permission menu: standard portrait in Dark, Latte and Mocha; XLarge portrait in Light, Dark and Latte.
- Pinned decision bar: Dark, Latte and Mocha; and the dark accessibility-XXXL request that arrives while typing.
- Agent settings, new-agent and managed-create galleries: Dark, Solarized Dark and Latte.
- Dark, Latte and Mocha for: Needs you with several requests and desktops, the linked project card, the Review and Sort
  buttons, the Context and limits sheet, the offline and connection banners, the Home subtitle, Home with five computers,
  the tab bar, and Search.
- The Home agent menu: Dark at the default size and Light at accessibility XXXL.
- The combined active list and quiet fold: Dark.
- Dark, Latte and Mocha for: the Dispatcher chooser at launch, the linked project menu, Settings, and the walk through
  every toolbar.
- The Latest button: Latte and Mocha; Dark at the default size.
- The 8 pt gap between the chat header and the Dispatcher chips in Mocha. Two other tests still check there that they
  don't overlap.
- The chat controls menu: Dark at the default size. Plan limits, with and without projections: Dark.
- The working line through tool changes: Dark at the default size, Light at accessibility XXXL. With an image attached at
  XXXL: Dark.
- Routed-message folds: the second part's own fold, scrolling the row away and back, and an expanded row surviving
  navigation. `CompanionRoutedFoldPersistenceTests` covers these at the Store level.

## Known gaps and open investigations

| Issue | State |
| --- | --- |
| [#246](https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/246) | The keyboard sometimes doesn't appear on the Wake sheet. Not reproduced locally. `--companion-preview-wake-focus-diagnostics` with `--companion-preview` records a focus trace. |
| [#247](https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/247) | A long press on an agent row sometimes opens the chat instead of the menu on iOS 26.5. |
| [#308](https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/308) | The agent-tree test sometimes stalls on hosted runners until its time runs out. No cause established. |
| [#386](https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/386) | On a hosted runner, a pinch and then swipes had no effect, even after relaunching. No cause established. |
| [#366](https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/366) | XCTest can't inject a hardware Return on iOS 26.0, so those assertions are strict expected failures. Check a real keyboard by hand. |
| [#416](https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/416) | A backgrounded phone sometimes keeps its connection for more than 20 s. Keep the 20 s check. |
| [#483](https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/483) | Accessibility XXXL in landscape is left out of the permission-menu tests. |
| [#1057](https://github.com/Agent-Clubhouse/Clubhouse-Go/issues/1057) | Revocations received while the phone is locked apply after it is unlocked. |

A simulator pass doesn't cover a physical device, spoken VoiceOver, a real input-method engine or another iOS version.

## Live E2E against a real desktop

`scripts/e2e-live.sh` runs the app against a real Clubhouse desktop, built from source with a scripted fake CLI. It
calls no model and spends no tokens. It needs Node (`.nvmrc`), Xcode with an iOS simulator, and network access to clone
`Agent-Clubhouse/Clubhouse`.

```sh
scripts/e2e-live.sh                                   # desktop main, iPhone 17 Pro
scripts/e2e-live.sh --desktop-ref my-branch           # any desktop branch, tag or commit
scripts/e2e-live.sh --only CompanionLiveE2ETests/test6ProjectAndAgentTerminals
scripts/e2e-live.sh --skip-desktop-build              # reuse .desktop as it is
scripts/e2e-live.sh --simulator 'iPhone 17'           # another model (a new device of it)
```

Repeat `--only` to run several tests against one desktop. `E2E_NO_RETRIES=1` turns off every retry and requires a strict
result. Other settings: `DESKTOP_REF`, `DESKTOP_REPO`, `DESKTOP_DIR`, `E2E_SIMULATOR`, `E2E_DERIVED_DATA`,
`E2E_OUT_DIR`, and `E2E_SKIP_DESKTOP_CHECKOUT=1`, which builds `DESKTOP_DIR` as it is checked out.

### What the script does

1. **Builds both apps.** The desktop is cloned into `.desktop/`, which git ignores. Unchanged steps are skipped.
2. **Launches an isolated desktop** from `scripts/e2e-live/desktop-fixture.spec.ts`: a disposable profile, a
   loopback-only Annex with its identity in memory, no auto-update, and the fake CLI in place of every provider. It
   never touches your own Clubhouse or its profile, and it refuses inherited `CLUBHOUSE_*` variables.
3. **Pairs for each launch.** The test asks the fixture for a new PIN before every app launch, so a slow runner never
   uses an expired one.
4. **Runs `CompanionLiveE2ETests`** on a simulator it creates and deletes. `--shared-simulator` uses an existing one, but
   other builds on the same Mac can disturb it. `--keep-simulator` keeps it.
5. **Tears everything down**, even after a failure or Ctrl-C. It only stops processes it started.

Results land in `build/e2e-live/`: the xcresult with screenshots, the build, test and desktop logs, the tested desktop
commit, and redacted wire evidence. Logs and JSON are redacted by `redact-logs.py`, but the xcresult isn't. Inspect it
for invitations and PINs before you share it.

### What it covers

The tests share one desktop and run in order. Each copes with what an earlier attempt left behind.

| Test | Covers |
| --- | --- |
| `test0ProjectPinAndIdleSync` | Pin, Mark inactive and Mark active kept by the desktop. Runs first, while every agent sleeps. |
| `test1PairingCatalogAndReconnect` | Pairing, the catalog, status words, waking an agent, background and reconnect |
| `test2ChatStreamApprovalsAndQuestion` | A streamed reply; Deny, Allow and a lasting Allow; a question and its answer |
| `test3ImageUploadReachesTheCLI` | An image picked, uploaded and received by the CLI |
| `test4ModelAndLevelSwitch` | The composer's model and level menus |
| `test5CreateDurableAgentAndSettings` | Creating an agent, then renaming and recoloring it |
| `test6ProjectAndAgentTerminals` | Project and worktree shells, with a resize on rotation |
| `test7FinishedQuickAgent` | A quick agent finishes, is listed and is dismissed |
| `test8AgentThatSleptWhileAwayReadsSleepingAfterForeground` | Catch-up after the phone was in the background |
| `test9a` to `test9e` | Dispatcher: on and off, replay, chat and settings, sleep and wake, real MCP delivery, locked fields and a real helper |
| `test9fRealIconsAndDiskReuse` | Real icons and their disk cache. Only with `E2E_ICON_FIXTURE=1` and `--only`. |

The fake CLI answers `hello` (streams "Hello"), `tool` (asks to run `ls`), `ask` (asks "Which DB?"), `crash` (exits with
code 3), and any message with images (describes them).

Not covered live, only by contract fixtures and preview tests: approving a helper request, answering a Clubhouse grant,
Dispatcher Behavior, Clear chat and Forget everything, and a Classic-layout desktop. Never trigger a real desktop
update, update check or restart from a test.

### Nightly

`.github/workflows/e2e-nightly.yml` runs the suite every night at 08:17 UTC and never on pull requests. A run takes about
45 runner minutes. To start one by hand:

```sh
gh workflow run e2e-nightly.yml --ref <branch> -f desktop_ref=main
```

`only_test` takes space-separated method names and `no_retries: true` turns off retries. A failed scheduled run,
or a failed run on `main`, opens or updates the issue "Nightly live E2E failing". Close it once the suite is green again.
A manual run on another branch files nothing.

The fixture has its own offline tests:

```sh
node --test --test-concurrency=1 scripts/e2e-live/pairing-fixture.test.ts
python3 -m unittest discover -s scripts/e2e-live -p 'test_*.py'
```

## Physical iPhone

These need a person and a phone: multicast discovery, device signing and Keychain, real media codecs, shake detection,
LAN and Tailscale reachability, Siri and the Action button, and a signed upgrade over an installed build.

1. Use an unlocked iPhone on iOS 26 or later with Developer Mode on and signing set up for the owner's team. Open
   `Annex/Annex.xcodeproj`, scheme `ClubhouseGo`.
2. Nearby discovery needs a desktop that is broadcasting and the Local Network permission. Tailscale doesn't relay
   Bonjour, so enter its address and port.
3. For an isolated manual-address test, start the desktop with `CLUBHOUSE_ANNEX_BIND_ADDRESS=<one local IPv4>`,
   `CLUBHOUSE_ANNEX_EPHEMERAL=1` and its own `CLUBHOUSE_USER_DATA`. Don't add `CLUBHOUSE_ANNEX_LOOPBACK_ONLY=1`. Get
   approval before starting a listener other devices can reach.
4. Scan the QR code in the desktop's Settings → Annex, or compare both fingerprints and enter the PIN. Turn Remember off
   for an isolated test, and end the session pairing afterward.
