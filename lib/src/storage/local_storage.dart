import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:web/web.dart' as web;
import 'package:orca_secure_storage/orca_secure_storage.dart';

import '../codec.dart';
import '../value.dart';
import '../log.dart';
import 'web_backend.dart';
import 'web_platform.dart';

/// A container as one encrypted value in localStorage: how version 2 stored
/// everything on the web, and what is used when IndexedDB is not available.
class LocalStorage implements WebBackend {
  LocalStorage(this.fileName, this.subject);
  web.Storage get localStorage => web.window.localStorage;

  final String fileName;
  StorageCodec _codec = StorageCodec(const StorageCodecConfig());

  // localStorage holds strings: current-format values are stored as this
  // prefix + base64.
  static const _prefix = 'OSS:';

  final ValueStorage<Map<String, dynamic>> subject;

  // Set by every change; a flush with nothing new to save does nothing.
  bool _dirty = false;

  // What changed since the last save. Other tabs may store the container
  // too: for these keys this tab's value wins, for all others theirs does.
  Set<String> _dirtyKeys = <String>{};
  bool _allDirty = false; // save(): any value may have changed in place
  bool _cleared = false; // erased: nothing stored before counts any more

  /// The stored text this tab last read or wrote. When localStorage holds
  /// something else, another tab has saved; comparing the two tells what it
  /// changed.
  String? _lastStored;

  /// Saves and merges, one at a time.
  final SaveQueue _work = SaveQueue();

  /// Hears about saves of other tabs. Set while the container is open.
  JSFunction? _storageListener;
  bool _mergeQueued = false;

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
  /// caller's.
  @override
  Future<void> close() async {
    web.window.removeEventListener('storage', _storageListener);
    _storageListener = null;
    _tabs.release();
    _delay?.cancel();
    _lifecycle?.dispose();
    _lifecycle = null;
  }

  @override
  void clear() {
    _dirty = true;
    _cleared = true;
    _dirtyKeys = <String>{};
    _lastStored = null;
    localStorage.removeItem(fileName);
    final removed = erasedChanges(subject.value?.keys ?? const <String>[]);
    subject
      ..value?.clear()
      ..changeValues(removed);
  }

  /// Whether the container has a value in localStorage, its own or (for the
  /// default container) the one stored under its name before the rename.
  static bool hasContainer(String container) {
    final storage = web.window.localStorage;
    return _keysOf(
      container,
      withCopies: false,
    ).any((k) => storage.getItem(k) != null);
  }

  /// Removes the container's value, the 1.x value it was converted from and
  /// the copies kept aside (`.gs`, `.rejected`), so a deleted container is
  /// not converted again from old values. Where the container is open in
  /// another tab, it becomes empty except for changes not saved yet.
  static void deleteContainer(String container) {
    final storage = web.window.localStorage;
    for (final key in _keysOf(container, withCopies: true)) {
      storage.removeItem(key);
    }
  }

  static List<String> _keysOf(String container, {required bool withCopies}) => [
    container,
    if (container == OrcaSecureStorage.defaultContainer)
      OrcaSecureStorage.legacyDefaultContainer,
    if (withCopies) ...[
      '$container.gs',
      '$container.rejected',
      '$container$_checkedSuffix',
    ],
  ];

  /// Set once the value under the default container's old name was converted,
  /// or was left alone because this container has data of its own. Without it,
  /// a container emptied later would get the old data back.
  static const _checkedSuffix = '.legacy-checked';

  bool get _legacyUnchecked => isLegacyUnchecked(fileName);

  static bool isLegacyUnchecked(String container) {
    final storage = web.window.localStorage;
    return container == OrcaSecureStorage.defaultContainer &&
        storage.getItem(OrcaSecureStorage.legacyDefaultContainer) != null &&
        storage.getItem('$container$_checkedSuffix') == null;
  }

  void _markLegacyChecked() => markLegacyChecked(fileName);

  static void markLegacyChecked(String container) {
    try {
      web.window.localStorage.setItem('$container$_checkedSuffix', '1');
    } catch (e) {
      // Storage full: not worth failing the open; the next one tries again.
      logError('Could not mark the old value of $container as checked ($e)');
    }
  }

  // ---- For the move to IndexedDB: these change nothing. ------------------

  /// Runs [job] while no tab of version 2 saves [container], once this tab
  /// sees what they saved last.
  static Future<void> whileUnchanged(
    String container,
    Future<void> Function() job,
  ) {
    final tabs = TabLock('orca_secure_storage:$container');
    return tabs.run(() async {
      await tabs.waitForLatest(
        () => _revisionOf(web.window.localStorage.getItem(container)),
      );
      await job();
    });
  }

  /// What opening [container] here would load, or null if there is nothing.
  /// Throws as opening it does when the password or key is missing.
  static Future<OldData?> readOld(String container, StorageCodec codec) async {
    final text = web.window.localStorage.getItem(container);
    final legacy = isLegacyUnchecked(container);
    if (text == null && !legacy) return null;
    var texts = <String, String?>{};
    if (text != null) {
      try {
        texts = await decodeOld(text, codec);
      } on LegacyPasswordMissing {
        throw LegacyPasswordRequiredException(container, container);
      } on EncryptedFileWithoutKey {
        throw StateError(
          'The container "$container" is encrypted. Pass its '
          'encryptionKey or password to init.',
        );
      } catch (e) {
        _throwIfRefused(container, container, text, e);
        if (!isUnreadable(e)) rethrow;
        logError('Can not read box $container ($e)');
        return OldData(text, const {}, unreadable: true);
      }
    }
    if (legacy && texts.isEmpty) {
      const legacyKey = OrcaSecureStorage.legacyDefaultContainer;
      final legacyText = web.window.localStorage.getItem(legacyKey)!;
      try {
        final old = await decodeOld(legacyText, codec);
        return OldData(text, old, fromLegacyName: true);
      } catch (e) {
        if (text == null) {
          if (e is LegacyPasswordMissing) {
            throw LegacyPasswordRequiredException(container, legacyKey);
          }
          if (e is EncryptedFileWithoutKey) {
            throw StateError(
              'The container "$container" is encrypted. Pass its '
              'encryptionKey or password to init.',
            );
          }
          _throwIfRefused(container, legacyKey, legacyText, e);
          if (!isUnreadable(e)) rethrow;
        }
        logError('Could not convert $legacyKey, left untouched ($e)');
        if (text == null) return null;
      }
    }
    return OldData(text, texts);
  }

  /// Throws if [error] says that the 1.x value [stored] under [key] was refused
  /// with these arguments (wrong password, or not encrypted). Starting empty
  /// would hide it, and delete it after a while; a later open can convert it.
  static void _throwIfRefused(
    String container,
    String key,
    String stored,
    Object error,
  ) {
    if (error is StorageRejectedException && !stored.startsWith(_prefix)) {
      throw LegacyFileRejectedException(container, key, error.message);
    }
  }

  /// The JSON text of each value in [stored], a value of version 1 or 2.
  static Future<Map<String, String?>> decodeOld(
    String stored,
    StorageCodec codec,
  ) async {
    final doc = await codec.decode(_bytesOf(stored));
    if (stored.startsWith(_prefix)) return {...splitDocument(doc.plaintext)};
    // 1.x: not integrity-checked, so parse it fully.
    final values = json.decode(doc.plaintext) as Map<String, dynamic>;
    return {
      for (final MapEntry(:key, :value) in values.entries)
        key: json.encode(value),
    };
  }

  bool _exists() => localStorage.getItem(fileName) != null || _legacyUnchecked;

  /// Up to 2.7.1 the value under the old name was not looked at: an empty
  /// container was stored next to it. Convert it now if this one is still
  /// empty. Never fails the open, which worked without the old value.
  Future<void> _recoverLegacy() async {
    if (!_legacyUnchecked) return;
    if (subject.value!.isNotEmpty) {
      _markLegacyChecked();
      return;
    }
    const legacyKey = OrcaSecureStorage.legacyDefaultContainer;
    try {
      final doc = await _codec.decode(
        _bytesOf(localStorage.getItem(legacyKey)!),
      );
      final data = json.decode(doc.plaintext) as Map<String, dynamic>;
      await _writeToStorage(data);
      subject.value = data;
      _markLegacyChecked();
    } catch (e) {
      logError('Could not convert $legacyKey, left untouched ($e)');
    }
  }

  static Uint8List _bytesOf(String stored) => stored.startsWith(_prefix)
      ? base64.decode(stored.substring(_prefix.length))
      : utf8.encode(stored); // 1.x: JSON text

  //^ Each flush rewrites the whole container, so a burst of writes awaited
  //^ one by one used to rewrite it once per write (quadratic). Waiting
  //^ [saveDelay] lets the burst finish first; the flushes queued behind this
  //^ one then find nothing dirty and return. [saveNow] cuts the wait short.
  @override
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
    await _work.add(() => _locked(_save));
  }

  /// Keeps other tabs from storing this container while [job] runs.
  Future<void> _locked(Future<void> Function() job) => _tabs.run(() async {
    await _tabs.waitForLatest(
      () => _revisionOf(localStorage.getItem(fileName)),
    );
    await job();
  });

  late final TabLock _tabs = TabLock('orca_secure_storage:$fileName');

  /// The start of a stored value: its header, which holds a random nonce (or
  /// id, when not encrypted) and so differs for every save.
  static String? _revisionOf(String? stored) =>
      stored?.substring(0, stored.length < 56 ? stored.length : 56);

  Future<void> _save() async {
    await _mergeStored(saving: true);
    final (keys, all, cleared) = (_dirtyKeys, _allDirty, _cleared);
    _dirtyKeys = <String>{};
    _dirty = _allDirty = _cleared = false;
    final _Unsaved? unsaved;
    try {
      unsaved = await _writeToStorage(subject.value ?? {});
    } catch (_) {
      _dirty = true;
      _dirtyKeys.addAll(keys);
      _allDirty |= all;
      _cleared |= cleared;
      rethrow;
    }
    if (unsaved == null) return;
    _dirty = true;
    _dirtyKeys.addAll(unsaved.keys);
    Error.throwWithStackTrace(unsaved.error, unsaved.stackTrace);
  }

  void _onStorage(web.StorageEvent event) {
    // No key: the whole localStorage was cleared.
    if (event.key == null || event.key == fileName) _mergeSoon();
  }

  /// Takes over what other tabs stored, if anything.
  void _mergeSoon() {
    if (_storageListener == null || _mergeQueued) return;
    _mergeQueued = true;
    _work.add(() {
      _mergeQueued = false;
      return _mergeStored();
    }).ignore();
  }

  /// Applies the changes another tab saved since [_lastStored] to the values
  /// in memory and tells listeners, except for keys changed here and not
  /// saved yet. A value that is gone was erased or deleted elsewhere, and
  /// counts as an empty container: the other tab may have closed before it
  /// saved one, and this tab must not store the erased data again.
  Future<void> _mergeStored({bool saving = false}) async {
    final stored = localStorage.getItem(fileName);
    if (stored == _lastStored || _cleared) return;
    final Map<String, String> base, theirs;
    try {
      final last = _lastStored;
      base = last == null ? const {} : await _textsOf(last);
      theirs = stored == null ? const {} : await _textsOf(stored);
    } catch (e) {
      // The save must not replace what may be readable the next time.
      if (saving && !isUnreadable(e)) rethrow;
      logError('Can not read what another tab stored in $fileName ($e)');
      // About to be replaced: keep it, as opening the container would.
      if (saving && stored != null) {
        try {
          localStorage.setItem('$fileName.rejected', stored);
        } catch (e) {
          logError('Could not keep a copy of it ($e)');
        }
      }
      return;
    }
    // Erased or closed meanwhile.
    if (_cleared || _storageListener == null) return;

    final data = subject.value!;
    bool changedHere(String key) {
      if (_dirtyKeys.contains(key)) return true;
      if (!_allDirty || !data.containsKey(key)) return false;
      try {
        return json.encode(data[key]) != base[key];
      } on JsonUnsupportedObjectError {
        return true;
      }
    }

    final changed = <String, dynamic>{};
    for (final key in {...base.keys, ...theirs.keys}) {
      final text = theirs[key];
      if (text == base[key] || changedHere(key)) continue;
      if (text != null) {
        data[key] = changed[key] = json.decode(text);
      } else if (data.containsKey(key)) {
        data.remove(key);
        changed[key] = null;
      }
    }
    _lastStored = stored;
    if (changed.isEmpty) return;
    try {
      subject.changeValues(changed);
    } catch (e, s) {
      // A listener's error must not stop the save this may be part of.
      Zone.current.handleUncaughtError(e, s);
    }
  }

  Future<Map<String, String>> _textsOf(String stored) async =>
      splitDocument((await _codec.decode(_bytesOf(stored))).plaintext);

  /// Stores pending changes without waiting for [saveDelay]: for an
  /// explicit `flush()`, and when the tab is hidden (it may be closing).
  @override
  void saveNow() {
    if (!_dirty && _waiting == null) return;
    _now = true;
    _delay?.cancel();
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  /// The web build re-encodes the whole container on each flush, so marking
  /// it dirty is enough.
  @override
  void markAllDirty() => _dirty = _allDirty = true;

  @override
  Future<void> init(
    Map<String, dynamic>? initialData,
    StorageCodecConfig config,
    Durability durability,
  ) async {
    // localStorage has no fsync; the browser decides when it reaches disk.
    _codec = StorageCodec(
      config,
      compressAsync: hasGzip ? gzipBytes : null,
      decompressAsync: hasGzip ? gunzipBytes : null,
    );
    try {
      _lifecycle = AppLifecycleListener(
        onHide: saveNow,
        onPause: saveNow,
        onShow: _mergeSoon,
      );
    } catch (_) {
      // No Flutter binding (plain Dart): saves still happen after the delay.
    }
    // A copy: the caller's map may be const, and must not change with ours.
    subject.value = <String, dynamic>{...?initialData};
    try {
      // Locked: a tab that creates or converts the container must not
      // replace what another tab opening it at the same time stored.
      await _locked(() async {
        if (_exists()) return _readFromStorage();
        // Refuse initial data that cannot be stored before anything is written.
        json.encode(subject.value);
        await _writeToStorage(subject.value ?? {});
      });
    } catch (_) {
      _lifecycle?.dispose();
      _lifecycle = null;
      rethrow;
    }
    final listener = _storageListener = _onStorage.toJS;
    web.window.addEventListener('storage', listener);
    _mergeSoon(); // stored between the read and now
  }

  @override
  void remove(String key) {
    _dirty = true;
    _dirtyKeys.add(key);
    subject
      ..value?.remove(key)
      ..changeValue(key, null);
  }

  @override
  void writeAll(Map<String, dynamic> values) {
    // Refuse the whole batch if any value cannot be encoded.
    for (final v in values.values) {
      json.encode(v);
    }
    // Store everything before notifying: a listener that throws must not
    // leave part of the batch out.
    _dirty = true;
    _dirtyKeys.addAll(values.keys);
    final data = subject.value!..addAll(values);
    values.forEach((key, value) {
      // Skip a key that a listener has changed since; it was notified then.
      if (identical(data[key], value)) subject.changeValue(key, value);
    });
  }

  @override
  void write(String key, dynamic value) {
    // Refuse a value that cannot be encoded before storing it; every flush
    // encodes the whole container, so one bad value would stop all saves.
    json.encode(value);
    _dirty = true;
    _dirtyKeys.add(key);
    subject
      ..value![key] = value
      ..changeValue(key, value);
  }

  /// Stores [data]. Returns the values that could not be encoded, if any.
  Future<_Unsaved?> _writeToStorage(Map<String, dynamic> data) async {
    final encoded = <String, String>{};
    // Values changed in place to something JSON cannot hold. They must not
    // stop the other keys from being saved: they stay as last stored, and
    // the caller makes the save fail at the end.
    final bad = <String>{};
    (Object, StackTrace)? badError;
    data.forEach((key, value) {
      try {
        encoded[key] = json.encode(value);
      } on JsonUnsupportedObjectError catch (e, s) {
        bad.add(key);
        badError ??= (e, s);
      }
    });
    final stored = bad.isEmpty ? null : _lastStored;
    if (stored != null) {
      final last = await _textsOf(stored);
      for (final key in bad) {
        if (last[key] case final text?) encoded[key] = text;
      }
    }
    final bytes = await _codec.encode(assembleDocument(encoded));
    // Erased while encoding: do not bring the old data back. The erase has
    // its own save.
    if (_cleared) return null;
    final text = '$_prefix${base64.encode(bytes)}';
    localStorage.setItem(fileName, text);
    _lastStored = text;
    await _tabs.publish(_revisionOf(text)!);
    if (badError case (final e, final s)?) return _Unsaved(bad, e, s);
    return null;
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
      doc = await _codec.decode(_bytesOf(dataValue));
      subject.value = json.decode(doc.plaintext) as Map<String, dynamic>;
      if (legacyKey == fileName) _lastStored = dataValue;
    } on LegacyPasswordMissing {
      // A 1.x value that only the password can read: write nothing, so a
      // later open with the password still converts it.
      throw LegacyPasswordRequiredException(fileName, legacyKey);
    } on EncryptedFileWithoutKey {
      // Starting empty would go on unencrypted.
      throw StateError(
        'The container "$fileName" is encrypted. Pass its '
        'encryptionKey or password to init.',
      );
    } catch (e) {
      _throwIfRefused(fileName, legacyKey, dataValue, e);
      if (!isUnreadable(e)) rethrow;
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
    if (legacyKey != fileName) {
      _markLegacyChecked();
    } else {
      await _recoverLegacy();
    }
  }
}

/// A container of version 1 or 2, as [LocalStorage.readOld] found it.
class OldData {
  OldData(
    this.stored,
    this.texts, {
    this.unreadable = false,
    this.fromLegacyName = false,
  });

  /// What is stored under the container's own name, if anything.
  final String? stored;
  final Map<String, String?> texts;

  /// [stored] can not be read with the key given.
  final bool unreadable;

  /// [texts] is not from [stored], but from the default container's old name.
  final bool fromLegacyName;
}

/// The keys whose values could not be encoded, and the first error.
class _Unsaved {
  _Unsaved(this.keys, this.error, this.stackTrace);
  final Set<String> keys;
  final Object error;
  final StackTrace stackTrace;
}
