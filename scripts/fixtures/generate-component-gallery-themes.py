#!/usr/bin/env python3
"""Embed the sample theme snapshot in DEBUG Swift; Release ships no gallery data."""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
fixture = json.loads((ROOT / 'Tests/Fixtures/DesktopThemes/builtin-palettes.json').read_text())
lines = [
    '#if DEBUG', 'import Foundation', '',
    '/// Snapshot of Tests/Fixtures/DesktopThemes/builtin-palettes.json.',
    f'/// Source desktop commit: {fixture["source"]["commit"]}. Kept in conditional Swift so Release ships no gallery resource.',
    'enum CompanionGalleryThemes {',
    '    static let all: [CompanionDesktopTheme] = [.clubhouse] + [',
]
for theme in fixture['themes']:
    rgb = [int(theme['colors']['base'].lstrip('#')[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    linear = [v / 12.92 if v <= .03928 else ((v + .055) / 1.055) ** 2.4 for v in rgb]
    # Same base-luminance rule as CompanionDesktopTheme.transported.
    mode = 'dark' if sum(v * w for v, w in zip(linear, (.2126, .7152, .0722))) < .5 else 'light'
    colors = ', '.join(f'{json.dumps(k)}: {json.dumps(v)}' for k, v in theme['colors'].items())
    gradient = ', '.join(json.dumps(v) for v in theme['gradient'])
    name = theme['id'].replace('-', ' ').title()
    lines.append(f'        .init(id: "{theme["id"]}", name: "{name}", source: "Bundled desktop sample", mode: .{mode}, colors: [{colors}], gradient: [{gradient}]),')
lines += ['    ]', '}', '#endif', '']
(ROOT / 'Annex/Annex/Companion/Views/CompanionGalleryThemes.swift').write_text('\n'.join(lines))
