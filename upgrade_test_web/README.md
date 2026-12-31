# Web upgrade test

Builds the same small app on an earlier version of the package and on this one,
serves one after the other from the same address, as an update of a web app
does, and checks the data in real browsers.

```bash
tool/build.sh 2.7.1 2.7.1 build/old
```

```bash
tool/build.sh new "{path: $(cd .. && pwd)}" build/new
```

```bash
node tool/upgrade.mjs build/old build/new chrome
```

`chrome` and `firefox` run without a window, with a fresh profile. `safari`
opens tabs in Safari, which can stay in the background. `ios` does so in the
iOS simulator that is running (`SIMULATOR=<its UDID>`). `android` uses Chrome on the device or
emulator that `adb` is connected to; keep the device unlocked with Chrome in
front, or Android pauses the page. It takes about four minutes on a phone.

## The package's web tests in Firefox

`flutter test` only starts Chrome. `tool/firefox.mjs` takes its place and opens
the tests in Firefox, also without a window. From the package's folder:

```bash
CHROME_EXECUTABLE="$PWD/upgrade_test_web/tool/firefox.mjs" flutter test --platform chrome test/web_storage_test.dart test/web_both_test.dart test/web_indexed_db_test.dart test/web_migration_test.dart
```

Not with `--wasm`: Flutter turns Wasm off in Firefox by default, and then even an
empty test never loads. The upgrade test turns it on (`web/index.html`).

## What is checked

- Containers with a key, a password, no encryption, a password and later a key,
  and the default container: all values are there, also after a reload, and the
  old value is untouched.
- 11,000 records, about 2 MB in `localStorage` (0.4 MB from 2.8, compressed).
- Going back to the old version, changing data there, and returning.
- A tab that keeps running the old version during the update: its changes
  appear in a new tab, both can write at the same time, and it cannot bring
  erased data back.
- Two tabs updated at the same time.
- The page reloaded at 40 moments during the move, and at 40 while the moved
  container opens.
- Chrome and Firefox on the Mac only: the browser killed right after a `flush`.

## Results, 2026-12-26 and 27

Apple M4 Pro. "Move" is the time to open and move the 11,000 records and, in
brackets, the longest the page was blocked, in ms (the first three Chrome runs
ran at once, the Firefox runs two at a time). "Interrupted" is how many of the 40 reloads came before /
after the data was stored in IndexedDB.

| Browser | Upgrade | Passed | Move | Interrupted |
|---|---|---|---|---|
| Chrome 159, Mac | 2.7.1 → new, JS | 13 of 13 | 53 (30) | 35 / 5 |
| Chrome 159, Mac | 2.7.1 → new, Wasm | 13 of 13 | 96 (40) | 22 / 18 |
| Chrome 159, Mac | unreleased 2.8 → new, JS | 13 of 13 | 47 (13) | 35 / 5 |
| Chrome 159, Mac | 2.8.0 → new, JS (2026-12-27) | 13 of 13 | 46 (13) | 34 / 6 |
| Chrome 159, Mac | 2.8.0 → new, JS (after the fixes of 2026-12-27) | 13 of 13 | 43 (13) | 21 / 19 |
| Firefox 162, Mac | 2.7.1 → new, JS | 13 of 13 | 68 (15) | 25 / 15 |
| Firefox 162, Mac | 2.7.1 → new, Wasm | 13 of 13 | 141 (27) | 25 / 15 |
| Firefox 162, Mac | 2.8.0 → new, JS | 13 of 13 | 65 (15) | 25 / 15 |
| Firefox 162, Mac | 2.8.0 → new, Wasm | 13 of 13 | 92 (20) | 25 / 15 |
| Safari 27.3, Mac | 2.7.1 → new, JS | 12 of 12 | 51 (14) | 27 / 13 |
| Safari 27.3, Mac | 2.7.1 → new, Wasm (probably ran as JS, see below) | 12 of 12 | 55 (15) | 27 / 13 |
| Chrome 145, Android emulator | 2.7.1 → new, JS | 12 of 12 | 182 (56) | 32 / 8 |
| Chrome 159, Galaxy S22 Ultra (Android 16) | 2.7.1 → new, JS | 12 of 12 | 195 (55) | 18 / 22 |
| Chrome 159, Galaxy S22 Ultra (Android 16) | 2.8.0 → new, JS | 12 of 12 | 164 (33) | 24 / 16 |
| Chrome 159, Galaxy S22 Ultra (Android 16) | 2.8.0 → new, Wasm | 12 of 12 | 185 (35) | 15 / 25 |

With the commit before the migration as the new version, 11 of the 13 fail.

The package's web tests pass in Firefox 162 too (JS).

### 2026-12-28, after the fix for interrupted opens

From 2.8.0. Before it, Safari failed: a page reloaded while it opened a
compressed container could leave that empty.

| Browser | New version | Passed | Move | Interrupted |
|---|---|---|---|---|
| Safari 27.3, Mac | JS, twice | 13 of 13 | 52 (20) | 15 / 25 |
| Safari 27.3, Mac | Wasm, twice | 13 of 13 | 154 (32) | 20 / 20 |
| Safari, iPhone 17 simulator (iOS 27.3) | JS | 13 of 13 | 63 (21) | 8 / 32 |
| Safari, iPhone 17 simulator (iOS 27.3) | Wasm | 13, in several runs | 85 (21) | 12 / 28 |
| Chrome 159, Mac | JS | 14 of 14 | 46 (17) | 19 / 21 |
| Firefox, Mac | JS | 14 of 14 | 66 (19) | 26 / 14 |
| Firefox, Mac | Wasm | 14 of 14 | 119 (37) | 25 / 15 |

In the simulator one run with Wasm does not get to the end: after some reloads
Safari refuses Flutter's renderer its memory (`new WebAssembly.Memory` in
`skwasm_heavy.js`) and the app does not start. Firefox takes about five
minutes, as it slows down the tab that is not in front.

### 2026-12-31, from 2.8.1, before 3.0.0

All four ran at once.

| Browser | New version | Passed | Move | Interrupted |
|---|---|---|---|---|
| Chrome 159, Mac | JS | 14 of 14 | 58 (29) | 21 / 19 |
| Chrome 159, Mac | Wasm | 14 of 14 | 68 (27) | 12 / 28 |
| Firefox 162, Mac | JS | 14 of 14 | 63 (14) | 25 / 15 |
| Firefox 162, Mac | Wasm | 14 of 14 | 107 (31) | 25 / 15 |

Safari was not run again; the library code is the same as on 2026-12-28.

Not tested: a real iPhone. In the runs of 2026-12-26, Flutter runs the JS of a Wasm build in Safari unless told otherwise,
which this test did not do or check at the time. The runs in Safari with Wasm and on
the Android emulator were made before one check was corrected: for the container named "key"
the old value was not compared. It was for the other four.
