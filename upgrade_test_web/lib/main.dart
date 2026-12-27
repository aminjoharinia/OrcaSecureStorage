// The app that is upgraded. Built once on each version of the package, so it
// only uses what all of them have. tool/upgrade.mjs drives it through
// web/agent.js.
import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter/widgets.dart';
import 'package:orca_secure_storage/orca_secure_storage.dart';

@JS('app')
external set _app(JSObject value);

extension type _App._(JSObject _) implements JSObject {
  external factory _App({
    String version,
    JSFunction open,
    JSFunction set,
    JSFunction remove,
    JSFunction erase,
    JSFunction flush,
    JSFunction close,
    JSFunction delete,
    JSFunction has,
    JSFunction dump,
    JSFunction heard,
  });
}

void main() {
  final key = List<int>.generate(32, (i) => i * 11 % 256);
  final heard = <String, List<String>>{};
  OrcaSecureStorage box(String name) => OrcaSecureStorage(container: name);
  JSPromise<JSAny?> promise(Future<void> f) => f.then<JSAny?>((_) => null).toJS;

  Future<void> open(String name, String access) async {
    await OrcaSecureStorage.init(
        container: name,
        password: access.contains('password') ? 'correct horse' : null,
        encryptionKey: access.contains('key') ? key : null);
    final changes = heard[name] = [];
    box(name).listen(() => changes.addAll(box(name).changes.keys));
  }

  _app = _App(
    version: const String.fromEnvironment('VERSION'),
    open: ((String name, String access) => promise(open(name, access))).toJS,
    set: ((String name, String values) {
      box(name).writeAll(json.decode(values) as Map<String, dynamic>);
    }).toJS,
    remove: ((String name, String k) {
      box(name).remove(k);
    }).toJS,
    erase: ((String name) {
      box(name).erase();
    }).toJS,
    flush: ((String name) => promise(box(name).flush())).toJS,
    close: ((String name) => promise(box(name).close())).toJS,
    delete: ((String name) => promise(OrcaSecureStorage.deleteContainer(name))).toJS,
    has: ((String name) =>
        OrcaSecureStorage.hasContainer(name).then((has) => has.toJS).toJS).toJS,
    dump: ((String name) => json.encode({
          for (final k in box(name).getKeys<Iterable<String>>()) k: box(name).read<dynamic>(k),
        })).toJS,
    heard: ((String name) => json.encode(heard[name])).toJS,
  );
  runApp(const SizedBox());
}
