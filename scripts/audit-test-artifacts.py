#!/usr/bin/env python3
"""List Go fixture data without test references, unowned test sources and unset opt-in flags.

This is a conservative source-reference inventory, not runtime/coverage proof. The contract suite also requires
an explicit test reference for every indexed desktop fixture; a generic decode-all loop does not consume it.
Vendored packages are outside this inventory and retain their complete upstream manifests and own test targets.
"""
import argparse
import ast
import hashlib
import json
from pathlib import Path
import re

TEST_ROOTS = ('Tests/CompanionDomainTests', 'Tests/ClubhouseTransportTests', 'Tests/FramebriarAdoption', 'Annex/AnnexTests', 'Annex/AnnexUITests')
FIXTURE_ROOTS = ('Tests/Fixtures', 'Tests/ClubhouseTransportTests/Fixtures')
TOKENS = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"([^"\\]*(?:\\.[^"\\]*)*)"')


def skip_expressions(text):
    for match in re.finditer(r'\bXCTSkipUnless\s*\(', text):
        depth, quoted, escaped, end = 1, False, False, match.end()
        while end < len(text) and depth:
            char = text[end]
            if quoted:
                if escaped: escaped = False
                elif char == '\\': escaped = True
                elif char == '"': quoted = False
            elif char == '"': quoted = True
            elif char == '(': depth += 1
            elif char == ')': depth -= 1
            end += 1
        yield text[match.end():end]


def inspect(root):
    root = Path(root)
    references, names, flags = set(), set(), set()
    for directory in TEST_ROOTS:
        for source in (root/directory).rglob('*.swift'):
            text = source.read_text()
            if source.name != 'AnnexContractFixtureUsageTests.swift':
                references.update(m.group(1) for m in TOKENS.finditer(text) if m.group(1) is not None)
            if directory in ('Annex/AnnexTests', 'Annex/AnnexUITests'):
                for expression in skip_expressions(text):
                    flags.update(re.findall(r'"(CLUBHOUSE_[A-Z0-9_]+)"', expression))
    swift_references = set(references)
    # CI parser fixtures are Go-owned test data too. AST strings exclude comments and documentation-only mentions.
    for source in (root/'scripts').rglob('test_*.py'):
        tree = ast.parse(source.read_text())
        docstrings = {id(node.body[0].value) for node in ast.walk(tree) if isinstance(getattr(node, 'body', None), list)
                      and node.body and isinstance(node.body[0], ast.Expr)
                      and isinstance(node.body[0].value, ast.Constant) and isinstance(node.body[0].value.value, str)}
        references.update(node.value for node in ast.walk(tree) if isinstance(node, ast.Constant)
                          and isinstance(node.value, str) and id(node) not in docstrings)
    # Workflow commands also consume parser fixtures directly (for example the quarantine dry run).
    workflow_text = '\n'.join(p.read_text() for p in (root/'.github/workflows').glob('*.y*ml'))
    workflow_paths = set(re.findall(r'(?<![A-Za-z0-9_/.-])(scripts/[^\s\"\'<>]+)', workflow_text))
    names.update(Path(value).name for value in references)
    canonical = root/'Tests/Fixtures/AnnexContract'
    fixture_roots = [root/directory for directory in FIXTURE_ROOTS]
    fixture_roots += [path for path in (root/'scripts').rglob('fixtures') if path.is_dir() and 'tests' in path.parts]
    # Shared desktop bundles are loaded by their SOURCE manifest, not one literal per file.
    # Require both a test reference to the manifest and matching pinned bytes; an index alone cannot authorize data.
    pinned = set()
    if 'SOURCE.json' in references:
        for directory in fixture_roots:
            for source in directory.rglob('SOURCE.json'):
                document = json.loads(source.read_text())
                for entry in document.get('files', []):
                    if not isinstance(entry, dict): continue
                    name, digest = entry.get('path'), entry.get('sha256')
                    if not isinstance(name, str) or '..' in Path(name).parts or not isinstance(digest, str): continue
                    target = source.parent/Path(name).name
                    if target.is_file() and hashlib.sha256(target.read_bytes()).hexdigest() == digest:
                        pinned.add(target)
    fixtures, unloaded = [], []
    for directory in fixture_roots:
        for path in directory.rglob('*'):
            if not path.is_file() or path.name == 'README.md': continue # Collection guide, not fixture input.
            fixtures.append(path)
            if canonical in path.parents:
                used = path.relative_to(canonical).as_posix() in swift_references
            else:
                used = path in pinned or path.name in names or path.stem in references or path.relative_to(root).as_posix() in workflow_paths
            if not used: unloaded.append(path.relative_to(root).as_posix())
    unowned = [p.relative_to(root).as_posix() for p in (root/'Tests').rglob('*.swift')
               if not any(root/directory in p.parents for directory in TEST_ROOTS) and 'Fixtures' not in p.parts]
    callers = '\n'.join(p.read_text(errors='replace') for directory in ('scripts', '.github/workflows')
                        for p in (root/directory).rglob('*') if p.is_file() and p.suffix in ('.py','.sh','.yml','.yaml','.ts')
                        and 'tests' not in p.relative_to(root).parts and p.name != Path(__file__).name)
    return {'fixture_files': len(fixtures), 'unloaded_fixtures': sorted(unloaded), 'unowned_tests': sorted(unowned),
            'unset_opt_in_flags': sorted(flag for flag in flags if flag not in callers)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[1])
    args = parser.parse_args()
    report = inspect(args.root)
    print(json.dumps(report, indent=2))
    return int(any(report[key] for key in ('unloaded_fixtures','unowned_tests','unset_opt_in_flags')))


if __name__ == '__main__':
    raise SystemExit(main())
