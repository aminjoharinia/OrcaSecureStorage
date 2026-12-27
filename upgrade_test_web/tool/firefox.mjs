#!/usr/bin/env node
// Headless Firefox with a fresh profile: no window opens, and a Firefox that
// is already running is left alone.
//
// Imported by upgrade.mjs. Run by `flutter test`, which only knows Chrome, it
// takes Chrome's place, so that the web tests run in Firefox:
//   CHROME_EXECUTABLE="$PWD/upgrade_test_web/tool/firefox.mjs" flutter test --platform chrome test/web_both_test.dart
import {spawn} from 'node:child_process';
import {createServer} from 'node:http';
import {mkdtemp, rm, writeFile} from 'node:fs/promises';
import {realpathSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {fileURLToPath} from 'node:url';

const app = process.env.FIREFOX ?? '/Applications/Firefox.app/Contents/MacOS/firefox';

export async function newProfile() {
  const profile = await mkdtemp(join(tmpdir(), 'firefox-test-'));
  await writeFile(join(profile, 'user.js'), Object.entries({
    'app.update.enabled': false,
    'browser.aboutwelcome.enabled': false,
    'browser.sessionstore.resume_from_crash': false,
    'browser.shell.checkDefaultBrowser': false,
    'datareporting.policy.dataSubmissionEnabled': false,
    'toolkit.startup.max_resumed_crashes': -1,
    'toolkit.telemetry.reportingpolicy.firstRun': false,
    // Several tabs are used at once; only one can be in front.
    'dom.min_background_timeout_value': 4,
    'dom.timeout.enable_budget_timer_throttling': false,
  }).map(([k, v]) => `user_pref(${JSON.stringify(k)}, ${JSON.stringify(v)});\n`).join(''));
  return profile;
}

export const startFirefox = (profile, ...args) =>
  spawn(app, ['-headless', '-no-remote', '-profile', profile, ...args],
    {stdio: 'ignore', env: {...process.env, MOZ_HEADLESS: '1', MOZ_CRASHREPORTER_DISABLE: '1'}});

/// Stops [firefox], started above, and deletes its profile.
export async function stopFirefox(firefox, profile) {
  if (firefox.exitCode === null && firefox.signalCode === null) {
    const exited = new Promise(r => firefox.on('exit', r));
    firefox.kill();
    const force = setTimeout(() => firefox.kill('SIGKILL'), 5000);
    await exited;
    clearTimeout(force);
  }
  await rm(profile, {recursive: true, force: true, maxRetries: 10, retryDelay: 200}).catch(() => {});
}

/// Connects to a Firefox started with --remote-debugging-port. Returns what
/// opens a url in a new tab.
export async function connectFirefox(port) {
  let socket;
  for (let i = 0; !socket; i++) {
    socket = await new Promise(r => {
      const s = new WebSocket(`ws://127.0.0.1:${port}/session`);
      s.onopen = () => r(s);
      s.onerror = () => r(null);
    });
    if (!socket && i > 200) throw new Error('Firefox does not answer');
    if (!socket) await new Promise(r => setTimeout(r, 100));
  }
  let id = 0;
  const waiting = {};
  socket.onmessage = ({data}) => {
    const message = JSON.parse(data);
    waiting[message.id]?.(message);
  };
  const send = (method, params) => new Promise((ok, no) => {
    waiting[++id] = m => m.type === 'error' ? no(new Error(`${method}: ${m.message}`)) : ok(m.result);
    socket.send(JSON.stringify({id, method, params}));
  });
  await send('session.new', {capabilities: {}});
  return async url => {
    const {context} = await send('browsingContext.create', {type: 'tab'});
    await send('browsingContext.navigate', {context, url, wait: 'none'});
  };
}

async function asChrome(args) {
  if (args.includes('--version')) return console.log('Firefox, in place of Chrome');
  const port = +args.find(a => a.startsWith('--remote-debugging-port=')).split('=')[1];
  const url = args.findLast(a => /^https?:/.test(a));
  const profile = await newProfile();
  const firefox = startFirefox(profile, url);
  let stopping;
  const stop = () => stopping ??= stopFirefox(firefox, profile).then(() => process.exit(0));
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, stop);
  firefox.on('exit', stop);
  const parent = process.ppid;
  setInterval(() => { if (process.ppid !== parent) stop(); }, 500);
  // flutter only checks that this answers. Without tabs in the list it goes on
  // without the browser's console output.
  createServer((_, r) => r.writeHead(200, {'content-type': 'application/json'}).end('[]'))
    .listen(port, '127.0.0.1', () => console.error(`DevTools listening on ws://127.0.0.1:${port}/`));
}

if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  await asChrome(process.argv.slice(2));
}
