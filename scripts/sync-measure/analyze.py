"""analyze.py <data dir> [...] : one table per scenario, p50/p90. Reads only what run.py recorded."""
import bisect, collections, json, pathlib, sys
S = pathlib.Path(__file__).resolve().parent.parent
def rows(p): return [json.loads(l) for l in open(p) if l.strip()] if p.exists() else []
def pct(v, q):
    v = sorted(x for x in v if x is not None)
    if not v: return None
    i = (len(v) - 1) * q; lo = int(i); return v[lo] + (v[min(lo + 1, len(v) - 1)] - v[lo]) * (i - lo)
def load(d):
    d = pathlib.Path(d); meta = json.loads((d / 'meta.json').read_text()); app = rows(d / 'app.jsonl'); a = meta['hosts'].get('a')
    spans = [r for r in app if r['k'] == 'span']; hosts = [r for r in app if r['k'] == 'host' and r['host'] == a]; chats = [r for r in app if r['k'] == 'chat']
    prox = [r for r in rows(d / 'proxy.jsonl') if r['proxy'] == 'a']; wire = [r for r in rows(d / 'a-wire.jsonl') if r.get('peer') != 1]
    procs = {r['pid']: r['start'] for r in app if r['k'] == 'process'}; out = collections.defaultdict(list)
    direct = [r['t'] for r in rows(d / 'a-wire.jsonl') + rows(d / 'b-wire.jsonl') if r['k'] == 'direct']
    # Direct attempts are refused and logged from this moment on; earlier sessions cannot report them.
    refuses = meta['started'] > 1798034900
    # CUTOFF holds a time and a reason: trials that started later were spoiled by the harness, not the app.
    cutoff = float((d / 'CUTOFF').read_text().split()[0]) if (d / 'CUTOFF').exists() else 1e12
    for t in rows(d / 'trials.jsonl'):
        if t['t0'] > cutoff: continue
        refused = sum(t['t0'] <= x <= t['t1'] for x in direct) if refuses else None
        if not t['ok']: out[t['scenario']].append({'failed': 1, 'refused': refused}); continue
        end = t['t1']; m = {'failed': 0, 'load': t['load'], 'refused': refused}
        if 'mark' in t: start = procs.get(t['pid'], t['mark'])
        elif 'back' in t: start = min(s['start'] for s in spans if s['op'] == 'foreground' and t['back'] <= s['start'] <= end)
        else: start = t['cut']
        inside = lambda r: start <= r['t'] <= end
        def state_at(when, seq): return next((r for r in reversed(seq) if r['t'] <= when), None)
        if 'cut' in t:
            lost = next(r['t'] for r in hosts if r['t'] >= start and r['conn'] != 'connected'); m['detect_ms'] = (lost - start) * 1000
            m['usable_ms'] = (next(r['t'] for r in hosts if r['t'] > lost and r['conn'] == 'connected') - start) * 1000
        else:
            # Connected at the end of the window, and unbroken from then: the last moment it became connected.
            before = state_at(start, hosts) if 'back' in t else None
            changes = [r for r in hosts if inside(r)]
            if before and before['conn'] == 'connected' and all(r['conn'] == 'connected' for r in changes): m['connected_ms'] = 0; m['stayed'] = 1
            else:
                broken = max([r['t'] for r in changes if r['conn'] != 'connected'], default=start)
                m['connected_ms'] = (next(r['t'] for r in changes if r['conn'] == 'connected' and r['t'] >= broken) - start) * 1000; m['stayed'] = 0
            if 'back' in t:
                good = lambda r: r['ready'] and r['seq'] >= t['last']
                cb = state_at(start, chats); cc = [r for r in chats if inside(r)]
                if cb and good(cb) and all(good(r) for r in cc): m['chat_ms'] = 0
                else:
                    bad = max([r['t'] for r in cc if not good(r)], default=start); m['chat_ms'] = (next(r['t'] for r in cc if good(r) and r['t'] >= bad) - start) * 1000
                m['usable_ms'] = max(m['connected_ms'], m['chat_ms'])
            else: m['usable_ms'] = m['connected_ms']
            if 'mark' in t:      # connected can come before the second snapshot part, with only some agents listed
                most = max(r['agents'] for r in changes); m['full_ms'] = (next(r['t'] for r in changes if r['conn'] == 'connected' and r['agents'] == most) - start) * 1000
        h = [r for r in wire if r['k'] == 'http' and start <= r['started'] <= end]; ready = start + m['usable_ms'] / 1000
        m['tcp'] = sum(1 for r in prox if r['k'] == 'open' and inside(r)); m['ws'] = sum(1 for r in wire if r['k'] == 'ws-open' and inside(r))
        m['http'] = len(h); m['http_before_usable'] = sum(1 for r in h if r['started'] <= ready); m['n304'] = sum(1 for r in h if r['status'] == 304); m['cond'] = sum(1 for r in h if r['cond'])
        b = [r for r in prox if r['k'] == 'bytes' and inside(r)]; m['down_KB'] = sum(r['n'] for r in b if r['dir'] == 'down') / 1024; m['up_KB'] = sum(r['n'] for r in b if r['dir'] == 'up') / 1024
        c = [r for r in h if r['route'].endswith('/chat')]; m['chat_reads'] = len(c); m['chat_wire_KB'] = sum(r['wire'] for r in c) / 1024; m['chat_delta'] = sum(1 for r in c if r['after']); m['chat_304'] = sum(1 for r in c if r['status'] == 304)
        ids = {s['id'] for s in spans if s['op'] == 'history' and start <= s['start'] <= end}
        m['chat_raw_KB'] = sum(s['m'].get('responseBytes', 0) for s in spans if s['op'] == 'http' and s['parent'] in ids) / 1024
        f = [r for r in wire if r['k'] == 'frame' and inside(r)]; snap = [r for r in f if r['type'].startswith('snapshot')]
        m['snap'] = len(snap); m['snap_wire_KB'] = sum(r['wire'] for r in snap) / 1024; m['snap_raw_KB'] = sum(r['raw'] for r in snap) / 1024; m['frames'] = len(f)
        m['resume_ok'] = sum(1 for r in f if r['type'] == 'resume:ok')
        for n in '12':      # the two-part snapshot; absent when the trial had none
            part = [r for r in snap if r['type'] == 'snapshot:tier' + n]
            if part: m[f'tier{n}_wire_KB'] = sum(r['wire'] for r in part) / 1024; m[f'tier{n}_raw_KB'] = sum(r['raw'] for r in part) / 1024
        if 'left' in t: m['away_down_KB'] = sum(r['n'] for r in prox if r['k'] == 'bytes' and r['dir'] == 'down' and t['left'] <= r['t'] < start) / 1024
        m['routes'] = collections.Counter(r['route'] for r in h); m['types'] = collections.Counter(r['type'] for r in f); out[t['scenario']].append(m)
    return meta, out, app
if __name__ == '__main__':
    for d in sys.argv[1:]:
        meta, out, app = load(d)
        print(f"\n## {meta['label']} go={meta['go'][:9]} desktop={meta['desktop'][:9]} history={meta.get('history')} fixture-agents={meta.get('fixture', {}).get('agents')}")
        for name, ms in out.items():
            good = [m for m in ms if not m['failed']]
            print(f"\n### {name}: n={len(good)} failed={len(ms) - len(good)} load p50={pct([m['load'] for m in good], .5)} flagged(load>40)={sum(m['load'] > 40 for m in good)}")
            keys = [k for k in (good[0] if good else {}) if k not in ('failed', 'load', 'routes', 'types', 'refused')]
            for k in keys:
                # Timings only from trials below load 40; counts and bytes from all of them.
                v = [m.get(k) for m in good if not k.endswith('_ms') or m['load'] <= 40]
                if not v: print(f"  {k:20} every trial ran above load 40: rerun"); continue
                if any(v) or k in ('usable_ms', 'stayed'): print(f"  {k:20} p50 {pct(v, .5):10.1f}   p90 {pct(v, .9):10.1f}   min {min(v):.1f} max {max(v):.1f}")
            if good:
                for k in ('routes', 'types'):
                    total = sum((m[k] for m in good), collections.Counter()); print(f"  {k}/trial:", ', '.join(f"{a}={n / len(good):.1f}" for a, n in total.most_common(12)))
