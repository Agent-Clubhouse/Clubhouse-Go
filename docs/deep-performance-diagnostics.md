# Deep local performance diagnostics: review specification

Second PR stacked on #1271 (issue #1276). The base PR stays independently shippable.
This specification incorporates the complete P1/P2 design review and the parent's
subsequent decisions. It supersedes the earlier 4 MiB / default-off / JSONL-only /
export-first pull draft. Implementation is not yet accepted.

## Default, activation and overhead

Default-on is permitted only after paired actual mounted-chat streaming, scroll
and typing runs show BOTH p95 display-callback gap and main-thread CPU within 2%
of off, or within measured repeated-run noise, AND no added callback gap >50 ms.
Publish both modes' CPU, callback distributions, >50 ms gaps, throughput and input
latency, with repeated/interleaved order. A counter microbenchmark cannot decide.
Until that evidence exists, implementation stays off behind one Diagnostics switch.
Existing explicit preferences always override a shipped default.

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
| lifecycle | Fixed enum | foreground/background/captureStarted/captureStopped only |
| activity | Fixed enum | snapshotDecode/snapshotApply/eventApply/wireProjection/transcriptProjection/catalogRebuild/layout/refresh/networkReceive/scroll/input/unknown; unknown without measured scope evidence |
| update | Closed struct | Fixed outer/event kind, known received frame bytes, decode/queue/elapsed microseconds, locally minted correlation token; global snapshot has no chat label |
| work | Closed struct | Fixed synchronous processing activity, elapsed microseconds, locally minted optional correlation token; suspended waits excluded from synchronous scopes |
| network | Closed struct | Fixed endpoint and phase; elapsed microseconds, byte count, attempt count and delay; no endpoint strings, addresses, headers or errors |
| refresh | Closed struct | Fixed reason (snapshot/safety/fullCatalog/dirtyProject/helperPermission/history/wakePermission/reconnect/other), phase, delay and elapsed; routine completion does not claim HTTP success |
| stall | Closed struct | Relative start, duration, fixed screen/activity; unknown honestly; individual record |
| interval | Closed base metric projection | Bounded arrays: per-view redraws, fixed-event counts, count/total/max work; streaming/pending/scroll/keyboard/mountedRows/lowPower/thermal flags, transcript/tool counts and UTF-8 sizes only; nested stalls transformed onto same relative clock |
| resources | Closed struct | Process resident/physical footprint bytes; CPU user/system/main deltas and sample duration; low-power and fixed thermal state; no process list, identifiers or machine model |
| frames | Closed struct | Duration, callback count, expected interval, maximum gap, >20/34/50/100ms buckets; coalesced, not per-frame records |
| interaction | Closed struct | typing/scroll enum; input callback→next display callback count/total/max microseconds and coalesced count; no text, keystrokes, selections, lengths, positions, offsets, row IDs or coordinates |
| overflow | Closed numeric struct | Counts lost by coalesced/update/critical priority, bounded pending bytes/count, export truncation/fixed failure category where relevant; no raw errors |
| export header | Fixed version, minute-rounded start time, numeric retained duration/count/loss metadata | No salt, persisted labels/ordinals/uptime or local filesystem metadata |

Frame callbacks are scheduling measurements, NOT proof of pixels reaching the
screen. Input timings are callback→next-display-callback, NOT touch-to-photon.
Network byte counts come from received buffers, never a main-thread re-encode.
Every workspace snapshot, refresh, reconnect and stall remains individual and
timestamped. Coalesce only redraws, frames and interactions. Coalesced buffer kinds
are evicted first, updates second, critical last. Critical overflow is explicitly
counted; bounded storage cannot promise unlimited retention under event storms.

## Ring, framing, retention and memory

Hard retained detailed-ring limit: 16 MiB, eight 2 MiB segments. Batched raw-deflate
compression and fixed framing run on the serial writer actor. A segment replacement
is at most 2 MiB. No generic archive extraction. Compressed and decoded sizes are
bounded separately: <=512 KiB per chunk in each form, <=256 records per chunk,
<=32 KiB per record, exact schema version, exact fixed metric-array lengths,
<=20 nested stalls, finite/nonnegative numeric domains where applicable. Staging
is <=256 records AND <=512 KiB encoded-equivalent bytes, with explicit priority
loss counts. Reject unsupported/corrupt/truncated/oversized frames with fixed
categories; no raw payload/error passthrough. Incomplete final frames are repaired
before append; full malformed records are discarded and counted.

Scan numeric chunk headers at restart; do not inflate the whole ring to discover
order. Stream transform one bounded chunk/record at a time. Overall decoded work
per export <=256 MiB (stop with a fixed explicit limit failure, not partial success).
Bound chat/session alias maps (512/256 entries). Correlation aliases use a fresh
per-export keyed typed transform to avoid a per-update unbounded dictionary.
Publish oldest/newest retained relative times and losses. Measure high-entropy
heavy-stream fixtures with realistic kinds/sizes/timing variation, not repeated
zero records, at 60 updates/s plus the 12 s workspace snapshots and refresh cadence.
Report bytes/update and minutes held by 4 MiB and by the chosen <=16 MiB budget.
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
only after Clear completes. No automatic Framebriar attachment/upload, SDK or report
format change; the user explicitly reviews/shares/attaches through existing controls.

Mac extraction enumerates ONLY fixed base/deep segment basenames (no salt or
index/identity sidecars, no recursive container copying or arbitrary source paths).
Require explicit simulator selection OR explicit separately user-authorized device
mode; no discovery/default-first-device, launch/install/signing/pairing/unlock fallback.
Execute argv directly. Stage in unsynced private temporary storage0700 with files0600;
suppress raw stdout/stderr/command echo/device names/UDIDs/paths. There is no normal
raw-output/keep-staging option. Delete raw/partial staging on success, error, SIGINT
and SIGTERM. Bound Mac raw staging to the fixed source rings (~17 MiB), plus one
<=32 MiB sanitized compressed output and bounded transform memory; no full inflate.

Read the fixed segments twice and require an identical committed snapshot and a
single capture generation before transforming. This detects concurrent rotation,
append or Clear; retry a bounded number of times then fail with a fixed category.
Strict typed decode/re-encode every accepted record with the SAME clock/alias rules
as in-app export; never copy raw compressed chunks to the output. Emit only the
sanitized artifact; an app-owned artifact still requires explicit user review before
share/report attachment. Test device argv only with a fake runner; integration uses
a simulator, never the physical phone. Every real pull needs approval through parent.

## Acceptance evidence

Privacy fixture strings absent from storage schema/exports; strict enum/schema/array
validation; shared aliases and correlation joins within one export, separation across
exports, no uptime/persisted ordinals; Clear/export/task/handle races; all artifact
cleanup paths; corruption/decompression bombs/truncation; count/byte/decoded-work
bounds; rotation/restart/order/retention; backup/requested protection; idle/background
pause; forced stalls with honest activity; exact UI export/lease/cancel path; safe
script allowlist/argv/generation/cleanup/error tests; simulator extraction round trip;
paired mounted-chat CPU/frame/input measurements; required full package/hosted/Release/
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
Raw staging peak is <=2MiB plus one bounded copy-tool temporary allowance, not two
17MiB snapshots. The exact tool's temporary behavior is included in footprint proof.
No app-generated index or identity sidecar is fetched. Missing/changed prefixes
cause bounded retry or a fixed changedDuringRead failure with no output.

Mac ownership transfers when the final stable-prefix/generation validation succeeds;
atomic publication follows immediately. Clear detected before that point revokes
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
