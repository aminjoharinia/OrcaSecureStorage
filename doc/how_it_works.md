# How it works

## Two copies in memory
A container lives in memory twice, on purpose:

```
 UI isolate                                 background isolate (one per container)
┌────────────────────────────┐  changed   ┌─────────────────────────────────────┐
│ Map<String, dynamic>       │  keys as   │ each key's JSON text                │
│  read() answers from here, │  JSON ───▶ │  appends changes to the log; builds │
│  synchronously; decodes a  │            │  snapshots: join, gzip, encrypt,    │
│  value when first read     │            │  write temp file, fsync, rename     │
│ write() encodes one value  │            │                                     │
└────────────────────────────┘            └─────────────────────────────────────┘
```

1. **The UI isolate's map** is what `read` answers from, so reads are
   instant and need no `await`. After opening, each value is still its JSON
   text: `read` decodes a value the first time it is asked for it (a few
   microseconds for a typical record) and keeps the result, so later reads
   return the same object. Values you write are kept as objects.
2. **The worker's copy** holds every key's JSON text. Dart isolates do not
   share objects, so the worker keeps its own. With it, the worker can build
   a new snapshot (join the JSON, compress, encrypt, write) whenever it
   likes, without asking the UI isolate for anything.

The second copy is what keeps the UI smooth: a `write` only encodes the value
you wrote, never the whole container. Without the copy, every snapshot would
mean encoding the whole container on the UI thread, about 100 ms at 15 MB,
which drops frames.

The cost is memory. Measured after garbage collection on a 64-bit desktop,
against the container's JSON (UTF-8):

| Copy | Records (maps, numbers, short strings) | Long string values |
|---|---|---|
| A value on the UI isolate before it is read (its JSON text) | about 1×; up to 2× | about 1×; up to 2.3× |
| A value on the UI isolate once read, or written with the default `write` (objects) | about 6× | about 2.5× |
| The worker's JSON text | about 1×; up to 2× | about 1×; up to 2.3× |
| The file on disk (compressed, encrypted) | about 0.1× | about 0.1× |

Text reaches the upper figure when strings contain characters outside
Latin-1 (Persian, Arabic, CJK, emoji, even `—` or `×`), which Dart stores at
2 bytes per character. On phones Dart uses 4-byte pointers, so the decoded
objects are likely somewhat smaller there. Code that reads every value
(`getValues()`, `listenable`, or a loop over all keys) decodes all of them,
so the container then costs its full decoded size.

On top of that come short peaks. Writing a snapshot builds the document in
pieces of about 64 KB and compresses each one right away, so it only holds
the compressed output (about 0.1×) in full, and a large save (such as a bulk
import) goes straight to a snapshot. Opening a container does not decode
it: the worker and a short-lived helper isolate cut the file into each
key's JSON text, and the helper hands the result to the UI isolate without
copying it, so opening does not block the UI (the longest stall measured
at 100,000 entries was 6 ms). Memory freed after a peak is usually kept by
the process rather than returned to the OS.

For a container with 15 MB of record-like JSON, a release build on macOS
adds about 140 MB to the process after writing it, about 100–115 MB right
after opening it, and about 160 MB once every value has been read
([measurements](../benchmarkapp/results/2026-10-04_decode_on_read.md)).
Containers up to a few MB (settings, tokens, cached records) cost little.
For larger data, split it across several containers or use a database.

## Files
Each container is stored as `<container>.oss` with a backup in
`<container>.ossbak`, plus a change log `<container>.osslog`: an update
appends one small encrypted record to the log (fsynced before it counts as
saved) instead of rewriting the whole file, so it costs about the same at 50
or 10,000 entries. When writes pause for 300 ms, the log outgrows the
snapshot, or the app goes to the background, the log is folded into a new
snapshot and backup. A save too large for the log (such as a bulk import)
is written as a new snapshot straight away. A crash at any point leaves the data readable: a record
cut short is ignored, a log already contained in the snapshot is not applied
twice, and anything that cannot be applied is kept as a `.rejected` file
rather than deleted.

## Durability: what "saved" means
By default every save is fsynced before it counts as saved (before `flush()`
completes). For apps that would rather save faster and can lose the last few
changes after an OS crash or power loss, choose `Durability.os` when opening:
```dart
await OrcaSecureStorage.init(encryptionKey: key, durability: Durability.os);
```

| | `Durability.fsync` (default) | `Durability.os` |
|---|---|---|
| App crash, app killed | nothing saved is lost | nothing saved is lost (the OS still writes it) |
| OS crash, power loss | nothing saved is lost (on Apple platforms, see below) | the latest saves can be lost; the container goes back to an earlier state |
| Damaged container | never | never: snapshots are still fsynced and replaced atomically, and a half-written change is detected and ignored |
| Cost of a save | one fsync of the change log | none |

On Apple platforms (iOS, macOS) `fsync` hands the data to the drive without
flushing the drive's own cache, so a power loss or forced shutdown right
after a save can still lose it; only `F_FULLFSYNC`, which this package does
not use, would prevent that. An app crash or the app being killed loses
nothing either way.

How much the fsync costs depends on the device. On a Mac it is cheap, because
of that: in the [benchmark](../benchmarkapp/results/2026-10-04_durability.md)
(10,000 strings, release build) writing everything took 24.7 ms with fsync
and 25.5 ms without, and an update took 0.1 ms either way. On Android phones
an fsync typically takes milliseconds, which is where `Durability.os` saves
the most (not measured here).

What other storages mean by "saved":

| Storage | A save is done when the data is | Survives a power loss |
|---|---|---|
| OrcaSecureStorage, `Durability.fsync` | fsynced to disk | yes; on Apple platforms not the latest saves (no `F_FULLFSYNC`) |
| OrcaSecureStorage, `Durability.os` | handed to the OS | not the latest saves |
| Hive CE, Sembast, GetStorage | written to the file, without fsync | not the latest saves |
| SharedPreferences | handed to the platform (on Apple platforms `NSUserDefaults`, which writes later) | not the latest saves |
| sqflite | committed by SQLite, which syncs to disk on commit by default | yes, with SQLite's default settings |

On the web, data goes to IndexedDB, and `durability` is passed on to it:
`Durability.fsync` as `strict`, `Durability.os` as `relaxed`. What that means is
up to the browser.

## On the web

The browser has no isolates or files, so this part differs:

- **Storage.** IndexedDB holds an encrypted snapshot and a log of encrypted
  changes, in the formats of the files. A save stores one small record in a
  transaction, which either happens completely or not at all. The snapshot is
  split into pieces of about 256 KB of JSON; when the log is folded, in the
  background, only pieces with changes are written again.
- **Compression** uses the browser's gzip, for pieces of 64 KB or more.
- **Memory.** Every value is decoded when the container is opened. The stored
  data is kept too, compressed and encrypted: it tells what another tab changed
  from what was changed in place here. Long work is done in steps of a few
  milliseconds, so the page can go on drawing.
- **Tabs.** Each save checks that no other tab saved first. If one did, its
  changes are taken over and the save is tried again. Other tabs are told to
  read what is new.
- **Closing a tab.** Encryption in the browser is asynchronous, so the browser
  may end the page before the last save is stored: `await box.flush()` after
  changes you cannot afford to lose.

Where IndexedDB is not available, a container is one compressed and encrypted
value in `localStorage`, as in version 2. Browsers allow about 5 MB of it per
site, shared by everything the site stores there, and the value is stored as
base64, a third larger than its encrypted size. Every save stores the whole
container, so it waits 75 ms for more writes to join it. A container that does
not fit fails to save with a `QuotaExceededError` (`flush()` throws it), and
`durability` has no effect.
