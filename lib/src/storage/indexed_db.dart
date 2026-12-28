import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:web/web.dart' as web;

import '../codec.dart';
import '../log.dart';
import '../value.dart';
import 'local_storage.dart';
import 'slices.dart';
import 'web_backend.dart';
import 'web_platform.dart';

/// What a container's stored data consists of right now. Every save checks
/// and replaces it in one transaction, so a save based on older data fails
/// and is tried again on top of the newer data.
extension type _Head._(JSObject _) implements JSObject {
  external factory _Head({
    String log,
    int seq,
    int base,
    int logBytes,
    int snapshotBytes,
  });

  /// Random, new for a new container and after an erase. Log records are
  /// bound to it and to their number, not to a snapshot: they stay valid when
  /// the log is folded.
  external String get log;
  external int get seq; // the last log record
  external int get base; // the last log record included in the snapshot
  external int get logBytes;
  external int get snapshotBytes;

  bool sameAs(_Head? other) => log == other?.log && seq == other?.seq;
}

/// An unreadable container that was set aside.
extension type _Rejected._(JSObject _) implements JSObject {
  external factory _Rejected({
    int at, // milliseconds since 1970
    _Head head,
    JSArray<JSUint8Array>? snapshot,
    JSArray<JSUint8Array> records,
  });
  external int get at;
  external _Head get head;
}

/// What is known about the container's value in localStorage, where version 2
/// stored it.
extension type _Old._(JSObject _) implements JSObject {
  external factory _Old({
    String hash,
    int at,
    _Head? baseHead,
    JSArray<JSUint8Array>? base,
    bool unreadable,
    bool erased,
    bool remove,
  });

  /// SHA-256 of the value last taken over (or ignored). Any other value was
  /// stored by an old version since.
  external String get hash;
  external int get at; // when, in milliseconds since 1970

  /// The values it held, as a snapshot: comparing them with a newer value
  /// tells what the old version changed.
  external _Head? get baseHead;
  external JSArray<JSUint8Array>? get base;

  /// It could not be read. A later open with the right key can still use it.
  external bool get unreadable;

  /// The container was erased at [at].
  external bool get erased;

  /// The value is no longer needed; delete it if it is still there.
  external bool get remove;
}

/// A container as it is stored, read in one transaction. [records] are those
/// after number [from]; [snapshot] is null if it was not needed.
typedef _Stored = ({
  _Head head,
  JSArray<JSUint8Array>? snapshot,
  int from,
  JSArray<JSUint8Array> records,
});

/// A container in IndexedDB: an encrypted snapshot and a log of encrypted
/// changes, so that a change stores a small record instead of everything.
///
/// Object stores, by container name:
/// - `heads`: the [_Head].
/// - `snapshots`: a list of a manifest and the pieces, about [pieceLength] of
///   JSON each, all in the format of `.oss` files. The manifest holds the
///   pieces' fingerprints, so none can be left out or swapped.
/// - `log`: [container, sequence number] -> a record as in `.osslog` files.
/// - `rejected`: [container, 1 to 5] -> [_Rejected].
/// - `old`: the [_Old].
///
/// A container of version 2 is moved here from localStorage when it is opened,
/// in one transaction. Its old value stays for [oldRetention], unchanged: a
/// tab still running version 2, or an app that went back to it, goes on using
/// it, and what it changes there is taken over ([_mergeOld]).
///
/// Folding the log into a new snapshot works on the stored data only, never
/// on the values in memory: those may have been changed in place without a
/// save, even to something that cannot be stored.
class IndexedDbStorage implements WebBackend {
  IndexedDbStorage(this.name, this.subject);

  final String name;

  /// The values, with listeners. Changes of other tabs arrive here too.
  final ValueStorage<Map<String, dynamic>> subject;
  Map<String, dynamic> get _data => subject.value!;

  static const databaseName = 'orca_secure_storage';
  static const _stores = ['heads', 'snapshots', 'log', 'rejected', 'old'];

  /// The log is folded into a new snapshot, in the background, once it is
  /// larger than the snapshot and this.
  static const minLogBytesBeforeFold = 64 * 1024;
  static const pieceLength = 256 * 1024;

  /// Pieces read or written at a time; the browser works on them in parallel.
  static const _parallel = 4;

  /// As for files: copies of unreadable data, and how long they are kept.
  static const _maxRejected = 5;
  static const rejectedRetention = Duration(days: 30);

  /// How long the value in localStorage is kept after it was last used.
  static const oldRetention = Duration(days: 30);

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// Called between the steps that change what is stored. Tests stop there,
  /// as if the page were closed.
  @visibleForTesting
  static Future<void> Function(String step)? onStep;
  static Future<void> step(String name) async => onStep?.call(name);

  late StorageCodec _codec;

  /// Reads values of version 2: a password makes a different key for each
  /// file, so [_codec] must not be used for theirs.
  late StorageCodec _oldCodec;

  /// Reads data that is not encrypted, to encrypt it (`migrateUnencrypted`).
  final StorageCodec _plainCodec = _newCodec(const StorageCodecConfig());
  String _durability = 'strict';

  /// The stored state that the values are based on.
  _Head? _head;

  /// The data of [_head], as it is stored (compressed and encrypted). Another
  /// tab may have replaced it since; only this tells which values that tab
  /// changed, and which were changed in place here.
  _Base? _base;

  /// Not saved yet: the JSON text of each changed key, null if removed. These
  /// keys keep this tab's value when others save.
  Map<String, String?> _dirty = {};
  bool _cleared = false;
  bool _checkAll = false;

  /// Keys with a value that JSON cannot hold, changed in place and found by a
  /// save(). They stay as last stored and are tried again by every save.
  final Set<String> _bad = {};

  /// Another tab saved, so [_head] is out of date.
  bool _stale = false;
  bool _catchUpQueued = false;

  web.BroadcastChannel? _channel; // set once open
  AppLifecycleListener? _lifecycle;
  final SaveQueue _work = SaveQueue();
  Future<void>? _folding;
  bool _closed = false;

  JSFunction? _storageListener;
  bool _mergeOldQueued = false;

  /// Called when a save was stored.
  void Function()? onSaved;

  /// Whether [init] failed because a new container could not be stored.
  bool creationFailed = false;

  /// Snapshots written and saves retried so far, for tests and the benchmark.
  int snapshots = 0, conflicts = 0;

  /// Completes when no fold is running. For tests and the benchmark.
  Future<void> get folded async => _folding;

  /// Log records not in the snapshot yet, and all stored bytes.
  int get logRecords => (_head?.seq ?? 0) - (_head?.base ?? 0);
  int get storedBytes => (_head?.snapshotBytes ?? 0) + (_head?.logBytes ?? 0);

  static StorageCodec _newCodec(StorageCodecConfig config) => StorageCodec(
    config,
    compressAsync: hasGzip ? gzipBytes : null,
    decompressAsync: hasGzip ? gunzipBytes : null,
  );

  // ---- Opening -----------------------------------------------------------

  /// Opens the database; whether it has the container. Throws if IndexedDB
  /// is not available.
  Future<bool> connect() async {
    final head = await _transact('readonly', (transaction, result) {
      _get(
        transaction.objectStore('heads').get(name.toJS),
        (value) => result(value),
      );
    });
    return head != null;
  }

  @override
  Future<void> init(
    Map<String, dynamic>? initialData,
    StorageCodecConfig config,
    Durability durability,
  ) async {
    _codec = _newCodec(config);
    _oldCodec = _newCodec(config);
    _durability = durability == Durability.os ? 'relaxed' : 'strict';
    // A copy: the caller's map may be const, and must not change with ours.
    subject.value = <String, dynamic>{...?initialData};
    var opened = false;
    while (!opened) {
      final stored = await _read(null);
      // Each fails if another tab stores the container first: read again.
      if (stored != null) {
        opened = await _open(stored);
        continue;
      }
      OldData? old;
      await LocalStorage.whileUnchanged(
        name,
        () async => old = await LocalStorage.readOld(name, _codec),
      );
      await step('old data read');
      opened = old == null ? await _create() : await _migrate(old!);
    }
    try {
      await _mergeOld();
    } catch (e) {
      // The container is open; tried again at the next open.
      logError('Could not take over changes of an older version to $name ($e)');
    }
    final listener = _storageListener = ((web.StorageEvent event) {
      if (event.key == name) _mergeOldSoon();
    }).toJS;
    web.window.addEventListener('storage', listener);
    if (web.window.has('BroadcastChannel')) {
      final channel = _channel = web.BroadcastChannel('$databaseName:$name');
      channel.onmessage = ((web.Event _) => _catchUpSoon()).toJS;
    }
    try {
      // A tab that was frozen may have missed messages.
      _lifecycle = AppLifecycleListener(
        onShow: () {
          _catchUpSoon();
          _mergeOldSoon();
        },
      );
    } catch (_) {
      // No Flutter binding (plain Dart).
    }
    _catchUpSoon(); // stored between the read and now
    _deleteExpiredRejected().catchError((Object e) {
      logError('Could not delete old rejected copies of $name ($e)');
    }).ignore();
  }

  Future<bool> _create() async {
    // Refuse initial data that cannot be stored before anything is written.
    final texts = <String, String?>{
      for (final MapEntry(:key, :value) in _data.entries)
        key: json.encode(value),
    };
    creationFailed = true;
    final head = await _storeSnapshot(
      null,
      _randomId(),
      0,
      texts,
      (stored) => stored == null,
    );
    creationFailed = false;
    if (head != null) _head = head;
    return head != null;
  }

  /// Stores [old] here. Until that is done nothing has changed; afterwards
  /// localStorage is not needed to open the container.
  Future<bool> _migrate(OldData old) async {
    final slices = Slices();
    final values = <String, dynamic>{};
    for (final MapEntry(:key, value: text) in old.texts.entries) {
      values[key] = json.decode(text!);
      if (slices.due) await slices.pause();
    }
    final stored = old.stored;
    final hash = stored == null ? '' : await _hashOf(stored);
    creationFailed = true;
    final head = await _storeSnapshot(
      null,
      _randomId(),
      0,
      old.texts,
      (stored) => stored == null,
      also: (transaction, head, pieces) {
        // Data from the default container's old name is not what version 2 has
        // under the current one, so it can not be compared with that later.
        final comparable = !old.unreadable && !old.fromLegacyName;
        _putOld(
          transaction,
          hash: hash,
          baseHead: comparable ? head : null,
          base: comparable ? pieces : null,
          unreadable: old.unreadable,
        );
      },
    );
    creationFailed = false;
    if (head == null) return false;
    await step('migrated');
    if (old.fromLegacyName) LocalStorage.markLegacyChecked(name);
    _head = head;
    subject.value = values;
    return true;
  }

  Future<bool> _open(_Stored stored) async {
    final head = stored.head;
    final slices = Slices();
    final values = <String, dynamic>{};
    final _Changes changes;
    final bool convert;
    try {
      final (manifest, pieces) = await _checkSnapshot(stored);
      await for (final (text, _) in _texts(pieces, manifest)) {
        values.addAll(json.decode(text) as Map<String, dynamic>);
        if (slices.due) await slices.pause();
      }
      changes = await _changesIn(stored, manifest.codec, slices);
      convert = manifest.needsRewrite;
    } on EncryptedFileWithoutKey {
      // Starting empty would go on unencrypted.
      throw StateError(
        'The container "$name" is encrypted. Pass its '
        'encryptionKey or password to init.',
      );
    } catch (e) {
      if (!isUnreadable(e)) rethrow;
      // Keep the unreadable data instead of destroying it, then start empty.
      logError('Can not read box $name ($e)');
      await _setAside(stored);
      final fresh = await _storeSnapshot(
        null,
        _randomId(),
        0,
        const {},
        head.sameAs,
      );
      if (fresh == null) return false;
      _head = fresh;
      subject.value = <String, dynamic>{};
      return true;
    }
    changes.texts.forEach((key, text) {
      text == null ? values.remove(key) : values[key] = json.decode(text);
    });
    var opened = head;
    if (convert || changes.damaged) {
      // Written again before init returns, so that later saves and opens can
      // rely on it.
      if (changes.damaged) {
        logError(
          'The change log of $name is damaged; '
          '${changes.count} of ${head.seq - stored.from} records were used',
        );
        await _setAside(stored);
      }
      final old = convert ? await _readOldNote() : null;
      final base = old?.base == null ? null : await _convertBase(old!);
      final fresh = await _storeSnapshot(
        stored,
        head.log,
        head.seq + 1,
        changes.texts,
        head.sameAs,
        convert: convert,
        also: (transaction, _, _) {
          if (old?.base == null) return;
          _putOld(
            transaction,
            hash: old!.hash,
            at: old.at,
            baseHead: base == null ? null : old.baseHead,
            base: base,
          );
        },
      );
      if (fresh == null) return false;
      opened = fresh;
    }
    _head = opened;
    if (identical(opened, head)) _base = _Base.of(stored);
    subject.value = values;
    return true;
  }

  // ---- Changes -----------------------------------------------------------

  @override
  void write(String key, dynamic value) {
    // Encoded before storing it: this refuses a value that cannot be.
    final text = json.encode(value);
    _dirty[key] = text;
    _bad.remove(key);
    subject
      ..value![key] = value
      ..changeValue(key, value);
  }

  @override
  void writeAll(Map<String, dynamic> values) {
    // Refuse the whole batch if any value cannot be encoded.
    final texts = <String, String?>{
      for (final MapEntry(:key, :value) in values.entries)
        key: json.encode(value),
    };
    // Store everything before notifying: a listener that throws must not
    // leave part of the batch out.
    if (_dirty.isEmpty) {
      _dirty = texts;
    } else {
      _dirty.addAll(texts);
    }
    if (_bad.isNotEmpty) _bad.removeAll(values.keys);
    final data = _data..addAll(values);
    values.forEach((key, value) {
      // Skip a key that a listener has changed since; it was notified then.
      if (identical(data[key], value)) subject.changeValue(key, value);
    });
  }

  @override
  void remove(String key) {
    _dirty[key] = null;
    _bad.remove(key);
    subject
      ..value?.remove(key)
      ..changeValue(key, null);
  }

  @override
  void clear() {
    _dirty = {};
    _bad.clear();
    _cleared = true;
    final removed = erasedChanges(_data.keys);
    subject
      ..value?.clear()
      ..changeValues(removed);
  }

  @override
  void markAllDirty() => _checkAll = true;

  /// Saves do not wait for more changes here.
  @override
  void saveNow() {}

  @override
  Future<void> flush() => _work.add(_save);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _channel?.close();
    web.window.removeEventListener('storage', _storageListener);
    _lifecycle?.dispose();
    await _work.add(() {});
    await _folding;
    _db?.close();
    _db = null;
  }

  // ---- Saving ------------------------------------------------------------

  Future<void> _save() async {
    if (_checkAll) await _findChangesInPlace();
    Object? badError;
    StackTrace? badStack;
    for (final key in _bad.toList()) {
      try {
        if (_data.containsKey(key)) _dirty[key] = json.encode(_data[key]);
        _bad.remove(key);
      } on JsonUnsupportedObjectError catch (e, s) {
        badError ??= e;
        badStack ??= s;
      }
    }
    while (_cleared || _dirty.isNotEmpty) {
      await _catchUp();
      final (batch, cleared) = (_dirty, _cleared);
      _dirty = {};
      _cleared = false;
      void takeBack() {
        if (_cleared) return; // erased since: the batch is gone too
        _cleared = cleared;
        for (final MapEntry(:key, :value) in batch.entries) {
          _dirty.putIfAbsent(key, () => value);
        }
      }

      // Or the empty container would be filled with the data of its old name.
      if (cleared && LocalStorage.isLegacyUnchecked(name)) {
        LocalStorage.markLegacyChecked(name);
      }
      _Head? stored;
      try {
        stored = await _store(batch, cleared);
      } catch (_) {
        takeBack();
        rethrow;
      }
      if (stored != null) {
        _saved(stored);
        if (cleared) {
          await step('erased');
          await _mergeOld(); // removes the old value
        }
        break;
      }
      // Another tab was first. Take over its changes, then try again.
      conflicts++;
      takeBack();
      _stale = true;
    }
    if (badError != null) Error.throwWithStackTrace(badError, badStack!);
  }

  void _saved(_Head head) {
    _head = head;
    onSaved?.call();
    _channel?.postMessage(null);
    if (head.logBytes > max(minLogBytesBeforeFold, head.snapshotBytes)) {
      _foldSoon();
    }
  }

  /// For a save(): compares every value with what this tab last saw stored and
  /// marks those that differ as changed, so that only they are saved. What
  /// another tab stored since is not a change made here.
  Future<void> _findChangesInPlace() async {
    _checkAll = false;
    try {
      final base = _base;
      final texts = base == null || _cleared
          ? const <String, String?>{}
          : await _allTexts(base.stored, base.seq);
      final slices = Slices();
      for (final key in _data.keys.toList(growable: false)) {
        // Read now: it may have been written, removed or erased meanwhile.
        if (_data.containsKey(key)) {
          try {
            final text = json.encode(_data[key]);
            // A value that was written but not saved yet can have been changed
            // in place since, too.
            final known = _dirty.containsKey(key) ? _dirty[key] : texts[key];
            if (text != known) _dirty[key] = text;
          } on JsonUnsupportedObjectError {
            _bad.add(key);
          }
        }
        if (slices.due) await slices.pause();
      }
    } catch (_) {
      _checkAll = true;
      rethrow;
    }
    // With nothing to save, this is still to end with what other tabs stored.
    _stale = true;
    await _catchUp();
  }

  /// Stores [batch]: as log records, or in a new snapshot when that is no
  /// more work. An erase always writes a snapshot, so the erased data is gone
  /// from the database. Returns null, having stored nothing, if another tab
  /// saved since [_head].
  Future<_Head?> _store(
    Map<String, String?> batch,
    bool cleared, {
    void Function(web.IDBTransaction)? also,
  }) async {
    final known = _head;
    bool fits(_Head? stored) =>
        known == null ? stored == null : known.sameAs(stored);

    if (known == null || cleared) {
      final old = web.window.localStorage.getItem(name);
      final hash = old == null ? null : await _hashOf(old);
      return _storeSnapshot(
        null,
        _randomId(),
        0,
        batch,
        fits,
        also: (transaction, _, _) {
          if (!cleared) return;
          // Forget the old value in the same step, or it would come back.
          final notes = transaction.objectStore('old');
          _get(notes.get(name.toJS), (note) {
            if (note == null && hash == null) return;
            _putOld(
              transaction,
              hash: hash ?? (note as _Old).hash,
              erased: true,
              remove: true,
            );
          });
        },
      );
    }
    var length = 0;
    for (final text in batch.values) {
      length += text?.length ?? 0;
    }
    if (length > max(minLogBytesBeforeFold, known.snapshotBytes)) {
      final stored = await _read(null);
      if (stored == null || !fits(stored.head)) return null;
      final (manifest, _) = await _checkSnapshot(stored);
      final changes = await _changesIn(stored, manifest.codec, Slices());
      if (changes.damaged) throw _unreadable();
      changes.texts.addAll(batch);
      return _storeSnapshot(
        stored,
        known.log,
        known.seq + 1,
        changes.texts,
        fits,
        also: (transaction, _, _) => also?.call(transaction),
      );
    }

    final id = hexDecode(known.log);
    final records = <Uint8List>[];
    var bytes = 0;
    await for (final payload in _payloads(batch)) {
      final record = await _codec.encodeLogRecord(
        payload,
        id,
        known.seq + records.length + 1,
      );
      records.add(record);
      bytes += record.length;
    }
    final head = await _commit(fits, (stored, transaction) {
      final log = transaction.objectStore('log');
      var seq = stored!.seq;
      for (final record in records) {
        log.put(record.toJS, _key(++seq));
      }
      also?.call(transaction);
      // From the stored head: a fold may have changed the rest of it.
      return _Head(
        log: stored.log,
        seq: seq,
        base: stored.base,
        logBytes: stored.logBytes + bytes,
        snapshotBytes: stored.snapshotBytes,
      );
    });
    if (head != null) {
      _head = head;
      _base!.records.addAll([for (final record in records) record.toJS]);
    }
    return head;
  }

  static String _randomId() {
    final random = Random.secure();
    return hexEncode(List.generate(16, (_) => random.nextInt(256)));
  }

  /// [batch] as payloads of log records of about [pieceLength].
  Stream<String> _payloads(Map<String, String?> batch) async* {
    final slices = Slices();
    var set = StringBuffer();
    var removed = <String>[];
    String payload() => '{"r":false,"s":{$set},"d":${json.encode(removed)}}';
    for (final MapEntry(:key, value: text) in batch.entries) {
      if (text == null) {
        removed.add(key);
      } else {
        if (set.isNotEmpty) set.write(',');
        set
          ..write(json.encode(key))
          ..write(':')
          ..write(text);
      }
      if (set.length > pieceLength) {
        yield payload();
        set = StringBuffer();
        removed = [];
      }
      if (slices.due) await slices.pause();
    }
    if (set.isNotEmpty || removed.isNotEmpty) yield payload();
  }

  /// Replaces the snapshot and the log by a snapshot of [old] with [changes],
  /// if the stored head [fits]. Pieces of [old] that nothing changed are
  /// kept as they are, unless all are to be [convert]ed to other encryption.
  /// The new state becomes [_head] and [_base].
  Future<_Head?> _storeSnapshot(
    _Stored? old,
    String log,
    int seq,
    Map<String, String?> changes,
    bool Function(_Head? stored) fits, {
    bool convert = false,
    void Function(web.IDBTransaction, _Head head, JSArray<JSUint8Array> pieces)?
    also,
  }) async {
    final snapshot = await _encodeSnapshot(
      old,
      log,
      seq,
      changes,
      convert: convert,
    );
    await step('before storing a snapshot');
    final stored = await _commit(fits, (_, transaction) {
      transaction.objectStore('snapshots').put(snapshot.pieces, name.toJS);
      transaction.objectStore('log').delete(_keys(0));
      final head = _Head(
        log: log,
        seq: seq,
        base: seq,
        logBytes: 0,
        snapshotBytes: snapshot.bytes,
      );
      also?.call(transaction, head, snapshot.pieces);
      return head;
    });
    if (stored != null) {
      _head = stored;
      _base = _Base(log, seq, snapshot.pieces, []);
    }
    return stored;
  }

  Future<({String log, JSArray<JSUint8Array> pieces, int bytes})>
  _encodeSnapshot(
    _Stored? old,
    String log,
    int upTo,
    Map<String, String?> changes, {
    bool convert = false,
  }) async {
    final slices = Slices();
    final left = Map.of(changes);
    final running = Queue<Future<(JSUint8Array, String)>>();
    final pieces = <JSUint8Array>[];
    final fingerprints = <String>[];

    Future<(JSUint8Array, String)> encode(String text) async {
      final bytes = await _codec.encode(text);
      return (bytes.toJS, hexEncode(await StorageCodec.fingerprintOf(bytes)));
    }

    Future<void> add(Future<(JSUint8Array, String)> piece) async {
      running.add(piece..ignore());
      if (running.length < _parallel) return;
      final (bytes, fingerprint) = await running.removeFirst();
      pieces.add(bytes);
      fingerprints.add(fingerprint);
    }

    var text = StringBuffer();
    Future<void> finishPiece() {
      final piece = '{$text}';
      text = StringBuffer();
      return add(encode(piece));
    }

    Future<void> put(String key, String value) async {
      if (text.isNotEmpty) text.write(',');
      text
        ..write(json.encode(key))
        ..write(':')
        ..write(value);
      if (text.length > pieceLength) await finishPiece();
      if (slices.due) await slices.pause();
    }

    // The first one alone: with a password it derives the key.
    await _codec.encode('{}');
    if (old != null) {
      final (manifest, oldPieces) = await _checkSnapshot(old);
      await for (final (json, i) in _texts(oldPieces, manifest)) {
        final values = splitDocument(json);
        if (!convert && text.isEmpty && !values.keys.any(left.containsKey)) {
          await add(Future.value((oldPieces[i], manifest.fingerprints[i])));
        } else {
          for (final MapEntry(:key, :value) in values.entries) {
            final current = left.containsKey(key) ? left.remove(key) : value;
            if (current != null) await put(key, current);
          }
          // A small rest is joined with the next piece.
          if (text.length > pieceLength ~/ 2) await finishPiece();
        }
        if (slices.due) await slices.pause();
      }
    }
    for (final MapEntry(:key, :value) in left.entries) {
      if (value != null) await put(key, value);
    }
    if (text.isNotEmpty) await finishPiece();
    for (final piece in running) {
      final (bytes, fingerprint) = await piece;
      pieces.add(bytes);
      fingerprints.add(fingerprint);
    }
    final manifest = await _codec.encode(
      json.encode({'log': log, 'upTo': upTo, 'pieces': fingerprints}),
    );
    snapshots++;
    return (
      log: log,
      pieces: [manifest.toJS, ...pieces].toJS,
      bytes: pieces.fold(
        manifest.length,
        (sum, piece) => sum + piece.toDart.length,
      ),
    );
  }

  // ---- Folding -----------------------------------------------------------

  void _foldSoon() {
    if (_folding != null || _closed) return;
    _folding = _fold()
        .catchError((Object e) {
          // The log keeps everything, so nothing is lost; the next save tries
          // again.
          logError('Could not fold the change log of $name ($e)');
        })
        .whenComplete(() => _folding = null);
  }

  /// Replaces the snapshot by one that includes the log so far. Saves go on
  /// meanwhile, here and in other tabs: their records stay in the log.
  Future<void> _fold() async {
    final stored = await _read(null);
    if (stored == null) return;
    final from = stored.head;
    final (manifest, _) = await _checkSnapshot(stored);
    final changes = await _changesIn(stored, manifest.codec, Slices());
    if (changes.damaged) throw _unreadable();
    final snapshot = await _encodeSnapshot(
      stored,
      from.log,
      from.seq,
      changes.texts,
    );
    final folded = await _commit(
      // Not if the container was erased, or folded by another tab.
      (now) => now?.log == from.log && now?.base == from.base,
      (now, transaction) {
        transaction.objectStore('snapshots').put(snapshot.pieces, name.toJS);
        transaction.objectStore('log').delete(_keys(0, from.seq));
        return _Head(
          log: now!.log,
          seq: now.seq,
          base: from.seq,
          logBytes: now.logBytes - from.logBytes,
          snapshotBytes: snapshot.bytes,
        );
      },
    );
    if (folded == null) return;
    // The same data, with fewer records to keep. Not if this tab has yet to
    // read some of those that were folded.
    final base = _base;
    if (base != null &&
        base.log == from.log &&
        base.from <= from.seq &&
        base.seq >= from.seq) {
      _base = _Base(
        from.log,
        from.seq,
        snapshot.pieces,
        base.records.sublist(from.seq - base.from),
      );
    }
    // Only if no other tab saved: then its records are still to be read.
    if (folded.sameAs(_head)) _head = folded;
  }

  // ---- Reading -----------------------------------------------------------

  void _catchUpSoon() {
    _stale = true;
    if (_catchUpQueued || _closed) return;
    _catchUpQueued = true;
    _work
        .add(() {
          _catchUpQueued = false;
          return _catchUp();
        })
        .catchError((Object e) {
          logError('Can not read what another tab stored in $name ($e)');
        })
        .ignore();
  }

  /// Applies what other tabs stored since [_head] to the values and tells
  /// listeners, except for keys changed here and not saved yet.
  Future<void> _catchUp() async {
    if (_closed || !_stale) return;
    final known = _head;
    final stored = await _read(known);
    _stale = false;
    if (stored == null) {
      // Deleted by another tab, or with the site's data. This tab must not
      // store the deleted data again; its own unsaved changes are kept.
      if (known == null) return;
      _head = _base = null;
      if (!_cleared) _apply(const {}, _data.keys.toSet());
      return;
    }
    final head = stored.head;
    final slices = Slices();
    try {
      final changed = <String, dynamic>{};
      final removed = <String>{};
      final base = _base;
      if (known != null && head.log == known.log && stored.from <= known.seq) {
        // Everything new is in the log.
        final newer = (
          head: head,
          snapshot: null,
          from: known.seq,
          records: stored.records.toDart.sublist(known.seq - stored.from).toJS,
        );
        final changes = await _changesIn(newer, _codec, slices);
        if (changes.damaged) throw _unreadable();
        for (final MapEntry(:key, value: text) in changes.texts.entries) {
          text == null ? removed.add(key) : changed[key] = json.decode(text);
        }
      } else {
        // Compared with what was stored before, not with the values: those may
        // have been changed in place here, which is not saved yet.
        final before = base == null
            ? const <String, String?>{}
            : await _allTexts(base.stored, base.seq);
        final now = await _allTexts(stored, head.seq);
        for (final MapEntry(:key, value: text) in now.entries) {
          if (text != null && text != before[key]) {
            final value = json.decode(text);
            if (_differs(key, value)) changed[key] = value;
          }
          if (slices.due) await slices.pause();
        }
        removed.addAll(before.keys.where((key) => now[key] == null));
      }
      // From here on in one step.
      if (_closed) return;
      _head = head;
      if (stored.snapshot != null) {
        _base = _Base.of(stored);
      } else {
        _base!.records.addAll(stored.records.toDart);
      }
      if (_cleared) return; // erased here since: replaces all of it
      _apply(changed, removed);
    } catch (_) {
      _stale = true;
      rethrow;
    }
  }

  bool _differs(String key, dynamic value) {
    if (!_data.containsKey(key)) return true;
    try {
      return json.encode(_data[key]) != json.encode(value);
    } on JsonUnsupportedObjectError {
      return true;
    }
  }

  void _apply(Map<String, dynamic> changed, Set<String> removed) {
    if (_cleared) return; // erased here meanwhile: that counts for these too
    final data = _data;
    final heard = <String, dynamic>{};
    changed.forEach((key, value) {
      if (!_dirty.containsKey(key)) data[key] = heard[key] = value;
    });
    for (final key in removed) {
      if (_dirty.containsKey(key) || !data.containsKey(key)) continue;
      data.remove(key);
      heard[key] = null;
    }
    if (heard.isEmpty) return;
    _bad.removeAll(heard.keys);
    try {
      subject.changeValues(heard);
    } catch (e, s) {
      // A listener's error must not stop the save this may be part of.
      Zone.current.handleUncaughtError(e, s);
    }
  }

  /// Checks that [stored]'s snapshot belongs to its log and returns its
  /// manifest and pieces.
  Future<(_Manifest, List<JSUint8Array>)> _checkSnapshot(_Stored stored) async {
    final all = stored.snapshot?.toDart ?? const [];
    if (all.isEmpty) throw _unreadable();
    final bytes = all.first.toDart;
    final doc = await _codec.decode(bytes);
    final content = json.decode(doc.plaintext) as Map<String, dynamic>;
    final manifest = _Manifest(
      (content['pieces'] as List).cast<String>(),
      // Accepted by _codec although not encrypted: it is to be encrypted.
      doc.needsRewrite && !isEncryptedFile(bytes) ? _plainCodec : _codec,
      doc.needsRewrite,
    );
    if (content['log'] != stored.head.log ||
        content['upTo'] != stored.head.base ||
        manifest.fingerprints.length != all.length - 1) {
      throw _unreadable();
    }
    return (manifest, all.sublist(1));
  }

  /// The JSON texts of [pieces], in order, with their index.
  Stream<(String, int)> _texts(
    List<JSUint8Array> pieces,
    _Manifest manifest,
  ) async* {
    Future<String> decode(int i) async {
      final bytes = pieces[i].toDart;
      if (hexEncode(await StorageCodec.fingerprintOf(bytes)) !=
          manifest.fingerprints[i]) {
        throw _unreadable();
      }
      return (await _codec.decode(bytes)).plaintext;
    }

    final running = Queue<Future<String>>();
    var next = 0;
    for (var i = 0; i < pieces.length; i++) {
      while (running.length < _parallel && next < pieces.length) {
        running.add(decode(next++)..ignore());
      }
      yield (await running.removeFirst(), i);
    }
  }

  /// The changes in [stored]'s log records, up to the first unreadable one.
  Future<_Changes> _changesIn(
    _Stored stored,
    StorageCodec codec,
    Slices slices, [
    int? upTo,
  ]) async {
    final texts = <String, String?>{};
    final id = hexDecode(stored.head.log);
    final expected = (upTo ?? stored.head.seq) - stored.from;
    final records = stored.records.toDart;
    var count = 0;
    for (final record in records.take(expected)) {
      final bytes = record.toDart;
      final payload = bytes.length < 4
          ? null
          : await codec.decodeLogRecord(
              Uint8List.sublistView(bytes, 4),
              id,
              stored.from + count + 1,
            );
      if (payload == null) break;
      final change = splitDocument(payload);
      for (final key in (json.decode(change['d']!) as List).cast<String>()) {
        texts[key] = null;
      }
      texts.addAll(splitDocument(change['s']!));
      count++;
      if (slices.due) await slices.pause();
    }
    return _Changes(texts, count, damaged: count < expected);
  }

  /// The JSON text of every value as of log record [upTo].
  Future<Map<String, String?>> _allTexts(_Stored stored, int upTo) async {
    final slices = Slices();
    final (manifest, pieces) = await _checkSnapshot(stored);
    final texts = <String, String?>{};
    await for (final (text, _) in _texts(pieces, manifest)) {
      texts.addAll(splitDocument(text));
      if (slices.due) await slices.pause();
    }
    final changes = await _changesIn(stored, manifest.codec, slices, upTo);
    if (changes.damaged) throw _unreadable();
    return texts..addAll(changes.texts);
  }

  _UnreadableError _unreadable() => _UnreadableError(
    'The stored data of "$name" can not be read. '
    'It was damaged, or another tab stored it with a different key.',
  );

  // ---- Data of version 2 in localStorage ---------------------------------

  void _mergeOldSoon() {
    if (_mergeOldQueued || _closed) return;
    _mergeOldQueued = true;
    _work
        .add(() {
          _mergeOldQueued = false;
          return _mergeOld();
        })
        .catchError((Object e) {
          logError(
            'Could not take over changes of an older version to $name ($e)',
          );
        })
        .ignore();
  }

  static Future<String> _hashOf(String stored) async =>
      hexEncode(await StorageCodec.fingerprintOf(utf8.encode(stored)));

  Future<_Old?> _readOldNote() async =>
      await _transact('readonly', (transaction, result) {
            _get(transaction.objectStore('old').get(name.toJS), result);
          })
          as _Old?;

  void _putOld(
    web.IDBTransaction transaction, {
    required String hash,
    int? at,
    _Head? baseHead,
    JSArray<JSUint8Array>? base,
    bool unreadable = false,
    bool erased = false,
    bool remove = false,
  }) => transaction
      .objectStore('old')
      .put(
        _Old(
          hash: hash,
          at: at ?? now().millisecondsSinceEpoch,
          baseHead: baseHead,
          base: base,
          unreadable: unreadable,
          erased: erased,
          remove: remove,
        ),
        name.toJS,
      );

  /// Takes over what version 2 changed in localStorage since the container was
  /// moved: in a tab that was still open, or because the app went back to it
  /// for a while. A key that was changed here as well keeps the value it has
  /// here. Then deletes the old value if its time has come.
  Future<void> _mergeOld() async {
    if (LocalStorage.isLegacyUnchecked(name)) await _mergeLegacyName();
    while (!_closed) {
      final stored = web.window.localStorage.getItem(name);
      if (stored == null) return;
      final note = await _readOldNote();
      final hash = await _hashOf(stored);
      final seen = note?.hash == hash;
      final expired =
          note != null &&
          now().millisecondsSinceEpoch - note.at > oldRetention.inMilliseconds;
      if (seen && (note!.remove || (expired && !note.unreadable))) {
        return _removeOld(stored, note);
      }
      if (seen && !note!.unreadable) return;
      if (note != null && note.erased && !expired) {
        // Most likely from a tab that still had the erased data.
        logError(
          'Ignored what an older version stored in $name after it was erased',
        );
        await _transact(
          'readwrite',
          (transaction, _) => _putOld(transaction, hash: hash, erased: true),
        );
        return;
      }

      final Map<String, String?> theirs;
      try {
        theirs = await LocalStorage.decodeOld(stored, _oldCodec);
      } catch (e) {
        if (!isUnreadable(e)) rethrow; // the next open tries again
        if (seen && expired) return _removeOld(stored, note);
        if (seen) return;
        logError('Can not read what an older version stored in $name ($e)');
        // Keep the base: a later value may be readable again.
        await _transact(
          'readwrite',
          (transaction, _) => _putOld(
            transaction,
            hash: hash,
            baseHead: note?.baseHead,
            base: note?.base,
            unreadable: true,
          ),
        );
        return;
      }
      final base = await _baseTexts(note);
      await _catchUp();
      // An erase is about to be saved, or the container was deleted in
      // another tab. The next open does this.
      if (_cleared || _head == null) return;
      final slices = Slices();
      final batch = <String, String?>{};
      for (final key in {...base.keys, ...theirs.keys}) {
        final text = theirs[key];
        if (!_sameText(base[key], text) &&
            !_dirty.containsKey(key) &&
            _sameText(base[key], _textOf(key))) {
          batch[key] = text;
        }
        if (slices.due) await slices.pause();
      }
      final next = await _encodeSnapshot(null, _randomId(), 0, theirs);
      final nextHead = _Head(
        log: next.log,
        seq: 0,
        base: 0,
        logBytes: 0,
        snapshotBytes: next.bytes,
      );
      void noteIt(web.IDBTransaction transaction) => _putOld(
        transaction,
        hash: hash,
        baseHead: nextHead,
        base: next.pieces,
      );
      await step('before merging');
      if (batch.isEmpty) {
        await _transact('readwrite', (transaction, _) => noteIt(transaction));
        return;
      }
      final head = await _store(batch, false, also: noteIt);
      if (head == null) {
        // Another tab saved, perhaps this very merge. Look again.
        _stale = true;
        continue;
      }
      await step('merged');
      _saved(head);
      _applyTexts(batch);
      return;
    }
  }

  /// Up to 2.7.1 the default container started empty next to the data under
  /// its old name. Take that over while this one is still empty.
  Future<void> _mergeLegacyName() async {
    if (_data.isEmpty && !_cleared && _dirty.isEmpty) {
      const legacyKey = OrcaSecureStorage.legacyDefaultContainer;
      final Map<String, String?> texts;
      try {
        texts = await LocalStorage.decodeOld(
          web.window.localStorage.getItem(legacyKey)!,
          _oldCodec,
        );
      } catch (e) {
        logError('Could not convert $legacyKey, left untouched ($e)');
        return;
      }
      if (texts.isNotEmpty) {
        final head = await _store(texts, false);
        if (head == null) {
          _stale = true;
          return _catchUp(); // another tab did it, or has newer data
        }
        _saved(head);
        _applyTexts(texts);
      }
    }
    LocalStorage.markLegacyChecked(name);
  }

  void _applyTexts(Map<String, String?> texts) => _apply(
    {
      for (final MapEntry(:key, value: text) in texts.entries)
        if (text != null) key: json.decode(text),
    },
    {
      for (final MapEntry(:key, value: text) in texts.entries)
        if (text == null) key,
    },
  );

  /// Deletes [stored] from localStorage. Noted first, together with dropping
  /// the base: if this stops in between, the next open deletes it.
  Future<void> _removeOld(String stored, _Old note) async {
    if (!note.remove) {
      await _transact(
        'readwrite',
        (transaction, _) =>
            _putOld(transaction, hash: note.hash, at: note.at, remove: true),
      );
      await step('old data to be deleted');
    }
    final storage = web.window.localStorage;
    if (storage.getItem(name) == stored) storage.removeItem(name);
  }

  Future<Map<String, String?>> _baseTexts(_Old? note) async {
    if (note?.base == null) return const {};
    try {
      return await _allTexts(_baseOf(note!), 0);
    } catch (e) {
      if (!isUnreadable(e)) rethrow;
      // Without it, only keys that are missing here are taken over.
      logError('Can not read the copy of the old data of $name ($e)');
      return const {};
    }
  }

  static _Stored _baseOf(_Old note) => (
    head: note.baseHead!,
    snapshot: note.base,
    from: 0,
    records: <JSUint8Array>[].toJS,
  );

  /// The base of [note], encrypted as configured now.
  Future<JSArray<JSUint8Array>?> _convertBase(_Old note) async {
    try {
      final head = note.baseHead!;
      final base = await _encodeSnapshot(
        _baseOf(note),
        head.log,
        0,
        const {},
        convert: true,
      );
      return base.pieces;
    } catch (e) {
      if (!isUnreadable(e)) rethrow;
      logError('Can not convert the copy of the old data of $name ($e)');
      return null;
    }
  }

  /// The JSON text of the value here, null if there is none.
  String? _textOf(String key) {
    if (!_data.containsKey(key)) return null;
    try {
      return json.encode(_data[key]);
    } on JsonUnsupportedObjectError {
      return ''; // changed in place: like no other text
    }
  }

  /// Whether two JSON texts are the same value: `1.0` can be written `1`.
  static bool _sameText(String? a, String? b) {
    if (a == b) return true;
    if (a == null || b == null || a.isEmpty || b.isEmpty) return false;
    return json.encode(json.decode(a)) == json.encode(json.decode(b));
  }

  // ---- Unreadable data ---------------------------------------------------

  /// Copies [stored] to the first free place in `rejected`. The same data is
  /// not copied again (its time is refreshed instead). When all places are
  /// taken, the newest copy is replaced: the earliest ones are usually the
  /// data that was there before the failures began.
  Future<void> _setAside(_Stored stored) =>
      _transact('readwrite', (transaction, _) {
        final rejected = transaction.objectStore('rejected');
        final keysRequest = rejected.getAllKeys(_keys(0));
        _get(rejected.getAll(_keys(0)), (result) {
          final copies = (result as JSArray<_Rejected>).toDart;
          final keys = (keysRequest.result as JSArray<JSAny>).toDart;
          JSAny? place;
          var newest = -1;
          for (var i = 0; i < copies.length; i++) {
            if (copies[i].head.sameAs(stored.head)) place = keys[i];
            if (newest < 0 || copies[i].at > copies[newest].at) newest = i;
          }
          if (place == null) {
            final taken = {
              for (final key in keys)
                ((key as JSArray<JSAny>).toDart[1] as JSNumber).toDartInt,
            };
            final free = [
              for (var i = 1; i <= _maxRejected; i++)
                if (!taken.contains(i)) i,
            ];
            place = free.isEmpty ? keys[newest] : _key(free.first);
          }
          rejected.put(
            _Rejected(
              at: now().millisecondsSinceEpoch,
              head: stored.head,
              snapshot: stored.snapshot,
              records: stored.records,
            ),
            place,
          );
        });
      });

  Future<void> _deleteExpiredRejected() => _transact('readwrite', (
    transaction,
    _,
  ) {
    final oldest = now().subtract(rejectedRetention).millisecondsSinceEpoch;
    final request = transaction.objectStore('rejected').openCursor(_keys(0));
    _get(request, (result) {
      final cursor = result as web.IDBCursorWithValue?;
      if (cursor == null) return;
      if ((cursor.value as _Rejected).at < oldest) cursor.delete();
      cursor.continue_();
    });
  });

  // ---- IndexedDB ---------------------------------------------------------

  static Future<bool> hasContainer(String container) async {
    final storage = IndexedDbStorage(container, ValueStorage({}));
    try {
      return await storage.connect();
    } finally {
      await storage.close();
    }
  }

  /// Deletes the container and the copies kept of it, and tells other tabs.
  static Future<void> deleteContainer(String container) async {
    final storage = IndexedDbStorage(container, ValueStorage({}));
    try {
      await storage._transact('readwrite', (transaction, _) {
        transaction.objectStore('heads').delete(container.toJS);
        transaction.objectStore('snapshots').delete(container.toJS);
        transaction.objectStore('log').delete(storage._keys(0));
        transaction.objectStore('rejected').delete(storage._keys(0));
        transaction.objectStore('old').delete(container.toJS);
      });
      if (web.window.has('BroadcastChannel')) {
        web.BroadcastChannel('$databaseName:$container')
          ..postMessage(null)
          ..close();
      }
    } finally {
      await storage.close();
    }
  }

  /// The stored container, or null if there is none. With [known], only what
  /// is newer: the log records after it. All of it if the snapshot is not the
  /// one of [_base], which must not keep records that were folded long ago.
  Future<_Stored?> _read(_Head? known) async {
    _Stored? stored;
    await _transact('readonly', (transaction, _) {
      stored = null; // tried again after losing the connection
      _get(transaction.objectStore('heads').get(name.toJS), (result) {
        final head = result as _Head?;
        if (head == null) return;
        final newer =
            known != null &&
            head.log == known.log &&
            known.seq >= head.base &&
            _base?.from == head.base;
        final from = newer ? known.seq : head.base;
        final snapshot = newer
            ? null
            : transaction.objectStore('snapshots').get(name.toJS);
        _get(transaction.objectStore('log').getAll(_keys(from)), (records) {
          stored = (
            head: head,
            snapshot: snapshot?.result as JSArray<JSUint8Array>?,
            from: from,
            records: records as JSArray<JSUint8Array>,
          );
        });
      });
    });
    return stored;
  }

  /// Runs [change] and stores the head it returns, if the stored head [fits].
  /// Returns the new head, or null if nothing was stored.
  Future<_Head?> _commit(
    bool Function(_Head? stored) fits,
    _Head Function(_Head? stored, web.IDBTransaction) change,
  ) async {
    final next = await _transact('readwrite', (transaction, result) {
      final heads = transaction.objectStore('heads');
      _get(heads.get(name.toJS), (value) {
        final stored = value as _Head?;
        if (!fits(stored)) return;
        final next = change(stored, transaction);
        heads.put(next, name.toJS);
        result(next);
      });
    });
    return next as _Head?;
  }

  web.IDBDatabase? _db;

  /// Runs [body] in a transaction and completes when that is stored, with
  /// what [body] passed to its second argument. All of [body] must run in the
  /// callbacks of its requests: a transaction ends once none is pending.
  ///
  /// Browsers may close the connection (site data cleared, Safari after a
  /// while in the background), so a failure is tried once on a new one. That
  /// is safe for [_commit]: if the first try was stored after all, the head
  /// no longer fits.
  Future<JSAny?> _transact(
    String mode,
    void Function(web.IDBTransaction, void Function(JSAny?) result) body,
  ) async {
    for (var retry = false; ; retry = true) {
      final reused = _db != null;
      final db = _db ??= await _connect();
      final web.IDBTransaction transaction;
      try {
        transaction = db.transaction(
          [for (final store in _stores) store.toJS].toJS,
          mode,
          web.IDBTransactionOptions(durability: _durability),
        );
      } catch (e) {
        _db = null;
        if (retry || !reused) throw StateError('IndexedDB: $e');
        continue;
      }
      JSAny? result;
      final done = Completer<String?>();
      transaction.oncomplete = ((web.Event _) => done.complete(null)).toJS;
      transaction.onabort = ((web.Event _) {
        final error = transaction.error;
        done.complete('${error?.name ?? 'AbortError'} ${error?.message ?? ''}');
      }).toJS;
      body(transaction, (value) => result = value);
      final error = await done.future;
      if (error == null) return result;
      final lost = _db == null || error.startsWith('UnknownError');
      if (!lost || retry || !reused) throw StateError('IndexedDB: $error');
      _db?.close();
      _db = null;
    }
  }

  Future<web.IDBDatabase> _connect() {
    final factory = web.window.getProperty<web.IDBFactory?>('indexedDB'.toJS);
    if (factory == null) throw StateError('IndexedDB is not available');
    final done = Completer<web.IDBDatabase>();
    final web.IDBOpenDBRequest request;
    try {
      request = factory.open(databaseName, 1);
    } catch (e) {
      throw StateError('IndexedDB: $e');
    }
    request.onupgradeneeded = ((web.Event _) {
      final db = request.result as web.IDBDatabase;
      for (final store in _stores) {
        db.createObjectStore(store);
      }
    }).toJS;
    // Some browsers have left this request unanswered at times.
    final timeout = Timer(const Duration(seconds: 10), () {
      if (!done.isCompleted) {
        done.completeError(StateError('IndexedDB does not answer'));
      }
    });
    request.onsuccess = ((web.Event _) {
      timeout.cancel();
      final db = request.result as web.IDBDatabase;
      if (done.isCompleted) return db.close();
      void lost(web.Event _) {
        db.close();
        if (_db == db) _db = null;
      }

      db.onversionchange = lost.toJS;
      db.onclose = lost.toJS;
      done.complete(db);
    }).toJS;
    request.onerror = ((web.Event _) {
      timeout.cancel();
      if (done.isCompleted) return;
      done.completeError(
        StateError(
          'IndexedDB: ${request.error?.name} ${request.error?.message}',
        ),
      );
    }).toJS;
    return done.future;
  }

  static void _get(web.IDBRequest request, void Function(JSAny? result) then) =>
      request.onsuccess = ((web.Event _) => then(request.result)).toJS;

  JSArray<JSAny> _key(num number) => [name.toJS, number.toJS].toJS;

  /// The keys of this container after [after], up to and including [upTo].
  web.IDBKeyRange _keys(int after, [num upTo = double.infinity]) =>
      web.IDBKeyRange.bound(_key(after), _key(upTo), true);
}

/// A container's data as it was stored: a snapshot and the [records] after
/// number [from].
class _Base {
  _Base(this.log, this.from, this.snapshot, this.records);
  _Base.of(_Stored stored)
    : this(stored.head.log, stored.from, stored.snapshot!, [
        ...stored.records.toDart,
      ]);

  final String log;
  final int from;
  final JSArray<JSUint8Array> snapshot;
  final List<JSUint8Array> records;

  /// The last log record included.
  int get seq => from + records.length;

  _Stored get stored => (
    head: _Head(log: log, seq: seq, base: from, logBytes: 0, snapshotBytes: 0),
    snapshot: snapshot,
    from: from,
    records: [...records].toJS,
  );
}

/// A [StateError] that [isUnreadable] recognizes: the stored parts do not fit
/// together.
class _UnreadableError extends StateError implements StorageRejectedException {
  _UnreadableError(super.message);
}

class _Manifest {
  _Manifest(this.fingerprints, this.codec, this.needsRewrite);
  final List<String> fingerprints;

  /// Reads the log records that go with it.
  final StorageCodec codec;

  /// Stored with other encryption than configured now.
  final bool needsRewrite;
}

/// The JSON text of each key changed by [count] log records, null if removed.
class _Changes {
  _Changes(this.texts, this.count, {required this.damaged});
  final Map<String, String?> texts;
  final int count;

  /// There should be more records, but the next one can not be read.
  final bool damaged;
}
