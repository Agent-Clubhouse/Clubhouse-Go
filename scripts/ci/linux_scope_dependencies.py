#!/usr/bin/env python3
"""Early check for new unscoped types; Linux compilation remains definitive."""
import argparse
import json
from pathlib import Path
import re
import subprocess

ROOTS = ("Annex/Annex/Companion/Domain/", "Annex/Annex/Transport/")


def code(source):
    """Mask literals, nested comments and conditional blocks; preserve lines."""
    result = list(source)
    i = 0
    while i < len(source):
        start = i
        if source.startswith("//", i):
            end = source.find("\n", i)
            i = len(source) if end < 0 else end
        elif source.startswith("/*", i):
            depth = 1
            i += 2
            while i < len(source) and depth:
                if source.startswith("/*", i):
                    depth += 1
                    i += 2
                elif source.startswith("*/", i):
                    depth -= 1
                    i += 2
                else:
                    i += 1
        else:
            literal = re.match(r'(#{0,})("""|")', source[i:])
            if not literal:
                i += 1
                continue
            hashes, quote = literal.groups()
            closing = quote + hashes
            i += len(literal[0])
            while i < len(source):
                if source.startswith("\\" + hashes, i):
                    i += len(hashes) + 2
                elif source.startswith(closing, i):
                    i += len(closing)
                    break
                else:
                    i += 1
        for offset in range(start, min(i, len(source))):
            if source[offset] != "\n":
                result[offset] = " "
    depth = 0
    lines = []
    for line in "".join(result).splitlines(keepends=True):
        directive = line.lstrip()
        if directive.startswith("#if "):
            depth += 1
        lines.append(("\n" if line.endswith("\n") else "") if depth else line)
        if directive.startswith("#endif"):
            depth = max(0, depth - 1)
    return "".join(lines)


def top_types(text):
    tokens = re.findall(r'[A-Za-z_]\w*|[{}]', text)
    depth = 0
    found = set()
    for index, token in enumerate(tokens):
        if token == "{":
            depth += 1
        elif token == "}":
            depth = max(0, depth - 1)
        elif depth == 0 and token in {"struct", "class", "enum", "actor", "protocol", "typealias"}:
            if index + 1 < len(tokens):
                found.add(tokens[index + 1])
    return found


def violations(root, added):
    root = Path(root)
    scope = json.loads((root / "scripts/ci/linux/scope.json").read_text())
    scoped = {path for key in ("sources", "adapters", "transport_sources") for path in scope.get(key, [])}
    texts = {p.relative_to(root).as_posix(): code(p.read_text())
             for prefix in ROOTS for p in (root / prefix).rglob("*.swift")}
    owners = {}
    for path, text in texts.items():
        for symbol in top_types(text):
            owners.setdefault(symbol, set()).add(path)
    findings = []
    for path in sorted(set(added) - scoped):
        if path not in texts:
            continue
        for symbol in sorted(top_types(texts[path])):
            if len(owners[symbol]) != 1:
                continue
            for caller in sorted(scoped):
                text = texts.get(caller)
                if text is None and (root / caller).is_file():
                    text = code((root / caller).read_text())
                match = re.search(r"\b" + re.escape(symbol) + r"\b", text or "")
                if match:
                    findings.append((caller, text.count("\n", 0, match.start()) + 1, symbol, path))
    return findings


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="HEAD^1")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    added = subprocess.check_output(
        ["git", "diff", "--name-only", "--diff-filter=A", "-z", args.base, "HEAD"],
        cwd=args.root).decode().split("\0")
    findings = violations(args.root, added)
    for caller, line, symbol, owner in findings:
        print(f"::error file={caller},line={line}::{symbol} is declared in new unscoped file {owner}. "
              "Add its portable file to scripts/ci/linux/scope.json, or keep Darwin-only use conditional.")
    print(f"Linux scope dependency check: {len(findings)} missing new-file dependencies")
    return bool(findings)


if __name__ == "__main__":
    raise SystemExit(main())
