![OrcaSecureStorage: encrypted, fast key-value storage for Flutter](doc/images/banner.png)

[![pub package](https://img.shields.io/pub/v/orca_secure_storage.svg)](https://pub.dev/packages/orca_secure_storage)
[![CI](https://github.com/aminjoharinia/OrcaSecureStorage/actions/workflows/ci.yml/badge.svg)](https://github.com/aminjoharinia/OrcaSecureStorage/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

# OrcaSecureStorage

An encrypted key-value store for Flutter. Read values instantly, without
`await`; changes are encrypted and saved in the background.

```dart
// Once, at startup. See Quick start for how to create and keep the key.
await OrcaSecureStorage.init(encryptionKey: key);

final box = OrcaSecureStorage();
box.write('theme', 'dark');
final String? theme = box.read('theme'); // 'dark', no await
```

**Good for** settings, tokens, user profiles and cached records, up to a few
MB per container. Each container is kept in memory while it is open, so for
larger data use several containers or a database such as SQLite.

## Features

| | |
|---|---|
| 🔒 **Encrypted** | AES-256-GCM. A modified file is refused, not loaded. Use your own 256-bit key or a password. |
| ⚡ **Instant reads** | `read` is synchronous and answers from memory. |
| 🧵 **Smooth UI** | Compression, encryption and file writes run on a background isolate. A write encodes only the value you changed. |
| 💾 **Crash-safe** | Changes go to a log, and snapshots are replaced atomically. A half-written change is detected and ignored. |
| 📦 **Compact files** | Data is compressed before it is encrypted: record-like JSON takes about a tenth of its size on disk. [Why](#what-compression-is-for) |
| 🔔 **Listeners** | Watch the whole container or one key. Works with `ValueListenableBuilder`. |
| 🗂️ **Containers** | Separate stores by name, for example one per user, each with its own key. |
| 🔄 **Migration** | Converts files from `get_storage` and `get_secure_storage` 1.x when first opened. |

### Platforms

| Android | iOS | macOS | Windows | Linux | Web (JS and Wasm) |
|:---:|:---:|:---:|:---:|:---:|:---:|
| ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |

The web has some limits: see [Web](#web).

## Install

```bash
flutter pub add orca_secure_storage
```

Requires Flutter 3.38 (Dart 3.10) or later. For every platform except the
web, the encryption library
([webcrypto](https://pub.dev/packages/webcrypto)) is compiled with your app,
so the computer that builds it needs CMake and a C compiler.

## Quick start

Create a random key once, keep it in the Keychain or Android Keystore with
[flutter_secure_storage](https://pub.dev/packages/flutter_secure_storage),
and open the container with it:

```bash
flutter pub add flutter_secure_storage
```

```dart
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  const keychain = FlutterSecureStorage();
  final saved = await keychain.read(key: 'orca_key');
  final key = saved != null
      ? base64.decode(saved)
      : OrcaSecureStorage.generateKey();
  if (saved == null) {
    await keychain.write(key: 'orca_key', value: base64.encode(key));
  }

  await OrcaSecureStorage.init(encryptionKey: key);
  runApp(const MyApp());
}
```

After `init`, `OrcaSecureStorage()` returns the open container anywhere in
your app. Passing it different options than `init` got (another key, for
example) throws a `StateError`.

> **Pass a key or a password.** Without either, the data is stored
> unencrypted. Avoid a password written in your code: anyone with the app
> binary can read it. `init(password: ...)` is meant for a passphrase the
> user types in.

## Usage

### Read and write

```dart
final box = OrcaSecureStorage();

box.write('name', 'Sara');
box.write('visits', 3);
box.write('tags', ['admin', 'beta']);

final String? name = box.read('name');
final int visits = box.read('visits') ?? 0;

box.writeIfNull('name', 'Guest'); // only if there is no value yet
box.containsKey('name');          // true, also for a stored null
box.remove('name');
box.erase();                      // removes everything
```

You can store `String`, `int`, `double`, `bool`, `List`, `Map`, and objects
with a `toJson()` method, which are read back as a `Map` after a restart. A
value that cannot be converted to JSON throws from `write` and is not stored.

Read typed lists with `readList`. After a restart a stored list is a
`List<dynamic>`, so `read<List<String>>` would throw:

```dart
final List<String> tags = box.readList<String>('tags') ?? [];
```

### Wait until data is saved

`write` makes the value readable at once and saves it in the background. To
wait until everything is on disk, and to see a failed save such as a full
disk, await `flush`:

```dart
box.write('token', token);
await box.flush();
```

A failed save stays in memory and is tried again with the next write or
`flush`. If you change a stored list or map in place, call `box.save()` to store it.

### Write many values at once

```dart
await box.writeAll({for (final r in records) 'record_${r.id}': r.toJson()});
```

The entries are saved together and use less memory than separate writes. For
large imports, pass about 1,000 entries per call to keep the UI smooth.

### Listen for changes

```dart
final stop = box.listen(() => print('something changed'));
final stopName = box.listenKey('name', (value) => print('name: $value'));

// When you no longer need them:
stop();
stopName();
```

A key listener gets `null` when the key is removed. To rebuild a widget:

```dart
ValueListenableBuilder(
  valueListenable: box.listenable,
  builder: (context, values, _) => Text('${values?['name'] ?? 'Guest'}'),
);
```

### Typed values with defaults

```dart
class Settings {
  final darkMode = false.val('darkMode');
  final username = ReadWriteValue('username', 'Guest');
}

final settings = Settings();
settings.darkMode.val = true;    // saves
print(settings.username.val);    // reads, or 'Guest'
```

### Several containers

```dart
await OrcaSecureStorage.init(container: 'user_42', encryptionKey: key);
final userBox = OrcaSecureStorage(container: 'user_42');

await userBox.close();                              // saves and releases it
await OrcaSecureStorage.deleteContainer('user_42'); // deletes its files
```

Close containers you open on the fly, or each one keeps its memory and
background isolate until the app exits.

A container can be open in only one place at a time. A second process,
isolate or Flutter engine gets a `ContainerInUseException` from `init`
instead of overwriting the first one's changes.

### Options

All of these are arguments of `OrcaSecureStorage.init`:

| Option | What it does |
|---|---|
| `container` | The container's name. Default: `OrcaSecureStorage`. |
| `encryptionKey` | 32 random bytes, from `generateKey()`. Recommended. |
| `password` | Derives the key from a password with PBKDF2-HMAC-SHA256 (600,000 iterations, about 40 ms per open). |
| `durability` | `Durability.fsync` (default) syncs every save to disk. `Durability.os` skips that for small saves: faster on some phones, but an OS crash or power loss can lose the latest ones. [Details](doc/how_it_works.md#durability-what-saved-means) |
| `keepWrittenObjects` | `false` uses less memory when you write thousands of records. [Details](doc/performance.md#keeping-written-values-as-text-keepwrittenobjects) |
| `migrateUnencrypted` | `true` loads an existing unencrypted file once and encrypts it. [Details](doc/migration.md#files-from-other-packages) |

## How it works

![Reads are answered from memory on the UI isolate. Changed keys go to a background isolate, which compresses, encrypts and writes them to disk.](doc/images/how_it_works.png)

An update appends one small record to a change log, so it costs about the
same with 50 entries or 10,000. The log is folded into a compressed snapshot
when writes pause. More in [How it works](doc/how_it_works.md), including
memory use and files.

### What compression is for

Your data is stored as JSON, which repeats itself a lot: every record spells out
the same field names again. Compression (gzip) removes that repetition before
the data is encrypted.

- **It takes less space.** Records usually shrink to between a tenth and a
  fifth of their JSON. Text that hardly repeats, such as random IDs or images
  stored as base64, shrinks much less.
- **There is less to encrypt, write and read**, and it is the reason a large
  container stays small in a browser, where space is limited.
- **It loses nothing.** You read back exactly what you wrote.

It is automatic, with nothing to set. Snapshots are compressed; the small
records in the change log are not, as that would gain little. On the web, pieces
under 64 KB are left as they are, and a browser without gzip (before Chrome 80,
Firefox 113 or Safari 16.4) stores everything uncompressed.

Compression is **not** what protects your data: that is the encryption, and only
if you pass a key or a password. What compression means for secrets is under
[Security](#security).

## Performance

![Time for 100,000 entries, OrcaSecureStorage against encrypted Hive CE. Write: 252 ms and 3.3 s. Delete: 103 ms and 2.7 s. Open and read: 257 and 345 ms. Read: 56 and 88 ms. Longest UI stall while opening: 5 and 908 ms.](doc/images/performance.png)

With 50 to 100,000 entries, version 2.4.0 of OrcaSecureStorage wrote 7–24×
and deleted 8–33× faster than encrypted Hive CE, and opening did not block
the UI. The trade-off is memory: while writing 100,000 records it peaked at 285 MB
against 183 MB for Hive, unless you use `writeAll` or
`keepWrittenObjects: false`.

[All results](doc/performance.md) also cover SharedPreferences, get_storage,
get_secure_storage and sqflite. You can measure on your own device with the
[Orca Benchmark](benchmarkapp) app:

![The Orca Benchmark app on macOS, showing write results for 1,000 entries per storage](benchmarkapp/screenshots/orca_benchmark.webp)

## Security

What the encryption protects against, and what it does not:

- **Protected:** the data at rest. Someone who copies the files (a backup, a
  lost device read off the disk, another app on a rooted device reading the
  app's folder) sees only ciphertext, and a modified file is refused rather
  than loaded (AES-GCM authenticates it).
- **Not protected: memory.** An open container is kept decrypted in memory,
  so malware with root access, a debugger, or a memory dump on a compromised
  device can read it.
- **Not protected: a key someone can get.** The data is as safe as the key. A
  password written in the app's code can be read from the binary; a key in
  the Keychain or Keystore is only as safe as the device's lock.
- **File size.** Data is compressed before it is encrypted, so the size of a
  file follows how well its contents compress. If attacker-controlled text is
  stored in the same container as a secret, and the attacker can watch the
  file size change as they vary that text, the size can leak something about
  the secret. Keep secrets in a container of their own if that applies to
  your app.

**Keep the key.** A file that cannot be opened with the key you pass is set
aside as a `.rejected` copy, deleted after 30 days, and the container starts
empty. See [how to recover it](doc/migration.md#files-from-other-packages).

## Web

Data is kept encrypted in the browser's IndexedDB, using its WebCrypto. As with
files, a change adds a small record to a log instead of storing everything
again.

- **Containers from version 2 are moved from `localStorage`** when they are
  opened. The old value stays there for 30 days, unchanged. If a tab with the
  old version is still open, or you go back to that version for a while, what it
  changes is taken over; a key changed in both keeps its newer-version value.
  The old version does not see changes made by the new one.
- `erase` and `deleteContainer` delete the old value too. A single value you
  `remove` stays in it until the 30 days are over.
- Where IndexedDB is not available, `localStorage` is used as before: about
  5 MB per site (`flush` throws when it is full), and every save stores the
  whole container. If a container is in IndexedDB already and the browser does
  not offer it at the moment, `init` throws instead of showing old data.
- Call `await box.flush()` after changes you cannot afford to lose, as closing
  the tab can cut off the last save.
- The same goes for `erase`: call `await box.flush()` after it, for example when
  the user signs out. If the tab is closed before the erase is saved, the data
  is still there the next time.
- Tabs share their changes: what one tab saves appears in the others, and
  their listeners are called. If two tabs change the same key, the last save
  wins; changes to different keys are all kept. Every tab must run this version
  of the package.
- If a container is deleted in another tab, or the site's data is cleared, an
  open tab drops its copy too and keeps only changes it has not saved yet.
- The page must be secure (HTTPS or localhost) for encryption.
- Tested in Chrome and Firefox (JS and Wasm) and in Safari on a Mac, and in
  Chrome on an Android phone (JS and Wasm). In Safari on an iPhone only in the
  iOS simulator.
- Browsers can delete a site's data, for example when the user clears it, or
  Safari after seven days without a visit. Do not keep the only copy there.

## Moving from get_storage or get_secure_storage

Existing files are read once, written in the new format and left untouched.

- **get_secure_storage 1.x:** pass your old password together with a new key,
  and keep passing both in later versions, as old files can still turn up
  from late updates or restored backups:
  ```dart
  await OrcaSecureStorage.init(password: oldPassword, encryptionKey: key);
  ```
- **get_storage:** its files are not encrypted, so allow them once and name
  the old container:
  ```dart
  await OrcaSecureStorage.init(
    container: 'GetStorage',
    encryptionKey: key,
    migrateUnencrypted: true,
  );
  ```

See the [migration guide](doc/migration.md) for the details.

## Credits

Based on [get_secure_storage](https://github.com/gslender/get_secure_storage)
by gslender and [get_storage](https://github.com/jonataslaw/get_storage) by
Jonny Borges. Released under the [MIT license](LICENSE).
