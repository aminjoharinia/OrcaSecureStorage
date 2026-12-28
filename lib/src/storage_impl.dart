import 'dart:async';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:webcrypto/webcrypto.dart' show fillRandomBytes;

import 'binding.dart';
import 'codec.dart';
import 'durability.dart';
import 'exceptions.dart';
import 'log.dart';
import 'storage/html.dart' if (dart.library.io) 'storage/io.dart';
import 'value.dart';

typedef VoidCallback = void Function();
typedef ValueSetter<T> = void Function(T value);

/// Instantiate OrcaSecureStorage to access storage driver apis
class OrcaSecureStorage {
  static String kNonce = 'nonce';
  static String kMac = 'mac';
  static String kCipherText = 'cipherText';

  /// The container used when none is given.
  static const String defaultContainer = 'OrcaSecureStorage';

  /// The default container's name before the rename. Its files
  /// (`GetSecureStorage.gs`) are converted when [defaultContainer] has none.
  static const String legacyDefaultContainer = 'GetSecureStorage';

  /// A new random 256-bit key for [encryptionKey]. Generate it once and keep
  /// it in secure platform storage (Keychain, Android Keystore, ...).
  static Uint8List generateKey() {
    final key = Uint8List(32);
    fillRandomBytes(key);
    return key;
  }

  /// Returns the open [container], or starts opening it: await [initStorage]
  /// before using it. [init] does both, for containers without a [path].
  ///
  /// With a [path], while the container is closing, this returns a new
  /// instance that opens once [close] is done. If closing fails, its
  /// [initStorage] throws that error and the old instance stays open. Without
  /// a [path] (or without the key of an encrypted container) it returns the
  /// instance being closed.
  factory OrcaSecureStorage({
    String container = defaultContainer,
    String? password,
    List<int>? encryptionKey,
    String? path,
    Map<String, dynamic>? initialData,
    bool migrateUnencrypted = false,
    Durability? durability,
    bool? keepWrittenObjects,
  }) {
    if (encryptionKey != null && encryptionKey.length != 32) {
      throw ArgumentError.value(
        encryptionKey.length,
        'encryptionKey',
        'must be 32 bytes (AES-256)',
      );
    }
    final current = _sync[container];
    final reopening =
        current != null &&
        current._closing != null &&
        path != null &&
        // Without its key this only looks up the container; opening it again
        // would go on unencrypted.
        !(path == current._path &&
            current._encrypted &&
            password == null &&
            encryptionKey == null);
    if (current case final open? when !reopening) {
      // `OrcaSecureStorage()` without arguments returns the open container;
      // different arguments would be silently ignored, so they throw.
      final conflict = [
        if (password != null && password != open._password) 'password',
        if (encryptionKey != null && !_sameBytes(encryptionKey, open._key))
          'encryptionKey',
        if (path != null && path != open._path) 'path',
        if (migrateUnencrypted && !open._migrateUnencrypted)
          'migrateUnencrypted',
        if (durability != null && durability != open._durability) 'durability',
        if (keepWrittenObjects != null &&
            keepWrittenObjects != open._concrete.keepWrittenObjects)
          'keepWrittenObjects',
      ];
      if (conflict.isNotEmpty) {
        throw StateError(
          'Container "$container" is already open with a '
          'different ${conflict.join(', ')}. Use the same arguments, or '
          'none to get the open container.',
        );
      }
      return open;
    }
    if (password == null &&
        encryptionKey == null &&
        _closedEncrypted.contains((container, path))) {
      throw StateError(
        'Container "$container" was closed. Open it again with '
        'OrcaSecureStorage.init and its encryptionKey or password; without '
        'them it would be stored unencrypted.',
      );
    }
    final instance = OrcaSecureStorage._internal(
      container,
      path,
      initialData,
      password,
      migrateUnencrypted,
      encryptionKey,
      durability ?? Durability.fsync,
      reopening ? current : null,
    );
    instance._concrete.keepWrittenObjects = keepWrittenObjects ?? true;
    _sync[container] = instance;
    return instance;
  }

  static bool _sameBytes(List<int> a, List<int>? b) {
    if (b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  OrcaSecureStorage._internal(
    String key, [
    String? path,
    Map<String, dynamic>? initialData,
    String? password,
    bool migrateUnencrypted = false,
    List<int>? encryptionKey,
    Durability durability = Durability.fsync,
    OrcaSecureStorage? closing,
  ]) : _password = password,
       _durability = durability,
       _key = encryptionKey == null ? null : List<int>.of(encryptionKey),
       _path = path,
       _migrateUnencrypted = migrateUnencrypted {
    _concrete = StorageImpl(key, path);
    _initialData = initialData;

    final closed = closing?._closing;
    // Its error is reported by initStorage, which starts waiting later.
    closed?.ignore();
    initStorage = Future<bool>(() async {
      if (closed != null) {
        try {
          await closed;
        } catch (_) {
          // The old instance is still open and has unsaved changes.
          _sync[key] = closing!;
          rethrow;
        }
      }
      // The 1.x key is derived from the password by the codec, in the
      // background isolate, and only when a 1.x file is actually read.
      try {
        await _init(
          StorageCodecConfig(
            password: password,
            keyBytes: _key,
            migrateUnencrypted: migrateUnencrypted,
            nonceField: kNonce,
            macField: kMac,
            cipherTextField: kCipherText,
          ),
        );
      } catch (_) {
        // Not opened (a 1.x file needs the password, the container is in
        // use elsewhere, ...): let a later init open it afresh.
        if (identical(_sync[key], this)) _sync.remove(key);
        rethrow;
      }
      _opened = true;
      return true;
    });
  }

  static final Map<String, OrcaSecureStorage> _sync = {};

  /// (container, path) of the encrypted containers closed here: code still
  /// calling `OrcaSecureStorage()` for one must not open it unencrypted.
  static final Set<(String, String?)> _closedEncrypted = {};

  // The arguments the container was opened with.
  final String? _password;
  final List<int>? _key;
  final String? _path;
  final bool _migrateUnencrypted;
  final Durability _durability;

  bool get _encrypted => _password != null || _key != null;

  /// No longer used; await [flush] to wait for saves.
  @Deprecated('Not used by OrcaSecureStorage any more.')
  final microtask = Microtask();

  /// Opens the container. Await it before using the container: until it
  /// completes, [write] and every other change, [save] and [flush] throw a
  /// [StateError], and [read] does not see the stored data.
  ///
  /// Encryption: pass a [password] (the key is derived with PBKDF2, 600,000
  /// iterations, ~40 ms per container when opening), or an [encryptionKey]
  /// of 32 random bytes you keep in secure platform storage (no derivation,
  /// fast to open; see [generateKey]). Pass both to convert password-protected
  /// files, including 1.x files, to the key. If 1.x files may still turn up
  /// (an app released with get_secure_storage 1.x), keep passing both.
  ///
  /// Files from 1.x are detected and rewritten in the current format when
  /// opened. An encrypted file opened with neither a [password] nor an
  /// [encryptionKey] throws a [StateError] and is left as it is, and a file
  /// that cannot be read or written at the moment throws too; init can then
  /// be called again. If the container has no current file and its 1.x file is
  /// encrypted but no [password] was given, this throws a
  /// [LegacyPasswordRequiredException] and writes nothing, so the 1.x file
  /// can still be converted by a later call with the password. The same goes
  /// for a 1.x or get_storage file refused because the [password] is wrong or
  /// because it is not encrypted: this throws a [LegacyFileRejectedException].
  ///
  /// When encrypted, a file that is not encrypted is refused unless
  /// [migrateUnencrypted] is true, in which case it is loaded and encrypted.
  /// A refused file in the current format is kept aside as
  /// `<container>.oss.rejected` and the container starts empty.
  ///
  /// [durability] (not in localStorage) decides whether saves are fsynced before they
  /// count as saved: [Durability.fsync] (the default) or [Durability.os].
  ///
  /// [keepWrittenObjects] (files only, default true): with false, `write`
  /// keeps a value as its JSON text (decoded again when read) instead of
  /// the object you wrote, which takes several times less memory. Then
  /// `read` returns a new object, and a change made in place to the object
  /// you wrote is not saved by [save]: write the value again instead.
  ///
  /// While the container is closing, this waits for [close] and then opens it
  /// again.
  static Future<bool> init({
    String container = defaultContainer,
    String? password,
    List<int>? encryptionKey,
    bool migrateUnencrypted = false,
    Durability? durability,
    bool? keepWrittenObjects,
  }) {
    ensureBinding();
    if (_sync[container]?._closing case final closing?) {
      // Copied now: the caller may clear its key once this returns.
      final key = encryptionKey == null ? null : List<int>.of(encryptionKey);
      Future<bool> open(Object? _) => init(
        container: container,
        password: password,
        encryptionKey: key,
        migrateUnencrypted: migrateUnencrypted,
        durability: durability,
        keepWrittenObjects: keepWrittenObjects,
      );
      // If closing fails, the container is still open and is used as it is.
      return closing.then(open, onError: open);
    }
    // An explicit init decides anew whether the container is encrypted.
    _closedEncrypted.remove((container, null));
    return OrcaSecureStorage(
      container: container,
      password: password,
      encryptionKey: encryptionKey,
      migrateUnencrypted: migrateUnencrypted,
      durability: durability,
      keepWrittenObjects: keepWrittenObjects,
    ).initStorage;
  }

  static Future<bool> hasContainer(String container, [String? path]) =>
      StorageImpl.hasContainer(container, path);

  /// Deletes the container's files. A container open here on the same
  /// files is closed first (its pending changes are saved, then deleted).
  /// Throws a [ContainerInUseException] while another process, isolate or
  /// Flutter engine has it open.
  static Future<void> deleteContainer(String container, [String? path]) async {
    if (_sync[container] case final open? when open._path == path) {
      await open.close();
    }
    await StorageImpl.deleteContainer(container, path);
  }

  /// Saves pending changes, then releases the container: its background
  /// isolate stops and its files can be opened by another process, isolate
  /// or engine. Listeners are removed. Afterwards every method of this
  /// instance throws a [StateError]; `OrcaSecureStorage.init` opens the
  /// container again (as a new instance).
  ///
  /// Writes made while closing throw. If the final save fails, this throws
  /// and the container stays open, so nothing unsaved is dropped; call
  /// close again to retry. Calling it on a closed container does nothing.
  Future<void> close() async {
    if (_closed) return;
    final closing = _closing ??= _close();
    try {
      await closing;
    } catch (_) {
      if (identical(_closing, closing)) _closing = null;
      rethrow;
    }
  }

  bool _closed = false;
  Future<void>? _closing;

  Future<void> _close() async {
    var opened = true;
    try {
      await initStorage;
    } catch (_) {
      opened = false; // nothing to save or stop
    }
    if (opened) {
      await _flushNow();
      await _concrete.close();
    }
    _closed = true;
    final name = _concrete.fileName;
    if (identical(_sync[name], this)) _sync.remove(name);
    if (_encrypted) {
      _closedEncrypted.add((name, _path));
    } else {
      _closedEncrypted.remove((name, _path));
    }
    _keyListeners.clear();
    _concrete.subject.dispose();
  }

  void _checkOpen() {
    if (_closed) {
      throw StateError('Container "${_concrete.fileName}" is closed.');
    }
  }

  // Set once the stored data is loaded. It replaces whatever is in memory, so
  // a change made before that would be lost.
  bool _opened = false;

  void _checkOpened() {
    _checkOpen();
    if (!_opened) {
      throw StateError(
        'Container "${_concrete.fileName}" is not open yet. '
        'Await OrcaSecureStorage.init (or initStorage) before writing to it.',
      );
    }
  }

  void _checkWritable() {
    _checkOpened();
    if (_closing != null) {
      throw StateError('Container "${_concrete.fileName}" is closing.');
    }
  }

  Future<void> _init(StorageCodecConfig config) async {
    await _concrete.init(_initialData, config, _durability);
  }

  /// Reads a value in your container with the given key.
  T? read<T>(String key) {
    _checkOpen();
    return _concrete.read(key);
  }

  /// Reads a list with elements of type [T]. Use this instead of
  /// `read<List<T>>`, which throws once the container has been reopened:
  /// a list loaded from disk is a `List<dynamic>`.
  ///
  /// The result shares its elements with the stored list, so [save] stores
  /// changes made to it. An element that is not a [T] throws a [TypeError]
  /// when it is accessed. Returns null if there is no value.
  List<T>? readList<T>(String key) {
    final list = read<List<dynamic>>(key);
    return list is List<T> ? list : list?.cast<T>();
  }

  T getKeys<T>() {
    _checkOpen();
    return _concrete.getKeys();
  }

  T getValues<T>() {
    _checkOpen();
    return _concrete.getValues();
  }

  /// Whether [key] has a value other than null. A key stored with a null
  /// value returns false; use [containsKey] to tell it from a missing key.
  bool hasData(String key) {
    return (read(key) == null ? false : true);
  }

  /// Whether [key] is in the container, even with a null value.
  bool containsKey(String key) {
    _checkOpen();
    return _concrete.containsKey(key);
  }

  Map<String, dynamic> get changes => _concrete.subject.changes;

  /// Listen changes in your container
  VoidCallback listen(VoidCallback value) {
    _checkOpen();
    return _concrete.subject.addListener(value);
  }

  final Map<Function, Function> _keyListeners = <Function, Function>{};

  /// Calls [callback] with the new value whenever [key] is written or
  /// removed, and with null when [erase] removes it. On the web, also when
  /// another tab changed it. Returns a function that removes the listener.
  VoidCallback listenKey(String key, ValueSetter callback) {
    _checkOpen();
    listen() {
      // One key per write or remove; every removed key after an erase.
      if (changes.containsKey(key)) {
        callback(changes[key]);
      }
    }

    _keyListeners[callback] = listen;
    return _concrete.subject.addListener(listen);
  }

  /// Writes [value] under [key]. The value is readable at once; it is saved
  /// in the background, together with other writes made in the same
  /// event-loop turn. The returned future does not wait for the save: await
  /// [flush] for that, and to see save errors.
  ///
  /// The value is converted to JSON here (objects through their `toJson`),
  /// and saved as it is now; after changing it in place, call [save]. A value
  /// that cannot be converted throws a [JsonUnsupportedObjectError] right
  /// away and nothing is stored.
  Future<void> write(String key, dynamic value) {
    _checkWritable();
    return _saveAfter(() => _concrete.write(key, value));
  }

  /// Writes every entry of [values], as [write] does for one, saved
  /// together. Whatever `keepWrittenObjects` is, the values are kept as
  /// their JSON text and decoded when read (files; the web keeps objects), so
  /// a large import does not keep every value in memory as objects: read
  /// returns new objects, and a change made in place to an object you
  /// passed is not saved by [save]. If any value cannot be converted to
  /// JSON, a [JsonUnsupportedObjectError] is thrown and nothing is stored.
  Future<void> writeAll(Map<String, dynamic> values) {
    _checkWritable();
    return _saveAfter(() => _concrete.writeAll(values));
  }

  /// Like [write], without saving. Throws the same way for a value that
  /// cannot be converted to JSON.
  void writeInMemory(String key, dynamic value) {
    _checkWritable();
    _concrete.write(key, value);
  }

  /// Write data on your only if data is null
  Future<void> writeIfNull(String key, dynamic value) {
    if (read(key) != null) return Future<void>.value();
    return write(key, value);
  }

  /// remove data from container by key
  Future<void> remove(String key) {
    _checkWritable();
    return _saveAfter(() => _concrete.remove(key));
  }

  /// clear all data on your container
  Future<void> erase() {
    _checkWritable();
    return _saveAfter(_concrete.clear);
  }

  /// Persists the container. Unlike [write], this re-encodes every key, so
  /// values changed in place (without a `write`) are saved too.
  Future<void> save() {
    _checkWritable();
    _concrete.markAllDirty();
    return _tryFlush();
  }

  /// Completes when every change made so far is saved (for files: fsynced,
  /// unless opened with [Durability.os]; in localStorage: stored right away
  /// instead of after the usual short delay). Saves anything not saved yet,
  /// including changes whose save failed earlier. Throws if saving fails;
  /// the changes stay in memory and are tried again with the next write or
  /// [flush]. A value changed in place to something JSON cannot hold makes it
  /// throw too, until it is corrected or removed; the other keys are saved.
  Future<void> flush() {
    _checkOpened();
    return _flushNow();
  }

  Future<void> _flushNow() async {
    // Errors from earlier saves are superseded by this attempt.
    _saveError = null;
    _concrete.saveNow();
    // Schedule a save even if one looks pending: `queue.cancelAllJobs()` can
    // drop a queued save without clearing the flag.
    _saveScheduled = false;
    _tryFlush();
    // The save scheduled above joins the queue first.
    await Future<void>.microtask(() {});
    await queue.add(() async {});
    final error = _saveError;
    if (error != null) {
      _saveError = null;
      Error.throwWithStackTrace(error.$1, error.$2);
    }
  }

  /// Makes a change and schedules its save, also when a listener throws: the
  /// change was made before listeners were called.
  Future<void> _saveAfter(void Function() change) {
    try {
      change();
    } finally {
      _tryFlush();
    }
    return Future<void>.value();
  }

  bool _saveScheduled = false;
  (Object, StackTrace)? _saveError;

  //^ At most one save waits in [queue] behind the one running: writes made
  //^ before a save starts are all picked up by it, so the flag is cleared
  //^ only when it starts. (Clearing it when the save was queued let each
  //^ awaited write queue its own save; a 10,000-write loop left thousands of
  //^ empty saves that then ran back to back, freezing the UI for ~200 ms.)
  //^ Saves run one at a time. A save never throws into the queue: errors
  //^ are logged and kept for [flush].
  Future<void> _tryFlush() async {
    if (_saveScheduled) return;
    _saveScheduled = true;
    // Nobody awaits this future; a cancelled save completes it with an error.
    scheduleMicrotask(() => queue.add(_flush).ignore());
  }

  Future<void> _flush() async {
    // Changes made from here on need another save.
    _saveScheduled = false;
    try {
      await _concrete.flush();
    } catch (e, s) {
      logError('saving failed ($e)');
      _saveError ??= (e, s);
    }
  }

  late StorageImpl _concrete;

  /// Runs saves one at a time. `await queue.add(() async {})` waits for
  /// the saves queued so far.
  SaveQueue queue = SaveQueue();

  /// listenable of container. Decodes every value not read yet first (on
  /// files, values are decoded when first read), since the map is handed
  /// out as it is.
  ValueStorage<Map<String, dynamic>> get listenable {
    _checkOpen();
    _concrete.decodeAll();
    return _concrete.subject;
  }

  /// Completes when the container is open; see [init].
  late Future<bool> initStorage;
  Map<String, dynamic>? _initialData;

  /// No longer set: the 1.x key is derived only when a 1.x file is read.
  @Deprecated('Not set any more; storage uses AES-256-GCM.')
  AesCtr? algorithm;
  @Deprecated('Not set any more; storage uses AES-256-GCM.')
  SecretKey? secretKey;
}

/// Runs jobs one at a time, in the order added. When the queue is idle, an
/// added job starts at once. A job that throws (an `Error` too) fails only
/// its own future; the jobs after it still run.
class SaveQueue {
  final List<(Completer<dynamic>, FutureOr<dynamic> Function())> _jobs = [];
  bool _active = false;

  Future<T> add<T>(FutureOr<T> Function() job) {
    final completer = Completer<T>();
    _jobs.add((completer, job));
    _next();
    return completer.future;
  }

  /// Drops the jobs that have not started yet; their futures complete with
  /// a [SaveQueueCancelledException], so nothing waits on them forever.
  /// The job running now finishes.
  void cancelAllJobs() {
    final dropped = List.of(_jobs);
    _jobs.clear();
    for (final (completer, _) in dropped) {
      completer.completeError(SaveQueueCancelledException());
    }
  }

  Future<void> _next() async {
    if (_active || _jobs.isEmpty) return;
    _active = true;
    final (completer, job) = _jobs.removeAt(0);
    try {
      completer.complete(await job());
    } catch (e, s) {
      completer.completeError(e, s);
    }
    _active = false;
    _next();
  }
}

/// The error a job dropped by [SaveQueue.cancelAllJobs] completes with.
class SaveQueueCancelledException implements Exception {
  @override
  String toString() =>
      'SaveQueueCancelledException: the job was cancelled before it started';
}

class Microtask {
  int _version = 0;
  int _microtask = 0;

  void exec(Function callback) {
    if (_microtask == _version) {
      _microtask++;
      scheduleMicrotask(() {
        _version++;
        _microtask = _version;
        callback();
      });
    }
  }
}

typedef KeyCallback = Function(String);
typedef StringCallback = Future<String> Function(String input);
