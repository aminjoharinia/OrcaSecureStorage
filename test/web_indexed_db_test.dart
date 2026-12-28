@TestOn('browser')
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:orca_secure_storage/src/codec.dart';
import 'package:orca_secure_storage/src/storage/indexed_db.dart';
import 'package:web/web.dart' as web;

import 'utils/broken_gunzip.dart';

// flutter test --platform chrome test/web_indexed_db_test.dart
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final key = List<int>.generate(32, (i) => i * 5);
  final wrongKey = List<int>.filled(32, 1);
  final ls = web.window.localStorage;
  var count = 0;
  late String name;
  final opened = <IndexedDbStorage>[];

  // Each has its own database connection and channel, as a tab does.
  Future<IndexedDbStorage> open(
      {List<int>? withKey, String? password, Map<String, dynamic>? initialData}) async {
    final box = IndexedDbStorage(name, ValueStorage(<String, dynamic>{}));
    opened.add(box);
    await box.init(initialData,
        StorageCodecConfig(keyBytes: password == null ? withKey ?? key : withKey, password: password),
        Durability.fsync);
    return box;
  }

  // The storage leaves the last flush to its caller.
  Future<void> shut(IndexedDbStorage box) async {
    await box.flush();
    await box.close();
  }

  Map<String, dynamic> values(IndexedDbStorage box) => box.subject.value!;
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 100));

  Future<web.IDBDatabase> database() async {
    final request = web.window.indexedDB.open(IndexedDbStorage.databaseName);
    await settle();
    return request.result as web.IDBDatabase;
  }

  // One request against a store, as something else on the page could do.
  Future<JSAny?> direct(String store, web.IDBRequest Function(web.IDBObjectStore) use) async {
    final db = await database();
    final request = use(db.transaction(store.toJS, 'readwrite').objectStore(store));
    await settle();
    db.close();
    return request.result;
  }

  Future<List<JSAny>> rejected() async {
    final range = web.IDBKeyRange.bound([name.toJS, 0.toJS].toJS, [name.toJS, 9.toJS].toJS);
    return ((await direct('rejected', (s) => s.getAll(range))) as JSArray<JSAny>).toDart;
  }

  setUp(() async {
    name = 'idb${count++}';
    await OrcaSecureStorage.deleteContainer(name);
  });
  tearDown(() async {
    for (final box in opened) {
      await box.close();
    }
    opened.clear();
  });

  group('log and snapshots', () {
    test('changes are appended to the log', () async {
      final box = await open();
      box.write('a', 1);
      await box.flush();
      box.remove('a');
      await box.flush();
      expect(box.snapshots, 1, reason: 'only the first, empty one');
      expect(box.logRecords, 2);
    });

    test('a long log is folded; only pieces that changed are written again', () async {
      var box = await open();
      final text = 'x' * 1000;
      box.writeAll({for (var i = 0; i < 2000; i++) 'k$i': '$i$text'});
      await box.flush();
      expect(box.logRecords, 0, reason: 'a large change is stored as a snapshot');
      Future<List<Uint8List>> pieces() async => [
            for (final p in ((await direct('snapshots', (s) => s.get(name.toJS)))
                    as JSArray<JSUint8Array>)
                .toDart)
              p.toDart
          ];
      final before = await pieces();
      expect(before.length, greaterThan(5));
      for (var i = 0; i < 100; i++) {
        box.write('k$i', 'changed$i$text');
        await box.flush();
      }
      box.write('new', 1);
      await box.flush();
      await box.folded;
      final after = await pieces();
      expect(box.snapshots, greaterThan(2));
      final same = {for (final p in before) hexEncode(p)};
      expect(after.where((p) => same.contains(hexEncode(p))).length,
          greaterThanOrEqualTo(before.length - 4));
      await shut(box);
      box = await open();
      expect(values(box).length, 2001);
      expect(values(box)['k99'], 'changed99$text');
      expect(values(box)['k1999'], '1999$text');
      expect(values(box).keys.last, 'new');
    });

    test('a fold does not store what was not saved, nor stop at it', () async {
      var box = await open();
      final map = <String, dynamic>{'n': 1};
      box.write('map', map);
      await box.flush();
      map['n'] = Object();
      for (var i = 0; i < 100; i++) {
        box.write('k$i', '$i' * 1000);
        await box.flush();
      }
      await box.folded;
      expect(box.snapshots, greaterThan(1));
      await shut(box);
      box = await open();
      expect(values(box)['map'], {'n': 1});
    });

    test('an erase leaves none of the old data stored', () async {
      var box = await open();
      box.writeAll({for (var i = 0; i < 100; i++) 'k$i': i});
      await box.flush();
      box
        ..clear()
        ..write('after', 1);
      await box.flush();
      expect(box.logRecords, 0);
      expect(box.storedBytes, lessThan(300));
      await shut(box);
      box = await open();
      expect(values(box), {'after': 1});
    });

    test('an erase during a fold is not undone by it', () async {
      var box = await open();
      box.writeAll({for (var i = 0; i < 20000; i++) 'k$i': 'value $i'});
      await box.flush();
      for (var i = 0; i < 150; i++) {
        box.write('big$i', '$i' * 1000);
        await box.flush();
      }
      box.clear();
      await box.flush();
      await box.folded;
      await shut(box);
      box = await open();
      expect(values(box), isEmpty);
    });

    test('save() stores only what differs', () async {
      var box = await open();
      final map = <String, dynamic>{'n': 1};
      box.writeAll({'map': map, for (var i = 0; i < 1000; i++) 'k$i': 'x' * 100});
      await box.flush();
      final before = box.storedBytes;
      box.markAllDirty();
      await box.flush();
      expect(box.logRecords, 0, reason: 'nothing differs');
      map['n'] = 2;
      box.markAllDirty();
      await box.flush();
      expect(box.logRecords, 1);
      expect(box.storedBytes - before, lessThan(100));
      await shut(box);
      box = await open();
      expect(values(box)['map'], {'n': 2});
    });
  });

  group('two tabs', () {
    test('changes arrive, with listeners', () async {
      final a = await open(), b = await open();
      a.writeAll({'x': 1, 'y': 1, 'null': 1});
      await a.flush();
      await settle();
      Map<String, dynamic>? heard;
      b.subject.addListener(() => heard = b.subject.changes);
      a
        ..write('x', 2)
        ..write('null', null)
        ..remove('y');
      await a.flush();
      await settle();
      expect(values(b), {'x': 2, 'null': null});
      expect(heard, {'x': 2, 'null': null, 'y': null});
    });

    test('writing at once keeps every change, across folds', () async {
      final a = await open(), b = await open();
      final text = 'x' * 500;
      Future<void> run(IndexedDbStorage box, String prefix) async {
        for (var i = 0; i < 200; i++) {
          box.write('$prefix$i', text);
          await box.flush();
        }
      }

      await Future.wait([run(a, 'a'), run(b, 'b')]);
      await settle();
      expect(a.conflicts + b.conflicts, greaterThan(0));
      expect(a.snapshots + b.snapshots, greaterThan(2));
      expect(values(a).length, 400);
      expect(values(b).length, 400);
      expect(values(await open()).length, 400);
    });

    test('creating the container at once loses nothing', () async {
      Future<void> tab(int i) async {
        final box = await open(initialData: {'initial$i': 1});
        box.write('tab$i', 1);
        await box.flush();
      }

      await Future.wait([for (var i = 0; i < 6; i++) tab(i)]);
      final stored = values(await open()).keys.toSet();
      expect(stored, containsAll([for (var i = 0; i < 6; i++) 'tab$i']));
      expect(stored.where((k) => k.startsWith('initial')).length, 1);
    });

    test('save() keeps changes made in place here and those of the other tab', () async {
      final a = await open();
      a.writeAll({'mine': {'n': 1}, 'theirs': 1, 'both': {'n': 1}});
      await a.flush();
      final b = await open();
      (values(b)['mine'] as Map)['n'] = 2;
      (values(b)['both'] as Map)['n'] = 'b';
      a
        ..write('theirs', 2)
        ..write('both', 'a');
      // Before b has heard of it.
      final saving = a.flush();
      b.markAllDirty();
      await Future.wait([saving, b.flush()]);
      await settle();
      final stored = values(await open());
      expect(stored['mine'], {'n': 2});
      expect(stored['theirs'], 2);
      expect(values(a), values(b));
      expect(stored, values(a));
    });

    // Each makes the other tab replace the snapshot, so that the state this
    // tab last saw is no longer stored.
    final replacing = <String, Future<void> Function(IndexedDbStorage)>{
      'a large batch': (box) async {
        box.writeAll({'theirs': 2, 'large': 'x' * 200000});
        await box.flush();
      },
      'a fold': (box) async {
        box.write('theirs', 2);
        for (var i = 0; box.snapshots < 2; i++) {
          box.write('more$i', 'x' * 20000);
          await box.flush();
          await box.folded;
        }
      },
    };
    for (final MapEntry(key: how, value: replace) in replacing.entries) {
      for (final heardFirst in [false, true]) {
        test('save() keeps changes made in place after $how in the other tab'
            '${heardFirst ? ', heard of before the save' : ''}', () async {
          final a = await open();
          a.writeAll({'mine': {'n': 1}, 'theirs': 1, 'gone': 1});
          await a.flush();
          final b = await open();
          (values(b)['mine'] as Map)['n'] = 2;
          a.remove('gone');
          final snapshots = a.snapshots;
          await replace(a);
          expect(a.snapshots, greaterThan(snapshots));
          if (heardFirst) await settle();
          b.markAllDirty();
          await b.flush();
          await settle();
          final stored = values(await open());
          expect(stored['mine'], {'n': 2});
          expect(stored['theirs'], 2);
          expect(stored.containsKey('gone'), isFalse);
          expect(values(b), stored);
          expect(values(a), stored);
        });
      }
    }

    test('save() after many saves and folds here stores only what differs', () async {
      final a = await open(), b = await open();
      final map = {'n': 1};
      a.write('map', map);
      for (var i = 0; i < 40; i++) {
        a.write('a$i', 'x' * 5000);
        // Not awaited: folds overlap with saves of both tabs.
        final saving = a.flush();
        b.write('b$i', 'x' * 5000);
        await Future.wait([saving, b.flush()]);
      }
      await settle();
      expect(a.snapshots + b.snapshots, greaterThan(2));
      // A fold that ends meanwhile would change the number of records.
      await Future.wait([a.folded, b.folded]);
      final before = (await open()).logRecords;
      map['n'] = 2;
      a.markAllDirty();
      await a.flush();
      expect((await open()).logRecords - before, 1);
      await settle();
      expect(values(b)['map'], {'n': 2});
      expect(values(b).length, 81);
      expect(values(await open()), values(a));
    });

    test('an erase empties the other; keys not saved there stay', () async {
      final a = await open(), b = await open();
      a.writeAll({'x': 1, 'y': 1});
      await a.flush();
      await settle();
      a.clear();
      await a.flush();
      b.write('mine', 1);
      await b.flush();
      await settle();
      expect(values(b), {'mine': 1});
      expect(values(a), {'mine': 1});
    });

    test('a container deleted by another tab becomes empty at once', () async {
      final box = await open();
      box.writeAll({'a': 1, 'b': 2});
      await box.flush();
      final heard = <String, dynamic>{};
      box.subject.addListener(() => heard.addAll(box.subject.changes));
      await IndexedDbStorage.deleteContainer(name);
      await settle();
      expect(values(box), isEmpty);
      expect(heard, {'a': null, 'b': null});
      await box.flush();
      expect(await IndexedDbStorage.hasContainer(name), isFalse);
      box.write('c', 3);
      await box.flush();
      expect(values(await open()), {'c': 3});
    });

    test('a container deleted by another tab: only unsaved changes are stored', () async {
      final box = await open();
      box.writeAll({'a': 1, 'b': 2});
      await box.flush();
      box.write('c', 3);
      await IndexedDbStorage.deleteContainer(name);
      await box.flush();
      expect(values(box), {'c': 3});
      expect(values(await open()), {'c': 3});
    });

    test('save() does not bring back a container deleted by another tab', () async {
      final box = await open();
      box.writeAll({'a': 1, 'b': 2});
      await box.flush();
      final deleted = IndexedDbStorage.deleteContainer(name);
      box.markAllDirty();
      await deleted;
      await box.flush();
      expect(values(box), isEmpty);
      expect(await IndexedDbStorage.hasContainer(name), isFalse);
    });

    test('a different key in another tab: saving throws, nothing is replaced', () async {
      final a = await open();
      a.write('a', 1);
      await shut(a);
      final b = await open(password: 'pw', withKey: key);
      await IndexedDbStorage.deleteContainer(name);
      final c = await open(withKey: wrongKey);
      c.write('c', 1);
      await c.flush();
      b.write('b', 1);
      await expectLater(b.flush(), throwsA(anything));
      expect(values(await open(withKey: wrongKey)), {'c': 1});
      b.clear(); // so that closing has nothing to save
    });
  });

  // Every key is written by one tab only, so what must be stored in the end is
  // known, whatever the order of the saves. After erases only that all tabs
  // and the stored data are the same.
  for (final erases in [false, true]) {
    test('three tabs, random changes${erases ? ' and erases' : ''}', () async {
      for (var seed = 0; seed < 12; seed++) {
        name = 'random$erases$seed';
        await IndexedDbStorage.deleteContainer(name);
        final random = Random(seed);
        String noise(int bytes) =>
            base64.encode(List.generate(bytes, (_) => random.nextInt(256)));
        final tabs = [await open(), await open(), await open()];
        final expected = <String, dynamic>{};
        final saves = <Future<void>>[];
        for (var i = 1; i <= 60; i++) {
          final t = random.nextInt(tabs.length);
          final box = tabs[t];
          final key = 'tab$t-${random.nextInt(5)}';
          switch (random.nextInt(erases ? 11 : 10)) {
            case 0 || 1 || 2 || 3:
              // Now and then large enough for a new snapshot.
              final text = noise(random.nextInt(4) == 0 ? 70000 : random.nextInt(300));
              box.write(key, [i, text]);
              expected[key] = [i, text];
            case 4:
              box.remove(key);
              expected.remove(key);
            case 5 || 6:
              if (values(box)[key] case final List<dynamic> value) {
                value[0] = -i;
                expected[key] = [-i, value[1]];
                box.markAllDirty();
              }
              saves.add(box.flush());
            case 7:
              saves.add(box.flush());
            case 8:
              await box.flush();
            case 9 when random.nextInt(3) == 0:
              await shut(box);
              tabs[t] = await open();
            case 9:
              await Future<void>.delayed(Duration(milliseconds: random.nextInt(8)));
            case 10:
              box.clear();
              saves.add(box.flush());
          }
        }
        await Future.wait(saves);
        for (final box in tabs) {
          await box.flush();
        }
        await settle();
        final stored = values(await open());
        if (!erases) expect(stored, expected, reason: 'stored, seed $seed');
        for (final box in tabs) {
          expect(values(box), stored, reason: 'tab ${tabs.indexOf(box)}, seed $seed');
        }
        for (final box in opened) {
          await box.close();
        }
        opened.clear();
        await IndexedDbStorage.deleteContainer(name);
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  group('unreadable data', () {
    test('is set aside once, up to five copies, the first one kept', () async {
      var box = await open();
      box.write('precious', 1);
      await shut(box);
      for (var i = 0; i < 7; i++) {
        box = await open(withKey: List.filled(32, 50 + i));
        expect(values(box), isEmpty);
        await shut(box);
      }
      final copies = await rejected();
      expect(copies.length, 5);
      // Put the first copy back: it still opens with its own key.
      final first = copies.first as JSObject;
      await direct('heads', (s) => s.put(first['head'], name.toJS));
      await direct('snapshots', (s) => s.put(first['snapshot'], name.toJS));
      final records = (first['records'] as JSArray<JSAny>).toDart;
      for (var i = 0; i < records.length; i++) {
        await direct('log', (s) => s.put(records[i], [name.toJS, (i + 1).toJS].toJS));
      }
      expect(values(await open()), {'precious': 1});
    });

    // Safari, when the page is closed or reloaded while it opens.
    test('data that only cannot be read now is not: init throws, all is kept', () async {
      final data = {for (var i = 0; i < 5000; i++) 'key$i': 'value number $i'};
      await shut(await open(initialData: data));
      await whileGunzipFails(() => expectLater(open(), throwsA(anything)));
      expect(await rejected(), isEmpty);
      expect(values(await open()), data);
    });

    test('copies are deleted after 30 days', () async {
      var box = await open();
      await shut(box);
      box = await open(withKey: wrongKey);
      await shut(box);
      final copy = (await rejected()).single as JSObject;
      copy['at'] = DateTime.now()
          .subtract(const Duration(days: 31))
          .millisecondsSinceEpoch
          .toJS;
      await direct('rejected', (s) => s.put(copy, [name.toJS, 1.toJS].toJS));
      await open(withKey: wrongKey);
      await settle();
      expect(await rejected(), isEmpty);
    });

    test('a damaged log record: those before it are used', () async {
      var box = await open();
      for (var i = 1; i <= 4; i++) {
        box.write('k$i', i);
        await box.flush();
      }
      await shut(box);
      await direct('log', (s) => s.put(Uint8List(60).toJS, [name.toJS, 3.toJS].toJS));
      box = await open();
      expect(values(box), {'k1': 1, 'k2': 2});
      expect((await rejected()).length, 1);
      box.write('k5', 5);
      await shut(box);
      expect(values(await open()), {'k1': 1, 'k2': 2, 'k5': 5});
    });

    test('a missing log record is noticed', () async {
      var box = await open();
      for (var i = 1; i <= 3; i++) {
        box.write('k$i', i);
        await box.flush();
      }
      await shut(box);
      await direct('log', (s) => s.delete([name.toJS, 3.toJS].toJS));
      box = await open();
      expect(values(box), {'k1': 1, 'k2': 2});
      expect((await rejected()).length, 1);
    });

    test('a piece of an older snapshot is not accepted', () async {
      final box = await open();
      Future<void> store(String text) async {
        box.writeAll({for (var i = 0; i < 700; i++) 'k$i': '$i$text'});
        await box.flush();
      }

      Future<List<JSUint8Array>> pieces() async =>
          (await direct('snapshots', (s) => s.get(name.toJS)) as JSArray<JSUint8Array>).toDart;
      await store('x' * 1000);
      final old = await pieces();
      await store('y' * 1000);
      await shut(box);
      final mixed = [...await pieces()]..[1] = old[1];
      await direct('snapshots', (s) => s.put(mixed.toJS, name.toJS));
      expect(values(await open()), isEmpty);
      expect((await rejected()).length, 1);
    });
  });

  group('when IndexedDB fails', () {
    final object = globalContext['Object'] as JSObject;
    final original = object.callMethod<JSObject>(
        'getOwnPropertyDescriptor'.toJS, web.window, 'indexedDB'.toJS);
    void define(JSObject descriptor) =>
        object.callMethod('defineProperty'.toJS, web.window, 'indexedDB'.toJS, descriptor);
    void setFactory(JSAny? value) => define(JSObject()
      ..['configurable'] = true.toJS
      ..['value'] = value);
    void restoreFactory() => define(original);

    Future<OrcaSecureStorage> openBox() async {
      await OrcaSecureStorage.init(container: name, encryptionKey: key);
      return OrcaSecureStorage(container: name);
    }

    tearDown(restoreFactory);

    test('a new container is in localStorage until IndexedDB works', () async {
      setFactory(null);
      var box = await openBox();
      await box.write('a', 1);
      await box.close();
      expect(ls.getItem(name), isNotNull);
      expect(ls.getItem('$name.idb'), isNull);
      box = await openBox();
      expect(box.read('a'), 1);
      await box.close();
      restoreFactory();
      box = await openBox();
      expect(box.read('a'), 1);
      await box.close();
      expect(ls.getItem('$name.idb'), isNotNull);
    });

    test('a container in IndexedDB: init throws, and works again later', () async {
      var box = await openBox();
      await box.write('a', 1);
      await box.close();
      setFactory(null);
      await expectLater(openBox(), throwsStateError);
      expect(ls.getItem(name), isNull);
      expect(await OrcaSecureStorage.hasContainer(name), isTrue);
      await expectLater(OrcaSecureStorage.deleteContainer(name), throwsStateError);
      restoreFactory();
      box = await openBox();
      expect(box.read('a'), 1);
      await box.close();
    });

    // Every put fails, as when the browser has no space left.
    void failPuts(bool fail) {
      final prototype = (globalContext['IDBObjectStore'] as JSObject)['prototype'] as JSObject;
      if (fail) {
        prototype['savedPut'] = prototype['put'];
        prototype['put'] = (globalContext['Function'] as JSFunction).callAsConstructor(
            "throw new DOMException('no space', 'QuotaExceededError')".toJS);
      } else {
        prototype['put'] = prototype['savedPut'];
      }
    }

    test('no space for a new container: localStorage is used', () async {
      failPuts(true);
      final OrcaSecureStorage box;
      try {
        box = await openBox();
      } finally {
        failPuts(false);
      }
      await box.write('a', 1);
      await box.close();
      expect(ls.getItem(name), isNotNull);
      expect(ls.getItem('$name.idb'), isNull);
    });

    test('a failed save: flush throws, the next one stores it', () async {
      var box = await openBox();
      failPuts(true);
      try {
        await box.write('a', 1);
        await expectLater(box.flush(), throwsStateError);
      } finally {
        failPuts(false);
      }
      expect(box.read('a'), 1);
      await box.flush();
      await box.close();
      box = await openBox();
      expect(box.read('a'), 1);
      await box.close();
    });

    test('a connection the browser closed is opened again', () async {
      final box = await open();
      box.write('a', 1);
      await box.flush();
      // Clears everything, which closes the open connections first.
      final request = web.window.indexedDB.deleteDatabase(IndexedDbStorage.databaseName);
      await settle();
      expect(request.readyState, 'done');
      box.write('b', 2);
      await box.flush();
      // As in 2.8.0 with localStorage.clear(): what was deleted stays deleted.
      expect(values(box), {'b': 2});
      expect(values(await open()), {'b': 2});
    });
  });

  test('durability is passed on', () async {
    final used = <String>[];
    final prototype = (globalContext['IDBDatabase'] as JSObject)['prototype'] as JSObject;
    final original = prototype['transaction'] as JSFunction;
    globalContext['noteDurability'] = ((String d) => used.add(d)).toJS;
    globalContext['originalTransaction'] = original;
    prototype['transaction'] = (globalContext['Function'] as JSFunction).callAsConstructor(
        'a'.toJS, 'b'.toJS, 'c'.toJS,
        'const t = originalTransaction.call(this, a, b, c);'
            'if (b === "readwrite") noteDurability(t.durability); return t;'.toJS);
    try {
      for (final durability in Durability.values) {
        await OrcaSecureStorage.init(container: name, durability: durability);
        used.clear();
        final box = OrcaSecureStorage(container: name);
        await box.write('a', 1);
        await box.close();
        expect(used, everyElement(durability == Durability.fsync ? 'strict' : 'relaxed'));
        expect(used, isNotEmpty);
      }
    } finally {
      prototype['transaction'] = original;
    }
  });
}
