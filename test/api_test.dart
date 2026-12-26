import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';

import 'utils/temp_dir.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('oss_api_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => call.method == 'getApplicationDocumentsDirectory'
              ? dir.path
              : null,
        );
  });
  tearDownAll(() => deleteTempDir(dir));

  test('containsKey tells a null value from a missing key', () async {
    await OrcaSecureStorage.init(container: 'contains', password: 'pw');
    final box = OrcaSecureStorage(container: 'contains');
    await box.write('nothing', null);
    await box.write('one', 1);
    expect(box.containsKey('nothing'), isTrue);
    expect(box.hasData('nothing'), isFalse);
    expect(box.containsKey('one'), isTrue);
    expect(box.containsKey('missing'), isFalse);
    await box.remove('one');
    expect(box.containsKey('one'), isFalse);
    await box.flush();
  });

  test(
    'cancelAllJobs drops a pending save without an uncaught error; flush still saves',
    () async {
      await OrcaSecureStorage.init(container: 'cancel', password: 'pw');
      final box = OrcaSecureStorage(container: 'cancel');
      // Hold the queue so the save scheduled by the write waits behind it.
      final release = box.queue.add<void>(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      box.write('a', 1);
      await Future<void>.delayed(Duration.zero);
      box.queue.cancelAllJobs();
      await release;
      // An uncaught SaveQueueCancelledException would fail this test.
      await box.flush();

      // A new instance on a copy of the files sees the write.
      for (final ext in ['.oss', '.ossbak', '.osslog']) {
        final f = File('${dir.path}/cancel$ext');
        if (f.existsSync()) f.copySync('${dir.path}/cancel_reopen$ext');
      }
      await OrcaSecureStorage.init(container: 'cancel_reopen', password: 'pw');
      expect(OrcaSecureStorage(container: 'cancel_reopen').read('a'), 1);
    },
  );

  test('listenable and getValues show values, however they are kept', () async {
    await OrcaSecureStorage.init(
        container: 'shown', password: 'pw', keepWrittenObjects: false);
    final box = OrcaSecureStorage(container: 'shown');
    final listenable = box.listenable;
    final Iterable<dynamic> values = box.getValues();
    Object? seen;
    listenable.addListener(() => seen = listenable.value!['x']);
    await box.write('x', {'n': 1});
    expect(seen, {'n': 1});
    await box.writeAll({'x': 2, 'y': [3]});
    expect(seen, 2);
    expect(listenable.value, {'x': 2, 'y': [3]});
    expect(values, [2, [3]]);
    await box.close();
  });

  test('initialData is copied, not used directly', () async {
    final box = OrcaSecureStorage(
        container: 'initial', password: 'pw', initialData: const {'a': 1});
    await box.initStorage;
    await box.write('b', 2);
    expect(box.listenable.value, {'a': 1, 'b': 2});
    await box.close();

    final mine = <String, dynamic>{'a': 1};
    final other = OrcaSecureStorage(
        container: 'initial_own', password: 'pw', initialData: mine);
    await other.initStorage;
    await other.erase();
    expect(mine, {'a': 1});
    await other.close();
  });
}
