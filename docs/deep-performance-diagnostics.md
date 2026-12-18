# Deep local performance diagnostics: review specification

Second PR stacked on #1271 (issue #1276). The base PR stays independently shippable.
This specification incorporates the complete P1/P2 design review and the parent's
subsequent decisions. It supersedes the earlier 4 MiB / default-off / JSONL-only /
export-first pull draft. The initial candidate is approved with detailed capture
off; each subsequent integration requires fresh validation and review.

## Default, activation and overhead

Default-on is permitted only after paired actual mounted-chat streaming, scroll
and typing runs show BOTH p95 display-callback gap and main-thread CPU within 2%
of off, or within measured repeated-run noise, AND no added callback gap >50 ms.
Publish both modes' CPU, callback distributions, >50 ms gaps, throughput and input
latency, with repeated/interleaved order. A counter microbenchmark cannot decide.
This build ships off by default behind one Diagnostics switch in Settings. The
observed keyboard results do not establish a stable default-on gate.
Existing explicit preferences always override a shipped default. Four interleaved
base/detailed pairs compare detailed off/on with the independently shipped base
logger active; two fully-off controls separately expose total logging cost. The
mounted fixture includes 80 bystander agents and the same eligible-message
allAgents lookup used by LiveService, evaluated only after detailed admission.

Capture stops in background. Frame and resource sampling requires detailed mode,
foreground AND a visible chat, and external event/redraw/scroll/input activity.
A sample never counts as activity or arms another sample. Resource collection is
at most 1 Hz with tolerance, activity-armed and dormant when activity stops. Frame
observation uses an external-activity tail; it never wakes an idle app on its own.
A non-chat workspace/network event may arm a write-only flush, not frame/resource
sampling. Prepared scalar body counters never hash, allocate, publish or schedule.

## Time and identity boundaries

Store internal monotonic time only relative to a new random recording-session
origin. Never store/export absolute OS uptime or derive/export boot time. Wall
timestamps remain private until the typed export transform chooses ONE shared
origin across both rings. The export header contains the real start time rounded
to the minute ONCE; every record and nested stall uses milliseconds relative to the
same origin. No exported system uptime, persisted storage ordinal or correlation
ordinal. Reindex public sequences in export order. Mint local correlation ordinal
types in the recorder, with no initializer accepting a server sequence/request ID.
Fresh per-export keyed aliases remap correlation ordinals consistently within each
recording session; distinct typed namespaces separate chat, session and correlation.

Use ONE typed identity/time export transform for both rings and for in-app/Mac
extraction. Chat aliases share one map across base/deep records; session aliases
use a separate namespace. Locally salted opaque chat keys are prepared outside
bodies; no target component enters a record. Unknown inputs become fixed unknown/
other categories. No associated string/URL/error passthrough or raw unknown record.
Rotating aliases removes stored identity/ordinal/boot-time linkage, not all possible
linkage: minute start time, overlapping metric patterns, hardware performance and
relative timings can still connect overlapping exports. Do not promise whole-export
unlinkability. Never export a persistent capture-generation token or salt.

## Complete field table

Stored fields and transformed export fields are distinguished below. Every payload
is closed Codable values: enums, integers, booleans, optional closed structs and
bounded arrays. No String/Data/URL/error/arbitrary JSON payload field. JSON keys and
enum spellings are fixed source constants. Internal private-staging bytes are not
an export and must not become the user's output artifact.

| Field | Type | Meaning / safety |
| --- | --- | --- |
| schema | UInt16 | Supported fixed version only; reject unknown versions |
| private capture generation | Opaque numeric token, storage only | Same generation in every ring batch; detects a Clear during extraction; stripped before export |
| session | Private random 128-bit label; fresh exported session alias | Recording session only; not an OS/device/installation ID; separate alias namespace |
| sequence | Private local storage ordinal; exported freshly reindexed UInt64 | Restart scan/order only internally, never server seq/command ID |
| time | Private wall milliseconds + session-relative monotonic microseconds; exported relative milliseconds only | Shared export origin; true start rounded to minute once in header; no boot time |
| source | Fixed base/detailed enum | Makes overlapping interval sources explicit; consumers must not sum duplicate intervals |
| screen | Fixed base screen enum | Surface category, never title/route |
| chat | Optional opaque numeric label, freshly remapped per export | Shared base/deep export alias map; no names or target IDs |
| agentKind / provider | Fixed base enums | Closed product categories; unknown input becomes unknown |
| build | Numeric major/minor/patch/build + Debug/Release/unknown enum | Non-numeric bundle metadata becomes zero; no names/paths/revision text/signing/device metadata |
| lifecycle | Fixed enum | foreground/background/captureStarted/captureStopped/chatOpened/chatClosed only |
| activity | Fixed enum | snapshotDecode/snapshotApply/eventApply/wireProjection/transcriptProjection/catalogRebuild/layout/refresh/networkReceive/scroll/input/unknown; unknown without measured scope evidence |
| update | Closed struct | Fixed outer/event kind, known received frame bytes, decode/queue/elapsed microseconds, locally minted correlation token, separate projection/application count-total-max and observation enums plus applicationExpected boolean; global snapshot has no chat label |
| work | Closed struct | Fixed synchronous processing activity, elapsed microseconds, locally minted optional correlation token and standalone/latePhase/unmatched enum; suspended waits excluded from synchronous scopes |
| network | Closed struct | Fixed socket/catalog/history/agentState/other endpoint and phase; elapsed microseconds, optional-known byte count represented by sizeObservation, attempt count and delay; no endpoint strings, addresses, headers or errors |
| refresh | Closed struct | Fixed reason (snapshot/safety/fullCatalog/dirtyProject/helperPermission/history/wakePermission/reconnect/other), phase, delay and elapsed; routine completion does not claim HTTP success |
| stall | Closed struct | Relative start, duration, fixed screen/activity, optional main-thread CPU microseconds, fixed observed-trigger context and optional fresh correlation alias; context is not a claimed cause; unknown honestly; individual record |
| presentation | Closed struct | Individual keyboard begin/first-callback/settled/hidden/interrupted and first-stream callback/interrupted markers, numeric elapsed time, observation enum and optional fresh correlation alias; no keyboard type, locale, geometry or content |
| interval | Closed base metric projection | Bounded arrays: per-view redraws, fixed-event counts, count/total/max work; streaming/pending/scroll/keyboard/mountedRows/lowPower/thermal flags, transcript/tool counts and UTF-8 sizes only; nested stalls transformed onto same relative clock |
| resources | Closed struct | Process resident/physical footprint bytes; CPU user/system/main deltas and sample duration; separate CPU/memory observation enums distinguish missing baseline/failure from measured zero; low-power and fixed thermal state; no process list, identifiers or machine model |
| frames | Closed struct | Duration, callback count, expected interval, maximum gap, >20/34/50/100ms buckets; coalesced, not per-frame records |
| interaction | Closed struct | typing/scroll enum; input callback→next display callback count/total/max microseconds, coalesced count and unmeasured-input count when capture ends before a callback; no text, keystrokes, selections, lengths, positions, offsets, row IDs or coordinates |
| overflow | Closed numeric struct | Counts lost by coalesced/update/critical priority, phase-join losses, and a fixed 12-entry loss-by-payload-kind array; no raw errors |
| export header | Fixed version, minute-rounded start time, numeric retained duration and 12-bit unavailable-segment mask (absent and unreadable copies are both unavailable) | No salt, persisted labels/ordinals/uptime or local filesystem metadata |


The closed structs above expand to the following exact payload fields. All durations
are unsigned microseconds unless their names explicitly say milliseconds.

| Payload / fields | Concrete types | Safety / interpretation |
| --- | --- | --- |
| update.kind / event / receipt | UpdateKind / base Event / optional locally minted correlation | Fixed categories; receipt becomes fresh typed export correlation |
| update.bytes / decodeMicroseconds / queueMicroseconds / elapsedMicroseconds | UInt64 each | Sizes and durations only; elapsed may contain waits and must not be summed with synchronous phases |
| update.projection / application | Timing each | Distinct synchronous phase totals for this one update |
| update.projectionObservation / applicationObservation / applicationExpected | Observation / Observation / Bool | Missing is explicit; observed zero duration remains measured with a positive count |
| update.chunkPosition | ChunkPosition | notChunk/untrackedChunk/firstAfterObservedTurnStart/firstObservedChunk/laterChunk; a first observation after capture begins does not claim the actual stream began then |
| Timing.count / totalMicroseconds / maxMicroseconds | Int / UInt64 / UInt64 | Nonnegative counts and numeric duration totals/maxima |
| work.activity / receipt / elapsedMicroseconds / delivery | Activity / optional local correlation / UInt64 / Delivery | No server IDs; missing/late joins remain explicit |
| network.endpoint / phase / sizeObservation | Endpoint / Phase / Observation | Closed enums; an unknown size is not claimed as measured zero |
| network.elapsedMicroseconds / bytes / delayMilliseconds / attempt | UInt64 / UInt64 / UInt64 / UInt32 | Numeric client timing/size/retry data only |
| refresh.reason / phase / delayMilliseconds / elapsedMicroseconds | RefreshReason / Phase / UInt64 / UInt64 | Timer category and numeric timing; no host/route/error |
| stall.startMilliseconds / durationMilliseconds / activity / mainThreadMicroseconds | Private Int64 / Int / Activity / optional UInt64 | Start becomes export-relative UInt64; CPU distinguishes blocking from CPU use without claiming a cause |
| stall.observedTrigger / triggerReceipt | Trigger / optional local correlation | keyboardBegin/firstStreamChunk/workspaceUpdate/unknown describes an observed trigger or active explicit presentation transition; receipt is freshly aliased on export, never a server ID |
| presentation.kind / receipt / elapsedMicroseconds / observation | PresentationKind / optional local correlation / UInt64 / Observation | Begin-to-next-callback or settled-notification timing; missing completion is explicitly interrupted, not fabricated |
| resources.residentBytes / physicalFootprintBytes | UInt64 each | Current app process only; no process identifiers/list |
| resources.userMicroseconds / systemMicroseconds / mainThreadMicroseconds / elapsedMicroseconds | UInt64 each | Sample deltas, not absolute OS uptime |
| resources.cpuObservation / memoryObservation / lowPower / thermal | Observation / Observation / Bool / Int[-1...3] | Unknown states are explicit fixed values |
| frames.callbacks / elapsedMicroseconds / maxGapMicroseconds / expectedIntervalMicroseconds | UInt64 each | Callback scheduling summaries only |
| frames.gapsOver20ms / gapsOver34ms / gapsOver50ms / gapsOver100ms | UInt64 each | Fixed bucket counts, never per-frame identities |
| interaction.kind / count / totalMicroseconds / maxMicroseconds / coalescedInputs / unmeasuredInputs | Interaction / UInt64 each numeric field | No keystrokes, text lengths, scroll offsets or coordinates |
| overflow.coalesced / updates / critical / phaseJoins | UInt64 each | Explicit loss counters; finite storage cannot retain unbounded critical storms |
| overflow.byKind | Exactly12 UInt64 values | Indices fixed by LossKind, never input strings |
| interval.intervalMilliseconds / redraws / events / work / droppedStalls | Int / exactly4 Int / exactly31 Int / exactly3 Timing / Int | Nonnegative fixed metric arrays; field positions are source enums |
| interval.state.streaming / approvalPending / questionPending / scrolledUp / keyboardOpen / lowPower | Bool each | Screen state only |
| interval.state.mountedRows / transcriptItems / transcriptBytes / toolOutputs / toolOutputBytes / largestItemBytes | Int each | Nonnegative counts/UTF-8 sizes only; no item values or identifiers |
| interval.state.thermal / stalls | Int[-1...3] / at most20 Stall values | Fixed state and bounded nested stall records |
| interval.workspace.snapshotCount / snapshotBytes / restRefreshCount | Int each | Optional workspace struct; counts and received sizes only |
| interval.workspace.decode / apply / catalog | Timing each | Aggregate snapshot phases; individual detailed records remain separate |
| build.major / minor / patch / number / configuration | UInt32 each numeric field / Configuration | Numeric bundle version only; no revision/signing/path metadata |
| export header.schema / startMinuteMilliseconds / retainedMilliseconds / missingSegments | UInt16 / Int64 / UInt64 / UInt16 | One minute-rounded start plus relative duration and fixed unavailable-slot mask |
| export record.sequence / millisecondsSinceStart / source / session / chat / screen / agentKind / provider / payload | UInt64 / UInt64 / Source / optional SessionAlias / optional ChatAlias / Screen / AgentKind / Provider / closed Payload | Fresh sequences and typed random aliases; one shared clock and map for both rings |

Frame callbacks are scheduling measurements, NOT proof of pixels reaching the
screen. Input timings are callback→next-display-callback, NOT touch-to-photon.
Network byte counts come from received buffers, never a main-thread re-encode.
Frames and interactions retain count/total/max/buckets in scalar aggregates for
10 seconds (also flushed on chat change, pause, disable or an explicit export).
Actual stalls during scrolling or typing remain independent timestamped entries;
only callback/input latency summaries are aggregated. Resource samples remain
individual at up to 1 Hz; this reduces low-value entries before sacrificing update
detail. Every workspace snapshot, refresh, reconnect and stall remains individual and
timestamped. Coalesce only redraws, frames and interactions. Coalesced buffer kinds
are evicted first, updates/work/resources second, critical last. Resources are not
combined with another sample. Each completed/failed REST read has one individual
start-timestamped duration record; socket connection phases remain individual. Critical overflow is explicitly
counted; bounded storage cannot promise unlimited retention under event storms.

Keyboard will-show is external activity even before any key or stream arrives. A
pending begin measures time to its first display callback even when that observer
was dormant, rather than depending on a previous frame timestamp. The production
keyboard notification modifier is also mounted by the paired benchmark. That
benchmark reports keyboard opening separately from the steady stream/typing/scroll
phase, with both logging modes. Notification userInfo is never inspected.

First-chunk position is tracked only by the bounded opaque chat-label cache.
Observed turn start, first observation mid-capture and continuation are distinct.
Only the visible chat requests a first-stream callback observation; every chat still
retains individual incoming-update timing. Pause, chat change and Clear invalidate
pending observations. Derived callback markers do not create external activity.
Stall context resets at a new busy span, retaining only a still-active explicit
keyboard-opening/first-stream presentation scope. Workspace context also comes from
measured snapshot/catalog scopes. These are timing contexts, never inferred causes.

## Ring, framing, retention and memory

Hard retained detailed-ring limit: 16 MiB, eight 2 MiB segments. Batched raw-deflate
compression and fixed framing run on the serial writer actor. A segment replacement
is at most 2 MiB. No generic archive extraction. Compressed and decoded sizes are
bounded separately: <=512 KiB per chunk in each form, <=256 records per chunk,
<=32 KiB per record, exact schema version, exact fixed metric-array lengths,
<=20 nested stalls, finite/nonnegative numeric domains where applicable. Staging
is <=256 records AND <=512 KiB conservatively accounted encoded-equivalent bytes,
partitioned into main224 slots/448KiB and transport32 slots/64KiB. One drain merges
these under the same total bound and reserves room for a numeric overflow record.
Body counters add only a scalar redraw revision; a run-loop callback observes that
prepared handle revision outside the body. Samples cannot change this revision.
Explicit priority and per-kind loss counts cover every staging rejection. Reject unsupported/corrupt/truncated/oversized frames with fixed
categories; no raw payload/error passthrough. Incomplete final frames are repaired
before append. Complete malformed framing/records fail with a fixed category;
they are never passed through or silently assigned to the current generation.
Stored DLG3 headers are 61 bytes: fixed magic/flags, encoded/decoded lengths, local
first/last ordinals, private wall-time bounds and private generation. Export DGE3
headers are 29 bytes, with no slots for private wall clocks or generation. Streaming
raw-deflate encoding uses zlib level 9 off main. Private record schema 3 stores each
update as a fixed 17-field numeric/enum array, with total-minus-max deltas that
reconstruct the exact phase maxima. Public export keeps named fields. Older private
payload schemas fail closed. Inflation uses at most 512 KiB plus one guard byte and requires exact end-of-stream,
consumed input and decoded length, rejecting bombs, suffixes and truncation.

Rotate at either the byte bound or the 4,096-chunk bound, so a sparse writer never
creates a segment its strict reader would reject. Scan numeric chunk headers at restart; do not inflate the whole ring to discover
order. Stream transform one bounded chunk/record at a time. Overall decoded work
per export <=256 MiB (stop with a fixed explicit limit failure, not partial success).
Bound chat/session alias maps (512/256 entries). Correlation aliases use a fresh
per-export keyed typed transform to avoid a per-update unbounded dictionary.
Publish oldest/newest retained relative times and losses. Measure high-entropy
heavy-stream fixtures with realistic kinds/sizes/timing variation, not repeated
zero records, at 60 updates/s plus the 12 s workspace snapshots and refresh cadence.
Report bytes/update and minutes held by 4 MiB and by the chosen <=16 MiB budget.
Model a full 7,200-second session and report its actual oldest retained timestamp
across rotation, plus the all-written-byte rate and capacity extrapolation. Run the
same high-entropy cadence at both 60 updates/s (heavy) and an explicitly
assumed 10 updates/s (ordinary streaming); neither is a measured phone event rate.
The observed pre-consolidation fixture (three records per update) used 5301.58 B/s:
4 MiB 13.19 min / 16 MiB 52.74 min. This baseline remains part of the evidence. New source
joins projection/application phases only for the SAME locally minted incoming
update, without adding overlapping wall and synchronous timings. Missing phases
remain explicitly unobserved; a phase after drain/drop remains a separate correlated
latePhase record; failed joins are counted. The first consolidation measured 3781.38 B/s: 16 MiB 73.95 min (1.23 hours).
This remains below target. Compact schema 3 plus level-9 encoding then measured 2709.32 B/s: 16 MiB
103.21 min (1.72 hours). Full two-hour fixtures with 10-second low-value aggregation retained the entire
ordinary 10/s session. Across heavy 60/s runs, segment-rotation phase left
93.28–106.62 minutes actually retained; the full-capacity extrapolation was about
107 minutes. Report the rotation range, not only the nearly-full-ring case.
These changes preserve all distinct updates and all measured numeric fields.
Aim >=2 hours; reduce low-value coalesced frequency first. If still below 2 hours,
report the real duration rather than increase beyond 16 MiB or silently drop waves.

No persistent on-phone export. Stream one sanitized compressed temporary artifact
<=32 MiB, shared only after review, delete on share completion/cancellation or Clear.
Use no second same-size export replacement; serialize exports and fail closed if
one is active. Remove orphan temporary export artifacts on restart. Worst phone
footprint: 16 MiB ring +2 MiB segment replacement +32 MiB active reviewed temporary
artifact +base ring (~1 MiB transient) +bounded staging/metadata; no retained32MiB
export plus32MiB replacement. All files/atomic replacements explicitly request
completeUntilFirstUserAuthentication; directories excluded from backups. Simulator
control verifies requested policy when attributes are unavailable; effective device
protection needs separately authorized physical-device evidence.

## Clear, export and extraction atomicity

A single capture-generation fence invalidates BOTH rings' queued batches, callbacks,
active exports, identity maps, prepared handles and UI review state synchronously
before the first await. Clear then serially deletes rings, salt and EVERY app-owned
prepared/export artifact; writer checks generation before committing final output.
Late completion cannot publish/write a pre-Clear export or recreate old data.
Overlapping Clear/export calls serialize or coalesce; review/share uses a leased
artifact released on completion/cancel. Fresh salt/session material is admitted
only after Clear completes. Local receipts also carry an in-memory admission
owner/epoch; queued pre-Clear or pre-background envelopes cannot be relabeled
into a later capture. The immutable receipt reference travels on its exact
in-memory CompanionEvent delivery; no server sequence/session lookup or FIFO guess
joins phases. Untagged history/direct application stays explicitly unmatched.
The numeric ordinal is minted without an initializer accepting a server integer.
These receipt fields are not Codable wire keys or persisted records.
Leaving Diagnostics cancels preparation; every write checks task cancellation and
the shared Clear fence. Share completion is tied to its exact artifact lease. No automatic Framebriar attachment/upload, SDK or report
format change; the user explicitly reviews/shares/attaches through existing controls.

Mac extraction enumerates ONLY fixed base/deep segment basenames (no salt or
index/identity sidecars, no recursive container copying or arbitrary source paths).
Require explicit simulator selection OR explicit separately user-authorized device
mode; no discovery/default-first-device, launch/install/signing/pairing/unlock fallback.
Execute argv directly. Stage in unsynced private temporary storage0700 with files0600;
suppress raw stdout/stderr/command echo/device names/UDIDs/paths. There is no normal
raw-output/keep-staging option. Delete raw/partial staging on success, error, SIGINT
and SIGTERM. Bound Mac raw staging to one<=2MiB fixed source slot and one<=2MiB copy-tool
temporary allowance (<=4MiB combined), plus one<=32MiB sanitized compressed output
and bounded transform memory; no full-ring raw copy or inflate.

Read fixed segments through three bounded passes: scan committed metadata,
transform exactly those prefixes, then validate them immediately before ownership
transfer. Ordinary append suffixes are permitted; rotation, replacement and Clear
fail with changedDuringRead. The authoritative base0 is validated last. No retry
loop prolongs capture indefinitely; the user can initiate a new pull after failure.
Strict typed decode/re-encode every accepted record with the SAME clock/alias rules
as in-app export; never copy raw compressed chunks to the output. Emit only the
sanitized artifact; an app-owned artifact still requires explicit user review before
share/report attachment. Test device argv only with a fake runner; integration uses
a simulator, never the physical phone. Every real pull needs approval through parent.

## Acceptance evidence

Run `python3 scripts/audit-test-artifacts.py` before package validation. It must
report no unowned tests, unloaded fixtures or unset opt-in flags. The process-death
fixture is an executable under `Tools/DiagnosticsStorageProbe`, not a test target.

Normal hosted coverage applies the same 240 incoming updates, 40 typing actions and
24 scroll actions with detailed capture off/on. It requires display callbacks,
identical final transcript/draft results, persisted incoming-update records and a
content/identity-free decoded export. It makes no minimum frame-rate or CPU/p95
claim. Recorder fixtures own both workspace ingress and detailed transport
admission; unrelated process-wide transport callbacks cannot wake a quiet fixture.
The test-only gates are excluded from Release; Release uses the original shared
transport admission type directly.

`testPairedKeyboardOnlyMeasurements` and `testQuietMacPairedMountedMeasurements`
are explicit quiet-Mac opt-ins. The latter retains the original >120 display-gap
samples, >20 typing observations and >10 scroll observations per workload, all
four reversed warm pairs and both fully-off controls. They skip in ordinary CI.
Prepare a separate prebuilt XCTest configuration with
`python3 scripts/prepare-deep-performance-measurements.py "$ORIGINAL_XCTESTRUN" "$OPTED_XCTESTRUN"`.
This sets `CLUBHOUSE_DEEP_PERFORMANCE_MEASUREMENTS=1` in the actual hosted-test
environments, preserves the original configuration and rebases its test-root paths.
The artifact audit checks hosted opt-in flags as well as UI flags; its fixture test
rejects an unregistered hosted flag.

Run only the two opt-in methods from the prepared configuration inside one admitted
quiet simulator session, using `test-without-building -xctestrun` rather than a
project invocation that may compile/link. Retain the source head and SHA256/size
of the original/prepared configuration, app executable/debug dylib and test binary.
Require five quiet baseline samples (load1 <8, load5 <12, idle >=80%, no compiler,
other xcodebuild or package owner) and monitor the entire invocation for compiler,
other-owner or package activity. Reject contaminated measurements; do not count a
successful XCTest result alone as performance evidence. Use the required serial
Xcode/package-resolution flags and explicit iOS Simulator destination. This helper
only prepares configuration; it does not run a build, test, simulator or device.

Privacy fixture strings absent from storage schema/exports; strict enum/schema/array
validation; shared aliases and correlation joins within one export, separation across
exports, no uptime/persisted ordinals; Clear/export/task/handle races; all artifact
cleanup paths; corruption/decompression bombs/truncation; count/byte/decoded-work
bounds; rotation/restart/order/retention; backup/requested protection; idle/background
pause; forced stalls with honest activity; exact UI export/lease/cancel path; safe
script allowlist/argv/generation/cleanup/error tests; simulator extraction round trip;
an isolated helper peak-resident-memory observation on a full-size ring (numeric
control reply only, never an exported identity); paired mounted-chat CPU/frame/input
measurements; required full package/hosted/Release/
deinit checks and independent privacy/security review of the exact final head.

## Clear durability and ownership clarification (second design delta)

The authoritative durable generation lives in the fixed base segment0 header,
not an identity sidecar and not a process counter. Ordinary restarts preserve it.
Every stored batch identifies that generation. Before deleting any salt/data,
Clear atomically replaces segment0 with a new random-generation empty header,
synchronizes that file and its containing directory, then removes old salt,
remaining base/deep segments and app-owned export artifacts. This header commit is
Clear's durable linearization point. Restart/export rejects any batch whose stored
generation differs from the authoritative header, even if a crash prevented cleanup.
If the header is missing/corrupt, fail closed and establish a new generation before
capture; never adopt orphaned segments. Legacy #1271 base JSONL records lack this
proof and are discarded during first adoption, with old salt and pending artifacts;
no old record is silently relabeled as the new generation. Tests interrupt after
every commit/cleanup phase, reopen, and attempt both local export and Mac pull.

Mac stability means identical committed framing/prefixes from the first pass;
append-only suffixes are allowed, rotation/replacement/generation changes are not.
Do not keep two full raw snapshots. Use one <=2MiB raw staging slot: pass1 records
bounded prefix hashes/lengths, time bounds and generation then deletes each raw
file; pass2 copies one file at a time, validates that prefix, strictly transforms
only it, and deletes it; pass3 validates all committed prefixes and the authoritative
generation immediately before publication. Tool temporary files must stay in the
same bounded staging slot; reject a runner that produces unbounded extra files.
Raw staging peak is <=2MiB plus one<=2MiB copy-tool temporary allowance, not two
17MiB snapshots. The exact tool's temporary behavior is included in footprint proof.
No app-generated index or identity sidecar is fetched. A segment unavailable in pass1 is omitted and identified by the fixed header mask;
it must remain unavailable through later passes. Missing/changed saved prefixes
cause a fixed changedDuringRead failure with no output.

Mac ownership transfers when the final stable-prefix/generation validation succeeds;
atomic exclusive hard-link publication follows immediately on the same local
filesystem. Cross-filesystem output destinations fail closed rather than creating
an unbudgeted second output copy. Clear detected before that point revokes
pending output, including a Clear during transformation or just before validation.
Clear cannot revoke an already authorized, committed off-device snapshot, nor data
already handed to an OS share extension after the explicit Share action. State this
limit; do not promise universal revocation after ownership transfer. The application
continues to invalidate and delete all artifacts it still owns on Clear/cancel.

Chat/session alias limits fail explicitly with tooManyLabels. Never evict/reassign
an alias mid-export. Keyed, domain-separated correlation mapping is independent of
cache eviction. Final source/tests must prove these contracts; the design statement
alone is not acceptance.

The authoritative header also stores a fixed ready/clearing phase. Clear commits
clearing before cleanup and commits ready only after both rings, old salt and
app-owned artifacts are removed. A restart observing clearing cannot load/adopt
that old salt or export records; it resumes cleanup under the already committed
generation before becoming ready. This covers the crash immediately after header
commit but before salt deletion. Missing/corrupt legacy authority similarly enters
a tombstoned cleanup instead of adopting old identity material.

## Strict export and copy validation

Before every Mac copy, the single private raw slot must be empty. Both the owned
fixed destination and its `.partial` sibling are removed on every success, absence
and error path; a leftover slot is rejected before another copy tool starts. This
keeps the two-file staging peak within 4 MiB rather than detecting it only after a
later copy has already exceeded the bound.

Existing malformed, oversized or unsupported base headers fail with fixed errors;
ready-authority exports reject mixed generations. Base and combined app exports
carry honest missing-slot bits for permitted absent segments, matching the helper.
An unreadable existing app segment fails closed rather than claiming a complete
snapshot. All base/workspace counts are nonnegative and all Timing maxima must not
exceed totals; the same validation covers base files and nested detailed intervals.
Target/catalog resolution is lazy and follows enabled/current-receipt admission,
so disabled capture does not add a per-message agent-array lookup.

Keyboard decision: the additional quiet four-pair run and a bounded separate
recorder-ablation experiment are complete. The cold first opening is retained as a
control, never used to claim that logging improves latency. Four warm experimental
rounds did not isolate a consistent p95 cause. Disabling stall CPU reads reduced
full-mode CPU in all four matched rounds (2.20–5.39%, mean 3.30%, about 5.10 ms per
opening in that instrumented Debug experiment), while its p95 effect was mixed.
No optimization from that experiment is included. Ship off by default with one
Settings switch. The ordinary keyboard harness now reports separate cold and first
base/detailed preparation controls before its four alternating warm pairs; all
rows remain available. Preserve every individual keyboard-context stall.

The base export API captures the shared Clear token at call time by default;
independent fixture logs supply independent revocable fences, avoiding unrelated
parallel-suite Clear races. Hosted/job deadlines use the approved #1293 values of
24/36 minutes, preserving the reserve and no-retry policy.
