import 'dart:async';
import 'dart:collection';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Splits long work, so that the page can draw and react in between:
/// `if (slices.due) await slices.pause();`
class Slices {
  /// How long to work without a pause. A frame is 16 ms.
  static const budget = Duration(milliseconds: 6);

  final Stopwatch _working = Stopwatch()..start();

  bool get due => _working.elapsed >= budget;

  Future<void> pause() async {
    await _nextTask();
    _working.reset();
  }

  // A message rather than a timer: browsers slow timers down to one a second
  // in tabs that are not visible, and to 4 ms when repeated.
  static final Queue<Completer<void>> _waiting = Queue();
  static final web.MessageChannel _channel = () {
    final channel = web.MessageChannel();
    channel.port1.onmessage =
        ((web.Event _) => _waiting.removeFirst().complete()).toJS;
    return channel;
  }();

  static Future<void> _nextTask() {
    final next = Completer<void>();
    _waiting.add(next);
    _channel.port2.postMessage(null);
    return next.future;
  }
}
