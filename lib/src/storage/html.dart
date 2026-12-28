import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:web/web.dart' as web;

import '../codec.dart';
import '../durability.dart';
import '../log.dart';
import '../value.dart';
import 'indexed_db.dart';
import 'local_storage.dart';
import 'web_backend.dart';

/// Whether new containers are stored in IndexedDB. Only changed by tests and
/// the benchmark.
@visibleForTesting
bool useIndexedDb = true;

/// The web's storage: IndexedDB. A container that is in localStorage, from
/// version 2 or because IndexedDB was not available, is moved when it is
/// opened (see [IndexedDbStorage]). Where IndexedDB does not work, localStorage
/// is used as before.
class StorageImpl {
  StorageImpl(this.fileName, [this.path]);

  // The web has no folders: the path is ignored, here and below.
  final String? path;
  final String fileName;

  final ValueStorage<Map<String, dynamic>> subject =
      ValueStorage<Map<String, dynamic>>(<String, dynamic>{});

  /// Set by [init]. `OrcaSecureStorage` lets nothing but reads through before.
  late WebBackend _backend;

  /// The localStorage key that says the container is in IndexedDB. Without
  /// it, a browser that has IndexedDB switched off for a while would open the
  /// old data in localStorage, or an empty container.
  ///
  /// Written after the container is stored: the other way round, a crash in
  /// between would make data that is only in localStorage look unavailable.
  static String _markerOf(String container) => '$container.idb';

  static bool _isMarked(String container) =>
      web.window.localStorage.getItem(_markerOf(container)) != null;

  Future<void> init(
    Map<String, dynamic>? initialData,
    StorageCodecConfig config,
    Durability durability,
  ) async {
    if (!useIndexedDb) return _initLocal(initialData, config, durability);
    final marked = _isMarked(fileName);
    final indexedDb = IndexedDbStorage(fileName, subject);
    final bool exists;
    try {
      exists = await indexedDb.connect();
    } catch (e) {
      // Its data is there, only not now: opening it empty would hide that.
      if (marked) rethrow;
      logError(
        'IndexedDB is not available, using localStorage for $fileName ($e)',
      );
      return _initLocal(initialData, config, durability);
    }
    try {
      await indexedDb.init(initialData, config, durability);
    } catch (e) {
      await indexedDb.close();
      // Go on only if it could not be stored there (no space, for example).
      if (exists || !indexedDb.creationFailed) rethrow;
      logError(
        'Could not store $fileName in IndexedDB, using localStorage ($e)',
      );
      return _initLocal(initialData, config, durability);
    }
    await IndexedDbStorage.step('opened');
    _mark();
    // Another tab that deletes the container removes the marker; what this one
    // saves afterwards stores the container again.
    indexedDb.onSaved = _mark;
    _backend = indexedDb;
  }

  void _mark() {
    if (_isMarked(fileName)) return;
    try {
      web.window.localStorage.setItem(_markerOf(fileName), '1');
    } catch (e) {
      logError('Could not note that $fileName is in IndexedDB ($e)');
    }
  }

  Future<void> _initLocal(
    Map<String, dynamic>? initialData,
    StorageCodecConfig config,
    Durability durability,
  ) async {
    final local = LocalStorage(fileName, subject);
    await local.init(initialData, config, durability);
    _backend = local;
  }

  static Future<bool> hasContainer(String container, [String? path]) async {
    if (LocalStorage.hasContainer(container)) return true;
    if (!useIndexedDb) return false;
    try {
      return await IndexedDbStorage.hasContainer(container);
    } catch (_) {
      return _isMarked(container);
    }
  }

  /// Removes the container and every copy kept of it. Where it is open in
  /// another tab, it becomes empty except for changes not saved yet.
  static Future<void> deleteContainer(String container, [String? path]) async {
    // First: if this stops halfway, the next open must not move the old data
    // to IndexedDB again.
    LocalStorage.deleteContainer(container);
    await IndexedDbStorage.step('old data deleted');
    if (useIndexedDb) {
      try {
        await IndexedDbStorage.deleteContainer(container);
      } catch (_) {
        // Not deleted, so do not say it is.
        if (_isMarked(container)) rethrow;
      }
    }
    await IndexedDbStorage.step('container deleted');
    web.window.localStorage.removeItem(_markerOf(container));
  }

  T? read<T>(String key) => subject.value![key] as T?;
  bool containsKey(String key) => subject.value!.containsKey(key);
  T getKeys<T>() => subject.value!.keys as T;
  T getValues<T>() => subject.value!.values as T;

  /// Values are decoded when the container is opened here.
  void decodeAll() {}

  /// Not used on the web, which keeps every value decoded.
  bool keepWrittenObjects = true;

  void write(String key, dynamic value) => _backend.write(key, value);
  void writeAll(Map<String, dynamic> values) => _backend.writeAll(values);
  void remove(String key) => _backend.remove(key);
  void clear() => _backend.clear();
  void markAllDirty() => _backend.markAllDirty();
  Future<void> flush() => _backend.flush();
  void saveNow() => _backend.saveNow();
  Future<void> close() => _backend.close();
}
