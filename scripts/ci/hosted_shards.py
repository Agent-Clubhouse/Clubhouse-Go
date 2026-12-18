#!/usr/bin/env python3
"""Split the hosted ClubhouseGoTests bundle into two balanced shards, every test exactly once (#975).

The serial bundle (about 17-18 minutes of XCTest, then 2.3 of Swift Testing, plus launch and result-bundle time) no
longer fit the 22-minute test step, and the Swift Testing run that comes last was the part cut off. Each shard now
has a 24-minute step deadline with a 5-minute reserve.

- Shard 1 runs an explicit `-only-testing` list of XCTest classes.
- Shard 2 runs the whole bundle with `-skip-testing` for exactly those classes, so every other XCTest class, every
  Swift Testing suite and any class added later run there; nothing new can fall between the shards.
Classes are assigned longest-first (measured median seconds in hosted_timings.json, ties by name) to the lighter
shard, with shard 2 starting from the Swift Testing run's measured time. The split is a pure function of the
sources and the timing file, so both shard jobs compute the same partition.

Usage:
  hosted_shards.py selection <1|2>   print that shard's xcodebuild selection flags
  hosted_shards.py check             fail if any test class or Swift Testing suite is in neither shard or in both
  hosted_shards.py plan              print the partition and its predicted minutes
  hosted_shards.py measure <log>...  print a fresh timing file from hosted xcodebuild logs (median per class)
"""
import functools
import json
import statistics
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_selection  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
BUNDLE = "ClubhouseGoTests"
TIMINGS = Path(__file__).resolve().parent / "hosted_timings.json"
SHARDS = 2
UNSAMPLED_SECONDS = 30.0  # a class that has no hosted measurement yet
# #1144: CompanionApprovalLagTests mounts CompanionRootView's TabView in a secondary UIWindow and
# pushes/pops Needs you with `.toolbar(.hidden, for: .tabBar)`, which disables SwiftUI native
# keyboard avoidance for subsequent UIWindows in the same process on iOS 26. Pre-seed it and the
# keyboard-avoidance-dependent XCTest classes onto opposite shards before longest-first balancing.
KEYBOARD_AVOIDANCE_POISONERS = frozenset({
    "CompanionApprovalLagTests",
})
KEYBOARD_AVOIDANCE_CLASSES = frozenset({
    "CompanionChatPerformanceTests",
    "CompanionComposerApprovalReviewTests",
    "CompanionComposerIsolationTests",
    "CompanionComposerLoadTests",
    "CompanionComposerReturnTests",
    "CompanionConversationFooterSurfaceTests",
    "CompanionDetailedPerformanceMeasurementTests",
    "CompanionDispatcherSettingsDraftTests",
    "CompanionKeyboardObservationTests",
    "CompanionSessionModelTests",
    "CompanionUnicodeFocusTests",
    "CompanionWakeFocusTests",
})


def sources(root):
    """Code-only text of each Debug-built hosted test source (Release-only `#if !DEBUG` files are not in the bundle)."""
    found = {}
    for source in sorted((root / verify_selection.SOURCES[BUNDLE]).glob("*.swift")):
        text = verify_selection.code_only(source.read_text(errors="replace"))
        if not text.lstrip().startswith("#if !DEBUG"):
            found[source.name] = text
    return found


@functools.lru_cache(maxsize=None)
def xctest_classes(root):
    """Every class that declares at least one XCTest method (in its body or a same-named extension)."""
    names = set()
    for text in sources(root).values():
        names.update(re.findall(r"\bclass\s+(\w+)\s*:", text))
    return tuple(sorted(name for name in names if verify_selection.declared(root, BUNDLE, name)))


def swift_testing_suites(root):
    """Types whose bodies declare @Test functions: they run in Swift Testing, so only by target selection."""
    suites = set()
    for text in sources(root).values():
        for match in re.finditer(r"\b(?:struct|class|enum|actor)\s+(\w+)[^{;=]*\{", text):
            depth, index = 1, match.end()
            while depth and index < len(text):
                depth += {"{": 1, "}": -1}.get(text[index], 0)
                index += 1
            if re.search(r"@Test\b", text[match.end():index]):
                suites.add(match.group(1))
    return sorted(suites)


def timings(path=TIMINGS):
    data = json.loads(Path(path).read_text())
    return data["xctest_seconds"], float(data["swift_testing_seconds"])


def partition(classes, seconds, swift_seconds):
    """[shard 1 classes, shard 2 classes] and their predicted test seconds."""
    loads, members = [0.0, swift_seconds], [[], []]
    pinned = []
    for name in sorted(classes, key=lambda c: (-seconds.get(c, UNSAMPLED_SECONDS), c)):
        if name in KEYBOARD_AVOIDANCE_CLASSES:
            target = 0
        elif name in KEYBOARD_AVOIDANCE_POISONERS:
            target = 1
        else:
            pinned.append(name)
            continue
        members[target].append(name)
        loads[target] += seconds.get(name, UNSAMPLED_SECONDS)
    for name in pinned:
        target = 0 if loads[0] <= loads[1] else 1
        members[target].append(name)
        loads[target] += seconds.get(name, UNSAMPLED_SECONDS)
    return [sorted(m) for m in members], loads


def plan(root=ROOT, timing_path=TIMINGS):
    classes = xctest_classes(root)
    seconds, swift_seconds = timings(timing_path)
    return partition(classes, seconds, swift_seconds)


def selection(shard, root=ROOT, timing_path=TIMINGS):
    (first, _), _ = plan(root, timing_path)
    if shard == 1:
        return " ".join(f"-only-testing:{BUNDLE}/{name}" for name in first)
    return " ".join([f"-only-testing:{BUNDLE}"] + [f"-skip-testing:{BUNDLE}/{name}" for name in first])


def selected(flags, universe):
    """The suites of `universe` a selection runs, read back from the flags as xcodebuild would apply them."""
    only = [flag.split(":", 1)[1] for flag in flags.split() if flag.startswith("-only-testing:")]
    skip = {flag.split(":", 1)[1] for flag in flags.split() if flag.startswith("-skip-testing:")}
    chosen = set()
    for name in universe:
        selector = f"{BUNDLE}/{name}"
        if any(s == BUNDLE or s == selector for s in only) and selector not in skip and BUNDLE not in skip:
            chosen.add(name)
    return chosen


def problems(root=ROOT, timing_path=TIMINGS):
    classes, suites = xctest_classes(root), swift_testing_suites(root)
    universe = set(classes) | set(suites)
    issues = []
    if not classes:
        issues.append("no XCTest class was found in the hosted sources")
    if not suites:
        issues.append("no Swift Testing suite was found in the hosted sources")
    flags = [selection(shard, root, timing_path) for shard in (1, 2)]
    runs = [selected(f, universe) for f in flags]
    for name in sorted(universe):
        count = sum(name in run for run in runs)
        if count != 1:
            issues.append(f"{BUNDLE}/{name} is in {count} hosted shards, not exactly one")
    for flag in flags[0].split():
        name = flag.split("/", 1)[1]
        if name not in classes:
            issues.append(f"shard 1 names {name}, which declares no XCTest method")
    return issues


CASE = re.compile(r"Test Case '-\[\w+\.(\w+) \w+\]' (?:passed|failed|skipped) \(([\d.]+) seconds\)")
SWIFT_RUN = re.compile(r"Test run with \d+ tests? in \d+ suites? (?:passed|failed) after ([\d.]+) seconds")


def measure(logs):
    """Median per-class XCTest seconds and median Swift Testing run seconds across complete hosted logs."""
    per_class, swift = {}, []
    for text in logs:
        totals = {}
        for name, seconds in CASE.findall(text):
            totals[name] = totals.get(name, 0.0) + float(seconds)
        for name, seconds in totals.items():
            per_class.setdefault(name, []).append(seconds)
        swift += [float(s) for s in SWIFT_RUN.findall(text)]
    return {"swift_testing_seconds": round(statistics.median(swift), 1) if swift else None,
            "xctest_seconds": {name: round(statistics.median(v), 1) for name, v in sorted(per_class.items())}}


def main(argv):
    command = argv[0] if argv else "plan"
    if command == "selection" and len(argv) == 2 and argv[1] in ("1", "2"):
        print(selection(int(argv[1])))
        return 0
    if command == "check":
        issues = problems()
        for issue in issues:
            print(f"::error::{issue}")
        if not issues:
            print(f"Hosted shards: {len(xctest_classes(ROOT))} XCTest classes and {len(swift_testing_suites(ROOT))} "
                  "Swift Testing suites, each in exactly one shard")
        return 1 if issues else 0
    if command == "measure" and len(argv) > 1:
        print(json.dumps(measure([Path(p).read_text(errors="replace") for p in argv[1:]]), indent=1, sort_keys=True))
        return 0
    if command == "plan":
        members, loads = plan()
        for index, (names, load) in enumerate(zip(members, loads), 1):
            extra = " + Swift Testing" if index == 2 else ""
            print(f"shard {index}: {len(names)} XCTest classes{extra}, {load / 60:.1f} predicted test minutes")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
