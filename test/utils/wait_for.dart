import 'dart:io';

/// Waits until [condition] holds, instead of a fixed time that a slow
/// machine can exceed. Fails after [limit]. A file being replaced counts as
/// not there yet.
Future<void> waitFor(String what, bool Function() condition,
    {Duration limit = const Duration(seconds: 15)}) async {
  final watch = Stopwatch()..start();
  while (true) {
    try {
      if (condition()) return;
    } on FileSystemException {
      // Try again.
    }
    if (watch.elapsed > limit) throw StateError('Waited $limit for $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
