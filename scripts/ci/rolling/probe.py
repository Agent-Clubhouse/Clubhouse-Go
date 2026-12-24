#!/usr/bin/env python3
"""One bisect probe: re-run only the given failing keys on one commit, on a Mac runner (#664, section 3).

The commit is checked out in --src; these scripts come from the run's head, so a probe of an old commit still uses the
current oracles for reading results. Each key gets pass, fail or error:
  ui:X/y      build for testing, then the method with the gate's retries (-test-iterations 3): fail = all attempts
  hosted:X/y  build for testing, then the method with no retries, like the gate
  swift:name  `swift test --filter` for that name (the transport package, as the rolling run ran it)
  lane:*      the lane's own command, unchanged (build, Release, ratchet, vendor check, icon hold)
`error` means the probe could not decide (a build failure for a test key, a timeout, no result). Commands come from a
fixed table; key text only reaches them after validation (common.valid_key) and as single arguments, never a shell.

Usage: probe.py --src DIR --keys "KEY ..." --position N --sha SHA --out probe-N.json [--destination DEST]
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
import results  # noqa: E402

PROJECT, SCHEME = "Annex/Annex.xcodeproj", "ClubhouseGo"
XCODE_FLAGS = ["CODE_SIGNING_ALLOWED=NO", "ASSETCATALOG_COMPILER_SKIP_MIGRATION_CHECK=YES",
               "COMPILER_INDEX_STORE_ENABLE=NO", "-quiet"]
BUILD_TIMEOUT, TEST_TIMEOUT, SWIFT_TIMEOUT = 30 * 60, 25 * 60, 20 * 60


def run(args, cwd, timeout, log=None):
    """(returncode or None on timeout, output tail)."""
    try:
        done = subprocess.run(args, cwd=cwd, timeout=timeout, capture_output=True, text=True, errors="replace")
    except subprocess.TimeoutExpired:
        return None, "timed out"
    output = (done.stdout or "") + (done.stderr or "")
    if log:
        Path(log).write_text(output)
    print(output[-4000:])
    return done.returncode, output


def build_for_testing(src):
    code, _ = run(["xcodebuild", "build-for-testing", "-project", PROJECT, "-scheme", SCHEME,
                   "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", "DerivedData",
                   "-clonedSourcePackagesDirPath", "SourcePackages", "ARCHS=arm64", *XCODE_FLAGS], src, BUILD_TIMEOUT)
    return code


def xctestrun(src):
    # Absolute: xcodebuild runs with cwd=src, so a src-relative path would resolve to src/src/... and xcodebuild
    # reports only "There are no test bundles available to test" (every probe key became "error").
    found = sorted((Path(src) / "DerivedData/Build/Products").glob("*.xctestrun"))
    return str(found[0].resolve()) if found else None


def run_tests(src, plan, selectors, destination, retries, bundle_path):
    flags = [f"-only-testing:{s}" for s in selectors]
    extra = ["-retry-tests-on-failure", "-test-iterations", "3"] if retries else []
    code, _ = run(["xcodebuild", "test-without-building", "-xctestrun", plan, "-destination", destination, *flags,
                   "-parallel-testing-enabled", "NO", *extra, "-test-timeouts-enabled", "YES",
                   "-default-test-execution-time-allowance", "120", "-resultBundlePath", bundle_path], src, TEST_TIMEOUT)
    if code is None or not Path(src, bundle_path).exists():
        return None
    try:
        return json.loads(subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path",
                                                   str(Path(src, bundle_path))], text=True))
    except (subprocess.CalledProcessError, ValueError):
        return None


def test_results(kind, keys, tests_json):
    out = {k: "error" for k in keys}
    if tests_json is None:
        return out
    for bundle, suite, method, node in results.cases(tests_json):
        key = results.case_key(kind, bundle, suite, method)
        if key in out:
            out[key] = "fail" if node.get("result") == "Failed" else ("pass" if node.get("result") in ("Passed", "Expected Failure") else "error")
    return out


def app_keys(src, keys, destination):
    out = {}
    tests = [k for k in keys if common.kind_of(k) in ("ui", "hosted")]
    lanes = [k for k in keys if k in ("lane:build-for-testing", "lane:deinit-policy")]
    if not tests and not lanes:
        return out
    code = build_for_testing(src)
    if "lane:build-for-testing" in lanes:
        out["lane:build-for-testing"] = "error" if code is None else ("pass" if code == 0 else "fail")
    if code != 0:
        out.update({k: "error" for k in keys if k not in out and (k in tests or k in lanes)})
        return out
    if "lane:deinit-policy" in lanes:
        first, _ = run(["python3", "-m", "unittest", "discover", "-s", "scripts/deinit/tests"], src, 600)
        second, _ = run(["python3", "scripts/check-isolated-deinits.py",
                         "DerivedData/Build/Products/Debug-iphonesimulator/ClubhouseGo.app/ClubhouseGo.debug.dylib"], src, 600)
        out["lane:deinit-policy"] = "error" if None in (first, second) else ("pass" if first == second == 0 else "fail")
    plan = xctestrun(src)
    for kind, target, retries in (("hosted", common.UNIT_TARGET, False), ("ui", common.UI_TARGET, True)):
        chosen = [k for k in tests if common.kind_of(k) == kind]
        if not chosen:
            continue
        if not plan or not destination:
            out.update({k: "error" for k in chosen})
            continue
        selectors = [f"{target}/{k.split(':', 1)[1]}" for k in chosen]
        out.update(test_results(kind, chosen, run_tests(src, plan, selectors, destination, retries, f"Probe-{kind}.xcresult")))
    return out


def swift_keys(src, keys):
    out = {}
    names = [k.split(":", 1)[1] for k in keys if common.kind_of(k) == "swift"]
    if names:
        pattern = "|".join(re.escape(n) for n in names)
        code, output = run(["swift", "test", "--disable-index-store", "--filter", pattern], src, SWIFT_TIMEOUT)
        failing = results.swift_failures(output) if code is not None else {}
        for name in names:
            key = f"swift:{name}"
            # A filter that ran nothing is not a pass.
            ran = re.search(re.escape(name.split("/")[-1].split(".")[-1]), output or "")
            out[key] = "error" if code is None or not ran else ("fail" if key in failing or (code != 0 and not failing) else "pass")
    lane_commands = {
        "lane:vendor-check": [["scripts/verify-framebriar-vendor.sh"]],
        "lane:swift-test": [["swift", "test", "--disable-index-store"]],
        "lane:coverage-ratchet": [["swift", "test", "--enable-code-coverage", "--disable-index-store"],
                                   ["scripts/coverage.sh", "--skip-tests", "--check"]],
    }
    for key, commands in lane_commands.items():
        if key not in keys:
            continue
        verdict = "pass"
        for index, command in enumerate(commands):
            code, _ = run(command, src, SWIFT_TIMEOUT)
            if code is None:
                verdict = "error"; break
            if code != 0:
                # For the ratchet, a failing `swift test` leaves no profile to judge: that's undecided, not a ratchet fail.
                verdict = "error" if key == "lane:coverage-ratchet" and index == 0 else "fail"
                break
        out[key] = verdict
    if "lane:icon-hold" in keys:
        code, output = run(["swift", "build", "-c", "debug", "-j", "2", "--show-bin-path"], src, SWIFT_TIMEOUT)
        bin_path = (output or "").strip().splitlines()[-1] if code == 0 and output.strip() else ""
        if not bin_path:
            out["lane:icon-hold"] = "error"
        else:
            log = Path(src, "icon-hold-tests.log")
            first, text = run(["python3", "scripts/ci/run_icon_hold_probe.py", bin_path], src, SWIFT_TIMEOUT)
            log.write_text(text or "")
            second, _ = run(["python3", "scripts/ci/check_icon_hold_execution.py", str(log)], src, 300)
            out["lane:icon-hold"] = "error" if None in (first, second) else ("pass" if first == second == 0 else "fail")
    return out


def release_key(src):
    code, _ = run(["xcodebuild", "build", "-project", PROJECT, "-scheme", SCHEME, "-configuration", "Release",
                   "-destination", "generic/platform=iOS", "-derivedDataPath", "DerivedData-Release",
                   "-clonedSourcePackagesDirPath", "SourcePackages", *XCODE_FLAGS], src, BUILD_TIMEOUT)
    return "error" if code is None else ("pass" if code == 0 else "fail")


def probe(src, keys, destination):
    out = {}
    out.update(swift_keys(src, keys))
    out.update(app_keys(src, keys, destination))
    if "lane:release-build" in keys:
        out["lane:release-build"] = release_key(src)
    for key in keys:
        out.setdefault(key, "error")
    return out


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--src", required=True)
    parser.add_argument("--keys", required=True)
    parser.add_argument("--position", type=int, required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--destination", default=os.environ.get("DEST", ""))
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    sha = common.require_sha(args.sha)
    keys = args.keys.split()
    bad = [k for k in keys if not common.valid_key(k) or common.kind_of(k) not in common.BISECTABLE]
    if bad:
        raise SystemExit(f"Refusing keys a probe can't re-run: {bad}")
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=args.src, text=True).strip()
    if head != sha:
        raise SystemExit(f"Probe checkout is at {head}, expected {sha}")
    record = {"position": args.position, "sha": sha, "results": probe(args.src, keys, args.destination)}
    common.write_json(args.out, record)
    print(json.dumps(record, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
