# Local performance log

Release and Debug record bounded, content-free performance diagnostics on the phone.
Settings → Connection diagnostics → Review local performance log freezes a local
export in the existing review/share sheet. Clear captured diagnostics clears this
ring as well as the existing traces. No network sink, enrollment coupling, automatic
upload, Framebriar attachment, or SDK/report-format change is involved.

The actor stores four 200 KiB JSONL segments plus a 32-byte random salt under
Application Support/LocalPerformance, excluded from backups. Retained data is at
most 800 KiB + 32 bytes; an atomic replacement temporarily adds at most 200 KiB.
The salt stays on the phone across launches and is never exported. Clear deletes it
on disk and resets the in-memory salt and prepared counters. Salt and segment files,
including atomic replacements, use completeUntilFirstUserAuthentication protection.
Chat keys are the first 128 bits of HMAC-SHA256 over length-prefixed host, project and agent
identifiers with that salt. Every export replaces those keys with fresh random aliases, stable
within that export only. Raw identifiers are used only as in-memory dictionary
keys and HMAC inputs. Unknown kinds/providers become fixed `unknown` values.

Each activity-armed interval is nominally 10 seconds (5-second scheduling tolerance),
with a final partial interval on inactivity. Sampling runs only while a chat is
visible and active. With no counted activity, collection does not read or scan that
chat, encode it, or write an interval. Continuing loops in a quiet chat produce
nonzero counters and are therefore retained.
Counters measure SwiftUI body evaluations, not rendered display frames. Mounted-row
counts use transcript-entry appear/disappear, including retained lazy entries.
Sizes count message text, tool-output text and notices in UTF-8; non-text/card
metadata and images are not included. Pending flags and counts include all loaded
items. Arrays have stable index vocabularies listed below.

| Field | Recorded value |
| --- | --- |
| schema, unixMilliseconds, intervalMilliseconds | Version, interval end epoch time, elapsed monotonic time |
| screen | Fixed visible-screen category; unadopted surfaces are `other` |
| chat | Two numeric halves of a fresh per-export random alias, absent for app-wide records |
| agentKind | unknown, durable, quick, dispatcher |
| provider | unknown, codex, claude, copilot, gemini, antigravity |
| redraws | Counts in order: chat, transcript, footer, card |
| events | Counts in order: other, sessionStarted, userMessage, assistantMessage, textDelta, streamFinished, toolStart, toolOutput, toolEnd, approval, question, usage, status, queue, history, sessionInfo, sessionState, turnStarted, turnEnded, sessionEnded, queueRemoved, permissionResolved, questionResolved, plan, planDocument, subagent, notice, error, modelChanged, modeChanged, commandsAvailable |
| work | Timings in order: eventApplication, transcriptProjection, wireProjection; each has count, totalMicroseconds, maxMicroseconds |
| state | streaming, approvalPending, questionPending, scrolledUp, keyboardOpen, mountedRows, lowPower, thermal, transcriptItems, transcriptBytes, toolOutputs, toolOutputBytes, largestItemBytes |
| stalls | Start epoch milliseconds, duration milliseconds, fixed screen and activity; at most 20 per chat/app interval, then droppedStalls counts overflow |
| stalls.activity | snapshotApply, eventApply, transcriptProjection, layout, unknown |
| workspace | App-wide snapshotCount, snapshotBytes, decode/apply/catalog timings (count/total/max microseconds), restRefreshCount |

Snapshot count/bytes/decode timing are recorded at transport decoding. Snapshot
application sums synchronous segments on either side of the icon-loading await,
excluding suspended/network time. Catalog timing covers synchronous applyCatalog;
REST refresh count is an attempted full projects/agents pass, not every HTTP request.
There are no host identifiers in these app-wide counters. App-wide work timings
also include Store host-report/event application, so a slow host report is attributed
to eventApply even when no individual chat is named.

The observer measures recovered main-run-loop busy spans over 100 ms, starting
with the current partial turn at activation and covering timer/source polling turns
that do not send an afterWaiting callback. It
adds no timer/display link and is removed while inactive/backgrounded. A scoped
synchronous operation of at least 100 ms can label a stall; otherwise attribution
is `unknown`. Layout is reserved and never guessed from body evaluations. A hang
that never returns cannot be recorded by this recovery-based observer. Interval
sampling uses one cancellable, coalesced one-shot armed from the run-loop observer
after counted activity, never from a body bump. After capture it goes dormant until
activity resumes. There is no repeating idle poll, background execution lease, or
interval timer with no chat open. Prepared counter handles enter the
view environment at chat opening. Body hooks only increment their uniquely owned
preallocated numeric buffer; no identity hashing or counter allocation occurs there.
Newline termination commits each record. Before appending, an incomplete tail is
truncated; export includes only terminated, decodable records. Clear also advances
a writer epoch and invalidates frozen batches, preventing delayed pre-Clear writes.
All encoding, directory/salt operations, rotation, export reads and deletion run on
the writer actor. Numeric snapshot ingress uses a lock with no file work inside it.

Validation includes distinctive content/identity fixtures against encoded records,
salt stability/separation, rotation/clear/backup exclusion, paused background
collection, recovered-run-loop stalls and logging-on/off streaming CPU samples.
CPU budget samples report the incremental main-thread milliseconds per second at
60 incoming events per second; device performance remains outside simulator proof.

File-protection validation compares the logger against a plain Foundation control
using the same requested protection class. The iOS simulator may report nil for
both, so the hosted test still asserts the exact immutable policy passed to all
production writes and attribute requests, plus salt/rotation/replacement execution.
Effective on-disk protection attributes require verification on a real device; that
check is not claimed from simulator results and the phone remains off limits.
