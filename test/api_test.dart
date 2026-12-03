import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';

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
  tearDownAll(() async {
    for (var attempt = 0; ; attempt++) {
      try {
        dir.deleteSync(recursive: true);
        return;
      } on FileSystemException {
        if (attempt == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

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
}
