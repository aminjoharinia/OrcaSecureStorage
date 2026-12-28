import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

@JS('Object.getOwnPropertyDescriptor')
external JSObject _descriptorOf(JSObject object, String property);
@JS('Object.defineProperty')
external void _defineProperty(JSObject object, String property, JSObject descriptor);

/// Runs [job] while the browser cannot decompress anything, with the error
/// Safari gives when the page is being closed or reloaded. The data is fine.
Future<T> whileGunzipFails<T>(Future<T> Function() job) async {
  final prototype = globalContext
      .getProperty<JSObject>('DecompressionStream'.toJS)
      .getProperty<JSObject>('prototype'.toJS);
  final original = _descriptorOf(prototype, 'readable');
  web.ReadableStream broken() {
    final source = JSObject();
    source['start'] = ((web.ReadableStreamDefaultController controller) {
      controller.error(
          web.DOMException('The I/O read operation failed.', 'NotReadableError'));
    }).toJS;
    return web.ReadableStream(source);
  }

  final replacement = JSObject();
  replacement['configurable'] = true.toJS;
  replacement['get'] = broken.toJS;
  _defineProperty(prototype, 'readable', replacement);
  try {
    return await job();
  } finally {
    _defineProperty(prototype, 'readable', original);
  }
}
