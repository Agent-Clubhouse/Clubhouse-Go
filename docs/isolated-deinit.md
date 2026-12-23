# Actor deinitialization on older iOS runtimes (#218)

Voice recovery (#1024) adds `CompanionLiveVoiceBroker.pendingHangUps`, a bounded array of
`(SessionKey, CompanionVoicePairingBinding)` values, a host-keyed `startGeneration` dictionary of UInt64
values, and an `AnnexClock` value. The cleanup entries contain only String/UUID fields and the generation
map contains only String/UInt64 fields. The clock's Sendable closures use the system clock in production
and the lock-protected manual clock in tests. There are no stored tasks, UI objects or teardown effects;
the timeout's structured child tasks are cancelled and joined within `start`. The broker's existing empty
`nonisolated deinit {}` and constructor captures are unchanged. This class has no registered ownership
surface in `isolated-deinit-policy.json`, so no existing policy entry requires updating; the compiled
deinit check still applies without any policy waiver.

Calm offline settling adds value state to two reviewed **arc_only** classes. `CompanionLiveService` gains a
`Duration`, an `AnnexClock` value, a `CompanionLastSeenCache` value over UserDefaults, and a host-keyed map of
`ReconnectPresentation` structs (one Int, two Bools and an optional `Task<Void, Never>` deadline).
Each deadline task captures the service weakly plus a host id, and is cancelled when that host connects, settles,
fails, suspends or is removed; one that outlives the service wakes, finds nil and ends. `CompanionPreferences`
gains the same cache value. The two AppRoot constructor captures change only by passing that cache to
`CompanionLiveService`. No callback, UI owner, teardown mode or deinit changes.

Catalog refresh resilience (#1349) adds value state to the reviewed **arc_only** `CompanionLiveService`: an
`AnnexClock` value, a host-keyed `[String: Int]` of failed attempts, and a host-keyed map of `Task<Void, Never>`
retries. Each retry task captures the service weakly plus a host id and generation UUID, and is cancelled by a
successful catalog pass, a new synchronizing period, or `cancelRefresh` (disconnect, suspend, re-registration,
removal); one that outlives the service wakes, finds nil and ends. The nested `AgentsRead` is a Sendable result value
that is never stored. No callback, UI owner, teardown mode or deinit changes.

Continuing a connection or a chat (`wsResume`, `chatDelta`) adds value state to the reviewed **arc_only**
`CompanionLiveService`: the last applied event per host, String sets and dictionaries of owed work, and one
`CompanionChatBase` value per read chat. No callback, Task handle, UI owner, teardown mode or deinit changes.
`leaseRequests` (`backgroundLease`) adds a host-keyed map of tasks, each capturing the previous handle, a transport lease
and the service weakly.

The two-tier snapshot (`progressiveSnapshot`) adds value state to the reviewed **arc_only** `CompanionLiveService`: a
String set, a `CompanionPendingTier2` per host, `CompanionCatalogPatches` in place of the status patch dictionary, and a
host-keyed map of `Task<Void, Never>` deadlines. Each deadline captures the service weakly plus a host id, a generation
UUID and a snapshot id, and is cancelled by Tier 2, a newer baseline, or the end of the connection; one that outlives the
service wakes, finds nil and ends. No callback, UI owner, teardown mode or deinit changes.

Per-host wake reconnects add value state to two reviewed **arc_only** classes. `CompanionLiveService` gains a `Duration`,
an `AnnexClock` value, and three host-keyed task maps (route-stall timers, membership reads and Dispatcher settings
reads; the latter two also hold a UUID and a Bool). Each task captures the service weakly plus a host id and UUIDs, and
is cancelled when that host's connection is replaced, suspended or removed; one that outlives the service finds nil and
ends. Its new `onConnectStalled` callback is assigned once, in AppRoot, and captures Runtime weakly like `onUnreachable`;
the surface tool now registers it. `CompanionRuntime` gains two `Set<String>` values, and its `prepareResume` closure calls a
different method with the same weak capture. No UI owner, teardown mode or deinit changes.

The background grace window adds value state to the reviewed **arc_only** `CompanionLifecycle`: a `Grace` value (UUID,
timer task, optional reviewed lease), a private state enum, a `Duration`, an `AnnexClock` value and two optional
callbacks (supplied by AppRoot; see below). The timer and resume tasks retain the lifecycle until they finish;
nothing they release needs the main thread. `settle()` includes the rest of an open window, so a Runtime torn down
in the background waits for it before it shuts LiveService down. Teardown mode and the empty deinit are unchanged.
`CompanionSystemNetworkPath` is new and **arc_only**; see the table.

Wiring that window and the network path into the app changes three reviewed classes. AppRoot's `CompanionLifecycle`
constructor now also takes the grace duration, a clock, an optional background-task provider and both grace callbacks;
every closure there captures only LiveService and `CompanionVoiceAvailability`, neither of which refers back to the
lifecycle. `CompanionRuntime` (**main_actor_task**) owns one `any AnnexNetworkPathMonitoring`; its deferred MainActor task
captures it and calls `stop()` before any await. `onChange` is assigned once, in `start()`, and captures LiveService
weakly. `CompanionLiveService` (**arc_only**) adds a Bool, the latest path value, a host-keyed map of delivery tasks (each
captures the previous handle, a transport lease and a path value, not the service) and `onGraceTransition`, an optional
callback nothing in production assigns yet; review its capture where it is first assigned. Teardown modes are unchanged.

The app's minimum deployment target remains iOS 26.0. Debug and Release use default MainActor isolation. With local Xcode 26.0.1 / Swift 6.2, compiler SIL proves that this setting synthesizes isolated deinits even for an explicitly `@MainActor` class whose source contains no deinit. Without the setting, the same explicit class has an ordinary deinit. Changing the setting app-wide would change other inferred actor isolation; this patch preserves it.

A standalone UIKit startup app, without XCTest or Swift Testing, reproduces SIGABRT on iOS 26.0 (23A343): main thread, no current Swift task, a private synchronous Int TaskLocal scope, and release of an implicit-deinit actor class. Its crash reports show malloc pointer-not-allocated → TaskLocal::StopLookupScope → swift_task_deinitOnExecutorImpl. State churn and Go telemetry are not prerequisites. Outside the scope, after the scope, in a Swift task, with an unisolated class, or with explicit empty/nonisolated deinit, the controls complete. `simctl launch` can return zero after this abort; probes require a completion marker instead.

[Swift issue #88036](https://github.com/swiftlang/swift/issues/88036) reports: “This reproduces on iOS 26.2 and older, and appears fixed on iOS 26.4.” That is the reporter's observation, not an Apple release guarantee. [Swift runtime PR #85204](https://github.com/swiftlang/swift/pull/85204) explains: “Item::destroy will call free when there's no task”; its allocation fix merged October 30, 2025. It does not identify an iOS shipping version. Local runtimes are only 18.2 and 26.0; 18.2 cannot run the Go app. Versions 26.1, 26.2, 26.3, 26.4, 26.5 and newer are not locally tested. CI runs an unguarded control and prints its actual runtime/compiler; do not infer a 26.4 boundary from a 26.5 pass.

CI run 41437573191, unit job 125261892396, observes **iOS 26.5 (23F77), Swift 6.3.2 (swiftlang-6.3.2.1.108)**. All eight standalone modes complete with pass/exit markers and no timeouts. The source controls with implicit default-isolated and explicit MainActor classes both pass inside the synchronous task-local scope, with main=true/currentTask=false. Outside completes in 9.465 seconds; inside 4.873, explicit 2.842, and the remaining controls 2.073–2.752. The runtime artifact and unit shard finish successfully. This proves the observed compiler/runtime pair passes these controls; it does not establish which iOS 26.1–26.4 runtime first fixed the bug or safety on real phones. The older 30-second timeout remains unexplained, although the same UIKit/exit path now completes on 26.5.

The latest-desktop cleanup (#813) removes the boolean Access mirrors from value-only agent, settings, details, capability and command structs. It also makes historical queue inference an explicit Bool in the existing projector value; live projections never enable it. No reviewed class gains or loses a stored field, callback or owner, so its policy surface and teardown mode stay unchanged. Persisted finished-run names/missions and the historical transcript reducer remain supported.

#1107 moves delayed main-actor actions onto `AnnexClock.after`. Two reviewed classes each lose one value field (`CompanionStore.draftSaveGeneration`, a counter that task cancellation already covered, and `CompanionDispatcherPresentationOwner.clockIsInjected`, the switch between the two warm-up waits). No class gains a stored field or an owner, and no teardown mode changes.

Managed-hook review adds one value field to `CompanionPreviewService` (**arc_only**): `sampleManagedHooks`, a target-keyed dictionary of the Sendable value struct `CompanionManagedHooksSample` (Strings, Bools, Ints, Data and nested value structs). It holds no callback, task, transport or UI owner. The review UI and inspection state are structs, so no class is added.

Permission-prompt lag fixes update two reviewed classes and add two reviewed owners:
- `CompanionConversationState` (**arc_only**) adds `decisionState: CompanionConversationDecisionState`, a Sendable value-only projection (`sessionID`, `isLoading`, `requiresResync`, `error`, `decisionItems`, `approvalsByID`) with no closures, tasks or UI owners.
- `CompanionDispatcherPresentationOwner` (**main_actor_task**) adds two optional `String` keys (`contentKey`, `hostedContentKey`) and three optional `@MainActor` closures (`makeContent`, `commitContent`, `onStop`), all cleared in `stop()` (which invokes `onStop?()` to clear hosted bridge closures) and transferred into the existing MainActor retirement task in `stop()` and `nonisolated deinit`.
- `CompanionDispatcherHostedState` (**main_actor_task**) is a graph-independent `@Observable` bridge holding SwiftUI/value snapshots, never-reused `UUID` scope tokens, non-retaining weak scope witnesses, and three UI/closure holders (`storedVoiceReturn`, `actions`, `debugProbes`); `nonisolated deinit` transfers all three into a real MainActor `Task` with `withExtendedLifetime` so root state bindings and voice handles tear down on MainActor.
- `CompanionNeedsYouRenderSession`, `CompanionNeedsYouRenderBox`, and `CompanionNeedsYouCardBox` (**main_actor_task**) hold pointer-identical Needs you render inputs (`frozenBox`, `liveBox`, and per-card boxes) so `CompanionNeedsYouContent`, `CompanionNeedsYouFrozenInputs`, and `CompanionAttentionCard` receive a single unchanged reference while pushed without relying on `.equatable()`. `prepare` clears `frozenBox` synchronously on pop/tab exit and invalidates it when `store` or `decisions` identity changes; each `nonisolated deinit` transfers its handles into a real MainActor `Task` with `withExtendedLifetime`.
- `CompanionHostState` and `CompanionAgentState` (**arc_only**) are per-host and per-agent `@Observable` slices holding only Sendable value snapshots (`CompanionHostMetadata`, `projectNames`, `dispatcherVoiceCallActive: Bool`, `CompanionDispatcherSettings`, `CompanionSenderResolver`, `CompanionSenderDirectoryFingerprint`, `CompanionAgent`, `[CompanionGrantRequest]`), with empty `nonisolated deinit {}`. `CompanionStore` retains them in `@ObservationIgnored` dictionaries alongside a non-observable `rawHosts` mirror and value-only root/banner projections (`hostIDs`, `hostThemes`, `helperRoutingLabelsByHost`, `needsYouBannerAgents`, `needsYouBadgeCount`, `dispatcherNeedsYouBadgeCount`). `CompanionLiveService` (**arc_only**) likewise adds only `dispatcherVoiceCallActive: [String: Bool]` and `dispatcherVoiceUpdateSequence: [String: UInt64]`, value-only host-keyed maps cleared on host removal and shutdown (with `dispatcherVoiceCallActive` also cleared on disconnect, overflow, and `dropDispatcher`), with no callbacks, tasks, UI owners, or deinit work.
- `CompanionRootActionBridge` (**main_actor_task**) holds `CompanionRootActionHandlers` (live `@MainActor` action closures capturing only independent `@State` bindings and `Store`/`Preferences`, never `self`, `CompanionStateLifetime`, or the bridge), never-reused `UUID` scope tokens, and non-retaining weak scope witnesses. Environment action wrappers capture the bridge weakly with `.bridged(UUID)` equality; `nonisolated deinit` transfers `handlers` into a real MainActor `Task` with `withExtendedLifetime`. `CompanionRootActionBridgeDismantleAnchor.Coordinator` (**arc_only**) stores only `weak var bridge` so `dismantleUIView` calls `clear()` on MainActor when `CompanionRootView` unmounts.

## Production reachability and limits

The source audit of Go plus pinned Framebriar v0.5.0 finds three `withValue` sites: AnnexTelemetry.measure, AnnexTransport.run, and SDK Telemetry.withSpan. All use async operations, so those scopes execute inside a Swift task. measurePerformance and measureRoutine install no task-local scope. No synchronous app-owned no-task scope was found. Re-audit after SDK adoption.

Five offline production-shaped cycles on 26.0 mounted the actual root, navigated to Dispatcher, applied offline/resync/synchronizing/connected state, returned, recreated root values and tore down the window/store. These ran through DispatchQueue callbacks without XCTest, without adding a scope, and with currentTask=false / AnnexTelemetry.current=nil. Both lazy-only and fixed variants completed. This is synthetic reconnect state, not URLSession/network/device proof. Internal SwiftUI/framework scopes are not exhaustively observable from these public APIs. We have not demonstrated the crashing combination during ordinary production navigation, and cannot prove it is test-only. Forcing a private or Annex scope in the same no-XCTest app reproduces real Queue/Part/Transcript/holder releases before the fix.

Lazy queue ownership removes repeated allocation/discard on SwiftUI root initialization; it does not fix arbitrary class release. The lifetime wrapper itself needed the deinit review. CompanionNavigation on origin/go-dispatcher-tab/first-tab is a value struct: it repeats preference/restoration work but has no actor-class deinit. Preview/demo Store and Preferences construction, SDK preview presenter construction and terminal focus State construction were audited; this patch does not redesign all their ownership. The exact viewport declaration and value helpers extracted from the unmerged reading branch abort in the same no-XCTest scope control; adding only its empty nonisolated deinit makes that control complete. This is declaration-level evidence, not a full reading-branch integration test; After #217 merged, this patch also reviews and protects the actual Bookmark, Viewport and TimelineProjection classes; both hosted and no-XCTest scope probes include populated reading holders.

## Field affinity decisions

#818 retains AnnexManualClock in the shared product Transport source: new package and hosted tests on main use its full API, including the monotonic clock added by #916. Its existing ARC-only policy entry, lock, Sendable continuations, sleeper synchronization and nonisolated empty deinit are preserved exactly. The duplicate test-support implementation is removed. Hosted tests that bridge the package clock into the app-local AnnexClock forward now, sleep and monotonicNow. MemoryAnnexPairingStore and the registry cleanup convenience live in the test-only AnnexTestSupport target, linked by package and hosted tests. Production clock behavior, Keychain persistence, shutdown and security gates retain main's behavior. The unused telemetry single-sink closure and legacy enrollment Bool are deleted; retained observers and UUID capture owners keep their existing locked ownership and explicit removal. No waiver is widened.

#975 marks `CompanionTelemetryPump.sleep` `@concurrent`, matching `AnnexClock.sleep` (#1019): a bare async function type is nonisolated(nonsending) in the app target, so a stored closure could otherwise run on the caller's actor. The attribute changes only the executor the closure runs on, not what it owns. The field remains one Sendable closure; the production default stays capture-free (`Task.sleep`), tests inject fakes that own no UI object or teardown work. The ARC-only policy, reason and empty nonisolated deinit are unchanged; only the recorded field type is refreshed.

The opt-in DEBUG-only `CompanionDispatcherFrameProbe` is ARC-only: it stores scalar timing/counts,
an open/close String, an ObjectIdentifier value and **weak** CADisplayLink/observed UIView references. The run loop owns that
link/target until MainActor finish invalidates it; the weak return edge forms no cycle. The diagnostic
registry owns no presentation owner, Store or view. A three-second cap unregisters and invalidates an
abandoned probe, recording an expired sample that cannot pass the audit. Empty nonisolated deinit
releases only values/weak storage. Production Release excludes the sampler. File output contains only
synthetic case names and timing/counts and happens after sampling stops.

The idle Dispatcher warm-up adds a cancellable task with a weak owner and an erased cached-only
render view. The task waits on a main-queue timer without retaining its owner, and is cancelled on
open, inactivity, identity changes, stop and deinit. Both the view and handle are transferred
to the existing MainActor retirement task. The hidden render gets its own reading bookmark;
it does not request history, settings or behavior, or mutate the saved reading position.
Admission is one-shot per target/layout structure after 1.8 seconds of sampled quiet root state.
A pushed active route, keyboard, tracking control or visible tracking/dragging/decelerating scroll
refuses that opportunity. Completed preparation survives inactivity; item/reply churn cannot
re-arm it. Cancellation before completion uses the normal first-open layout fallback. The
synchronous SwiftUI layout is not preemptible; report its largest single main-thread block,
including the remaining risk of input arriving during that block, with simulator measurements.

#805's `CompanionDispatcherPresentationOwner` uses **main_actor_task**, never isolated deinit.
Its strong main-affine fields are one anchor UIView, a retained `UIHostingController<AnyView>`,
erased SwiftUI content, a native UIViewPropertyAnimator and a UIPanGestureRecognizer.
The recognizer measures movement in the fixed anchor, so interactive scaling never moves its coordinate system.
Its target/delegate holds only a weak owner pointer. The MainActor close callback captures root state bindings,
with no reference back to the presentation owner. The scheduled task and animation callbacks capture the
owner weakly; admission clears its task handle before reconciliation. The transition source is a weak UIView.
Other fields are scalar values, an optional interaction-identity String and an animation generation
that fences stale completion callbacks. No stored closure creates an owner/Store cycle.
The nonisolated deinit transfers every strong UI field, target, close callback and appearance flag into
one real MainActor task. Retirement removes the recognizer, awaits and dismisses any child-owned sheet,
stops animation, balances appearance, removes containment and clears the hosting content. Explicit dismantle
captures the same resources before clearing storage, without capturing self in its cleanup task.
Closing merely hides the retained graph and disables its hit/AX scope. Known Dispatcher removals, store
replacement, sign-out and scene/root teardown dismantle it; additions preserve the existing editor graph.
The exact storage surface and deinit body are registered.
Missing-parent admission now waits on an injected Sendable AnnexClock, capturing only the clock
and a weak owner across its 16 ms retry sleep. Production uses capture-free live clock closures;
tests use the UI-free manual clock to synchronize attachment and cancellation. Suspension and
retirement cancel admission inside the MainActor cleanup task, including nonisolated deinit. Admission\nstops after at most 120 sleeps (1.92 seconds), clears its task handle and permits a later update\nto try again. No UIKit subclass or new isolated deinit is introduced. An ordinary
close waits for the child's sheet to dismiss in a MainActor task holding the existing controller
and a weak owner, then revalidates identity before zooming out. Hidden editors reset their transform.

`CompanionDispatcherPanTarget` is **arc_only**: one weak owner pointer, NSObject base, no strong UI
resource, closure, task or teardown effect. Its callbacks are MainActor-isolated and its explicit
nonisolated empty deinit releases only weak storage. The presentation owner removes the recognizer
on MainActor before dropping the target. Its exact weak-only surface is separately gated.

The DEBUG-only cold-launch proof optionally constructs `CompanionLocalDrafts` using a fixed
synthetic preview defaults suite. It changes only the reviewed Store constructor capture in
`CompanionPreviewRoot`; the persistence implementation and its ARC-only ownership are unchanged.
No live pairing, diagnostic enrollment, screenshot or command gate is changed.

Draft-save debounce (#832) adds a Sendable task handle, UInt64 generation and Bool dirty flag
to Store, plus an optional value target identifying the native edit. Each edit immediately
writes one recoverable per-target record; only whole-dictionary compaction is debounced.
One additional Bool fences the initializer's observed assignment: replaying saved drafts
performs no new recovery write and starts no timer. It has no owner or teardown effect.
The sleeping task captures a weak Store and its existing Sendable clock, never a
UI value or a strong Store across the wait. MainActor checkpoints cancel/flush explicitly;
the empty deinit performs no persistence or cancellation. Constructor captures are unchanged.
The slash-token cache owns one exact draft String, a caret enum containing String indices,
an optional String/Int token and an Int counter. These are plain values with no callbacks,
tasks or UI handles, so its empty ARC-only deinit needs no actor-bound cleanup.

Dispatcher visible-chat recovery adds five Store fields: two `Set<CompanionTarget>` values, an optional `CompanionDispatcherChatPrompt`, a UUID→chat-prompt map and a UUID→(reset-prompt, target) map. Targets contain String identifiers; chat prompts contain UUID, String and action-enum values; reset prompts contain Strings, optional Strings and the reset enum. These own no callbacks, tasks, UI objects, services or actor-bound teardown. Claims are explicitly consumed before commands; shutdown admission and the existing epoch/session checks refuse late dispatch. No deinit cleanup or constructor capture changes are required. The Store retains its empty ARC-only deinit and all other class ownership records remain unchanged.

Cross-entry mutation admission (#622) adds `settingsMutationOwners: [CompanionTarget: UUID]`.
Its local `SettingsMutationReservation` contains only a `CompanionTarget` (String identifiers)
and a UUID value. Neither owns a callback, task, service, UI object or teardown work. Existing
catalogue cleanup invalidates a removed target's token; only a matching current token releases
its pending membership. This prevents an old completion from releasing a replacement writer.
A generic same-provider settings read must still own its token before forwarding a mixed edit.
These values leave Store's empty ARC-only deinit, constructor captures and runtime shutdown
sequence unchanged. The surface records classify these exact values; they waive no binary,
actor-affinity, lifecycle or hosted gate.

Feedback renewal proof (#609) reviews exactly three changed constructor capture records, not new
teardown exemptions. AppRoot's DEBUG fallback and Release branch contain two identical Store
constructors with the already-reviewed LiveService, Bool and optional local persistence owners.
The DEBUG renewal fixture's capture-free Store constructor uses the reviewed UI-free PreviewService,
without persistence. Its lazy lifetime factory captures only the synthetic FeedbackModel and
per-launch UserDefaults: no Fixture/self, UIKit object or UI-capturing callback. The model has nil
telemetry/diagnostics and default incident/clock providers; its Client actor owns a frozen Date,
configuration values, lock-protected in-memory enrollment/queue values and a non-socket transport
holding only a lock, optional immutable Data and an Int counter. The preserved local 26.0 Debug
binary emits ordinary FeedbackModel deinit symbols, not an isolated-deallocating symbol. This is
specific emitted-symbol evidence, not an SDK-wide safety exemption. Unmaterialized factories own
only that UI-free model/defaults graph; materialized factories additionally cache Runtime, whose
existing MainActor-task teardown remains unchanged. Temporary prior DEBUG hooks are restored by
defer during factory invocation, not retained as additional factory captures. Preferences retains
only its reviewed values/UserDefaults. Runtime still stops Presenter and shuts down Store before
awaiting lifecycle/service teardown. Class policies, stored-property fingerprints, deinit bodies
and enforcement remain unchanged; the reviewed rules must pass against the preserved same Swift
binary before any new admission.

Agent-row access defaults (#434) add only two Store dictionaries keyed by Sendable project/agent targets
with permission-level enum values. They retain no UI objects, callbacks or tasks and introduce no deinit
work. The response fence also holds `accessDefaultGenerations: [String: UUID]`, a per-host map of
Sendable values cleared by explicit shutdown. The Store's empty ARC-only deinit and constructor captures
are unchanged.

Pinned-decision preview streaming (#387) adds only `pinnedDecisionStep: Int?` to PreviewService.
This numeric history-start gate owns no callback, UI object, task, or teardown work. Its existing ARC-only
policy and constructor captures remain unchanged; the surface fingerprint includes the new value.

Linked projects (#389) add only `projectLinksSourceID: String?` to Store, selecting one connected
desktop's authoritative full set. Host's link payloads contain Sendable arrays of String-only
group/reference structs and an optional Bool truncation marker; derived project entries are value
snapshots, not retained UI owners. LiveService and PreviewService add no stored fields or constructor
captures. No callbacks, tasks, UI objects, deinit work or teardown policy changes are introduced.

Session/Saved model refresh (#276) adds only `settingsRevisions: [CompanionTarget: UUID]` to Store.
Both keys and values are Sendable value identifiers; the map owns no callbacks, UI objects, tasks or cleanup work.
Only that stored-property surface changes; Store's existing ARC-only teardown and constructor captures remain unchanged.
The follow-up run-baseline refresh adds only an optional Int sequence to the value-type chat projector.
Its one-shot task captures LiveService weakly plus target/session/sequence values; no new class storage,
UI owner, task cleanup or teardown policy is introduced.
Automatic-reconnect invalidation reuses LiveService's existing `reviewGenerations` value map, already rotated
on disconnects, transport resyncs and desktop epoch changes; it adds no stored properties.

Desktop updates (#359) add only Sendable update/review snapshots, String versions/epochs/notices, command-id sets and an optional restart-mode enum to Host, Store and LiveService. Grant rows include an optional String snapshot epoch. Store's request/cancel retry map uses a value key containing only the host id, epoch and optional request id. Its attempt values contain only String/optional String command ids, previous/observed request ids and initial/target versions, so authoritative status can retire resolved outcomes. Terminal shutdown clears retry, receipt and epoch state; Store's Bool admission fence prevents late events or command replies from restoring it. These are explicit shutdown actions, not deinit work. PreviewService adds a Bool fixture flag and reuses its value-only host snapshots. No new callbacks, UI owners, deinit work or constructor captures are introduced; their ARC-only policies remain unchanged.

The #400 ingress queue adds only host-keyed arrays of Sendable `AnnexTransportEvent` values and Sendable `Task<Void, Never>` drain handles. Events retain the same immutable wire/diagnostic values already held by the transport stream, not UIKit owners. Drain tasks capture LiveService weakly, like its existing subscription task. Invalidation explicitly cancels both tasks and clears pending events; deinit still does no cancellation or actor work. The reviewed LiveService surface adds only those two fields; its ARC-only policy is unchanged.

The capability-gated update check adds only Store host-id sets, String errors, epoch/command-id tuples and UUID event revisions; LiveService's command-keyed UUID revisions prevent an old receipt from replacing newer status. PreviewService adds an optional update-state enum. These values own no callbacks, UI objects or teardown work. Shutdown clears the check maps, and the three narrowly reviewed storage surfaces retain their ARC-only policies.

An empty nonisolated deinit can release fields on the thread performing the last release. It is not a universal workaround. UI owners and unknown callback/protocol owners retain compiler-generated isolated teardown so their fields still release on MainActor. This leaves those runtime paths vulnerable to the old allocation bug if the missing production combination occurs.

Root replacement in #349 demonstrated that combination in UIKit's deferred hosting-controller destruction on iOS 26.0, first in Lifecycle and then in Runtime itself after protecting Lifecycle. Runtime therefore uses the distinct `main_actor_task` policy: its nonisolated deinit strongly transfers its feedback owners and the whole Store, LiveService and Lifecycle subtrees into a MainActor Swift task. Its first statement stops the presenter: remove notification observers, disable late offers/menu entry points, cancel status work and dismiss pending prompts. Still before any await, Store shutdown stops listening and clears provider flows, and telemetry subscriptions stop. Only then does the task wait for queued lifecycle transitions and shut down LiveService: disconnect transports, cancel their reconnect loops and relinquish registrations even if SwiftUI still retains Store. Quiescing the presenter before those waits prevents a dying runtime from offering feedback over its replacement. Owners are released with a current Swift task, without using the broken isolated-deinit entry point for Runtime. The gate fingerprints both Runtime's fields and exact deinit body; it must not become an empty ARC-only exemption or acquire uncaptured owners. Alive-runtime behavior and root replacement with a surviving app owner are unchanged. Root actions capture only their State bindings, not the AppRoot value and its runtime lifetime.

The Store audit is transitive, not inferred from its empty deinit: `providerV2Flows` owns `CompanionProviderV2Flow`, which retains its synthesized isolated deinit for injected service/callback owners. The retired v1 flow and its dictionary were removed in #810. Store shutdown explicitly empties `providerV2Flows` inside Runtime's MainActor task before any await, so a Store retained longer by SwiftUI can later die without owning isolated provider flows. Store's remaining reference holders are the ARC-only `CompanionTimelineProjection`, `CompanionReadingBookmark`/`CompanionReadingViewport`, `CompanionTranscriptExpansion`/`CompanionPartExpansion` and immutable `CompanionImageBytes`. Conversation/host/review/request/attachment state is value storage; task and clock handles are Sendable, and concrete service/persistence implementations retain their reviewed policies. Regressions cover both immediate populated-Store release and a Store retained past presenter destruction, then released in a synchronous TaskLocal/no-current-task callback. The active-transport regression uses a real AnnexTransport with offline IO and a manual clock; blocked-disconnect tests also cover one replacement screenshot offer, queued transition ordering and preservation of the replacement's same-host transport/icon fetcher. A root unmount alone does not run Runtime teardown while its app-owned lifetime survives.

The root-owner replacement regression waits for an actual teardown event before checking weak references. Each runtime's synthetic HTTP transport is owned only by its feedback Client and telemetry graph; transport destruction fulfills an XCTest expectation. Runtime, presenter, Client and telemetry bridge must then all be nil. This avoids sleep-based release polling without exempting any owner or allowing retries. CI run 43099666894 on iOS 26.5 exceeded the old polling deadline once, but the same invocation reached the later all-owners-release checks without another failure, then passed on retry. The original ownership class passed five serial iterations locally on iOS 26.0. This supports delayed teardown rather than a permanent retain cycle; the 26.5 scheduling delay was not reproduced locally.

`arc_only` means the current stored fields and concrete constructor captures were reviewed. Queue's production commit captures only Store, whose concrete service/persistence graph is also reviewed as UI-free. The generic lifetime wrapper is approved only at the reviewed constructor sites; it must not acquire raw UI values or UI-capturing factories. The app-owned Runtime factory is reviewed: it captures only the test-mode Bool, runs install-reset before constructing Runtime, and stays lazy in preview/probe modes. Its owner is ClubhouseGoApp State, passed by reference into scene roots; roots no longer construct lifetime holders. The cached Runtime defers its UIKit fields' teardown to a MainActor task as described above. The DEBUG shake fixture also uses a lazy holder: its capture-free factory produces a FeedbackModel, synthetic transport and CompanionFeedbackPresenter. The model and presenter keep their existing teardown; the transport owns only locked value data. Discarding an unused holder never installs observers or creates a Client. CompanionSceneTestSupport exposes only a weak test reference to the holder; its optional pump and restore-boundary callbacks are DEBUG-only and cleared by the hosted tests. The restore fixture captures only a synthetic host, fake transport and numeric/Boolean gates, never UIKit. The DEBUG memory-registry root UI route likewise captures only the test-mode Bool. Weak references in terminal focus do not own or release the UIKit view. None of the ARC-only deinits invokes actor-isolated APIs, persists data or cancels work.

| Class | Policy | Owned fields / decision |
|---|---|---|
| `CompanionWakeFocusDiagnostics.Observer` | arc_only | Opt-in preview-only NSObject selector target holds Int counters, a ContinuousClock.Instant and the nonisolated Sendable diagnostic writer. The writer owns locked typed values/output state, a thread-safe Dispatch timer/queue and a Sendable descriptor opener; deinit only cancels its timer. No UIKit or main-actor callback ownership. MainActor begin/end register/remove observers; a transient transition completion captures only this UI-free observer. |
| `CompanionRecoveryFixtureService` | arc_only | DEBUG-only Bool admission fence, target/enum/Int dictionaries and Sendable checked continuations; no callback, UI or transport owner. beginTeardown closes future holds before resuming pending requests; deinit does no work. |
| `CompanionRecoveryFixtureScene` | arc_only | DEBUG-only synthetic service, a Store constructed with it, and Bool/Bool?/Int/target values. No callback, task storage, UIKit host/window or teardown action. |
| `CompanionHeaderReflowRecorder` | main_actor_task | DEBUG-only fixture owner of a CADisplayLink, ARC-only weak-view wrappers, value measurements and Observation storage. Phase completion and fixture disappearance invalidate the link on MainActor. The deinit fallback must not be isolated: iOS 26.0 aborts releasing an isolated-deinit class inside a task-local scope with no current task (#1144). A nonisolated deinit moves only the optional CADisplayLink into a real MainActor Task, which invalidates and releases it there. The task captures no self. Exact fields and deinit body are gated. |
| `CompanionHeaderReflowRecorder.WeakView` | arc_only | DEBUG-only wrapper stores only a weak UIView pointer, supplied by registration. No owned UI object, callback or teardown; destruction releases only weak storage and cannot destroy the view. |
| `CompanionHeaderReflowRecorder.DisplayTarget` | arc_only | DEBUG-only NSObject callback target stores only a weak recorder pointer. The recorder owns and invalidates the display link on MainActor; the selector delegates synchronously there. No retained recorder/UI owner, closure capture or deinit cleanup. |
| `CompanionAnimatedImageUIView` | main_actor | UIView owning a UIImageView, bounded decoded GIF frames and an optional CADisplayLink (#1031). Stop, window removal, background and dismantle invalidate the link on MainActor. Keep main-thread destruction of the view graph; no ARC-only exemption. |
| `CompanionAnimatedImageTarget` | arc_only | NSObject display-link target stores only a weak view pointer. The view owns and invalidates the link on MainActor; the selector delegates synchronously there. No retained UI owner, closure capture or deinit cleanup. |
| `CompanionMediaRemovalView` | main_actor | UIView retains the page playback owner and exact displayed AVPlayer, plus a Bool removal marker. Constructor owns these references directly; no closures, tasks or captured callbacks. Dismantling clears only the matching player on MainActor at terminal removal, independently of owner deinit. UIKit superclass and both media owners retain synthesized isolated destruction; no ARC-only exemption. |
| `CompanionMediaPlayback` | main_actor_task | Preview page owner of an AVPlayer and its protected temporary media file (#1032). Matching mounted-player dismantle explicitly pauses the player, clears its item and deletes its file on MainActor. The deinit fallback must not be isolated: iOS 26.0 aborts releasing an isolated-deinit class inside a task-local scope with no current task (#1129). A nonisolated deinit moves the player, file URL and owner key into a real MainActor Task, which pauses the player, clears its item, deletes the file and releases all three there. The task captures no self. Exact fields and deinit body are gated. |
| `CompanionHeaderReflowProbe.Anchor.View` | main_actor | DEBUG-only UIView probe stores a weak recorder and a Part enum. UIKit superclass ownership retains its normal main-thread teardown; dismantle unregisters only the matching weak probe. |
| `CompanionArchiveReader` | arc_only | Sendable transport reference and value target/session/event dictionary. The `windows` Bool is a plain desktop-platform flag for content path matching, with no owner, callback or teardown change; no UI fields. |
| `CompanionArchiveTranscript` | main_actor | Injected reader protocol is not constrained to UI-free implementations. |
| `CompanionBackgroundLease` | arc_only | One finite UIKit background task: `Int?` id, `Bool` ended flag and the provider (production: the field-free struct). Ended exactly once, on completion or in the expiration handler, both on MainActor; the handler retains the lease so expiry ends the task even without its owner. No UI object, callback field or teardown work; the empty deinit ends nothing. |
| `CompanionChatPerformance.DisplayTarget` | arc_only | Stateless NSObject callback target; no stored fields or UI ownership. MainActor enum owns/invalidates the display link. |
| `CompanionCodeScanner.Coordinator` | main_actor | DataScanner delegate owns an injected callback; possible UI captures. |
| `CompanionPDFPreview.LinkGuard` | main_actor | Stateless PDFViewDelegate; its link and remote go-to callbacks do nothing. PDFView holds it weakly, SwiftUI from makeCoordinator to dismantleUIView, which removes the document first. New delegate owner, not ARC-only reviewed; retains isolated teardown. |
| `CompanionGutterTextView` | main_actor | Native UITextView/UIView superclass retains UIKit layout, selection, input and hierarchy owners. Added storage is only line-offset `[Int]`, token-count Int, optional UUID requests and optional Bool wrapping state. SwiftUI owns the constructed view; updates borrow it. Drawing captures self synchronously; the deferred line-scroll closure retains the view only on DispatchQueue.main. Retain synthesized isolated teardown; these value fields do not justify an ARC-only exemption for UIKit. |
| `CompanionMarkdownHTTPSOnly` | arc_only | Stateless Foundation NSObject/URLSessionTaskDelegate guards file-preview image redirects using request URL values and a transient completion argument. No stored fields, retained callbacks, constructor captures or UIKit owners. Explicit empty nonisolated teardown preserves its compiled Sendable-delegate behavior; the structured loading task, not deinit, invalidates/cancels its ephemeral session. |
| `CompanionComposerMemory` | arc_only | Only an optional UTF-16 offset bookmark, a COW draft snapshot for exact remount validation, numeric slash bookmarks, and a `Double` monotonic `lastTypingUptime` timestamp. The snapshot is released on remount. TextSelection and focus State stay in the composer view; the lazy lifetime factory captures nothing. |
| `CompanionSlashTokenCache` | arc_only | One COW exact draft String, a value caret enum with String.Index range, optional String/Int token and Int counter. No UI, callback, task or teardown owner; composer State constructs it without arguments. |
| `CompanionComposerPasteHook.Coordinator` | main_actor | Owns UITextPasteItem array and injected main-actor paste, dismissal and hardware-Return callbacks, including composer State bindings. Return repeat tracking is a plain value. Preserve isolated teardown; no new ARC-only exemption. |
| `CompanionComposerPasteHook.HookView` | main_actor | UIView superclass owns main-only UIKit state; coordinator, cached UITextView and discovery-root references are weak. Original hook/input ancestor paths are arrays of value wrappers containing only weak UIView pointers. One-shot selection restoration owns only a String/UTF-16-bookmark value snapshot, Bool, optional native identity and NSRange; discovery adds an Int counter. No new callbacks or teardown work. Keep isolated UIKit destruction; caching never retains the native field or hierarchy. |
| `CompanionFeedbackMenuCapture.Anchor` | main_actor | UIView state, owned gesture recognizer, weak control collection and KVO observations require UIKit teardown affinity. |
| `CompanionFeedbackSettingsCapture` | arc_only | UUID, immutable CoreGraphics bitmap and a Sendable capture-reason enum; sheet dismissal clears shared pixels even if SwiftUI retains destination values. No UI fields or callbacks. |
| `CompanionFeedbackOpeningPress` | main_actor | UIGestureRecognizer tracking state requires UIKit teardown affinity; the anchor is weak. |
| `CompanionDecisionQueue` | arc_only | Values/tasks plus commit closure. Reviewed production construction captures only CompanionStore, whose reviewed concrete service/persistence graph is UI-free; no raw UI capture permitted. |
| `CompanionPlanLimitsScreen` | arc_only | Dictionary of reviewed ARC-only CompanionHelperPresetsScreen snapshots. No retained task, timer, service or callback; SwiftUI owns structured polling tasks. |
| `CompanionHelperPresetsScreen` | arc_only | Sendable routing/Auto/quota snapshot, String/Bool, Date, UUID, ContinuousClock.Instant and Observation state; read/write closures are not retained. No UI fields, retained tasks/timers or cleanup resources. |
| `CompanionIconStore.ImageBox` | arc_only | Immutable Sendable CGImage wrapper, made only by bounded ImageIO decode; no UIKit ownership, callbacks or main-only teardown. |
| `CompanionImageBytes` | arc_only | Immutable Data bytes, Sendable; no decoded UIImage is stored. |
| `CompanionLifecycle` | arc_only | Bool, a private state enum, an optional Grace value (UUID, Sendable timer Task handle, optional reviewed ARC-only CompanionBackgroundLease), optional Sendable task handles, a Duration, an AnnexClock value of Sendable closures, the transition closure capturing only the reviewed ARC-only LiveService and CompanionVoiceAvailability in production, and two optional grace callbacks. In production AppRoot supplies both; each captures only the reviewed ARC-only LiveService, which holds no reference back to the lifecycle. Resume/suspension handles own tasks, never UI. Suspension cancels resume on MainActor during update, not during empty deinit. The resume and grace-timer tasks retain the lifecycle itself until they finish (the timer for at most graceDuration), which is a temporary cycle broken by completion and releases only ARC-safe fields; suspension and wake tasks capture only closures, prior tasks and that suspension's lease by value. The lease expiry handler captures the lifecycle weakly. The optional background-task provider is, in production, the field-free CompanionUIKitBackgroundTasks struct (tests inject a fake); it owns no UI object, callback or teardown work, and the empty deinit ends no task. (#349) |
| `CompanionSystemNetworkPath` | arc_only | Optional NWPathMonitor (a Sendable, thread-safe Network object, not UI), a run UUID, the latest value snapshot and one MainActor callback set by its owner. The monitor's handler captures this object weakly and is delivered on the main queue. No UI object or teardown work: the owner calls stop() to cancel the monitor. CompanionRuntime constructs it, assigns onChange once in start() with LiveService captured weakly, and calls stop() first in its deferred MainActor teardown. |
| `CompanionLiveService` | arc_only | Transport/value/task state, including a Sendable lifecycle-generation UUID and per-host String-to-UUID registration intent dictionary; intents add no callback/UI owner or teardown work, and are retired during explicit remove/shutdown, not deinit; current Dispatcher enabled state is a String-keyed Bool map, without callbacks or UI owners. The retired MCP-off cache and experimental-flag tuple were removed in #811. All three production callbacks in AppRoot still capture Runtime WEAKLY, not raw UI. V2 attempted/unresolved identifiers and held Apply receipts add only closed Sendable value graphs; no callback/UI/process owner or teardown work. New assignments require capture review.  Also owns value-only host projection ordering: UUID tokens, epoch Strings, Int64 watermarks and per-target String session tombstones; no new reference owner. Status-event patching (#1014) adds value-only catalog caches, patch sequences and throttle times, plus trailing refresh tasks that capture it weakly and are cancelled in cancelRefresh. The safety-refresh clock is a Sendable value (continuous `now` closure plus AnnexClock) with no captures in production and no owner or teardown work. The voice re-pair fence adds a String:Int hold count, String:Registration values (Sendable transports already owned in `transports`, value trust data, a non-UI client identity reference) and onVoicePairingReplaced, set only by Runtime with a weak capture, plus a String:UUID voice epoch map, a String:Int pairing-hold map, a String:Int pairing-generation map and String-keyed CompanionLeasedTransport leases (Sendable wrappers around the same transport actors with a lock-guarded flag). |
| `CompanionLiveTerminalChannel` | arc_only | Sendable transport/tasks/continuation and text/number state; no UIView, layer or delegate owned. Reviewed shell-reattach additions: resumable, needsNewIdentity, spawnUnacked and reattachingUnopened are Bools, and makeSessionID is a `() -> String` id generator whose production default is a capture-free `UUID().uuidString` (tests pass closures over local Strings). None owns a UI object, task or teardown work. |
| `CompanionLocalDrafts` | arc_only | Thread-safe Foundation UserDefaults plus fixed snapshot/journal key Strings. Immediate per-target JSON records and snapshot-first journal retirement run on MainActor; no callback, task or UI owner. Empty deinit performs no write. |
| `CompanionLocalFinished` | arc_only | UserDefaults plus fixed String; no UI fields or deinit I/O. |
| `CompanionMarkdown.Box` | arc_only | Immutable markdown document value; NSObject cache wrapper has no UI fields. |
| `CompanionContentReferenceCache` | arc_only | NSLock, String-keyed value entries (text String, images/references value arrays, Bool streaming, Int cost, UInt64 lastAccess), UInt64 LRU accessClock and Int limits/counters (#1223). No view, callback, task or service owner; every access is locked and empty nonisolated teardown performs no work. |
| `CompanionStreamingRenderCache` | arc_only | Replaces the slice Box. NSLock, String-keyed value entries, a UInt64 access clock and Int cost/entry limits. Entries retain only String/Bool/Int, a UUID/UInt64/Int/Bool append witness, and existing Sendable markdown/slice values (AttributedString, URL, nested arrays/enums). No AST, UI, callback, task or service owner; every access is locked and empty nonisolated teardown performs no work. |
| `CompanionStreamByteMeter` | arc_only | NSLock and an Int. The synchronous TaskLocal accounting observer is not stored; no caller, callback or UI owner survives the parse. Empty nonisolated teardown. |
| `CompanionStreamRenderInbox` | arc_only | NSLock, Bool/UInt64 admission flags and at most one pending array of String/UUID/Int/Bool input values. No task, continuation, service or UI owner. All storage access is locked; empty nonisolated teardown. |
| `CompanionStreamRenderIntent` | arc_only | Non-observable synchronous frame ledger: NSLock, target/session String values, String ID set/order and one frame of immutable String/UUID/Int/Bool input values. No publisher, callback, task, continuation, UI or Store owner. Frame calls are serialized by the UI and storage access is locked; empty nonisolated teardown. |
| `CompanionPartExpansion` | arc_only | Optional Bool, weak `CompanionTranscriptExpansion` back-reference for `layoutVersion` bumps, and Observation registrar only (#1313). |
| `CompanionProviderV2Flow` | main_actor | Injected service and two callbacks keep synthesized MainActor teardown. Production closures capture Store weakly plus a value target; Store.shutdown releases providerV2Flows before any await inside Runtime’s task. Other fields are typed Sendable value evidence, with no resend queue or teardown work. |
| `CompanionPreferences` | arc_only | Stored choices are values and UserDefaults; the last-tab choice is a Sendable raw-value enum, and recent choices contain only Sendable CompanionTarget values. UIDevice is read during init, not retained. No callback, UI owner or teardown change. |
| `CompanionPreviewService` | arc_only | Boolean flags and Sendable AsyncStream continuation; no UI object/callback fields. #810 removes the retired v1 fixture String/Set/receipt dictionary. Current v2 fixtures retain only their reviewed Sendable value evidence; no UI, transport, process, session or callback owners. Existing ARC-only teardown/capture policy remains. |
| `CompanionPreviewTerminalChannel` | arc_only | Value scope/text/size and Sendable stream continuation; no UI fields. |
| `CompanionReadingSeed` | arc_only | Immutable opening values only: Bool, Int and optional String. Constructor Store/target are not retained; no UI handle, task, callback or mutable ScrollPosition. StateObject computes once per mounted target. |
| `CompanionTranscriptLiveSnapshots` | arc_only | Sendable `CompanionDeferredMarkdown.ScopedPresentation` value and Observation registrar only; no tasks, callbacks or UIKit objects. |
| `CompanionTranscriptSectionCache` | arc_only | Pure Sendable value snapshot fields (`UInt64` section/row revisions, `[CompanionTimelineEntry]`, `Bool` flags, optional `String`/`CompanionTarget`/`CompanionTranscriptEntryState`, `CompanionCapabilities`, `[String]`, `[String: String]`, `[String: RowSnapshot]` with per-row cached `ScopeMetadata`, plus six `Set<CompanionRawPath>`/`Set<String>` settled scope-metadata sets); no tasks, callbacks, Observation registrar or UIKit objects (#1313). |
| `CompanionTranscriptSplitState` | arc_only | Optional `CompanionTarget`, optional `String` tail/window start IDs, `Bool` live-turn/quiet-settle flags, and optional `CompanionFileStatScope`/`UInt64` frozen stat revision for idle-anchored mid-turn stability (#1313). |
| `CompanionEntryVisibilityToken` | arc_only | Observable `Bool` visibility and distance flags driven by outer transcript viewport; no UI owners or callbacks (#1313). |
| `CompanionTranscriptViewportVisibility` | arc_only | Dictionary of ARC-only `CompanionEntryVisibilityToken` instances and `Set<String>` visible and far-away IDs (#1313, #1100). |
| `CompanionSettledLayoutInvalidator` | arc_only | Weak `CompanionSettledHostViewController` pointer routing settled row media/detail height invalidations without retaining UIKit objects (#1313). |
| `CompanionLayoutFrameSignal` | arc_only | Observable `UInt64` revision counter for layout-derived reading-frame notifications (#1313). |
| `CompanionLayoutFrameSink` | arc_only | Value reading-frame maps/metrics (`Double`, `Bool`, `UInt64` position-generation counters, Bool-only `CommitResult`, `ClosedRange<Double>`) and weak pointers to ARC-only `CompanionReadingViewport`, `CompanionLayoutFrameSignal`, and `CompanionTranscriptViewportVisibility` (#1313). |
| `CompanionSettledHostHeightObserver` | arc_only | Weak `CompanionSettledHostViewController` pointer; no strong UIKit ownership or teardown work (#1313). |
| `CompanionSettledHostBridge.Coordinator` | arc_only | `UInt64` standalone openURL token only (#1313). |
| `CompanionSettledChildHostingController` | main_actor | `UIHostingController<CompanionSettledHostedRoot>` subclass isolating ancestor navigation/tab/split controller bridges while preserving UIKit containment; retains synthesized isolated teardown (#1313). |
| `CompanionSettledHostViewController` | main_actor | `UIViewController` owning the child `UIHostingController<CompanionSettledHostedRoot>`, VoiceOver focus observer token, and main-actor callbacks. Dismantle detaches child containment and removes the observer on MainActor; retains synthesized isolated teardown (#1313). |
| `CompanionReadingBookmark` | arc_only | Reading-position values and Bool plus the reviewed ARC-only ReadingViewport; no UI objects or callback captures. |
| `CompanionReadingViewport` | arc_only | Numeric SwiftUI/UIKit geometry snapshots and a bounded restoration value (UUIDs, numeric target/time/attempts, closed outcome); no SwiftUI scroll handles, tasks, UI objects or callbacks. UIKit publishes only value metrics here, never a view/delegate reference. |
| `CompanionReadingTouchObserver.Anchor` | main_actor | UIKit window/recognizer attachment and a view callback require main-thread teardown. |
| `CompanionNativeScrollTopObserver.Anchor` | main_actor | UIView delegate adapter owns view/status/geometry callbacks, a display link and UIKit superclass state; scroll view and original delegate references are weak. Dismantling invalidates the link, restores the original delegate and clears callbacks. No ARC-only exemption. |
| `CompanionNativeScrollTopObserver.FrameTarget` | main_actor | UIKit display-link target references the anchor weakly, preventing an ownership cycle. The anchor invalidates on completion, new intent and disconnect; a tick after anchor release invalidates itself. Retains isolated teardown. |
| `ReadingOpeningTouch` | main_actor | UIKit recognizer with a weak anchor; retains isolated teardown. |
| `CompanionTimelineProjection` | arc_only | UUID, counters/index dictionaries and Sendable timeline rows; reachable image wrappers own immutable Data with reviewed ARC-only teardown. No UI or callbacks. |
| `CompanionDispatcherPresentationOwner` | main_actor_task | Child controller, anchor, content, animator, recognizer and close callback transfer to MainActor. Retirement removes gestures, dismisses sheets and clears containment/content. Weak callbacks and target prevent cycles. Exact fields/body are gated. |
| `CompanionDispatcherPanTarget` | arc_only | Only a weak owner pointer and NSObject base; MainActor callbacks, no strong UI storage or teardown effects. Empty nonisolated deinit. |
| `CompanionRuntime` | main_actor_task | Nonisolated deinit transfers feedback and whole Store/service/lifecycle subtrees into a MainActor task. First quiesce Presenter, clear Store's isolated provider flows and stop listeners/telemetry without awaiting. Then settle queued transitions, shut down/disconnect and relinquish transports, and release owners inside the task. Fields and exact deinit body are gated (#349). |
| `CompanionHomeRenderSession` | `main_actor_task` | Lazy SwiftUI StateObject owns display snapshot and existing Root execution handles. StateObject teardown reproduced the isolated-deinit runtime invalid-free abort. Empty/nonisolated ARC alone cannot waive captured UI affinity: deinit copies actions/snapshot into a real MainActor Task and extends their lifetime there; exact fields and body are gated. No task handle is retained. |
| `CompanionStateLifetime` | arc_only | Reviewed constructors produce Queue, Runtime, a synthetic PreviewService Store, or the DEBUG feedback-fixture tuple. The DEBUG prefix-trim fixture adds a capture-free factory producing a synthetic reading PreviewService Store, with the same UI-free ownership graph. Factories capture Store, a Bool, or nothing; the #609 renewal factory additionally captures only the specifically reviewed synthetic model and UserDefaults graph described above. Runtime separately defers UI teardown onto MainActor. New constructor/capture sites require review. |
| `CompanionStore` | arc_only | Reviewed concrete production owners: LiveService/PreviewService, LocalDrafts/LocalFinished, value state and Sendable task/clock handles. Those implementations are UI-free; new Store constructor sites require review. The immutable project catalog adds only value-type project keys and integer offsets to the existing entries. Home decision projection stores only existing Sendable approval/question timeline values; no callbacks/tasks/UI owner. The provider v2 flow dictionary is cleared inside shutdown before any await; its injected service/callback owners keep MainActor teardown. Per-target conversation identities retain value-only snapshots/projections, reviewed below; the temporary text-update tag adds no callback, task or UI owner. |
| `CompanionConversationState` | arc_only | Stable per-target Observation identity with an optional COW conversation snapshot, UInt64 revision/structuralRevision counters (#1252), value-only chrome (metadata, approval/question values, tool-name String and message-ID/Bool dictionary), optional latest-message Date (#838), and incremental completed-tool path/output String dictionaries plus a Bool (#1239). No UIKit, closures, tasks, native resources or teardown work. Constructed directly by Store with no callback captures; a removed target publishes an empty value and releases its timeline. |
| `CompanionStreamDiagnostics` | arc_only | Value cursor map, lock-protected Sendable transport diagnostic scopes and telemetry; no UI fields. |
| `CompanionTelemetry` | main_actor | Owns SDK/MetricKit/subscription objects; their destruction affinity is not proved here. |
| `CompanionTelemetryPump` | arc_only | The OTLP exporter actor, the optional background-task provider (production: the field-free struct), two Sendable closures whose production defaults are capture-free, value inputs, and per-session Task handles, Bool and optional ARC-only background lease. Session tasks hold the pump weakly between loop iterations and strongly within one (a flush of at most 15 s plus a 30 s nap); no UI object, callback field or teardown work. The empty deinit cancels nothing: an orphaned session keeps the pump for at most about 45 s, makes no further request, exits at its next top-of-loop check and still ends its exporter session; a held lease ends at the latest at system expiry. |
| `CompanionTerminalFocus` | arc_only | Only a WEAK UIKit reference and Bool/Observation registrar. Weak-slot destruction does not release the view. |
| `CompanionInAppBrowser` | main_actor | NSObject delegate whose completion callback captures the terminal session and SwiftUI State (keyboard restore); it lives only while Safari is up. Preserve isolated teardown; no new ARC-only exemption. |
| `CompanionTerminalKeyInput` | main_actor | UIView/UIKeyInput subclass, session and UIKit superclass state; preserve isolation. |
| `CompanionGalleryContrast.Anchor` | main_actor | DEBUG-only UIView owns a Bool plus inherited UIKit view/layer/window state. Window attachment and contrast-trait updates retain UIKit/MainActor teardown; no nonisolated deinit exemption. |
| `CompanionGalleryService` | arc_only | DEBUG-only sample service owns only the reviewed ARC-only CompanionPreviewService. History uses synthetic value snapshots; no stored callbacks, UI objects, tasks, registry or pairing. The gallery's capture-free Store construction is reviewed with this concrete service only. |
| `CompanionToolbarIdentityCenter.Anchor` | main_actor | UIView layout state and SwiftUI State callback; queued samples capture weakly, dismantle clears callback. |
| `CompanionTerminalSession` | main_actor | Injected terminal-channel protocol can own main-only objects; preserve isolation. |
| `CompanionTerminalUIView` | main_actor | UIView subclass strongly owns key-input view, layers and UI state; preserve isolation. |
| `CompanionTranscriptExpansion` | arc_only | Dictionary owns only ARC-safe CompanionPartExpansion values plus a `UInt64` `layoutVersion` counter (#1313). |
| `PassthroughWindow` | main_actor | UIWindow subclass owns UIKit/controller/layer state. |
| `CompanionKeyboardVisibility` | main_actor_task | Process keyboard source owns a Bool, CurrentValueSubject, erased publisher and NotificationCenter cancellables. Notification closures capture self weakly, but subscriber callbacks can retain SwiftUI State. Nonisolated deinit moves both publishers and all tokens into a real MainActor Task, cancels observers there, and extends their lifetime through that task. |
| `CompanionTranscriptLayoutState` | main_actor_task | Owns a Bool/optional CGFloat viewport snapshot and its CurrentValueSubject/erased publisher. Publisher subscribers can retain SwiftUI State, so both references move into a real MainActor retirement Task. This avoids the iOS 26.0 task-local isolated-deinit abort without claiming the subscriber graph is ARC-only. |
| `ResourceBundleClass` | generated | Xcode-generated bundle-accessor class; no source patch. Runtime path remains unprotected. |

## Enforcement and validation

scripts/check-isolated-deinits.py checks the Debug binary's demangled isolated-deinit symbols against scripts/isolated-deinit-policy.json. A new synthesized isolated deinit requires classification. ARC-only entries must lose the thunk; main-actor/generated entries must retain it. At main a8c1964, the policy contains 24 ARC-only protections and 12 retained isolated paths (11 main-actor plus one generated); the latter remain unprotected on an affected runtime if the triggering scope/release combination occurs. SDK adoption removed Go's EnrollmentShakeReceiver; icon-store work added an ARC-only image wrapper. Regenerate counts from the policy at each candidate head, as shown in [the release checklist](testflight.md#next-beta--release-notes-draft).

`main_actor_task` entries also lose the thunk, but are not ARC-only: their exact deinit body must match its reviewed policy, keeping main-affine fields alive until a MainActor task releases them. At #349 there are 31 ARC-only protections, one deferred main-actor protection and 16 retained isolated paths.

The extractor records every deinit declaration, preserving duplicates and marking conditional bodies. Deferred-main-actor policy requires exactly one unconditional approved body; an approved `#else` cannot hide an unsafe `#if DEBUG` branch. Named constructor capture checks share alias/name resolution with contextual initializers: plain and explicit `.init` calls through typealiases (including alias chains), `Self.init` through alias extensions, and module-qualified owner constructors all retain capture review.

Leading-dot contextual `.init` resolves visible binding/property annotations, return types and parameter types, including local aliases and typed closure parameters. Ambiguous overloads, shadowed untyped callees, generic placeholders and associated-type names stay unresolved. In particular, `T.Owner` cannot be misclassified as a concrete non-owner merely because its final component is named `Owner`; generic returns, argument types and explicitly typed nested closure returns fail closed without attempting to solve same-type constraints. For unresolved contexts, a conservative initializer-shape heuristic checks whether the call could construct one of the four reviewed owners: trailing closures always qualify, and other calls are matched against the visible owner initializer parameters and defaults. Unrelated value constructors are not fingerprinted. An unresolved candidate is reported as `unresolved:contextual-init` and the gate rejects it unconditionally, even if a policy entry attempts to approve that marker. Spell the constructor explicitly or provide a resolvable type context instead. This is a syntax-based ownership review aid, not general Swift type inference; unsupported candidate contexts fail closed.

Ownership review records contain readable SwiftParser-derived surfaces, not whole-file hashes. For ARC-only and deferred-main-actor classes they cover instance stored-property names/types, weak/unowned storage, storage wrappers/macros, inherited types, and nested value storage. Computed properties, property-observer bodies, methods, static caches and literal defaults are excluded. Comments and formatting are trivia and are ignored. Retained-isolation classes have no field fingerprint. The parser ships with Xcode; it requires no downloaded package.

The reconnect decision notices in Store (#378) add only a host-keyed array of `CompanionDecisionNotice` values: Strings, optional String session/epoch bindings, optional `CompanionTarget` identifiers, a String/enum action identity and a cause enum. They contain no callbacks, UI objects, tasks or teardown work. Their ownership does not change Store's reviewed ARC-only release policy. The parser ships with Xcode; it requires no downloaded package.

Capture-site records cover reviewed Queue/lifetime/Store/Lifecycle constructors, unresolved contextual owner candidates and LiveService's three callback assignments, including visible producer bindings (so changing `service` to a different implementation under the same name is visible). Changes inside one of these expressions conservatively require reviewing that site, including implicit captures; unrelated surrounding methods do not. The policy stores the inputs directly so a review shows which field or site changed, rather than an opaque digest. This is a review gate, not a Swift ownership theorem. No command automatically refreshes ownership approvals. Read-only `python3 scripts/deinit_surface.py --class CompanionStore` and `--captures Annex/Annex/Companion/Views/CompanionAppRoot.swift` show the relevant inputs for review. Focused tests cover method/trivia invariance, field/type/weak-storage changes, conditional storage, new sites and changed captures/producers; the negative binary control still rejects the lazy-only unfixed app.

The runtime-control script attempts the unfixed implicit class release without an OS skip. CI runs this observation after tests and their results upload, except on pull requests, with `continue-on-error` and a two-minute step cap. The observer has a 270-second overall budget and a 120-second per-launch limit; remaining modes are explicitly `not_run` if the budget expires. It exits zero regardless of observed outcomes. Setup and per-mode logs are opened before commands start; partial output and `summary.json` upload separately, including on timeout or setup failure. A timeout stays `timeout` even if the app printed completion before its console/exit stalled. A zero simctl status without a completion marker is `incomplete`, not proof of a pass or crash. Launch/exit markers and timeout-only probe process samples distinguish phases where available. Local 26.0 aborts the diagnostic `inside` and `explicit` controls; positive nonisolated controls and the actual fixed Go-type regression pass. The hosted regression dispatches to a no-current-task main callback and releases the actual types under both a private Int scope and AnnexTelemetry scope, with no OS guard.

The first CI observation (run 41419729147, job 125217566625) identified iOS 26.5 and Swift 6.3.2, then its first `outside` launch exceeded the old 30-second limit. The old runner discarded partial output on TimeoutExpired and wrote no mode log, so this supplies no runtime pass/crash result and cannot distinguish a cold launch delay from a stuck console/exit. Bootstatus itself took about three minutes, which suggests a slow environment but does not establish the launch timeout's cause. The probe retains its original UIApplication startup and `exit(0)` path so the next observation can identify where it stops.

The first hosted batch after protecting 17 classes still aborted in CompanionStore while SwiftUI released a prior avatar fixture. That failure prompted the concrete Store/LiveService ownership audit and two additional ARC-only protections rather than a retry-only claim. After the #213 rebase (55f7446), the final hosted batch passed 25 tests repeated three times (75 passing executions), with two pre-existing optional profiling skips. The new deinit tests have no skip or version guard. Package tests passed (962 in 115 suites), coverage ratchet passed (Transport 96.56%, Domain 94.12%), Debug and Release built, and the unchanged vendored SDK passed 66 tests and its 26-file hash check. All eight selected UI tests passed on this base: tree/relaunch, LongReply, preview navigation/content dismissal and all terminal tests. Five ownership-surface tests and negative binary/new-class controls pass. Final-head CI remains required.

## Read-only phone evidence

Both devices were still on Go 2.0.0 (147): iPhone 17 Pro Max on iOS 26.7.1 (23H30), iPhone 16 Pro on 26.6.1 (23G83). Their devicectl systemCrashLogs listings contained no ClubhouseGo allocator crash. The former had one CPU-resource report, action taken none: Nov 1, 2026 20:00:23.986–20:03:15.898 -0800, 171.91 seconds, 90 CPU seconds (~52%), foreground/user-interactive. Footprint rose 192.91→222.77 MB. Heaviest unsymbolicated samples traverse SwiftUI/SwiftUICore/AttributeGraph and Go offsets; they do not identify a Go function without matching symbols. This is separate performance evidence, not a deinit crash. Build 147 lacks newer classes, and retained-log absence is not a safety proof. No phone install/launch/reset/force-quit was performed.

After rebasing onto f0bc573 (#220, #229, #228 and #232), the ownership gate required reviewing only PreviewService's two added Bool flags and their ProcessInfo-derived constructor arguments; these add no UI ownership. The final local update passes 1,031 package tests in 130 suites, the coverage ratchet (Transport 96.66%, Domain 94.04%), 66 vendor tests plus 26 hashes, Debug and Release builds, both hosted deinit regressions on 26.0, six ownership-parser tests and 22 CI helper tests. The cold standalone outside mode completes and exits in 1.683 seconds locally; all eight modes produce logs, including incomplete affected controls, and the observer exits zero. This does not explain the old 26.5 timeout; final-head CI still needs to supply an observation.

The edab44e rebase includes #217 and #225 without conflicts. ReadingBookmark owns only position values and the reviewed ReadingViewport; ReadingViewport stores only numeric/string geometry; TimelineProjection retains Sendable row values and indices. All three have empty nonisolated deinits. Store's two new dictionaries now own these protected classes. PreviewService's reading Bool and its ProcessInfo-derived constructor argument add no UI ownership. Only these changed storage/capture surfaces were refreshed after review. That validation's policy contained 22 ARC-only protections and 13 retained isolated paths; current counts are in Enforcement and validation above.

On the edab44e base, local validation passes 1,071 package tests (136 suites), coverage ratchet (Transport 96.68%, Domain 94.00%), Debug and Release builds, vendor 66 tests/26 hashes, six parser and 22 CI helper tests, and the 22/13 binary policy. Both hosted deinit regressions and the composer typing/layout regression pass on 26.0; the existing resync measurement skips under its iOS 26.0 version guard. Populated reading holders release successfully under private and Annex task-local scopes without XCTest, and five root/navigation/fake reconnect/teardown cycles complete. The disposable simulator is deleted. The prior 72fd0d1 CI unit shard and all eight runtime controls subsequently passed; preview/other shard outcomes remain separate.

The resync measurement was then run separately after removing its pre-existing iOS 26.1 guard: `testNavigationAndForegroundResyncRequestCounts` passes on fresh iOS 26.0 (23A343), one pass / zero skips / zero failures with no retry. It mounts the actual conversation with 5,000 items and checks navigation/foreground/reconnect history-read counts (0, 1, 1). The guard stays removed in this patch. Its disposable simulator was deleted.

The reading-restore retry adds only a value session (UUID generation, fixed numeric target, attempts, start time and closed outcome) to `CompanionReadingViewport`; it owns no Task or callback. `CompanionReadingTouchObserver.Anchor` and `ReadingOpeningTouch` retain MainActor teardown: they own UIKit attachment and a view callback, with a weak recognizer-to-anchor reference. The observer disconnects when dismantled and immediately fails recognition so it neither claims nor delays touches.

The opt-in DEBUG reading-restore UI fixture has a capture-free lifetime factory producing Store with the already reviewed, UI-free PreviewService. Its forced-refusal callback and numeric polling task exist only in this synthetic route, and the task clears the callback on cancellation. It creates no Runtime, feedback client, socket or saved pairing.

The phone Sleep controls add only two `Set<CompanionTarget>` values to Store for requests and status refreshes. Targets contain String identifiers; neither set retains callbacks or UI objects. Store keeps its existing ARC-only teardown policy.

One notice model (#1131) replaces seventeen Store fields (sixteen notice slots and the private full-review fetch reasons: Strings, String dictionaries, an optional `CompanionHelperStartWarning` and per-host `CompanionDecisionNotice` arrays) with one `@ObservationIgnored storedNotices: CompanionNotices`. It is a value dictionary of `CompanionNotice` values holding the same Strings, warnings and decision notices, plus a UInt64 order stamp. It retains no callback, UI object or teardown work. Only those stored-property lines of Store's surface changed; its ARC-only policy, reason and constructor captures are unchanged.

The guided provider flow adds a String command-ID dictionary and a flow dictionary to Store. Each flow retains its own MainActor destruction for its injected protocol/callback owners; the production permission callback captures Store weakly, avoiding a cycle. Store performs no new teardown work. No nonisolated deinit is added to the flow, and no UI-affinity rule is waived.

Full-event review (#333) adds only value records to Store and LiveService: String/UUID bindings, immutable Sendable event/reference structs backed by AnnexJSON, and String failure maps. These add no UI-owned fields, callbacks or teardown effects; their narrow stored-property surfaces were reviewed and recorded. The full-event URLSession delegate is explicitly nonisolated and protects its continuation, session and Data state with a lock; completion invalidates its private session. Background formatting captures only the Sendable fetched event, and cancellation stops the formatting task when its view task ends.

The #344 preview helper-preset fields were reviewed after the main build gate detected stale ownership metadata: `editedHelperPresets` is an optional Sendable CompanionHelperRouting value graph and `showsAutoQuota` is Bool. Neither introduces callbacks, UI ownership or teardown work; the PreviewService policy surface now records these fields.

Machine-qualified addresses (#339) change two reviewed storage surfaces: Store's `wrongMachines` maps CompanionTarget to a Sendable value struct (Strings and an optional CompanionTarget), and LiveService's `savedCommands` is now keyed by `CompanionCommandKey`, two Strings. Neither adds callbacks, UI ownership or teardown work.

Compact chat (#314/#322) adds two DEBUG-only synthetic owners and two DEBUG constructor sites. `CompanionRecoveryFixtureService` holds value dictionaries, a teardown Bool and Sendable `CheckedContinuation`s; `beginTeardown` closes admission before resuming held requests, and its empty nonisolated deinit does no resumption or UI work. `CompanionRecoveryFixtureScene` owns that service, a Store built from it, and Bool/Int/target values. The header fixture constructs Store with the reviewed PreviewService; its image renderer is method-local and Store keeps only the resulting versioned icon reference. Neither route creates a Runtime, transport or saved pairing.

Clubhouse grant requests (#337) change two reviewed storage surfaces: Store's `grantRequestsInFlight`, `grantRequestErrors`, `grantRequestNotice` and `grantAnswerAttempts` hold only slot Strings, String messages and (answer enum, String command id) tuples, and LiveService's `resolvedGrantRequests` maps host ids to Sets of request id Strings. None adds callbacks, UI ownership or teardown work.

The #351 unit-test-host flag adds only an environment-derived Bool to the existing `testMode` producer in AnnexApp's Runtime lifetime factory. It changes which runtime the hosted test process builds, not what the factory captures; the capture-site record was refreshed after review.

Linked shared Pin/Inactive (#460) adds only `pendingLinkedProjectStates: [String: CompanionProjectState]` and `linkedProjectStateSources: [String: CompanionProjectTarget]` to Store. States contain Bool/Date values and targets contain String identifiers. Neither dictionary owns callbacks, tasks, UI objects or teardown effects. Only this reviewed Store property surface changes; its ARC-only policy and constructor/capture sites remain unchanged.

Feedback's composed-toolbar capture (#294) adds `CompanionFeedbackMenuSource.Anchor`, a label-local UIView marker with no stored fields. It computes the enclosing UIControl and finds the existing window capture adapter without retaining either. Its queued refresh captures the marker weakly; UIKit's normal MainActor teardown is retained. The existing adapter keeps the same weak control registry/KVO ownership and cancellation cleanup.

Dispatch chips (#444) add one optional String to Preferences for the last Dispatcher independently of Home. ReadingBookmark adopts standard Observation for one semantic `followsLatest` Bool only; `position`, mounted state and its reviewed ARC-only viewport remain `@ObservationIgnored`. Nested offset/capture and whole-position writes compare the follow bit before assigning, so geometry never publishes. No application-owned callback, UI object, task or teardown effect is added; empty nonisolated teardown and all other ownership entries are retained.

Message Dispatcher external entry (#445) adds three ARC-only owners: `CompanionDispatcherLaunchInbox` owns only an optional Sendable UUID/source request; `CompanionLaunchAppDelegate` and `CompanionLaunchSceneDelegate` are stateless NSObject callback receivers. They retain no UIWindow, runtime, view, closure or credential. Method-local scene configuration stays under SwiftUI ownership. Their empty nonisolated deinits perform no work; routing and consumption happen explicitly on MainActor. No UIKit teardown is waived.

The external Dispatcher restore-failure acknowledgment adds one value-only Bool to `CompanionRuntime`. Its existing MainActor-task teardown and ownership policy mode are unchanged.

The external-launch authority correction adds one Store Bool (`hasReceivedHostReport`) and one DEBUG-only optional Runtime diagnostic value (`CompanionLaunchKeychainDiagnostic`: Int32 statuses and an outcome String). These distinguish unknown initial storage from a known empty report and retain status-only test evidence. They own no UI, callback, credentials or teardown work. Runtime and Store deinit bodies and policy modes stay unchanged. A capability probe uses a unique test-service Keychain item, deleting it synchronously after a successful add.

Hosted entrypoint review: `Self.unitTestHost` is the unchanged Bool producer for the same lazy Runtime factory; capture ownership and teardown policy are unchanged.


Provider v2 client ownership delta: LiveService stores only Set<CompanionCommandKey>, Set<CompanionTarget> and [CompanionTarget: CompanionProviderV2Applied]. The applied value contains a target, epoch/command Strings and AnnexProviderApplyReceiptV2, whose entire transitive graph is Sendable structs/enums, Strings, Bools and arrays. PreviewService’s opt-in DEBUG/UIKit fixture adds two Bools, two Set<String> values and the same optional applied value. These owners add no callbacks, UI handles, processes, sessions or cleanup effects. CompanionProviderV2Flow is explicitly main_actor, never ARC-only; Store’s explicit shutdown clears its flow cache before an await. Ownership surfaces were inspected with the existing cached parser; compiled deinit and policy acceptance remain required on the reviewed implementation head.

Provider capability read revisions add only [String: UUID] to LiveService’s existing value state, without callbacks, reference owners or teardown work. The generation is separate from connection review and advances on relevant same-epoch capability changes.

The opt-in #582 `CompanionReadingOpeningFixture` uses the same lazily constructed Store/reading-preview ownership as `CompanionReadingPrefixTrimFixture`. Its two exact constructor-capture records contain no producers; the Store/Preview service teardown audit is unchanged. Transcript opening state is value-only SwiftUI State and adds no actor-owned holder. The DEBUG observation hook is reset when the fixture task ends.

### HTML preview prototype ownership (review gated)

The HTML sandbox remains a WIP with active production rendering disabled. Its native tests, emitted-symbol check and independent iOS security review are pending. These records preserve actor affinity; they are not runtime acceptance or a security approval.

| Owner | Policy | Retained graph |
| --- | --- | --- |
| `CompanionHTMLSandbox.Document` | main_actor_task | WKURLSchemeHandler lifetime is owned by WebKit configuration. Stored state is values only: URL, Data, CSP, served Bool and retired compiled-rule identifier Strings; no view, callback or UI owner. The deinit must not be isolated: WebKit releases this handler from view teardown, where iOS 26.0 aborts an isolated deinit (#1129). A nonisolated deinit moves only the identifiers into a real MainActor Task, which removes those owned compiled lists through the MainActor WebKit store. The identifiers remain owned until the configuration-retained handler is destroyed. Exact fields and deinit body are gated. |
| `CompanionHTMLSandbox.Coordinator` | main_actor | Owns the WebKit scheme delegate, a weak WKWebView, injected MainActor stopped callback and watchdog/heartbeat Tasks. The callback can capture SwiftUI state and UI owners; weak task captures do not prove the transitive graph UI-free. Retain isolated MainActor teardown. Explicit retire stops loading, detaches delegates and cancels tasks during dismantle, independently of deinit.  The HTML coordinator also owns a bounded 15-second setup Task and a WKNavigation identity through first commit. Its setup/commit Bools and opaque probe UUID fence late callbacks. After commit, an actual outstanding isolation probe has the existing five-second deadline; overlapping probes cannot extend it. Retire cancels setup/probe/idle Tasks and releases the navigation identity on MainActor. Existing committed content retains its five-second probe budget while a replacement is configuring. Repeated source updates retain the original outstanding-probe Task and absolute deadline; the probe UUID, invalidated by response/commit/retire, fences callbacks independently of setup generation. |
| `CompanionHTMLSafari.Coordinator` | main_actor | SFSafariViewController delegate retains an injected MainActor completion callback capturing preview SwiftUI state and the full-view session. Preserve synthesized MainActor teardown; no ARC-only exemption for callback captures. |

| `CompanionHTMLSandbox.RetiredDelegate` | main_actor | Page-independent NSObject/WebKit delegate singleton. Only an integer denial counter is stored; no view, page or injected callback is retained. Keep native delegate affinity. Retired views retain denial and all-frame hardening until deallocation; compiled-list cleanup waits for the configuration-owned scheme handler’s isolated deinit. |
The stat-before-chip cache keeps at most eight metadata scopes, each bounded to 2,000 paths.
Store owns value-only target/session/roots/control-epoch/trust scopes, generation-stamped missing answers,
confirmed String sets, generation-stamped missing answers, per-path UUID/generation lookup authority,
UUID leases and UInt64 counters. Bounded per-path monotonic timestamps implement a three-attempt/60-second
admission budget. CompanionFileStatWork additionally owns at most two Sendable Task<Void, Never> handles
(one active, one queued generation demand), plus UUID/UInt64 worker identity values. Its worker captures Store weakly before the
cold debounce and borrows the existing UI-free service for each awaited stat. It captures
no presenter, view, UI callback or image. Shutdown and scope invalidation cancel work
explicitly on MainActor; Store's empty ARC-only deinit and concrete constructors are unchanged.
Trust UUIDs are host-keyed. A String host-ID set blocks new stat leases while replacement
pairing credentials are being registered; completing registration rotates that host's UUID
again. Pairing or epoch changes leave unrelated hosts' metadata intact.

Cold-launch appearance (#644) adds a value-only cache wrapper around optional UserDefaults
to Preferences and LiveService. The stored DTO graph is theme RGB numbers, String/enum
values, icon-reference metadata, Date and CoW maps/arrays; Preferences additionally keeps
bounded Data to skip decoding unchanged snapshots. No decoded image, UI callback, view,
credential, registry or transport is persisted. Runtime copies the cache value into its
service; lifecycle and Store constructor captures remain the reviewed UI-free service.
Their existing empty ARC-only deinits gain no cleanup work.

| Class | Policy | Reviewed ownership |
| --- | --- | --- |
| `CompanionColdAppearanceService` | arc_only | DEBUG-only cache value (optional thread-safe UserDefaults), optional Sendable icon reference, Bool and AsyncStream continuation of value-only events. The stream builder is synchronous and installs no termination callback; no UIKit owner, image, client or registry is retained. Its empty nonisolated deinit does no work. Fixture Store owns only this synthetic service. |
| `AnnexClientInfoLock` | arc_only | Owns an optional String and OSAllocatedUnfairLock on Darwin or NSLock elsewhere. Every read/write is locked; synchronous Sendable callbacks are not stored. No UI, task or callback owner survives a call, and the empty nonisolated deinit has no cleanup or thread affinity. |

The #644 re-pair appearance invalidation in `CompanionPreferences` retains only a `Set<String>` of host identifiers until a fresh authoritative appearance report; it adds no callback, UI owner or teardown resource.

For #821, `CompanionDecisionQueue.Pending` retains optional String epoch/session witnesses. Its production commit still captures only the reviewed UI-free Store, and passes a value presentation. No UI owner or teardown effect is added.

Streaming work (#828) adds a String → (first Int, last Int) index and Bool mutation fence to the
existing Sendable conversation value. Bulk item replacement rebuilds it; indexed edits preserve it.
No callback, UI, task or teardown owner is added to Store. Scoped work counters retain no recorder
in Store or the render cache; TaskLocal installs a Sendable test recorder only for the measured call.
The old slice cache wrapper is removed. All other affinity policies and capture surfaces are unchanged.

#910 adds only value metadata to retained graphs: optional `CompanionSessionHistorySupport` (a String enum) in an agent and optional numeric PTY snapshot headers in `AnnexHTTPResponse`. The buffer itself is a bounded Sendable String/value snapshot; no callback, UI owner or teardown effect is retained by the transport or service. New preview and presentation code uses structs/enums.
The #910 DEBUG archive-reader construction injects a stateless `CompanionAntigravityArchiveTransport` actor plus target/session values. It has no credentials, socket, callbacks, mutable state or UI captures; command execution is refused. The existing reader's ARC-only policy is unchanged.

File-stat liveness adds an observable scope-to-UInt64 revision map, with the same bounded
scope lifetime as its cache. It contains no callbacks or UI owners. Mounted cooldowns use
the existing worker's cancellable Sendable clock sleep, not a new task or timer owner.
AnnexClock adds a Sendable monotonic-time closure: live uptime or the manual clock's
fixed-origin elapsed time. The manual closure owns only the already reviewed lock/value clock.

The untested in-app diagnostic launch routes were removed under #842. Standalone runtime-control scripts and the real hosted ownership regressions remain; reviewed teardown policies are unchanged. The deleted offline diagnostic no longer contributes constructor-capture records.

The Runtime pairing invitation is a Sendable value with an in-memory confirmation handle. The handle owns only a lock, immutable target values and two locked Booleans; it has no UIKit, callback or actor-bound teardown. Runtime keeps its existing deferred MainActor teardown.

#822 adds an injected Sendable clock and value-only presentation in-flight reservations to `CompanionDecisionQueue`. Its production clock is the capture-free live clock; timer closures retain Queue weakly. The commit still captures only the reviewed Store graph and now returns a value-only outcome. Expired timers release their task handle without cancelling the committing task; Undo/manual-send cancels a waiting timer. Only preflight deferrals are requeued, never a service invocation. The empty nonisolated deinit and all existing affinity policies remain unchanged.

#822 review: Queue timer/Undo/reservation keys compare the full target, epoch, session, request payload and UUID attempt witness. Store retains only the last UUID per answered request in a value-only target/String map; every service invocation advances it, including refused direct/raw answers. Chat removal and shutdown clear these values. No new UI reference, callback, task owner or deinit action is introduced. The common duplicate-callback guard checks the entire payload within its current session.

#822 removal fence: Store retains a value-only CompanionTarget-to-UInt64 retirement generation for its lifetime. Actual chat/host removal advances only the removed targets using checked addition before clearing request attempt records. It never resets these tombstones, including during shutdown, so an older nil-attempt presentation cannot regain authority. Queue presentations/keys retain only the UInt64 value. No callback, task, UI reference or deinit work is added.

#822 connection fence: Store retains a value-only host-ID String-to-UInt64 connection generation for its lifetime. Each hosts report advances it with checked addition when a host goes from operable to not operable; it is never cleared or reset, including at shutdown. Presentations and Queue pendings retain only the captured UInt64, so an answer captured before a lost connection is refused (not retried) after a same-epoch reconnect. It is separate from the scope generation so an in-flight answer still owns its completion. No callback, task, UI reference or deinit work is added.

#822 completion ownership: Store records only the active response UUID per target. Each async call captures its existing Sendable submitting presentation; success and catch paths require the current owner, attempt, scope, epoch, session and payload before mutating. Its defer releases only matching pending membership. MainActor removal/shutdown retire the value reservations. No reference owner or deinit work is added.

#822 shared command leases: pendingCommandOwners replaces the stored pendingCommands Set with a String-target/UUID value map. The read-only Set is computed. Every old mutation/defer site uses matching lease admission/release; removal and shutdown retire leases on MainActor. No reference owner or deinit action changes.

Voice owner teardown (#1027 review fix): Runtime captures voice and a MainActor Sendable termination-token removal closure in its existing deferred MainActor task. Before the first await it removes the observer and calls explicit voice.shutdown(): attempt fencing, exactly-once active-call finalization, peer/mic close, audio deactivation/observer removal and path-monitor stop. The graph remains alive until that real task releases it; empty nonisolated adapter/controller deinits avoid the older runtime bug but are not cleanup mechanisms. The token closure owns only a NotificationCenter token whose handler references Runtime weakly. Runtime injection permits tests to release the real root owner during permission, held start, live and held resume, then deliver late callbacks. No isolated deinit or UI affinity rule is relaxed.

The terminationCleanup slot is a nonisolated(unsafe) optional var assigned once in wireVoice, called by MainActor Runtime.start after its once-only guard is set. This is a post-init write: MainActor serializes it, the strong start method invocation prevents final release during the synchronous assignment, and there are no later writes. The deinit copies the Sendable closure into a Task @MainActor without capturing self; only that task invokes it. The closure owns the NotificationCenter and token, and its handler references Runtime weakly. The optional var supports delayed wiring at start. Field and deinit fingerprints cover it without exemption. The started-owner regression injects a counting NotificationCenter, observes one installation/removal on main, posts a late notification, and checks no delivery or reopened media.

The call-button probe cache (#1061) adds `CompanionVoiceAvailability` to `CompanionRuntime`. It has an empty nonisolated deinit, holds only values, request task handles (tasks capture it weakly) and closures holding LiveService weakly, and needs no teardown. Runtime's MainActor-task teardown and policy mode are unchanged.

Runtime's `CompanionLifecycle` transition also captures `CompanionVoiceAvailability` (#1061), to ask computers again once `service.resume()` finishes. The availability object holds no reference back to the lifecycle or Runtime (its closures hold LiveService weakly), so this adds no cycle and no teardown work.

Group calls (#5189) add `CompanionRuntime.groupCall`, a `CompanionGroupCallController` with an explicit empty
nonisolated deinit (ARC-only: values, cancellable stale and drain tasks, the added leg's peer, and voice/transport
hooks that capture it weakly). It is not an isolated path, so the counts stay 54/3/32. Runtime's deferred MainActor
task retains it and calls `groupCall.shutdown()` before `voice.shutdown()`: any Add sheet is cancelled, the added
leg's peer is closed exactly once, its timers are cancelled and its hooks cleared, before the 1:1 call's own
shutdown releases the primary leg, CallKit and audio. Only CompanionRuntime's reviewed surface and deinit body change.

Narrowly observed root settings (#1204) add `CompanionRootSettings` (`main_actor_task`: five `Bool` values, `UserDefaults`, and an optional `nonisolated(unsafe)` MainActor Sendable `observerCleanup` closure written once in `init` and cleared in `stop()`; its nonisolated `deinit` transfers `observerCleanup` by value into `Task { @MainActor in ... }` to remove its `NotificationCenter` observer without capturing `self`). `CompanionRuntime` adds `rootSettings` and retains it in its deferred MainActor cleanup task, calling `rootSettings.stop()` right after `terminationCleanup?()` before any await. `CompanionStore` adds one value-only `Bool` (`hasHosts`).

Local performance logging (#1270) adds `AnnexPerformanceIngress` in the nonisolated
Transport package. Its NSLock guards a Bool and numeric-only Workspace value
(counts and Timing scalars). It owns no callback, task, UI object or disk handle;
its explicit empty nonisolated deinit performs no teardown. `AnnexPerformanceCounter` is also a nonisolated Transport class with MainActor-only
methods: it stores an opaque numeric key, Bool, numeric count/timing arrays and bounded
closed-schema stall values. Its buffers are prepared at chat opening and replaced
only during interval capture. No UI, callback, task, transport or teardown owner is
stored; its explicit empty nonisolated deinit only releases values. The writer is a
separate actor. App integration uses enums and value ViewModifiers, with no new
actor-isolated class or change to existing class storage/captures.


Detailed local diagnostics (#1276) adds `AnnexDiagnosticsCaptureFence` in the
nonisolated Transport package. It owns an `NSLock` and a `UInt64` generation;
all mutation/read access is locked. Its tokens retain that scalar fence owner,
which retains no token, callback, task, UI object or file handle, so there is no
cycle or thread-affine teardown. Its explicit empty nonisolated deinit only
releases the lock. The single production fence is process-lifetime; internal
constructors isolate fixture stores from each other's Clear probes. The detailed
writer remains an actor, and its export file writer is a value holding a file
handle with explicit finish/cancel on the owning off-main caller. No new
actor-isolated app class or UI teardown waiver is added.

`AnnexDetailedPerformanceAdmissionState` is a nonisolated transport owner. Its
NSLock protects scalar admission state, opaque numeric identity metadata and a
bounded value-record buffer. It retains no UI owner, callback, task or IO handle.
Its empty nonisolated deinit requires no executor hop or teardown side effect;
production owns one static instance and package fixtures own separate instances.

`AnnexPerformanceReceipt` is an immutable nonisolated Sendable transport class,
allocated only by enabled recorder admission. It holds locally minted numeric
ordinal/time/size/epoch values and an ObjectIdentifier value, with no reference
back to the admission state, UI, callback, task or file. Its empty nonisolated deinit
has no side effect. An optional reference adds one pointer to in-memory event
cases instead of copying the full receipt into every event while capture is off.
The event is not Codable; conversation application discards this metadata rather
than retaining it in transcript state or persistence.

Stable per-scope `openURL` environment relay (#1264) adds `CompanionOpenURLRelay` and `CompanionOpenURLRelayBox` (both `main_actor_task`). `CompanionOpenURLRelay` holds value scope/state fields (`scope`, `presentationID`, `selected`, `fullEvent`, `details`, `detailsEpoch`, `detailsLoading`, `htmlState`, `roots`, `archiveRoots`), an `OSAllocatedUnfairLock<Bool>` (`retiredLock`) for synchronous nonisolated retirement marking, a weak `CompanionStore`, and three `nonisolated(unsafe)` optional action values (`actionStorage` built once in `init` capturing `self` weakly, plus `openExternalURL` and `rootPreview` updated synchronously on MainActor during `body(content:)` and cleared in `retire()`). No stored closure captures `CompanionContentPreviews` or any SwiftUI `@State`/`Binding` box, both `static contentPresenter` and `static fullEventPresenter` capture `relay` and `store` weakly so retained presenters never retain `relayBox` across unmount, and actions fail closed synchronously when retired or when `store` is released. `CompanionOpenURLRelayBox` holds only the active optional `CompanionOpenURLRelay`, retiring the old relay on scope change and in its nonisolated `deinit` synchronously calling `current?.markRetired()` before `Task { @MainActor [current] in current?.retire() }` so there is no one-turn opening window. Neither class emits an isolated deinit (#1129).

#1351 keeps one decoded appearance copy in memory. `CompanionAppearanceMemory` (**arc_only**) holds the
`UserDefaults` owner, Codable/Sendable appearance values and an Int save revision; its static lookup holds
instances weakly. It retains no callback, task or UI owner. `CompanionPreferences` replaces its optional
`Data` comparison copy with that Int revision.

#1114 gives `CompanionStore` one queue per computer for the chats behind Needs you cards. `ChatQueue` is
`nonisolated` and holds only a list of targets and an Int; Store stays **arc_only** and its constructor captures
are unchanged.
