#!/usr/bin/env python3
"""Advisory experiment only: do not change the existing CI selection."""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[3]
PROTECTED = ('privacy', 'security', 'destructive', 'data')
EXTRA_RISK = {'security': ('Security', 'Credential', 'Certificate', 'Identity', 'Keychain', 'PinnedIO'),
              'privacy': ('Screenshot', 'Telemetry', 'Capture'),
              'destructive': ('Clear', 'Forget', 'Delete', 'Reset'), 'data': ('Persistence', 'Restoration')}


def module(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


def inventory(root):
    """Own only genuine suite declarations, including hosted Swift Testing suites."""
    clean = module(root / 'scripts/ci/verify_selection.py', 'fast_selection').code_only
    rows = {}
    files = {}
    for bundle, directory in [('ClubhouseGoUITests', 'Annex/AnnexUITests'), ('ClubhouseGoTests', 'Annex/AnnexTests')]:
        for path in sorted((root / directory).glob('*.swift')):
            code = clean(path.read_text())
            for match in re.finditer(r'\b(?:class|struct)\s+(\w+)[^{]*\{', code):
                i, depth = match.end(), 1
                while i < len(code) and depth:
                    depth += {'{':1, '}':-1}.get(code[i], 0)
                    i += 1
                body = code[match.end():i-1]
                xctest = re.findall(r'\bfunc\s+(test\w+)\s*\(\s*\)', body)
                swift = [re.search(r'\bfunc\s+(\w+)\s*\(', body[m.end():]).group(1)
                         for m in re.finditer(r'@Test\b', body)]
                methods = sorted(set(xctest + swift))
                if methods:
                    key = bundle + '/' + match[1]
                    if key in rows:
                        raise ValueError('Duplicate suite identity: ' + key)
                    rows[key] = {'methods': methods, 'swift_testing': bool(swift), 'file': str(path.relative_to(root))}
                    files.setdefault(str(path.relative_to(root)), []).append(key)
    return rows, files


def cost(selector, suites, timing):
    bundle, cls, *method = selector.split('/')
    methods = method or suites[bundle + '/' + cls]['methods']
    table = timing['methods'] if bundle == 'ClubhouseGoUITests' else None
    values = [(table.get(cls, {}).get(m) if table is not None else timing.get('hosted', {}).get(cls+'/'+m)) for m in methods]
    return sum((v[3] if table is not None else v.get('p75', 60)) if v else 60 for v in values), sum(v is None for v in values)


def hunk_ranges(diff, parse_path):
    """New and old line ranges; a deletion still maps through its old owner."""
    found, path, old_path = {}, None, None
    for line in diff.splitlines():
        if line.startswith('+++ '):
            path = parse_path(line)
        elif line.startswith('--- '):
            old_path = parse_path(line)
        elif line.startswith('@@'):
            match = re.match(r'@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@', line)
            if match:
                for side, key, first, count in [('before', old_path, match[1], match[2]),
                                                ('after', path, match[3], match[4])]:
                    if key:
                        found.setdefault(key, {'before':[], 'after':[]})[side].append((int(first), int(count if count is not None else 1)))
    return found


def enclosing_names(text, ranges, clean):
    """Brace-bounded declaration names; parameter closures are not bodies."""
    code = clean(text)
    declarations = list(re.finditer(
        r'\b(class(?!\s+(?:func|var)\b)|struct|enum|actor|extension|func|var)\s+(\w+)', code))
    starts = {match.start() for match in declarations}
    pairs, stack = {}, []
    for index, char in enumerate(code):
        if char == '{':
            stack.append(index)
        elif char == '}' and stack:
            pairs[stack.pop()] = index
    names = set()
    for match in declarations:
        index, depth, body = match.end(), 0, None
        while index < len(code):
            char = code[index]
            if depth == 0:
                if index in starts or char in ';}':
                    break
                if match[1] == 'var' and char == '\n':
                    break
                if char == '{':
                    body = index
                    break
            depth += {'(': 1, '[': 1, ')': -1, ']': -1}.get(char, 0)
            index += 1
        if body not in pairs:
            continue
        start = code.count('\n', 0, match.start()) + 1
        end = code.count('\n', 0, pairs[body]) + 1
        if any(count and first <= end and first + count - 1 >= start for first, count in ranges):
            names.add(match[2])
    return sorted(names)


def hub_mapping(root, changed, diff, scope, before=None):
    clean = module(root/'scripts/ci/verify_selection.py','fast_hub_code').code_only
    ranges = hunk_ranges(diff, scope.diff_path)
    mapping = []
    for path in changed:
        if Path(path).name not in scope.HUBS:
            continue
        line_ranges = ranges.get(path, {'before':[], 'after':[]})
        after = (root/path).read_text() if (root/path).is_file() else ''
        old = (before or {}).get(path,'')
        owners = []
        for side, source in [('before', old), ('after', after)]:
            for first, count in line_ranges[side]:
                if not count:
                    continue
                names = enclosing_names(source, [(first, count)], clean)
                areas = [area for area, (keywords, _, _, _) in scope.JOURNEYS.items()
                         if any(k.lower() in n.lower()
                                for k in list(keywords) + list(EXTRA_RISK.get(area, ())) for n in names)]
                owners.append({'side': side, 'lines': [first, count], 'enclosing_names': names,
                               'areas': sorted(areas), 'unplaced': not bool(areas)})
        mapping.append({'path': path,
                        'enclosing_names': sorted({n for row in owners for n in row['enclosing_names']}),
                        'areas': sorted({a for row in owners for a in row['areas']}),
                        'unplaced': not owners or any(row['unplaced'] for row in owners),
                        'line_ranges': line_ranges, 'owners': owners})
    return mapping


def select(root, changed, diff, timing, before=None):
    scope = module(root / 'scripts/ci/ui_scope.py', 'existing_scope')
    suites, files = inventory(root)
    selected, reasons = set(), {}

    def add(selector, why):
        parts = selector.split('/')
        key = '/'.join(parts[:2])
        if key not in suites or (len(parts) == 3 and parts[2] not in suites[key]['methods']):
            raise ValueError('Configured selection no longer exists: ' + selector)
        selected.add(selector)
        reasons.setdefault(selector, []).append(why)

    for item in scope.SMOKE:
        add('ClubhouseGoUITests/' + item, 'fixed smoke; never quarantined')
    for path in changed:
        for suite in files.get(path, []):
            add(suite, 'edited test class; whole, over budget if necessary')
    product = [p for p in changed if p.startswith(('Annex/Annex/', 'Tests/', 'Vendor/'))]
    areas = set()
    product_diff = '\n'.join(block for block in diff.split('diff --git ') if any(('a/' + p + ' b/' + p) in block.split('\n', 1)[0] for p in product))
    hub_owners = hub_mapping(root, changed, diff, scope, before)
    risk_context = '\n'.join(product) + '\n' + product_diff + '\n' + '\n'.join(n for row in hub_owners for n in row['enclosing_names'])
    # A protected symbol in a hub hunk still selects its whole proof classes.
    for area, (keywords, _, _, _) in scope.JOURNEYS.items():
        names = list(keywords) + list(EXTRA_RISK.get(area, ()))
        if any(word.lower() in risk_context.lower() for word in names):
            areas.add(area)
    for area in sorted(areas & set(PROTECTED)):
        keywords, proofs, _, _ = scope.JOURNEYS[area]
        for proof in proofs:
            add('ClubhouseGoUITests/' + proof.split('/')[0], f'protected {area}; whole class')
        names = list(keywords) + list(EXTRA_RISK.get(area, ()))
        for suite in suites:
            if suite.startswith('ClubhouseGoTests/') and any(k.lower() in suite.lower() for k in names):
                add(suite, f'protected {area}; whole hosted class')
    # Unplaceable hub lines are explicit deferrals. The original CI still covers
    # them. Protected names above are never subject to the discretionary budget.
    budget, used = 180.0, 0.0
    candidates = []
    for suite in suites:
        if suite.startswith('ClubhouseGoTests/') and any(any(k.lower() in suite.lower() for k in scope.JOURNEYS[a][0]) for a in areas):
            if suite not in selected:
                seconds, _ = cost(suite, suites, timing)
                candidates.append((seconds, suite))
    for seconds, suite in sorted(candidates):
        if used + seconds <= budget:
            add(suite, 'ordinary area hosted class; fits discretionary 180s budget')
            used += seconds
    # Whole class subsumes its smoke/individual selectors, never duplicate-run it.
    selected = {s for s in selected if '/'.join(s.split('/')[:2]) == s or '/'.join(s.split('/')[:2]) not in selected}
    expected = {s: suites['/'.join(s.split('/')[:2])]['methods'] if len(s.split('/')) == 2 else [s.split('/')[2]] for s in sorted(selected)}
    deferred = []
    for suite, row in suites.items():
        covered = set(row['methods']) if suite in selected else {s.split('/')[2] for s in selected if s.startswith(suite+'/')}
        remaining = sorted(set(row['methods']) - covered)
        if remaining:
            deferred.append({'suite':suite, 'methods':remaining, 'reason':'Advisory experiment omission; unchanged existing CI coverage remains authoritative; rolling #664 not assumed'})
    mapped_hubs = {row['path'] for row in hub_owners if not row['unplaced']}
    estimates = [cost(s, suites, timing) for s in selected]
    seconds = sum(c for c, _ in estimates)
    return {'advisory':True, 'existing_ci_unchanged':True, 'changed':changed, 'areas':sorted(areas),
            'hub_mapping':hub_owners,
            'selected':[{'selector':s,'reasons':reasons[s], 'methods':expected[s]} for s in sorted(selected)],
            'deferred':deferred, 'unmapped_product_files':[p for p in product if p not in mapped_hubs and (Path(p).name in scope.HUBS or not any(k.lower() in p.lower() for v in scope.JOURNEYS.values() for k in v[0]))],
            'selection':['-only-testing:'+s for s in sorted(selected)],
            'estimate':{'test_p75_seconds':seconds,'unknown_methods_at_60s':sum(n for _,n in estimates),
                        'ordinary_hosted_seconds':used,'build_setup_reserve_seconds':420,
                        'total_seconds':seconds+420,'target_seconds':900,
                        'over_target':seconds+420>900,'not_a_runtime_bound':True}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base', default='HEAD^1')
    parser.add_argument('--output', default='fast-results/manifest.json')
    args = parser.parse_args()
    names = subprocess.check_output(['git','diff','--name-status','-z','-M',args.base,'HEAD']).decode().split('\0')
    changed, i = [], 0
    while i < len(names) and names[i]:
        status, path = names[i:i+2]; i += 2
        changed.append(path)
        if status.startswith(('R','C')):
            changed.append(names[i]); i += 1
    diff = subprocess.check_output(['git','diff','-U0',args.base,'HEAD'], text=True)
    timing = json.loads((ROOT/'scripts/ci/ui_timings.json').read_text())
    before = {}
    scope = module(ROOT/'scripts/ci/ui_scope.py', 'fast_before_scope')
    for path in changed:
        if Path(path).name in scope.HUBS:
            exists = subprocess.check_output(['git', 'ls-tree', '--name-only', args.base, '--', path], text=True)
            if exists.strip():
                # A real read error must fail the plan, not silently drop the
                # protected owner of a deleted line. Newly added files have no old entry.
                before[path] = subprocess.check_output(['git', 'show', args.base + ':' + path], text=True)
    manifest = select(ROOT, sorted(set(changed)), diff, timing, before)
    manifest['checkout_sha'] = subprocess.check_output(['git','rev-parse','HEAD'], text=True).strip()
    manifest['base_sha'] = subprocess.check_output(['git','rev-parse',args.base], text=True).strip()
    out = ROOT/args.output; out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(manifest,indent=2)+'\n')
    print(json.dumps({'selected':len(manifest['selection']), 'estimate':manifest['estimate']},indent=2))


if __name__ == '__main__':
    main()
