# Framebriar consumer adoption checks

This local test package depends on `../../Vendor/Framebriar`. It has no remote package URL or app runtime dependency. Every request uses an injected synthetic transport; enrollment records use a test-only JSON store, never Keychain or live credentials.

The root package also includes this suite as `FramebriarAdoptionTests`, so the existing CI package command executes every adoption check without a workflow change. The `Fixtures` snapshot comes from the prior SDK's synthetic CI seed; it pins old enrollment and queue bytes for a true cross-version restore.

Run the consumer checks through the shared package slot:

```sh
GO_SLOT_KIND=pkg /tmp/go-slot swift test --package-path Tests/FramebriarAdoption --jobs 2
```

For a cross-version storage check, archive the old complete Swift package to an owned directory, then run the same test in two separate processes. The first Client is retired before the second opens its scope:

```sh
FRAMEBRIAR_ADOPTION_SDK=/absolute/old-swift-package FRAMEBRIAR_ADOPTION_STORE=/absolute/test-store FRAMEBRIAR_ADOPTION_PHASE=seed swift test --package-path Tests/FramebriarAdoption --jobs 2 --filter savedEnrollmentAndOfflineQueueSurviveUpgradeAndReconnect
FRAMEBRIAR_ADOPTION_STORE=/absolute/test-store FRAMEBRIAR_ADOPTION_PHASE=restore swift test --package-path Tests/FramebriarAdoption --jobs 2 --filter savedEnrollmentAndOfflineQueueSurviveUpgradeAndReconnect
```

Put both commands through `GO_SLOT_KIND=pkg /tmp/go-slot`, including when wrapped in a script. `FRAMEBRIAR_ADOPTION_SDK` is a test-only immutable-source override; production always uses the vendored local package. The seed records report/enrollment identities, attempts and complete persisted-file hashes. Restore checks every saved byte before refreshing access and delivering exactly one matching receipt without re-enrollment. Real-device Keychain and file protection remain separate acceptance.

`retryAfterIsPositiveAndHonorsServerDates` can run against the old copy with the same source override for failing-first evidence. The stale Clear check includes an unchanged-row refusal and a successful current-token control. Go's real editor appearance is covered separately by the native CI tests.
