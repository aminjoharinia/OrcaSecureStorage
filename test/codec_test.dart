import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orca_secure_storage/src/codec.dart';

// The 1.x codec, kept verbatim: 1.x files must still be readable.
String oldHex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final legacyKey = List<int>.generate(16, (i) => i * 7 + 3);
  final plain = jsonEncode({
    'MainDB': {'Places': List.generate(200, (i) => {'Name': 'Room $i', 'v': i})}
  });
  // Low iteration count keeps the tests fast; the format stores the count.
  final rawKey = List<int>.generate(32, (i) => 200 - i);
  StorageCodec codec(
          {String? password = 'pw', List<int>? key, bool migrate = false, bool gzipOn = true}) =>
      StorageCodec(
        StorageCodecConfig(
          password: password,
          keyBytes: key,
          legacyKeyBytes: password == null ? null : legacyKey,
          migrateUnencrypted: migrate,
          kdfIterations: 1000,
        ),
        compress: gzipOn ? GZipCodec(level: 1).encoder : null,
        decompress: gzip.decoder,
      );

  group('format 2', () {
    test('round trip, encrypted and compressed', () async {
      final bytes = await codec().encode(plain);
      expect(isCurrentFormat(bytes), isTrue);
      expect(bytes.length, lessThan(plain.length));
      expect(utf8.decode(bytes, allowMalformed: true), isNot(contains('Room')));
      final doc = await codec().decode(bytes);
      expect(doc.plaintext, plain);
      expect(doc.needsRewrite, isFalse);
    });

    test('round trip without password or compression', () async {
      for (final gzipOn in [true, false]) {
        final c = codec(password: null, gzipOn: gzipOn);
        expect((await c.decode(await c.encode(plain))).plaintext, plain);
      }
    });

    test('each write uses a fresh nonce, the same salt', () async {
      final c = codec();
      final a = await c.encode(plain);
      final b = await c.encode(plain);
      expect(a.sublist(0, 27), b.sublist(0, 27)); // header through the salt
      expect(a, isNot(b));
    });

    test('wrong password is rejected', () async {
      final bytes = await codec().encode(plain);
      expect(() => codec(password: 'other').decode(bytes),
          throwsA(isA<StorageRejectedException>()));
    });

    test('tampered header or ciphertext is rejected', () async {
      final bytes = await codec().encode(plain);
      for (final i in [5, 8, 20, bytes.length - 1]) {
        final t = Uint8List.fromList(bytes)..[i] ^= 1;
        expect(() => codec().decode(t), throwsA(anything), reason: 'byte $i');
      }
    });

    test('unencrypted file is rejected with a password unless migrating', () async {
      final bytes = await codec(password: null).encode(plain);
      expect(() => codec().decode(bytes), throwsA(isA<StorageRejectedException>()));
      final doc = await codec(migrate: true).decode(bytes);
      expect(doc.plaintext, plain);
      expect(doc.needsRewrite, isTrue);
    });

    test('encrypted file without a password is rejected', () async {
      final bytes = await codec().encode(plain);
      expect(() => codec(password: null).decode(bytes),
          throwsA(isA<StorageRejectedException>()));
    });

    // Header: 'OSS', version, flags, kdf (5), u32 iterations (6-9),
    // salt length (10), salt.
    test('an iteration count above the limit is rejected without deriving a key', () async {
      final bytes = await codec().encode(plain);
      final t = Uint8List.fromList(bytes);
      ByteData.sublistView(t).setUint32(6, 0xFFFFFFFF);
      final watch = Stopwatch()..start();
      await expectLater(codec().decode(t), throwsA(isA<StorageRejectedException>()));
      // PBKDF2 with 4 billion iterations would take hours.
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      ByteData.sublistView(t).setUint32(6, 0);
      await expectLater(codec().decode(t), throwsA(isA<StorageRejectedException>()));
    });

    test('a salt of the wrong length is rejected', () async {
      final bytes = await codec().encode(plain);
      final t = Uint8List.fromList(bytes)..[10] = 4;
      await expectLater(codec().decode(t), throwsA(isA<StorageRejectedException>()));
    });

    test('a raw-key file with KDF parameters is rejected', () async {
      final bytes = await codec(password: null, key: rawKey).encode(plain);
      final t = Uint8List.fromList(bytes);
      ByteData.sublistView(t).setUint32(6, 600000);
      await expectLater(codec(password: null, key: rawKey).decode(t),
          throwsA(isA<StorageRejectedException>()));
    });

    test('kdfIterations outside the accepted range is refused when writing', () async {
      for (final n in [0, maxKdfIterations + 1]) {
        final c = StorageCodec(StorageCodecConfig(password: 'pw', kdfIterations: n));
        await expectLater(c.encode(plain), throwsArgumentError, reason: '$n');
      }
    });

    test('truncated file is a FormatException', () async {
      final bytes = await codec().encode(plain);
      expect(() => codec().decode(bytes.sublist(0, 10)), throwsFormatException);
    });
  });

  group('raw encryption key', () {
    test('round trip, no key derivation recorded in the header', () async {
      final bytes = await codec(password: null, key: rawKey).encode(plain);
      expect(bytes[5], 2, reason: 'kdf byte = raw key');
      final doc = await codec(password: null, key: rawKey).decode(bytes);
      expect(doc.plaintext, plain);
      expect(doc.needsRewrite, isFalse);
    });

    test('wrong key, missing key or password only is rejected', () async {
      final bytes = await codec(password: null, key: rawKey).encode(plain);
      expect(() => codec(password: null, key: List.filled(32, 1)).decode(bytes),
          throwsA(isA<StorageRejectedException>()));
      expect(() => codec().decode(bytes), throwsA(isA<StorageRejectedException>()));
      expect(() => codec(password: null).decode(bytes),
          throwsA(isA<StorageRejectedException>()));
    });

    test('password file: key alone is rejected, password + key converts', () async {
      final bytes = await codec().encode(plain);
      expect(() => codec(password: null, key: rawKey).decode(bytes),
          throwsA(isA<StorageRejectedException>()));
      final both = codec(key: rawKey);
      final doc = await both.decode(bytes);
      expect(doc.plaintext, plain);
      expect(doc.needsRewrite, isTrue);
      final rewritten = await both.encode(doc.plaintext);
      expect(rewritten[5], 2);
      expect((await codec(password: null, key: rawKey).decode(rewritten)).plaintext, plain);
    });

    test('1.x file needs the password; with password + key it converts', () async {
      final file = utf8.encode(await encodeLegacyDocument(legacyKey, plain));
      expect(() => codec(password: null, key: rawKey).decode(file),
          throwsA(isA<StorageRejectedException>()));
      final doc = await codec(key: rawKey).decode(file);
      expect(doc.plaintext, plain);
      expect(doc.needsRewrite, isTrue);
    });
  });

  group('1.x files', () {
    test('1.x encrypted envelope is read and flagged for rewrite', () async {
      final algo = AesCtr.with128bits(macAlgorithm: Hmac.sha256());
      final box = await algo.encryptString(plain, secretKey: SecretKey(legacyKey));
      final file = jsonEncode({
        'nonce': oldHex(box.nonce),
        'mac': oldHex(box.mac.bytes),
        'cipherText': oldHex(box.cipherText),
      });
      final doc = await codec().decode(utf8.encode(file));
      expect(doc.plaintext, plain);
      expect(doc.needsRewrite, isTrue);
    });

    test('1.x plain JSON follows the migrateUnencrypted rule', () async {
      final file = utf8.encode(plain);
      expect(() => codec().decode(file), throwsA(isA<StorageRejectedException>()));
      expect((await codec(migrate: true).decode(file)).plaintext, plain);
      expect((await codec(password: null).decode(file)).plaintext, plain);
    });

    test('the 1.x key is derived exactly as 1.x did', () async {
      // The 1.x constructor, kept verbatim.
      const password = 'p@ss w0rd!';
      final pbkdf2 = Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 1000, bits: 128);
      final old = await pbkdf2.deriveKeyFromPassword(
          password: password, nonce: password.runes.toList().reversed.toList());
      expect(await deriveLegacyKey(password), await old.extractBytes());
    });

    test('without legacyKeyBytes, the 1.x key is derived from the password', () async {
      const password = 'pw';
      final file = utf8.encode(
          await encodeLegacyDocument(await deriveLegacyKey(password), plain));
      for (final key in [null, rawKey]) {
        final c = StorageCodec(StorageCodecConfig(password: password, keyBytes: key));
        final doc = await c.decode(file);
        expect(doc.plaintext, plain);
        expect(doc.needsRewrite, isTrue);
      }
      final wrong = StorageCodec(const StorageCodecConfig(password: 'other'));
      expect(() => wrong.decode(file), throwsA(isA<StorageRejectedException>()));
    });

    test('1.x envelope without a password is rejected', () async {
      final file = await encodeLegacyDocument(legacyKey, plain);
      expect(() => codec(password: null).decode(utf8.encode(file)),
          throwsA(isA<StorageRejectedException>()));
    });
  });

  test('hexDecode rejects odd length and bad digits', () {
    expect(hexDecode('0aFF'), [10, 255]);
    expect(() => hexDecode('abc'), throwsFormatException);
    expect(() => hexDecode('zz'), throwsFormatException);
  });

  test('assembled document equals json.encode of the map', () {
    final map = <String, dynamic>{
      'a': 1,
      'quote "x"': ['é', null, 2.5],
      'nested': {'k': true},
    };
    final cache = {for (final e in map.entries) e.key: json.encode(e.value)};
    expect(assembleDocument(cache), json.encode(map));
  });

  test('a compressed file decodes to the same text and keeps its compressed bytes', () async {
    final map = <String, dynamic>{
      for (var i = 0; i < 5000; i++) 'k$i': {'n': i, 's': 'فاکتور $i — ×'},
    };
    final c = codec();
    final doc = await c.decode(await c.encode(json.encode(map)));
    expect(doc.plaintext, json.encode(map));
    expect(doc.compressed, isNotNull);
    expect(doc.compressed!.length, lessThan(doc.plaintext.length));
    expect(json.decode(utf8.decode(gzip.decode(doc.compressed!))), map);
    // Uncompressed files have no compressed bytes to offer.
    expect((await codec(gzipOn: false).decode(await codec(gzipOn: false).encode('{}'))).compressed,
        isNull);
  });

  test('splitDocument is the reverse of assembleDocument', () {
    final map = <String, dynamic>{
      'a': 1,
      'neg': -2.5e3,
      'quote "x" \\ ': ['é', null, true, false, '}{][,:"'],
      'nested': {
        'k': [1, {'deep': '\\"'}],
        'empty': {},
        'list': []
      },
      'فارسی 😀': 'متن',
      '': '',
    };
    final cache = {for (final e in map.entries) e.key: json.encode(e.value)};
    expect(splitDocument(assembleDocument(cache)), cache);
    expect(splitDocument('{}'), isEmpty);
    // Whitespace around the structure, as in files other tools wrote.
    expect(splitDocument(' {\n "a" : [1, 2] ,\t"b":"x" }\n'), {'a': '[1, 2]', 'b': '"x"'});
  });

  test('splitDocument refuses what is not a JSON object', () {
    for (final bad in ['', '[]', '"x"', '{"a":1', '{"a" 1}', '{"a":}', '{a:1}', '{"a":1,}',
        '{"a":1} x', '{"a":"unterminated}', '{"a":[1,2}']) {
      expect(() => splitDocument(bad), throwsFormatException, reason: bad);
    }
  });

  test('encodeDocument streams the same document as encode', () async {
    // Several 64 KB pieces, with multi-byte characters across their edges.
    final map = <String, dynamic>{
      for (var i = 0; i < 3000; i++)
        'k$i': i.isEven ? 'فاکتور شماره $i — 3 × ساعت مشاوره 😀' : {'n': i, 'ok': true},
      'quote "x"': ['é', null, 2.5],
    };
    final cache = {for (final e in map.entries) e.key: json.encode(e.value)};
    for (final gzipOn in [true, false]) {
      final c = codec(gzipOn: gzipOn);
      final bytes = await c.encodeDocument(cache);
      expect((await c.decode(bytes)).plaintext, json.encode(map));
    }
  });
}
