# Classes and deinit on older iOS

On iOS 26.0, releasing a main-actor class can crash the app. This page explains the rule we follow because of that, and
how to review a change that trips it. Each class's own reason is in `scripts/isolated-deinit-policy.json`. Earlier notes
and test evidence are in this file's git history.

## The bug

The app target isolates everything to the main actor by default, so Swift gives every class an *isolated deinit*: one
that hops to the main actor before it releases what the class owns. On iOS 26.0 that hop aborts when it runs outside a
Swift task but inside a synchronous task-local scope (#218). The stack shows `swift_task_deinitOnExecutorImpl` and
`TaskLocal::StopLookupScope`. SwiftUI teardown has reproduced it in our own classes (#349, #551).

- Our simulators reproduce it on 26.0 and pass on 26.5. We haven't tested 26.1 to 26.4.
- [Swift issue #88036](https://github.com/swiftlang/swift/issues/88036) reports it on 26.2 and older, and says it
  appears fixed on 26.4. The runtime fix is [Swift PR #85204](https://github.com/swiftlang/swift/pull/85204). Apple hasn't
  said which iOS version ships it.
- The app still supports iOS 26.0, so the rule stays until that changes.

## The rule

Every class with an isolated deinit needs a line in `scripts/isolated-deinit-policy.json`. A class that opts out of one
should have a line too, though the check can't enforce that. The policies are:

| Policy | Use it when | The class needs |
|---|---|---|
| `arc_only` | Everything it owns can be released on any thread: values, locks, tasks, `Sendable` closures that capture no UI, weak references, other `arc_only` classes | `nonisolated deinit {}` |
| `main_actor_task` | It owns UI objects, or closures that may capture them, and its teardown can hit the bug | One `nonisolated deinit` that hands every UI owner to a `Task { @MainActor in … }` |
| `main_actor` | It is a UIKit subclass, or owns or may own UI objects, or nobody has reviewed it for `arc_only` | No deinit of its own. It stays exposed to the bug |
| `generated` | Xcode generates the class, so we can't change it | Nothing |

If you aren't sure that something can be released on any thread, don't use `arc_only`.

**One exception:** `CompanionStore` is `arc_only` but owns provider flows, which are `main_actor`. It is safe only because
`CompanionRuntime`'s deinit task calls `store.shutdown()` before its first `await`, and `shutdown()` clears the flows. The
check can't see that, so keep both steps.

## When the check fails

The policy stores a hash of what each `arc_only` and `main_actor_task` class owns: its stored properties and their types,
weak or unowned storage, property wrappers, macros, base classes, and the properties of value types nested in the class. It
also stores a hash of each place that builds a decision queue, Store, lifecycle or state lifetime, or that sets
`CompanionLiveService`'s `onConnectStalled`, `onUnreachable`, `onRoutes` or `prepareResume`. Methods, computed properties,
comments and formatting don't count.

When one of those changes, the check fails and prints what the class owns now, with its new hash:

1. Look at each new property or capture. Can it hold a view, a layer, a view controller, SwiftUI state, or a closure that
   captures one of them?
2. If the policy still holds, copy the new hash into the class's line. Update the reason if it no longer covers what the
   class owns. Keep the reason to a sentence or two.
3. If it doesn't hold, change the policy and the deinit.
4. Say in the PR what changed and why it's safe.

Never copy a hash in just to make the check pass. Keep the classes in alphabetical order, one per line, so that separate
changes merge cleanly.

```sh
python3 scripts/check-isolated-deinits.py                    # source checks, no build needed
python3 scripts/check-isolated-deinits.py <ClubhouseGo.debug.dylib>   # also checks the built app
python3 scripts/deinit_surface.py --class CompanionStore     # what one class owns, and its hash
python3 scripts/deinit_surface.py --captures <source path>   # the reviewed closures in one file
```

CI runs the second form on each Debug build. It also fails if the app has an isolated deinit that isn't in the policy, or
if a `main_actor` class has lost its own.

## Limits

- This is a review gate, not a proof. It shows that something changed, not that the change is safe.
- A `main_actor` or `generated` class can still crash on an affected iOS version.
- We haven't shown the crash in ordinary use of the app, and haven't ruled it out either.
- The bug needs a synchronous task-local scope outside a Swift task. After updating an SDK, or adding a synchronous
  `withValue`, check that no scope like that can release one of our classes.
- An `.init` call whose type the parser can't work out fails the check if it could build one of the four reviewed owners.
  Write the type out.

`scripts/probe-isolated-deinit-runtime.sh <simulator>` runs the crash on its own, without the app, and records which cases
abort. CI runs it for information only; it never fails a PR. `CompanionDeinitTests` releases the app's real classes the
way that used to crash.
