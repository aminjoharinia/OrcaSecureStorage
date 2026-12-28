import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import '../codec.dart';
import '../log.dart';

// One long-lived isolate per container. It owns the files and a cache of each
// top-level value's JSON, so a write only sends the changed keys' JSON from
// the UI isolate.
//
// Files:
//   <c>.oss      snapshot of the whole container
//   <c>.ossbak   the same bytes, as a backup
//   <c>.osslog   changes made since the snapshot
//
// An update appends one record to the log and fsyncs it before replying, so
// it is as durable as a full rewrite but costs a small write. When writes go
// quiet ([_idleDelay]), the log outgrows the snapshot, the container is
// erased, or the app goes to the background, the worker writes a new
// snapshot and backup (temp file, fsync, rename) and starts an empty log.
//
// Crash safety:
// - A record cut short by a crash fails its length or integrity check; it
//   and anything after it are not applied (the log is kept aside first).
// - The log names the snapshot it belongs to (its fingerprint). A crash
//   after a new snapshot but before the log was reset leaves a log for the
//   previous snapshot; its changes are already in the new one, so it is not
//   applied again.
// - If the snapshot is unreadable, the backup is used with the log that
//   belongs to it.
// - A file that cannot be read or written right now (locked, no permission,
//   disk full) is not a damaged one: opening fails and can be retried, the
//   container never starts empty because of it.
// - Nothing is deleted on a failure: unreadable snapshots, backups and logs
//   are copied to `.rejected` files (up to five each) before the container
//   starts over. A copy identical to one already kept is not made again, and
//   copies are deleted [rejectedRetention] after they were last rejected.

/// Where an unreadable file at [path] is kept: `<path>.rejected`, then
/// `<path>.rejected.2` up to `.rejected.5`.
List<String> rejectedPaths(String path) => [
  '$path.rejected',
  for (var i = 2; i <= 5; i++) '$path.rejected.$i',
];

/// How long a `.rejected` copy is kept after it was last rejected. Copies
/// older than this are deleted when the container is opened.
const rejectedRetention = Duration(days: 30);

/// Writes go to the log until there has been no write for this long.
const _idleDelay = Duration(milliseconds: 300);

/// A failed fold is tried again after this long, then after twice as long
/// each time, [_foldRetries] times. A new write starts over.
const _foldRetryDelay = Duration(seconds: 1);
const _foldRetries = 6;

/// The log is folded into a new snapshot once it is larger than the
/// snapshot (and at least this big), which bounds disk use and replay time.
const _minLogBytesBeforeCompaction = 64 * 1024;

class WorkerInit {
  WorkerInit(
    this.replyTo,
    this.mainPath,
    this.backupPath,
    this.logPath,
    this.legacyPaths,
    this.config, {
    this.fsyncLog = true,
    this.parent,
  });
  final SendPort replyTo;

  /// The opener's isolate (its control port). The worker stops when it
  /// exits without close(), so it never writes after another opener took
  /// the container over.
  final SendPort? parent;
  final String mainPath;
  final String backupPath;
  final String logPath;

  /// 1.x main/backup file pairs (`.gs`, `.bak`), tried in order when there
  /// is no current file yet.
  final List<String> legacyPaths;
  final StorageCodecConfig config;

  /// fsync each change-log append before acknowledging it ([Durability.fsync]).
  /// Snapshots are fsynced either way.
  final bool fsyncLog;
}

/// First message from the worker.
class WorkerReady {
  WorkerReady(
    this.port,
    this.hasData,
    this.warnings, {
    this.legacyPasswordRequired,
    this.legacyRejected,
    this.error,
  });
  final SendPort port;

  /// The 1.x file that could not be read because no password was given, when
  /// that left the container without data. The worker then writes nothing
  /// and stops, and the container is not opened.
  final String? legacyPasswordRequired;

  /// The 1.x or get_storage file that was refused, and why, when that left
  /// the container without data. Handled like [legacyPasswordRequired].
  final (String file, String reason)? legacyRejected;

  /// Why the container could not be opened. The worker then stops, and
  /// `init` throws this.
  final Object? error;

  /// Whether a stored container was found. Its contents follow as a
  /// [LoadedData] message; false when there is no file yet.
  final bool hasData;
  final List<String> warnings;
}

/// A stored value not decoded yet: its JSON text. The UI isolate decodes it
/// the first time it is read, so opening a container does not build every
/// value's objects (about 6× the JSON in memory, and a burst of allocation
/// whose garbage collection pauses the UI isolate too).
class RawJson {
  const RawJson(this.json);
  final String json;
}

/// The container's values. One still held as [RawJson] is decoded the first
/// time it is looked up, and the result kept, so code given this map (a
/// `listenable` builder, `getValues`) never sees a [RawJson].
class StoredValues extends MapBase<String, dynamic> {
  StoredValues([Map<String, dynamic>? values]) : _values = values ?? {};
  final Map<String, dynamic> _values;

  /// The value as it is held: maybe a [RawJson].
  dynamic held(String key) => _values[key];

  @override
  dynamic operator [](Object? key) {
    final value = _values[key];
    if (value is! RawJson) return value;
    return _values[key as String] = json.decode(value.json);
  }

  @override
  void operator []=(String key, dynamic value) => _values[key] = value;

  @override
  Iterable<String> get keys => _values.keys;

  @override
  int get length => _values.length;

  @override
  bool containsKey(Object? key) => _values.containsKey(key);

  @override
  dynamic remove(Object? key) {
    final value = _values.remove(key);
    return value is RawJson ? json.decode(value.json) : value;
  }

  @override
  void clear() => _values.clear();
}

/// The stored container, each value as [RawJson]. Sent with `Isolate.exit`
/// by a short-lived helper isolate, so the UI isolate receives it without
/// copying it.
class LoadedData {
  LoadedData(this.data);
  final Map<String, dynamic> data;
}

class _DecodeJob {
  _DecodeJob(this.replyTo, this.document);
  final SendPort replyTo;

  /// The document's JSON text, or its gzip-compressed UTF-8 bytes (several
  /// times smaller to send than the text).
  final Object document;
}

void _splitForUi(_DecodeJob job) {
  final doc = job.document;
  final text = doc is String ? doc : utf8.decode(gzip.decode(doc as List<int>));
  Isolate.exit(
    job.replyTo,
    LoadedData({
      for (final e in splitDocument(text).entries) e.key: RawJson(e.value),
    }),
  );
}

class FlushRequest {
  FlushRequest(this.id, this.reset, this.changes, {this.keep = const {}});
  final int id;

  /// Drop every cached key before applying [changes] (erase / full resync).
  final bool reset;

  /// Keys a [reset] leaves as last saved: their value cannot be encoded now.
  final Set<String> keep;

  /// Key -> encoded JSON value, or null for a removed key.
  final Map<String, String?> changes;
}

/// Write a new snapshot now if the log has changes (app going to the
/// background). Answered with a [FlushReply].
class CompactRequest {
  CompactRequest(this.id);
  final int id;
}

/// Stop: answered with a [FlushReply] once every earlier request is done and
/// the log is closed; then the worker exits. Sent by `close()` after its
/// final flush.
class CloseRequest {
  CloseRequest(this.id);
  final int id;
}

class FlushReply {
  FlushReply(this.id, this.error);
  final int id;
  final String? error;
}

const _parentExited = 'OrcaSecureStorage:parent-exited';

Future<void> storageWorkerMain(WorkerInit init) async {
  final port = ReceivePort();
  final worker = _Worker(init);
  final warnings = <String>[];
  Object? document;
  try {
    document = await worker.load(warnings);
  } catch (e) {
    // Never go on with an empty container: its first save would replace the
    // stored data, which may be readable next time.
    worker.shutdown();
    port.close();
    init.replyTo.send(
      WorkerReady(
        port.sendPort,
        false,
        warnings,
        error: switch (e) {
          FileSystemException() => e,
          EncryptedFileWithoutKey() => StateError(
            'The container ${init.mainPath} '
            'is encrypted. Pass its encryptionKey or password to init.',
          ),
          _ => Exception('Could not open ${init.mainPath}: $e'),
        },
      ),
    );
    return;
  }
  final needsPassword = document == null ? worker.legacyPasswordMissing : null;
  final rejected = document == null ? worker.legacyRejected : null;
  init.replyTo.send(
    WorkerReady(
      port.sendPort,
      document != null,
      warnings,
      legacyPasswordRequired: needsPassword,
      legacyRejected: rejected,
    ),
  );
  if (needsPassword != null || rejected != null) {
    // Nothing was written; stop without creating any file.
    port.close();
    return;
  }
  if (document != null) {
    // The worker itself only keeps each key's JSON text; a helper cuts the
    // document into the same texts for the UI isolate.
    await Isolate.spawn(
      _splitForUi,
      _DecodeJob(init.replyTo, document),
      onError: init.replyTo,
      debugName: 'OrcaSecureStorage:decode',
    );
    document = null;
  }
  // Fold a replayed log into a new snapshot after replying, so opening the
  // container does not wait for it. Requests run after it (serialised).
  await worker.serial(worker.afterLoad);

  if (init.parent case final parent?) {
    Isolate(parent).addOnExitListener(port.sendPort, response: _parentExited);
  }

  port.listen((msg) {
    if (msg == _parentExited) {
      // Finish what was sent, then stop: nobody is left to answer.
      worker
          .serial(() async => worker.shutdown())
          .whenComplete(port.close)
          .ignore();
      return;
    }
    final int id;
    final Future<void> Function() job;
    if (msg is FlushRequest) {
      id = msg.id;
      job = () => worker.flush(msg);
    } else if (msg is CompactRequest) {
      id = msg.id;
      job = worker.fold;
    } else if (msg is CloseRequest) {
      void reply(String? error) {
        init.replyTo.send(FlushReply(msg.id, error));
        // The last open port: the worker exits once it is closed.
        port.close();
      }

      worker
          .serial(() async => worker.shutdown())
          .then((_) => reply(null), onError: (Object e) => reply('$e'));
      return;
    } else {
      return;
    }
    worker
        .serial(job)
        .then(
          (_) => init.replyTo.send(FlushReply(id, null)),
          onError: (Object e) => init.replyTo.send(FlushReply(id, '$e')),
        );
  });
}

class _Worker {
  _Worker(this.init)
    : _codec = StorageCodec(
        init.config,
        // Level 1: ~7x smaller for typical JSON at a fraction of the cost
        // of higher levels.
        compress: GZipCodec(level: 1).encoder,
        decompress: gzip.decoder,
      );
  final WorkerInit init;
  final StorageCodec _codec;
  final Map<String, String> _cache = <String, String>{};

  // The open log and the snapshot it belongs to.
  RandomAccessFile? _log;
  Uint8List? _fingerprint;
  int _seq = 0;
  int _logBytes = 0;
  int _snapshotBytes = 0;
  Timer? _idle;
  bool _compactAfterLoad = false;

  /// A 1.x file found while converting that needs the password, which was
  /// not given ([LegacyPasswordMissing]).
  String? legacyPasswordMissing;

  /// The first 1.x or get_storage file refused while converting (wrong
  /// password, or not encrypted), and why.
  (String file, String reason)? legacyRejected;

  // Every file operation runs through here, one at a time: appends, idle
  // compaction and background compaction never interleave.
  Future<void> _chain = Future<void>.value();

  Future<T> serial<T>(Future<T> Function() job) {
    final result = _chain.then((_) => job());
    _chain = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  // ---- Loading ------------------------------------------------------------

  /// Reads the container into the per-key cache and returns the document
  /// for the UI isolate (its JSON text, or the snapshot's compressed bytes
  /// when nothing changed it), or null when there is no file yet.
  Future<Object?> load(List<String> warnings) async {
    _deleteExpiredRejected(warnings);
    final main = File(init.mainPath);
    final backup = File(init.backupPath);
    final hasMain = _hasData(main);
    final hasBackup = _hasData(backup);
    if (!hasMain && !hasBackup) {
      _keepLogAside(warnings, 'no snapshot was found');
      return _convertLegacy(warnings);
    }

    FileSystemException? mainUnreadable;
    if (hasMain) {
      _Snapshot? snapshot;
      try {
        snapshot = await _readSnapshot(main);
      } on EncryptedFileWithoutKey {
        rethrow;
      } on FileSystemException catch (e) {
        mainUnreadable = e;
        warnings.add('Could not read ${main.path}, trying the backup ($e)');
      } catch (e) {
        warnings.add('Corrupted box, recovering backup file ($e)');
      }
      if (snapshot != null) return _openSnapshot(snapshot, warnings);
    }

    // The main file may be fine and only unreadable for now. The backup can
    // stand in for it only if the log belongs to the backup: then the main
    // file holds nothing that these two do not.
    if (mainUnreadable != null && !(hasBackup && await _logBelongsTo(backup))) {
      throw mainUnreadable;
    }

    _cache.clear();
    _Snapshot? snapshot;
    try {
      snapshot = await _readSnapshot(backup);
    } on EncryptedFileWithoutKey {
      rethrow;
    } on FileSystemException {
      // No backup, or it is unreadable for now, which is no reason to start
      // empty.
      if (hasBackup) rethrow;
    } catch (e) {
      warnings.add('Can not recover Corrupted box ($e)');
    }
    if (snapshot != null) {
      await _replayLog(snapshot, warnings, fromBackup: true);
      _cache.addAll(snapshot.values);
    } else {
      if (mainUnreadable != null) throw mainUnreadable;
      // Nothing usable. Keep the files aside instead of destroying them, then
      // start empty like get_storage does.
      if (hasMain) {
        final kept = _keepAside(main, warnings);
        warnings.add('Previous file kept as $kept');
      }
      // The backup is rewritten below too; keep it when it holds something
      // the main file does not (an older version, or no main file at all).
      if (hasBackup &&
          (!hasMain ||
              !_sameBytes(main.readAsBytesSync(), backup.readAsBytesSync()))) {
        final kept = _keepAside(backup, warnings);
        warnings.add('Previous backup kept as $kept');
      }
      _keepLogAside(warnings, 'the snapshot could not be read');
    }
    await _compact();
    return assembleDocument(_cache);
  }

  /// Fills the cache from the main [snapshot] and its log; returns what
  /// [load] returns.
  Future<Object> _openSnapshot(
    _Snapshot snapshot,
    List<String> warnings,
  ) async {
    final replay = await _replayLog(snapshot, warnings, fromBackup: false);
    _cache
      ..clear()
      ..addAll(snapshot.values);
    if (snapshot.needsRewrite) {
      // Old format or different encryption (e.g. password -> key):
      // convert before init() returns, so the next start can rely on it.
      await _compact();
    } else if (replay) {
      // Snapshot + log on disk are complete and durable; fold the log
      // into a new snapshot right after replying (afterLoad).
      _compactAfterLoad = true;
    } else {
      try {
        await _resetLog(snapshot.fingerprint, snapshot.length);
      } on FileSystemException catch (e) {
        // The data is complete, so it can be read (e.g. on a full disk).
        // Without a log, the next save writes a snapshot, or reports why not.
        warnings.add('Could not start a change log ($e)');
      }
    }
    return replay
        ? assembleDocument(_cache)
        : (snapshot.compressed ?? snapshot.text);
  }

  /// Whether the change log on disk was started for the snapshot in [file].
  Future<bool> _logBelongsTo(File file) async {
    final log = File(init.logPath);
    if (!log.existsSync()) return false;
    final fingerprint = _codec.readLogHeader(await log.readAsBytes());
    return fingerprint != null &&
        _sameBytes(
          fingerprint,
          await StorageCodec.fingerprintOf(await file.readAsBytes()),
        );
  }

  static bool _hasData(File file) => file.existsSync() && file.lengthSync() > 0;

  /// Reads the first readable 1.x file pair and writes it in the current
  /// format. The 1.x files are left as they are. Returns null when there is
  /// nothing to convert; then [legacyPasswordMissing] names a 1.x file that
  /// needs the password, and [legacyRejected] one that was refused, if there
  /// was one: starting empty would hide it from every later open.
  Future<String?> _convertLegacy(List<String> warnings) async {
    final paths = init.legacyPaths;
    for (var i = 0; i + 1 < paths.length; i += 2) {
      for (final file in [File(paths[i]), File(paths[i + 1])]) {
        if (!_hasData(file)) continue;
        try {
          final snapshot = await _readSnapshot(file);
          _cache
            ..clear()
            ..addAll(snapshot.values);
          await _compact();
          warnings.add('Converted ${file.path} to ${init.mainPath}');
          return snapshot.text;
        } on LegacyPasswordMissing {
          legacyPasswordMissing ??= file.path;
        } on StorageRejectedException catch (e) {
          legacyRejected ??= (file.path, e.message);
          warnings.add('Could not read ${file.path}, left untouched ($e)');
        } on FileSystemException {
          // Unreadable for now, or the converted file could not be written.
          // Starting empty would hide the 1.x file from every later open.
          rethrow;
        } catch (e) {
          warnings.add('Could not read ${file.path}, left untouched ($e)');
        }
      }
    }
    return null;
  }

  Future<_Snapshot> _readSnapshot(File file) async {
    final bytes = await file.readAsBytes();
    final doc = await _codec.decode(bytes);
    final text = doc.plaintext;
    final Map<String, String> values;
    if (doc.needsRewrite) {
      // 1.x or get_storage files are not integrity-checked like the current
      // format: parse them fully, once, so malformed JSON is refused here.
      final decoded = json.decode(text);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('container is not a JSON object');
      }
      values = {for (final e in decoded.entries) e.key: json.encode(e.value)};
    } else {
      values = splitDocument(text);
    }
    return _Snapshot(
      text,
      values,
      doc.needsRewrite,
      await StorageCodec.fingerprintOf(bytes),
      bytes.length,
      doc.compressed,
    );
  }

  /// Applies the log's changes to [snapshot].data. Returns whether the files
  /// should be rewritten now (changes were applied, or the log is stale or
  /// damaged and must be replaced).
  Future<bool> _replayLog(
    _Snapshot snapshot,
    List<String> warnings, {
    required bool fromBackup,
  }) async {
    final file = File(init.logPath);
    if (!file.existsSync()) return false;
    final bytes = await file.readAsBytes();
    final logFingerprint = _codec.readLogHeader(bytes);
    if (logFingerprint == null) {
      _keepLogAside(warnings, 'its header is not valid');
      return true;
    }
    if (!_sameBytes(logFingerprint, snapshot.fingerprint)) {
      if (fromBackup) {
        // Belongs to a newer snapshot that could not be read: its changes
        // cannot be applied to the backup safely.
        _keepLogAside(
          warnings,
          'it belongs to a snapshot that could not be read',
        );
      }
      // Otherwise it is from before the snapshot, which already contains it.
      return true;
    }

    var offset = StorageCodec.logHeaderLength;
    var seq = 0;
    while (offset + 4 <= bytes.length) {
      final length =
          (bytes[offset] << 24) |
          (bytes[offset + 1] << 16) |
          (bytes[offset + 2] << 8) |
          bytes[offset + 3];
      if (offset + 4 + length > bytes.length) break; // torn last record
      final body = Uint8List.sublistView(
        bytes,
        offset + 4,
        offset + 4 + length,
      );
      final payload = await _codec.decodeLogRecord(
        body,
        snapshot.fingerprint,
        seq,
      );
      if (payload == null || !_apply(snapshot.values, payload)) break;
      offset += 4 + length;
      seq++;
    }
    if (offset < bytes.length) {
      _keepLogAside(
        warnings,
        '${bytes.length - offset} bytes at its end are incomplete or damaged; $seq changes were applied',
      );
      return true;
    }
    return seq > 0;
  }

  /// Applies one record's payload; false if it is not a valid change.
  static bool _apply(Map<String, String> values, String payload) {
    try {
      final change = json.decode(payload);
      if (change is! Map) return false;
      if (change['r'] == true) values.clear();
      final set = change['s'];
      if (set is Map) {
        set.forEach((k, v) => values[k as String] = json.encode(v));
      }
      final del = change['d'];
      if (del is List) {
        for (final k in del) {
          values.remove(k);
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Copies the log to `.osslog.rejected` before it is replaced.
  void _keepLogAside(List<String> warnings, String reason) {
    final file = File(init.logPath);
    if (!file.existsSync() || file.lengthSync() == 0) return;
    final kept = _keepAside(file, warnings);
    warnings.add('Change log not fully used ($reason); kept as $kept');
  }

  /// Copies [file] to the first free name of [rejectedPaths], so earlier
  /// copies are not overwritten. A copy with the same bytes is not made
  /// again (its time is refreshed instead). When all names are taken, the
  /// newest copy is replaced: the earliest ones are usually the data that
  /// was there before the failures began (for example a container opened
  /// with a different key on every start).
  String _keepAside(File file, List<String> warnings) {
    final paths = rejectedPaths(file.path);
    final bytes = file.readAsBytesSync();
    final existing = [
      for (final p in paths)
        if (File(p).existsSync()) p,
    ];
    for (final p in existing) {
      final copy = File(p);
      if (copy.lengthSync() == bytes.length &&
          _sameBytes(copy.readAsBytesSync(), bytes)) {
        copy.setLastModifiedSync(DateTime.now());
        return p;
      }
    }
    var target = paths.firstWhere(
      (p) => !existing.contains(p),
      orElse: () => '',
    );
    if (target.isEmpty) {
      target = existing.reduce(
        (a, b) => File(a).lastModifiedSync().isAfter(File(b).lastModifiedSync())
            ? a
            : b,
      );
      warnings.add(
        '$target replaced: at most ${paths.length} rejected '
        'copies are kept',
      );
    }
    File(target).writeAsBytesSync(bytes, flush: true);
    // The time decides which copy is newest and when it expires.
    File(target).setLastModifiedSync(DateTime.now());
    return target;
  }

  /// Deletes `.rejected` copies of this container's files that were last
  /// rejected more than [rejectedRetention] ago.
  void _deleteExpiredRejected(List<String> warnings) {
    final cutoff = DateTime.now().subtract(rejectedRetention);
    for (final source in [init.mainPath, init.backupPath, init.logPath]) {
      for (final path in rejectedPaths(source)) {
        final copy = File(path);
        try {
          if (copy.existsSync() && copy.lastModifiedSync().isBefore(cutoff)) {
            copy.deleteSync();
            warnings.add(
              'Deleted $path: rejected more than '
              '${rejectedRetention.inDays} days ago',
            );
          }
        } on FileSystemException {
          // Left for the next open.
        }
      }
    }
  }

  /// Finishes what [load] deferred. Runs right after the data was handed to
  /// the UI isolate, before any other request.
  Future<void> afterLoad() async {
    if (_compactAfterLoad) {
      _compactAfterLoad = false;
      try {
        await _compact();
      } catch (e) {
        // Snapshot + log are still complete on disk, and the next save tries
        // again. Uncaught, this would end the worker.
        logError('Could not write a snapshot of ${init.mainPath} ($e)');
        _foldLater(_foldRetryDelay, _foldRetries);
      }
    }
  }

  // ---- Writing ------------------------------------------------------------

  Future<void> flush(FlushRequest req) async {
    if (req.reset) _cache.removeWhere((key, _) => !req.keep.contains(key));
    final set = <String, String>{};
    final del = <String>[];
    req.changes.forEach((key, value) {
      if (value == null) {
        _cache.remove(key);
        del.add(key);
      } else {
        _cache[key] = value;
        set[key] = value;
      }
    });

    final log = _log;
    final fingerprint = _fingerprint;
    if (req.reset || log == null || fingerprint == null) {
      await _compact();
      return;
    }
    // A record this large would be folded into a snapshot right after it is
    // written (it is at least as many bytes as its text has characters), so
    // write the snapshot straight away: just as durable, and the record is
    // never built.
    var size = _logBytes;
    set.forEach((k, v) => size += k.length + v.length);
    for (final k in del) {
      size += k.length;
    }
    if (size > max(_minLogBytesBeforeCompaction, _snapshotBytes)) {
      await _compact();
      return;
    }

    final record = await _codec.encodeLogRecord(
      _payload(set, del),
      fingerprint,
      _seq,
    );
    try {
      await log.writeFrom(record);
      // fsync: durable before the write is acknowledged. With
      // Durability.os the OS writes it when it likes.
      if (init.fsyncLog) await log.flush();
    } catch (_) {
      // The log may now end in a partial record. Don't append after it:
      // write everything as a new snapshot instead.
      _closeLog();
      await _compact();
      return;
    }
    _seq++;
    _logBytes += record.length;

    if (_logBytes > max(_minLogBytesBeforeCompaction, _snapshotBytes)) {
      await _compact();
    } else {
      _foldLater(_idleDelay, _foldRetries);
    }
  }

  /// `{"r":false,"s":{"key":<json>},"d":["key"]}`, with values embedded as the
  /// JSON text the UI isolate already encoded.
  static String _payload(Map<String, String> set, List<String> del) {
    final sb = StringBuffer('{"r":false,"s":{');
    var first = true;
    set.forEach((k, v) {
      if (!first) sb.write(',');
      first = false;
      sb
        ..write(json.encode(k))
        ..write(':')
        ..write(v);
    });
    sb
      ..write('},"d":')
      ..write(json.encode(del))
      ..write('}');
    return sb.toString();
  }

  /// Folds the log into a new snapshot if it has changes. After a failure
  /// (disk full, a file in use) it is tried again later, up to [retries]
  /// times; until then the changes stay safe in the log.
  Future<void> fold({int retries = _foldRetries}) async {
    if (_shutDown || (_seq == 0 && _log != null)) return;
    try {
      await _compact();
    } catch (_) {
      if (retries > 0) {
        _foldLater(
          _foldRetryDelay * (1 << (_foldRetries - retries)),
          retries - 1,
        );
      }
      rethrow;
    }
  }

  void _foldLater(Duration delay, int retries) {
    _idle?.cancel();
    _idle = Timer(delay, () {
      serial(() => fold(retries: retries)).catchError((Object e) {
        logError('Could not write a snapshot of ${init.mainPath} ($e)');
      });
    });
  }

  bool _shutDown = false;

  /// Stops the idle timer and closes the log. The log is durable; the next
  /// open replays it.
  void shutdown() {
    _shutDown = true;
    _idle?.cancel();
    _idle = null;
    _closeLog();
  }

  /// Writes the whole container as a new snapshot and backup, then starts an
  /// empty log for it. Each file is replaced atomically.
  Future<void> _compact() async {
    _idle?.cancel();
    final bytes = await _codec.encodeDocument(_cache);
    await _atomicWrite(init.mainPath, bytes);
    // The log belongs to the previous snapshot from here on: a record added
    // to it would be ignored when opening. If a step below fails, the next
    // save finds no log and writes a snapshot.
    _closeLog();
    await _atomicWrite(init.backupPath, bytes);
    await _resetLog(await StorageCodec.fingerprintOf(bytes), bytes.length);
  }

  Future<void> _resetLog(Uint8List fingerprint, int snapshotBytes) async {
    _closeLog();
    await _atomicWrite(init.logPath, _codec.logHeader(fingerprint));
    _log = await File(init.logPath).open(mode: FileMode.append);
    _fingerprint = fingerprint;
    _seq = 0;
    _logBytes = 0;
    _snapshotBytes = snapshotBytes;
  }

  void _closeLog() {
    final log = _log;
    _log = null;
    _fingerprint = null;
    log?.closeSync();
  }

  /// Write to a temp file, fsync, then rename over the target, so a crash
  /// leaves either the old or the new file, never a torn one.
  static Future<void> _atomicWrite(String path, List<int> bytes) async {
    final tmp = File('$path.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    // Windows refuses to replace a file while another program (a virus
    // scanner, a backup) has it open, usually for a few milliseconds.
    for (var wait = 10; ; wait *= 2) {
      try {
        await tmp.rename(path);
        return;
      } on FileSystemException {
        if (!Platform.isWindows || wait > 320) rethrow;
        await Future<void>.delayed(Duration(milliseconds: wait));
      }
    }
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

class _Snapshot {
  _Snapshot(
    this.text,
    this.values,
    this.needsRewrite,
    this.fingerprint,
    this.length, [
    this.compressed,
  ]);

  /// [text] compressed, when the file was ([DecodedDocument.compressed]).
  final List<int>? compressed;

  /// The document as stored, and each top-level key's JSON text.
  final String text;
  final Map<String, String> values;
  final bool needsRewrite;
  final Uint8List fingerprint;
  final int length;
}
