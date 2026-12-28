@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:orca_secure_storage/src/codec.dart';
import 'package:orca_secure_storage/src/storage/html.dart' show useIndexedDb;
import 'package:orca_secure_storage/src/storage/web_platform.dart';
import 'package:web/web.dart' as web;

import 'utils/broken_gunzip.dart';

// flutter test --platform chrome test/web_storage_test.dart
// flutter test --platform chrome --wasm test/web_storage_test.dart (Wasm)
// The localStorage storage. See web_indexed_db_test.dart for the other one, and
// web_both_test.dart for what they have in common.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useIndexedDb = false;
  String? stored(String container) => web.window.localStorage.getItem(container);

  test('saves are delayed so a burst is stored once; flush() stores at once', () async {
    await OrcaSecureStorage.init(container: 'deb', password: 'pw');
    final box = OrcaSecureStorage(container: 'deb');
    final initial = stored('deb');
    expect(initial, isNotNull);

    // A save happens at most saveDelay (75 ms) after the first unsaved
    // change; writes made meanwhile join it.
    for (var i = 0; i < 20; i++) {
      await box.write('k$i', i);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(stored('deb'), initial, reason: 'not stored before the delay');
    box.write('late', 1); // joins the pending save

    await Future<void>.delayed(const Duration(milliseconds: 150));
    final afterBurst = stored('deb');
    expect(afterBurst, isNot(initial), reason: 'stored once the delay passed');
    final copy = 'deb_copy';
    web.window.localStorage.setItem(copy, afterBurst!);
    await OrcaSecureStorage.init(container: copy, password: 'pw');
    final reopened = OrcaSecureStorage(container: copy);
    expect(reopened.read('k19'), 19);
    expect(reopened.read('late'), 1);

    box.write('now', true);
    final sw = Stopwatch()..start();
    await box.flush();
    expect(sw.elapsedMilliseconds, lessThan(60), reason: 'flush() does not wait');
    expect(stored('deb'), isNot(afterBurst));
  });

  test('writeAll stores every value and refuses a bad batch', () async {
    web.window.localStorage.removeItem('wall');
    await OrcaSecureStorage.init(container: 'wall', password: 'pw');
    final box = OrcaSecureStorage(container: 'wall');
    await box.writeAll({'a': 1, 'b': {'x': 2}});
    expect(() => box.writeAll({'ok': 1, 'bad': Object()}), throwsA(isA<JsonUnsupportedObjectError>()));
    expect(box.read('ok'), isNull);
    await box.flush();
    web.window.localStorage.setItem('wall_copy', web.window.localStorage.getItem('wall')!);
    await OrcaSecureStorage.init(container: 'wall_copy', password: 'pw');
    final copy = OrcaSecureStorage(container: 'wall_copy');
    expect(copy.read('a'), 1);
    expect(copy.read('b'), {'x': 2});
  });

  test('stored data reads back after reopening', () async {
    web.window.localStorage.removeItem('reopen');
    await OrcaSecureStorage.init(container: 'reopen', password: 'pw');
    final box = OrcaSecureStorage(container: 'reopen');
    box.write('a', {'x': 1});
    await box.flush();
    final copy = web.window.localStorage.getItem('reopen')!;
    web.window.localStorage.setItem('reopen_copy', copy);
    await OrcaSecureStorage.init(container: 'reopen_copy', password: 'pw');
    expect(OrcaSecureStorage(container: 'reopen_copy').read('a'), {'x': 1});
  });

  test('1.x value with a key but no password: init throws and writes nothing', () async {
    final ls = web.window.localStorage;
    for (final k in ['v1web', 'v1web.gs', 'v1web.rejected']) {
      ls.removeItem(k);
    }
    final legacy = await encodeLegacyDocument(
        await deriveLegacyKey('pw'), json.encode({'v': 'kept'}));
    ls.setItem('v1web', legacy);
    final key = OrcaSecureStorage.generateKey();

    await expectLater(OrcaSecureStorage.init(container: 'v1web', encryptionKey: key),
        throwsA(isA<LegacyPasswordRequiredException>()));
    expect(ls.getItem('v1web'), legacy);
    expect(ls.getItem('v1web.rejected'), isNull);

    await OrcaSecureStorage.init(container: 'v1web', password: 'pw', encryptionKey: key);
    expect(OrcaSecureStorage(container: 'v1web').read('v'), 'kept');
    expect(ls.getItem('v1web.gs'), legacy);
  });

  for (final (name, encrypted) in [('wrong password', true), ('not encrypted', false)]) {
    test('1.x value refused ($name): init throws and writes nothing', () async {
      final ls = web.window.localStorage;
      const box = 'v1refused';
      await OrcaSecureStorage.deleteContainer(box);
      const plain = '{"v":"kept"}';
      final legacy = encrypted
          ? await encodeLegacyDocument(await deriveLegacyKey('pw'), plain)
          : plain;
      ls.setItem(box, legacy);

      // Twice: the first failure must not change what the second one sees.
      for (var i = 0; i < 2; i++) {
        await expectLater(
            OrcaSecureStorage.init(container: box, password: encrypted ? 'wrong' : 'pw'),
            throwsA(isA<LegacyFileRejectedException>()
                .having((e) => e.container, 'container', box)
                .having((e) => e.file, 'file', box)));
        expect(ls.getItem(box), legacy);
        expect(ls.getItem('$box.gs'), isNull);
        expect(ls.getItem('$box.rejected'), isNull);
      }

      await OrcaSecureStorage.init(
          container: box, password: 'pw', migrateUnencrypted: !encrypted);
      expect(OrcaSecureStorage(container: box).read('v'), 'kept');
      expect(ls.getItem('$box.gs'), legacy);
      await OrcaSecureStorage(container: box).close();
    });
  }

  test('a current value with a wrong password is still set aside', () async {
    final ls = web.window.localStorage;
    await OrcaSecureStorage.deleteContainer('curwrong');
    await OrcaSecureStorage.init(container: 'curwrong', password: 'pw');
    await OrcaSecureStorage(container: 'curwrong').close();
    final value = ls.getItem('curwrong');
    await OrcaSecureStorage.init(container: 'curwrong', password: 'wrong');
    expect(ls.getItem('curwrong.rejected'), value);
    await OrcaSecureStorage(container: 'curwrong').close();
  });

  test('hasContainer and deleteContainer use localStorage', () async {
    final ls = web.window.localStorage;
    for (final k in ['hc', 'hc.gs', 'hc.rejected']) {
      ls.removeItem(k);
    }
    expect(await OrcaSecureStorage.hasContainer('hc'), isFalse);
    await OrcaSecureStorage.init(container: 'hc', password: 'pw');
    expect(await OrcaSecureStorage.hasContainer('hc'), isTrue);
    ls.setItem('hc.gs', 'old');
    ls.setItem('hc.rejected', 'bad');
    ls.setItem('hc_other', 'keep');
    await OrcaSecureStorage.deleteContainer('hc');
    expect(await OrcaSecureStorage.hasContainer('hc'), isFalse);
    expect(ls.getItem('hc.gs'), isNull);
    expect(ls.getItem('hc.rejected'), isNull);
    expect(ls.getItem('hc_other'), 'keep');
  });

  group('encryption key', () {
    final key = List<int>.generate(32, (i) => 100 + i);
    final ls = web.window.localStorage;

    // Stored as 'OSS:' + base64 of the file; byte 5 is the KDF (2 = raw key).
    List<int> fileBytes(String container) =>
        base64.decode(ls.getItem(container)!.substring('OSS:'.length));

    void copyTo(String from, String to) {
      ls.removeItem('$to.rejected');
      ls.setItem(to, ls.getItem(from)!);
    }

    test('round trip: encrypted with the key, no key derivation in the header', () async {
      ls.removeItem('k_rt');
      await OrcaSecureStorage.init(container: 'k_rt', encryptionKey: key);
      final box = OrcaSecureStorage(container: 'k_rt');
      await box.write('secret', {'name': 'سلام plaintext-marker'});
      await box.writeAll({'n': 1, 'list': [1, 2, 3]});
      await box.flush();

      final bytes = fileBytes('k_rt');
      expect(bytes[5], 2, reason: 'raw-key KDF');
      expect(utf8.decode(bytes, allowMalformed: true), isNot(contains('plaintext-marker')));

      copyTo('k_rt', 'k_rt_copy');
      await OrcaSecureStorage.init(container: 'k_rt_copy', encryptionKey: key);
      final copy = OrcaSecureStorage(container: 'k_rt_copy');
      expect(copy.read('secret'), {'name': 'سلام plaintext-marker'});
      expect(copy.read('n'), 1);
      expect(copy.read('list'), [1, 2, 3]);
    });

    test('a wrong key or a password alone opens empty and keeps the data aside', () async {
      ls.removeItem('k_src');
      await OrcaSecureStorage.init(container: 'k_src', encryptionKey: key);
      final box = OrcaSecureStorage(container: 'k_src');
      await box.write('a', 1);
      await box.flush();
      final original = ls.getItem('k_src')!;

      final wrongKey = List<int>.generate(32, (i) => i);
      copyTo('k_src', 'k_wrong');
      await OrcaSecureStorage.init(container: 'k_wrong', encryptionKey: wrongKey);
      expect(OrcaSecureStorage(container: 'k_wrong').read('a'), isNull);
      expect(ls.getItem('k_wrong.rejected'), original);

      copyTo('k_src', 'k_pwonly');
      await OrcaSecureStorage.init(container: 'k_pwonly', password: 'pw');
      expect(OrcaSecureStorage(container: 'k_pwonly').read('a'), isNull);
      expect(ls.getItem('k_pwonly.rejected'), original);
    });

    test('a password file opened with password and key is converted to the key', () async {
      ls.removeItem('k_pw');
      await OrcaSecureStorage.init(container: 'k_pw', password: 'pw');
      final box = OrcaSecureStorage(container: 'k_pw');
      await box.write('a', {'x': 1});
      await box.flush();
      expect(fileBytes('k_pw')[5], 1, reason: 'PBKDF2');

      copyTo('k_pw', 'k_conv');
      await OrcaSecureStorage.init(container: 'k_conv', password: 'pw', encryptionKey: key);
      expect(OrcaSecureStorage(container: 'k_conv').read('a'), {'x': 1});
      expect(fileBytes('k_conv')[5], 2, reason: 'rewritten with the key');

      // From now on the key alone opens it.
      copyTo('k_conv', 'k_conv_keyonly');
      await OrcaSecureStorage.init(container: 'k_conv_keyonly', encryptionKey: key);
      expect(OrcaSecureStorage(container: 'k_conv_keyonly').read('a'), {'x': 1});
    });
  });

  test('close saves pending writes; the closed instance throws; init reopens', () async {
    web.window.localStorage.removeItem('web_close');
    await OrcaSecureStorage.init(container: 'web_close', password: 'pw');
    final box = OrcaSecureStorage(container: 'web_close');
    box.write('a', 1); // would wait for the save delay
    await box.close();
    expect(() => box.read('a'), throwsStateError);
    expect(() => box.write('a', 2), throwsStateError);

    await OrcaSecureStorage.init(container: 'web_close', password: 'pw');
    final again = OrcaSecureStorage(container: 'web_close');
    expect(identical(again, box), isFalse);
    expect(again.read('a'), 1);
    await again.close();
  });

  test('erase tells per-key listeners', () async {
    web.window.localStorage.removeItem('web_erase');
    await OrcaSecureStorage.init(container: 'web_erase', password: 'pw');
    final box = OrcaSecureStorage(container: 'web_erase');
    await box.write('a', 1);
    Object? heard = 'nothing';
    box.listenKey('a', (v) => heard = v);
    await box.erase();
    expect(heard, isNull);
    await box.close();
  });

  test('an encrypted value opened without its key is refused and kept', () async {
    await OrcaSecureStorage.init(container: 'web_nokey', password: 'pw');
    final box = OrcaSecureStorage(container: 'web_nokey');
    await box.write('a', 1);
    await box.close();
    final before = stored('web_nokey');
    expect(() => OrcaSecureStorage(container: 'web_nokey'), throwsStateError);
    await expectLater(OrcaSecureStorage.init(container: 'web_nokey'), throwsStateError);
    expect(stored('web_nokey'), before);
    await OrcaSecureStorage.init(container: 'web_nokey', password: 'pw');
    expect(OrcaSecureStorage(container: 'web_nokey').read('a'), 1);
  });

  test('a listener that throws does not stop the save or the rest of a batch', () async {
    await OrcaSecureStorage.init(container: 'web_throw', password: 'pw');
    final box = OrcaSecureStorage(container: 'web_throw');
    final stop = box.listen(() => throw StateError('listener'));
    final before = stored('web_throw');
    expect(() => box.writeAll({'a': 1, 'b': 2}), throwsStateError);
    stop();
    expect([box.read('a'), box.read('b')], [1, 2]);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(stored('web_throw'), isNot(before));
  });

  test('a write made before init finished throws', () async {
    final opening = OrcaSecureStorage.init(container: 'web_early', password: 'pw');
    final box = OrcaSecureStorage(container: 'web_early');
    expect(() => box.write('a', 1), throwsStateError);
    expect(() => box.flush(), throwsStateError);
    await opening;
    await box.write('a', 1);
    expect(box.read('a'), 1);
  });

  group('the default container under its old name', () {
    final ls = web.window.localStorage;
    const name = OrcaSecureStorage.defaultContainer;
    const oldName = OrcaSecureStorage.legacyDefaultContainer;
    setUp(() => OrcaSecureStorage.deleteContainer(name));
    tearDown(() => OrcaSecureStorage.deleteContainer(name));

    Future<OrcaSecureStorage> open({String? password}) async {
      await OrcaSecureStorage.init(password: password);
      return OrcaSecureStorage();
    }

    test('is converted, and does not come back after an erase', () async {
      ls.setItem(oldName, '{"token":"abc"}');
      var box = await open();
      expect(box.read('token'), 'abc');
      expect(ls.getItem(oldName), '{"token":"abc"}', reason: 'left in place');
      await box.close();
      box = await open();
      expect(box.read('token'), 'abc');
      await box.erase();
      await box.close();
      box = await open();
      expect(box.read('token'), isNull);
      await box.close();
    });

    test('an encrypted 1.x value is converted with its password', () async {
      ls.setItem(oldName,
          await encodeLegacyDocument(await deriveLegacyKey('pw'), '{"token":"abc"}'));
      final box = await open(password: 'pw');
      expect(box.read('token'), 'abc');
      await box.close();
    });

    test('is converted when 2.7.1 stored an empty container next to it', () async {
      final empty = await open();
      await empty.close();
      ls.setItem(oldName, '{"token":"abc"}');
      final box = await open();
      expect(box.read('token'), 'abc');
      await box.close();
    });

    test('never replaces newer data, also once that is removed', () async {
      var box = await open();
      await box.write('new', 1);
      await box.close();
      ls.setItem(oldName, '{"token":"abc"}');
      box = await open();
      expect(box.read('new'), 1);
      expect(box.read('token'), isNull);
      await box.remove('new');
      await box.close();
      box = await open();
      expect(box.read('token'), isNull);
      await box.close();
    });

    test('an empty container still opens when the old value cannot be read', () async {
      final empty = await open();
      await empty.close();
      ls.setItem(oldName, await encodeLegacyDocument(List.filled(16, 1), '{"token":"abc"}'));
      final box = await open();
      expect(box.read('token'), isNull);
      await box.close();
    });
  });

  test('a value changed to something JSON cannot hold does not stop other saves', () async {
    await OrcaSecureStorage.deleteContainer('web_bad');
    Future<OrcaSecureStorage> open() async {
      await OrcaSecureStorage.init(container: 'web_bad', password: 'pw');
      return OrcaSecureStorage(container: 'web_bad');
    }

    final box = await open();
    final map = <String, dynamic>{'n': 1};
    await box.write('map', map);
    await box.flush();
    map['bad'] = Object();
    await box.write('other', 5);
    await expectLater(box.flush(), throwsA(isA<JsonUnsupportedObjectError>()));

    final copy = 'web_bad_copy';
    web.window.localStorage.setItem(copy, stored('web_bad')!);
    await OrcaSecureStorage.init(container: copy, password: 'pw');
    expect(OrcaSecureStorage(container: copy).read('other'), 5);
    expect(OrcaSecureStorage(container: copy).read('map'), {'n': 1});

    map.remove('bad');
    await box.close();
  });

  test('initialData is copied, not used directly', () async {
    await OrcaSecureStorage.deleteContainer('web_initial');
    final box = OrcaSecureStorage(container: 'web_initial', initialData: const {'a': 1});
    await box.initStorage;
    await box.write('b', 2);
    expect(box.read('a'), 1);
    await box.close();
  });

  group('two tabs', () {
    final ls = web.window.localStorage;
    final key = List<int>.generate(32, (i) => 7 * i % 256);
    late web.HTMLIFrameElement frame;
    late OrcaSecureStorage box;
    // A page of the same site with its own window: what it stores raises
    // `storage` events here, as another tab does.
    web.Storage other() => frame.contentWindow!.localStorage;
    StorageCodec codec() => StorageCodec(StorageCodecConfig(keyBytes: key));

    Future<Map<String, dynamic>> storedData() async {
      final bytes = base64.decode(stored('tabs')!.substring('OSS:'.length));
      return json.decode((await codec().decode(bytes)).plaintext) as Map<String, dynamic>;
    }

    Future<String> encoded(Map<String, dynamic> data) async =>
        'OSS:${base64.encode(await codec().encode(json.encode(data)))}';

    /// Changes the container as another tab would: from what is stored now.
    Future<void> otherTab(void Function(Map<String, dynamic> data) change) async {
      final data = await storedData();
      change(data);
      other().setItem('tabs', await encoded(data));
    }

    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 150));

    setUp(() async {
      frame = web.HTMLIFrameElement();
      web.document.body!.append(frame);
      await OrcaSecureStorage.deleteContainer('tabs');
      await OrcaSecureStorage.init(container: 'tabs', encryptionKey: key);
      box = OrcaSecureStorage(container: 'tabs');
      await box.writeAll({'a': 1, 'b': 1, 'gone': 1});
      await box.flush();
    });
    tearDown(() async {
      await box.close();
      frame.remove();
    });

    test('a change made in another tab shows up here and calls listeners', () async {
      final heard = <Object?>[];
      box.listenKey('a', heard.add);
      box.listenKey('gone', heard.add);
      box.listenKey('b', (_) => fail('b did not change'));
      await otherTab((d) => d
        ..['a'] = {'x': 2}
        ..['new'] = 3
        ..remove('gone'));
      await settle();
      expect(box.read('a'), {'x': 2});
      expect(box.read('new'), 3);
      expect(box.containsKey('gone'), isFalse);
      expect(heard, [{'x': 2}, null]);
    });

    test('changes to different keys in both tabs are all kept', () async {
      box.write('mine', 1);
      box.remove('gone');
      box.write('b', 'mine');
      await otherTab((d) => d
        ..['theirs'] = 1
        ..['b'] = 'theirs');
      await box.flush();
      final expected = {'a': 1, 'b': 'mine', 'mine': 1, 'theirs': 1};
      expect(await storedData(), expected);
      expect(box.read('theirs'), 1);
    });

    test('save() keeps values changed in place and those of the other tab', () async {
      final map = <String, dynamic>{'n': 1};
      await box.write('map', map);
      await box.flush();
      map['n'] = 2;
      box.save();
      await otherTab((d) => d['a'] = 5);
      await box.flush();
      expect(await storedData(), {'a': 5, 'b': 1, 'gone': 1, 'map': {'n': 2}});
    });

    test('an erase here wins over what the other tab stored before it', () async {
      await otherTab((d) => d['theirs'] = 1);
      await box.erase();
      box.write('after', 1);
      await box.flush();
      await settle();
      expect(await storedData(), {'after': 1});
      expect(box.read('theirs'), isNull);
    });

    test('an erase in another tab empties this one', () async {
      other().removeItem('tabs');
      other().setItem('tabs', await encoded({}));
      await settle();
      expect(box.getKeys<Iterable<String>>(), isEmpty);
    });

    test('an erase in a tab that closes before saving is not undone', () async {
      final heard = <Object?>[];
      box.listenKey('a', heard.add);
      other().removeItem('tabs'); // all that erase() does before its save
      await settle();
      expect(box.getKeys<Iterable<String>>(), isEmpty);
      expect(heard, [null]);
      expect(stored('tabs'), isNull);
      box.write('mine', 1);
      await box.flush();
      expect(await storedData(), {'mine': 1});
    });

    test('an erase in another tab keeps changes not saved here yet', () async {
      box.write('mine', 1);
      other().removeItem('tabs');
      await box.flush();
      expect(await storedData(), {'mine': 1});
      expect(box.containsKey('a'), isFalse);
    });

    test('localStorage.clear() in another tab empties this one', () async {
      other().clear();
      await settle();
      expect(box.getKeys<Iterable<String>>(), isEmpty);
    });

    test('a listener that throws does not stop the merge or the save', () async {
      // Its error is reported as uncaught (in the browser console here).
      final stop = box.listen(() => throw StateError('listener'));
      await otherTab((d) => d['a'] = 9);
      await settle();
      stop();
      box.write('mine', 1);
      await box.flush();
      expect(await storedData(), {'a': 9, 'b': 1, 'gone': 1, 'mine': 1});
    });

    test('something unreadable stored by another tab is kept aside', () async {
      final foreign =
          'OSS:${base64.encode(await StorageCodec(StorageCodecConfig(keyBytes: List.filled(32, 9))).encode('{}'))}';
      other().setItem('tabs', foreign);
      await settle();
      expect(box.read('a'), 1);
      await box.write('mine', 1);
      await box.flush();
      expect(ls.getItem('tabs.rejected'), foreign);
      expect(await storedData(), {'a': 1, 'b': 1, 'gone': 1, 'mine': 1});
    });

    test('a save that cannot read the other tab\'s value now does not replace it', () async {
      final large = {
        ...await storedData(),
        for (var i = 0; i < 5000; i++) 'their$i': 'value number $i',
      };
      final theirs =
          'OSS:${base64.encode(await StorageCodec(StorageCodecConfig(keyBytes: key), compressAsync: gzipBytes).encode(json.encode(large)))}';
      await whileGunzipFails(() async {
        other().setItem('tabs', theirs);
        await settle();
        box.write('mine', 1).ignore();
        await expectLater(box.flush(), throwsA(anything));
      });
      expect(stored('tabs'), theirs);
      expect(stored('tabs.rejected'), isNull);
      await box.flush();
      expect(box.read('their4999'), 'value number 4999');
      expect(box.read('mine'), 1);
    });

    test('a save waits while another tab holds the lock', () async {
      final release = Completer<void>();
      final held = Completer<void>();
      final holding = TabLock('orca_secure_storage:tabs').run(() {
        held.complete();
        return release.future;
      });
      await held.future;
      box.write('mine', 1);
      var saved = false;
      final saving = box.flush().then((_) => saved = true);
      await settle();
      expect(saved, isFalse);
      release.complete();
      await holding;
      await saving;
      expect((await storedData())['mine'], 1);
    });

    test('a save waits for the value another tab announced', () async {
      final tab = TabLock('orca_secure_storage:tabs');
      final data = await storedData()
        ..['theirs'] = 1;
      final theirs = await encoded(data);
      await tab.run(() async {
        await tab.waitForLatest(() => null).timeout(const Duration(seconds: 2));
        await tab.publish(theirs.substring(0, 56));
      });
      box.write('mine', 1);
      final saving = box.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      other().setItem('tabs', theirs); // arrives late
      await saving;
      tab.release();
      expect(await storedData(), {...data, 'mine': 1});
    });

    test('a closed container no longer follows other tabs', () async {
      await box.close();
      await otherTab((d) => d['a'] = 2);
      await settle();
      await OrcaSecureStorage.init(container: 'tabs', encryptionKey: key);
      box = OrcaSecureStorage(container: 'tabs');
      expect(box.read('a'), 2);
    });
  });

  for (final encrypted in [true, false]) {
    group(encrypted ? 'encrypted and compressed' : 'compressed only', () {
      const name = 'interrupted';
      final key = encrypted ? List<int>.filled(32, 3) : null;
      final data = {for (var i = 0; i < 5000; i++) 'key$i': 'value number $i'};
      Future<String> encoded({int cut = 0}) async {
        final bytes = await StorageCodec(StorageCodecConfig(keyBytes: key), compressAsync: gzipBytes)
            .encode(json.encode(data));
        expect(bytes[4] & 1, 1, reason: 'compressed');
        return 'OSS:${base64.encode(bytes.sublist(0, bytes.length - cut))}';
      }

      setUp(() => OrcaSecureStorage.deleteContainer(name));
      tearDown(() => OrcaSecureStorage.deleteContainer(name));

      // Safari, when the page is closed or reloaded while it opens.
      test('opening it is interrupted: init throws and nothing is replaced', () async {
        final value = await encoded();
        web.window.localStorage.setItem(name, value);
        await whileGunzipFails(() => expectLater(
            OrcaSecureStorage.init(container: name, encryptionKey: key), throwsA(anything)));
        expect(stored(name), value);
        expect(stored('$name.rejected'), isNull);

        await OrcaSecureStorage.init(container: name, encryptionKey: key);
        final box = OrcaSecureStorage(container: name);
        expect(box.read('key4999'), 'value number 4999');
        await box.close();
      });

      test('damaged: still set aside, and starts empty', () async {
        final value = await encoded(cut: 50);
        web.window.localStorage.setItem(name, value);
        await OrcaSecureStorage.init(container: name, encryptionKey: key);
        final box = OrcaSecureStorage(container: name);
        expect(box.getKeys<Iterable<String>>(), isEmpty);
        expect(stored('$name.rejected'), value);
        await box.close();
      });
    });
  }

  test('a large container is stored compressed, a small one is not', () async {
    final key = List<int>.filled(32, 3);
    await OrcaSecureStorage.deleteContainer('gz');
    Future<OrcaSecureStorage> open() async {
      await OrcaSecureStorage.init(container: 'gz', encryptionKey: key);
      return OrcaSecureStorage(container: 'gz');
    }

    int flags() => base64.decode(stored('gz')!.substring('OSS:'.length))[4];

    var box = await open();
    await box.write('a', 1);
    await box.flush();
    expect(flags() & 1, 0);

    // About 9 MB of JSON: over the 5 MB limit without compression.
    final rows = {
      for (var i = 0; i < 60000; i++)
        'invoice$i': {'id': i, 'customer': 'Customer ${i % 500}', 'note': 'سلام', 'total': i * 1.5,
          'currency': 'EUR', 'status': i.isEven ? 'paid' : 'open', 'created': '2026-12-26T00:00:00Z'}
    };
    final jsonLength = json.encode(rows).length;
    expect(jsonLength, greaterThan(8000000));
    await box.writeAll(rows);
    await box.flush();
    expect(flags() & 1, 1);
    expect(stored('gz')!.length, lessThan(jsonLength ~/ 4));
    await box.close();

    box = await open();
    expect(box.read('a'), 1);
    expect(box.read('invoice59999'), rows['invoice59999']);
    await box.erase();
    await box.close();
    await OrcaSecureStorage.deleteContainer('gz');
  });
}
