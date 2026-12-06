#!/usr/bin/env python3
"""Reconstruct LLVM's function-weighted line metric without flattening closures.

The algorithm is checked against every relevant LLVM file summary before a profile
can be used. LLVM 20's CoverageMapping.cpp LineCoverageStats and
CoverageSummaryInfo.cpp describe the metric; LCOV DA records lose its weighting.
This module does not itself grant permission to omit any test.
"""
from collections import defaultdict
from dataclasses import dataclass


class CoverageError(ValueError):
    pass


def integer(value, label, minimum=0, maximum=2**64 - 1):
    if type(value) is not int or not minimum <= value <= maximum:
        raise CoverageError(f'Invalid {label}')
    return value


@dataclass(frozen=True)
class FunctionLines:
    filename: str
    name: str
    origin: tuple
    geometry: tuple
    mapped: frozenset
    covered: frozenset


def region_lines(regions):
    """Coordinate sweep of nested counted regions, then LLVM line statistics."""
    combined = {}
    for raw in regions:
        if not isinstance(raw, list) or len(raw) != 8:
            raise CoverageError('Unknown LLVM region representation')
        for index, value in enumerate(raw):
            integer(value, 'region coordinate/count')
        start, end = tuple(raw[:2]), tuple(raw[2:4])
        if not (1 <= start[0] <= end[0] <= 500_000 and start[1] > 0 and end[1] > 0):
            raise CoverageError('Invalid region location')
        if start >= end:
            # No such owned regions occur in the native control. Refuse rather
            # than approximate LLVM's special handling of zero-length entries.
            raise CoverageError('Unsupported empty or reversed region')
        if raw[7] not in (0, 1, 2, 3):
            raise CoverageError('Unknown LLVM region kind')
        key = (start, end)
        previous = combined.get(key)
        if previous is None or raw[7] < previous[7]:
            combined[key] = raw.copy()
        elif raw[7] == previous[7]:
            previous[4] += raw[4]
    rows = sorted(combined.values(), key=lambda r: (r[0], r[1], -r[2], -r[3], r[7]))
    if not rows:
        return frozenset(), frozenset()
    events = defaultdict(lambda: {'starts': [], 'ends': []})
    for index, row in enumerate(rows):
        events[tuple(row[:2])]['starts'].append(index)
        events[tuple(row[2:4])]['ends'].append(index)
    active, segments = [], []
    for position, event in sorted(events.items()):
        active = [n for n in active if n not in event['ends']]
        active.extend(event['starts'])
        current = rows[active[-1]] if active else None
        counted = current is not None and current[7] != 2
        entry = bool(event['starts']) and rows[event['starts'][-1]][7] != 3
        segments.append((*position, current[4] if counted else 0, counted, entry,
                         current is not None and current[7] == 3))
    by_line = defaultdict(list)
    for segment in segments:
        by_line[segment[0]].append(segment)
    mapped, covered, wrapped = set(), set(), None
    for line in range(segments[0][0], segments[-1][0] + 1):
        current = by_line[line]
        entries = [s for s in current if not s[5] and s[3] and s[4]]
        skipped_start = bool(current) and not current[0][3] and current[0][4]
        counted = (not skipped_start and ((wrapped is not None and wrapped[3]) or bool(entries)))
        counted |= any(s[3] and s[4] for s in current)
        if counted:
            mapped.add(line)
            if max([wrapped[2] if wrapped else 0] + [s[2] for s in entries]):
                covered.add(line)
        if current:
            wrapped = current[-1]
    return frozenset(mapped), frozenset(covered)


def function_lines(function):
    names, regions = function.get('filenames'), function.get('regions')
    if not isinstance(names, list) or not names or not all(isinstance(n, str) and n for n in names):
        raise CoverageError('Missing function filenames')
    if not isinstance(regions, list) or not isinstance(function.get('name'), str):
        raise CoverageError('Missing function identity/regions')
    for row in regions:
        if not isinstance(row, list) or len(row) != 8:
            raise CoverageError('Unknown LLVM region representation')
        integer(row[5], 'file ID', maximum=len(names) - 1)
        integer(row[6], 'expanded file ID', maximum=len(names) - 1)
        integer(row[7], 'region kind', maximum=3)
    expanded = {row[6] for row in regions if row[7] == 1}
    main = next((i for i in range(len(names)) if i not in expanded), None)
    if main is None:
        raise CoverageError('No main file for function')
    owned = [row for row in regions if row[5] == main]
    if not owned:
        raise CoverageError('No main-file regions')
    mapped, covered = region_lines(owned)
    geometry = tuple(tuple(row[:4] + [row[7]]) for row in owned)
    return FunctionLines(names[main], function['name'], tuple(owned[0][:2]), geometry, mapped, covered)


def summaries(functions):
    groups = defaultdict(list)
    for function in functions:
        groups[(function.filename, function.origin)].append(function)
    totals = defaultdict(lambda: [0, 0])
    for (filename, _), group in groups.items():
        # LLVM merges generic instantiations by maxima, then sums functions.
        totals[filename][0] += max(len(f.covered) for f in group)
        totals[filename][1] += max(len(f.mapped) for f in group)
    return dict(totals)


def validated_document(document, include=lambda filename: True):
    if document.get('type') != 'llvm.coverage.json.export' or document.get('version') != '2.0.1':
        raise CoverageError('Unsupported LLVM coverage format')
    data = document.get('data')
    if not isinstance(data, list) or len(data) != 1:
        raise CoverageError('Expected one LLVM coverage data set')
    functions = []
    for raw in data[0].get('functions', []):
        if any(include(name) for name in raw.get('filenames', [])):
            functions.append(function_lines(raw))
    totals = summaries(functions)
    files = {}
    for file in data[0].get('files', []):
        name = file.get('filename')
        if not isinstance(name, str) or not include(name):
            continue
        if name in files:
            raise CoverageError('Duplicate LLVM file summary')
        lines = file.get('summary', {}).get('lines', {})
        count = integer(lines.get('count'), 'line count')
        covered = integer(lines.get('covered'), 'covered lines', maximum=count)
        if totals.get(name, [0, 0]) != [covered, count]:
            raise CoverageError('Function regions and LLVM summary disagree: ' + name)
        files[name] = file
    if not files or set(totals) != set(files):
        raise CoverageError('Empty or incomplete owned coverage')
    return functions, files


def combine_functions(native, linux):
    """Credit only the same function, regions and mapped lines in verified sources.

    Platform-only functions/branches receive no imported credit. A caller must
    separately verify source hashes and test receipts before calling this helper.
    """
    native_by_name = {}
    for function in native:
        key = (function.filename, function.name)
        if key in native_by_name:
            raise CoverageError('Ambiguous native function identity')
        native_by_name[key] = function
    linux_by_name = {}
    for function in linux:
        key = (function.filename, function.name)
        if key in linux_by_name:
            raise CoverageError('Ambiguous Linux function identity')
        linux_by_name[key] = function
    from dataclasses import replace
    result, matched, unmatched = [], 0, 0
    for function in native:
        other = linux_by_name.get((function.filename, function.name))
        exact = (other is not None and function.geometry == other.geometry
                 and function.mapped == other.mapped and function.origin == other.origin
                 and all(region[-1] != 1 for region in function.geometry))
        if exact:
            result.append(replace(function, covered=function.covered | other.covered))
            matched += 1
        else:
            result.append(function)
            if other is not None:
                unmatched += 1
    before, after = summaries(native), summaries(result)
    if set(before) != set(after) or any(before[n][1] != after[n][1] or before[n][0] > after[n][0] for n in before):
        raise CoverageError('Coverage union changed the native denominator or lost coverage')
    return result, {'matched_functions': matched, 'platform_mismatches_without_credit': unmatched}
