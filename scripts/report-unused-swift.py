#!/usr/bin/env python3
"""Advisory identifier scan, not a compiler reachability analysis or permission to delete code."""
import argparse
import collections
import json
from pathlib import Path
import re

# Strip literals/comments so a diagnostic string or documentation mention is not a caller.
IGNORED = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|(?:#+)?"""[\s\S]*?"""(?:#+)?|(?:#+)?"(?:[^"\\]|\\.)*"(?:#+)?')
DECLARATION = re.compile(r'\b(class|struct|enum|actor|func)\s+(\w+)')


def report(root):
    root=Path(root)
    sources={path: IGNORED.sub(lambda m: '\n'*m.group().count('\n'), path.read_text())
             for path in (root/'Annex/Annex').rglob('*.swift')}
    mentions=collections.Counter(word for text in sources.values() for word in re.findall(r'\b\w+\b',text))
    candidates=[]
    for path,text in sorted(sources.items()):
        for match in DECLARATION.finditer(text):
            if mentions[match[2]]==1:
                candidates.append({'path':path.relative_to(root).as_posix(), 'line':text.count('\n',0,match.start())+1,
                                   'kind':match[1], 'symbol':match[2]})
    return {'advisory':True, 'limitations':'Identifier heuristic only: protocol witnesses, overrides, selectors and framework entry points may have no textual caller; overloaded/common names and string interpolation may hide unused code. Review every candidate before acting.',
            'candidates':candidates}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root',type=Path,default=Path(__file__).resolve().parents[1])
    args=parser.parse_args()
    print(json.dumps(report(args.root),indent=2))
    return 0 # Findings never fail CI.


if __name__=='__main__':
    raise SystemExit(main())
