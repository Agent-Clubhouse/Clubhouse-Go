#!/usr/bin/env python3
"""Decide which CI lanes a change needs, from the changed paths on stdin.

Prints `swift=true|false`, `app=true|false` and `framebriar=true|false` for $GITHUB_OUTPUT:
  swift       the SwiftPM lane (`swift test` for the transport package, vendor check)
  app         the Xcode build, the Release build and the UI shards
  framebriar  the vendored Framebriar package's own tests, in the SwiftPM lane

A path is classified by the first rule that matches; a path no rule names runs
everything, so a new kind of file is never silently untested.

Usage: git diff --name-only BASE... | changes.py
       changes.py --all        every lane (pushes to main)
"""
import fnmatch
import sys

DOCS = "docs"  # no build at all (docs, files only scheduled workflows use, and CI-only lanes on Linux)
SWIFT = "swift"  # `swift test` only
APP = "app"  # everything

RULES = [
    # Any vendored Framebriar change runs the SwiftPM lane, which checks it against SOURCE.json;
    # its sources and manifest also build into the app.
    ("Vendor/Framebriar/Sources/*", APP),
    ("Vendor/Framebriar/Package.swift", APP),
    ("Vendor/Framebriar/*", SWIFT),
    ("*.md", DOCS),
    ("docs/*", DOCS),
    ("LICENSE*", DOCS),
    ("App Icon.png", DOCS),
    (".gitignore", DOCS),
    (".clubhouse/*", DOCS),
    # Scheduled workflows and their scripts; PR lanes never run them.
    (".github/workflows/e2e-nightly.yml", DOCS),
    (".github/workflows/annex-contract-drift.yml", DOCS),
    ("scripts/e2e-live*", DOCS),
    # CI-only lanes with their own workflows, which test these scripts on Linux. ci.yml and the shared
    # scripts/ci/*.py and scripts/ci/tests/ are not listed here: they keep every lane.
    ("scripts/ci/nightly/*", DOCS),
    ("scripts/ci/rolling/*", DOCS),
    ("scripts/ci/linux/*", DOCS),
    ("scripts/ci/fast/*", DOCS),
    ("scripts/ci/repeat/*", DOCS),
    (".github/workflows/ci-nightly.yml", DOCS),
    (".github/workflows/ci-rolling.yml", DOCS),
    (".github/workflows/ci-linux.yml", DOCS),
    (".github/workflows/ci-fast.yml", DOCS),
    (".github/workflows/ci-repeat.yml", DOCS),
    # SwiftPM-only test targets: the app's Xcode project never builds them.
    ("Tests/*", SWIFT),
    (".nvmrc", SWIFT),
    ("coverage-baseline.json", SWIFT),
    ("scripts/coverage.sh", SWIFT),
    ("scripts/sync-annex-fixtures.sh", SWIFT),
    ("scripts/verify-framebriar-vendor.sh", SWIFT),
]
LANES = {DOCS: set(), SWIFT: {"swift"}, APP: {"swift", "app"}}


def classify(path):
    for pattern, kind in RULES:
        if fnmatch.fnmatchcase(path, pattern):
            return kind
    return APP


def lanes(paths):
    needed = set()
    for path in paths:
        needed |= LANES[classify(path)]
    return needed


def main(argv, stdin):
    everything = "--all" in argv
    paths = [] if everything else [line.strip() for line in stdin if line.strip()]
    needed = {"swift", "app"} if everything else lanes(paths)
    for lane in ("swift", "app"):
        print(f"{lane}={'true' if lane in needed else 'false'}")
    vendored = everything or any(path.startswith("Vendor/Framebriar/") for path in paths)
    print(f"framebriar={'true' if vendored else 'false'}")


if __name__ == "__main__":
    main(sys.argv[1:], sys.stdin)
