## [3.0.0]
The web keeps its data in a new place. Other platforms work as in 2.8.1 and keep the same file format. No code changes are needed.

- **Web: containers are stored in IndexedDB**, as an encrypted snapshot and a log of encrypted changes, like the files on other platforms. Saving one change no longer stores the whole container (10,000 records: 33 → 0.7 ms; 100,000: 498 → 0.6 ms, Chrome), and the 5 MB limit of `localStorage` is gone. `durability` now applies to the web too. Unreadable data is kept aside as for files: up to five copies, for 30 days.
  - Containers in `localStorage` are moved when they are opened, in one transaction. The old value is kept unchanged for 30 days, then deleted. If IndexedDB is not available or full, `localStorage` is used as before and the move is tried again at the next open.
  - Going back to an earlier version within 30 days: it has the data from the day of the move, and new containers are empty. What it changes, also in a tab that was still open, is taken over by this version later; a key changed in both keeps the value of this version.
  - After an `erase`, what an earlier version stores in the next 30 days is ignored and then deleted, so that a tab still open cannot bring the erased data back.
- **Web: compression in pieces.** Data is compressed in pieces of 64 KB or more. The README explains [what compression is for](README.md#what-compression-is-for).
- **Web: tabs.** Changes are shared between tabs as in 2.8.0. A tab still running version 2 does not see the changes of this version, but what it saves is taken over. `deleteContainer`, or clearing the site's data, empties the container in other open tabs too; their own unsaved changes are kept.
- **Web: where `localStorage` is still used**, it works as in 2.8.0, which can read what this version stores there. 2.7.1 and earlier cannot read a compressed container: they set it aside as `.rejected` and start empty.
- **Web: `init` throws when a container is in IndexedDB already and the browser does not offer it at the moment**, instead of showing old data. It can be called again.

## [3.0.0-dev.2]
- Pre-release. The fix for interrupted opens on the web, as in 2.8.1.

## [3.0.0-dev.1]
- Pre-release. Web containers move to IndexedDB, as described under 3.0.0, and the fix for old files, as in 2.8.1.

## [2.8.1]
- **Fix: old data is no longer hidden by one failed open.** When a container had only a get_secure_storage 1.x or get_storage file, opening it with a wrong password, or without `migrateUnencrypted: true` for a file that is not encrypted, started it empty and wrote an empty container, so the old file was never converted afterwards, even with the right arguments. `init` now throws a `LegacyFileRejectedException` and writes nothing, on files and on the web; a later `init` with the right arguments converts the file. `deleteContainer` discards the old data on purpose. Files in the current format behave as before.
- **Fix (web): a page closed or reloaded while a container opens no longer empties it.** Safari then stops decompressing with a `NotReadableError`. That was taken for damaged data: the container (64 KB of JSON or more, so compressed) was copied to `<container>.rejected` in `localStorage` and replaced by an empty one. Now only a wrong key, tampering or damage counts as unreadable; after any other error `init` throws and leaves the data as it is, and a save that cannot read what another tab stored throws instead of replacing it. A container emptied this way can be restored: the copy under `<container>.rejected` is the complete original.

## [2.8.0]
- **Web: tabs no longer overwrite each other.** Each tab saved its own copy of the whole container, so the last one to save dropped what other tabs had changed. A save now merges in what other tabs stored (for a key changed in both, the last save wins), and changes saved in one tab appear in the others and call their listeners, all keys of a save in one notification. Saves take turns with the Web Locks API; tabs still running an earlier version are not coordinated.
- **Web: containers of 64 KB of JSON or more are compressed** with the browser's own gzip, so more fits in the 5 MB of `localStorage`. Existing data is read as before and compressed by its next save. Going back to 2.7.1 or earlier: those versions cannot read a compressed container, and set it aside as `.rejected` and start empty. Smaller containers stay readable.
- **Fix (web): an erase during a save is not undone by it** when the tab closes before the next save.
- **Fix (web): erased data no longer comes back from another tab.** When a tab closed right after `erase()`, before the empty container was saved, or called `deleteContainer`, another open tab stored the old data again with its next save. Other tabs now drop the data too and call their listeners; their own unsaved changes are kept. The same goes for `localStorage.clear()`.
- **Fix: `init` while the container is closing** returned the instance being closed, so using it threw a `StateError`. It now waits for `close()` and opens the container again. So does the constructor with a `path`: it returns a new instance, whose `initStorage` waits.
- **Fix: `deleteContainer` removes `.tmp` files** left by a crash during a save. They could hold the container's data, readable if it was not encrypted.
- **Fix (web): the default container's data from before the rename is converted.** Data stored as `GetSecureStorage` (get_secure_storage 1.x) was never read: `init` opened an empty container next to it. It is now converted when the container is opened, also when an earlier version already stored an empty one. A container with data of its own is left as it is. The old value stays in place.
- **Fix: `init` can be retried after the lock file could not be opened.** Every later `init` threw a `ContainerInUseException` until the app restarted.
- **Fix: `listenable` and `getValues` never show undecoded values.** After `writeAll`, or `write` with `keepWrittenObjects: false`, their map held `Instance of 'RawJson'` for the new values. Values are now decoded when looked up.
- **Fix: one value that cannot be saved no longer stops the others.** After a stored object was changed in place to something JSON cannot hold, `save()` and then every later save failed. The other keys are now saved, that value stays as last saved, and `flush` throws until it is corrected or removed.
- **Fix: `initialData` is copied.** A `const` map made the first write throw, and `erase()` emptied the caller's map.
- **Fix: container names that differ only by case.** On a case-insensitive disk (the default on macOS) `Box` and `box` are the same files but could both be open. The second one now throws a `ContainerInUseException`, as it already did on Windows.

## [2.7.1]
- **Fix: a write made before `init` finished was silently lost.** Loading the stored data replaced it. Writing, removing, erasing, `save` and `flush` now throw a `StateError` until `init` (or `initStorage`) completes, so a missing `await` is noticed. Reads are unchanged.
- **Fix: a failed fold of the change log is tried again.** When writes pause, the log is folded into a new snapshot. If that failed once (disk full, a file briefly in use), it was not tried again until the next save, the app going to the background or the next open; no data was lost, but the log stayed. It is now retried after 1, 2, 4, 8, 16 and 32 seconds.
- **Windows: replacing a file that another program has open for a moment** (a virus scanner, for example) is retried for up to about 0.6 seconds instead of failing the save.

## [2.7.0]
- **New: `readList<T>()`.** Reads a list with its element type, also after a restart, when `read<List<T>>` throws because a list loaded from disk is a `List<dynamic>`.
- **Fix: a temporary file error while opening no longer empties the container.** When the files could not be read or written at that moment (no permission, locked, disk full), `init` succeeded with an empty container, and the next save could replace the stored data for good. `init` now throws the `FileSystemException` and leaves the data as it is, so it can be retried. If only the change log cannot be written, the container opens with its data and `flush` reports the error. The same goes for converting 1.x and get_storage files, and for a conversion on the web that does not fit in `localStorage`. Damaged files and wrong keys are handled as before.
- **Fix: `flush()` could wait forever.** If the snapshot written right after opening failed (disk full), the background isolate ended and later saves were never answered. It now keeps running and tries again with the next save.
- **Fix: a confirmed save could be lost.** When a snapshot was written but its backup was not, later changes went to the old change log, which the next open ignored if the app was killed before the next snapshot. The next save now writes a new snapshot instead.
- **Fix: listeners that write or throw.** A listener that wrote the same key again had its value replaced on disk by the original one; a listener that threw stopped the change (and the rest of a `writeAll`) from being saved; a value written by a listener during `erase()` was not saved. Changes are now recorded before listeners are called. `writeAll` stores the whole batch before the first notification.
- **Fix: an encrypted container is no longer reopened unencrypted.** Opening one with neither its key nor its password set the encrypted file aside and went on in plain text. `init` now throws a `StateError` and leaves the file as it is, and `OrcaSecureStorage()` throws a `StateError` for an encrypted container that was closed, until `init` opens it again.
- **Fix: `init` sets up the Flutter binding**, as it was meant to: calling `WidgetsFlutterBinding.ensureInitialized()` first is no longer needed for it. Not in background isolates, which cannot have one.
- Example: the container is opened with a random key kept in the Keychain or Keystore, not a password written in the code.

## [2.6.4]
- **New: `close()`.** Saves pending changes, stops the container's background isolate, removes its listeners and releases its files; `init` opens it again as a new instance. Every method of a closed instance throws a `StateError`, and writes made while it is closing throw too. If the final save fails, `close` throws and the container stays open. Containers used to stay open until the app exited.
- **One opener per container.** Opening a container whose files are already open in another process (a second copy of a desktop app, an app extension) or in another isolate or Flutter engine of the app now throws a `ContainerInUseException`, instead of letting both write and lose each other's changes. Processes are kept apart by an exclusive lock on a new `<container>.osslock` file, isolates and engines of one process through `IsolateNameServer` (file locks don't exclude each other within a process). An isolate that ended without `close()` is noticed by the next opener, which takes over; its background worker stops when it ends. `deleteContainer` closes a container open here on the same files first, and throws `ContainerInUseException` while it is open elsewhere. The `.osslock` file is not deleted with the container.
- **Fix: `erase()` notifies `listenKey` listeners.** An erase reported only `{'': null}` in `changes`, so a listener on a key never heard that the key was removed. `changes` after an erase is now `{'': null}` followed by every removed key with null, in one notification, and `listenKey` callbacks get null. `listenKey` no longer throws when `changes` is empty.
- **Fix: opening a container from a background isolate.** An isolate whose only pending work was `init` or `flush` could end halfway, because the storage's reply port did not keep it alive. It now keeps the isolate alive while an answer is awaited, and still never keeps it running by itself.
- **Fix: a failed `init` can be retried.** An `init` that threw left the broken instance registered, so later `init` calls with the same container returned the same error. Only `LegacyPasswordRequiredException` was handled before.
- README: `close`, `containsKey`, and the one-opener rule.

## [2.6.0]
- **Fix: a 1.x container opened without its password is no longer hidden for good.** When a container had no `.oss` file yet and its get_secure_storage 1.x file is encrypted, opening it with only an `encryptionKey` (or with no password) started it empty and wrote an empty `.oss`, so the 1.x file was never converted afterwards, even with the password. `init` now throws a `LegacyPasswordRequiredException` and writes nothing (on the web, the 1.x value is no longer replaced either); the container is not left open, so a later `init` with the password (and the key) converts it. `deleteContainer` discards the 1.x data on purpose. Containers with a `.oss` file and get_storage (unencrypted) files behave as before.
- README: the quick start opens the container with an `encryptionKey` kept in the Keychain/Keystore instead of a password in code; a threat-model section (protects data at rest, not memory; compression and file size); the Apple `fsync` caveat in the durability tables; web limits (about 5 MB of `localStorage`, the save on tab close may not finish); why Dart 3.10 is required; where the in-memory design fits; `flutter pub get`; a GetX-free `ReadWriteValue` example.
- CI: GitHub Actions runs `flutter analyze` and the tests on Linux, macOS and Windows (latest stable and Flutter 3.38), and the web tests in Chrome (JS and Wasm).

## [2.5.1]
- **Fewer `.rejected` files, removed automatically.** Copies kept aside after a failed open (wrong key or password, tampering) are deleted when the container is opened 30 days after they were last rejected. A file identical to a copy already kept is no longer copied again.
- **Fix: an unreadable backup is no longer lost.** When neither the snapshot nor the backup could be read, only the snapshot was kept aside and the backup was overwritten. A backup that differs from the snapshot, or that was there without one, is now kept as `<container>.ossbak.rejected`. `deleteContainer` removes those copies too.
- **Fix: the earliest rejected copies are kept.** When all five names are taken, the newest copy is replaced instead of the oldest. An app that opened a container with a different key on every start used to push out the original data after five starts.
- README: what the `.rejected` files are, how to recover from one, and the usual cause of repeated ones.
- **Security: the key-derivation settings in a file header are checked before they are used.** The PBKDF2 iteration count is read from the header before the header can be authenticated, so a modified file could ask for billions of iterations and make opening run for hours. Counts above 10,000,000 (about 17× the default) or below 1 are now refused, as are salts other than 16 bytes and encryption-key files whose header carries KDF settings. The file is refused like a tampered one. Every file written by this package is within these limits.
- **Fix (web): `hasContainer` and `deleteContainer` work.** `hasContainer` always returned `true` and `deleteContainer` did nothing. They now check and remove the container's localStorage value, including the value saved under the default container's old name and the `.gs` and `.rejected` copies. `path` is ignored on the web.
- **Fix: `queue.cancelAllJobs()` no longer leaves futures waiting forever.** Jobs it drops now complete with a `SaveQueueCancelledException`. A `flush()` waiting behind a dropped job throws it; call `flush()` again to save.
- **New: `containsKey(key)`.** True for a key stored with a null value, which `hasData` reports as false.

## [2.5.0]
- **No longer depends on GetX (`get`).** The package used only three small pieces of it, now replaced with plain Dart and Flutter: change notifications (`ValueStorage`), the save queue and error logging. Apps no longer get `get` through this package, and an app using a different version of `get` (or none) no longer conflicts with it. Apps that use GetX themselves keep their own `get` dependency; nothing changes for them.
- **API changes, for code that used these directly:** `listenable` returns a `ValueStorage` that no longer extends GetX's `Value`. It keeps `value`, `changes`, `addListener` (returns a remover), `removeListener`, `refresh`, `update` and `dispose`, and is a Flutter `ValueListenable`, so `ValueListenableBuilder` works with it. The `queue` field is a `SaveQueue` instead of a `GetQueue`, with the same `add` and `cancelAllJobs`; unlike `GetQueue`, a job that throws an `Error` no longer stops the queue. `read`, `write`, `listen`, `listenKey` and the rest are unchanged.
- Errors are logged through `dart:developer` under the name `OrcaSecureStorage` instead of `GETX`.
- Same file format as 2.4.x: containers written by 2.4.2 open unchanged, and the other way round.

## [2.4.2]
- README: screenshot of the Orca Benchmark app in "Comparison with other storages". Docs only; same code as 2.4.1.

## [2.4.1]
- README: comparison tables measured again with a 40 s limit for every operation and memory phase (get_storage now finishes 5,000 writes, sqflite 100,000), the best number of each column in bold, and the summary recomputed (writes 7–24× and deletes 8–33× faster than encrypted Hive). Full results in `benchmarkapp/results/2026-10-04_comparison_40s.md`. Same library code as 2.4.0.
- Benchmark app renamed **Orca Benchmark** (window, menus, launchers; on macOS the app is now `Orca Benchmark.app`), with a new stopwatch icon on a rounded tile for macOS, iOS, Android, web and Windows, also shown in its header. Wider columns in the memory table. A screenshot in its README. `BENCH_PREFIX` / `MEM_PREFIX` give a headless run its own storage names, so it can run while the app is open.

## [2.4.0]
- **New: `writeAll(Map)`.** Writes many entries at once, saved together, and keeps them as their JSON text (decoded when read) instead of as the objects passed. If any value cannot be converted to JSON, nothing is stored. Writing 100,000 records in calls of 1,000: memory held afterwards 277 → 115 MB (encrypted Hive: 182 MB), written in 580 ms instead of 724 ms.
- **New option: `keepWrittenObjects`** (`init` and the constructor; default `true`, unchanged behaviour). With `false`, `write` keeps each value's JSON text instead of the object: 100,000 records 277 → 113 MB, 10,000 records 44 → 31 MB. For values stored as text (this option or `writeAll`), `read` returns a new object rather than the instance written, and changing that instance in place and calling `save()` does not store the change: write the value again. Up to about 1,000 records the difference is within the container's fixed cost, so the default stays. Opening a container that is already open with a different `keepWrittenObjects` throws a `StateError`. Files only; the web keeps objects.
- README: `writeAll`, `keepWrittenObjects`, their trade-offs and a memory table for 500 to 100,000 records; results in `benchmarkapp/results/2026-10-04_write_memory.md`.
- Benchmark app: a time limit setting (20, 40, 60, 80 or 100 s, 40 s by default) for timing operations and memory phases, also `--dart-define=LIMIT` / `BENCH_LIMIT`; `MEM_BATCH` writes through `writeAll` in the memory benchmark.

## [2.3.1]
- README: comparison tables for OrcaSecureStorage (key), encrypted Hive CE, SharedPreferences, get_secure_storage, get_storage and sqflite at 50, 500, 5,000, 50,000 and 100,000 entries: write, read, open and read, delete and update times, memory right after opening, after reading everything and while writing, and the longest UI stall while opening. Each storage measured in its own process; full results in `benchmarkapp/results/2026-10-04_comparison.md`. Same library code as 2.3.0.
- Benchmark app: `STORAGES` (dart-define) and `BENCH_ENTRIES` / `BENCH_STORAGES` (environment) pick storages and sizes for headless runs, so each storage can run in its own process (storages that run out of time keep saving in the background and slowed down the next ones by up to 5×). The memory table shows the memory right after opening and the UI stall of opening. Memory phases stop after 30 s instead of 90 s. Headless runs no longer hang when the window draws no frames (hidden window, sleeping display): screenshots are skipped after 3 s and results are printed first.

## [2.3.0]
- **Values are decoded when first read.** Opening a container no longer decodes every value: the UI isolate receives each value's JSON text and `read` decodes a value the first time it is asked for it (microseconds for a typical record), keeping the result. Reads stay synchronous, later reads return the same object, and `save()` still saves changes made in place. `getValues()` and `listenable` decode everything first. Files only; the web still decodes when opening.
- **Opening no longer stalls the UI, uses half the memory and is faster.** Opening 100,000 records (32 MB of JSON) on macOS, release build: longest UI stall 14–23 ms → 5–6 ms (the rest is the platform's documents-folder lookup), memory right after opening 403 → 190 MB, open time 445 → 267 ms. 2.2.1 decoded about a million objects in a burst, and their garbage collection paused the UI isolate too. At 15 MB of JSON: about 100–115 MB after opening instead of about 200 MB. Encrypted Hive, for comparison, blocks the UI for its whole open (about 870 ms at 100,000 records) and holds 313 MB after opening.
- The helper isolate now gets the snapshot's compressed bytes instead of a copy of its text, and the worker decompresses in chunks.
- README: memory section updated (a value takes about 1× its JSON until read, about 6× once decoded).
- Benchmark app: the UI-stall meter also counts a stall still in progress at the end of a phase. Earlier results under-reported stalls that lasted until a phase ended, notably Hive's whole open (corrected in the results files). The memory mode reports memory right after opening, the first read, and stalls of opening and the rest separately. Results in `benchmarkapp/results/2026-10-04_decode_on_read.md`.

## [2.2.1]
- Benchmark app only: 50k and 100k entries, and 500 entries selected by default. Same library code as 2.2.0.

## [2.2.0]
- **New: `durability` setting.** `Durability.fsync` (the default, unchanged behaviour) fsyncs every save before it counts as saved. `Durability.os` hands change-log appends to the OS without fsync: nothing is lost if the app crashes, but an OS crash or power loss can lose the latest saves; snapshots are still fsynced and replaced atomically, so the container is never damaged, at worst it goes back to an earlier state. Pass it to `init` or the constructor; opening an open container with a different `durability` throws a `StateError`, like the other options. On a Mac the difference is not measurable (on Apple platforms `fsync` does not flush the drive's cache); phones, especially Android, usually pay more per fsync. The README compares what "saved" means for Orca, Hive, Sembast, GetStorage, SharedPreferences and sqflite.
- **Web: saves are debounced.** Each web save encrypts and stores the whole container, so a save now waits 75 ms for more writes to join it (it happens at most 75 ms after the first unsaved change). `await flush()` stores at once, and so does hiding the tab.
- Tests: a browser test for the web debounce (`flutter test --platform chrome test/web_storage_test.dart`); a flaky IO test fixed (it raced with the background snapshot a reopened copy writes); `Durability.os` tests.
- Benchmark app: **Measure memory** in the UI (desktop): each storage is cleared, written and opened in background child processes of the app (on macOS invisible: no window, Dock icon or focus), with a chart and table of held and peak memory, times and UI stall. 15k and 20k entries. An "Orca os" row (`Durability.os`). Memory children use their own storage names, so Hive's file lock from a timing run no longer blocks them.

## [2.1.8]
- **Opening a large container takes about 30% less memory and is about 20% faster.** The worker used to decode the whole file into objects, copy them to the UI isolate and then turn each value back into JSON text for its cache, so for a moment the data existed as two full sets of objects. It now cuts the file into each key's JSON text without decoding it, and a short-lived helper isolate decodes the document once and hands the objects to the UI isolate with `Isolate.exit`, without copying them. Opening 15 MB of JSON in a macOS release build: 267–278 MB → 192–201 MB, 276–355 ms → 214–278 ms; the UI isolate stays responsive (longest stall 4–6 ms, as before). Files from get_secure_storage 1.x and GetStorage are still fully parsed once, so malformed JSON in them is refused as before.
- README: the opening figures are measured (about 200 MB added for 15 MB of JSON; the old text said about 200 MB for 2.1.7, which actually took about 275 MB).
- Benchmark app: the memory mode clears each store in its own process before writing (`MEM_PHASE=clear`) and can report the longest UI stall (`MEM_STALL=1`); results in `benchmarkapp/results/2026-10-04_memory_open.md`.

## [2.1.7]
- **Much lower memory peak for large saves.** Change-log records were assembled through `List<int>` spreads, which take 8 bytes per byte, so saving 15 MB at once (e.g. a bulk import) raised memory by about 570 MB (encrypted) or 695 MB (unencrypted). Records are now built as bytes, and a save too large for the log is written as a new snapshot straight away. The same 15 MB save now adds about 20–25 MB. Reading an unencrypted log no longer copies it into a list either.
- **Snapshots are built in pieces.** The document is turned into UTF-8 and compressed about 64 KB at a time instead of being held whole as text and as bytes. Building a snapshot of a 15 MB container now needs about 16 MB extra instead of 70 MB (104 MB with Persian text). Same file format.
- README: memory figures measured instead of estimated. The decoded objects take about 6× the JSON for record-like data (not 5×) and about 2.5× for long strings; a 15 MB container takes roughly 110 MB steady (not 90 MB).

## [2.1.6]
- **Fix:** a burst of awaited writes no longer freezes the UI. Each `await box.write(...)` queued its own save, so a loop of 10,000 writes left thousands of empty saves that ran back to back afterwards and blocked the UI isolate (and the background worker) for about 200 ms. Now at most one save waits behind the one running, and it picks up every change made in the meantime. In the test VM, the longest UI stall during a 10,000-entry write or delete drops from 170–250 ms to under 3 ms, and the bulk write and delete themselves get 4–5× faster.
- `flush()` now always schedules a save, so a save dropped by `queue.cancelAllJobs()` cannot hold back later ones.

## [2.1.5]
- Docs only: the changelog and `LEGACY_KEY_CHANGES.md` no longer refer to the withdrawn 2.1.3. Same code as 2.1.4.

## [2.1.4]
- **Faster start with a password:** the 1.x key (PBKDF2, 1,000 iterations, pure Dart) is no longer derived on the UI isolate every time a container is opened with a password. It is derived in the background isolate, and only when a 1.x file is actually read. Saves about 3.5 ms per container on a desktop CPU, more on phones. See [LEGACY_KEY_CHANGES.md](LEGACY_KEY_CHANGES.md).
- The deprecated `algorithm` and `secretKey` fields are no longer set (they are now always null).
- README: apps migrating from 1.x should keep passing the password together with an `encryptionKey`.

## [2.1.2]
- README: corrected memory use. The decoded objects on the UI isolate are the large copy (about 5× the JSON); the worker's JSON text is about 1× (up to 2× with non-Latin-1 strings). Documents the short peaks while writing a snapshot and opening a container. No code changes.

## [2.1.1]
- **Fix:** a value that cannot be converted to JSON (e.g. an object without `toJson`) no longer blocks every later save of its container. `write` and `writeInMemory` now convert the value straight away and throw a `JsonUnsupportedObjectError` without storing it. The JSON made there is reused for the save, so values are not encoded twice. A value is saved as it was when written; call `save()` after changing it in place.
- `flush()` now retries a failed save itself (before, only the next write did) and throws only if saving still fails.
- `write` and `writeIfNull` throw synchronously for such values, so the error is not lost when the future is not awaited.
- README: install snippet pins a tag; new section on how a container is held in memory and why.

## [2.1.0]
- **`flush()`**: completes when every change so far is saved (fsynced) and throws the first save error since the last `flush()`. `write`, `remove`, `erase` and `save` still return before the data is saved. A failed save is logged instead of becoming an unhandled error, the changes are saved again with the next one, and an `Error` thrown while saving (e.g. a value `jsonEncode` cannot encode) no longer stops all later saves.
- **Behaviour change:** calling the constructor or `init` for an open container with a different `password`, `encryptionKey`, `path` or `migrateUnencrypted` now throws a `StateError` instead of returning the open container and ignoring them. Calling it without those arguments still returns the open container.
- Rejected files no longer overwrite each other: up to five copies are kept (`.rejected`, `.rejected.2` … `.rejected.5`; the oldest is replaced after that). `deleteContainer` removes them.
- `flutter_lints` 6; `deleteContainer` and `hasContainer` have typed signatures.

## [2.0.0]
- **Renamed to OrcaSecureStorage**: package `orca_secure_storage`, class `OrcaSecureStorage`, import `package:orca_secure_storage/orca_secure_storage.dart`, repository https://github.com/aminjoharinia/OrcaSecureStorage. The default container is now `OrcaSecureStorage`.
- **Change log for updates**: writes append an encrypted, fsynced record to `<container>.osslog` instead of rewriting the container, and are folded into the snapshot after 300 ms without writes, when the log outgrows the snapshot, or when the app is hidden. Single-entry updates cost ~0.1 ms regardless of container size (was ~6 ms at 10,000 entries). Records are bound to their snapshot (fingerprint + sequence number in the AES-GCM additional data, or in the CRC-32 without encryption); torn, stale or damaged logs are detected, and any log not fully applied is kept as `.osslog.rejected`. The backup is now written with each snapshot instead of on every write.
- **Encryption key option**: `encryptionKey` (32 bytes, see `OrcaSecureStorage.generateKey()`) encrypts without deriving a key from a password, so opening a container takes milliseconds instead of ~40 ms. Passing `password` and `encryptionKey` together reads password-protected files (2.x and 1.x) and rewrites them with the key.
- **New file names**: `<container>.oss`, backup `<container>.ossbak`. When there is no `.oss` file, the 1.x / GetStorage files `<container>.gs` / `.bak` are read once, written as `.oss`, and left untouched. The default container also picks up the old `GetSecureStorage.gs`. `deleteContainer` removes both.
- **New file format (format 2).** Containers are stored as a binary file: an `OSS` header, then the JSON compressed with gzip (level 1) and encrypted with AES-256-GCM. The key is derived with PBKDF2-HMAC-SHA256 (600,000 iterations) and a random per-container salt kept in the header; the header is authenticated. Encryption and key derivation use BoringSSL through `package:webcrypto` (the browser's WebCrypto on the web), replacing pure-Dart AES-128-CTR + HMAC. A 15 MB container is now about 2 MB on disk instead of 30 MB.
- **Automatic migration.** 1.x contents (the hex `{nonce, mac, cipherText}` envelope, or plain JSON) are detected and converted. **get_secure_storage 1.x cannot read `.oss` files.**
- Containers without a password also use format 2 (compressed, unencrypted), so they are no longer plain JSON readable by GetStorage.
- Writes no longer re-encode the whole container on the calling (UI) isolate: only changed keys are JSON-encoded there; a long-lived background isolate per container joins them, compresses, encrypts and writes the file. Opening a container also reads, decrypts and decodes in that isolate.
- Files are written atomically (temp file, fsync, rename), so a crash can no longer leave a torn file.
- **Behaviour change:** with a password, a file that is not encrypted is now rejected instead of silently loaded. Pass `migrateUnencrypted: true` to `init` / the constructor to load such a file (e.g. moving from GetStorage) and encrypt it.
- A file that cannot be read with either the main or the backup copy (wrong password, tampering, rejected plaintext) is kept as `<container>.oss.rejected` before the container starts empty, instead of being overwritten.
- `save()` now re-encodes every key, so values changed in place without `write` are persisted.
- `algorithm` and `secretKey` are deprecated; they only hold the 1.x key used to read 1.x files.
- Requires Dart 3.10 (Flutter 3.38) or later. `webcrypto` builds BoringSSL from source when the app is built.

## [1.0.5] 
- Updated package to support Flutter 3.19.5

## [1.0.4] 
- Add method to hasContainer

## [1.0.3] 
- Add method to deleteContainer

## [1.0.2] 
- Update storage to use hexString instead of a string of List<int>
- Made sure moving from GetStorage to/from GetSecureStorage works and recover from wrong pwd

## [1.0.0] 
- Initial release and port of v2.1.0 of GetStorage
