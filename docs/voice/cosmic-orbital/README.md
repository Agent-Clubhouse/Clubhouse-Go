# Cosmic orbital spec (vendored)

Byte-identical copies from Agent-Clubhouse/Clubhouse at merge
`2352786a548d7c55568dc2c3068f934a91ed63a4` (spec v1.0.0):

- `cosmic-orbital-spec.ts` — `src/shared/voice/cosmic-orbital-spec.ts`
- `cosmic-orbital-fixtures.golden.json` — `src/shared/voice/cosmic-orbital-fixtures.golden.json`

The phone port lives in `Annex/Annex/Companion/Domain/CompanionCosmicOrbitalSpec.swift` and
`CompanionCosmicV3Orbit.swift`. `Tests/CompanionDomainTests/CompanionVoiceCosmicOrbitalParityTests.swift`
replays all 10 fixtures (seed 1208, 60 fps from t = 0) and fails on any drift from the golden palette,
layout, sampled particle poses and bucket counts. When the desktop bumps `specVersion`, re-vendor both
files, port the changed numbers and re-run the test.
