import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';
import 'package:orca_secure_storage/src/codec.dart';

import 'utils/temp_dir.dart';

const _password = 'p4ssw0rd';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('oss_io_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async =>
          call.method == 'getApplicationDocumentsDirectory' ? dir.path : null,
    );
  });
  tearDownAll(() => deleteTempDir(dir));

  File file(String name) => File('${dir.path}/$name');
  List<int> bytes(String name) => file(name).readAsBytesSync();
  bool isV2(String name) => isCurrentFormat(bytes(name));
  bool containsText(String name, String text) =>
      latin1.decode(bytes(name)).contains(text);

  /// Copies a container's current files (snapshot, backup, change log).
  void copyContainer(String from, String to) {
    for (final ext in ['.oss', '.ossbak', '.osslog']) {
      if (file('$from$ext').existsSync()) file('$from$ext').copySync('${dir.path}/$to$ext');
    }
  }

  /// Opens a fresh instance on a copy of [container]'s files, so the data
  /// really comes from disk.
  Future<OrcaSecureStorage> reopen(String container, String copy,
      {String? password = _password, bool migrateUnencrypted = false}) async {
    copyContainer(container, copy);
    await OrcaSecureStorage.init(
        container: copy, password: password, migrateUnencrypted: migrateUnencrypted);
    return OrcaSecureStorage(container: copy);
  }

  /// Waits until every write so far is on disk. `write()` queues its flush in
  /// a microtask, so let that run before queueing the marker behind it.
  Future<void> flushed(OrcaSecureStorage box) async {
    await Future<void>.delayed(Duration.zero);
    await box.queue.add<void>(() async {});
  }

  /// The 1.x key: PBKDF2-HMAC-SHA256, 1000 iterations, reversed password as
  /// salt, 128 bits.
  Future<List<int>> legacyKey(String password) async {
    final key = await Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 1000, bits: 128)
        .deriveKeyFromPassword(
            password: password, nonce: password.runes.toList().reversed.toList());
    return key.extractBytes();
  }

  test('single-key writes, removes and erase persist', () async {
    await OrcaSecureStorage.init(container: 'inc', password: _password);
    final box = OrcaSecureStorage(container: 'inc');
    for (var i = 0; i < 100; i++) {
      box.write('k$i', {'i': i, 'name': 'entry $i'});
    }
    await flushed(box);
    box.write('k5', 'changed');
    box.remove('k7');
    await flushed(box);

    var r = await reopen('inc', 'inc_r1');
    expect(r.getKeys<Iterable>().length, 99);
    expect(r.read('k5'), 'changed');
    expect(r.read('k7'), isNull);
    expect(r.read('k99'), {'i': 99, 'name': 'entry 99'});

    // Erase and write in one turn: they are saved together as one snapshot,
    // with no log. (A log would start the idle compaction, which rewrites
    // .oss and .ossbak while the checks below run, and the reopened copy
    // would fold it into a new snapshot through .tmp files in the
    // background.)
    box.erase().ignore();
    box.write('after', 1);
    await flushed(box);
    expect(file('inc.osslog').lengthSync(), StorageCodec.logHeaderLength);
    r = await reopen('inc', 'inc_r2');
    expect(r.getKeys<Iterable>().toList(), ['after']);

    expect(isV2('inc.oss'), isTrue);
    expect(containsText('inc.oss', 'entry'), isFalse);
    expect(bytes('inc.ossbak'), bytes('inc.oss'));
    expect(dir.listSync().where((f) => f.path.contains('/inc.') && f.path.endsWith('.tmp')),
        isEmpty);
  });

  test('save() persists values mutated in place', () async {
    await OrcaSecureStorage.init(container: 'mut', password: _password);
    final box = OrcaSecureStorage(container: 'mut');
    box.write('list', [1, 2]);
    await flushed(box);
    box.read<List>('list')!.add(3);
    await box.save();
    await flushed(box);
    expect((await reopen('mut', 'mut_r')).read('list'), [1, 2, 3]);
  });

  test('1.x .gs file is converted to .oss and left in place', () async {
    final legacy = await encodeLegacyDocument(
        await legacyKey(_password), json.encode({'balance': 1234.5, 'ok': true}));
    file('v1.gs').writeAsStringSync(legacy);
    file('v1.bak').writeAsStringSync(legacy);

    await OrcaSecureStorage.init(container: 'v1', password: _password);
    final box = OrcaSecureStorage(container: 'v1');
    expect(box.read('balance'), 1234.5);
    expect(isV2('v1.oss'), isTrue);
    expect(bytes('v1.ossbak'), bytes('v1.oss'));
    expect(file('v1.gs').readAsStringSync(), legacy);
    expect(file('v1.bak').readAsStringSync(), legacy);
    expect((await reopen('v1', 'v1_r')).read('ok'), true);
  });

  test('a corrupted .gs falls back to the legacy .bak', () async {
    final legacy = await encodeLegacyDocument(
        await legacyKey(_password), json.encode({'from': 'bak'}));
    file('v1b.gs').writeAsStringSync('ndj323e');
    file('v1b.bak').writeAsStringSync(legacy);
    await OrcaSecureStorage.init(container: 'v1b', password: _password);
    expect(OrcaSecureStorage(container: 'v1b').read('from'), 'bak');
    expect(isV2('v1b.oss'), isTrue);
  });

  test('default container converts the old GetSecureStorage.gs', () async {
    final legacy = await encodeLegacyDocument(
        await legacyKey(_password), json.encode({'old': 'default'}));
    file('GetSecureStorage.gs').writeAsStringSync(legacy);
    await OrcaSecureStorage.init(password: _password);
    expect(OrcaSecureStorage().read('old'), 'default');
    expect(isV2('OrcaSecureStorage.oss'), isTrue);
    expect(file('GetSecureStorage.gs').readAsStringSync(), legacy);
  });

  test('deleteContainer removes current and legacy files', () async {
    file('gone.gs').writeAsStringSync('{}');
    file('gone.oss').writeAsStringSync('x');
    file('gone.ossbak').writeAsStringSync('x');
    expect(await OrcaSecureStorage.hasContainer('gone'), isTrue);
    await OrcaSecureStorage.deleteContainer('gone');
    expect(await OrcaSecureStorage.hasContainer('gone'), isFalse);
  });

  for (final (name, encrypted) in [('wrong password', true), ('not encrypted', false)]) {
    test('1.x file refused ($name): init throws and writes nothing', () async {
      final box = encrypted ? 'v1wrong' : 'v1plain';
      const plain = '{"v":"kept"}';
      final legacy = encrypted
          ? await encodeLegacyDocument(await legacyKey(_password), plain)
          : plain;
      file('$box.gs').writeAsStringSync(legacy);
      file('$box.bak').writeAsStringSync(legacy);

      // Twice: the first failure must not change what the second one sees.
      for (var i = 0; i < 2; i++) {
        await expectLater(
            OrcaSecureStorage.init(
                container: box, password: encrypted ? 'wrong' : _password),
            throwsA(isA<LegacyFileRejectedException>()
                .having((e) => e.container, 'container', box)
                .having((e) => e.file, 'file', endsWith('$box.gs'))));
        final names = dir
            .listSync()
            .map((f) => f.uri.pathSegments.last)
            .where((n) => n.startsWith('$box.'));
        expect(names, unorderedEquals(['$box.gs', '$box.bak', '$box.osslock']));
        expect(file('$box.gs').readAsStringSync(), legacy);
        expect(file('$box.bak').readAsStringSync(), legacy);
      }

      // The right arguments still convert it.
      await OrcaSecureStorage.init(
          container: box, password: _password, migrateUnencrypted: !encrypted);
      expect(OrcaSecureStorage(container: box).read('v'), 'kept');
      expect(isV2('$box.oss'), isTrue);
    });
  }

  test('a refused .gs does not stop a readable .bak from being converted', () async {
    file('v1mix.gs').writeAsStringSync(
        await encodeLegacyDocument(await legacyKey('other'), '{"from":"gs"}'));
    file('v1mix.bak').writeAsStringSync(
        await encodeLegacyDocument(await legacyKey(_password), '{"from":"bak"}'));
    await OrcaSecureStorage.init(container: 'v1mix', password: _password);
    expect(OrcaSecureStorage(container: 'v1mix').read('from'), 'bak');
  });

  test('deleteContainer discards a refused 1.x file', () async {
    file('v1drop.gs').writeAsStringSync('{"v":1}');
    await expectLater(OrcaSecureStorage.init(container: 'v1drop', password: _password),
        throwsA(isA<LegacyFileRejectedException>()));
    await OrcaSecureStorage.deleteContainer('v1drop');
    await OrcaSecureStorage.init(container: 'v1drop', password: _password);
    expect(OrcaSecureStorage(container: 'v1drop').getKeys<Iterable<String>>(), isEmpty);
  });

  test('migrateUnencrypted loads a plain .gs file and encrypts it', () async {
    file('legacy.gs').writeAsStringSync(json.encode({'kept': 'yes'}));
    await OrcaSecureStorage.init(
        container: 'legacy', password: _password, migrateUnencrypted: true);
    expect(OrcaSecureStorage(container: 'legacy').read('kept'), 'yes');
    expect(isV2('legacy.oss'), isTrue);
    expect(containsText('legacy.oss', 'kept'), isFalse);
    expect((await reopen('legacy', 'legacy_r')).read('kept'), 'yes');
  });

  test('unencrypted .oss file is rejected and kept aside', () async {
    await OrcaSecureStorage.init(container: 'nopw_src');
    final src = OrcaSecureStorage(container: 'nopw_src');
    src.write('injected', true);
    await flushed(src);
    copyContainer('nopw_src', 'swap');

    await OrcaSecureStorage.init(container: 'swap', password: _password);
    expect(OrcaSecureStorage(container: 'swap').read('injected'), isNull);
    expect(file('swap.oss.rejected').existsSync(), isTrue);
  });

  test('corrupted main file recovers from backup', () async {
    await OrcaSecureStorage.init(container: 'corrupt', password: _password);
    final box = OrcaSecureStorage(container: 'corrupt');
    box.write('a', 'abc');
    await flushed(box);

    copyContainer('corrupt', 'corrupt_r');
    file('corrupt_r.oss').writeAsStringSync('ndj323e');
    await OrcaSecureStorage.init(container: 'corrupt_r', password: _password);
    expect(OrcaSecureStorage(container: 'corrupt_r').read('a'), 'abc');
    // The main file was rewritten from the backup.
    expect(isV2('corrupt_r.oss'), isTrue);
  });

  test('wrong password keeps the encrypted file aside', () async {
    await OrcaSecureStorage.init(container: 'pw', password: _password);
    final box = OrcaSecureStorage(container: 'pw');
    box.write('secret', 1);
    await flushed(box);
    final original = bytes('pw.oss');

    final r = await reopen('pw', 'pw_r', password: 'wrong');
    expect(r.read('secret'), isNull);
    expect(bytes('pw_r.oss.rejected'), original);
  });

  test('password container converts to an encryption key', () async {
    final key = OrcaSecureStorage.generateKey();
    await OrcaSecureStorage.init(container: 'pk', password: _password);
    final box = OrcaSecureStorage(container: 'pk');
    box.write('ledger', [1, 2, 3]);
    await flushed(box);

    // Key alone cannot open a password file: kept aside, starts empty.
    copyContainer('pk', 'pk_keyonly');
    await OrcaSecureStorage.init(container: 'pk_keyonly', encryptionKey: key);
    expect(OrcaSecureStorage(container: 'pk_keyonly').read('ledger'), isNull);
    expect(file('pk_keyonly.oss.rejected').existsSync(), isTrue);

    // Password + key: read with the password, rewritten with the key.
    copyContainer('pk', 'pk_both');
    await OrcaSecureStorage.init(container: 'pk_both', password: _password, encryptionKey: key);
    expect(OrcaSecureStorage(container: 'pk_both').read('ledger'), [1, 2, 3]);
    expect(bytes('pk_both.oss')[5], 2, reason: 'now a raw-key file');

    // From now on the key alone is enough.
    copyContainer('pk_both', 'pk_after');
    await OrcaSecureStorage.init(container: 'pk_after', encryptionKey: key);
    expect(OrcaSecureStorage(container: 'pk_after').read('ledger'), [1, 2, 3]);
  });

  test('1.x .gs file converts straight to an encryption key', () async {
    final key = OrcaSecureStorage.generateKey();
    final legacy = await encodeLegacyDocument(
        await legacyKey(_password), json.encode({'v': 'one'}));
    file('v1k.gs').writeAsStringSync(legacy);
    await OrcaSecureStorage.init(container: 'v1k', password: _password, encryptionKey: key);
    expect(OrcaSecureStorage(container: 'v1k').read('v'), 'one');
    expect(bytes('v1k.oss')[5], 2);
  });

  test('1.x file with a key but no password: init throws and writes nothing', () async {
    final key = OrcaSecureStorage.generateKey();
    final legacy = await encodeLegacyDocument(
        await legacyKey(_password), json.encode({'v': 'kept'}));
    file('v1nopw.gs').writeAsStringSync(legacy);
    file('v1nopw.bak').writeAsStringSync(legacy);

    await expectLater(
        OrcaSecureStorage.init(container: 'v1nopw', encryptionKey: key),
        throwsA(isA<LegacyPasswordRequiredException>()
            .having((e) => e.container, 'container', 'v1nopw')
            .having((e) => e.file, 'file', endsWith('v1nopw.gs'))));
    for (final ext in ['.oss', '.ossbak', '.osslog']) {
      expect(file('v1nopw$ext').existsSync(), isFalse, reason: '$ext written');
    }
    expect(file('v1nopw.gs').readAsStringSync(), legacy);
    expect(file('v1nopw.bak').readAsStringSync(), legacy);

    // Not left open: the same container opens with the password and converts.
    await OrcaSecureStorage.init(container: 'v1nopw', password: _password, encryptionKey: key);
    expect(OrcaSecureStorage(container: 'v1nopw').read('v'), 'kept');
    expect(bytes('v1nopw.oss')[5], 2);
  });

  test('1.x file without password or key: init throws and writes nothing', () async {
    final legacy = await encodeLegacyDocument(
        await legacyKey(_password), json.encode({'v': 1}));
    file('v1none.gs').writeAsStringSync(legacy);
    await expectLater(OrcaSecureStorage.init(container: 'v1none'),
        throwsA(isA<LegacyPasswordRequiredException>()));
    expect(file('v1none.oss').existsSync(), isFalse);
    expect(file('v1none.gs').readAsStringSync(), legacy);

    // deleteContainer discards the 1.x data on purpose; then it opens empty.
    await OrcaSecureStorage.deleteContainer('v1none');
    await OrcaSecureStorage.init(container: 'v1none');
    expect(OrcaSecureStorage(container: 'v1none').getKeys<Iterable<String>>(), isEmpty);
  });

  test('a current file wins over a 1.x file even without the password', () async {
    final key = OrcaSecureStorage.generateKey();
    await OrcaSecureStorage.init(container: 'v1cur', encryptionKey: key);
    final box = OrcaSecureStorage(container: 'v1cur');
    box.write('new', true);
    await box.flush();
    file('v1cur.gs').writeAsStringSync(await encodeLegacyDocument(
        await legacyKey(_password), json.encode({'old': true})));
    copyContainer('v1cur', 'v1cur_r');
    file('v1cur.gs').copySync('${dir.path}/v1cur_r.gs');
    await OrcaSecureStorage.init(container: 'v1cur_r', encryptionKey: key);
    expect(OrcaSecureStorage(container: 'v1cur_r').read('new'), true);
  });

  test('flush() waits until writes are saved', () async {
    await OrcaSecureStorage.init(container: 'fl', password: _password);
    final box = OrcaSecureStorage(container: 'fl');
    box.write('a', 1);
    box.write('b', [2]);
    await box.flush();
    final r = await reopen('fl', 'fl_r');
    expect(r.read('a'), 1);
    expect(r.read('b'), [2]);
  });

  test('a value that cannot be encoded is refused by write()', () async {
    await OrcaSecureStorage.init(container: 'ferr', password: _password);
    final box = OrcaSecureStorage(container: 'ferr');
    box.write('good', 'yes');
    expect(() => box.write('bad', Object()),
        throwsA(isA<JsonUnsupportedObjectError>()));
    expect(() => box.writeInMemory('bad', Object()),
        throwsA(isA<JsonUnsupportedObjectError>()));
    expect(box.read('bad'), isNull, reason: 'nothing is stored');

    box.write('after', 2); // the bad key does not block later saves
    await box.flush();
    final r = await reopen('ferr', 'ferr_r');
    expect(r.read('good'), 'yes');
    expect(r.read('after'), 2);
    expect(r.read('bad'), isNull);
  });

  test('objects are saved through toJson', () async {
    await OrcaSecureStorage.init(container: 'tojson', password: _password);
    final box = OrcaSecureStorage(container: 'tojson');
    box.write('model', _Model(7));
    await box.flush();
    expect((await reopen('tojson', 'tojson_r')).read('model'), {'id': 7});
  });

  test('flush() retries a failed save and reports it', () async {
    await OrcaSecureStorage.init(container: 'retry', password: _password);
    final box = OrcaSecureStorage(container: 'retry');
    final list = <Object>[1];
    box.write('list', list);
    await box.flush();
    // Changed in place to something that cannot be encoded: save() fails.
    list.add(Object());
    await box.save();
    await expectLater(box.flush(), throwsA(isA<JsonUnsupportedObjectError>()));
    await expectLater(box.flush(), throwsA(isA<JsonUnsupportedObjectError>()),
        reason: 'still not saved, so flush() keeps failing');

    list
      ..removeLast()
      ..add(2); // fixed in place
    await box.flush(); // retried without a new write
    expect((await reopen('retry', 'retry_r')).read('list'), [1, 2]);
  });

  test('an open container with different arguments throws', () async {
    final key = OrcaSecureStorage.generateKey();
    await OrcaSecureStorage.init(container: 'args', password: _password);
    expect(() => OrcaSecureStorage(container: 'args', password: 'other'),
        throwsStateError);
    expect(() => OrcaSecureStorage(container: 'args', encryptionKey: key),
        throwsStateError);
    expect(() => OrcaSecureStorage(container: 'args', migrateUnencrypted: true),
        throwsStateError);
    expect(OrcaSecureStorage(container: 'args'),
        same(OrcaSecureStorage(container: 'args', password: _password)));
  });

  test('earlier rejected copies are kept; deleteContainer removes them', () async {
    await OrcaSecureStorage.init(container: 'rej', password: _password);
    final box = OrcaSecureStorage(container: 'rej');
    box.write('secret', 1);
    await box.flush();
    final original = bytes('rej.oss');
    file('rej_r.oss.rejected').writeAsStringSync('older copy');

    await reopen('rej', 'rej_r', password: 'wrong');
    expect(file('rej_r.oss.rejected').readAsStringSync(), 'older copy');
    expect(bytes('rej_r.oss.rejected.2'), original);

    await OrcaSecureStorage.deleteContainer('rej_r');
    expect(file('rej_r.oss.rejected').existsSync(), isFalse);
    expect(file('rej_r.oss.rejected.2').existsSync(), isFalse);
  });

  test('a rejected file identical to a kept copy is not copied again', () async {
    await OrcaSecureStorage.init(container: 'dup', password: _password);
    final box = OrcaSecureStorage(container: 'dup');
    box.write('secret', 1);
    await box.flush();
    final original = bytes('dup.oss');
    file('dup_r.oss.rejected').writeAsBytesSync(original);
    file('dup_r.oss.rejected').setLastModifiedSync(DateTime(2020));

    await reopen('dup', 'dup_r', password: 'wrong');
    expect(bytes('dup_r.oss.rejected'), original);
    expect(file('dup_r.oss.rejected.2').existsSync(), isFalse);
    // Its time is refreshed, so it is kept for the full retention again.
    expect(file('dup_r.oss.rejected').lastModifiedSync().year, DateTime.now().year);
    // The backup had the same bytes as the main file: no extra copy.
    expect(file('dup_r.ossbak.rejected').existsSync(), isFalse);
  });

  test('an unreadable backup that differs from the main file is kept aside', () async {
    await OrcaSecureStorage.init(container: 'bk', password: _password);
    final box = OrcaSecureStorage(container: 'bk');
    box.write('v', 1);
    await box.flush();
    await OrcaSecureStorage.init(container: 'bk_other', password: _password);
    final other = OrcaSecureStorage(container: 'bk_other');
    other.write('v', 2);
    await other.flush();
    final older = bytes('bk_other.oss');

    // A backup that differs from the main file: both are kept.
    copyContainer('bk', 'bk_r');
    file('bk_r.ossbak').writeAsBytesSync(older);
    await OrcaSecureStorage.init(container: 'bk_r', password: 'wrong');
    expect(bytes('bk_r.ossbak.rejected'), older);
    expect(file('bk_r.oss.rejected').existsSync(), isTrue);

    copyContainer('bk', 'bk_nomain');
    file('bk_nomain.oss').deleteSync();
    await OrcaSecureStorage.init(container: 'bk_nomain', password: 'wrong');
    expect(file('bk_nomain.ossbak.rejected').existsSync(), isTrue);

    await OrcaSecureStorage.deleteContainer('bk_r');
    expect(file('bk_r.ossbak.rejected').existsSync(), isFalse);
  });

  test('when all rejected names are taken, the newest copy is replaced', () async {
    await OrcaSecureStorage.init(container: 'full', password: _password);
    final box = OrcaSecureStorage(container: 'full');
    box.write('secret', 1);
    await box.flush();
    final original = bytes('full.oss');
    final names = ['full_r.oss.rejected', for (var i = 2; i <= 5; i++) 'full_r.oss.rejected.$i'];
    for (var i = 0; i < names.length; i++) {
      file(names[i]).writeAsStringSync('copy $i');
      file(names[i]).setLastModifiedSync(DateTime.now().subtract(Duration(days: 10 - i)));
    }

    await reopen('full', 'full_r', password: 'wrong');
    for (var i = 0; i < 4; i++) {
      expect(file(names[i]).readAsStringSync(), 'copy $i');
    }
    expect(bytes(names[4]), original);
  });

  test('rejected copies older than the retention are deleted on open', () async {
    final old = file('exp.oss.rejected')..writeAsStringSync('old');
    old.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 31)));
    final oldLog = file('exp.osslog.rejected.3')..writeAsStringSync('old log');
    oldLog.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 40)));
    final recent = file('exp.ossbak.rejected')..writeAsStringSync('recent');
    recent.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 29)));

    await OrcaSecureStorage.init(container: 'exp', password: _password);
    expect(old.existsSync(), isFalse);
    expect(oldLog.existsSync(), isFalse);
    expect(recent.readAsStringSync(), 'recent');
  });

  test('encryptionKey must be 32 bytes', () {
    expect(() => OrcaSecureStorage(container: 'badkey', encryptionKey: [1, 2, 3]),
        throwsArgumentError);
  });

  test('container without password is a compressed .oss file', () async {
    await OrcaSecureStorage.init(container: 'nopw');
    final box = OrcaSecureStorage(container: 'nopw');
    box.write('x', [1, 'two']);
    await flushed(box);
    expect(isV2('nopw.oss'), isTrue);
    expect((await reopen('nopw', 'nopw_r', password: null)).read('x'), [1, 'two']);
  });

  test('values are decoded when first read, and saved correctly either way', () async {
    await OrcaSecureStorage.init(container: 'lazy', password: _password);
    final box = OrcaSecureStorage(container: 'lazy');
    box.write('a', {'list': [1, 2]});
    box.write('b', {'n': 2});
    box.write('c', 'three');
    await box.flush();

    final r = await reopen('lazy', 'lazy_r');
    expect(r.getKeys<Iterable<String>>().toList(), ['a', 'b', 'c']);
    final a = r.read<Map<String, dynamic>>('a')!;
    expect(a, {'list': [1, 2]});
    expect(r.read('a'), same(a), reason: 'later reads return the decoded object');

    // An in-place change to a read value is saved by save(); the values
    // never read ('b', 'c') are saved from their stored text.
    (a['list'] as List).add(3);
    r.remove('c');
    await r.save();
    await r.flush();
    final r2 = await reopen('lazy_r', 'lazy_r2');
    expect(r2.read('a'), {'list': [1, 2, 3]});
    expect(r2.read('b'), {'n': 2});
    expect(r2.read('c'), isNull);
    expect(r2.getKeys<Iterable<String>>().toList(), ['a', 'b']);

    // Whole-map access never hands out undecoded values.
    final r3 = await reopen('lazy_r', 'lazy_r3');
    expect(r3.getValues<Iterable>().toList(), [{'list': [1, 2, 3]}, {'n': 2}]);
    final r4 = await reopen('lazy_r', 'lazy_r4');
    expect(r4.listenable.value, {'a': {'list': [1, 2, 3]}, 'b': {'n': 2}});
  });

  test('writeAll keeps values as text, saves them together, refuses a bad batch', () async {
    await OrcaSecureStorage.init(container: 'wall', password: _password);
    final box = OrcaSecureStorage(container: 'wall');
    final record = {'id': 1, 'tags': ['a']};
    await box.writeAll({'r1': record, 'r2': {'id': 2}, 'n': 3});
    final r1 = box.read<Map<String, dynamic>>('r1');
    expect(r1, record);
    expect(identical(r1, record), isFalse, reason: 'stored as text, read decodes');
    expect(box.read('r1'), same(r1), reason: 'decoded once, then kept');

    expect(() => box.writeAll({'ok': 1, 'bad': Object()}),
        throwsA(isA<JsonUnsupportedObjectError>()));
    expect(box.read('ok'), isNull, reason: 'nothing of a refused batch is stored');

    await box.flush();
    final copy = await reopen('wall', 'wall_r');
    expect(copy.read('r1'), record);
    expect(copy.read('r2'), {'id': 2});
    expect(copy.read('n'), 3);
    expect(copy.getKeys<Iterable<String>>().toList(), ['r1', 'r2', 'n']);
  });

  test('keepWrittenObjects: false keeps written values as text', () async {
    await OrcaSecureStorage.init(
        container: 'text', password: _password, keepWrittenObjects: false);
    final box = OrcaSecureStorage(container: 'text');
    final value = {'list': [1, 2]};
    box.write('v', value);
    expect(box.read('v'), value);
    expect(identical(box.read('v'), value), isFalse);
    // A change made in place to the written object is not stored.
    (value['list'] as List).add(3);
    await box.save();
    await box.flush();
    expect((await reopen('text', 'text_r')).read('v'), {'list': [1, 2]});

    expect(() => OrcaSecureStorage(container: 'text', keepWrittenObjects: true),
        throwsStateError);
    expect(OrcaSecureStorage(container: 'text', keepWrittenObjects: false), same(box));
  });

  test('Durability.os appends to the log and reopens the same data', () async {
    await OrcaSecureStorage.init(container: 'dur', password: _password, durability: Durability.os);
    final box = OrcaSecureStorage(container: 'dur');
    box.write('first', 1);
    await box.flush();
    final logBefore = file('dur.osslog').lengthSync();
    box.write('second', {'n': 2});
    await box.flush();
    // Saved as a log record (not fsynced), not by rewriting the snapshot.
    expect(file('dur.osslog').lengthSync(), greaterThan(logBefore));
    final copy = await reopen('dur', 'dur_r');
    expect(copy.read('first'), 1);
    expect(copy.read('second'), {'n': 2});

    expect(() => OrcaSecureStorage(container: 'dur', durability: Durability.fsync),
        throwsStateError);
    expect(OrcaSecureStorage(container: 'dur', durability: Durability.os), same(box));
    expect(OrcaSecureStorage(container: 'dur'), same(box));
  });

  test('a save too large for the log is written as a snapshot', () async {
    await OrcaSecureStorage.init(container: 'bulk', password: _password);
    final box = OrcaSecureStorage(container: 'bulk');
    box.write('small', 1);
    await box.flush();
    final logBefore = file('bulk.osslog').lengthSync();
    for (var i = 0; i < 2000; i++) {
      box.writeInMemory('k$i', 'value $i ' * 10); // ~200 KB in one save
    }
    await box.flush();
    expect(file('bulk.osslog').lengthSync(), lessThanOrEqualTo(logBefore));
    final copy = await reopen('bulk', 'bulk_r');
    expect(copy.read('small'), 1);
    expect(copy.read('k1999'), 'value 1999 ' * 10);
  });

  test('a burst of awaited writes does not block the event loop', () async {
    // Each awaited write used to queue its own save; the thousands of empty
    // saves left after the loop then ran back to back (~200 ms freeze).
    await OrcaSecureStorage.init(container: 'burst');
    final box = OrcaSecureStorage(container: 'burst');
    final clock = Stopwatch()..start();
    var last = 0, maxGap = 0;
    final ticker = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final now = clock.elapsedMilliseconds;
      maxGap = max(maxGap, now - last);
      last = now;
    });
    for (var i = 0; i < 10000; i++) {
      await box.write('k$i', 'value $i');
      if ((i + 1) % 50 == 0) await Future<void>.delayed(Duration.zero);
    }
    await box.flush();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    ticker.cancel();
    expect(maxGap, lessThan(100));

    final copy = await reopen('burst', 'burst_r', password: null);
    expect(copy.getKeys<Iterable<String>>().length, 10000);
    expect(copy.read('k9999'), 'value 9999');
  });
}

class _Model {
  _Model(this.id);
  final int id;
  Map<String, dynamic> toJson() => {'id': id};
}
