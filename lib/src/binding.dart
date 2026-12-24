import 'dart:ui' show RootIsolateToken;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;

/// Makes sure the Flutter binding exists, which finding the documents folder
/// needs. Background isolates cannot have one (the web has no isolates, and
/// no token either).
void ensureBinding() {
  if (kIsWeb || RootIsolateToken.instance != null) {
    WidgetsFlutterBinding.ensureInitialized();
  }
}
