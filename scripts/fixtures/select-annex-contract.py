#!/usr/bin/env python3
"""Copy the indexed current-desktop fixtures, excluding explicitly unimplemented phone surfaces."""
import argparse
import json
from pathlib import Path, PurePosixPath
import shutil


def relative(name):
    if not isinstance(name, str) or not name or PurePosixPath(name).is_absolute() or '..' in PurePosixPath(name).parts:
        raise ValueError(f'Invalid fixture path: {name!r}')
    return name


def select(source, destination, exclusions):
    source, destination = Path(source), Path(destination)
    index = json.loads((source/'index.json').read_text())
    files = index.get('files')
    if not isinstance(files, list) or any(not isinstance(name, str) for name in files) or len(files) != len(set(files)):
        raise ValueError('Fixture index must list unique paths')
    files = [relative(name) for name in files]
    if not isinstance(exclusions, dict) or any(not isinstance(reason, str) or not reason for reason in exclusions.values()):
        raise ValueError('Every excluded fixture needs an explicit reason')
    for name in exclusions: relative(name)
    present = {p.relative_to(source).as_posix() for p in source.rglob('*.json') if p.name not in ('index.json', 'SOURCE.json')}
    if set(files) != present:
        raise ValueError(f'Index/files differ: missing={sorted(set(files)-present)}, unindexed={sorted(present-set(files))}')
    if any((source/name).is_symlink() for name in files):
        raise ValueError('Fixtures must be regular files, not symbolic links')
    destination.mkdir(parents=True)
    selected = [name for name in files if name not in exclusions]
    for name in selected:
        target = destination/name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source/name, target)
    index['files'] = selected
    (destination/'index.json').write_text(json.dumps(index, indent=2)+'\n')
    return sorted(set(files).intersection(exclusions))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('destination', type=Path)
    parser.add_argument('exclusions', type=Path)
    parser.add_argument('--excluded-output', type=Path)
    args = parser.parse_args()
    skipped = select(args.source, args.destination, json.loads(args.exclusions.read_text()))
    if args.excluded_output: args.excluded_output.write_text(json.dumps(skipped)+'\n')
    print(f'Selected desktop fixtures; excluded {len(skipped)} explicitly deferred files.')


if __name__ == '__main__':
    main()
