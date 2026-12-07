# Streamed Markdown work budget

The visible transcript renders source-stamped snapshots off MainActor. A snapshot is
an exact parse of the UTF-8 source and streaming flag it carries. While a newer source
is pending, the transcript keeps the previous exact prefix and its Responding indicator.
The final non-streaming snapshot also passes through the queue; it is never skipped.
Archives and explicit synchronous parser callers keep the existing exact API.

One timeline session has one parser worker and one shared token bucket: 64 KiB initial
credit, 1 MiB of actual parser-input bytes per second, and at least 50 ms between jobs.
These are initial work/latency limits, not a device frame-rate claim. Both cmark entry
points, including bare-URL expansion, charge the actual input they receive. A synchronous
cmark invocation cannot be interrupted, so a job may overdraw the bucket. The next job
waits out that debt. For any elapsed interval from session creation:

    total parsed bytes <= 64 KiB + 1 MiB/s * elapsed + largest single job

The bucket and minimum interval are shared across visible messages. Pending inputs are
latest-only per message. A locked mailbox also coalesces submissions while the actor is
inside cmark, so executor backlog cannot retain one source per transport event. Delayed
work is cancellable; closing the transcript cancels its sleep and retires queued values.
A parse already executing may finish, but its result is checked against replacement or
removal before publication. No callback, view, Store or UIKit object crosses the worker.

The producer records an append witness at the actual text mutation: generation,
revision, byte count and whether CR has occurred. Each delta scans only its new bytes.
The witness survives copied snapshots and skipped revisions. Any direct text replacement
starts a new generation, including canonically equivalent Strings with different UTF-8.
Only witnessed appends bypass prefix validation; synchronous callers still validate bytes.
Suffix extraction uses contiguous UTF-8 storage to avoid walking the settled prefix.
If a foreign-storage String needs a prefix copy, those bytes debit the bucket too.
Fallback scans/parses happen only inside admitted jobs, under the same work budget.

Regression streams include open code, an unbounded list, an unbounded paragraph,
reference definitions and CRLF. Frozen-clock tests bound cumulative input, compare every
published intermediate snapshot byte-for-byte with a fresh full parse, and require the
latest final source. Advancing the clock proves delayed progress after input stops.
These counters describe parser/scan work. Physical-device Release streaming and scrolling
measurements remain pending under #828/#528; no device install or fps result is implied.

The wire projector advances that witness on the existing message for each
`agent_message_chunk`; LiveService's value upsert preserves it through the Store.
Authoritative `agent_message` replacements still start a new generation and keep
the established timestamp/subagent fallback rules.

A non-observable, value-only intent ledger reserves a live row synchronously during
visible row preparation, before SwiftUI starts the worker task. A following final
upsert remains deferred even with no worker acknowledgment. The same frame emits
the immutable input submitted to the worker, so startup cannot depend on a receipt
that has not arrived. The exact final receipt clears Responding. Reservations and
source values are pruned with the visible frame and reset on target/session changes.

Worker receipts are tagged with their target/session scope at publication. Frame
preparation consumes them only when that scope matches the intent ledger. Changing
the session therefore fences both old requested IDs and old snapshots synchronously,
even if the new worker has no requests and never publishes an initial empty value.
An old binding or a late old-session receipt cannot keep a cold final row pending.
