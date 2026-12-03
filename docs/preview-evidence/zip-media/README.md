# ZIP and media preview evidence

Synthetic sample desktop: Studio Mac / River. Owned iPhone 17 Pro simulator, iOS 26.5 (23F73). No photos or media were seeded: audio is a generated one-second WAV; video is two generated 64 × 64 frames. ZIP listings come from the published synthetic desktop fixture.

Before: `651d34cae2ff6bdf2b0ad0f4c43c9a9791880174`, source-format baseline `87a0f004b` with only the identical sample inputs and capture test overlaid. ZIP/media viewer code is unchanged. After: exact head `079796efcaacfd11860f74ea1ff2bcafe765cc50`, rebased onto main `f57369561`.

Validation: **30/30 package tests in 5 suites; 3/3 focused UI cases; 1/1 baseline capture test; 20/20 deinit-tool tests and PASS against the rebuilt Debug dylib**. [Machine-readable proof](proof.json).

| Sample | Before | After |
| --- | --- | --- |
| ZIP | [Unsupported](before-sample-zip.png) | [Nested listing](after-sample-zip.png) |
| Traversal / absolute / drive names | [Unsupported](before-paths-zip.png) | [Literal, non-openable names](after-paths-zip.png) |
| 1,001-entry archive | [Unsupported](before-limited-zip.png) | [Explicit partial listing](after-limited-zip.png) |
| Audio | [Existing AVKit](before-wav.png) | [Validated complete bytes](after-wav.png) |
| Video | [Existing AVKit](before-mp4.png) | [Validated complete bytes](after-mp4.png) |

Additional captures: [size sort](after-sample-zip-size.png), [path names sorted by size](after-paths-zip-size.png), [partial listing sorted by size](after-limited-zip-size.png), [partial audio refusal](after-partial-wav.png), [invalid audio refusal](after-invalid-wav.png).

All eight official ZIP cases are tested on chat and artifact response shapes, including malformed, traversal, excessive count, ZIP64, encryption and ratio limits. Archive bytes are never parsed or extracted on the phone. Names are retained literally; rows expose no open/link action. Media is validated within the existing 8 MiB cap and never starts automatically. UI tests exercise open, close and reopen; they do not claim codec coverage beyond these generated WAV/MP4 samples.
