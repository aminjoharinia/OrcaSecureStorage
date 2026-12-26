// Usage: node tool/bench.mjs <build dir> <label> <chrome|firefox|safari> [largest size]
// Compares both storages in a browser: Chrome and Firefox headless with a
// fresh profile, Safari in a new tab of the running app (keep it in front).
import {spawn} from 'node:child_process';
import {createServer} from 'node:http';
import {readFile, mkdtemp, rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join, extname} from 'node:path';

const [dir, label, browser, largest = '250000'] = process.argv.slice(2);
const sizes = [1000, 10000, 100000, 250000].filter(s => s <= +largest);
const apps = {
  chrome: process.env.CHROME ?? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  firefox: process.env.FIREFOX ?? '/Applications/Firefox.app/Contents/MacOS/firefox',
};

const jobs = [{phase: 'start', storage: 'idb'}];
const started = Date.now();
for (const size of sizes) {
  for (const [name, storage, split] of [['localStorage', 'local', false], ['IndexedDB', 'idb', false],
    ['IndexedDB, importAll', 'idb', true]]) {
    jobs.push({phase: 'fill', storage, name, size, args: {size, split}}, {phase: 'reopen', storage, name, size});
  }
}
for (const storage of ['local', 'idb']) {
  jobs.push({phase: 'reload', storage, args: {trials: 10}}, {phase: 'tabs', storage, args: {writes: 300}});
}

const f = x => x < 10 ? x.toFixed(1) : String(Math.round(x));
const cell = m => m ? `${f(m.ms)} (${f(m.stall)})` : '-';
const rows = [], notes = [];
let current = -1, meeting = [], seen = {}, finish, last = Date.now();
const finished = new Promise(r => finish = r);

const urlOf = job => `/?${new URLSearchParams({phase: job.phase, storage: job.storage, args: JSON.stringify(job.args ?? {})})}`;

function report(result) {
  const job = jobs[current];
  if (!job) return {};
  if (result.tab === 'b') { notes.push(`!! second tab: ${result.error}`); return {}; }
  if (result.error) notes.push(`!! ${job.phase} ${job.name ?? job.storage} ${job.size ?? ''}: ${result.error}`);
  if (result.visible !== 'visible' && job.phase !== 'tabs') notes.push(`!! ${job.phase} ${job.storage}: the page was not visible`);
  if (job.phase === 'fill') rows.push({...job, ...result});
  if (job.phase === 'reopen' && !result.error) {
    Object.assign(rows.at(-1), {open: result.open});
    if (result.length !== job.size) notes.push(`!! ${job.name} ${job.size}: ${result.length} records after reopening`);
  }
  const name = job.storage === 'idb' ? 'IndexedDB' : 'localStorage';
  if (job.phase === 'reload') notes.push(`- ${name}: ${result.kept} of 10 writes kept when the page is reloaded right after them`);
  if (job.phase === 'tabs') notes.push(`- ${name}, two tabs writing at once: ${result.stored} of 600 writes stored; the tabs saw ${seen.a} and ${seen.b}; ${f(result.median)} ms per write, slowest ${f(result.slowest)}`);
  // Nothing to reopen after a failed import.
  if (job.phase === 'fill' && (result.fill?.error || result.error)) current++;
  if (process.env.VERBOSE) console.error(((Date.now() - started) / 1000).toFixed(1), job.phase, job.name ?? job.storage);
  const next = jobs[++current];
  if (!next) finish();
  return next ? {url: urlOf(next)} : {};
}

const types = {'.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript',
  '.wasm': 'application/wasm', '.json': 'application/json'};
const server = createServer(async (q, r) => {
  last = Date.now();
  const url = new URL(q.url, 'http://x');
  const json = x => r.writeHead(200, {'content-type': 'application/json', 'cache-control': 'no-store'}).end(JSON.stringify(x));
  if (url.pathname === '/report') {
    let body = '';
    for await (const part of q) body += part;
    return json(report(JSON.parse(body)));
  }
  if (url.pathname === '/second') { launch(`${site}/${url.search}`, true); return json({}); }
  if (url.pathname === '/meet') {
    for (const tab of ['a', 'b']) if (url.searchParams.has(tab)) seen[tab] = url.searchParams.get(tab);
    meeting.push(json);
    if (meeting.length === 2) { const both = meeting; meeting = []; both.forEach(go => go({})); }
    return;
  }
  const path = url.pathname === '/' ? '/index.html' : url.pathname;
  try {
    const body = await readFile(join(dir, path));
    r.writeHead(200, {'content-type': types[extname(path)] ?? 'application/octet-stream', 'cache-control': 'no-store',
      // Isolated pages get a more precise clock.
      'cross-origin-opener-policy': 'same-origin', 'cross-origin-embedder-policy': 'require-corp'});
    r.end(body);
  } catch { r.writeHead(404).end(); }
});
await new Promise(r => server.listen(0, '127.0.0.1', r));
const site = `http://localhost:${server.address().port}`;

async function newChromeTab(url) {
  let version;
  while (!version) {
    version = await fetch('http://127.0.0.1:9560/json/version').then(r => r.json()).catch(() => null);
    if (!version) await new Promise(r => setTimeout(r, 100));
  }
  const {webSocketDebuggerUrl} = version;
  const socket = new WebSocket(webSocketDebuggerUrl);
  await new Promise(r => socket.onopen = r);
  socket.send(JSON.stringify({id: 1, method: 'Target.createTarget', params: {url}}));
  socket.onmessage = () => socket.close();
}

// A Chrome left over on this port would be measured instead of the new one.
if (browser === 'chrome' && await fetch('http://127.0.0.1:9560/json/version').catch(() => null)) {
  console.error('Port 9560 is in use, perhaps by a Chrome left over from an earlier run.');
  process.exit(1);
}
const profile = browser === 'safari' ? null : await mkdtemp(join(tmpdir(), 'idbbench-'));
let main;
function launch(url, second = false) {
  if (browser === 'safari') return spawn('open', ['-a', 'Safari', url]);
  if (browser === 'firefox') {
    const args = second ? ['-profile', profile, '-new-tab', url] : ['-headless', '-no-remote', '-profile', profile, url];
    return spawn(apps.firefox, args, {stdio: 'ignore'});
  }
  newChromeTab(url);
  if (second) return;
  return spawn(apps.chrome, ['--headless=new', '--remote-debugging-port=9560', `--user-data-dir=${profile}`,
    '--no-first-run', '--disable-background-timer-throttling', '--disable-renderer-backgrounding',
    '--disable-backgrounding-occluded-windows', 'about:blank'], {stdio: 'ignore'});
}
main = (current = 0, launch(site + urlOf(jobs[0])));
process.on('exit', () => { if (profile) main?.kill(); });
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => process.exit(1));
const watch = setInterval(() => {
  if (Date.now() - last < 45000) return;
  notes.push(`!! stopped: no answer for 45 s during ${JSON.stringify(jobs[current])}`);
  finish();
}, 1000);
await finished;
clearInterval(watch);
await new Promise(r => setTimeout(r, 300));

console.log(`\n## ${label}\n\n| Records | Storage | Import ms | One change ms | Stall during a fold ms | Open ms | Stored |`);
console.log('|---|---|---|---|---|---|---|');
for (const r of rows) {
  const failed = r.fill?.error;
  console.log(`| ${r.size.toLocaleString('en')} | ${r.name} | ${failed ? 'fails: ' + failed.slice(0, 45) : cell(r.fill)} | ${cell(r.update)} | ${r.fold ? (r.folded ? f(r.fold.stall) : 'no fold') : '-'} | ${cell(r.open)} | ${r.bytes ? (r.bytes / 1e6).toFixed(2) + ' MB' : '-'} |`);
}
console.log('\n' + notes.join('\n'));
if (profile) {
  const exited = new Promise(r => main.on('exit', r));
  main.kill();
  await exited;
  await rm(profile, {recursive: true, force: true, maxRetries: 5}).catch(() => {});
}
server.closeAllConnections();
server.close();
