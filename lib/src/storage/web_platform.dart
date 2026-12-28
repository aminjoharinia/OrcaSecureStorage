import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

/// Lets the tabs of a site store one value in turns (Web Locks). Without that
/// API (an insecure page, an old browser) tabs are not coordinated.
///
/// Holding the lock is not enough: browsers pass localStorage changes on to
/// other tabs a little later, so the next tab may still read the old value.
/// Each save is therefore announced with [publish], as the name of a second
/// lock the tab keeps holding; what locks are held is up to date everywhere.
class TabLock {
  TabLock(this.name);
  final String name;

  static final bool available = web.window.navigator.has('locks');

  int _sequence = 0;
  String? _published;
  Completer<void>? _holding;

  String get _prefix => '$name#saved#';

  /// Waits until this tab sees the value saved last by any tab. [current]
  /// returns the revision it sees now. Call it while holding the lock.
  Future<void> waitForLatest(String? Function() current) async {
    if (!available) return;
    String? latest;
    try {
      final held =
          (await web.window.navigator.locks.query().toDart).held.toDart;
      for (final lock in held) {
        if (!lock.name.startsWith(_prefix)) continue;
        final parts = lock.name.substring(_prefix.length).split('#');
        final sequence = int.parse(parts[0]);
        if (sequence < _sequence) continue;
        _sequence = sequence;
        latest = parts[1];
      }
    } catch (_) {
      return; // locks refused here
    }
    // A tab always sees its own changes.
    if (latest == null || latest == _published || latest == current()) return;
    final arrived = Completer<void>();
    final listener = ((web.Event _) {
      if (latest == current() && !arrived.isCompleted) arrived.complete();
    }).toJS;
    web.window.addEventListener('storage', listener);
    // It never arrives if the value was deleted or replaced by an old version.
    final timer = Timer(const Duration(milliseconds: 500), () {
      if (!arrived.isCompleted) arrived.complete();
    });
    await arrived.future;
    timer.cancel();
    web.window.removeEventListener('storage', listener);
  }

  /// Announces that this tab stored [revision]. Call it while holding the
  /// lock, after [waitForLatest].
  Future<void> publish(String revision) async {
    if (!available) return;
    final granted = Completer<void>();
    final holding = Completer<void>();
    Future<JSAny?> hold() async {
      granted.complete();
      await holding.future;
      return null;
    }

    web.window.navigator.locks
        .request(
          '$_prefix${++_sequence}#$revision',
          ((JSAny? _) => hold().toJS).toJS,
        )
        .toDart
        .then(
          (_) {},
          onError: (Object _) {
            if (!granted.isCompleted) granted.complete();
          },
        );
    await granted.future;
    release();
    _published = revision;
    _holding = holding;
  }

  /// Stops announcing this tab's last save.
  void release() {
    _holding?.complete();
    _holding = null;
    _published = null;
  }

  /// Runs [job] while no other tab runs one under the same [name].
  Future<void> run(Future<void> Function() job) async {
    if (!available) return job();
    var started = false;
    // Kept here: an error that passes through a JS promise loses its Dart type.
    (Object, StackTrace)? error;
    Future<JSAny?> run() async {
      started = true;
      try {
        await job();
      } catch (e, s) {
        error = (e, s);
      }
      return null;
    }

    try {
      await web.window.navigator.locks
          .request(name, ((JSAny? _) => run().toJS).toJS)
          .toDart;
    } catch (_) {
      // Locks refused here (a sandboxed frame, for example).
      if (!started) return job();
      rethrow;
    }
    if (error case (final e, final s)?) Error.throwWithStackTrace(e, s);
  }
}

/// Whether the browser has gzip built in (Chrome 80, Firefox 113, Safari 16.4).
final bool hasGzip =
    globalContext.has('CompressionStream') &&
    globalContext.has('DecompressionStream');

Future<Uint8List> gzipBytes(Uint8List bytes) {
  final gzip = web.CompressionStream('gzip');
  return _pipe(bytes, gzip.readable, gzip.writable);
}

/// Throws a [FormatException] if [bytes] are damaged. Any other error comes from
/// the browser and says nothing about them.
Future<Uint8List> gunzipBytes(Uint8List bytes) async {
  final gunzip = web.DecompressionStream('gzip');
  try {
    return await _pipe(bytes, gunzip.readable, gunzip.writable);
  } catch (e) {
    // What the Compression Streams standard prescribes for invalid data.
    if ((e as JSAny?).instanceOfString('TypeError')) {
      throw FormatException('invalid gzip data ($e)');
    }
    rethrow;
  }
}

/// Not through a Blob: Safari reads those as files, which fails when the page
/// is being closed. Nor a Response, which can replace the stream's error.
Future<Uint8List> _pipe(
  Uint8List bytes,
  web.ReadableStream readable,
  web.WritableStream writable,
) async {
  final writer = writable.getWriter();
  // Their errors also arrive at the reader.
  writer.write(bytes.toJS).toDart.ignore();
  writer.close().toDart.ignore();
  final reader = readable.getReader() as web.ReadableStreamDefaultReader;
  final out = BytesBuilder(copy: false);
  while (true) {
    final part = await reader.read().toDart;
    if (part.done) return out.takeBytes();
    out.add((part.value as JSUint8Array).toDart);
  }
}
