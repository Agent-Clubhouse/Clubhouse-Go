# Agent chat variance investigation

Refs #1239, #1241, #1248, #1252, #1261, #1263, #1264, #1106.

Status: metadata survey complete; controlled Release measurements pending shared-lane admission. No product changes.

## Scope and privacy

The reported laggy conversation is A. B and C are unverified comparison conversations, not user-confirmed smooth controls. D is the Dispatcher conversation. All survey data below are counts; synthetic fixtures contain no real conversation content, identities, or referenced files.

The phone and running desktop app were not accessed. Persisted transcript and telemetry files were read without changing them. The desktop source was checked with `git show origin/main` at `e42580a6e248608c21f8b098d289b9417744896c`; the older checked-out source must not be treated as current behavior.

## Metadata survey

These are the latest 550 semantic items from each local transcript. The fold approximates Go's projection; these are not mounted SwiftUI row counts. Tool groups, routed messages, subagent changes, and Dispatcher cleanup can change exact UI row counts. A was active, so its numbers changed during the survey.

| Metric | Laggy A | Comparison B, unverified | Comparison C, unverified | Dispatcher D |
| --- | ---: | ---: | ---: | ---: |
| Provider | Codex | Claude | Codex | Claude |
| Agent type | Durable orchestrator | Durable orchestrator | Durable orchestrator | Dispatcher |
| Raw session events | 48,492 | 48,272 | 31,327 | 124,182 |
| Window tool / message / other items | 392 / 148 / 10 | 197 / 278 / 75 | 367 / 162 / 21 | 0 / 543 / 7 |
| Tool output bytes, total | 636,800 | 194,722 | 605,894 | 0 |
| Tool output bytes, p50 / p95 / max | 373 / 5,552 / 54,042 | 265 / 2,701 / 41,333 | 134 / 9,708 / 41,009 | 0 |
| Diff blocks | 0 | 1 | 6 | 0 |
| Tools mentioning HTML | 31 | 9 | 16 | 0 |
| Approximate file references | 1,354 | 594 | 1,714 | 36 |
| Code fence markers / table lines | 14 / 25 | 0 / 31 | 26 / 143 | 0 / 0 |
| Image blocks / Markdown image markers | 1 / 25 | 0 / 0 | 6 / 2 | 4 / 0 |
| Largest message, bytes | 7,825 | 11,203 | 7,944 | 5,478 |
| Largest item, bytes | 54,042 | 41,333 | 41,009 | 5,478 |
| Longest line, characters | 1,747 | 1,260 | 2,000 | 894 |
| Maximum list indentation, spaces / quote depth | 3 / 0 | 2 / 0 | 9 / 0 | 2 / 0 |
| Pending approvals / questions | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 |

A 20.010-second passive append sample measured A receiving 16 events and 40,723 JSONL bytes: tool calls 0.10/s, tool updates 0.50/s, usage 0.20/s. B/C/D appended no events during that sample. These are persisted events, not measured phone frames. Runtime helper counts, actual foreground previews, and authoritative idle/working state were not observed.

In each conversation's latest historical 20-second text-streaming interval:

| Metric | A | B | C | D |
| --- | ---: | ---: | ---: | ---: |
| Assistant text deltas/s | 2.85 | 5.50 | 2.70 | 1.95 |
| Delta bytes, p50 / p95 / max | 5 / 11 / 14 | 15 / 26 / 33 | 4 / 10 / 11 | 16 / 30 / 31 |
| Persisted event JSON bytes, whole interval | 35,253 | 36,065 | 27,361 | 19,480 |

The intervals occurred at different times and are not a synchronized experiment. Session-wide accounting events are much more common for the two Codex conversations than B, which motivates an independent usage-event test.

## Persisted transport telemetry

A roughly ten-minute set of completed host telemetry buckets contained:

| Broadcast type | Count | Serialized bytes |
| --- | ---: | ---: |
| Chat event | 4,339 | 8,561,976 |
| Hook event | 728 | 672,680 |
| Agent status | 68 | 16,183 |
| Snapshot | 50 | 85,845,217 |

The first bucket began about 605 seconds before the read, so derived rates are approximate. Successful snapshot send counters include 52 sends, covering connect and refresh forms. REST spans numbered 567; 467 matched agent routes and 140 matched chat-containing routes. These categories overlap. Counts are host-wide, not phone-specific or attributable to A.

The snapshot byte distinction matters. Recent individual diagnostic frames were about 1.91 MB for refresh and 233 KB for connect. A later roughly fifteen-minute aggregate contained 99,287,271 refresh bytes, of which 85,857,174 (86.5%) were inline icon bytes. Connect frames totaled 478,814 bytes with zero icon bytes. This does not establish that Go received the large inline form. Both Go revisions under test consume icon references, and current desktop source negotiates snapshot format per client.

## Current source findings

The desktop filters the Dispatcher's tool calls/updates, thoughts, plan documents and subagent work before sending chat events. Ordinary agent chats retain that work. Current source also converts queue-state compatibility events and captures per-client read authority for chat output. An earlier claim based on the stale checkout that every chat event reaches every socket is superseded: recipients are authorized per client. No selected-conversation rate throttle was found.

Full refresh triggers include durable configuration changes, quick-agent lifecycle, provider recovery, project state/links/metadata, permission queue and grant changes, helper start/dispose requests, Dispatcher changes, app-update state transitions, and actions changes. Status or hook traffic during a snapshot build can cause a follow-up. Chat output, PTY output, and omitted-output markers are excluded from that race check. A working orchestrator with helpers can create more lifecycle/request/configuration changes; a text chunk alone is not a refresh trigger.

The snapshot build is serialized. A raced build schedules a follow-up after 250 ms; explicit refreshes cancel an already scheduled follow-up. Failed builds use bounded backoff. This is a conditional refresh mechanism, not proof of a self-sustaining loop.

Go's activity line uses a 1-second timeline while working, otherwise 60 seconds. The open-chat performance task wakes every 250 ms. HTML thumbnail admission/render loops have cancellation and finite deadlines. File-stat workers use generation-keyed caches and bounded admission rather than retrying failed reads forever. Approval layout has hysteresis. None of these code reads establishes a persistent idle loop. Prior hosted logs contain scroll-geometry multiple-updates-per-frame warnings; those warnings do not establish an idle production loop.

## Controlled measurement plan

Reuse the existing Release performance harness and 550-item fixture, changing only synthetic data and instrumentation in exported source copies. Run exact revisions `3c3414e8f` and `763a676ab` with one owned simulator, through the shared UI lane, under the required load limit and Xcode flags.

The priority matrix compares a 550-item tool-heavy Codex chat, a 550-item Dispatcher chat, and the project agent list. Each gets 60 seconds quiet and 60 seconds with serialized snapshots on two hosts, staggered every six seconds (12 seconds per host). Test approximately 233 KB and 1.7 MB frames separately. Synthetic legacy icon fields provide the byte-size control; they are not real image data. Initial and refresh snapshots use the same payload.

Frames enter a fake `AnnexIO` socket and then use production `AnnexTransport` connection, receive, JSON decoder, replay cursor, `CompanionLiveService` snapshot/catalog application, `CompanionStore` host replacement, and SwiftUI rendering. REST responses also pass through production transport decoding. The fake IO never opens network connections and uses only in-memory synthetic credentials.

Record main-thread CPU, p95/max display-link gap, hitch time, body/task counts, REST read counts, and separate decoder/catalog/snapshot/store timings with thread identity. The interval from store completion to the next display-link callback is an upper bound including other work, not an isolated GPU render duration. The tool screen also measures A-like own churn (tool updates 0.5/s, usage/context 0.2/s), streaming, and typing during streaming using the shared harness probes.

## Interpretation before experiments

A has almost the same raw event count as B; D has more than twice A's raw events but much lighter displayed content. A's largest message is smaller than B's and comparable to C's. C has similar total tool output, longer lines and more complex markup. These observations do not establish a history-length cause or show that reducing the message window is the right fix. Keep #1263/#1266 deferred until controlled evidence supports its tradeoff.

Ranked candidates remain content-dependent redraw amplified by catalog/host replacement, selected tool/accounting churn, and file-reference/preview work. Permission routing is a conditional amplifier; A had no pending decision in the observed sample. No candidate is confirmed yet.
