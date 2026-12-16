# Performance and memory

## Comparison with other storages
Measured on an Apple Silicon Mac, release build, with the
[Orca Benchmark](../benchmarkapp) app (macOS, version 2.4.0). Each storage ran in its
own process. Times include waiting until each storage counts the data as
saved (see [Durability](how_it_works.md#durability-what-saved-means): OrcaSecureStorage fsyncs, most others do
not). Speed uses strings of about 100 characters; memory uses JSON records
of about 330 bytes and is the memory the storage added to its process.
Anything that took longer than 40 s was stopped; "–" means not measured
because writing the entries did not finish. The best (lowest) number of
each column is in bold. Single runs, so small numbers vary by a few tenths
of a millisecond or a few MB.

![Orca Benchmark on macOS: the write results for 1,000 entries per storage and value type, on a log scale, with the summary table below](../benchmarkapp/screenshots/orca_benchmark.webp)

**Write every entry, until saved (ms)**

| Storage | 50 | 500 | 5,000 | 50,000 | 100,000 |
|---|---:|---:|---:|---:|---:|
| OrcaSecureStorage (key) 🔒 | **0.2** | **0.8** | **20** | **129** | **252** |
| Hive CE (encrypted) 🔒 | 1.4 | 19 | 173 | 1.6 s | 3.3 s |
| SharedPreferences | 9.1 | 56 | 513 | > 40 s | > 40 s |
| get_secure_storage 1.0.5 🔒 | 36 | 2.5 s | > 40 s | > 40 s | > 40 s |
| get_storage | 19 | 239 | 22.1 s | > 40 s | > 40 s |
| sqflite | 17 | 215 | 2.0 s | 17.6 s | 37.2 s |

**Read every entry (ms)**

| Storage | 50 | 500 | 5,000 | 50,000 | 100,000 |
|---|---:|---:|---:|---:|---:|
| OrcaSecureStorage (key) 🔒 | **0** | **0.3** | 2.4 | **28** | **56** |
| Hive CE (encrypted) 🔒 | **0** | 0.4 | 3.5 | 45 | 88 |
| SharedPreferences | **0** | **0.3** | 2.9 | – | – |
| get_secure_storage 1.0.5 🔒 | 0.1 | 0.5 | – | – | – |
| get_storage | **0** | **0.3** | **1.8** | – | – |
| sqflite | 2 | 34 | 240 | 2.2 s | 5.0 s |

**Open from disk and read every entry (ms)**

| Storage | 50 | 500 | 5,000 | 50,000 | 100,000 |
|---|---:|---:|---:|---:|---:|
| OrcaSecureStorage (key) 🔒 | 2.3 | 2.7 | 11 | **118** | **257** |
| Hive CE (encrypted) 🔒 | 0.8 | 2.1 | 18 | 163 | 345 |
| SharedPreferences | **0.3** | 1.2 | 12 | – | – |
| get_secure_storage 1.0.5 🔒 | 3.3 | 6.4 | – | – | – |
| get_storage | 0.6 | **0.9** | **4.6** | – | – |
| sqflite | 4 | 26 | 247 | 2.1 s | 4.9 s |

**Delete every entry, until saved (ms)**

| Storage | 50 | 500 | 5,000 | 50,000 | 100,000 |
|---|---:|---:|---:|---:|---:|
| OrcaSecureStorage (key) 🔒 | **0.2** | **0.7** | **7** | **42** | **103** |
| Hive CE (encrypted) 🔒 | 1.6 | 18 | 130 | 1.4 s | 2.7 s |
| SharedPreferences | 6 | 50 | 555 | – | – |
| get_secure_storage 1.0.5 🔒 | 9.6 | 82 | – | – | – |
| get_storage | 10 | 67 | 655 | – | – |
| sqflite | 13 | 244 | 1.4 s | 14.8 s | 37.1 s |

**Update one entry, until saved (ms)**

| Storage | 50 | 500 | 5,000 | 50,000 | 100,000 |
|---|---:|---:|---:|---:|---:|
| OrcaSecureStorage (key) 🔒 | **0.1** | **0.1** | **0.1** | **0.1** | **0.1** |
| Hive CE (encrypted) 🔒 | **0.1** | **0.1** | **0.1** | **0.1** | **0.1** |
| SharedPreferences | **0.1** | **0.1** | **0.1** | – | – |
| get_secure_storage 1.0.5 🔒 | 0.5 | 3.4 | – | – | – |
| get_storage | 0.3 | 0.5 | 4.1 | – | – |
| sqflite | 0.4 | 0.3 | 0.3 | 0.3 | 0.4 |

**Memory right after opening (MB)**

| Storage | 50 | 500 | 5,000 | 50,000 | 100,000 |
|---|---:|---:|---:|---:|---:|
| OrcaSecureStorage (key) 🔒 | 2 | 3 | 16 | 98 | **193** |
| Hive CE (encrypted) 🔒 | 1 | 4 | 23 | 168 | 313 |
| SharedPreferences | **0** | 1 | 9 | stopped (> 40 s) | stopped (> 40 s) |
| get_secure_storage 1.0.5 🔒 | 2 | 9 | stopped (> 40 s) | stopped (> 40 s) | stopped (> 40 s) |
| get_storage | 1 | 5 | stopped (> 40 s) | stopped (> 40 s) | stopped (> 40 s) |
| sqflite | 1 | **0** | **1** | **1** | stopped (> 40 s) |

**Memory after reading every entry (MB)**

| Storage | 50 | 500 | 5,000 | 50,000 | 100,000 |
|---|---:|---:|---:|---:|---:|
| OrcaSecureStorage (key) 🔒 | 2 | 6 | 31 | 183 | 333 |
| Hive CE (encrypted) 🔒 | **1** | 5 | 33 | 174 | **318** |
| SharedPreferences | **1** | **4** | 16 | stopped (> 40 s) | stopped (> 40 s) |
| get_secure_storage 1.0.5 🔒 | 2 | 9 | stopped (> 40 s) | stopped (> 40 s) | stopped (> 40 s) |
| get_storage | 3 | 7 | stopped (> 40 s) | stopped (> 40 s) | stopped (> 40 s) |
| sqflite | **1** | **4** | **6** | **13** | stopped (> 40 s) |

**Peak memory while writing every entry (MB)**

| Storage | 50 | 500 | 5,000 | 50,000 | 100,000 |
|---|---:|---:|---:|---:|---:|
| OrcaSecureStorage (key) 🔒 | 2 | 6 | 31 | 154 | 285 |
| Hive CE (encrypted) 🔒 | 3 | 7 | 15 | 94 | **183** |
| SharedPreferences | **1** | **4** | **12** | stopped (> 40 s) | stopped (> 40 s) |
| get_secure_storage 1.0.5 🔒 | 6 | 30 | stopped (> 40 s) | stopped (> 40 s) | stopped (> 40 s) |
| get_storage | 53 | 25 | stopped (> 40 s) | stopped (> 40 s) | stopped (> 40 s) |
| sqflite | **1** | **4** | 51 | **59** | stopped (> 40 s) |

**Longest UI stall while opening (ms)**

| Storage | 50 | 500 | 5,000 | 50,000 | 100,000 |
|---|---:|---:|---:|---:|---:|
| OrcaSecureStorage (key) 🔒 | 3 | 3 | **2** | 3 | **5** |
| Hive CE (encrypted) 🔒 | 3 | 9 | 56 | 459 | 908 |
| SharedPreferences | **0** | **2** | 10 | stopped (> 40 s) | stopped (> 40 s) |
| get_secure_storage 1.0.5 🔒 | 9 | 17 | stopped (> 40 s) | stopped (> 40 s) | stopped (> 40 s) |
| get_storage | 3 | 41 | stopped (> 40 s) | stopped (> 40 s) | stopped (> 40 s) |
| sqflite | 2 | **2** | 3 | **2** | stopped (> 40 s) |

In short: OrcaSecureStorage writes 7–24× and deletes 8–33× faster than
encrypted Hive, and opens without blocking the UI (Hive decodes the whole
box on the UI isolate: about 0.9 s at 100,000 entries). It uses less memory
than Hive right after opening and about the same once every entry has been
read. It uses more while writing, since by default it keeps every written
value as objects as well as its JSON in the background isolate; `writeAll`
and `keepWrittenObjects: false` keep the text only, which brings it below
Hive at large sizes (see [below](#keeping-written-values-as-text-keepwrittenobjects)). sqflite uses the least memory (it reads from disk on demand)
but is the slowest to write. SharedPreferences, get_secure_storage and
get_storage do not finish 50,000 writes within 40 s. Full results:
[benchmarkapp/results/2026-10-04_comparison_40s.md](../benchmarkapp/results/2026-10-04_comparison_40s.md).

## Keeping written values as text: `keepWrittenObjects`
By default `write` keeps the object you wrote, and `read` returns that same
object. With `keepWrittenObjects: false`, every `write` keeps the value's
JSON text instead, as `writeAll` does:
```dart
await OrcaSecureStorage.init(encryptionKey: key, keepWrittenObjects: false);
```

What changes for values stored as text (with this option, or by
`writeAll`): `read` returns a new object (decoded the first time it is read,
a few microseconds for a typical record), not the instance you wrote; and
changing that instance in place and calling `save()` does not store the
change: `write` the value again. The default keeps today's behaviour.

Memory the container added after writing, records of about 330 bytes of
JSON, macOS release build (medians of 3 runs;
[measurements](../benchmarkapp/results/2026-10-04_write_memory.md)):

| Records (JSON) | `write`, objects kept (default) | `keepWrittenObjects: false` | `writeAll`, 1,000 per call | Hive CE (encrypted) |
|---|---:|---:|---:|---:|
| 500 (0.2 MB) | 6 MB | 6 MB | 6 MB | 6 MB |
| 1,000 (0.3 MB) | 9 MB | 7 MB | 8 MB | 7 MB |
| 5,000 (1.6 MB) | 30 MB | 22 MB | 24 MB | 15 MB |
| 10,000 (3.2 MB) | 44 MB | 31 MB | 33 MB | 24 MB |
| 100,000 (32 MB) | 277 MB | 113 MB | 115 MB | 182 MB |

Up to about 1,000 records the difference is within the fixed cost of the
container (its background isolate), so keep the default. From about 5,000
records, and for imports and syncs, text saves a quarter to three fifths of
the memory; writing is as fast or slightly faster. Reopening the data later
is the same either way: values are always decoded when first read after
opening.
