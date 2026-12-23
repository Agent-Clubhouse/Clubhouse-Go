/** Sync measurement fixture: isolated desktops with realistic catalogs, driven by files in E2E_FIXTURE_DIR. Private; not in any repo. */
import { test } from '@playwright/test';
import { execFileSync } from 'child_process';
import * as crypto from 'crypto';
import * as fs from 'fs';
import * as https from 'https';
import * as path from 'path';
import * as tls from 'tls';
import forge from 'node-forge';
import { launchApp } from '../launch';

const DIR = process.env.E2E_FIXTURE_DIR!;
const DESKTOP = path.resolve(__dirname, '..', '..');
const PROJECTS = Number(process.env.MEASURE_PROJECTS ?? 6);
const AGENTS = Number(process.env.MEASURE_AGENTS ?? 28);
const ACTIVE = Number(process.env.MEASURE_ACTIVE ?? 5);
const sleep = (ms: number) => new Promise(r => setTimeout(r, ms));
const log = (m: string) => process.stdout.write(`[measure] ${m}\n`);

/** Prose cut from the desktop's own docs, so text compresses as real chat does; the index keeps each piece different. */
const PROSE = fs.readdirSync(path.join(DESKTOP, 'docs')).filter(f => f.endsWith('.md')).sort()
  .map(f => fs.readFileSync(path.join(DESKTOP, 'docs', f), 'utf8')).join('\n').replace(/[^\x20-\x7e\n]/g, '');
const prose = (i: number, bytes: number) => { const at = (i * 7919) % (PROSE.length - bytes); return PROSE.slice(at, at + bytes); };

function fakeClaude(root: string): string {
  const source = path.join(DESKTOP, 'src', 'main', 'chat', 'claude', '__fixtures__', 'fake-claude.mjs');
  const bin = path.join(root, 'bin'); fs.mkdirSync(bin, { recursive: true });
  fs.writeFileSync(path.join(bin, 'prose.txt'), PROSE);
  // One extra scripted turn: `fill <seed> <bytes>` replies with that much prose after one tool call.
  const marker = "  if (text === 'hello') {";
  const text = fs.readFileSync(source, 'utf8');
  if (!text.includes(marker)) throw new Error('fake-claude changed');
  fs.writeFileSync(path.join(bin, 'fake.mjs'), text.replace(marker, `  if (text.startsWith('fill ')) {
    const [, seed, bytes] = text.split(' ').map(Number);
    const all = (await import('node:fs')).readFileSync(${JSON.stringify(path.join(bin, 'prose.txt'))}, 'utf8');
    const cut = (i, n) => { const at = (i * 7919) % (all.length - n); return all.slice(at, at + n); };
    const id = 'toolu_fill_' + seed, half = Math.floor(bytes / 2);
    out({ type: 'assistant', message: { id: 'msg_fill_t' + seed, role: 'assistant', model, content: [{ type: 'tool_use', id, name: 'Read', input: { file_path: 'docs/file-' + seed + '.md' } }], usage: ASSISTANT_USAGE }, parent_tool_use_id: null, ...base() });
    out({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: cut(seed, half) }] }, parent_tool_use_id: null, ...base() });
    out({ type: 'assistant', message: { id: 'msg_fill_' + seed, role: 'assistant', model, content: [{ type: 'text', text: cut(seed + 1000, half) }], usage: ASSISTANT_USAGE }, parent_tool_use_id: null, ...base() });
    result('done');
    return;
  }

${marker}`));
  const shim = path.join(bin, 'claude');
  fs.writeFileSync(shim, `#!/bin/sh\nexec "${process.execPath}" "${path.join(bin, 'fake.mjs')}" "$@"\n`, { mode: 0o755 });
  return shim;
}

/** Runs in the desktop's main process. Records sizes, routes with ids removed, statuses and frame types; never bodies. */
function audit(file: string) {
  const g = globalThis as any;
  const httpsMod = process.getBuiltinModule('https') as typeof import('node:https');
  const fsMod = process.getBuiltinModule('fs') as typeof import('node:fs');
  const zlib = process.getBuiltinModule('zlib') as typeof import('node:zlib');
  const put = (row: any) => fsMod.appendFileSync(file, JSON.stringify({ t: Date.now() / 1000, ...row }) + '\n');
  let n = 0;
  const peers = new Map<string, number>();
  const peer = (socket: any) => {
    const cn = socket?.getPeerCertificate?.()?.subject?.CN; if (!cn) return 0;
    if (!peers.has(cn)) peers.set(cn, peers.size + 1);
    return peers.get(cn);
  };
  const size = (c: any) => typeof c === 'string' ? Buffer.byteLength(c) : c?.byteLength ?? 0;
  const proto = httpsMod.Server.prototype as any, emit = proto.emit;
  proto.emit = function (event: string, ...args: any[]) {
    if (event === 'connection' && !(args[0]?.remotePort >= 40000 && args[0]?.remotePort < 48000)) {
      put({ k: 'direct', port: args[0]?.remotePort ?? 0 }); args[0]?.destroy?.(); return true; // Only the proxy and the controller may connect.
    }
    const req = args[0];
    if (event === 'request') {
      const res = args[1], id = ++n, url = new URL(req.url, 'https://x'), started = Date.now() / 1000;
      const route = url.pathname.replace(/\/(agents|projects)\/(?!state|imports)[^/]+/g, '/$1/:id');
      let body = 0;
      const write = res.write, end = res.end;
      res.write = function (...p: any[]) { body += size(p[0]); return write.apply(this, p); };
      res.end = function (...p: any[]) { if (typeof p[0] !== 'function') body += size(p[0]); return end.apply(this, p); };
      res.once('close', () => put({ k: 'http', id, peer: peer(req.socket), method: req.method, route, started, status: res.statusCode,
        wire: body, enc: res.getHeader('content-encoding') ?? '', cond: !!req.headers['if-none-match'], after: url.searchParams.get('afterSeq'), limit: url.searchParams.get('limit') }));
    }
    if (event === 'upgrade') {
      const socket = args[1], id = ++n, q = new URL(req.url, 'https://x').searchParams, who = peer(socket);
      put({ k: 'ws-open', id, peer: who, resume: q.has('sinceSeq'), progressive: q.has('progressive'), offers: req.headers['sec-websocket-extensions'] ?? '' });
      socket.once('close', () => put({ k: 'ws-close', id, peer: who }));
      // Decode only the server's own frames: length, opcode, and the JSON type after inflating (no context takeover).
      let pending = Buffer.alloc(0), handshake = true, parts: Buffer[] = [], compressed = false, wire = 0, op = 0;
      const feed = (chunk: Buffer) => {
        pending = pending.length ? Buffer.concat([pending, chunk]) : chunk;
        if (handshake) {
          const at = pending.indexOf('\r\n\r\n'); if (at < 0) return;
          put({ k: 'ws-accept', id, peer: who, head: pending.toString('latin1', 0, 12), deflate: /permessage-deflate/i.test(pending.toString('latin1', 0, at)) });
          handshake = false; pending = pending.subarray(at + 4);
        }
        while (pending.length >= 2) {
          let len = pending[1] & 127, at = 2;
          if (len === 126) { if (pending.length < 4) return; len = pending.readUInt16BE(2); at = 4; }
          else if (len === 127) { if (pending.length < 10) return; len = Number(pending.readBigUInt64BE(2)); at = 10; }
          if (pending.length < at + len) return;
          const first = pending[0], payload = Buffer.from(pending.subarray(at, at + len));
          pending = pending.subarray(at + len);
          const code = first & 15;
          if (code >= 8) { put({ k: 'ws-ctl', id, peer: who, op: code }); continue; }
          if (code) { op = code; parts = []; wire = 0; compressed = !!(first & 64); }
          parts.push(payload); wire += at + len;
          if (first & 128) {
            const whole = Buffer.concat(parts), z = compressed, w = wire, t = Date.now() / 1000;
            const record = (raw: Buffer) => {
              const head = raw.toString('utf8', 0, 400), type = /"type":"([^"]{1,40})"/.exec(head)?.[1] ?? '?';
              put({ k: 'frame', t, id, peer: who, type, wire: w, raw: raw.length, z, op });
            };
            if (z) zlib.inflateRaw(Buffer.concat([whole, Buffer.from([0, 0, 255, 255])]), { finishFlush: zlib.constants.Z_SYNC_FLUSH }, (e, raw) => record(e ? Buffer.from('{"type":"inflate-error"}') : raw));
            else record(whole);
          }
        }
      };
      const write = socket.write;
      socket.write = function (...p: any[]) { try { feed(typeof p[0] === 'string' ? Buffer.from(p[0], 'latin1') : Buffer.from(p[0])); } catch { /* audit only */ } return write.apply(this, p); };
    }
    return emit.call(this, event, ...args);
  };
  g.__syncMeasureAudit = true;
}

let source = 0;
/** Source ports the desktops accept from this fixture. */
const localPort = () => 44000 + (source++ % 4000);

/** A paired controller over HTTP only: it seeds and drives chats as another device would. */
async function controller(status: any) {
  const pem = await new Promise<string>((resolve, reject) => {
    const socket = tls.connect({ host: '127.0.0.1', localAddress: '127.0.0.1', localPort: localPort(), port: status.port, rejectUnauthorized: false }, () => {
      const cert = socket.getPeerCertificate(); socket.end();
      if (cert.fingerprint256 !== status.tlsCertificateFingerprint) return reject(new Error('pin mismatch'));
      resolve(new crypto.X509Certificate(cert.raw).toString());
    });
    socket.on('error', reject);
  });
  const publicKey = crypto.generateKeyPairSync('ed25519').publicKey.export({ format: 'der', type: 'spki' });
  const fingerprint = crypto.createHash('sha256').update(publicKey).digest('hex').slice(0, 32).match(/.{2}/g)!.join(':');
  const keys = forge.pki.rsa.generateKeyPair(2048), cert = forge.pki.createCertificate();
  cert.publicKey = keys.publicKey; cert.serialNumber = '01' + crypto.randomBytes(15).toString('hex');
  cert.validity.notBefore = new Date(Date.now() - 60_000); cert.validity.notAfter = new Date(Date.now() + 86_400_000);
  cert.setSubject([{ name: 'commonName', value: fingerprint }]); cert.setIssuer(cert.subject.attributes);
  cert.sign(keys.privateKey, forge.md.sha256.create());
  const options = { ca: pem, cert: forge.pki.certificateToPem(cert), key: forge.pki.privateKeyToPem(keys.privateKey), rejectUnauthorized: true, checkServerIdentity: () => undefined };
  const request = (method: string, route: string, body?: unknown): Promise<any> => new Promise((resolve, reject) => {
    const req = https.request({ host: '127.0.0.1', localAddress: '127.0.0.1', localPort: localPort(), port: status.port, path: route, method, ...options, agent: false, headers: { 'Content-Type': 'application/json' } }, res => {
      let data = ''; res.on('data', d => data += d); res.on('end', () => resolve({ status: res.statusCode, body: data ? JSON.parse(data) : null }));
    });
    req.on('error', reject); req.setTimeout(30_000, () => req.destroy(new Error('timeout')));
    req.end(body === undefined ? undefined : JSON.stringify(body));
  });
  const paired = await request('POST', '/pair', { pin: status.pin, publicKey: publicKey.toString('base64'), alias: 'Measure controller', pairingMode: 'session' });
  if (paired.status !== 200) throw new Error(`controller pairing ${paired.status}`);
  const caps = await request('GET', '/api/v1/mobile/capabilities');
  return { request, caps: caps.body, command: (fields: any) => request('POST', '/api/v1/mobile/commands', { version: 1, epoch: caps.body.epoch, commandId: crypto.randomUUID(), ...fields }) };
}

async function startHost(name: string, projects: number, perProject: number, active: number) {
  const root = path.join(DIR, name); fs.mkdirSync(root, { recursive: true });
  const claude = fakeClaude(root), missing = (cli: string) => path.join(root, 'not-installed', cli);
  const { electronApp, window, userDataDir } = await launchApp({
    label: `measure-${name}`, args: ['--disable-gpu'],
    experimental: { chat: true, annex: true, dispatcher: true, newChrome: true },
    userDataFiles: {
      'orchestrator-settings.json': { enabled: ['claude-code'], autoDetected: true },
      'chat-runtime-settings.json': { 'claude-code': { mode: 'chat', driver: 'claude_stream_json' } },
    },
    env: {
      CLUBHOUSE_ANNEX_LOOPBACK_ONLY: '1', CLUBHOUSE_ANNEX_EPHEMERAL: '1',
      CLUBHOUSE_TEST_CLI_BINARIES: JSON.stringify({ 'claude-code': claude, 'codex-cli': missing('codex'), 'copilot-cli': missing('copilot') }),
      PATH: `${path.dirname(claude)}${path.delimiter}${process.env.PATH ?? ''}`,
    },
  });
  log(`${name}: pid ${electronApp.process().pid} profile ${userDataDir}`);
  fs.appendFileSync(path.join(DIR, 'desktop.pids'), `${electronApp.process().pid}\n`);
  electronApp.process().stderr?.on('data', d => fs.appendFileSync(path.join(DIR, `${name}-stderr.log`), d));
  await electronApp.evaluate((_, [source, file]) => { (0, eval)(`(${source})`)(file); }, [audit.toString(), path.join(DIR, `${name}-wire.jsonl`)] as const);
  const ids: string[] = [];
  for (let p = 0; p < projects; p++) {
    const dir = path.join(root, `Project ${p + 1}`); fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, 'README.md'), prose(p, 2000));
    const git = (...a: string[]) => execFileSync('git', a, { cwd: dir, stdio: 'ignore' });
    git('init', '-q', '-b', 'main'); git('-c', 'user.name=E2E', '-c', 'user.email=e2e@example.invalid', 'add', '.');
    git('-c', 'user.name=E2E', '-c', 'user.email=e2e@example.invalid', 'commit', '-q', '-m', 'Fixture');
    ids.push(...await window.evaluate(async ({ dir, count, p }) => {
      const ch = (window as any).clubhouse, made: string[] = [];
      await ch.project.add(dir);
      for (let i = 0; i < count; i++) made.push((await ch.agent.createDurable(dir, `Agent-${p + 1}-${i + 1}`, ['emerald', 'blue', 'amber', 'rose'][i % 4], undefined, false, 'claude-code')).id);
      return made;
    }, { dir, count: perProject, p }));
    log(`${name}: project ${p + 1}/${projects} with ${ids.length} agents`);
  }
  await window.evaluate(async (alias) => {
    const annex = (window as any).clubhouse.annex; const s = await annex.getSettings();
    await annex.saveSettings({ ...s, enableServer: true, deviceName: alias, alias });
  }, `Measure ${name}`);
  const getStatus = () => window.evaluate(() => (window as any).clubhouse.annex.getStatus());
  let status: any;
  for (const deadline = Date.now() + 60_000; Date.now() < deadline; await sleep(300)) {
    status = await getStatus();
    if (status?.tlsEnabled && status.port && status.pin && status.fingerprint && status.tlsCertificateFingerprint) break;
  }
  if (!status?.tlsCertificateFingerprint || status.advertising) throw new Error('Annex must be TLS, loopback-only and not advertised');
  const control = await controller(status);
  const settled = async (agent: string) => {
    for (const deadline = Date.now() + 60_000; Date.now() < deadline; await sleep(100)) {
      const chat = (await control.request('GET', `/api/v1/mobile/agents/${agent}/chat?limit=1`)).body;
      if (chat?.sessionId && !chat.readOnly && !['running', 'starting', 'working'].includes(chat.state)) return chat;
    }
    throw new Error('chat did not settle');
  };
  const send = async (agent: string, text: string) => {
    const chat = await settled(agent);
    const sent = await control.command({ type: 'chat.send', agentId: agent, sessionId: chat.sessionId, text, delivery: 'prompt' });
    if (sent.status !== 200) throw new Error(`chat.send ${sent.status} ${JSON.stringify(sent.body).slice(0, 300)}`);
  };
  const awake = ids.filter((_, i) => i % Math.max(1, Math.floor(ids.length / Math.max(1, active))) === 0).slice(0, active);
  for (const agent of awake) {
    const started = await control.command({ type: 'agent.start', agentId: agent });
    if (started.status !== 200) throw new Error(`agent.start ${started.status} ${JSON.stringify(started.body).slice(0, 300)}`);
    await settled(agent);
  }
  log(`${name}: ${awake.length} agents awake`);
  return { name, electronApp, window, getStatus, control, send, settled, awake, ids };
}

test('sync measurement fixture', async () => {
  test.setTimeout(0);
  const inherited = Object.keys(process.env).filter(k => k.startsWith('CLUBHOUSE_'));
  if (inherited.length) throw new Error('Refusing to launch with inherited Clubhouse environment');
  const hosts: Record<string, Awaited<ReturnType<typeof startHost>>> = {};
  try {
    hosts.a = await startHost('a', PROJECTS, AGENTS, ACTIVE);
    if (process.env.MEASURE_SECOND !== '0') hosts.b = await startHost('b', 1, 3, 1);
    let seed = 0;
    const ops: Record<string, (r: any) => Promise<any>> = {
      invitation: async r => {
        const h = hosts[r.host];
        await h.window.evaluate(async () => { await (window as any).clubhouse.annex.regeneratePin(); });
        const s: any = await h.getStatus();
        return { port: s.port, hostID: s.fingerprint, certificatePin: s.tlsCertificateFingerprint.replace(/:/g, '').toLowerCase(), pin: s.pin };
      },
      // `count` turns of about `bytes` of history each, one after another.
      fill: async r => {
        const h = hosts[r.host], agent = h.awake[r.agent ?? 0];
        for (let i = 0; i < r.count; i++) await h.send(agent, `fill ${++seed} ${r.bytes}`);
        const chat = await h.settled(agent); return { lastSeq: chat.lastSeq, agent };
      },
      history: async r => {
        const h = hosts[r.host], body = (await h.control.request('GET', `/api/v1/mobile/agents/${h.awake[r.agent ?? 0]}/chat`)).body;
        return { raw: Buffer.byteLength(JSON.stringify(body)), events: body.events.length, truncated: body.truncated };
      },
      state: async r => ({ awake: hosts[r.host].awake, agents: hosts[r.host].ids.length, capabilities: Object.keys(hosts[r.host].control.caps),
        routes: hosts[r.host].control.caps.routes ?? null }),
    };
    fs.writeFileSync(path.join(DIR, 'ready'), 'ok');
    log('ready');
    const request = path.join(DIR, 'request.json'), reply = path.join(DIR, 'reply.json');
    while (!fs.existsSync(path.join(DIR, 'stop'))) {
      for (const h of Object.values(hosts)) if (h.electronApp.process().exitCode !== null) throw new Error(`desktop ${h.name} exited`);
      if (fs.existsSync(request)) {
        const r = JSON.parse(fs.readFileSync(request, 'utf8')); fs.rmSync(request);
        let answer: any;
        try { answer = { id: r.id, result: await ops[r.op](r) }; } catch (e) { answer = { id: r.id, error: String(e) }; }
        fs.writeFileSync(`${reply}.tmp`, JSON.stringify(answer), { mode: 0o600 }); fs.renameSync(`${reply}.tmp`, reply);
      }
      await sleep(30);
    }
  } finally {
    for (const h of Object.values(hosts)) await h.electronApp.close().catch(() => {});
  }
});
