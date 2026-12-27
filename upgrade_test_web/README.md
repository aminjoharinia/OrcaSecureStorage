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

`safari` opens tabs in Safari; keep it in front. `android` uses Chrome on the
device or emulator that `adb` is connected to.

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
- The page reloaded at 40 moments during the move.
- Chrome on the Mac only: the browser killed right after a `flush`.

## Results, 2026-12-26

Apple M4 Pro. "Move" is the time to open and move the 11,000 records and, in
brackets, the longest the page was blocked, in ms (the three Chrome runs on the
Mac ran at once). "Interrupted" is how many of the 40 reloads came before /
after the data was stored in IndexedDB.

| Browser | Upgrade | Passed | Move | Interrupted |
|---|---|---|---|---|
| Chrome 159, Mac | 2.7.1 → new, JS | 13 of 13 | 53 (30) | 35 / 5 |
| Chrome 159, Mac | 2.7.1 → new, Wasm | 13 of 13 | 96 (40) | 22 / 18 |
| Chrome 159, Mac | unreleased 2.8 → new, JS | 13 of 13 | 47 (13) | 35 / 5 |
| Chrome 159, Mac | 2.8.0 → new, JS (2026-12-27) | 13 of 13 | 46 (13) | 34 / 6 |
| Safari 27.3, Mac | 2.7.1 → new, JS | 12 of 12 | 51 (14) | 27 / 13 |
| Safari 27.3, Mac | 2.7.1 → new, Wasm | 12 of 12 | 55 (15) | 27 / 13 |
| Chrome 145, Android emulator | 2.7.1 → new, JS | 12 of 12 | 182 (56) | 32 / 8 |

With the commit before the migration as the new version, 11 of the 13 fail.

Not tested: Firefox, iPhone, a real phone. The runs in Safari with Wasm and on
Android were made before one check was corrected: for the container named "key"
the old value was not compared. It was for the other four.
