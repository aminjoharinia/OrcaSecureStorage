import 'dart:async';
import 'dart:convert';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:web/web.dart' as web;
import 'package:orca_secure_storage/orca_secure_storage.dart';

import '../codec.dart';
import '../value.dart' show erasedChanges;
import '../log.dart';

class StorageImpl {
  StorageImpl(this.fileName, [this.path]);
  web.Storage get localStorage => web.window.localStorage;

  final String? path;
  final String fileName;
  StorageCodec _codec = StorageCodec(const StorageCodecConfig());

  // localStorage holds strings: current-format values are stored as this
  // prefix + base64. There is no gzip on the web, so they are uncompressed.
  static const _prefix = 'OSS:';

  ValueStorage<Map<String, dynamic>> subject = ValueStorage<Map<String, dynamic>>(<String, dynamic>{});

  // Set by every change; a flush with nothing new to save does nothing.
  bool _dirty = false;

  /// How long a save waits for more writes to join it. Each save encrypts
  /// and stores the whole container, so a burst of writes is saved once.
  static const saveDelay = Duration(milliseconds: 75);

  Timer? _delay;
  Completer<void>? _waiting;
  bool _now = false;

  // Kept for the container's lifetime; saves at once when the tab is hidden.
  // ignore: unused_field
  AppLifecycleListener? _lifecycle;

  /// Stops listening for the app being hidden. The last flush is the
  /// caller's. localStorage needs no lock: a tab runs one isolate, and other
  /// tabs are not coordinated (each keeps its own copy in memory).
  Future<void> close() async {
    _delay?.cancel();
    _lifecycle?.dispose();
    _lifecycle = null;
  }

  void clear() {
    _dirty = true;
    localStorage.removeItem(fileName);
    final removed = erasedChanges(subject.value?.keys ?? const <String>[]);
    subject
      ..value?.clear()
      ..changeValues(removed);
  }

  // The web has no folders: [path] is ignored by both.

  /// Whether the container has a value in localStorage, its own or (for the
  /// default container) the one stored under its name before the rename.
  static Future<bool> hasContainer(String container, [String? path]) async {
    final storage = web.window.localStorage;
    return _keysOf(
      container,
      withCopies: false,
    ).any((k) => storage.getItem(k) != null);
  }

  /// Removes the container's value, the 1.x value it was converted from and
  /// the copies kept aside (`.gs`, `.rejected`), so a deleted container is
  /// not converted again from old values. A container that is open keeps
  /// its data in memory, and its next save stores it again.
  static Future<void> deleteContainer(String container, [String? path]) async {
    final storage = web.window.localStorage;
    for (final key in _keysOf(container, withCopies: true)) {
      storage.removeItem(key);
    }
  }

  static List<String> _keysOf(String container, {required bool withCopies}) => [
    container,
    if (container == OrcaSecureStorage.defaultContainer)
      OrcaSecureStorage.legacyDefaultContainer,
    if (withCopies) ...['$container.gs', '$container.rejected'],
  ];

  Future<bool> _exists() async {
    return localStorage.getItem(fileName) != null;
  }

  //^ Each flush rewrites the whole container, so a burst of writes awaited
  //^ one by one used to rewrite it once per write (quadratic). Waiting
  //^ [saveDelay] lets the burst finish first; the flushes queued behind this
  //^ one then find nothing dirty and return. [saveNow] cuts the wait short.
  Future<void> flush() async {
    if (!_dirty) return;
    if (!_now) {
      final waiting = _waiting = Completer<void>();
      _delay = Timer(saveDelay, waiting.complete);
      await waiting.future;
      _waiting = null;
    }
    _now = false;
    if (!_dirty) return;
    _dirty = false;
    try {
      await _writeToStorage(subject.value ?? {});
    } catch (_) {
      _dirty = true;
      rethrow;
    }
  }

  /// Stores pending changes without waiting for [saveDelay]: for an
  /// explicit `flush()`, and when the tab is hidden (it may be closing).
  void saveNow() {
    if (!_dirty && _waiting == null) return;
    _now = true;
    _delay?.cancel();
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  T? read<T>(String key) {
    return subject.value![key] as T?;
  }

  bool containsKey(String key) => subject.value!.containsKey(key);

  T getKeys<T>() {
    return subject.value!.keys as T;
  }

  /// Values are decoded when the container is opened here.
  void decodeAll() {}

  T getValues<T>() {
    return subject.value!.values as T;
  }

  /// The web build re-encodes the whole container on each flush, so marking
  /// it dirty is enough.
  void markAllDirty() => _dirty = true;

  Future<void> init(Map<String, dynamic>? initialData, StorageCodecConfig config,
      Durability durability) async {
    // localStorage has no fsync; the browser decides when it reaches disk.
    _codec = StorageCodec(config);
    try {
      _lifecycle = AppLifecycleListener(onHide: saveNow, onPause: saveNow);
    } catch (_) {
      // No Flutter binding (plain Dart): saves still happen after the delay.
    }
    subject.value = initialData ?? <String, dynamic>{};
    if (await _exists()) {
      try {
        await _readFromStorage();
      } catch (_) {
        _lifecycle?.dispose();
        _lifecycle = null;
        rethrow;
      }
    } else {
      await _writeToStorage(subject.value ?? {});
    }
    return;
  }

  void remove(String key) {
    _dirty = true;
    subject
      ..value?.remove(key)
      ..changeValue(key, null);
  }

  /// Not used on the web, which keeps every value decoded.
  bool keepWrittenObjects = true;

  void writeAll(Map<String, dynamic> values) {
    // Refuse the whole batch if any value cannot be encoded.
    for (final v in values.values) {
      json.encode(v);
    }
    // Store everything before notifying: a listener that throws must not
    // leave part of the batch out.
    _dirty = true;
    final data = subject.value!..addAll(values);
    values.forEach((key, value) {
      // Skip a key that a listener has changed since; it was notified then.
      if (identical(data[key], value)) subject.changeValue(key, value);
    });
  }

  void write(String key, dynamic value) {
    // Refuse a value that cannot be encoded before storing it; every flush
    // encodes the whole container, so one bad value would stop all saves.
    json.encode(value);
    _dirty = true;
    subject
      ..value![key] = value
      ..changeValue(key, value);
  }

  Future<void> _writeToStorage(Map<String, dynamic> data) async {
    final plaintext = assembleDocument({
      for (final e in data.entries) e.key: json.encode(e.value),
    });
    final bytes = await _codec.encode(plaintext);
    localStorage.setItem(fileName, '$_prefix${base64.encode(bytes)}');
  }

  Future<void> _readFromStorage() async {
    var dataValue = localStorage.getItem(fileName);
    var legacyKey = fileName;
    if (dataValue == null && fileName == OrcaSecureStorage.defaultContainer) {
      // The default container before the rename.
      legacyKey = OrcaSecureStorage.legacyDefaultContainer;
      dataValue = localStorage.getItem(legacyKey);
    }
    if (dataValue == null) {
      await _writeToStorage(<String, dynamic>{});
      return;
    }
    final isCurrent = dataValue.startsWith(_prefix);
    final DecodedDocument doc;
    try {
      final bytes = isCurrent
          ? base64.decode(dataValue.substring(_prefix.length))
          : utf8.encode(dataValue); // 1.x: JSON text
      doc = await _codec.decode(bytes);
      subject.value = json.decode(doc.plaintext) as Map<String, dynamic>;
    } on LegacyPasswordMissing {
      // A 1.x value that only the password can read: write nothing, so a
      // later open with the password still converts it.
      throw LegacyPasswordRequiredException(fileName, legacyKey);
    } on EncryptedFileWithoutKey {
      // Starting empty would go on unencrypted.
      throw StateError('The container "$fileName" is encrypted. Pass its '
          'encryptionKey or password to init.');
    } catch (e) {
      // Keep the unreadable value instead of destroying it, then start empty.
      logError('Can not read box $fileName ($e)');
      if (legacyKey == fileName) {
        localStorage.setItem('$fileName.rejected', dataValue);
      }
      subject.value = <String, dynamic>{};
      await _writeToStorage(subject.value!);
      return;
    }
    // Outside the try: a conversion that cannot be stored (quota) fails the
    // open and leaves the value as it is, instead of starting empty.
    if (doc.needsRewrite || legacyKey != fileName) {
      // Leave the 1.x value in place: under its own key, or copied to
      // '<container>.gs' when the converted value replaces it.
      if (!isCurrent && legacyKey == fileName) {
        localStorage.setItem('$fileName.gs', dataValue);
      }
      await _writeToStorage(subject.value!);
    }
  }
}

extension FirstWhereExt<T> on Iterable<T> {
  T? firstWhereOrNull(bool Function(T element) test) {
    for (var element in this) {
      if (test(element)) return element;
    }
    return null;
  }
}
