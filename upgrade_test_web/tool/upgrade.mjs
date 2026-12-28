// Usage: node tool/upgrade.mjs <old build> <new build> <chrome|firefox|safari|ios|android>
// Serves the old build, then the new one, from the same address, as an update
// of a web app does, and checks what happens to the data.
//   chrome, firefox  headless, with a fresh profile
//   safari   in tabs of the running app, which can stay in the background
//   ios      in Safari of the iOS simulator that is running (SIMULATOR=<its UDID>)
//   android  in Chrome of the device or emulator that adb is connected to
import {spawn, execFileSync} from 'node:child_process';
import {createServer} from 'node:http';
import {readFile, mkdtemp, rm} from 'node:fs/promises';
import {homedir, tmpdir} from 'node:os';
import {join, extname} from 'node:path';
import {connectFirefox, newProfile, startFirefox} from './firefox.mjs';

const [oldBuild, newBuild, browser] = process.argv.slice(2);
const sleep = ms => new Promise(r => setTimeout(r, ms));
const adb = process.env.ADB ?? join(homedir(), 'Library/Android/sdk/platform-tools/adb');

// ---- Server ---------------------------------------------------------------

let deployed = oldBuild;
let wasm = false; // whether the new build ran as Wasm: a browser may get its JS instead
const tabs = {};
class Tab {
  constructor(id) { this.id = id; tabs[id] = this; }
  /// Waits until the page is loaded and asks what to do.
  hello() { return new Promise((ok, no) => { this.onHello = ok; this.fail = no; }); }
  async ask(js) {
    const respond = this.respond; this.respond = null;
    if (!respond) throw new Error(`tab ${this.id} is not waiting`);
    const answer = new Promise((ok, no) => { this.onAnswer = ok; this.fail = no; });
    respond({js});
    const {value, error} = await answer;
    if (error !== undefined) throw new Error(error);
    return value;
  }
  /// Runs js, which does not answer because the page goes away.
  async leave(js) {
    const hello = this.hello();
    const respond = this.respond; this.respond = null;
    respond({js: js + '; return new Promise(() => {});'});
    this.version = await hello;
    return this.version;
  }
  reload() { return this.leave('location.reload()'); }
}
let last = Date.now();
const types = {'.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript',
  '.wasm': 'application/wasm', '.json': 'application/json'};
const server = createServer(async (q, r) => {
  last = Date.now();
  const url = new URL(q.url, 'http://x');
  if (q.method === 'POST') {
    let body = ''; for await (const part of q) body += part;
    const tab = tabs[url.searchParams.get('tab')], message = JSON.parse(body);
    if (!tab) return r.end('{}');
    tab.respond = x => r.writeHead(200, {'content-type': 'application/json'}).end(JSON.stringify(x));
    if (url.pathname === '/hello') { tab.version = message.version; tab.onHello?.(message.version); }
    else tab.onAnswer?.(message);
    return;
  }
  const path = url.pathname === '/' ? '/index.html' : url.pathname;
  try {
    const content = await readFile(join(deployed, path));
    if (deployed === newBuild && path === '/main.dart.wasm') wasm = true;
    r.writeHead(200, {'content-type': types[extname(path)] ?? 'application/octet-stream', 'cache-control': 'no-store',
      'cross-origin-opener-policy': 'same-origin', 'cross-origin-embedder-policy': 'require-corp'}).end(content);
  } catch { r.writeHead(404).end(); }
});
await new Promise(r => server.listen(0, '127.0.0.1', r));
const port = server.address().port, site = `http://localhost:${port}/`;

// ---- Browsers -------------------------------------------------------------

let running, profile, debugPort, openInFirefox;
const headless = browser === 'chrome' || browser === 'firefox';
async function start() {
  if (browser === 'chrome') return startChrome();
  debugPort = 9600 + Math.floor(Math.random() * 300);
  running = startFirefox(profile, `--remote-debugging-port=${debugPort}`, 'about:blank');
  openInFirefox = await connectFirefox(debugPort);
}
async function startChrome() {
  debugPort = 9600 + Math.floor(Math.random() * 300);
  if (await fetch(`http://127.0.0.1:${debugPort}/json/version`).catch(() => null)) return startChrome();
  running = spawn(process.env.CHROME ?? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    ['--headless=new', `--remote-debugging-port=${debugPort}`, `--user-data-dir=${profile}`, '--no-first-run',
      '--disable-background-timer-throttling', '--disable-renderer-backgrounding', 'about:blank'], {stdio: 'ignore'});
  for (;;) {
    const version = await fetch(`http://127.0.0.1:${debugPort}/json/version`).then(r => r.json()).catch(() => null);
    if (version) return;
    await sleep(100);
  }
}
async function openTab(id) {
  const tab = new Tab(id), hello = tab.hello(), url = `${site}?tab=${id}`;
  if (browser === 'firefox') await openInFirefox(url);
  else if (browser === 'safari') spawn('open', ['-g', '-a', 'Safari', url]);
  else if (browser === 'ios') execFileSync('xcrun', ['simctl', 'openurl', process.env.SIMULATOR ?? 'booted', url]);
  else if (browser === 'android') {
    execFileSync(adb, ['shell', `am start -a android.intent.action.VIEW -n com.android.chrome/com.google.android.apps.chrome.Main --ez create_new_tab true -d '${url}'`]);
  } else {
    const {webSocketDebuggerUrl} = await (await fetch(`http://127.0.0.1:${debugPort}/json/version`)).json();
    const socket = new WebSocket(webSocketDebuggerUrl);
    await new Promise(r => socket.onopen = r);
    socket.send(JSON.stringify({id: 1, method: 'Target.createTarget', params: {url}}));
    socket.onmessage = () => socket.close();
  }
  await hello;
  return tab;
}

// ---- Checks ---------------------------------------------------------------

const results = [];
let failed = 0;
async function scenario(name, run) {
  let note = '';
  try {
    note = await run() ?? '';
    results.push(`- ok: ${name}${note && ` (${note})`}`);
  } catch (e) {
    failed++;
    results.push(`- FAILED: ${name}: ${e.message}`);
  }
  if (process.env.VERBOSE) console.error(results.at(-1));
}
const sorted = x => x && typeof x === 'object' && !Array.isArray(x)
  ? Object.fromEntries(Object.keys(x).sort().map(k => [k, sorted(x[k])])) : x;
function equal(actual, expected, what = 'data') {
  const [a, b] = [sorted(actual), sorted(expected)].map(x => JSON.stringify(x));
  if (a !== b) throw new Error(`${what}: expected ${b.slice(0, 300)}, got ${a?.slice(0, 300)}`);
}
const q = JSON.stringify;
const open = (tab, name, access) => tab.ask(`await app.open(${q(name)}, ${q(access)})`);
const set = (tab, name, values) => tab.ask(`app.set(${q(name)}, ${q(q(values))}); await app.flush(${q(name)})`);
const dump = async (tab, name) => JSON.parse(await tab.ask(`return app.dump(${q(name)})`));
const deploy = async (build, ...reload) => {
  deployed = build;
  for (const tab of reload) await tab.reload();
};
const data = {
  text: 'سلام "quoted" \\ \n 😀', number: 1.5, whole: 2.0, big: 9007199254740991, negative: -0.001,
  yes: true, nothing: null, list: [1, 'two', {three: [3]}], map: {a: {b: {c: 'd'}}}, 'key "with" \\ quotes': 1, '': 'empty key',
};
const record = i => ({id: i, ref: ((i * 2654435761) % 4294967296).toString(16), customer: `Customer ${i % 700}`,
  email: `user${(i * 7919) % 100000}@example.com`, paid: i % 3 === 0, created: 1700000000000 + i * 1234567});
const records = n => Object.fromEntries(Array.from({length: n}, (_, i) => [`record${i}`, record(i)]));

const watch = setInterval(() => {
  if (Date.now() - last < 40000) return;
  last = Date.now();
  for (const tab of Object.values(tabs)) tab.fail?.(new Error('no answer for 40 s'));
}, 1000);
const stop = () => { if (running) running.kill(); };
process.on('exit', stop);
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => process.exit(1));

// ---- Scenarios ------------------------------------------------------------

if (headless) {
  profile = browser === 'firefox' ? await newProfile() : await mkdtemp(join(tmpdir(), 'upgrade-'));
  await start();
}
if (browser === 'android') execFileSync(adb, ['reverse', `tcp:${port}`, `tcp:${port}`]);
const a = await openTab('a');
const oldVersion = a.version;
await a.ask('await clearAll()');
const agent = await a.ask('return navigator.userAgent');

const accesses = {key: 'key', password: 'password', plain: 'none', 'password, then key too': 'password'};
for (const [name, access] of Object.entries(accesses)) {
  await open(a, name, access); await set(a, name, data); await a.ask(`await app.close(${q(name)})`);
}
await open(a, 'OrcaSecureStorage', 'key'); await set(a, 'OrcaSecureStorage', data);
// Close to what fits for 2.7.1.
await open(a, 'large', 'key'); await set(a, 'large', records(11000));
const before = await a.ask(`return Object.fromEntries(Array.from(localStorage, (_, i) => localStorage.key(i)).map(k => [k, localStorage.getItem(k)]))`);
await deploy(newBuild, a);
if (a.version !== 'new') throw new Error('the new version was not loaded');

for (const [name, access] of [...Object.entries(accesses), ['OrcaSecureStorage', 'key']]) {
  await scenario(`${name}: everything is there, stays there, and the old value is untouched`, async () => {
    const now = name === 'password, then key too' ? 'password and key' : access;
    await open(a, name, now);
    equal(await dump(a, name), data);
    await set(a, name, {added: 1});
    await a.reload();
    await open(a, name, now.includes('key') ? 'key' : now);
    equal(await dump(a, name), {...data, added: 1});
    if (!before[name]) throw new Error('no old value to compare with');
    equal(await a.ask(`return [await moved(${q(name)}), localStorage.getItem(${q(name)})]`), [true, before[name]], 'storage');
  });
}

await scenario('11,000 records', async () => {
  const {ms, stall} = await a.ask(`return timed(() => app.open('large', 'key'))`);
  equal(await dump(a, 'large'), records(11000));
  await a.reload();
  const again = await a.ask(`return timed(() => app.open('large', 'key'))`);
  equal(await dump(a, 'large'), records(11000));
  await a.ask(`await app.close('large'); await app.delete('large')`);
  return `${(before.large.length / 1e6).toFixed(1)} MB; moved in ${Math.round(ms)} ms, page blocked for ${Math.round(stall)} ms at most; opened again in ${Math.round(again.ms)} ms`;
});

await scenario('back to the old version for a while, then merged', async () => {
  await deploy(oldBuild, a);
  await open(a, 'key', 'key');
  equal(await dump(a, 'key'), data, 'in the old version');
  await set(a, 'key', {number: 'old version', 'only old': 1});
  await a.ask(`app.remove('key', 'yes'); await app.flush('key')`);
  await deploy(newBuild, a);
  await open(a, 'key', 'key');
  const {yes, ...rest} = data;
  equal(await dump(a, 'key'), {...rest, added: 1, number: 'old version', 'only old': 1});
});

let b;
await scenario('a tab with the old version stays open during the update', async () => {
  await deploy(oldBuild, a);
  await open(a, 'open tab', 'key'); await set(a, 'open tab', {same: 1, old: 1, gone: 1, both: 1, ours: 1});
  await deploy(newBuild);
  b = await openTab('b');
  equal([a.version, b.version], [oldVersion, 'new'], 'versions');
  await open(b, 'open tab', 'key');
  equal(await dump(b, 'open tab'), {same: 1, old: 1, gone: 1, both: 1, ours: 1});
  await set(b, 'open tab', {both: 'new', added: 'new'});
  await b.ask(`app.remove('open tab', 'ours'); await app.flush('open tab')`);
  await set(a, 'open tab', {old: 2, both: 'old', 'added there': 1});
  await a.ask(`app.remove('open tab', 'gone'); await app.flush('open tab')`);
  await sleep(500);
  const merged = {same: 1, old: 2, both: 'new', added: 'new', 'added there': 1};
  equal(await dump(b, 'open tab'), merged, 'in the new tab, without a reload');
  const heard = JSON.parse(await b.ask(`return app.heard('open tab')`));
  for (const key of ['old', 'gone', 'added there']) if (!heard.includes(key)) throw new Error(`listener not told about ${key}`);
  await a.reload();
  await open(a, 'open tab', 'key');
  equal(await dump(a, 'open tab'), merged, 'in the old tab after its reload');
});

await scenario('both tabs writing at the same time, one on each version', async () => {
  await deploy(oldBuild, a);
  await open(a, 'busy', 'key'); await set(a, 'busy', {start: 1});
  await deploy(newBuild);
  await open(b, 'busy', 'key');
  const write = p => `for (let i = 0; i < 100; i++) { app.set('busy', JSON.stringify({['${p}' + i]: i})); await app.flush('busy'); }`;
  await Promise.all([a.ask(write('old')), b.ask(write('new'))]);
  await sleep(500);
  await a.reload(); await open(a, 'busy', 'key');
  const count = Object.keys(await dump(a, 'busy')).length;
  if (count !== 201) throw new Error(`${count} of 201 values`);
});

await scenario('erased while a tab has the old version: does not come back', async () => {
  await deploy(oldBuild, a);
  await open(a, 'erased', 'key'); await set(a, 'erased', {secret: 1});
  await deploy(newBuild);
  await open(b, 'erased', 'key');
  await b.ask(`app.erase('erased'); await app.flush('erased')`);
  equal(await a.ask(`return localStorage.getItem('erased')`), null, 'old value');
  await set(a, 'erased', {more: 1});
  await sleep(300);
  equal(await dump(b, 'erased'), {}, 'in the new tab');
  await a.reload(); await open(a, 'erased', 'key');
  equal(await dump(a, 'erased'), {}, 'after the old tab was reloaded');
});

await scenario('two tabs updated at the same time', async () => {
  await deploy(oldBuild, a, b);
  await open(a, 'twice', 'password'); await set(a, 'twice', data); await a.ask(`await app.close('twice')`);
  deployed = newBuild;
  await Promise.all([a.reload(), b.reload()]);
  await Promise.all([a, b].map(async tab => {
    await open(tab, 'twice', 'password');
    await set(tab, 'twice', {[tab.id]: 1});
  }));
  await sleep(300);
  for (const tab of [a, b]) equal(await dump(tab, 'twice'), {...data, a: 1, b: 1});
});

await scenario('the page is closed at any moment during the move', async () => {
  const n = 40, content = records(11000);
  // Room for a large one: the longer the move takes, the more can go wrong.
  await deploy(oldBuild, a, b);
  await a.ask('await clearAll()');
  await open(a, 'cut', 'key'); await set(a, 'cut', content);
  const old = await a.ask(`return localStorage.cut`);
  await deploy(newBuild, a);
  const uncut = await a.ask(`return (await timed(() => app.open('cut', 'key'))).ms`);
  let already = 0;
  for (let i = 0; i < n; i++) {
    // As before the update: only the old value.
    await a.reload();
    await a.ask(`localStorage.removeItem('cut.idb');
      await new Promise(r => { const q = indexedDB.deleteDatabase('orca_secure_storage'); q.onsuccess = r; })`);
    // Further than the move took: with a new database it takes a little longer.
    const delay = 1.6 * uncut * i / n;
    await a.leave(`app.open('cut', 'key'); const end = performance.now() + ${delay};
      const c = new MessageChannel();
      c.port1.onmessage = () => performance.now() < end ? c.port2.postMessage(0) : location.reload();
      c.port2.postMessage(0)`);
    if (await a.ask(`return moved('cut')`)) already++;
    await open(a, 'cut', 'key');
    equal(await dump(a, 'cut'), content, `cut after ${delay.toFixed(1)} ms`);
    equal(await a.ask(`return localStorage.cut === ${q(old.slice(0, 60))} + localStorage.cut.slice(60) && localStorage.cut.length`), old.length, 'old value');
  }
  if (already === 0 || already === n) throw new Error(`not tested: ${already} of ${n} were stored`);
  return `${n} times: ${n - already} before the data was stored, ${already} after`;
});

await scenario('the page is closed at any moment while a moved container opens', async () => {
  const n = 40, content = records(11000);
  await a.reload();
  const uncut = await a.ask(`return (await timed(() => app.open('cut', 'key'))).ms`);
  for (let i = 0; i < n; i++) {
    await a.reload();
    const delay = 1.6 * uncut * i / n;
    await a.leave(`app.open('cut', 'key'); const end = performance.now() + ${delay};
      const c = new MessageChannel();
      c.port1.onmessage = () => performance.now() < end ? c.port2.postMessage(0) : location.reload();
      c.port2.postMessage(0)`);
    await open(a, 'cut', 'key');
    equal(await dump(a, 'cut'), content, `closed after ${delay.toFixed(1)} ms`);
  }
  return `${n} times`;
});

if (headless) {
  await scenario('the browser is killed right after a flush', async () => {
    await deploy(oldBuild, a);
    await open(a, 'killed', 'key'); await set(a, 'killed', data);
    await sleep(6000); // localStorage is written to disk a little later
    await deploy(newBuild, a);
    await open(a, 'killed', 'key');
    await set(a, 'killed', {after: 1});
    const exited = new Promise(r => running.on('exit', r));
    running.kill('SIGKILL'); await exited;
    await start();
    const c = await openTab('c');
    await open(c, 'killed', 'key');
    equal(await dump(c, 'killed'), {...data, after: 1});
    await c.ask('await clearAll()');
  });
} else {
  await a.ask('await clearAll()');
}

for (const tab of Object.values(tabs)) tab.respond?.({});
console.log(`\n### ${oldVersion} → ${wasm ? 'new, Wasm' : 'new, JS'}\n\n${agent}\n\n${results.join('\n')}`);
clearInterval(watch);
await sleep(300);
if (running) {
  const exited = new Promise(r => running.on('exit', r));
  running.kill(); await exited;
  await rm(profile, {recursive: true, force: true, maxRetries: 5}).catch(() => {});
}
if (browser === 'android') execFileSync(adb, ['reverse', '--remove', `tcp:${port}`]);
process.exit(failed ? 1 : 0);
