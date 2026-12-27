// The benchmark page. web/runner.js drives it through `globalThis.bench`:
// ?storage=local for localStorage, ?storage=idb for IndexedDB.
// ignore_for_file: implementation_imports, invalid_use_of_visible_for_testing_member
import 'dart:js_interop';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:orca_secure_storage/src/storage/html.dart' show useIndexedDb;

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
    JSFunction saveAll,
    JSFunction put,
    JSFunction flush,
    JSFunction close,
    JSFunction has,
    JSFunction length,
  });
}

void main() {
  final query = Uri.base.queryParameters;
  useIndexedDb = query['storage'] == 'idb';
  final key = List<int>.generate(32, (i) => i * 3);
  final random = Random(1);
  late OrcaSecureStorage box;
  JSPromise<JSAny?> promise(Future<void> f) => f.then<JSAny?>((_) => null).toJS;

  Future<void> open() async {
    await OrcaSecureStorage.init(container: 'bench', encryptionKey: key);
    box = OrcaSecureStorage(container: 'bench');
  }

  _bench = _Bench(
    open: (() => promise(open())).toJS,
    // Built first, so that building it is not measured.
    fill: ((int n) {
      final values = {for (var i = 0; i < n; i++) 'record$i': _record(i, random)};
      return (() {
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
    // One value changed in place, then save().
    saveAll: (() {
      (box.read('record1') as Map)['note'] = 'changed';
      box.save();
      return promise(box.flush());
    }).toJS,
    put: ((String key) {
      box.write(key, 1);
    }).toJS,
    flush: (() => promise(box.flush())).toJS,
    close: (() => promise(box.close())).toJS,
    has: ((String key) => box.hasData(key)).toJS,
    length: (() => box.getKeys<Iterable<String>>().length).toJS,
  );
  runApp(const SizedBox());
}
