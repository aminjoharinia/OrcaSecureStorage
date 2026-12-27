# Migration, passwords and recovery

## Password or encryption key
Prefer an `encryptionKey`, as in the [quick start](../README.md#quick-start). A password written in your Dart code
can be read out of the app binary by anyone who has it, so it does little
more than hide the data; a key in the Keychain or Keystore stays out of the
binary. A key also opens faster: a `password` is turned into the AES key
with PBKDF2 (600,000 iterations, about 40 ms per container when it is
opened). Use `password` for a passphrase the user types in, or to read data
written with one, such as get_secure_storage 1.x files:
```dart
await OrcaSecureStorage.init(password: userPassphrase);
```
To move existing password-protected data (including 1.x files) to a key, pass
both once; files are read with the password and rewritten with the key:
```dart
await OrcaSecureStorage.init(password: 'strongpassword', encryptionKey: key);
```
After that, the key alone opens them. A key alone cannot open files that are
still protected by the password.

If your app was released with get_secure_storage 1.x, **keep passing the
password with the key for good**. 1.x files can still turn up after the
conversion: a user who updates late, or a phone backup from before the update
restored on a new device. Passing the password costs nothing when there is
no 1.x file: the 1.x key is only derived when one is found, and the
password's PBKDF2 only runs for files written with a password.

If a container has no `.oss` file yet and its 1.x file is encrypted, `init`
without the password throws a `LegacyPasswordRequiredException` and writes
nothing, so the 1.x file can still be converted by a later `init` with the
password. (Opening it empty would write an empty `.oss`, which hides the 1.x
file from every later start.) To discard the 1.x data on purpose, call
`OrcaSecureStorage.deleteContainer(container)` and open it again:
```dart
try {
  await OrcaSecureStorage.init(encryptionKey: key);
} on LegacyPasswordRequiredException {
  await OrcaSecureStorage.init(password: legacyPassword, encryptionKey: key);
}
```
With a wrong password, `init` throws a `LegacyFileRejectedException` and also
writes nothing; call it again with the right one. An app that catches this
must not go on as if the container were empty.


## Files from other packages
When a container has no `.oss` file yet, its files from get_secure_storage 1.x
or GetStorage (`<container>.gs` / `<container>.bak`) are read once, written as
`.oss`, and left untouched. The default container also picks up the old
default `GetSecureStorage.gs`. get_secure_storage 1.x cannot read `.oss` files.

With a password, a file that is not encrypted (for example one written by
GetStorage or without a password) is not loaded: `init` throws a
`LegacyFileRejectedException` and writes nothing. To load such a file once and
encrypt it, pass `migrateUnencrypted: true`:
```dart
await OrcaSecureStorage.init(password: 'strongpassword', migrateUnencrypted: true);
```
An encrypted `.oss` file opened with neither a password nor a key is refused:
`init` throws a `StateError` and leaves the file as it is. A file that cannot
be read or written at the moment (no permission, disk full) makes `init` throw
a `FileSystemException`, also without changing anything; call `init` again
later.

A `.oss` file that cannot be accepted (wrong password, tampering) is kept as
`<container>.oss.rejected` before the container starts empty (with the
backup as `.ossbak.rejected` when it differs, and the change log as
`.osslog.rejected`). Up to five copies of each are kept (`.rejected.2` …
`.rejected.5`); a file identical to a copy already kept is not copied again.
Copies are deleted automatically 30 days after they were last rejected, when
the container is next opened. To get the data back, rename a copy to
`<container>.oss` and open it with the original password or key. Repeated
`.rejected` files usually mean the app passes a different key on each start,
for example a key from `generateKey()` that is not kept in secure storage.

## Web: from version 2 to 3

Version 2 kept containers in the browser's `localStorage`; version 3 moves them
to IndexedDB when they are opened. There is nothing to do. Pass the same key or
password as before.

- The old value stays unchanged for 30 days, then it is deleted.
- If you go back to version 2 in that time, it has the data from the day of the
  move. What it changes is taken over when version 3 runs again; a key changed
  in both keeps the value of version 3.
- After an `erase`, what version 2 stores in the next 30 days is ignored and
  then deleted, so that a tab still open cannot bring erased data back.
- With a wrong key the container starts empty, but the old value is kept, and
  used if the right key is given within the 30 days.
  1.x data is different: with a wrong password, or if it is not encrypted and
  `migrateUnencrypted` is off, `init` throws a `LegacyFileRejectedException`
  and stores nothing, however long that goes on.
