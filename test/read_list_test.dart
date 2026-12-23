import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';

import 'utils/temp_dir.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('oss_read_list_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
  });
  tearDownAll(() => deleteTempDir(dir));

  Future<OrcaSecureStorage> open() async {
    await OrcaSecureStorage.init(container: 'lists', password: 'pw');
    return OrcaSecureStorage(container: 'lists');
  }

  test('readList keeps the element type after a reopen', () async {
    var box = await open();
    final written = <String>['admin'];
    await box.write('tags', written);
    expect(box.readList<String>('tags'), same(written));
    expect(box.readList<String>('missing'), isNull);
    await box.close();

    box = await open();
    final tags = box.readList<String>('tags')!;
    expect(tags, isA<List<String>>());
    expect(tags, ['admin']);

    // Changes made to the returned list are stored by save().
    tags.add('beta');
    await box.save();
    await box.close();

    box = await open();
    expect(box.readList<String>('tags'), ['admin', 'beta']);
    expect(() => box.readList<int>('tags')!.first, throwsA(isA<TypeError>()));
    await box.close();
  });
}
