# Web storage benchmark

Compares the package's two web storages, IndexedDB and `localStorage`, in
release builds in a real browser.

```bash
flutter build web --no-web-resources-cdn && node tool/bench.mjs build/web "Chrome, JS" chrome
```

`safari` instead of `chrome` opens a tab in Safari; keep it in front. `firefox`
is there but has never been run.

## Results

2026-12-26, Apple M4 Pro, one run. Records of about 190 bytes of JSON with
random values, encrypted with an `encryptionKey`.

- In brackets: the longest the UI thread was busy, in ms.
- "One change" is a write and a `flush`, the average of 30 (5 for `localStorage`
  from 100,000 records). "save()" is one value changed in place, `save` and
  `flush`.
- "Stored" is characters for `localStorage`, bytes for IndexedDB.

### Chrome 159, JS

| Records | Storage | Import ms | One change ms | save() ms | Stall during a fold ms | Open ms | Stored |
|---|---|---|---|---|---|---|---|
| 1,000 | localStorage | 14 (5.4) | 3.9 (6.4) | 3.5 (1.5) | - | 8.2 (4.2) | 0.05 MB |
| 1,000 | IndexedDB | 15 (6.9) | 0.7 (0.9) | 7.3 (4.6) | 2.1 | 11 (2.8) | 0.04 MB |
| 10,000 | localStorage | 69 (22) | 33 (23) | 37 (15) | - | 19 (8.5) | 0.52 MB |
| 10,000 | IndexedDB | 62 (14) | 0.7 (0.6) | 27 (8.0) | 4.8 | 24 (4.4) | 0.39 MB |
| 100,000 | localStorage | 586 (292) | 498 (354) | 464 (307) | - | 88 (38) | 5.17 MB |
| 100,000 | IndexedDB | 555 (149) | 0.6 (0.6) | 227 (7.2) | 11 | 120 (6.0) | 3.92 MB |
| 250,000 | localStorage | fails: storage full | - | - | - | - | - |
| 250,000 | IndexedDB | 1884 (733) | 0.7 (0.7) | 636 (31) | 8.4 | 342 (11) | 9.79 MB |

- localStorage: 0 of 10 writes kept when the page is reloaded right after them
- localStorage, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 0.8 ms per write, slowest 4.3
- IndexedDB: 10 of 10 writes kept when the page is reloaded right after them
- IndexedDB, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 0.5 ms per write, slowest 1.9

Not measured with this version of the code: Safari (the prototype before it
gave similar results there), Firefox, phones.
