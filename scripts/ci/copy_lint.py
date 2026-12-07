#!/usr/bin/env python3
"""Check fixed Swift interface copy; leave protocol values and named fixture data alone."""
import argparse
import pathlib
import re
import sys

WORDS = re.compile(r'\b(desktops?|Mac|machines?|hosts?|phones?)\b', re.IGNORECASE)
TECHNICAL = re.compile(r'(?:accessibilityIdentifier|systemName|ImageResource|Notification\.Name|forKey|setAttribute|attribute|\.string)\s*\(\s*$')
ARGUMENT = re.compile(r'\b(?:id|identifier|forKey|forHTTPHeaderField|systemImage|hostID|agentID|projectID|commandID|sessionID|epoch|code|type|kind|key|subsystem|category)\s*:\s*$')


def literal_segments(source):
    """Yield only literal text spans, recursively visiting interpolation fallbacks."""
    segments = []
    size = len(source)

    def comment(i):
        if source.startswith('//', i):
            end = source.find('\n', i)
            return size if end < 0 else end
        if source.startswith('/*', i):
            depth, i = 1, i + 2
            while i < size and depth:
                if source.startswith('/*', i): depth, i = depth + 1, i + 2
                elif source.startswith('*/', i): depth, i = depth - 1, i + 2
                else: i += 1
            return i
        return None

    def string(i):
        start = i
        while i < size and source[i] == '#': i += 1
        hashes = source[start:i]
        if i >= size or source[i] != '"': return None
        quote = '"""' if source.startswith('"""', i) else '"'
        ending, escape = quote + hashes, '\\' + hashes
        i += len(quote)
        segment = i
        spans = []
        while i < size:
            if source.startswith(ending, i):
                spans.append((segment, i))
                end = i + len(ending)
                segments.extend((a, b, start, end) for a, b in spans if a < b)
                return end
            if source.startswith(escape + '(', i):
                spans.append((segment, i))
                i, depth = i + len(escape) + 1, 1
                while i < size and depth:
                    next_comment = comment(i)
                    if next_comment is not None: i = next_comment; continue
                    next_string = string(i) if source[i] in '#"' else None
                    if next_string is not None: i = next_string; continue
                    if source[i] == '(': depth += 1
                    elif source[i] == ')': depth -= 1
                    i += 1
                segment = i
            elif source.startswith(escape, i): i += len(escape) + 1
            else: i += 1
        return size

    i = 0
    while i < size:
        next_comment = comment(i)
        if next_comment is not None: i = next_comment; continue
        next_string = string(i) if source[i] in '#"' else None
        i = next_string if next_string is not None else i + 1
    return sorted(segments)


def technical(source, opening, ending):
    before, after = source[max(0, opening - 200):opening], source[ending:].lstrip()
    return (bool(TECHNICAL.search(before) or ARGUMENT.search(before))
            or before.rstrip().endswith('[') and after.startswith(']')
            or after.startswith(':') and bool(re.search(r'(?:\[|,)\s*$', before))
            or bool(re.search(r'(?:==|!=|\bcase)\s*$', before))
            or bool(re.search(r'\bcase\s+\w+\s*=\s*$', before)))


def violations(source):
    found = []
    for begin, end, opening, ending in literal_segments(source):
        if technical(source, opening, ending): continue
        for match in WORDS.finditer(source, begin, end):
            found.append((match.start(), match.end(), match.group()))
    return sorted(found)


def usage_description_violations(source):
    found = []
    pattern = re.compile(r'\bINFOPLIST_KEY_NS\w*UsageDescription\s*=\s*"((?:\\.|[^"\\])*)"\s*;')
    for setting in pattern.finditer(source):
        for match in WORDS.finditer(source, setting.start(1), setting.end(1)):
            found.append((match.start(), match.end(), match.group()))
    return found


def sources(root):
    for path in sorted((root / 'Annex/Annex').rglob('*.swift')):
        # Fixture transcripts and sample names are custom content, not interface wording.
        if 'Fixture' in path.name or 'Gallery' in path.name: continue
        if path.name.startswith('CompanionPreview') and path.name != 'CompanionPreviewRoot.swift': continue
        if path.name in {'CompanionAntigravityPreview.swift', 'FramebriarShakePreview.swift'}: continue
        if path.name.endswith('Samples.swift'): continue
        yield path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=pathlib.Path, default=pathlib.Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    count = 0
    for path in sources(args.root):
        text = path.read_text()
        for begin, _, word in violations(text):
            line = text.count('\n', 0, begin) + 1
            print(f'{path.relative_to(args.root)}:{line}: retired device word {word!r}: {text.splitlines()[line - 1].strip()}')
            count += 1
    project = args.root / 'Annex/Annex.xcodeproj/project.pbxproj'
    if project.exists():
        text = project.read_text()
        for begin, _, word in usage_description_violations(text):
            line = text.count('\n', 0, begin) + 1
            print(f'{project.relative_to(args.root)}:{line}: retired device word {word!r} in usage description')
            count += 1
    print(f'Copy lint: {count} retired device words', file=sys.stderr)
    return bool(count)


if __name__ == '__main__':
    sys.exit(main())
