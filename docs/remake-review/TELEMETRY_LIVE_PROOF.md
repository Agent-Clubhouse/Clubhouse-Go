# Telemetry acceptance after Phase 1.1

Product source: main b7461ecc8 (#962), unchanged in this proof branch.
Desktop: d7bf5e6e6, beta.12, built in an owned checkout. The existing live E2E
harness used a disposable profile, loopback-only ephemeral Annex, one-use fixture
pairing, a fake Claude CLI and disabled paths for every other provider.

A loopback HTTPS collector ran inside the disposable Electron process. The app
trusted its temporary certificate only in its owned iOS 26.5 simulator. The UI
enabled This session capture, configured the collector and explicitly confirmed
export, opened the fake agent, sent hello and exercised reconnect.

Result: test9gTelemetryArrivesAtTheFixtureDesktopCollector passed, 1 test,
0 failures, 113.459 seconds. Three OTLP batches received 192 unique spans:

| Operation | Count |
| --- | ---: |
| http | 40 |
| websocket | 2 |
| uiAction | 2 |
| httpTiming | 41 |
| response | 38 |
| tls | 15 |
| capabilities | 13 |
| history | 8 |
| agentSettings | 7 |
| agents | 7 |
| projects | 6 |
| resolve | 3 |
| discovery, handshake, identity, navigation, reconnect, replay, send, start, stream, wake | 1 each |

Correlation was checked against requests received by the desktop, not an app-side
snapshot: 39 HTTP requests and one websocket upgrade had exactly the same trace
and span IDs in the received OTLP export. The first seven HTTP requests and first
websocket upgrade were absent from export: these are the initial pre-consent
requests. Every subsequent observed request had a matching exported span.

153 spans had parent IDs. 114 parents were present in the same received trace.
The other 39 references (38 response spans, one stream) name parents outside
this phone export; they are not claimed as complete local trees. Verified local
chains include history → history → http and reconnect → websocket. UI-action
spans are standalone typed intent records; no causal transport ancestry is claimed.

None of the three requested operation types was missing. This proves local HTTPS
ingestion through the real capture/pump/exporter, not ingestion by an external
production backend. No user device/profile/collector or personal content was used.
The initial attempt failed before pairing because the test collector used require
in Electron's evaluation context; the harness-only fix uses process.getBuiltinModule.

No additional pre-#962 live run was made: it would require another Mac build and
simulator run. The pre-removal SDK and native implementation had already passed
the identical canonical-JSON golden test before #962 merged.

The fixture stopped, its profile and simulator were removed, and the proof's
DerivedData and temporary certificate were removed after extracting evidence.
Raw closed receive evidence and the XCTest attachment remain private.
Phase 1.2 was not started; see PHASE1_2_HANDOFF.md.
