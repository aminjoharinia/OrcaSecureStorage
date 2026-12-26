// The benchmark page. web/runner.js drives it through `globalThis.bench`:
// ?storage=local (the package as it is) or ?storage=idb (the prototype).
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:web/web.dart' as web;

import 'idb_storage.dart';

abstract class Box {
  Future<void> open();
  void write(String key, Object? value);
  void writeAll(Map<String, Object?> values);
  Object? read(String key);
  int get length;
  Future<void> importAll(Map<String, Object?> values);
  Future<void> flush();
  Future<void> folded() async {}
  int get snapshots => 0;
  Future<void> close();
  int get storedBytes;
}

final _key = List<int>.generate(32, (i) => i * 3);

class LocalBox extends Box {
  late OrcaSecureStorage _box;
  @override
  Future<void> open() async {
    await OrcaSecureStorage.init(container: 'bench', encryptionKey: _key);
    _box = OrcaSecureStorage(container: 'bench');
  }

  @override
  void write(String key, Object? value) => _box.write(key, value);
  @override
  void writeAll(Map<String, Object?> values) => _box.writeAll(values);
  @override
  Future<void> importAll(Map<String, Object?> values) => _box.writeAll(values);
  @override
  Object? read(String key) => _box.read(key);
  @override
  int get length => _box.getKeys<Iterable<String>>().length;
  @override
  Future<void> flush() => _box.flush();
  @override
  Future<void> close() => _box.close();
  // Characters, which is what the browser's limit counts.
  @override
  int get storedBytes => web.window.localStorage.getItem('bench')?.length ?? 0;
}

class IdbBox extends Box {
  IdbBox({required this.strict});
  final bool strict;
  late IdbStorage _box;
  @override
  Future<void> open() async =>
      _box = await IdbStorage.open('bench', encryptionKey: _key, strict: strict);
  @override
  void write(String key, Object? value) => _box.write(key, value);
  @override
  void writeAll(Map<String, Object?> values) => _box.writeAll(values);
  @override
  Future<void> importAll(Map<String, Object?> values) => _box.importAll(values);
  @override
  Future<void> folded() => _box.folded;
  @override
  int get snapshots => _box.snapshots;
  @override
  Object? read(String key) => _box.read(key);
  @override
  int get length => _box.keys.length;
  @override
  Future<void> flush() => _box.flush();
  @override
  Future<void> close() => _box.close();
  @override
  int get storedBytes => _box.storedBytes;
}

/// About 190 bytes of JSON, with values that do not repeat, as in real data.
Map<String, Object?> _record(int i, Random random) => {
      'id': i,
      'ref': random.nextInt(0x7fffffff).toRadixString(16),
      'customer': 'Customer ${random.nextInt(2000)}',
      'email': 'user${random.nextInt(100000)}@example.com',
      'amount': random.nextInt(1000000) / 100,
      'currency': const ['EUR', 'USD', 'GBP'][random.nextInt(3)],
      'paid': random.nextBool(),
      'created': 1700000000000 + random.nextInt(0x7fffffff),
      'note': 'Order ${random.nextInt(0x7fffffff)} shipped',
    };

@JS('bench')
external set _bench(JSObject value);

extension type _Bench._(JSObject _) implements JSObject {
  external factory _Bench({
    JSFunction open,
    JSFunction fill,
    JSFunction update,
    JSFunction updateMany,
    JSFunction folded,
    JSFunction put,
    JSFunction flush,
    JSFunction close,
    JSFunction info,
    JSFunction has,
  });
}

void main() {
  final query = Uri.base.queryParameters;
  final Box box =
      query['storage'] == 'idb' ? IdbBox(strict: query['strict'] == '1') : LocalBox();
  final random = Random(1);
  JSPromise<JSAny?> promise(Future<void> f) => f.then<JSAny?>((_) => null).toJS;

  _bench = _Bench(
    open: (() => promise(box.open())).toJS,
    // Built first, so that building it is not measured.
    fill: ((int n, bool split) {
      final values = {for (var i = 0; i < n; i++) 'record$i': _record(i, random)};
      return (() {
        if (split) return promise(box.importAll(values).then((_) => box.flush()));
        box.writeAll(values);
        return promise(box.flush());
      }).toJS;
    }).toJS,
    update: ((int i) {
      box.write('record$i', _record(i, random));
      return promise(box.flush());
    }).toJS,
    updateMany: ((int from, int n) {
      box.writeAll({for (var i = from; i < from + n; i++) 'record$i': _record(i, random)});
      return promise(box.flush());
    }).toJS,
    folded: (() => promise(box.folded())).toJS,
    put: ((String key) => box.write(key, 1)).toJS,
    flush: (() => promise(box.flush())).toJS,
    close: (() => promise(box.close())).toJS,
    has: ((String key) => box.read(key) != null).toJS,
    info: (() => json.encode({'length': box.length, 'bytes': box.storedBytes, 'snapshots': box.snapshots})).toJS,
  );
  runApp(const SizedBox());
}
