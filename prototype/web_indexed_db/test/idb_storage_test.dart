@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;
import 'package:web_indexed_db_prototype/idb_storage.dart';

// flutter test --platform chrome
void main() {
  final key = List<int>.generate(32, (i) => i * 5);
  var count = 0;
  late String name;
  final opened = <IdbStorage>[];

  // Each has its own database connection and channel, as a tab does.
  Future<IdbStorage> open({List<int>? withKey}) async {
    final box = await IdbStorage.open(name, encryptionKey: withKey ?? key);
    opened.add(box);
    return box;
  }

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 100));

  Future<web.IDBDatabase> database() async {
    final request = web.window.indexedDB.open(IdbStorage.databaseName);
    await settle();
    return request.result as web.IDBDatabase;
  }

  setUp(() => name = 'box${count++}');
  tearDown(() async {
    for (final box in opened) {
      await box.close();
    }
    opened.clear();
  });

  test('changes are appended to the log and read back', () async {
    var box = await open();
    box.write('a', {'x': 'سلام'});
    await box.flush();
    box.writeAll({'b': 1, 'c': null});
    box.remove('a');
    await box.flush();
    expect(box.snapshots, 1, reason: 'only the first, empty snapshot');
    expect(box.logRecords, 2);
    await box.close();
    box = await open();
    expect(box.keys, ['b', 'c']);
    expect(box.read('b'), 1);
  });

  test('a long log is folded into a snapshot', () async {
    var box = await open();
    final text = 'x' * 1000;
    for (var i = 0; i < 100; i++) {
      box.write('k$i', '$i$text');
      await box.flush();
    }
    await box.folded;
    expect(box.snapshots, 2);
    expect(box.logRecords, lessThan(100));
    await box.close();
    box = await open();
    expect(box.keys.length, 100);
    expect(box.read('k99'), '99$text');
  });

  test('an erase leaves none of the old data stored', () async {
    var box = await open();
    box.writeAll({for (var i = 0; i < 100; i++) 'k$i': i});
    await box.flush();
    box.erase();
    box.write('after', 1);
    await box.flush();
    expect(box.logRecords, 0);
    expect(box.storedBytes, lessThan(200));
    await box.close();
    box = await open();
    expect(box.keys, ['after']);
  });

  test('two tabs: changes arrive, with listeners', () async {
    final a = await open(), b = await open();
    a.writeAll({'x': 1, 'y': 1});
    await a.flush();
    await settle();
    Map<String, dynamic>? heard;
    b.subject.addListener(() => heard = b.subject.changes);
    a.write('x', 2);
    a.remove('y');
    await a.flush();
    await settle();
    expect(b.keys, ['x']);
    expect(heard, {'x': 2, 'y': null});
  });

  test('two tabs writing at once keep every change, across folds', () async {
    final a = await open(), b = await open();
    final text = 'x' * 500;
    Future<void> run(IdbStorage box, String prefix) async {
      for (var i = 0; i < 200; i++) {
        box.write('$prefix$i', text);
        await box.flush();
      }
    }

    await Future.wait([run(a, 'a'), run(b, 'b')]);
    await settle();
    expect(a.conflicts + b.conflicts, greaterThan(0));
    expect(a.snapshots + b.snapshots, greaterThan(2));
    expect(a.keys.length, 400);
    expect(b.keys.length, 400);
    expect((await open()).keys.length, 400);
  });

  test('two tabs creating the container at once share it', () async {
    final boxes = await Future.wait([open(), open()]);
    boxes[0].write('a', 1);
    boxes[1].write('b', 1);
    await Future.wait([for (final box in boxes) box.flush()]);
    expect((await open()).keys.toSet(), {'a', 'b'});
  });

  test('an erase in one tab empties the other; unsaved keys there stay', () async {
    final a = await open(), b = await open();
    a.writeAll({'x': 1, 'y': 1});
    await a.flush();
    await settle();
    b.write('mine', 1);
    a.erase();
    await Future.wait([a.flush(), b.flush()]);
    await settle();
    expect(b.read('x'), isNull);
    expect(b.keys, a.keys);
  });

  test('a large container is stored in pieces; changes during a fold are kept', () async {
    var box = await open();
    final text = 'x' * 1000;
    await box.importAll({for (var i = 0; i < 2000; i++) 'k$i': '$i$text'});
    await box.flush();
    expect(box.logRecords, 0, reason: 'stored as a snapshot, not in the log');
    // Until a fold starts, then go on while it runs.
    final before = box.snapshots;
    for (var i = 0; i < 120; i++) {
      box.write('k$i', 'changed$i$text');
      if (i.isEven) box.remove('k${1000 + i}');
      await box.flush();
    }
    await box.folded;
    expect(box.snapshots, greaterThan(before));
    await box.close();
    box = await open();
    expect(box.keys.length, 2000 - 60);
    expect(box.read('k119'), 'changed119$text');
    expect(box.read('k1118'), isNull);
    expect(box.read('k1999'), '1999$text');
  });

  test('importAll refuses a bad value and changes nothing', () async {
    final box = await open();
    await expectLater(box.importAll({'ok': 1, 'bad': Object()}), throwsA(anything));
    expect(box.keys, isEmpty);
  });

  test('an erase during a fold is not undone by it', () async {
    var box = await open();
    await box.importAll({for (var i = 0; i < 20000; i++) 'k$i': 'value $i'});
    await box.flush();
    for (var i = 0; i < 200; i++) {
      box.write('big$i', '$i' * 1000);
    }
    await box.flush();
    box.erase();
    await box.flush();
    await box.folded;
    await box.close();
    box = await open();
    expect(box.keys, isEmpty);
  });

  test('a piece of an older snapshot is refused', () async {
    final box = await open();
    Future<void> store(String text) async {
      box.erase();
      await box.importAll({for (var i = 0; i < 700; i++) 'k$i': '$i$text'});
      await box.flush();
    }

    await store('x' * 1000);
    final db = await database();
    web.IDBObjectStore snapshots() =>
        db.transaction('snapshots'.toJS, 'readwrite').objectStore('snapshots');
    var request = snapshots().get(name.toJS);
    await settle();
    final old = (request.result as JSArray<JSUint8Array>).toDart;
    expect(old.length, greaterThan(2));
    await store('y' * 1000);
    await box.close();
    request = snapshots().get(name.toJS);
    await settle();
    final mixed = [...(request.result as JSArray<JSUint8Array>).toDart]..[1] = old[1];
    snapshots().put(mixed.toJS, name.toJS);
    await settle();
    db.close();
    await expectLater(IdbStorage.open(name, encryptionKey: key), throwsStateError);
  });

  test('works with a password', () async {
    var box = await IdbStorage.open(name, password: 'pw');
    box.write('a', 1);
    await box.close();
    box = await IdbStorage.open(name, password: 'pw');
    expect(box.read('a'), 1);
    await box.close();
  });

  test('a wrong key does not open or change the container', () async {
    var box = await open();
    box.write('a', 1);
    await box.close();
    await expectLater(
        IdbStorage.open(name, encryptionKey: List.filled(32, 1)), throwsException);
    box = await open();
    expect(box.read('a'), 1);
  });

  test('a changed log record is refused', () async {
    final box = await open();
    box.write('a', 1);
    await box.close();
    final db = await database();
    final store = db.transaction('log'.toJS, 'readwrite').objectStore('log');
    store.put(Uint8List(60).toJS, [name.toJS, 1.toJS].toJS);
    await settle();
    db.close();
    await expectLater(IdbStorage.open(name, encryptionKey: key), throwsStateError);
  });
}
