# What CI caches

| Cache | Used by | Key | Written by |
| --- | --- | --- | --- |
| Resolved Swift package clones (`.build/repositories`) | Swift packages, Rolling Swift packages | `Package.resolved` | the first run that misses |
| Xcode package checkouts (`SourcePackages`) | Build for testing, Release build | both `Package.resolved` files | Build for testing |
| Xcode compilation cache (`CompilationCache`) | Build for testing, Rolling build for testing | Xcode path and build number, then commit | Build for testing on `main` only |

The compilation cache is content-addressed: a compile is replayed only when its command and every input match, so an
old entry can cost a miss but can't give a stale result. `main` builds from nothing, so its entry holds one build
(about 160 MB) and `main` stays a from-scratch compile. Pull requests and the rolling build restore the newest entry.
A change to a module recompiles that module and what depends on it; a UI-test-only change reuses the app.

SwiftPM's `.build` products are not cached. `swift test` rebuilds this repository's modules on every fresh checkout,
and the dependencies are small. If a cache key ever covers compiled output that is not content-addressed, include the
runner image (`$ImageVersion`): the same Xcode path on a new image rebuilds everything.

If a build looks wrong only in CI, delete the `xcode-cas-` entries (Actions → Caches) and re-run; nothing else needs
to change.
