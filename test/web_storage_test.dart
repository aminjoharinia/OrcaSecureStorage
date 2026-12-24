@TestOn('browser')
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:orca_secure_storage/src/codec.dart';
import 'package:web/web.dart' as web;

// flutter test --platform chrome test/web_storage_test.dart
// flutter test --platform chrome --wasm test/web_storage_test.dart (Wasm)
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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
}
