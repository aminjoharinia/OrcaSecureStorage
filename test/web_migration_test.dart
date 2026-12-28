@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:orca_secure_storage/src/codec.dart';
import 'package:orca_secure_storage/src/storage/html.dart';
import 'package:orca_secure_storage/src/storage/indexed_db.dart';
import 'package:web/web.dart' as web;

import 'utils/broken_gunzip.dart';

// The move of version 2 containers from localStorage to IndexedDB.
// flutter test --platform chrome test/web_migration_test.dart
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final ls = web.window.localStorage;
  final key = List<int>.generate(32, (i) => i * 7 % 256);
  final withKey = StorageCodecConfig(keyBytes: key);
  const withPassword = StorageCodecConfig(password: 'pw');
  const defaultName = OrcaSecureStorage.defaultContainer;
  const oldName = OrcaSecureStorage.legacyDefaultContainer;
  var count = 0;
  late String name;
  final opened = <StorageImpl>[];

  setUp(() async {
    name = 'move${count++}';
    await OrcaSecureStorage.deleteContainer(name);
  });
  tearDown(() async {
    useIndexedDb = true;
    IndexedDbStorage.onStep = null;
    IndexedDbStorage.now = DateTime.now;
    for (final box in opened) {
      await box.close();
    }
    opened.clear();
    await OrcaSecureStorage.deleteContainer(name);
  });

  Map<String, dynamic> values(StorageImpl box) => box.subject.value!;
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 150));

  /// The storage as `OrcaSecureStorage` uses it; several can be open at once,
  /// as in several tabs.
  Future<StorageImpl> open([StorageCodecConfig? config]) async {
    final box = StorageImpl(name);
    await box.init(null, config ?? withKey, Durability.fsync);
    opened.add(box);
    return box;
  }

  Future<void> shut(StorageImpl box) async {
    await box.flush();
    await box.close();
    opened.remove(box);
  }

  /// What a fresh page sees.
  Future<Map<String, dynamic>> reopened([StorageCodecConfig? config]) async {
    final box = await open(config);
    final result = {...values(box)};
    await shut(box);
    return result;
  }

  /// Runs version 2 (this package without IndexedDB) on the container.
  Future<void> version2(void Function(StorageImpl box) use, [StorageCodecConfig? config]) async {
    useIndexedDb = false;
    try {
      final box = await open(config);
      use(box);
      box.saveNow();
      await shut(box);
    } finally {
      useIndexedDb = true;
    }
  }

  Future<String> encoded(Map<String, dynamic> data, [StorageCodecConfig? config]) async =>
      'OSS:${base64.encode(await StorageCodec(config ?? withKey).encode(json.encode(data)))}';

  Future<Map<String, dynamic>> decoded(String text, [StorageCodecConfig? config]) async =>
      json.decode((await StorageCodec(config ?? withKey)
              .decode(base64.decode(text.substring(4))))
          .plaintext) as Map<String, dynamic>;

  Future<JSAny?> stored(String store) async {
    final request = web.window.indexedDB.open(IndexedDbStorage.databaseName);
    await settle();
    final db = request.result as web.IDBDatabase;
    final get = db.transaction(store.toJS).objectStore(store).get(name.toJS);
    await settle();
    db.close();
    return get.result;
  }

  /// Runs [job] until [step], where it stops for good, like a page that is
  /// closed: nothing after that runs, no error handling either.
  Future<void> crashAt(String step, Future<void> Function() job) async {
    final reached = Completer<void>();
    IndexedDbStorage.onStep = (current) {
      if (current != step) return Future.value();
      if (!reached.isCompleted) reached.complete();
      return Completer<void>().future;
    };
    job().ignore();
    await reached.future.timeout(const Duration(seconds: 5),
        onTimeout: () => fail('never got to "$step"'));
    IndexedDbStorage.onStep = null;
  }

  void later(int days) =>
      IndexedDbStorage.now = () => DateTime.now().add(Duration(days: days));

  final object = globalContext['Object'] as JSObject;
  final factory = object.callMethod<JSObject>(
      'getOwnPropertyDescriptor'.toJS, web.window, 'indexedDB'.toJS);
  Future<T> withoutIndexedDb<T>(Future<T> Function() job) async {
    void define(JSObject d) =>
        object.callMethod('defineProperty'.toJS, web.window, 'indexedDB'.toJS, d);
    define(JSObject()
      ..['configurable'] = true.toJS
      ..['value'] = null);
    try {
      return await job();
    } finally {
      define(factory);
    }
  }

  final data = <String, dynamic>{
    'z': 1,
    'text': 'سلام "q" \\',
    'map': {'x': [1.5, null, true]},
    'null': null,
  };

  group('what is moved', () {
    test('a version 2 container; its old value is not touched', () async {
      final old = await encoded(data);
      ls.setItem(name, old);
      final box = await open();
      expect(values(box), data);
      expect(values(box).keys, data.keys, reason: 'in the same order');
      box.write('new', 1);
      await shut(box);
      expect(ls.getItem(name), old);
      expect(ls.getItem('$name.idb'), isNotNull);
      expect(await reopened(), {...data, 'new': 1});
    });

    test('with a password; later opened with a key too', () async {
      ls.setItem(name, await encoded(data, withPassword));
      expect(await reopened(withPassword), data);
      final both = StorageCodecConfig(password: 'pw', keyBytes: key);
      expect(await reopened(both), data);
      // The copy to compare with is encrypted with the key now, like the rest
      // (byte 5 of a file: 2 is a key, 1 a password).
      final base = (await stored('old') as JSObject)['base'] as JSArray<JSUint8Array>;
      expect(base.toDart.map((p) => p.toDart[5]), everyElement(2));
      await version2((box) => box.remove('z'), withPassword);
      expect((await reopened(both)).containsKey('z'), isFalse);
      expect(await reopened(), {...data}..remove('z'));
    });

    test('from a password straight to a key', () async {
      ls.setItem(name, await encoded(data, withPassword));
      expect(await reopened(StorageCodecConfig(password: 'pw', keyBytes: key)), data);
      expect(await reopened(), data);
    });

    test('1.x data, encrypted and not', () async {
      final old = await encodeLegacyDocument(await deriveLegacyKey('pw'), json.encode(data));
      ls.setItem(name, old);
      expect(await reopened(withPassword), data);
      expect(ls.getItem(name), old);
      await OrcaSecureStorage.deleteContainer(name);

      ls.setItem(name, '{ "a" : 1.0, "b": "\\u0041" }');
      expect(await reopened(const StorageCodecConfig()), {'a': 1.0, 'b': 'A'});
      await OrcaSecureStorage.deleteContainer(name);

      ls.setItem(name, '{"a":1}');
      expect(
          await reopened(StorageCodecConfig(keyBytes: key, migrateUnencrypted: true)), {'a': 1});
    });

    test('an empty container, and a large one', () async {
      ls.setItem(name, await encoded({}));
      expect(await reopened(), isEmpty);
      await OrcaSecureStorage.deleteContainer(name);
      final many = {for (var i = 0; i < 20000; i++) 'k$i': 'value $i'};
      ls.setItem(name, await encoded(many));
      expect(await reopened(), many);
    });

    test('through the public API', () async {
      ls.setItem(name, await encoded(data));
      await OrcaSecureStorage.init(container: name, encryptionKey: key);
      final box = OrcaSecureStorage(container: name);
      expect(box.read('text'), data['text']);
      await box.close();
    });
  });

  group('the default container under its old name', () {
    setUp(() async {
      name = defaultName;
      await OrcaSecureStorage.deleteContainer(name);
    });
    const plain = StorageCodecConfig();

    test('is moved, left in place, and not again after an erase', () async {
      ls.setItem(oldName, '{"token":"abc"}');
      var box = await open(plain);
      expect(values(box), {'token': 'abc'});
      box.clear();
      await shut(box);
      expect(ls.getItem(oldName), isNotNull);
      expect(await reopened(plain), isEmpty);
    });

    test('is moved when 2.7.1 had put an empty container next to it', () async {
      ls.setItem(oldName, '{"token":"abc"}');
      ls.setItem(name, await encoded({}, plain));
      expect(await reopened(plain), {'token': 'abc'});
    });

    test('is taken over by an empty container that is in IndexedDB already', () async {
      expect(await reopened(plain), isEmpty);
      ls.setItem(oldName, '{"token":"abc"}');
      expect(await reopened(plain), {'token': 'abc'});
    });

    test('back to 2.7.1, which starts empty: nothing is removed here', () async {
      ls.setItem(oldName, '{"token":"abc"}');
      expect(await reopened(plain), {'token': 'abc'});
      ls.setItem(name, await encoded({}, plain));
      expect(await reopened(plain), {'token': 'abc'});
      ls.setItem(name, await encoded({'from 2.7.1': 1}, plain));
      expect(await reopened(plain), {'token': 'abc', 'from 2.7.1': 1});
    });

    test('a crash between storing it and noting that', () async {
      ls.setItem(oldName, '{"token":"abc"}');
      await crashAt('migrated', () => open(plain));
      expect(await reopened(plain), {'token': 'abc'});
      final box = await open(plain);
      box.remove('token');
      await shut(box);
      expect(await reopened(plain), isEmpty);
    });
  });

  group('a crash while moving', () {
    for (final step in ['old data read', 'before storing a snapshot', 'migrated', 'opened']) {
      test('at "$step": the next open has everything', () async {
        final old = await encoded(data);
        ls.setItem(name, old);
        await crashAt(step, open);
        expect(ls.getItem(name), old);
        final box = await open();
        expect(values(box), data);
        box.write('new', 1);
        await shut(box);
        expect(await reopened(), {...data, 'new': 1});
      });

      test('at "$step", then no IndexedDB: the old data still opens', () async {
        ls.setItem(name, await encoded(data));
        await crashAt(step, open);
        await withoutIndexedDb(() async {
          final box = await open();
          expect(values(box), data);
          box.write('meanwhile', 1);
          await shut(box);
        });
        expect(await reopened(), {...data, 'meanwhile': 1});
      });
    }

    test('a transaction that fails halfway stores nothing', () async {
      ls.setItem(name, await encoded(data));
      final prototype = (globalContext['IDBObjectStore'] as JSObject)['prototype'] as JSObject;
      final put = prototype['put'];
      globalContext['originalPut'] = put;
      // Everything else is put before the note about the old data.
      prototype['put'] = (globalContext['Function'] as JSFunction).callAsConstructor(
          'value'.toJS,
          'key'.toJS,
          ("if (this.name === 'old') throw new DOMException('no space', 'QuotaExceededError');"
                  'return originalPut.call(this, value, key);')
              .toJS);
      try {
        final box = await open();
        expect(values(box), data, reason: 'localStorage is used instead');
        box.write('meanwhile', 1);
        await shut(box);
      } finally {
        prototype['put'] = put;
      }
      expect(await stored('heads'), isNull);
      expect(await stored('snapshots'), isNull);
      expect(ls.getItem('$name.idb'), isNull);
      expect(await reopened(), {...data, 'meanwhile': 1});
    });
  });

  // Safari, when the page is closed or reloaded during the move.
  for (final config in [withKey, const StorageCodecConfig()]) {
    test('${config.encrypted ? 'encrypted' : 'plain'} data that cannot be read now: '
        'init throws, the next open has everything', () async {
      final data = {for (var i = 0; i < 5000; i++) 'key$i': 'value number $i'};
      await version2((box) => box.writeAll(data), config);
      final old = ls.getItem(name)!;
      expect(base64.decode(old.substring(4))[4] & 1, 1, reason: 'compressed');
      await whileGunzipFails(() => expectLater(open(config), throwsA(anything)));
      expect(ls.getItem(name), old);
      expect(ls.getItem('$name.rejected'), isNull);
      expect(await reopened(config), data);
    });
  }

  test('what version 2 stored cannot be read now: not deleted, taken over later', () async {
    ls.setItem(name, await encoded({'small': 1}));
    await reopened();
    final data = {for (var i = 0; i < 5000; i++) 'key$i': 'value number $i'};
    await version2((box) => box.writeAll(data));
    await whileGunzipFails(reopened);
    IndexedDbStorage.now = () => DateTime.now().add(const Duration(days: 31));
    await whileGunzipFails(reopened);
    expect(ls.getItem(name), isNotNull);
    expect(await reopened(), {'small': 1, ...data});
  });

  test('stored again after another tab deleted it: not opened empty without IndexedDB', () async {
    final box = await open();
    box.write('a', 1);
    await box.flush();
    await StorageImpl.deleteContainer(name);
    await settle();
    await box.flush();
    expect(ls.getItem('$name.idb'), isNull, reason: 'nothing is stored');
    box.write('b', 2);
    await shut(box);
    await withoutIndexedDb(() => expectLater(open(), throwsStateError));
    expect(await reopened(), {'b': 2});
  });

  test('tabs that move it at the same time lose nothing', () async {
    ls.setItem(name, await encoded(data));
    await Future.wait([
      for (var i = 0; i < 5; i++)
        () async {
          final box = await open();
          expect(values(box), containsPair('z', 1));
          box.write('tab$i', i);
          await box.flush();
        }(),
    ]);
    expect(await reopened(), {...data, for (var i = 0; i < 5; i++) 'tab$i': i});
  });

  test('waits for a save that a version 2 tab has announced', () async {
    ls.setItem(name, await encoded({'a': 1}));
    await version2((box) => box.write('b', 2));
    expect(await reopened(), {'a': 1, 'b': 2});
  });

  group('changes made by version 2 after the move', () {
    setUp(() async {
      ls.setItem(name, await encoded({'same': 1, 'theirs': 1, 'gone': 1, 'both': 1, 'ours': 1}));
      final box = await open();
      box
        ..write('both', 'new')
        ..remove('ours')
        ..write('added here', 1);
      await shut(box);
    });
    void change(StorageImpl box) => box
      ..write('theirs', 2)
      ..write('both', 'old')
      ..remove('gone')
      ..write('added there', 1);
    final merged = {'same': 1, 'theirs': 2, 'both': 'new', 'added here': 1, 'added there': 1};

    test('going back to it: it has the data of that day; then both are merged', () async {
      await version2((box) {
        expect(values(box), {'same': 1, 'theirs': 1, 'gone': 1, 'both': 1, 'ours': 1});
        change(box);
      });
      expect(await reopened(), merged);
      expect(await reopened(), merged);
    });

    test('again and again: each time only what is new', () async {
      await version2(change);
      expect(await reopened(), merged);
      final box = await open();
      box.remove('added there');
      await shut(box);
      await version2((box) => box.write('same', 2));
      expect(await reopened(), {...merged, 'same': 2}..remove('added there'));
    });

    for (final step in ['before merging', 'merged']) {
      test('a crash at "$step"', () async {
        await version2(change);
        await crashAt(step, open);
        final box = await open();
        expect(values(box), merged);
        box.write('theirs', 3);
        await shut(box);
        expect((await reopened())['theirs'], 3, reason: 'not merged a second time');
      });
    }

    test('an erase during the merge is not undone in memory', () async {
      final box = await open();
      await version2(change);
      final heard = <String, dynamic>{};
      var erased = false;
      IndexedDbStorage.onStep = (step) async {
        if (step != 'merged' || erased) return;
        erased = true;
        box.clear();
        box.subject.addListener(() => heard.addAll(box.subject.changes));
      };
      web.window.dispatchEvent(web.StorageEvent('storage', web.StorageEventInit(key: name)));
      await settle();
      expect(erased, isTrue);
      expect(values(box), isEmpty);
      expect(heard, isEmpty);
      await shut(box);
      expect(await reopened(), isEmpty);
    });

    test('two tabs merging at the same time', () async {
      await version2(change);
      final boxes = await Future.wait([open(), open(), open()]);
      await settle();
      for (final box in boxes) {
        expect(values(box), merged);
      }
      expect(await reopened(), merged);
    });

    test('from a tab that is still open: at once, with listeners', () async {
      // Another window of this site, so that `storage` events are real.
      final frame = web.HTMLIFrameElement();
      web.document.body!.append(frame);
      final box = await open(), other = await open();
      Map<String, dynamic>? heard;
      box.subject.addListener(() => heard = box.subject.changes);
      box.write('unsaved', 1); // not flushed
      frame.contentWindow!.localStorage.setItem(
          name,
          await encoded({
            'same': 1, 'theirs': 2, 'both': 'old', 'ours': 1, 'unsaved': 'old', 'added there': 1,
          }));
      await settle();
      expect(values(box), {...merged, 'unsaved': 1});
      expect(heard, {'theirs': 2, 'added there': 1, 'gone': null});
      await box.flush();
      await settle();
      expect(values(other), values(box));
      frame.remove();
    });

    test('that can not be read: ignored, nothing is lost', () async {
      final foreign = await encoded({'x': 1}, StorageCodecConfig(keyBytes: List.filled(32, 9)));
      ls.setItem(name, foreign);
      final expected = {'same': 1, 'theirs': 1, 'gone': 1, 'both': 'new', 'added here': 1};
      expect(await reopened(), expected);
      expect(await reopened(), expected);
      expect(ls.getItem(name), foreign);
    });
  });

  group('erase', () {
    late String old;
    setUp(() async {
      old = await encoded(data);
      ls.setItem(name, old);
      expect(await reopened(), data);
    });

    Future<void> erase() async {
      final box = await open();
      box.clear();
      await box.flush();
      await shut(box);
    }

    test('also deletes the old data and the copy of it', () async {
      await erase();
      expect(ls.getItem(name), isNull);
      expect((await stored('old') as JSObject)['base'], isNull);
      expect(await reopened(), isEmpty);
    });

    for (final step in ['before storing a snapshot', 'erased']) {
      test('a crash at "$step"', () async {
        final box = await open();
        await crashAt(step, () async {
          box.clear();
          await box.flush();
        });
        opened.remove(box);
        final now = await reopened();
        if (step == 'erased') {
          expect(now, isEmpty);
          expect(ls.getItem(name), isNull);
        } else {
          expect(now, data, reason: 'not erased yet, and not half');
        }
      });
    }

    test('what a version 2 tab stores afterwards does not bring it back', () async {
      await erase();
      ls.setItem(name, await encoded({...data, 'more': 1}));
      final box = await open();
      expect(values(box), isEmpty);
      box.write('after', 1);
      await shut(box);
      ls.setItem(name, await encoded({...data, 'more': 2}));
      expect(await reopened(), {'after': 1});
      expect(await reopened(), {'after': 1});
      // Not kept for good either.
      later(31);
      expect(await reopened(), {'after': 1});
      expect(ls.getItem(name), isNull);
    });
  });

  group('deleteContainer', () {
    setUp(() async {
      ls.setItem(name, await encoded(data));
      final box = await open();
      box.write('new', 1);
      await shut(box);
    });

    test('deletes both', () async {
      await OrcaSecureStorage.deleteContainer(name);
      expect(ls.getItem(name), isNull);
      expect(ls.getItem('$name.idb'), isNull);
      expect(await stored('heads'), isNull);
      expect(await stored('old'), isNull);
      expect(await OrcaSecureStorage.hasContainer(name), isFalse);
      expect(await reopened(), isEmpty);
    });

    test('a crash after deleting the old data: the container is still whole', () async {
      await crashAt('old data deleted', () => OrcaSecureStorage.deleteContainer(name));
      expect(await reopened(), {...data, 'new': 1});
    });

    test('a crash after deleting the container: nothing comes back', () async {
      await crashAt('container deleted', () => OrcaSecureStorage.deleteContainer(name));
      expect(await reopened(), isEmpty);
    });
  });

  group('a missing or wrong key', () {
    Future<void> expectNothingStored(String old) async {
      expect(ls.getItem(name), old);
      expect(ls.getItem('$name.idb'), isNull);
      expect(await stored('heads'), isNull);
    }

    test('no key: throws and stores nothing', () async {
      final old = await encoded(data);
      ls.setItem(name, old);
      await expectLater(open(const StorageCodecConfig()), throwsStateError);
      await expectNothingStored(old);
      expect(await reopened(), data);
    });

    test('1.x data without its password: throws and stores nothing', () async {
      final old = await encodeLegacyDocument(await deriveLegacyKey('pw'), json.encode(data));
      ls.setItem(name, old);
      await expectLater(open(), throwsA(isA<LegacyPasswordRequiredException>()));
      await expectNothingStored(old);
      expect(await reopened(StorageCodecConfig(password: 'pw', keyBytes: key)), data);
    });

    for (final encrypted in [true, false]) {
      final kind = encrypted ? 'with a wrong password' : 'not encrypted';
      final refused = StorageCodecConfig(password: encrypted ? 'wrong' : 'pw');
      final right = StorageCodecConfig(password: 'pw', migrateUnencrypted: !encrypted);
      Future<String> oldData() async => encrypted
          ? await encodeLegacyDocument(await deriveLegacyKey('pw'), json.encode(data))
          : json.encode(data);
      Matcher refuses(String file) => throwsA(isA<LegacyFileRejectedException>()
          .having((e) => e.container, 'container', name)
          .having((e) => e.file, 'file', file));

      test('1.x data $kind: throws and stores nothing, also after 30 days', () async {
        final old = await oldData();
        ls.setItem(name, old);
        await expectLater(open(refused), refuses(name));
        await expectNothingStored(old);
        later(31);
        await expectLater(open(refused), refuses(name));
        await expectNothingStored(old);
        expect(await reopened(right), data);
      });

      test('1.x data $kind, under the old default name: the same', () async {
        name = defaultName;
        await OrcaSecureStorage.deleteContainer(name);
        final old = await oldData();
        ls.setItem(oldName, old);
        for (final days in [0, 31]) {
          later(days);
          await expectLater(open(refused), refuses(oldName));
          expect(ls.getItem(oldName), old);
          expect(ls.getItem(name), isNull);
          expect(await stored('heads'), isNull);
        }
        expect(await reopened(right), data);
      });

      test('1.x data $kind, without IndexedDB: the same', () async {
        final old = await oldData();
        ls.setItem(name, old);
        await withoutIndexedDb(() => expectLater(open(refused), refuses(name)));
        await expectNothingStored(old);
        expect(ls.getItem('$name.rejected'), isNull);
        expect(await reopened(right), data);
      });
    }

    test('a wrong key: starts empty, and the right one still finds it', () async {
      final old = await encoded(data);
      ls.setItem(name, old);
      final wrong = StorageCodecConfig(keyBytes: List.filled(32, 1));
      final box = await open(wrong);
      expect(values(box), isEmpty);
      box.write('wrong', 1);
      await shut(box);
      expect(await reopened(wrong), {'wrong': 1});
      expect(ls.getItem(name), old);
      expect(await reopened(), data);
      expect(await reopened(), data);
    });

    test('damaged data: starts empty, kept for 30 days', () async {
      ls.setItem(name, 'OSS:damaged');
      expect(await reopened(), isEmpty);
      later(29);
      expect(await reopened(), isEmpty);
      expect(ls.getItem(name), 'OSS:damaged');
      later(31);
      expect(await reopened(), isEmpty);
      expect(ls.getItem(name), isNull);
    });
  });

  group('without IndexedDB', () {
    test('not moved yet: localStorage is used, and moved later', () async {
      ls.setItem(name, await encoded(data));
      await withoutIndexedDb(() async {
        final box = await open();
        expect(values(box), data);
        box.write('meanwhile', 1);
        await shut(box);
      });
      expect(await reopened(), {...data, 'meanwhile': 1});
    });

    test('moved already: init throws instead of showing the old data', () async {
      ls.setItem(name, await encoded(data));
      expect(await reopened(), data);
      await withoutIndexedDb(() => expectLater(open(), throwsStateError));
      expect(await reopened(), data);
    });
  });

  group('after 30 days', () {
    late String old;
    setUp(() async {
      old = await encoded(data);
      ls.setItem(name, old);
      expect(await reopened(), data);
    });

    test('the old data and its copy are deleted, not before', () async {
      later(29);
      expect(await reopened(), data);
      expect(ls.getItem(name), old);
      later(31);
      expect(await reopened(), data);
      expect(ls.getItem(name), isNull);
      expect((await stored('old') as JSObject)['base'], isNull);
      expect(await reopened(), data);
    });

    test('a crash while deleting it', () async {
      later(31);
      await crashAt('old data to be deleted', open);
      expect(ls.getItem(name), old);
      expect(await reopened(), data);
      expect(ls.getItem(name), isNull);
    });

    test('counted from when version 2 last changed it', () async {
      later(20);
      await version2((box) => box.write('v2', 1));
      expect(await reopened(), {...data, 'v2': 1});
      later(40);
      expect(await reopened(), {...data, 'v2': 1});
      expect(await decoded(ls.getItem(name)!), {...data, 'v2': 1});
      later(51);
      expect(await reopened(), {...data, 'v2': 1});
      expect(ls.getItem(name), isNull);
    });

    test('going back to version 2 later still loses nothing', () async {
      later(31);
      expect(await reopened(), data);
      await version2((box) {
        expect(values(box), isEmpty);
        box
          ..write('z', 'old')
          ..write('v2', 1);
      });
      expect(await reopened(), {...data, 'v2': 1});
    });
  });
}
