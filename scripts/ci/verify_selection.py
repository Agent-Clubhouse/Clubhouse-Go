#!/usr/bin/env python3
"""Fail a shard whose planned selection didn't actually execute as expected.

verify-xcresult.py checks that what ran passed. This checks that what was planned ran:
- every test method the source declares in each class named by `-only-testing:<bundle>/<Class>` has a result;
- a result of Skipped is accepted only for a method whose source has a documented skip guard (an XCTSkip call or the
  appearance-matrix switch, in the method or in its class's setUp/setUpWithError, which gates every method); any
  other skip is an unexpected non-execution;
- a target-level selection (the catch-all) produced at least one executed (not skipped) case in that bundle.
So a narrowed matrix can't hide a missing class, a missing method or an unintended skip behind other passing results.

Usage: verify_selection.py "<selection flags>" <tests.json from `xcresulttool get test-results tests`> [<source root>]
"""
import functools
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from quarantine import load as load_quarantine, validate as validate_quarantine

SOURCES = {"ClubhouseGoUITests": "Annex/AnnexUITests", "ClubhouseGoTests": "Annex/AnnexTests"}
SKIP_GUARDS = ("XCTSkip", "requireFullAppearanceMatrix(")


def results(tests_json):
    """{(bundle, suite): {method: result}} from an xcresulttool `tests` document."""
    found = {}

    def walk(node, bundle=None, suite=None):
        kind = node.get("nodeType")
        if kind in ("Unit test bundle", "UI test bundle"):
            bundle = node.get("name")
        elif kind == "Test Suite":
            suite = node.get("name")
        elif kind == "Test Case" and bundle:
            method = (node.get("name") or node.get("nodeIdentifier", "").split("/")[-1]).removesuffix("()")
            found.setdefault((bundle, suite), {})[method] = node.get("result")
        for child in node.get("children", []):
            walk(child, bundle, suite)

    for node in tests_json.get("testNodes", []):
        walk(node)
    return found


def code_only(text):
    """The source with string literals and comments blanked (same length), so braces and guards are code."""
    return re.sub(r'"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*[\s\S]*?\*/',
                  lambda m: re.sub(r"[^\n]", " ", m.group(0)), text)


@functools.lru_cache(maxsize=None)
def _code(path, modified, size):
    """One cleaned copy per version of a file: planning asks about every class, and cleaning each file each time took 90 s."""
    return code_only(path.read_text(errors="replace"))


def code_of(path):
    """The file's `code_only` text, cleaned again only when the file changes."""
    stat = path.stat()
    return _code(path, stat.st_mtime_ns, stat.st_size)


def blocks(text, header):
    """Every brace-delimited body whose header matches, in order (a type can have several extensions in one file)."""
    found = []
    for match in re.finditer(header, text):
        depth, index = 1, match.end()
        while depth and index < len(text):
            depth += {"{": 1, "}": -1}.get(text[index], 0)
            index += 1
        found.append(text[match.end():index])
    return found


def bodies(text, header):
    """{name: body} for each function whose header matches, braces counted in code only."""
    found = {}
    for match in re.finditer(header, text):
        depth, index = 1, match.end()
        while depth and index < len(text):
            depth += {"{": 1, "}": -1}.get(text[index], 0)
            index += 1
        found[match.group(1)] = text[match.end():index]
    return found


def declared(root, bundle, suite):
    """{method: has documented skip guard} for the class's zero-argument test methods, or None if not found.

    Only the class's own body and its same-named extensions count: a test file also declares fixture classes (services,
    spies, hosts), and the file's test methods are not theirs (#975).
    """
    directory = root / SOURCES.get(bundle, "")
    sources = [text for text in map(code_of, sorted(directory.glob("*.swift"))) if suite in text]
    owned = lambda header: [block for text in sources for block in blocks(text, header)]
    classes = owned(rf"\bclass\s+{re.escape(suite)}\s*:[^{{]*\{{")
    if not classes:
        return None
    scope = "\n".join(classes + owned(rf"\bextension\s+{re.escape(suite)}\s*(?::[^{{]*)?\{{"))
    guarded = lambda body: any(guard in body for guard in SKIP_GUARDS)
    setup = any(guarded(body) for body in bodies(scope, r"\boverride\s+func\s+(setUp(?:WithError)?)\s*\(\s*\)[^{]*\{").values())
    return {name: setup or guarded(body) for name, body in bodies(scope, r"\bfunc\s+(test\w+)\s*\(\s*\)[^{]*\{").items()}


def problems(selection, tests_json, root, quarantine_registry=None):
    # Quarantine changes verdicts, never execution requirements. Validate the
    # registry here too: a protected entry cannot slip through inventory checks.
    validate_quarantine(quarantine_registry if quarantine_registry is not None else load_quarantine())
    ran = results(tests_json)
    issues = []
    for flag in selection.split():
        mode, selector = flag.split(":", 1)
        if mode != "-only-testing":
            continue
        bundle, _, rest = selector.partition("/")
        suite, _, method = rest.partition("/")
        if not suite:
            executed = sum(1 for (b, _), cases in ran.items() if b == bundle for r in cases.values() if r != "Skipped")
            if not executed:
                issues.append(f"{bundle} was selected but executed no test case")
            continue
        expected = declared(root, bundle, suite)
        if expected is None:
            issues.append(f"{bundle}/{suite} was selected but its source class was not found")
            continue
        if method:
            expected = {method: expected.get(method, False)}
        actual = ran.get((bundle, suite), {})
        for name, guarded in sorted(expected.items()):
            outcome = actual.get(name)
            if outcome is None:
                issues.append(f"{bundle}/{suite}/{name} was selected but produced no result")
            elif outcome == "Skipped" and not guarded:
                issues.append(f"{bundle}/{suite}/{name} was skipped without a documented skip guard")
    return issues


def main(argv):
    root = Path(argv[2]) if len(argv) > 2 else Path(__file__).resolve().parents[2]
    found = problems(argv[0], json.loads(Path(argv[1]).read_text()), root)
    for issue in found:
        print(f"::error::{issue}")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
