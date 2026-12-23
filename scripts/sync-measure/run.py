"""run.py <label> [scenario ...] : measures apps/<label>.app against fresh isolated desktops. Run inside /tmp/go-slot (ui).
Raw logs go to data/<label>-<time>/. SCALE=0.15 gives a quick smoke run."""
import asyncio, errno, itertools, json, os, pathlib, random, shutil, signal, subprocess, sys, tempfile, threading, time, uuid
S = pathlib.Path(__file__).resolve().parent.parent
BUNDLE = 'com.Agent-Clubhouse.Go'
UDID = (S / 'sim.udid').read_text().strip()
DESKTOP = S / 'desktop'
SCALE = float(os.environ.get('SCALE', '1'))
random.seed(7)

class Proxy:
    """TLS passes through untouched. Adds round-trip delay, counts bytes, and can silently drop traffic."""
    def __init__(self, name, out):
        self.name, self.out, self.target, self.rtt, self.refuse_all, self.conns, self.n = name, out, None, 0.0, False, set(), 0
    def put(self, **row): self.out.write(json.dumps({'t': time.time(), 'proxy': self.name, **row}) + '\n'); self.out.flush()
    async def start(self):
        self.server = await asyncio.start_server(self.accept, '127.0.0.1', 0)
        self.port = self.server.sockets[0].getsockname()[1]
    async def accept(self, r, w):
        # asyncio only holds tasks weakly: without this a silent connection is garbage-collected, which closes it
        task = asyncio.current_task(); keep.add(task); task.add_done_callback(keep.discard)
        self.n += 1; c = {'id': self.n, 'dead': self.refuse_all, 'up': 0, 'down': 0}
        self.conns.add(id(c)); live[id(c)] = (self, c)
        self.put(k='open', id=c['id'], dead=c['dead'])
        if c['dead']:
            try:
                while await r.read(65536): pass     # an unanswering computer: accepts nothing, says nothing
            except OSError: pass
            w.close(); live.pop(id(c), None); return
        await asyncio.sleep(self.rtt)               # the TCP handshake's round trip
        try: ur, uw = await upstream(self.target)
        except OSError: w.close(); live.pop(id(c), None); return
        async def pump(src, dst, key):
            queue = asyncio.Queue()
            async def reader():
                while True:
                    try: data = await src.read(65536)
                    except OSError: data = b''
                    await queue.put((time.monotonic() + self.rtt / 2, data))
                    if not data: return
            task = asyncio.create_task(reader())
            try:
                while True:
                    at, data = await queue.get()
                    wait = at - time.monotonic()
                    if wait > 0: await asyncio.sleep(wait)
                    if c['dead']:
                        if not data: return
                        continue
                    if not data: break
                    c[key] += len(data); self.put(k='bytes', id=c['id'], dir=key, n=len(data))
                    dst.write(data); await dst.drain()
            except OSError: pass
            finally:
                task.cancel()
                if not c['dead']:
                    try: dst.close()
                    except OSError: pass
        await asyncio.gather(pump(r, uw, 'up'), pump(ur, w, 'down'))
        for x in (w, uw):
            try: x.close()
            except OSError: pass
        self.put(k='close', id=c['id'], up=c['up'], down=c['down']); live.pop(id(c), None)
    def blackhole_existing(self):
        for p, c in list(live.values()):
            if p is self: c['dead'] = True
        self.put(k='blackhole')
live = {}
keep = set()
ports = itertools.cycle(range(40000, 44000))
async def upstream(target):
    # The desktops accept only these source ports (and the fixture's 44000-47999): an app that dials the desktop's own address would skip the proxy.
    for _ in range(20):
        try: return await asyncio.open_connection('127.0.0.1', target, local_addr=('127.0.0.1', next(ports)))
        except OSError as e:
            if e.errno != errno.EADDRINUSE and 'in use' not in str(e): raise
    raise OSError('no free source port')

def main():
    label = sys.argv[1]; wanted = sys.argv[2:]
    out = S / 'data' / f"{label}-{time.strftime('%m%d-%H%M%S')}"; out.mkdir(parents=True)
    app = S / 'apps' / f'{label}.app'
    fx = pathlib.Path(tempfile.mkdtemp(prefix='go-sync-measure.', dir='/tmp'))
    meta = {'label': label, 'go': (S / 'apps' / f'{label}.sha').read_text().strip(), 'desktop': sh('git', '-C', str(DESKTOP), 'rev-parse', 'HEAD'),
            'scale': SCALE, 'started': time.time(), 'load': os.getloadavg()}
    trials = open(out / 'trials.jsonl', 'w'); loop = asyncio.new_event_loop()
    threading.Thread(target=loop.run_forever, daemon=True).start()
    wire = open(out / 'proxy.jsonl', 'w')
    A, B1, B2 = Proxy('a', wire), Proxy('b1', wire), Proxy('b2', wire)
    for p in (A, B1, B2): asyncio.run_coroutine_threadsafe(p.start(), loop).result()
    call = lambda f: loop.call_soon_threadsafe(f)
    env = {k: v for k, v in os.environ.items() if not k.startswith('CLUBHOUSE_')}
    spec = DESKTOP / 'e2e/sync-measure'; spec.mkdir(exist_ok=True); shutil.copy(S / 'harness/sync-measure.spec.ts', spec)
    fixture = subprocess.Popen(['npx', 'playwright', 'test', 'e2e/sync-measure/sync-measure.spec.ts', '--reporter=line', '--retries=0', '--timeout=0'],
                               cwd=DESKTOP, env={**env, 'E2E_FIXTURE_DIR': str(fx)}, stdout=open(out / 'fixture.log', 'w'), stderr=subprocess.STDOUT)
    rows, pos = [], [0]
    def app_rows():
        path = out / 'app.jsonl'
        if path.exists():
            with open(path, 'rb') as f:
                f.seek(pos[0]); data = f.read(); cut = data.rfind(b'\n') + 1; pos[0] += cut
                for line in data[:cut].splitlines():
                    try: rows.append(json.loads(line))
                    except ValueError: pass
        return rows
    def wait(what, test, timeout=60):
        end = time.time() + timeout
        while time.time() < end:
            value = test()
            if value: return value
            if fixture.poll() is not None: raise RuntimeError('fixture exited; see fixture.log')
            time.sleep(0.02)
        raise TimeoutError(what)
    def ask(op, **f):
        rid = uuid.uuid4().hex; tmp = fx / 'request.tmp'; tmp.write_text(json.dumps({'id': rid, 'op': op, **f})); tmp.rename(fx / 'request.json')
        def got():
            try: a = json.loads((fx / 'reply.json').read_text())
            except (OSError, ValueError): return None
            return a if a.get('id') == rid else None
        a = wait(f'fixture {op}', got, 300)
        if 'error' in a: raise RuntimeError(f"{op}: {a['error']}")
        return a['result']
    def tell(op, need=True, **f):
        rid = uuid.uuid4().hex; tmp = out / 'cmd.tmp'; tmp.write_text(json.dumps({'id': rid, 'op': op, **f})); tmp.rename(out / 'cmd.json')
        got = wait(f'app {op}', lambda: next((r for r in reversed(app_rows()) if r['k'] == 'cmd' and r['id'] == rid), None), 40)
        if need and not got['ok']: raise RuntimeError(f'app {op}: {got}')
        return got
    simenv = {**os.environ, 'SIMCTL_CHILD_SYNC_MEASURE_DIR': str(out)}
    def front(bundle=BUNDLE): return int(subprocess.check_output(['xcrun', 'simctl', 'launch', UDID, bundle], env=simenv, text=True).split(':')[-1])
    def stop(): subprocess.run(['xcrun', 'simctl', 'terminate', UDID, BUNDLE], capture_output=True)
    host = {}
    def conn(h, since=0): return next((r for r in reversed(app_rows()) if r['k'] == 'host' and r['host'] == host[h] and r['t'] >= since), None)
    def up(h): c = conn(h); return c and c['conn'] == 'connected' and c['catalog']
    def chat(): return next((r for r in reversed(app_rows()) if r['k'] == 'chat'), None)
    def trial(name, i, **f): trials.write(json.dumps({'scenario': name, 'i': i, 'load': os.getloadavg()[0], **f}) + '\n'); trials.flush()
    def count(n): return max(2, round(n * SCALE))
    def guarded(name, i, body):
        t = time.time()
        try: trial(name, i, t0=t, ok=True, **(body() or {}), t1=time.time())
        except TimeoutError as e:
            trial(name, i, t0=t, ok=False, error=str(e), t1=time.time()); print('  timeout', name, i, e, flush=True)
            recover()
    def recover():
        call(lambda: setattr(A, 'refuse_all', False)); stop(); front(); wait('recover', lambda: up('a') and conn('a')['t'] > time.time() - 60, 60); time.sleep(1)
    def select(): tell('select', agent=agent); wait('chat ready', lambda: (c := chat()) and c['ready'] and c['agent'] == agent and up('a')); time.sleep(1)

    def cold(name, n, rtt):
        call(lambda: setattr(A, 'rtt', rtt))
        for i in range(count(n)):
            def body():
                stop(); time.sleep(0.4); mark = time.time(); pid = front()
                wait('cold connect', lambda: (c := conn('a', mark)) and c['pid'] == pid and up('a')); time.sleep(1.5); return {'mark': mark, 'pid': pid, 'rtt': rtt}
            guarded(name, i, body)
    def away(name, n, rtt, seconds, turns=2, dead=False):
        call(lambda: setattr(A, 'rtt', rtt)); select()
        for i in range(count(n)):
            def body():
                pid = next(r['pid'] for r in reversed(app_rows())); left = time.time(); front('com.apple.Preferences'); time.sleep(1)
                last = ask('fill', host='a', agent=0, count=turns, bytes=1500)['lastSeq'] if turns else 0
                if dead: call(A.blackhole_existing)
                time.sleep(max(0, left + seconds - time.time())); back = time.time()
                if front() != pid: raise RuntimeError('the app was replaced while away')
                wait('foreground', lambda: any(r['k'] == 'span' and r['op'] == 'foreground' and r['start'] >= back for r in app_rows()), 20)
                if dead: time.sleep(4)
                wait('usable', lambda: up('a') and (c := chat())['ready'] and c['seq'] >= last, 45); time.sleep(1.5)
                return {'left': left, 'back': back, 'last': last, 'rtt': rtt, 'dead': dead}
            guarded(name, i, body)
    def deadpath(name, n, path):
        call(lambda: setattr(A, 'rtt', 0.06)); select()
        for i in range(count(n)):
            def body():
                time.sleep(random.uniform(1, 8)); cut = time.time(); call(A.blackhole_existing)
                if path: time.sleep(0.05); tell('path')
                wait('detect', lambda: (c := conn('a', cut)) and c['conn'] != 'connected', 45)
                wait('recover', lambda: up('a') and (c := chat())['ready'], 60); time.sleep(1)
                return {'cut': cut, 'path': path}
            guarded(name, i, body)
    def pair(h, proxy):
        inv = ask('invitation', host=h); host[h] = inv['hostID']; proxy.target = inv['port']
        if h == 'b': B2.target = inv['port']
        tell('pair', name=f'Measure {h}', port=proxy.port, **{k: inv[k] for k in ('hostID', 'certificatePin', 'pin')})
        wait(f'{h} connected', lambda: up(h))
    status = 1
    try:
        booted = sh('xcrun', 'simctl', 'list', 'devices', 'booted'); print(booted, flush=True)
        subprocess.run(['xcrun', 'simctl', 'boot', UDID], capture_output=True); subprocess.check_call(['xcrun', 'simctl', 'bootstatus', UDID, '-b'], stdout=subprocess.DEVNULL)
        sh('xcrun', 'simctl', 'spawn', UDID, 'defaults', 'write', 'com.apple.keyboard.preferences', 'DidShowContinuousPathIntroduction', '-bool', 'YES')
        subprocess.run(['xcrun', 'simctl', 'uninstall', UDID, BUNDLE], capture_output=True)
        sh('xcrun', 'simctl', 'keychain', UDID, 'reset')      # pairings outlive the app: left-over computers would add requests and retries
        sh('xcrun', 'simctl', 'install', UDID, str(app))
        wait('fixture ready', lambda: (fx / 'ready').exists(), 600)
        agent = ask('fill', host='a', agent=0, count=max(3, round(44 * min(1, SCALE * 4))), bytes=14000)['agent']
        meta['history'] = ask('history', host='a', agent=0); meta['fixture'] = ask('state', host='a'); print(json.dumps(meta), flush=True)
        front(); wait('app hook', lambda: app_rows()); pair('a', A)
        time.sleep(1); extra = {r['host'] for r in app_rows() if r['k'] == 'host'} - set(host.values())
        if extra: raise RuntimeError(f'{len(extra)} computers left over from an earlier session')
        meta['clean_keychain'] = True
        plan = {
            'cold': lambda: cold('cold', 24, 0.0), 'cold-rtt60': lambda: cold('cold-rtt60', 24, 0.06),
            'brief': lambda: away('brief', 24, 0.0, 6), 'brief-rtt60': lambda: away('brief-rtt60', 24, 0.06, 6),
            'long': lambda: away('long', 20, 0.0, 27.5), 'long-rtt60': lambda: away('long-rtt60', 20, 0.06, 27.5),
            'brief-dead': lambda: away('brief-dead', 12, 0.06, 5, 0, True),
            'deadpath': lambda: deadpath('deadpath', 12, False), 'deadpath-event': lambda: deadpath('deadpath-event', 12, True),
            'sleeping': lambda: sleeping(),
        }
        def sleeping():
            pair('b', B1); tell('routes', hostID=host['b'], port=B2.port); time.sleep(1)
            for p in (B1, B2): call(lambda p=p: (setattr(p, 'refuse_all', True), p.blackhole_existing()))
            cold('sleeping-cold', 20, 0.06); away('sleeping-long', 10, 0.06, 27.5, 0)
        # By default only the runs with a 60 ms round trip: the no-delay ones show the same behaviour. Name them to run them.
        todo = [n for n in plan if (n in wanted if wanted else n not in ('cold', 'brief', 'long')) and not (n == 'deadpath-event' and label.startswith('before'))]
        def others_waiting():       # another Go UI job queued for over 20 minutes
            now = time.time(); found = False
            for f in pathlib.Path('/tmp/go-ui-wait').glob('*'):
                try: os.kill(int(f.name), 0); found |= now - int(f.read_text()) > 1200
                except (OSError, ValueError): pass
            return found
        for at, name in enumerate(todo):
            # Every ref is measured in the same two parts, each from a fresh chat history: up to brief-dead, then the rest.
            # That also hands the UI slot over between them. A part named on the command line may still be split if others wait.
            fixed = not wanted and name == 'deadpath'
            if fixed or (wanted and at and time.time() - meta['started'] > 1200 and others_waiting()):
                meta['remaining'] = todo[at:]; print('SESSION-SPLIT', label, 'remaining:', *todo[at:], flush=True); break
            run = plan[name]
            if int(sh('df', '-g', '/System/Volumes/Data').split()[-6]) < 25: raise RuntimeError('LOW DISK')
            settle = time.time() + 120      # booting and seeding raise the load; timings above 40 would only need a rerun
            while os.getloadavg()[0] > 32 and time.time() < settle and SCALE >= 1: time.sleep(2)
            print(time.strftime('%H:%M:%S'), name, 'load', round(os.getloadavg()[0]), flush=True); run()
        meta['history_end'] = ask('history', host='a', agent=0); status = 0
    finally:
        meta['ended'] = time.time(); meta['hosts'] = host; (out / 'meta.json').write_text(json.dumps(meta, indent=1))
        stop(); (fx / 'stop').write_text('')
        try: fixture.wait(40)
        except subprocess.TimeoutExpired:
            for pid in (fx / 'desktop.pids').read_text().split():
                exe = subprocess.run(['ps', '-p', pid, '-o', 'comm='], capture_output=True, text=True).stdout.strip()
                if exe.startswith(str(DESKTOP) + '/'): os.kill(int(pid), signal.SIGTERM)     # only this checkout's own Electron
            fixture.terminate()
        for f in fx.glob('*-wire.jsonl'): shutil.copy(f, out)
        for f in fx.glob('*-stderr.log'): shutil.copy(f, out)
        shutil.rmtree(fx, ignore_errors=True); shutil.rmtree(spec, ignore_errors=True)
        subprocess.run(['xcrun', 'simctl', 'shutdown', UDID], capture_output=True)
        print('DONE' if status == 0 else 'FAILED', out, flush=True)
    return status
def sh(*a): return subprocess.check_output(a, text=True, stderr=subprocess.STDOUT).strip()
if __name__ == '__main__': sys.exit(main())
