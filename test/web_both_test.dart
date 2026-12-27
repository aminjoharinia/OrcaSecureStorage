@TestOn('browser')
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:orca_secure_storage/src/storage/html.dart' show useIndexedDb;
import 'package:web/web.dart' as web;

/// What an app sees must not depend on where the web build stores it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(() => useIndexedDb = true);

  for (final indexedDb in [true, false]) {
    group(indexedDb ? 'IndexedDB' : 'localStorage', () {
      var count = 0;
      late String name;
      final key = List<int>.generate(32, (i) => 100 + i);
      final opened = <OrcaSecureStorage>[];

      setUp(() async {
        useIndexedDb = indexedDb;
        name = 'both_${indexedDb}_${count++}';
        await OrcaSecureStorage.deleteContainer(name);
      });
      tearDown(() async {
        for (final box in opened) {
          await box.close();
        }
        opened.clear();
        await OrcaSecureStorage.deleteContainer(name);
      });

      Future<OrcaSecureStorage> open(
          {String? password, List<int>? encryptionKey, bool migrateUnencrypted = false}) async {
        await OrcaSecureStorage.init(
            container: name,
            password: password,
            encryptionKey: encryptionKey,
            migrateUnencrypted: migrateUnencrypted);
        final box = OrcaSecureStorage(container: name);
        opened.add(box);
        return box;
      }

      test('is stored where it should be', () async {
        final box = await open(password: 'pw');
        await box.write('a', 1);
        await box.flush();
        expect(web.window.localStorage.getItem(name) == null, indexedDb);
      });

      test('values read back after reopening, in order', () async {
        var box = await open(encryptionKey: key);
        await box.writeAll({'z': 1, 'text': 'سلام "quoted" \\ \n', 'map': {'x': [1, 2.5, null, true]}});
        await box.write('a', null);
        await box.write('gone', 1);
        await box.remove('gone');
        await box.close();
        box = await open(encryptionKey: key);
        expect(box.getKeys<Iterable<String>>().toList(), ['z', 'text', 'map', 'a']);
        expect(box.read('text'), 'سلام "quoted" \\ \n');
        expect(box.read('map'), {'x': [1, 2.5, null, true]});
        expect(box.containsKey('a'), isTrue);
        expect(box.listenable.value!.length, 4);
      });

      test('without encryption', () async {
        var box = await open();
        await box.write('a', 1);
        await box.close();
        box = await open();
        expect(box.read('a'), 1);
      });

      test('a batch with a bad value is refused', () async {
        final box = await open();
        expect(() => box.writeAll({'ok': 1, 'bad': Object()}),
            throwsA(isA<JsonUnsupportedObjectError>()));
        expect(box.read('ok'), isNull);
      });

      test('save() stores values changed in place, also after reopening', () async {
        var box = await open(encryptionKey: key);
        final map = <String, dynamic>{'n': 1};
        await box.writeAll({'map': map, 'other': 1});
        await box.flush();
        map['n'] = 2;
        await box.save();
        await box.close();
        box = await open(encryptionKey: key);
        expect(box.read('map'), {'n': 2});
        (box.read('map') as Map)['n'] = 3;
        await box.save();
        await box.flush();
        await box.close();
        box = await open(encryptionKey: key);
        expect(box.read('map'), {'n': 3});
        expect(box.read('other'), 1);
      });

      test('save() stores a value changed in place right after it was written', () async {
        var box = await open(encryptionKey: key);
        final one = [1], all = [1], twice = [1];
        box.write('one', one);
        box.writeAll({'all': all, 'twice': twice});
        one.add(2);
        all.add(2);
        twice.add(2);
        final saving = box.save();
        // The last write counts, not what an earlier save() found.
        box.write('twice', [3]);
        await saving;
        await box.flush();
        await box.close();
        box = await open(encryptionKey: key);
        expect(box.read('one'), [1, 2]);
        expect(box.read('all'), [1, 2]);
        expect(box.read('twice'), [3]);
      });

      test('save() with a value JSON cannot hold: the rest is saved, flush throws', () async {
        var box = await open(password: 'pw');
        final map = <String, dynamic>{'n': 1};
        final list = <dynamic>[1];
        await box.writeAll({'map': map, 'list': list});
        await box.flush();
        map['bad'] = Object();
        list.add(2);
        await box.save();
        await expectLater(box.flush(), throwsA(isA<JsonUnsupportedObjectError>()));
        await box.write('other', 5);
        await expectLater(box.flush(), throwsA(isA<JsonUnsupportedObjectError>()));
        map
          ..remove('bad')
          ..['n'] = 2;
        await box.flush();
        await box.close();
        box = await open(password: 'pw');
        expect([box.read('map'), box.read('list'), box.read('other')], [{'n': 2}, [1, 2], 5]);
      });

      test('erase tells listeners, and what they write is saved', () async {
        var box = await open();
        await box.write('a', 1);
        final heard = <Object?>[];
        final stop = box.listenKey('a', (v) {
          heard.add(v);
          box.write('from listener', 1);
        });
        await box.erase();
        stop();
        expect(heard, [null]);
        await box.close();
        box = await open();
        expect(box.getKeys<Iterable<String>>().toList(), ['from listener']);
      });

      test('a listener that throws does not stop the save or the batch', () async {
        var box = await open();
        final stop = box.listen(() => throw StateError('listener'));
        expect(() => box.writeAll({'a': 1, 'b': 2}), throwsStateError);
        stop();
        await box.close();
        box = await open();
        expect([box.read('a'), box.read('b')], [1, 2]);
      });

      test('a write before init finished throws', () async {
        final opening = open(password: 'pw');
        final box = OrcaSecureStorage(container: name);
        expect(() => box.write('a', 1), throwsStateError);
        await opening;
        await box.write('a', 1);
      });

      test('initialData: copied, only for a new container, refused if bad', () async {
        final bad = OrcaSecureStorage(container: name, initialData: {'a': Object()});
        await expectLater(bad.initStorage, throwsA(isA<JsonUnsupportedObjectError>()));
        expect(await OrcaSecureStorage.hasContainer(name), isFalse);

        var box = OrcaSecureStorage(container: name, initialData: const {'a': 1});
        await box.initStorage;
        await box.write('b', 2);
        await box.close();
        box = OrcaSecureStorage(container: name, initialData: const {'a': 9, 'c': 9});
        opened.add(box);
        await box.initStorage;
        expect([box.read('a'), box.read('b'), box.read('c')], [1, 2, null]);
      });

      test('hasContainer and deleteContainer', () async {
        expect(await OrcaSecureStorage.hasContainer(name), isFalse);
        final box = await open(password: 'pw');
        await box.write('a', 1);
        expect(await OrcaSecureStorage.hasContainer(name), isTrue);
        await OrcaSecureStorage.deleteContainer(name);
        expect(await OrcaSecureStorage.hasContainer(name), isFalse);
        expect((await open(password: 'other')).read('a'), isNull);
      });

      test('init while the container is closing waits, then opens it again', () async {
        final old = await open(encryptionKey: key);
        old.write('a', 1);
        final closing = old.close();
        final box = await open(encryptionKey: key);
        await closing;
        expect(box, isNot(same(old)));
        expect(box.read('a'), 1);
        await box.write('b', 2);
        await box.close();
        expect((await open(encryptionKey: key)).listenable.value, {'a': 1, 'b': 2});
      });

      test('encrypted and opened without its key: refused, data kept', () async {
        var box = await open(password: 'pw');
        await box.write('a', 1);
        await box.close();
        await expectLater(open(), throwsStateError);
        box = await open(password: 'pw');
        expect(box.read('a'), 1);
      });

      test('a wrong key starts empty', () async {
        var box = await open(encryptionKey: key);
        await box.write('a', 1);
        await box.close();
        box = await open(encryptionKey: List.filled(32, 1));
        expect(box.read('a'), isNull);
        await box.write('b', 1);
        await box.close();
        box = await open(encryptionKey: List.filled(32, 1));
        expect(box.read('b'), 1);
      });

      test('password to key: converted, then the key alone opens it', () async {
        var box = await open(password: 'pw');
        await box.write('a', 1);
        await box.flush();
        await box.write('b', 2);
        await box.close();
        box = await open(password: 'pw', encryptionKey: key);
        expect([box.read('a'), box.read('b')], [1, 2]);
        await box.write('c', 3);
        await box.close();
        box = await open(encryptionKey: key);
        expect([box.read('a'), box.read('b'), box.read('c')], [1, 2, 3]);
      });

      test('unencrypted data is only accepted with migrateUnencrypted', () async {
        var box = await open();
        await box.write('a', 1);
        await box.flush();
        await box.write('b', 2);
        await box.close();
        box = await open(encryptionKey: key, migrateUnencrypted: true);
        expect([box.read('a'), box.read('b')], [1, 2]);
        await box.close();
        // Encrypted now.
        await expectLater(open(), throwsStateError);
        box = await open(encryptionKey: key);
        expect(box.read('b'), 2);
      });
    });
  }
}
