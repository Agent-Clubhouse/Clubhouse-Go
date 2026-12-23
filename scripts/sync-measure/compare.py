"""compare.py [--min-scale 1] <label>... : one Markdown table across refs. Merges every data/<label>-<time>/ run at or above the scale (split sessions).
Timings use only trials at load 40 or below; bytes and counts use all trials."""
import collections, json, sys
from analyze import S, load, pct
KEYS = [('stayed', 'stayed connected', '%'), ('detect_ms', 'time to detect', 'ms'), ('connected_ms', 'connected', 'ms'), ('usable_ms', 'usable', 'ms'), ('full_ms', 'all agents listed', 'ms'), ('tcp', 'sockets opened', ''), ('http', 'HTTP requests', ''),
        ('http_before_usable', 'HTTP before usable', ''), ('n304', '304 answers', ''), ('down_KB', 'received', 'KB'), ('away_down_KB', 'received while away', 'KB'), ('chat_wire_KB', 'chat on the wire', 'KB'), ('chat_raw_KB', 'chat raw', 'KB'),
        ('snap_wire_KB', 'snapshot on the wire', 'KB'), ('snap_raw_KB', 'snapshot raw', 'KB'), ('tier1_wire_KB', 'first part on the wire', 'KB'), ('tier1_raw_KB', 'first part raw', 'KB'), ('tier2_wire_KB', 'second part on the wire', 'KB'), ('tier2_raw_KB', 'second part raw', 'KB'), ('resume_ok', 'resumes accepted', '')]
args = sys.argv[1:]; floor = 1.0
if args[0] == '--min-scale': floor = float(args[1]); args = args[2:]
data = {}; used, excluded = [], []
for label in args:
    merged = collections.defaultdict(list)
    for d in sorted((S / 'data').glob(label + '-[0-9]*-[0-9]*')):
        if not (d / 'meta.json').exists(): continue
        meta = json.loads((d / 'meta.json').read_text())
        if meta['label'] != label: continue
        # Only full sessions that proved they started without computers paired earlier.
        note = d / 'EXCLUDED'; why = note.read_text().strip() if note.exists() else 'no passed clean-Keychain check' if not meta.get('clean_keychain') else 'short check run' if meta['scale'] < floor else ''
        (excluded if why else used).append(f"{d.name}: Go {meta['go'][:9]}{', ' + why if why else ''}")
        if why: continue
        for name, ms in load(d)[1].items(): merged[name] += ms
        direct = sum('"direct"' in l for w in ('a', 'b') if (d / f'{w}-wire.jsonl').exists() for l in open(d / f'{w}-wire.jsonl')); used[-1] += f', {direct} direct connection attempts refused'
        if (d / 'CUTOFF').exists(): used[-1] += '. ' + (d / 'CUTOFF').read_text().split(' ', 1)[1].strip()
    data[label] = merged
def cell(ms, key, unit):
    good = [m for m in ms if not m['failed']]; v = [m.get(key) for m in good if not key.endswith('_ms') or m['load'] <= 40]; v = [x for x in v if x is not None]
    if not ms: return 'not run'
    if not v: return 'rerun (load)' if key.endswith('_ms') and good and any(key in m for m in good) else '-'
    if unit == '%': return f'{100 * sum(v) / len(v):.0f}% of {len(v)}'
    f = (lambda x: f'{x:,.0f}') if unit == 'ms' else (lambda x: f'{x:.1f}')
    return f'{f(pct(v, .5))} / {f(pct(v, .9))}' + (f' (n={len(v)})' if unit == 'ms' else '')
for name in dict.fromkeys(n for m in data.values() for n in m):
    print(f'\n### {name}\n\n| p50 / p90 | ' + ' | '.join(args) + ' |\n|---' * 1 + '|---' * len(args) + '|')
    print('| trials (failed) | ' + ' | '.join(f"{len(data[l][name])} ({sum(m['failed'] for m in data[l][name])})" for l in args) + ' |')
    def refused(ms):
        v = [m['refused'] for m in ms if m.get('refused') is not None]
        return 'not run' if not ms else 'not recorded' if not v else f'{sum(v)} in {sum(x > 0 for x in v)} trials'
    print('| direct attempts refused, total | ' + ' | '.join(refused(data[l][name]) for l in args) + ' |')
    for key, title, unit in KEYS:
        cells = [cell(data[l][name], key, unit) for l in args]
        if any(c not in ('-', 'not run', '0.0 / 0.0') for c in cells): print(f"| {title}{f', {unit}' if unit and unit != '%' else ''} | " + ' | '.join(cells) + ' |')
print('\nSessions used:', *(used or ['none']), sep='\n- '); print('\nExcluded:', *(excluded or ['none']), sep='\n- ')
print('''
Method notes:
- Refs: before = 20ab1e711; after-a = 56c2dcc61 (phase A); after-lease = 1de59879d (A + B1 + background lease); after-b2 = 750183a91, the B2 commit whose parent is 1de59879d, so it adds only B2. B2 merged to main as 789f92a65, which also sits on unrelated merges and was not measured.
- Every ref runs the same scenarios in the same order, all with a 60 ms round trip added. No-delay runs were dropped: 60 ms is closer to a real phone.
- Exception: deadpath-event (a network change is reported to the app) runs only on refs that can receive it, so not on BEFORE. Compare BEFORE's deadpath with deadpath on the other refs.
- Only full sessions that passed the clean-Keychain check are used; the rest are listed above as excluded.
- Timings use trials at load 40 or below; bytes and counts use every trial that finished.
- Each ref runs in two parts, split after brief-dead, each starting from a fresh chat history. History grows with every trial, so compare chat sizes across refs, not across scenarios.
- The app can also learn the desktop's own address, which would skip the measuring proxy. The test desktops refuse such connections in every session used here; the refused attempts are counted per scenario.
- With B2 the app can show a computer as connected after the first snapshot part, before all agents are listed. For cold launches, 'all agents listed' is the like-for-like time.
- Simulator only: iOS does not suspend the app here, the delay is simulated, the network change is injected and the agents are synthetic. Snapshots compress far better than real ones; compare raw snapshot size.''')
