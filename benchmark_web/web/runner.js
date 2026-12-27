// Runs the jobs that tool/bench.mjs serves, one page load each, and reports
// back. No remote control, so it runs in any browser.
const query = new URLSearchParams(location.search);
const call = (path, body) =>
  fetch(path, body ? {method: 'POST', body: JSON.stringify(body)} : {}).then(r => r.json());
const task = () => new Promise(r => { const c = new MessageChannel(); c.port1.onmessage = r; c.port2.postMessage(0); });
const idb = query.get('storage') === 'idb';

// What the library noted about the stored container (see _Head).
const head = () => new Promise((resolve, reject) => {
  const open = indexedDB.open('orca_secure_storage');
  open.onerror = () => reject(open.error);
  open.onsuccess = () => {
    const get = open.result.transaction('heads').objectStore('heads').get('bench');
    get.onsuccess = () => { open.result.close(); resolve(get.result); };
  };
});
const storedBytes = async () => {
  if (!idb) return localStorage.getItem('bench').length;
  const h = await head();
  return h.snapshotBytes + h.logBytes;
};

// Time of f, and the longest the UI thread was busy during it.
async function measure(f) {
  await new Promise(r => setTimeout(r, 30));
  const c = new MessageChannel();
  let last = performance.now(), stall = 0, on = true;
  const tick = () => { const n = performance.now(); stall = Math.max(stall, n - last); last = n; };
  c.port1.onmessage = () => { tick(); if (on) c.port2.postMessage(0); };
  c.port2.postMessage(0);
  const start = performance.now();
  let error;
  try { await f(); } catch (e) { error = String(e); }
  const ms = performance.now() - start;
  await task(); await task();
  on = false;
  return {ms, stall, error};
}

async function clear() {
  localStorage.clear();
  await new Promise(r => {
    const q = indexedDB.deleteDatabase('orca_secure_storage');
    q.onsuccess = q.onerror = q.onblocked = r;
  });
}

const phases = {
  async start() { await clear(); },

  async fill({size}) {
    await bench.open();
    const result = {fill: await measure(bench.fill(size))};
    if (result.fill.error) { await clear(); return result; }
    result.bytes = await storedBytes();
    // Some browsers round the clock to 1 ms: time many, not each.
    const n = size > 10000 && !idb ? 5 : 30;
    const all = await measure(async () => { for (let i = 0; i < n; i++) await bench.update(i * 7); });
    result.update = {ms: all.ms / n, stall: all.stall};
    result.save = await measure(() => bench.saveAll());
    if (idb) {
      // Until the log has been folded; stall while that goes on.
      const before = (await head()).base, step = Math.min(500, size / 20);
      result.fold = await measure(async () => {
        for (let i = 0; i < 400; i++) {
          await bench.updateMany((i * step) % (size - step), step);
          await task();
          if ((await head()).base !== before) break;
        }
      });
      result.folded = (await head()).base !== before;
    }
    await bench.close();
    return result;
  },

  async reopen() {
    const open = await measure(() => bench.open());
    const length = bench.length();
    await bench.close();
    await clear();
    return {open, length};
  },

  // A write directly followed by a reload, without a flush.
  async reload({trials}) {
    await bench.open();
    const i = +(sessionStorage.i ?? 0);
    if (i === 0) await bench.fill(10000)();
    if (i < trials) {
      sessionStorage.i = i + 1;
      bench.put('last' + i);
      setTimeout(() => location.reload());
      return new Promise(() => {});
    }
    delete sessionStorage.i;
    const kept = Array.from({length: trials}, (_, k) => bench.has('last' + k)).filter(x => x).length;
    await bench.close();
    await clear();
    return {kept};
  },

  // Two tabs writing as fast as they can. The server opens the second one.
  async tabs({writes}) {
    const me = query.get('tab') ?? 'a';
    if (me === 'a') await call('/second?' + new URLSearchParams({...Object.fromEntries(query), tab: 'b'}));
    await bench.open();
    await call('/meet?ready&tab=' + me);
    const times = [];
    for (let i = 0; i < writes; i++) {
      const start = performance.now();
      bench.put(me + i);
      await bench.flush();
      times.push(performance.now() - start);
    }
    times.sort((x, y) => x - y);
    await call('/meet?written&tab=' + me);
    await new Promise(r => setTimeout(r, 1500));
    const seen = bench.length();
    await bench.close();
    await call('/meet?closed&' + me + '=' + seen);
    if (me === 'b') { document.body.textContent = 'Done. You can close this tab.'; window.close(); return new Promise(() => {}); }
    await bench.open();
    const stored = bench.length();
    await bench.close();
    await clear();
    return {stored, median: times[writes >> 1], slowest: times[writes - 1]};
  },
};

(async () => {
  if (!query.has('phase')) return;
  document.title = 'Storage benchmark: ' + query.get('phase');
  while (typeof bench === 'undefined') await new Promise(r => setTimeout(r, 20));
  await new Promise(r => setTimeout(r, 200)); // let the page settle
  let result;
  try {
    result = await phases[query.get('phase')](JSON.parse(query.get('args') ?? '{}'));
  } catch (e) {
    result = {error: String(e?.stack ?? e)};
  }
  const next = await call('/report', {...result, tab: query.get('tab'), visible: document.visibilityState});
  if (next.url) location.replace(next.url);
  else document.body.textContent = 'Benchmark finished. You can close this tab.';
})();
