import 'package:flutter/foundation.dart' show ValueListenable, VoidCallback;

/// The container's map, with listeners told about every change. [changes]
/// holds the last change: `{key: value}`, `{key: null}` after a remove, and
/// after an erase `{'': null}` followed by every key that was removed, each
/// with null. On the web, everything another tab changed arrives at once.
///
/// Until 2.5.0 this extended GetX's `Value`; it keeps the members that were
/// used from it ([value], [addListener] returning a remover, [removeListener],
/// [refresh], [update], [dispose]) and is still a [ValueListenable], so
/// `ValueListenableBuilder` works with it.
/// The [ValueStorage.changes] of an erase: `''` first (what 2.6 and earlier
/// sent), then every key that was removed.
Map<String, dynamic> erasedChanges(Iterable<String> keys) => {
  '': null,
  for (final key in keys) key: null,
};

class ValueStorage<T> implements ValueListenable<T?> {
  ValueStorage(this._value);

  T? _value;
  List<VoidCallback>? _listeners = <VoidCallback>[];

  Map<String, dynamic> changes = <String, dynamic>{};

  @override
  T? get value => _value;

  /// Notifies listeners when the new value is a different object.
  set value(T? newValue) {
    if (_value == newValue) return;
    _value = newValue;
    refresh();
  }

  void changeValue(String key, dynamic value) {
    changes = {key: value};
    refresh();
  }

  /// Several keys changed at once (an erase): one notification.
  void changeValues(Map<String, dynamic> values) {
    changes = values;
    refresh();
  }

  /// Runs [fn] on the value, then notifies listeners.
  void update(void Function(T? value) fn) {
    fn(_value);
    refresh();
  }

  /// Adds [listener] and returns a function that removes it.
  @override
  VoidCallback addListener(VoidCallback listener) {
    _debugAssertNotDisposed();
    _listeners!.add(listener);
    return () => _listeners?.remove(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _listeners?.remove(listener);
  }

  /// Calls every listener. A listener may add or remove listeners while it
  /// runs; changes apply from the next notification.
  void refresh() {
    _debugAssertNotDisposed();
    for (final listener in List<VoidCallback>.of(_listeners!)) {
      listener();
    }
  }

  void dispose() {
    _debugAssertNotDisposed();
    _listeners = null;
  }

  void _debugAssertNotDisposed() {
    assert(_listeners != null, 'A $runtimeType was used after being disposed.');
  }

  @override
  String toString() => _value.toString();
}
