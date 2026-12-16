#!/usr/bin/env python3
"""Prepare a separate prebuilt XCTest configuration for opt-in quiet-Mac diagnostics measurements.

This never builds, boots, runs tests or contacts a device. The caller must reserve
and monitor a quiet simulator session before using the prepared configuration.
"""
import argparse
from pathlib import Path
import plistlib

FLAG = "CLUBHOUSE_DEEP_PERFORMANCE_MEASUREMENTS"


def prepare(source, destination):
    source, destination = Path(source), Path(destination)
    document = plistlib.loads(source.read_bytes())
    if document.get('__xctestrun_metadata__', {}).get('FormatVersion') != 2:
        raise ValueError('unsupported XCTest configuration')
    test_root = str(source.resolve().parent)

    def rebase(value):
        if isinstance(value, str):
            return value.replace('__TESTROOT__', test_root)
        if isinstance(value, dict):
            return {key: rebase(item) for key, item in value.items()}
        if isinstance(value, list):
            return [rebase(item) for item in value]
        return value

    document = rebase(document)
    changed = 0
    for configuration in document.get('TestConfigurations', []):
        for target in configuration.get('TestTargets', []):
            if target.get('BlueprintName') != 'ClubhouseGoTests':
                continue
            for key in ('EnvironmentVariables', 'TestingEnvironmentVariables'):
                environment = target.setdefault(key, {})
                if not isinstance(environment, dict):
                    raise ValueError('invalid XCTest environment')
                environment[FLAG] = '1'
            changed += 1
    if not changed:
        raise ValueError('missing hosted test target')
    encoded = plistlib.dumps(document, fmt=plistlib.FMT_BINARY)
    # Exclusive creation protects both the source configuration and prior evidence.
    with destination.open('xb') as output:
        output.write(encoded)
    return changed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('destination', type=Path)
    args = parser.parse_args()
    try:
        prepare(args.source, args.destination)
    except (OSError, ValueError, TypeError, AttributeError, plistlib.InvalidFileException):
        parser.exit(1, 'Unable to prepare diagnostics measurement configuration.\n')
    print('Prepared opt-in diagnostics measurement configuration.')


if __name__ == '__main__':
    main()
