# Native network and memory observations

The allowed claim is **no sampled socket egress**. Empty socket tables are not numeric zero, and quiet traps are not proof of universal DNS or OS transport denial.

The strongest available unprivileged method combines native controlled TCP/HTTP/WebSocket/UDP endpoints and positive controls with built-in `nettop` per-process TCP/UDP summaries on the owned simulator's WebContent **and Networking broker**. Process ancestry is selected from that simulator's app service. The observer records native process RSS and bounded socket-counter samples; it does not ask the page to report its own isolation. Page markers verify rendering only.

Unprivileged packet capture was denied and passwordless elevation was unavailable. No tools were installed, no privilege was acquired, and no system settings were changed. A separate native UDP counter control sent and observed 114,800 bytes. A test-target-only fixed benign loopback script calibrated WebKit's Networking broker with 24 observed HTTP requests; no untrusted page was loaded without the production policy.

Earlier actual Release head `c648e766b821b0ab429fd107a93da48650555641`:

| Window | Native sampled observation |
| --- | --- |
| Production denial, separate fresh boot | 208 header-only rows, no numeric process row and no reported socket. This is **not** a numeric byte total of zero. |
| Separate positive-control boot | 256 header rows plus 26 numeric rows, 14 nonzero rows; Networking broker maximum observed outgoing counter 6,940 bytes. |
| Memory/budget window | WebContent host RSS peak 526.265625 MiB; app 372.984375 MiB. The visible bounded allocator remained responsive and was manually retired. |

Sampling may miss short-lived flows or processes. System-resolver DNS may be delegated outside the owned-process filter, and other OS transports may not be observable. Counter output is buffered in short finite groups, so receipt time is not an exact packet timestamp. The final-head PR proof must repeat the native windows and calibration and report these limits plainly.

The separate browser-cleanup observer uses `lsof` on the owned app PID and a native loopback TCP positive control, then requires connection refusal and zero owned snapshot files while that same app is still alive. At Release head `896d4739d`, all three sessions (Close, swipe, reopen/Close) met those requirements, with no observer error. This establishes owned server/copy cleanup, not guest network isolation.
