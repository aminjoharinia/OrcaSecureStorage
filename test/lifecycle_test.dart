import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';

// erase() notifications, close(), and one opener per container.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('oss_lifecycle_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => call.method == 'getApplicationDocumentsDirectory' ? dir.path : null,
    );
  });
  tearDownAll(() async {
    for (var attempt = 0;; attempt++) {
      try {
        dir.deleteSync(recursive: true);
        return;
      } on FileSystemException {
        if (attempt == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  Future<OrcaSecureStorage> open(String container) async {
    await OrcaSecureStorage.init(container: container, password: 'pw');
    return OrcaSecureStorage(container: container);
  }

  group('erase', () {
    test('per-key listeners hear that their key was removed', () async {
      final box = await open('erase_keys');
      await box.writeAll({'a': 1, 'b': 2});
      final heard = <String, Object?>{};
      box.listenKey('a', (v) => heard['a'] = v ?? 'null');
      box.listenKey('b', (v) => heard['b'] = v ?? 'null');
      box.listenKey('never', (v) => heard['never'] = v);
      Map<String, dynamic>? changes;
      box.listen(() => changes = Map.of(box.changes));

      await box.erase();
      expect(heard, {'a': 'null', 'b': 'null'});
      // '' first, as before, then the removed keys.
      expect(changes!.keys.toList(), ['', 'a', 'b']);
      await box.close();
    });

    test('erasing an empty container notifies without failing', () async {
      final box = await open('erase_empty');
      var calls = 0;
      box.listenKey('a', (_) => calls++);
      await box.erase();
      expect(calls, 0);
      await box.close();
    });
  });

  test('changes made before init finished throw and are not half stored', () async {
    final first = await open('early');
    await first.write('stored', 1);
    await first.close();

    final opening = open('early'); // not awaited
    final box = OrcaSecureStorage(container: 'early');
    final notOpen = throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains('not open yet')));
    expect(() => box.write('a', 1), notOpen);
    expect(() => box.writeInMemory('a', 1), notOpen);
    expect(() => box.writeAll({'a': 1}), notOpen);
    expect(() => box.writeIfNull('a', 1), notOpen);
    expect(() => box.remove('stored'), notOpen);
    expect(() => box.erase(), notOpen);
    expect(() => box.save(), notOpen);
    expect(() => box.flush(), notOpen);

    await opening;
    expect(box.read('stored'), 1);
    expect(box.containsKey('a'), isFalse);
    box.write('a', 2);
    await box.close();
    final again = await open('early');
    expect(again.read('a'), 2);
    await again.close();
  });

  test('close() before init finished waits for it', () async {
    final opening = open('early_close');
    final box = OrcaSecureStorage(container: 'early_close');
    await box.close();
    expect(await opening.then((_) => true, onError: (_) => true), isTrue);
    expect(() => box.write('a', 1), throwsStateError);
  });

  group('close', () {
    test('saves pending writes; init opens the container again', () async {
      final box = await open('close_save');
      box.write('a', {'x': 1}); // not awaited, not flushed
      await box.close();

      final again = await open('close_save');
      expect(identical(again, box), isFalse);
      expect(again.read('a'), {'x': 1});
      await again.close();
    });

    test('a closed instance throws; close again does nothing', () async {
      final box = await open('close_throws');
      var calls = 0;
      box.listen(() => calls++);
      await box.close();
      await box.close();
      expect(() => box.read('a'), throwsStateError);
      expect(() => box.write('a', 1), throwsStateError);
      expect(() => box.remove('a'), throwsStateError);
      expect(() => box.erase(), throwsStateError);
      expect(() => box.flush(), throwsStateError);
      expect(() => box.containsKey('a'), throwsStateError);

      final again = await open('close_throws');
      await again.write('a', 1);
      expect(calls, 0, reason: 'listeners of the closed instance are gone');
      await again.close();
    });

    test('writes made while closing throw', () async {
      final box = await open('close_during');
      final closing = box.close();
      expect(() => box.write('a', 1), throwsStateError);
      await closing;
    });

    test('deleteContainer closes the container open here, then deletes it', () async {
      final box = await open('close_delete');
      await box.write('a', 1);
      await OrcaSecureStorage.deleteContainer('close_delete');
      expect(() => box.read('a'), throwsStateError);
      expect(await OrcaSecureStorage.hasContainer('close_delete'), isFalse);
      final again = await open('close_delete');
      expect(again.read('a'), isNull);
      await again.close();
    });
  });

  group('one opener per container', () {
    // Opens [container] in another isolate (with an explicit path: no
    // platform channels there) and returns what happened.
    Future<String> openElsewhere(String container, {bool close = true}) {
      final path = dir.path;
      return Isolate.run(() async {
        try {
          final box = OrcaSecureStorage(container: container, password: 'pw', path: path);
          await box.initStorage;
          await box.write('from', 'elsewhere');
          if (close) await box.close();
          return 'opened';
        } on ContainerInUseException {
          return 'in use';
        }
      });
    }

    test('another isolate is refused while it is open here, accepted after close', () async {
      final box = await open('iso_lock');
      expect(await openElsewhere('iso_lock'), 'in use');
      await expectLater(OrcaSecureStorage.deleteContainer('iso_lock', dir.path),
          throwsA(isA<ContainerInUseException>()));
      await box.close();
      expect(await openElsewhere('iso_lock'), 'opened');
      final again = await open('iso_lock');
      expect(again.read('from'), 'elsewhere');
      await again.close();
    });

    test('an opener whose isolate is gone without close() is taken over', () async {
      // Isolate.run ends the isolate after returning, without close().
      expect(await openElsewhere('iso_stale', close: false), 'opened');
      final watch = Stopwatch()..start();
      final box = await open('iso_stale');
      expect(box.read('from'), 'elsewhere');
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      await box.close();
    },
        // Windows file locks belong to the handle: the dead isolate's handle
        // keeps the lock until it is garbage-collected. A destroyed engine
        // (its own isolate group) frees its handles at once.
        skip: Platform.isWindows ? 'lock held by the dead isolate\'s file handle' : false);

    test('another process holding the lock is refused, and refused by us', () async {
      // A plain Dart process standing in for a second copy of the app.
      final script = File('${dir.path}/hold_lock.dart')
        ..writeAsStringSync('''
import 'dart:io';
void main(List<String> args) {
  final f = File(args[0]).openSync(mode: FileMode.append);
  try {
    f.lockSync(FileLock.exclusive, 0, 1);
  } on FileSystemException {
    print('refused');
    return;
  }
  print('locked');
  stdin.first.then((_) => exit(0));
}
''');
      final lockPath = '${dir.path}/proc_lock.osslock';
      final holder =
          await Process.start('dart', [script.path, lockPath], runInShell: Platform.isWindows);
      final lines = holder.stdout.transform(const SystemEncoding().decoder);
      expect(await lines.first, contains('locked'));
      await expectLater(open('proc_lock'), throwsA(isA<ContainerInUseException>()));
      holder.stdin.writeln();
      await holder.exitCode;

      // Unlocked: opens; now the other process is refused.
      final box = await open('proc_lock');
      final r = await Process.run('dart', [script.path, lockPath], runInShell: Platform.isWindows);
      expect(r.stdout, contains('refused'));
      await box.close();
    });
  });
}
