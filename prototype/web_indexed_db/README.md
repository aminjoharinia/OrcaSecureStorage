# IndexedDB prototype

Web storage in IndexedDB as an encrypted snapshot plus a log of encrypted
changes, the design of the native `.oss` and `.osslog` files. A prototype: the
published package does not use it, and it does not read or convert
`localStorage` data.

- A change appends a small record to the log.
- The log is folded into a new snapshot when it is larger than the snapshot
  (and 64 KB). This runs in the background; saves do not wait for it, and
  records written meanwhile stay valid.
- Snapshots are stored in pieces of about 256 KB of JSON, each compressed and
  encrypted by itself. An encrypted manifest lists their fingerprints, so a
  piece cannot be swapped or left out. Unlike the native files, a snapshot is
  therefore not one `.oss` document.
- Long work (folding, opening, `importAll`) pauses every 6 ms.
- Each save checks in its transaction that no other tab saved first. If one
  did, its changes are taken over and the save is tried again, so tabs need no
  lock. A `BroadcastChannel` tells the other tabs to read what is new.
- An erase writes a new snapshot, so the old data leaves the database.

## Run it

```bash
flutter test --platform chrome
```

```bash
flutter build web --no-web-resources-cdn && node tool/bench.mjs build/web "Chrome, JS" chrome
```

`safari` instead of `chrome` opens a tab in Safari; keep it in front. `firefox`
is there but has never been run.

## Results

2026-12-26, Apple M4 Pro, release builds, one run each. Records of about 190
bytes of JSON with random values, encrypted with an `encryptionKey`.

- In brackets: the longest the UI thread was busy, in ms.
- "One change" is a write and a `flush`, the average of 30 (5 for `localStorage`
  from 100,000 records).
- "Import" uses `writeAll`, which has to check every value before it returns;
  `importAll` checks them in steps.
- "Stored" is characters for `localStorage`, bytes for IndexedDB.

### Chrome 159, JS

| Records | Storage | Import ms | One change ms | Stall during a fold ms | Open ms | Stored |
|---|---|---|---|---|---|---|
| 1,000 | localStorage | 8.8 (3.2) | 3.3 (2.8) | - | 3.5 (1.5) | 0.05 MB |
| 1,000 | IndexedDB | 16 (11) | 0.5 (1.9) | 2.7 | 14 (3.5) | 0.04 MB |
| 1,000 | IndexedDB, importAll | 11 (3.9) | 0.4 (0.7) | 3.2 | 11 (2.3) | 0.04 MB |
| 10,000 | localStorage | 60 (21) | 33 (23) | - | 11 (3.9) | 0.52 MB |
| 10,000 | IndexedDB | 39 (16) | 0.3 (0.7) | 6.5 | 14 (3.0) | 0.39 MB |
| 10,000 | IndexedDB, importAll | 42 (6.2) | 0.3 (0.8) | 7.6 | 16 (2.6) | 0.39 MB |
| 100,000 | localStorage | 575 (261) | 464 (316) | - | 98 (38) | 5.17 MB |
| 100,000 | IndexedDB | 488 (142) | 0.2 (0.6) | 9.1 | 145 (23) | 3.92 MB |
| 100,000 | IndexedDB, importAll | 496 (18) | 0.2 (0.6) | 8.8 | 131 (5.4) | 3.92 MB |
| 250,000 | localStorage | fails: storage full | - | - | - | - |
| 250,000 | IndexedDB | 1274 (353) | 0.3 (0.6) | 17 | 408 (81) | 9.79 MB |
| 250,000 | IndexedDB, importAll | 1272 (38) | 0.2 (0.6) | 15 | 362 (62) | 9.79 MB |

- localStorage: 0 of 10 writes kept when the page is reloaded right after them
- localStorage, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 0.7 ms per write, slowest 3.7
- IndexedDB: 10 of 10 writes kept when the page is reloaded right after them
- IndexedDB, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 0.3 ms per write, slowest 74

### Chrome 159, Wasm

| Records | Storage | Import ms | One change ms | Stall during a fold ms | Open ms | Stored |
|---|---|---|---|---|---|---|
| 1,000 | localStorage | 20 (9.2) | 3.9 (3.6) | - | 9.9 (2.9) | 0.05 MB |
| 1,000 | IndexedDB | 12 (6.1) | 0.4 (1.3) | 3.7 | 13 (5.1) | 0.04 MB |
| 1,000 | IndexedDB, importAll | 15 (6.0) | 0.5 (0.7) | 3.7 | 11 (4.5) | 0.04 MB |
| 10,000 | localStorage | 65 (23) | 34 (32) | - | 26 (12) | 0.52 MB |
| 10,000 | IndexedDB | 65 (33) | 0.2 (0.2) | 7.2 | 31 (7.5) | 0.39 MB |
| 10,000 | IndexedDB, importAll | 62 (6.8) | 0.2 (0.2) | 7.5 | 32 (7.8) | 0.39 MB |
| 100,000 | localStorage | 506 (243) | 367 (204) | - | 172 (77) | 5.17 MB |
| 100,000 | IndexedDB | 389 (125) | 0.2 (0.2) | 12 | 162 (7.0) | 3.92 MB |
| 100,000 | IndexedDB, importAll | 405 (7.9) | 0.2 (0.3) | 8.5 | 186 (27) | 3.92 MB |
| 250,000 | localStorage | fails: storage full | - | - | - | - |
| 250,000 | IndexedDB | 991 (308) | 0.2 (0.2) | 58 | 388 (9.0) | 9.79 MB |
| 250,000 | IndexedDB, importAll | 1031 (11) | 0.2 (0.3) | 13 | 371 (7.0) | 9.79 MB |

- localStorage: 0 of 10 writes kept when the page is reloaded right after them
- localStorage, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 0.7 ms per write, slowest 2.5
- IndexedDB: 10 of 10 writes kept when the page is reloaded right after them
- IndexedDB, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 0.3 ms per write, slowest 0.8

### Safari 27.3, JS

| Records | Storage | Import ms | One change ms | Stall during a fold ms | Open ms | Stored |
|---|---|---|---|---|---|---|
| 1,000 | localStorage | 10 (5.2) | 3.7 (2.1) | - | 4.4 (2.6) | 0.05 MB |
| 1,000 | IndexedDB | 9.6 (6.2) | 0.5 (1.4) | 3.3 | 5.4 (1.5) | 0.04 MB |
| 1,000 | IndexedDB, importAll | 12 (5.1) | 0.6 (0.8) | 3.1 | 12 (2.3) | 0.04 MB |
| 10,000 | localStorage | 53 (20) | 28 (31) | - | 18 (10) | 0.54 MB |
| 10,000 | IndexedDB | 41 (14) | 0.5 (0.8) | 13 | 30 (6.4) | 0.41 MB |
| 10,000 | IndexedDB, importAll | 40 (14) | 0.5 (0.7) | 13 | 31 (6.3) | 0.41 MB |
| 100,000 | localStorage | fails: storage full | - | - | - | - |
| 100,000 | IndexedDB | 330 (97) | 0.4 (0.6) | 18 | 120 (6.2) | 4.12 MB |
| 100,000 | IndexedDB, importAll | 321 (16) | 0.4 (0.7) | 17 | 131 (14) | 4.12 MB |
| 250,000 | localStorage | fails: storage full | - | - | - | - |
| 250,000 | IndexedDB | 800 (239) | 0.4 (0.6) | 25 | 348 (13) | 10.30 MB |
| 250,000 | IndexedDB, importAll | 804 (40) | 0.4 (0.7) | 22 | 347 (25) | 10.30 MB |

- localStorage: 0 of 10 writes kept when the page is reloaded right after them
- localStorage, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 1.3 ms per write, slowest 4.8
- IndexedDB: 10 of 10 writes kept when the page is reloaded right after them
- IndexedDB, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 0.4 ms per write, slowest 115

### Safari 27.3, Wasm

| Records | Storage | Import ms | One change ms | Stall during a fold ms | Open ms | Stored |
|---|---|---|---|---|---|---|
| 1,000 | localStorage | 19 (8.6) | 3.8 (3.5) | - | 11 (5.5) | 0.05 MB |
| 1,000 | IndexedDB | 15 (5.1) | 0.7 (2.1) | 4.7 | 13 (3.1) | 0.04 MB |
| 1,000 | IndexedDB, importAll | 13 (4.5) | 0.7 (0.9) | 3.0 | 15 (3.2) | 0.04 MB |
| 10,000 | localStorage | 50 (17) | 28 (30) | - | 21 (11) | 0.54 MB |
| 10,000 | IndexedDB | 43 (15) | 0.5 (0.7) | 14 | 24 (4.4) | 0.41 MB |
| 10,000 | IndexedDB, importAll | 45 (15) | 0.5 (0.7) | 14 | 24 (4.3) | 0.41 MB |
| 100,000 | localStorage | fails: storage full | - | - | - | - |
| 100,000 | IndexedDB | 332 (88) | 0.4 (0.7) | 16 | 122 (4.5) | 4.12 MB |
| 100,000 | IndexedDB, importAll | 316 (16) | 0.4 (0.7) | 18 | 124 (4.9) | 4.12 MB |
| 250,000 | localStorage | fails: storage full | - | - | - | - |
| 250,000 | IndexedDB | 847 (265) | 0.5 (0.6) | 55 | 366 (29) | 10.30 MB |
| 250,000 | IndexedDB, importAll | 940 (51) | 0.5 (0.8) | 45 | 355 (27) | 10.30 MB |

- localStorage: 0 of 10 writes kept when the page is reloaded right after them
- localStorage, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 1.2 ms per write, slowest 5.6
- IndexedDB: 10 of 10 writes kept when the page is reloaded right after them
- IndexedDB, two tabs writing at once: 600 of 600 writes stored; the tabs saw 600 and 600; 0.4 ms per write, slowest 118

## Before splitting up the work

Longest UI stall in ms at 250,000 records (Chrome, JS), first version against
this one: import 1,061, now 353 with `writeAll` and 38 with `importAll`;
opening 186, now 62 to 81. Folding rewrote the whole container during a save,
like an import; it now stalls 17 at most.

## Not solved yet

- Stalls of 20 to 80 ms remain at 250,000 records.
- With two tabs writing, single IndexedDB saves took up to about 120 ms.
- Not measured: Firefox, phones, slower computers.
- Missing for real use: migration, `save()` for values changed in place, setting
  unreadable data aside, a fallback where IndexedDB is unavailable.
