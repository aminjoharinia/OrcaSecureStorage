import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';

import 'utils/temp_dir.dart';
import 'utils/wait_for.dart';

// Files that cannot be read or written for a while, listeners that write or
// throw, and containers used without their key.

final _key = List<int>.generate(32, (i) => i * 5 + 2);
const _limit = Duration(seconds: 10); // for a save that must not hang

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('oss_failure_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => call.method == 'getApplicationDocumentsDirectory' ? dir.path : null,
    );
  });
  tearDownAll(() => deleteTempDir(dir));

  File file(String name) => File('${dir.path}/$name');

  // Every file is written through '<name>.tmp': a folder with that name makes
  // writing it fail, like a full disk, until the folder is deleted.
  Directory block(String name) => Directory('${dir.path}/$name.tmp')..createSync();

  Future<OrcaSecureStorage> open(String c) async {
    await OrcaSecureStorage.init(container: c, encryptionKey: _key);
    return OrcaSecureStorage(container: c);
  }

  /// The log of [c] has been folded into its snapshot, leaving its header.
  Future<void> folded(String c) => waitFor(
      'the log of $c to be folded', () => file('$c.osslog').lengthSync() == 21);

  /// The snapshot of [c] is no longer [before].
  Future<void> newSnapshot(String c, List<int> before) => waitFor(
      'a new snapshot of $c', () => !listEquals(file('$c.oss').readAsBytesSync(), before));

  /// A closed container holding token = abc, in its snapshot (an empty log).
  Future<void> stored(String c) async {
    final box = await open(c);
    box.write('token', 'abc');
    await box.flush();
    await folded(c);
    await box.close();
  }

  Future<Object?> reopenedValue(OrcaSecureStorage box, String c, String key) async {
    await box.close();
    final again = await open(c);
    final value = again.read(key);
    await again.close();
    return value;
  }

  group('a temporary file error while opening', () {
    test('unreadable files: init throws, nothing is replaced, a retry works', () async {
      await stored('unreadable');
      final files = [file('unreadable.oss').path, file('unreadable.ossbak').path];
      Process.runSync('chmod', ['000', ...files]);
      await expectLater(open('unreadable'), throwsA(isA<FileSystemException>()));
      Process.runSync('chmod', ['600', ...files]);
      final box = await open('unreadable');
      expect(box.read('token'), 'abc');
      await box.close();
    }, skip: Platform.isWindows ? 'needs chmod' : false);

    test('only the main file unreadable: the backup is used if it is as new', () async {
      await stored('main_only');
      Process.runSync('chmod', ['000', file('main_only.oss').path]);
      final box = await open('main_only');
      expect(box.read('token'), 'abc');
      await box.close();

      // A log that belongs to another snapshot: the backup may be older.
      await stored('main_newer');
      await stored('other');
      file('other.osslog').copySync(file('main_newer.osslog').path);
      Process.runSync('chmod', ['000', file('main_newer.oss').path]);
      await expectLater(open('main_newer'), throwsA(isA<FileSystemException>()));
      Process.runSync('chmod', ['600', file('main_newer.oss').path]);
      final again = await open('main_newer');
      expect(again.read('token'), 'abc');
      await again.close();
    }, skip: Platform.isWindows ? 'needs chmod' : false);

    test('the log cannot be written: the data is there, flush reports it', () async {
      await stored('nolog');
      final blocked = block('nolog.osslog');
      final box = await open('nolog');
      expect(box.read('token'), 'abc');
      box.write('b', 1);
      await expectLater(box.flush().timeout(_limit), throwsException);
      blocked.deleteSync();
      await box.flush().timeout(_limit);
      expect(await reopenedValue(box, 'nolog', 'b'), 1);
    });

    test('a 1.x file that cannot be converted now is converted later', () async {
      file('conv.gs').writeAsStringSync('{"old":"yes"}');
      final blocked = block('conv.oss');
      Future<bool> init() => OrcaSecureStorage.init(
          container: 'conv', encryptionKey: _key, migrateUnencrypted: true);
      await expectLater(init(), throwsA(isA<FileSystemException>()));
      blocked.deleteSync();
      await init();
      final box = OrcaSecureStorage(container: 'conv');
      expect(box.read('old'), 'yes');
      await box.close();
    });
  });

  test('a failed snapshot right after opening does not stop later saves', () async {
    final first = await open('after_load');
    first.write('one', 1);
    await first.flush();
    await first.close(); // leaves a change in the log, folded on the next open
    final blocked = block('after_load.oss');
    final box = await open('after_load');
    expect(box.read('one'), 1);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    blocked.deleteSync();
    box.write('two', 2);
    await box.flush().timeout(_limit);
    expect(await reopenedValue(box, 'after_load', 'two'), 2);
  });

  test('a save confirmed after a failed backup survives a crash', () async {
    final box = await open('backup_fail');
    await box.flush();
    final blocked = block('backup_fail.ossbak');
    final before = file('backup_fail.oss').readAsBytesSync();
    box.write('two', 2);
    await box.flush();
    await newSnapshot('backup_fail', before); // written, its backup not
    await Future<void>.delayed(const Duration(milliseconds: 100));
    blocked.deleteSync();
    box.write('three', 3);
    await box.flush();
    // The app is killed here.
    for (final ext in ['.oss', '.ossbak', '.osslog']) {
      file('backup_fail$ext').copySync(file('crashed$ext').path);
    }
    final crashed = await open('crashed');
    expect(crashed.read('two'), 2);
    expect(crashed.read('three'), 3);
    await crashed.close();
    await box.close();
  });

  for (final ext in ['.oss', '.ossbak', '.osslog']) {
    test('a fold that failed on $ext is tried again without another write', () async {
      final c = 'refold_${ext.substring(1)}';
      final box = await open(c);
      box.write('a', 1);
      await box.flush();
      final blocked = block('$c$ext');
      await Future<void>.delayed(const Duration(milliseconds: 800)); // it fails
      expect(file('$c.osslog').lengthSync(), greaterThan(21));
      blocked.deleteSync();
      await folded(c);
      expect(file('$c.ossbak').readAsBytesSync(), file('$c.oss').readAsBytesSync());
      expect(await reopenedValue(box, c, 'a'), 1);
    });
  }

  test('Windows: a save waits for a file that is open for a moment', () async {
    final box = await open('win_open');
    // Without sharing "delete", so it cannot be replaced until it is closed.
    final other = file('win_open.oss').openSync();
    final saved = box.write('big', 'x' * 200000).then((_) => box.flush());
    await Future<void>.delayed(const Duration(milliseconds: 150));
    other.closeSync();
    await saved;
    expect(await reopenedValue(box, 'win_open', 'big'), 'x' * 200000);
  }, skip: Platform.isWindows ? false : 'other systems replace open files');

  group('listeners', () {
    test('a listener that corrects the value: the correction is saved', () async {
      final box = await open('l_same');
      box.listenKey('name', (v) {
        if (v == ' Sara ') box.write('name', 'Sara');
      });
      box.write('name', ' Sara ');
      expect(box.read('name'), 'Sara');
      expect(await reopenedValue(box, 'l_same', 'name'), 'Sara');
    });

    test('a listener that throws: the changes are saved without another write', () async {
      final box = await open('l_throw');
      box.write('gone', 1);
      await box.flush();
      final before = file('l_throw.oss').readAsBytesSync();
      box.listen(() => throw StateError('listener'));
      expect(() => box.write('a', 1), throwsStateError);
      expect(() => box.remove('gone'), throwsStateError);
      expect(() => box.writeAll({'b': 2, 'c': 3}), throwsStateError);
      // Not flush() or close(): the save must have been scheduled.
      await newSnapshot('l_throw', before);
      await folded('l_throw');
      for (final ext in ['.oss', '.ossbak', '.osslog']) {
        file('l_throw$ext').copySync(file('l_throw_copy$ext').path);
      }
      final copy = await open('l_throw_copy');
      expect([for (final k in ['a', 'b', 'c', 'gone']) copy.read(k)], [1, 2, 3, null]);
      await copy.close();
      await box.close();
    });

    test('a listener that writes during erase: its value is saved', () async {
      final box = await open('l_erase');
      box.write('x', 1);
      await box.flush();
      box.listen(() {
        if (!box.containsKey('theme')) box.write('theme', 'light');
      });
      await box.erase();
      expect(await reopenedValue(box, 'l_erase', 'theme'), 'light');
    });

    test('a listener that changes a later key of a writeAll: its value stays', () async {
      final box = await open('l_all');
      final heard = <Object?>[];
      box.listenKey('b', heard.add);
      box.listenKey('a', (_) => box.write('b', 'listener'));
      await box.writeAll({'a': 1, 'b': 'batch'});
      expect(box.read('b'), 'listener');
      expect(heard, ['listener']);
      expect(await reopenedValue(box, 'l_all', 'b'), 'listener');
    });
  });

  group('an encrypted container without its key', () {
    test('after close(), OrcaSecureStorage() throws instead of opening it', () async {
      await stored('nokey');
      expect(() => OrcaSecureStorage(container: 'nokey'), throwsStateError);
      final box = await open('nokey');
      expect(box.read('token'), 'abc');
      await box.close();

      // Deleted (a logout): a late write must not start a plain one.
      await OrcaSecureStorage.deleteContainer('nokey');
      expect(() => OrcaSecureStorage(container: 'nokey').write('a', 1), throwsStateError);
      // Asking for an unencrypted one with init still works.
      await OrcaSecureStorage.init(container: 'nokey');
      await OrcaSecureStorage(container: 'nokey').close();
    });

    test('init and the constructor refuse the file and leave it as it is', () async {
      await stored('nokey2');
      final before = file('nokey2.oss').readAsBytesSync();
      await expectLater(OrcaSecureStorage.init(container: 'nokey2'), throwsStateError);
      // Not opened before in this run, as far as the constructor knows.
      for (final ext in ['.oss', '.ossbak', '.osslog']) {
        file('nokey2$ext').copySync(file('nokey3$ext').path);
      }
      await expectLater(OrcaSecureStorage(container: 'nokey3').initStorage, throwsStateError);
      expect(file('nokey2.oss').readAsBytesSync(), before);
      expect(file('nokey3.oss').readAsBytesSync(), before);
      expect(file('nokey3.oss.rejected').existsSync(), isFalse);
      final box = await open('nokey3');
      expect(box.read('token'), 'abc');
      await box.close();
    });
  });

  test('a lock file that cannot be opened for a while: init can be retried', () async {
    await stored('locked');
    final lock = file('locked.osslock').path;
    Process.runSync('chmod', ['000', lock]);
    await expectLater(open('locked'), throwsA(isA<FileSystemException>()));
    Process.runSync('chmod', ['600', lock]);
    final box = await open('locked');
    expect(box.read('token'), 'abc');
    await box.close();
  }, skip: Platform.isWindows ? 'needs chmod' : false);

  group('a value changed in place to something JSON cannot hold', () {
    test('the other keys are saved, it stays as last written, flush reports it', () async {
      final box = await open('bad');
      final map = <String, dynamic>{'n': 1};
      await box.write('map', map);
      await box.write('gone', 1);
      await box.flush();
      map['bad'] = Object();
      await box.save();
      await box.write('other', 5);
      await box.remove('gone');
      await expectLater(box.flush(), throwsA(isA<JsonUnsupportedObjectError>()));
      await expectLater(box.flush(), throwsA(isA<JsonUnsupportedObjectError>()),
          reason: 'still not saved');

      // What is on disk now, as after a crash.
      for (final ext in ['oss', 'ossbak', 'osslog']) {
        file('bad.$ext').copySync(file('bad_copy.$ext').path);
      }
      final copy = await open('bad_copy');
      expect(copy.listenable.value, {'map': {'n': 1}, 'other': 5});
      await copy.close();

      map['bad'] = 'fine now';
      await box.flush();
      expect(await reopenedValue(box, 'bad', 'map'), {'n': 1, 'bad': 'fine now'});
    });

    test('initialData that cannot be stored: init throws and stores nothing', () async {
      final box = OrcaSecureStorage(
          container: 'bad_initial', encryptionKey: _key, initialData: {'a': 1, 'b': Object()});
      await expectLater(box.initStorage, throwsA(isA<JsonUnsupportedObjectError>()));
      expect(file('bad_initial.oss').existsSync(), isFalse);
    });
  });

  test('deleteContainer removes the .tmp files a crash leaves behind', () async {
    await stored('leftover');
    final left = [for (final e in ['oss', 'ossbak', 'osslog']) file('leftover.$e.tmp')];
    for (final f in left) {
      f.writeAsStringSync('data');
    }
    await OrcaSecureStorage.deleteContainer('leftover');
    expect(left.where((f) => f.existsSync()), isEmpty);
  });

  group('init while the container is closing', () {
    test('waits, then opens it again', () async {
      final old = await open('reopen');
      old.write('a', 1);
      final closing = old.close();
      final key = List.of(_key);
      final opening = [
        OrcaSecureStorage.init(container: 'reopen', encryptionKey: key),
        OrcaSecureStorage.init(container: 'reopen', encryptionKey: _key),
      ];
      key.fillRange(0, key.length, 0); // init has its own copy
      await Future.wait([closing, ...opening]);
      final box = OrcaSecureStorage(container: 'reopen');
      expect(box, isNot(same(old)));
      expect(box.read('a'), 1);
      box.write('b', 2);
      expect(await reopenedValue(box, 'reopen', 'b'), 2);
    });

    test('goes on with the open container if closing fails', () async {
      final box = await open('stays');
      final map = <String, dynamic>{};
      await box.write('map', map);
      map['bad'] = Object();
      box.save();
      final closing =
          expectLater(box.close(), throwsA(isA<JsonUnsupportedObjectError>()));
      expect(await OrcaSecureStorage.init(container: 'stays', encryptionKey: _key), isTrue);
      await closing;
      expect(OrcaSecureStorage(container: 'stays'), same(box));
      map.remove('bad');
      await box.write('a', 1);
      await box.close();
    });
  });

  group('the constructor with a path while the container is closing', () {
    OrcaSecureStorage at(String c, {List<int>? key, String? path}) =>
        OrcaSecureStorage(container: c, path: path ?? dir.path, encryptionKey: key);

    test('returns a new instance that waits, then opens', () async {
      final old = at('path', key: _key);
      await old.initStorage;
      old.write('a', 1);
      final closing = old.close();
      final key = List.of(_key);
      final box = at('path', key: key);
      key.fillRange(0, key.length, 0); // it has its own copy
      expect(box, isNot(same(old)));
      expect(at('path', key: _key), same(box));
      expect(() => box.write('early', 1), throwsStateError);
      await box.initStorage;
      await closing;
      expect(box.read('a'), 1);
      await box.write('b', 2);
      await box.close();
      final again = at('path', key: _key);
      await again.initStorage;
      expect(again.listenable.value, {'a': 1, 'b': 2});
      await again.close();
    });

    test('can open it in another folder', () async {
      final old = at('moved', key: _key);
      await old.initStorage;
      await old.write('a', 1);
      final closing = old.close();
      final box = at('moved', key: _key, path: '${dir.path}/other');
      await box.initStorage;
      await closing;
      expect(box.containsKey('a'), isFalse);
      await box.close();
    });

    test('without the key of an encrypted container: never opens it unencrypted', () async {
      final old = at('nokey', key: _key);
      await old.initStorage;
      final closing = old.close();
      expect(at('nokey'), same(old));
      await closing;
      expect(() => at('nokey'), throwsStateError);
    });

    test('if closing fails, initStorage throws and the old instance stays open', () async {
      final old = at('path_stays', key: _key);
      await old.initStorage;
      final map = <String, dynamic>{};
      await old.write('map', map);
      map['bad'] = Object();
      old.save();
      final closing =
          expectLater(old.close(), throwsA(isA<JsonUnsupportedObjectError>()));
      final box = at('path_stays', key: _key);
      await expectLater(box.initStorage, throwsA(isA<JsonUnsupportedObjectError>()));
      await closing;
      expect(at('path_stays', key: _key), same(old));
      map.remove('bad');
      await old.write('a', 1);
      await old.close();
      final again = at('path_stays', key: _key);
      await again.initStorage;
      expect(again.read('a'), 1);
      await again.close();
    });
  });

  test('names that differ only by case cannot share files', () async {
    final box = await open('CaseBox');
    final sameFiles = file('casebox.oss').existsSync(); // depends on the disk
    if (sameFiles) {
      await expectLater(open('casebox'), throwsA(isA<ContainerInUseException>()));
      await expectLater(open('CASEBOX'), throwsA(isA<ContainerInUseException>()));
    } else {
      await (await open('casebox')).close();
    }
    await box.close();
    await (await open('casebox')).close(); // released
  });
}
