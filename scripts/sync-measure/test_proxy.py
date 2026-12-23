import asyncio, gc, io, os, json, time, run
async def main():
    async def echo(r, w):
        while data := await r.read(65536): w.write(data); await w.drain()
        w.close()
    server = await asyncio.start_server(echo, '127.0.0.1', 0)
    out = io.StringIO(); p = run.Proxy('a', out); p.target = server.sockets[0].getsockname()[1]; await p.start()
    async def trip(rtt):
        p.rtt = rtt; r, w = await asyncio.open_connection('127.0.0.1', p.port)
        w.write(b'x'); await r.readexactly(1); t = time.monotonic(); w.write(b'y' * 300000); await r.readexactly(300000)
        return (time.monotonic() - t) * 1000, r, w
    fast, r0, w0 = await trip(0); slow, r1, w1 = await trip(0.06)
    print(f'300 KB echo: rtt0 {fast:.1f} ms, rtt60 {slow:.1f} ms'); assert slow >= 60 > fast
    p.blackhole_existing(); w1.write(b'z')
    if '--weak' in __import__('sys').argv: run.keep.clear()     # the old behaviour, to show this check catches it
    await asyncio.sleep(0.1); gc.collect()
    try: await asyncio.wait_for(r1.read(1), 0.5); print('FAIL dead connection answered or closed', flush=True); os._exit(1)
    except asyncio.TimeoutError: print('existing connection silent, still open')
    ms, *_ = await trip(0); print('new connection works')
    p.refuse_all = True; r, w = await asyncio.open_connection('127.0.0.1', p.port); w.write(b'q')
    await asyncio.sleep(0.1); gc.collect()
    try: await asyncio.wait_for(r.read(1), 0.5); raise SystemExit('answered')
    except asyncio.TimeoutError: print('unanswering computer: silent')
    up = sum(j['n'] for j in map(json.loads, out.getvalue().splitlines()) if j['k'] == 'bytes' and j['dir'] == 'up' and j['id'] == 1); print('bytes counted', up); assert up == 300001
asyncio.run(main())
import os; os._exit(0)
