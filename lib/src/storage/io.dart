import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../codec.dart';
import '../value.dart' show erasedChanges;
import '../log.dart';
import 'io_worker.dart';

class StorageImpl {
  StorageImpl(this.fileName, [this.path]);

  final String? path;
  final String fileName;

  final ValueStorage<Map<String, dynamic>> subject =
      ValueStorage<Map<String, dynamic>>(StoredValues());

  //^ Only keys changed since the last flush are re-encoded on this (UI)
  //^ isolate; the worker keeps every other key's JSON and does the joining,
  //^ encryption and file I/O. Encoding the whole container here cost
  //^ ~100 ms per write at 15 MB.
  final Set<String> _dirty = <String>{};
  // JSON of the values written since the last flush, made in [write] so a
  // value that cannot be encoded is refused there and never stored.
  final Map<String, String> _encoded = <String, String>{};
  bool _cleared = false;
  bool _fullResync = false;

  SendPort? _worker;
  // Kept for the container's lifetime; it compacts when the app is hidden.
  // ignore: unused_field
  AppLifecycleListener? _lifecycle;
  RawReceivePort? _replies;
  final Map<int, Completer<void>> _pending = {};
  int _nextId = 0;
  // Set when the worker isolate has exited.
  bool _workerGone = false;

  // Held while the container is open; see [_acquire].
  RandomAccessFile? _lockFile;
  String? _claimName;

  void clear() {
    final removed = erasedChanges(subject.value!.keys);
    subject.value!.clear();
    _dirty.clear();
    _encoded.clear();
    _cleared = true;
    // Listeners last, here and below: they may write (even the same key) or
    // throw, and the change must be recorded before that.
    subject.changeValues(removed);
  }

  /// Re-encode every key on the next flush, catching values that were
  /// mutated in place without a `write`.
  void markAllDirty() => _fullResync = true;

  Future<void> deleteBox() => _deleteFile();

  Future<void> flush() async {
    final reset = _fullResync || _cleared;
    if (!reset && _dirty.isEmpty) return;
    // Nobody would answer; the changes stay marked as unsaved.
    if (_workerGone) throw Exception('OrcaSecureStorage worker stopped');
    final data = subject.value!;
    // A full resync re-encodes every value, catching changes made in place.
    final full = _fullResync;
    final keys = full ? data.keys : _dirty;
    final changes = <String, String?>{};
    // Values changed in place to something JSON cannot hold. They must not
    // stop the other keys from being saved: they stay as last written, are
    // tried again with every save, and make this one fail at the end.
    final bad = <String>{};
    (Object, StackTrace)? badError;
    for (final key in keys) {
      if (!data.containsKey(key)) {
        changes[key] = null;
        continue;
      }
      final written = _encoded[key];
      if (!full && written != null) {
        changes[key] = written;
        continue;
      }
      try {
        changes[key] = switch (_held(key)) {
          // Never read, so never changed: its stored text is current.
          final RawJson raw => raw.json,
          final value => json.encode(value),
        };
      } on JsonUnsupportedObjectError catch (e, s) {
        bad.add(key);
        badError ??= (e, s);
        if (written != null) changes[key] = written;
      }
    }
    // After an erase the worker's old values must go, whatever happens.
    final keep = _cleared ? const <String>{} : bad;
    _fullResync = false;
    _cleared = false;
    _dirty
      ..clear()
      ..addAll(bad);
    _encoded.clear();

    if (reset || changes.isNotEmpty) await _send(reset, changes, keep);
    if (badError case (final e, final s)?) Error.throwWithStackTrace(e, s);
  }

  Future<void> _send(
    bool reset,
    Map<String, String?> changes,
    Set<String> keep,
  ) async {
    final id = _nextId++;
    final done = Completer<void>();
    _pending[id] = done;
    _replies?.keepIsolateAlive = true;
    _worker!.send(FlushRequest(id, reset, changes, keep: keep));
    try {
      await done.future;
    } catch (_) {
      // Which of these changes reached the file is unknown: send every key
      // again with the next flush.
      _fullResync = true;
      rethrow;
    }
  }

  // The first read decodes the value and keeps the result ([StoredValues]),
  // so later reads return the same object (changes made to it in place are
  // saved by save()).
  T? read<T>(String key) => subject.value![key] as T?;

  /// The value as it is held, without decoding it: maybe a [RawJson].
  dynamic _held(String key) => switch (subject.value!) {
    final StoredValues data => data.held(key),
    // Replaced through `listenable.value = ...`.
    final data => data[key],
  };

  /// Decodes every value not read yet, before the whole map is handed out.
  void decodeAll() {
    final data = subject.value!;
    for (final key in data.keys.toList()) {
      data[key]; // decodes it
    }
  }

  bool containsKey(String key) => subject.value!.containsKey(key);

  T getKeys<T>() {
    return subject.value!.keys as T;
  }

  T getValues<T>() {
    decodeAll();
    return subject.value!.values as T;
  }

  /// Saves are not delayed here; see the web version.
  void saveNow() {}

  Future<void> init(
    Map<String, dynamic>? initialData,
    StorageCodecConfig config,
    Durability durability,
  ) async {
    // A copy: the caller's map may be const, and must not change with ours.
    subject.value = StoredValues({...?initialData});
    final dir = await _dir();
    final main = _file(dir, '.oss');
    final backup = _file(dir, '.ossbak');
    final log = _file(dir, '.osslog');
    main.parent.createSync(recursive: true);
    await _acquire(dir);
    try {
      await _start(dir, main, backup, log, config, durability);
    } catch (_) {
      await _stopWorker();
      _release();
      rethrow;
    }
  }

  Future<void> _start(
    String dir,
    File main,
    File backup,
    File log,
    StorageCodecConfig config,
    Durability durability,
  ) async {
    final ready = Completer<WorkerReady>();
    final loaded = Completer<Map<String, dynamic>>();
    // Awaited only when there is data; a worker failure must not surface
    // as an unhandled error otherwise.
    loaded.future.ignore();
    _replies = RawReceivePort((dynamic msg) {
      if (msg is WorkerReady) {
        ready.complete(msg);
      } else if (msg is LoadedData) {
        loaded.complete(msg.data);
      } else if (msg is FlushReply) {
        final done = _pending.remove(msg.id);
        _keepAliveWhileWaiting();
        if (msg.error == null) {
          done?.complete();
        } else {
          done?.completeError(Exception(msg.error));
        }
      } else if (msg == null) {
        // The worker exited (after close(), or it died).
        _workerGone = true;
        final error = Exception('OrcaSecureStorage worker stopped');
        if (!ready.isCompleted) ready.completeError(error);
        if (!loaded.isCompleted) loaded.completeError(error);
        for (final done in _pending.values) {
          done.completeError(error);
        }
        _pending.clear();
      } else if (msg is List) {
        // Uncaught worker error: [error, stack].
        final error = Exception(
          'OrcaSecureStorage worker failed: ${msg.first}',
        );
        if (!ready.isCompleted) ready.completeError(error);
        if (!loaded.isCompleted) loaded.completeError(error);
        for (final done in _pending.values) {
          done.completeError(error);
        }
        _pending.clear();
      }
    });
    //^ The port keeps this isolate alive only while an answer is awaited
    //^ (opening, a flush, closing), so an open container never keeps an
    //^ isolate running by itself, and a background isolate that awaits
    //^ init or flush is not ended halfway for lack of anything to wait on.
    _replies!.keepIsolateAlive = true;

    await Isolate.spawn(
      storageWorkerMain,
      WorkerInit(
        _replies!.sendPort,
        main.path,
        backup.path,
        log.path,
        [for (final f in _legacyFiles(dir)) f.path],
        config,
        fsyncLog: durability == Durability.fsync,
        parent: Isolate.current.controlPort,
      ),
      onError: _replies!.sendPort,
      onExit: _replies!.sendPort,
      debugName: 'OrcaSecureStorage:$fileName',
    );
    final result = await ready.future;
    for (final warning in result.warnings) {
      logError(warning);
    }
    if (result.error case final error?) throw error;
    if (result.legacyPasswordRequired case final legacy?) {
      // The worker wrote nothing and stopped; open nothing either.
      throw LegacyPasswordRequiredException(fileName, legacy);
    }
    if (result.legacyRejected case (final file, final reason)?) {
      throw LegacyFileRejectedException(fileName, file, reason);
    }
    _worker = result.port;

    _watchLifecycle();

    if (!result.hasData) {
      // Refuse initial data that cannot be stored before anything is written.
      json.encode(subject.value);
      _fullResync = true;
      await flush();
    } else {
      subject.value = StoredValues(await loaded.future);
    }
    _keepAliveWhileWaiting();
  }

  void _keepAliveWhileWaiting() {
    _replies?.keepIsolateAlive = _pending.isNotEmpty;
  }

  //^ Writes go to a change log until the app is idle; when it leaves the
  //^ foreground, fold the log into the snapshot right away. The log is
  //^ already durable, this only keeps it short.
  void _watchLifecycle() {
    try {
      _lifecycle = AppLifecycleListener(
        onHide: _compactNow,
        onPause: _compactNow,
        onDetach: _compactNow,
      );
    } catch (_) {
      // No Flutter binding (e.g. plain Dart): the idle timer still compacts.
    }
  }

  /// Stops the worker after every request sent so far is done, and releases
  /// the container's lock. The last flush is the caller's.
  Future<void> close() async {
    await _stopWorker();
    _release();
  }

  Future<void> _stopWorker() async {
    _lifecycle?.dispose();
    _lifecycle = null;
    final worker = _worker;
    _worker = null;
    if (worker != null && !_workerGone) {
      final id = _nextId++;
      final done = Completer<void>();
      _pending[id] = done;
      _replies?.keepIsolateAlive = true;
      worker.send(CloseRequest(id));
      try {
        await done.future;
      } catch (e) {
        logError('closing $fileName: $e');
      }
    }
    _replies?.close();
    _replies = null;
  }

  //^ One opener per container. Two openers (two processes, or two isolates
  //^ or Flutter engines of one app) would each append to the log and replace
  //^ the snapshot, losing each other's changes.
  //^ - Between processes: an exclusive lock on `<container>.osslock`. The OS
  //^   releases it when the process ends.
  //^ - Within the process: file locks do not exclude each other there (POSIX
  //^   locks belong to the process), so the opener's isolate is registered
  //^   under the files' real path in the process-wide IsolateNameServer. An
  //^   entry left by an isolate that is gone (an engine destroyed without
  //^   close()) is noticed with an immediate-priority ping, which a live
  //^   isolate answers even while busy, and taken over.
  Future<void> _acquire(String dir) async {
    final lockPath = _file(dir, '.osslock').path;
    final realDir = Directory(dir).resolveSymbolicLinksSync();
    final name =
        'OrcaSecureStorage:'
        '${Platform.isWindows ? '$realDir/$fileName'.toLowerCase() : '$realDir/${_nameOnDisk(dir)}'}';
    if (!await _claim(name)) {
      throw ContainerInUseException(fileName, lockPath);
    }
    final RandomAccessFile file;
    try {
      file = File(lockPath).openSync(mode: FileMode.append);
    } catch (_) {
      // Not opened: a later init must be able to claim it.
      IsolateNameServer.removePortNameMapping(name);
      rethrow;
    }
    try {
      // The first byte, not "to the end": the file stays empty.
      file.lockSync(FileLock.exclusive, 0, 1);
    } on FileSystemException {
      file.closeSync();
      IsolateNameServer.removePortNameMapping(name);
      throw ContainerInUseException(fileName, lockPath);
    }
    _lockFile = file;
    _claimName = name;
  }

  //^ On a case-insensitive disk (the default on macOS) 'Box' and 'box' are the
  //^ same files, so they need the same claim: the lowercase name. This depends
  //^ on the disk, not the system, so ask it, using the lock file. That file is
  //^ never opened here once it exists: closing it would release a POSIX lock
  //^ this process already holds on it.
  String _nameOnDisk(String dir) {
    final lower = fileName.toLowerCase();
    if (lower == fileName) return fileName;
    final lock = _file(dir, '.osslock');
    if (!lock.existsSync()) {
      try {
        lock.createSync(exclusive: true);
      } on FileSystemException {
        if (!lock.existsSync()) rethrow; // else: another opener was faster
      }
    }
    final other = _file(dir, '.osslock', lower);
    return other.existsSync() &&
            FileSystemEntity.identicalSync(lock.path, other.path)
        ? lower
        : fileName;
  }

  void _release() {
    final file = _lockFile;
    _lockFile = null;
    if (file != null) {
      try {
        file.unlockSync(0, 1);
      } on FileSystemException {
        // Closing releases it anyway.
      }
      file.closeSync();
    }
    final name = _claimName;
    _claimName = null;
    if (name != null) IsolateNameServer.removePortNameMapping(name);
  }

  static Future<bool> _claim(String name) async {
    final mine = Isolate.current.controlPort;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (IsolateNameServer.registerPortWithName(mine, name)) return true;
      final owner = IsolateNameServer.lookupPortByName(name);
      if (owner == null) continue; // released meanwhile
      if (owner == mine || await _answers(owner)) return false;
      // Its isolate is gone: take over, unless someone else already did.
      if (IsolateNameServer.lookupPortByName(name) == owner) {
        IsolateNameServer.removePortNameMapping(name);
      }
    }
    return false;
  }

  static Future<bool> _answers(SendPort controlPort) async {
    final reply = RawReceivePort();
    final answered = Completer<bool>();
    reply.handler = (_) {
      if (!answered.isCompleted) answered.complete(true);
    };
    final timeout = Timer(const Duration(seconds: 1), () {
      if (!answered.isCompleted) answered.complete(false);
    });
    Isolate(
      controlPort,
    ).ping(reply.sendPort, response: true, priority: Isolate.immediate);
    final alive = await answered.future;
    timeout.cancel();
    reply.close();
    return alive;
  }

  void _compactNow() {
    final worker = _worker;
    if (worker == null || _workerGone) return;
    final id = _nextId++;
    final done = Completer<void>();
    _pending[id] = done;
    _replies?.keepIsolateAlive = true;
    done.future.catchError((Object e) => logError('$e'));
    worker.send(CompactRequest(id));
  }

  void remove(String key) {
    subject.value!.remove(key);
    _dirty.add(key);
    _encoded.remove(key);
    subject.changeValue(key, null);
  }

  /// False: written values are kept as their JSON text ([RawJson]) and
  /// decoded when read, instead of as the objects written.
  bool keepWrittenObjects = true;

  void write(String key, dynamic value) {
    final encoded = json.encode(value); // throws before anything changes
    _store(key, value, encoded, asText: !keepWrittenObjects);
    subject.changeValue(key, value);
  }

  /// Every value as text, see `OrcaSecureStorage.writeAll`.
  void writeAll(Map<String, dynamic> values) {
    // Encode everything first: a value that cannot be encoded throws
    // before anything is stored.
    final encoded = {
      for (final e in values.entries) e.key: json.encode(e.value),
    };
    // Store everything before notifying: a listener that throws must not
    // leave part of the batch out.
    values.forEach(
      (key, value) => _store(key, value, encoded[key]!, asText: true),
    );
    values.forEach((key, value) {
      // Skip a key that a listener has changed since; it was notified then.
      if (identical(_encoded[key], encoded[key])) {
        subject.changeValue(key, value);
      }
    });
  }

  void _store(
    String key,
    dynamic value,
    String encoded, {
    required bool asText,
  }) {
    final data = subject.value!;
    data[key] = !asText
        ? value
        : data is StoredValues
        ? RawJson(encoded)
        : json.decode(encoded); // replaced through `listenable.value = ...`
    _dirty.add(key);
    _encoded[key] = encoded;
  }

  // Current files: <container>.oss, .ossbak and .osslog. Files written by
  // 1.x (and get_storage) are <container>.gs and <container>.bak; they are
  // converted once and then left alone.
  List<File> _currentFiles(String dir) => [
    _file(dir, '.oss'),
    _file(dir, '.ossbak'),
    _file(dir, '.osslog'),
  ];

  /// Copies kept aside after a failed open (see [rejectedPaths]).
  List<File> _rejectedFiles(String dir) => [
    for (final ext in ['.oss', '.ossbak', '.osslog'])
      for (final path in rejectedPaths(_file(dir, ext).path)) File(path),
  ];

  /// Legacy main/backup pairs, in the order they are tried.
  List<File> _legacyFiles(String dir) => [
    _file(dir, '.gs'),
    _file(dir, '.bak'),
    if (fileName == OrcaSecureStorage.defaultContainer) ...[
      _file(dir, '.gs', OrcaSecureStorage.legacyDefaultContainer),
      _file(dir, '.bak', OrcaSecureStorage.legacyDefaultContainer),
    ],
  ];

  Future<bool> _hasFile() async {
    final dir = await _dir();
    return [
      ..._currentFiles(dir),
      ..._legacyFiles(dir),
    ].any((f) => f.existsSync());
  }

  /// Deletes the container's current, legacy and rejected files, so a
  /// deleted container is not converted again from its old files, and the
  /// `.tmp` files a crash during a save leaves behind.
  Future<void> _deleteFile() async {
    final dir = await _dir();
    for (final file in [
      ..._currentFiles(dir),
      for (final file in _currentFiles(dir)) File('${file.path}.tmp'),
      ..._legacyFiles(dir),
      ..._rejectedFiles(dir),
    ]) {
      if (file.existsSync()) await file.delete();
    }
  }

  Future<String> _dir() async =>
      path ?? (await getApplicationDocumentsDirectory()).path;

  File _file(String dir, String extension, [String? name]) {
    final separator = Platform.isWindows ? '\\' : '/';
    return File('$dir$separator${name ?? fileName}$extension');
  }

  /// Refused with a [ContainerInUseException] while another opener has the
  /// container. The `.osslock` file is kept: deleting a lock file another
  /// opener may be about to lock would let two openers in.
  static Future<void> deleteContainer(String container, [String? path]) async {
    final tmp = StorageImpl(container, path);
    final dir = await tmp._dir();
    if (!Directory(dir).existsSync()) return;
    await tmp._acquire(dir);
    try {
      await tmp._deleteFile();
    } finally {
      tmp._release();
    }
  }

  static Future<bool> hasContainer(String container, [String? path]) async {
    final tmp = StorageImpl(container, path);
    return tmp._hasFile();
  }
}
