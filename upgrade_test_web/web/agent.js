// Runs what tool/upgrade.mjs asks this tab to do. The tab asks for it, so no
// remote control of the browser is needed.
const tab = new URLSearchParams(location.search).get('tab') ?? 'a';
let asked = 0;
const send = (path, body) => fetch(`${path}?tab=${tab}&n=${asked++}&t=${performance.timeOrigin}`,
  {method: 'POST', body: JSON.stringify(body)}).then(r => r.json());
const same = (a, b) => JSON.stringify(sorted(a)) === JSON.stringify(sorted(b));
const sorted = x => x && typeof x === 'object' && !Array.isArray(x)
  ? Object.fromEntries(Object.keys(x).sort().map(k => [k, sorted(x[k])])) : x;

// What IndexedDB has for a container, without creating the database.
async function moved(name) {
  if (!(await indexedDB.databases()).some(d => d.name === 'orca_secure_storage')) return false;
  const db = await new Promise((ok, no) => {
    const r = indexedDB.open('orca_secure_storage'); r.onsuccess = () => ok(r.result); r.onerror = no;
  });
  const head = await new Promise(ok => {
    const r = db.transaction('heads').objectStore('heads').get(name); r.onsuccess = () => ok(r.result);
  });
  db.close();
  return head !== undefined;
}
// Time of f and the longest the page was blocked meanwhile.
async function timed(f) {
  const c = new MessageChannel(); let last = performance.now(), stall = 0, on = true;
  c.port1.onmessage = () => { const n = performance.now(); stall = Math.max(stall, n - last); last = n; if (on) c.port2.postMessage(0); };
  c.port2.postMessage(0);
  const start = performance.now(); await f(); const ms = performance.now() - start;
  await new Promise(r => setTimeout(r)); on = false;
  return {ms, stall};
}
async function clearAll() {
  localStorage.clear(); 
  await new Promise(r => { const q = indexedDB.deleteDatabase('orca_secure_storage'); q.onsuccess = q.onerror = q.onblocked = r; });
}

(async () => {
  while (typeof app === 'undefined') await new Promise(r => setTimeout(r, 10));
  let next = await send('/hello', {version: app.version});
  while (next.js !== undefined) {
    let answer;
    try {
      answer = {value: await (new Function(`return (async () => {${next.js}})()`))()};
    } catch (e) {
      answer = {error: String(e?.message ?? e)};
    }
    next = await send('/answer', answer);
  }
  document.body.textContent = 'Done. You can close this tab.';
})();
