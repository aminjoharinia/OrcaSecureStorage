import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/src/binding.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';

// On purpose without TestWidgetsFlutterBinding.ensureInitialized().
void main() {
  test('init sets up the Flutter binding', () async {
    expect(BindingBase.debugBindingType(), isNull);
    // No path_provider here, so opening fails, but not for lack of a binding.
    await expectLater(OrcaSecureStorage.init(container: 'binding'),
        throwsA(isNot(isA<FlutterError>())));
    expect(BindingBase.debugBindingType(), isNotNull);
  });

  test('a background isolate, which cannot have a binding, is left alone', () async {
    expect(await Isolate.run(() {
      ensureBinding();
      return BindingBase.debugBindingType() == null;
    }), isTrue);
  });
}
