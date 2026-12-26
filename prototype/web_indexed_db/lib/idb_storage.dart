// The prototype reuses the package's file format and gzip.
// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:orca_secure_storage/src/codec.dart';
import 'package:orca_secure_storage/src/storage/web_platform.dart' show gunzipBytes, gzipBytes, hasGzip;
import 'package:web/web.dart' as web;

import 'slices.dart';

/// What a container's stored data consists of right now. Every save checks
/// and replaces it in one transaction, so a save based on older data fails
/// and is tried again on top of the newer data.
extension type _Head._(JSObject _) implements JSObject {
  external factory _Head({String log, int seq, int base, int logBytes, int snapshotBytes});

  /// Random, new after an erase. Log records are bound to it and to their
  /// number, not to a snapshot: they stay valid when the log is folded.
  external String get log;
  external int get seq; // the last log record
  external int get base; // the last log record included in the snapshot
  external int get logBytes;
  external int get snapshotBytes;
}

/// Prototype: a container in IndexedDB as an encrypted snapshot plus a log of
/// encrypted changes.
///
/// Object stores: `heads` (container -> [_Head]), `snapshots` (container ->
/// list of a manifest and the pieces) and `log` ([container, sequence number]
/// -> record bytes). Pieces and manifest are in the format of `.oss` files,
/// records in that of `.osslog`. The manifest holds the pieces' fingerprints,
/// so a piece cannot be left out or replaced by one of another snapshot.
class IdbStorage {
  IdbStorage._(this.name, this._db, this._codec, this._durability);

  final String name;
  final web.IDBDatabase _db;
  final StorageCodec _codec;
  final String _durability;

  static const databaseName = 'orca_secure_storage_prototype';
  static const _stores = ['heads', 'snapshots', 'log'];

  /// The log is folded into a new snapshot, in the background, once it is
  /// larger than the snapshot and this.
  static const minLogBytesBeforeFold = 64 * 1024;

  /// Snapshots, and large changes in the log, are split into pieces of about
  /// this much JSON.
  static const pieceLength = 256 * 1024;

  /// Pieces read or written at a time; the browser works on them in parallel.
  static const _parallel = 4;

  /// The values, with listeners. Changes of other tabs arrive here too.
  final ValueStorage<Map<String, dynamic>> subject =
      ValueStorage<Map<String, dynamic>>(<String, dynamic>{});
  Map<String, dynamic> get _data => subject.value!;

  /// The stored state that [_data] is based on.
  _Head? _head;

  /// Not saved yet: the JSON text of each changed key, null if removed. These
  /// keys keep this tab's value when others save.
  Map<String, String?> _dirty = {};
  bool _cleared = false;

  /// Another tab saved, so [_head] is out of date.
  bool _stale = false;

  web.BroadcastChannel? _channel; // set once open
  final SaveQueue _work = SaveQueue();
  Future<void>? _folding;
  bool _saveQueued = false;
  bool _closed = false;
  (Object, StackTrace)? _error;

  /// Snapshots written and saves retried so far, for tests and the benchmark.
  int snapshots = 0, conflicts = 0;

  /// [strict] asks the browser to wait for the disk on every save.
  static Future<IdbStorage> open(String name,
      {String? password, List<int>? encryptionKey, bool strict = false}) async {
    final request = web.window.indexedDB.open(databaseName, 1);
    request.onupgradeneeded = ((web.Event _) {
      final db = request.result as web.IDBDatabase;
      for (final store in _stores) {
        db.createObjectStore(store);
      }
    }).toJS;
    final db = await _result(request) as web.IDBDatabase;
    db.onversionchange = ((web.Event _) => db.close()).toJS;
    final storage = IdbStorage._(
        name,
        db,
        StorageCodec(StorageCodecConfig(password: password, keyBytes: encryptionKey),
            compressAsync: hasGzip ? gzipBytes : null,
            decompressAsync: hasGzip ? gunzipBytes : null),
        strict ? 'strict' : 'relaxed');
    try {
      await storage._start();
    } catch (_) {
      db.close();
      rethrow;
    }
    return storage;
  }

  Future<void> _start() async {
    await _catchUp();
    if (_head == null) {
      _cleared = true; // store an empty container
      await _save();
    }
    final channel = _channel = web.BroadcastChannel('$databaseName:$name');
    channel.onmessage = ((web.Event _) {
      _stale = true;
      _work.add(_catchUp).catchError(_keepError);
    }).toJS;
    _stale = true; // saved between the read and now
    await _work.add(_catchUp);
  }

  // ---- API ---------------------------------------------------------------

  T? read<T>(String key) => _data[key] as T?;
  Iterable<String> get keys => _data.keys;

  void write(String key, Object? value) => writeAll({key: value});

  /// Throws, with nothing changed, if a value cannot be converted to JSON.
  void writeAll(Map<String, Object?> values) =>
      _apply(values, <String, String?>{for (final e in values.entries) e.key: json.encode(e.value)});

  /// [writeAll] for large imports: converts the values in small steps, so the
  /// page stays responsive. They are readable, all at once, when the returned
  /// future completes; [values] must not change until then.
  Future<void> importAll(Map<String, Object?> values) async {
    final slices = Slices();
    final texts = <String, String?>{};
    for (final MapEntry(:key, :value) in values.entries) {
      texts[key] = json.encode(value);
      if (slices.due) await slices.pause();
    }
    await slices.pause();
    _apply(values, texts);
  }

  void _apply(Map<String, Object?> values, Map<String, String?> texts) {
    _checkOpen();
    _data.addAll(values);
    if (_dirty.isEmpty) {
      _dirty = texts;
    } else {
      _dirty.addAll(texts);
    }
    _saveSoon();
    subject.changeValues(UnmodifiableMapView(values));
  }

  void remove(String key) {
    _checkOpen();
    _data.remove(key);
    _dirty[key] = null;
    _saveSoon();
    subject.changeValue(key, null);
  }

  void erase() {
    _checkOpen();
    final removed = {for (final key in _data.keys) key: null};
    _data.clear();
    _dirty = {};
    _cleared = true;
    _saveSoon();
    subject.changeValues(removed);
  }

  /// Completes when every change so far is stored; throws if that fails.
  Future<void> flush() async {
    _error = null;
    await _work.add(_save);
  }

  /// Completes when no fold is running.
  Future<void> get folded async => _folding;

  Future<void> close() async {
    if (_closed) return;
    await flush();
    await _folding;
    _closed = true;
    _channel?.close();
    _db.close();
  }

  void _checkOpen() {
    if (_closed) throw StateError('Container "$name" is closed.');
  }

  /// The error of the last save in the background, if it failed.
  Object? get lastError => _error?.$1;
  void _keepError(Object e, StackTrace s) => _error ??= (e, s);

  /// Bytes stored for the container.
  int get storedBytes => (_head?.snapshotBytes ?? 0) + (_head?.logBytes ?? 0);

  /// Log records not in the snapshot yet.
  int get logRecords => (_head?.seq ?? 0) - (_head?.base ?? 0);

  // ---- Saving ------------------------------------------------------------

  void _saveSoon() {
    if (_saveQueued) return;
    _saveQueued = true;
    scheduleMicrotask(() => _work.add(() {
          _saveQueued = false; // changes from here on need another save
          return _save();
        }).catchError(_keepError));
  }

  Future<void> _save() async {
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

      _Head? stored;
      try {
        stored = await _store(batch, cleared);
      } catch (_) {
        takeBack();
        rethrow;
      }
      if (stored != null) {
        _head = stored;
        _channel?.postMessage(null);
        if (stored.logBytes > max(minLogBytesBeforeFold, stored.snapshotBytes)) _foldSoon();
        return;
      }
      // Another tab was first. Take over its changes, then try again.
      conflicts++;
      takeBack();
      _stale = true;
    }
  }

  /// Stores [batch]: as log records, or in a new snapshot of everything when
  /// that is no more work. An erase always writes a snapshot, so the erased
  /// data is gone from the database. Returns null, having stored nothing, if
  /// another tab saved since [_head].
  Future<_Head?> _store(Map<String, String?> batch, bool cleared) async {
    final known = _head;
    bool fits(_Head? stored) => stored?.log == known?.log && stored?.seq == known?.seq;

    var length = 0;
    for (final text in batch.values) {
      length += text?.length ?? 0;
    }
    if (known == null || cleared || length > max(minLogBytesBeforeFold, known.snapshotBytes)) {
      final log = known == null || cleared ? _randomId() : known.log;
      final seq = known == null || cleared ? 0 : known.seq + 1;
      final snapshot = await _encodeSnapshot(log, seq, batch);
      return _commit(fits, (_, transaction) {
        transaction.objectStore('snapshots').put(snapshot.pieces, name.toJS);
        transaction.objectStore('log').delete(_records(0));
        return _Head(
            log: log, seq: seq, base: seq, logBytes: 0, snapshotBytes: snapshot.bytes);
      });
    }

    final id = hexDecode(known.log);
    final records = <Uint8List>[];
    var bytes = 0;
    await for (final payload in _payloads(batch)) {
      final record = await _codec.encodeLogRecord(payload, id, known.seq + records.length + 1);
      records.add(record);
      bytes += record.length;
    }
    return _commit(fits, (stored, transaction) {
      final log = transaction.objectStore('log');
      var seq = stored!.seq;
      for (final record in records) {
        log.put(record.toJS, _logKey(++seq));
      }
      // From the stored head: a fold may have changed the rest of it.
      return _Head(
          log: stored.log,
          seq: seq,
          base: stored.base,
          logBytes: stored.logBytes + bytes,
          snapshotBytes: stored.snapshotBytes);
    });
  }

  static String _randomId() {
    final random = Random.secure();
    return hexEncode(List.generate(16, (_) => random.nextInt(256)));
  }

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

  /// A snapshot of the values as they are when this is called, in pieces.
  /// [texts] has the JSON text of some of them already.
  Future<({JSArray<JSUint8Array> pieces, int bytes})> _encodeSnapshot(
      String log, int upTo, Map<String, String?> texts) async {
    final keys = _data.keys.toList(growable: false);
    final values = _data.values.toList(growable: false);
    final slices = Slices();
    final running = Queue<Future<(Uint8List, String)>>();
    final pieces = <Uint8List>[];
    final fingerprints = <String>[];

    Future<(Uint8List, String)> encode(String text) async {
      final bytes = await _codec.encode(text);
      return (bytes, hexEncode(await StorageCodec.fingerprintOf(bytes)));
    }

    Future<void> finishOne() async {
      final (bytes, fingerprint) = await running.removeFirst();
      pieces.add(bytes);
      fingerprints.add(fingerprint);
    }

    // The first one alone: with a password it derives the key.
    await _codec.encode('{}');

    var text = StringBuffer('{');
    for (var i = 0; i < keys.length; i++) {
      if (text.length > 1) text.write(',');
      text
        ..write(json.encode(keys[i]))
        ..write(':')
        ..write(texts[keys[i]] ?? json.encode(values[i]));
      if (text.length > pieceLength || i == keys.length - 1) {
        text.write('}');
        running.add(encode(text.toString())..ignore());
        text = StringBuffer('{');
        if (running.length >= _parallel) await finishOne();
      }
      if (slices.due) await slices.pause();
    }
    while (running.isNotEmpty) {
      await finishOne();
    }
    final manifest = await _codec
        .encode(json.encode({'log': log, 'upTo': upTo, 'pieces': fingerprints}));
    final all = [manifest, ...pieces];
    snapshots++;
    return (
      pieces: [for (final piece in all) piece.toJS].toJS,
      bytes: all.fold(0, (sum, piece) => sum + piece.length),
    );
  }

  // ---- Folding -----------------------------------------------------------

  void _foldSoon() {
    if (_folding != null || _closed) return;
    // The log keeps everything, so a failure loses nothing; the next save
    // tries again.
    _folding = _fold().catchError(_keepError).whenComplete(() => _folding = null);
  }

  /// Replaces the snapshot by one that includes the log so far. Saves go on
  /// meanwhile, here and in other tabs: their records stay in the log.
  Future<void> _fold() async {
    final from = _head!;
    if (_cleared || _stale) return;
    final snapshot = await _encodeSnapshot(from.log, from.seq, const {});
    final folded = await _commit(
      // Not if the container was erased, or folded by another tab.
      (stored) => stored?.log == from.log && stored?.base == from.base,
      (stored, transaction) {
        transaction.objectStore('snapshots').put(snapshot.pieces, name.toJS);
        transaction.objectStore('log').delete(_records(0, from.seq));
        return _Head(
            log: stored!.log,
            seq: stored.seq,
            base: from.seq,
            logBytes: stored.logBytes - from.logBytes,
            snapshotBytes: snapshot.bytes);
      },
    );
    // Only if no other tab saved: then its records are still to be read.
    if (folded != null && folded.log == _head!.log && folded.seq == _head!.seq) _head = folded;
  }

  // ---- Loading -----------------------------------------------------------

  /// Brings the values up to date with what is stored: with the log records
  /// not seen yet, or everything if those are only in a new snapshot.
  Future<void> _catchUp() async {
    if (_closed || (_head != null && !_stale)) return;
    _stale = false;
    final known = _head;
    final transaction = _transaction('readonly');
    final headRequest = transaction.objectStore('heads').get(name.toJS);
    web.IDBRequest? snapshotRequest, logRequest;
    var from = 0;
    headRequest.onsuccess = ((web.Event _) {
      final head = headRequest.result as _Head?;
      if (head == null) return;
      if (known != null && head.log == known.log && known.seq >= head.base) {
        from = known.seq;
      } else {
        from = head.base;
        snapshotRequest = transaction.objectStore('snapshots').get(name.toJS);
      }
      if (head.seq > from) logRequest = transaction.objectStore('log').getAll(_records(from));
    }).toJS;
    await _done(transaction);
    final head = headRequest.result as _Head?;
    if (head == null) return;

    final slices = Slices();
    Map<String, dynamic>? all;
    if (snapshotRequest case final request?) {
      all = await _decodeSnapshot(
          (request.result as JSArray<JSUint8Array>).toDart, head, slices);
    }
    final set = <String, dynamic>{};
    final removed = <String>{};
    final records = (logRequest?.result as JSArray<JSUint8Array>?)?.toDart ?? const [];
    if (records.length != head.seq - from) {
      throw StateError('The log of "$name" is incomplete.');
    }
    final id = hexDecode(head.log);
    for (var i = 0; i < records.length; i++) {
      final body = Uint8List.sublistView(records[i].toDart, 4);
      final text = await _codec.decodeLogRecord(body, id, from + i + 1);
      if (text == null) throw StateError('Record ${from + i + 1} of "$name" cannot be read.');
      final change = json.decode(text) as Map<String, dynamic>;
      for (final key in (change['d'] as List).cast<String>()) {
        set.remove(key);
        removed.add(key);
      }
      (change['s'] as Map<String, dynamic>).forEach((key, value) {
        removed.remove(key);
        set[key] = value;
      });
      if (slices.due) await slices.pause();
    }
    if (all != null) {
      all.addAll(set);
      removed.forEach(all.remove);
    }
    if (known == null && all != null) {
      _head = head;
      subject.value = all;
      return;
    }

    final changed = <String, dynamic>{};
    if (all != null) {
      // Which keys the other tab changed is not known: compare.
      for (final key in _data.keys.toList(growable: false)) {
        if (!all.containsKey(key)) changed[key] = null;
      }
      for (final MapEntry(:key, :value) in all.entries) {
        if (!_data.containsKey(key) || json.encode(_data[key]) != json.encode(value)) {
          changed[key] = value;
        }
        if (slices.due) await slices.pause();
      }
    } else {
      changed.addAll(set);
      for (final key in removed) {
        if (_data.containsKey(key)) changed[key] = null;
      }
    }
    // From here on in one step, so that a fold sees all of it or nothing.
    _head = head;
    if (_cleared) return; // erased here since: replaces all of it
    changed.removeWhere((key, _) => _dirty.containsKey(key));
    if (changed.isEmpty) return;
    changed.forEach((key, value) {
      final gone = all != null ? !all.containsKey(key) : removed.contains(key);
      gone ? _data.remove(key) : _data[key] = value;
    });
    try {
      subject.changeValues(changed);
    } catch (e, s) {
      Zone.current.handleUncaughtError(e, s); // must not stop the save
    }
  }

  Future<Map<String, dynamic>> _decodeSnapshot(
      List<JSUint8Array> stored, _Head head, Slices slices) async {
    final manifest = json
        .decode((await _codec.decode(stored.first.toDart)).plaintext) as Map<String, dynamic>;
    final fingerprints = (manifest['pieces'] as List).cast<String>();
    if (manifest['log'] != head.log ||
        manifest['upTo'] != head.base ||
        fingerprints.length != stored.length - 1) {
      throw StateError('The snapshot of "$name" does not match its log.');
    }

    Future<String> decode(int i) async {
      final bytes = stored[i + 1].toDart;
      if (hexEncode(await StorageCodec.fingerprintOf(bytes)) != fingerprints[i]) {
        throw StateError('Piece $i of "$name" is not the one stored with it.');
      }
      return (await _codec.decode(bytes)).plaintext;
    }

    final all = <String, dynamic>{};
    final running = Queue<Future<String>>();
    for (var next = 0; next < fingerprints.length || running.isNotEmpty;) {
      while (running.length < _parallel && next < fingerprints.length) {
        running.add(decode(next++)..ignore());
      }
      final text = await running.removeFirst();
      all.addAll(json.decode(text) as Map<String, dynamic>);
      if (slices.due) await slices.pause();
    }
    return all;
  }

  // ---- IndexedDB ---------------------------------------------------------

  /// Runs [change] and stores the head it returns, if the stored head [fits].
  /// Returns the new head, or null if nothing was stored.
  Future<_Head?> _commit(bool Function(_Head? stored) fits,
      _Head Function(_Head? stored, web.IDBTransaction) change) async {
    final transaction = _transaction('readwrite');
    final heads = transaction.objectStore('heads');
    final request = heads.get(name.toJS);
    _Head? next;
    // All in the callback: a transaction ends once nothing is pending in it.
    request.onsuccess = ((web.Event _) {
      final stored = request.result as _Head?;
      if (!fits(stored)) return;
      heads.put(next = change(stored, transaction), name.toJS);
    }).toJS;
    await _done(transaction);
    return next;
  }

  web.IDBTransaction _transaction(String mode) => _db.transaction(
      [for (final store in _stores) store.toJS].toJS,
      mode,
      web.IDBTransactionOptions(durability: _durability));

  JSArray<JSAny> _logKey(num seq) => [name.toJS, seq.toJS].toJS;

  /// The log records after number [after], up to and including [upTo].
  web.IDBKeyRange _records(int after, [num upTo = double.infinity]) =>
      web.IDBKeyRange.bound(_logKey(after), _logKey(upTo), true);

  static Future<JSAny?> _result(web.IDBRequest request) {
    final done = Completer<JSAny?>();
    request.onsuccess = ((web.Event _) => done.complete(request.result)).toJS;
    request.onerror = ((web.Event _) => done.completeError(_failure(request.error))).toJS;
    return done.future;
  }

  static Future<void> _done(web.IDBTransaction transaction) {
    final done = Completer<void>();
    transaction.oncomplete = ((web.Event _) => done.complete()).toJS;
    transaction.onabort =
        ((web.Event _) => done.completeError(_failure(transaction.error))).toJS;
    return done.future;
  }

  static StateError _failure(web.DOMException? error) =>
      StateError('IndexedDB: ${error?.name} ${error?.message}');
}
