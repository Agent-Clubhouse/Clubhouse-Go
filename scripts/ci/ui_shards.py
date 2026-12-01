#!/usr/bin/env python3
"""Emit the full UI test shard matrix (every UI test) for .github/workflows/ci.yml.

The shards are generated, not placed by hand: every UI class in the source inventory, balanced by measured cost
(scripts/ci/ui_timings.json) to FULL_SHARD_TARGET_MINUTES per shard with ui_scope.pack. The lightest shard is the
catch-all: it runs the whole UI target except what the other shards run, so a class the inventory misses still runs
and a new class needs no edit here. The hosted unit bundle runs in its own job, never in a shard.

Usage: ui_shards.py            prints `ui-shards=<json>` for $GITHUB_OUTPUT
       ui_shards.py --pretty   prints the matrix for reading
"""
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ui_scope  # noqa: E402

UI_TARGET = ui_scope.UI_TARGET
UNIT_TARGET = ui_scope.UNIT_TARGET


def matrix(root=ui_scope.ROOT):
    inventory = ui_scope.Inventory(root)
    packed = ui_scope.pack(sorted(inventory.methods), inventory, ui_scope.FULL_SHARD_TARGET_MINUTES, "UI tests")
    include = packed["include"]
    listed = [flag.split("/", 1)[1] for entry in include[:-1] for flag in entry["selection"].split()]
    if len(listed) != len(set(listed)):
        raise SystemExit("A UI test is placed in more than one shard")
    # The lightest shard (last) becomes the catch-all for everything not placed elsewhere.
    include[-1] = dict(include[-1], selection=" ".join([f"-only-testing:{UI_TARGET}"]
                                                       + [f"-skip-testing:{UI_TARGET}/{test}" for test in listed]))
    if any(UNIT_TARGET in entry["selection"] for entry in include):
        raise SystemExit(f"{UNIT_TARGET} runs in the hosted unit tests job, not in a UI shard")
    return {"include": include}


if __name__ == "__main__":
    result = matrix()
    if "--pretty" in sys.argv:
        print(json.dumps(result, indent=2))
    else:
        print(f"ui-shards={json.dumps({'include': [{k: v for k, v in e.items() if k != 'minutes'} for e in result['include']]}, separators=(',', ':'))}")
