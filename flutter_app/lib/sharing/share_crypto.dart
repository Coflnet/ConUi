import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart' as pc;

import '../services/encryption_cipher_native.dart'
    if (dart.library.js_interop) '../services/encryption_cipher_web.dart'
    as cipher;

abstract final class ShareCrypto {
  static const _keyLength = 32;
  static const _nonceLength = 12;
  static const _tagLength = 16;
  static final _random = Random.secure();

  static Uint8List newKey() => _randomBytes(_keyLength);

  static Uint8List _randomBytes(int length) =>
      Uint8List.fromList(List.generate(length, (_) => _random.nextInt(256)));

  static String encodeKey(Uint8List key) =>
      base64UrlEncode(key).replaceAll('=', '');

  static Uint8List decodeKey(String encoded) {
    if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(encoded)) {
      throw const FormatException('Invalid sharing key');
    }
    final key = base64Url.decode(base64Url.normalize(encoded));
    if (key.length != _keyLength || encodeKey(key) != encoded) {
      throw const FormatException('Invalid sharing key');
    }
    return key;
  }

  static Uint8List deriveShareKey(Uint8List secret, String shareId) {
    final derivator = pc.HKDFKeyDerivator(pc.SHA256Digest())
      ..init(pc.HkdfParameters(secret, _keyLength, null,
          Uint8List.fromList(utf8.encode('con:share:v1:$shareId'))));
    final key = Uint8List(_keyLength);
    derivator.deriveKey(null, 0, key, 0);
    return key;
  }

  static Uint8List _context(List<Object> context) =>
      Uint8List.fromList(utf8.encode(jsonEncode(['con:share:v1', ...context])));

  static Future<String> seal(
          Uint8List key, List<Object> context, List<int> data) async =>
      base64Encode(await sealBytes(key, context, data));

  static Future<Uint8List> sealBytes(
      Uint8List key, List<Object> context, List<int> data) async {
    final nonce = _randomBytes(_nonceLength);
    final result = await cipher.process(
        true, key, nonce, _context(context), Uint8List.fromList(data));
    return Uint8List(nonce.length + result.length)
      ..setAll(0, nonce)
      ..setAll(nonce.length, result);
  }

  static Future<Uint8List> open(
          Uint8List key, List<Object> context, String envelope) =>
      openBytes(key, context, base64Decode(envelope));

  static Future<Uint8List> openBytes(
      Uint8List key, List<Object> context, Uint8List data) {
    if (data.length < _nonceLength + _tagLength) {
      throw const FormatException('Truncated sharing envelope');
    }
    return cipher.process(false, key, data.sublist(0, _nonceLength),
        _context(context), data.sublist(_nonceLength));
  }

  static String keyProof(Uint8List key) =>
      Hmac(sha256, key).convert(_context(['invite-key-proof'])).toString();

  static String safetyCode(Uint8List key, String ownerId, String recipientId) {
    final hash = Hmac(sha256, key)
        .convert(_context(['safety-code', ownerId, recipientId]));
    var number = BigInt.zero;
    for (final byte in hash.bytes.take(8)) {
      number = (number << 8) | BigInt.from(byte);
    }
    final digits =
        (number % BigInt.from(1000000000000)).toString().padLeft(12, '0');
    return '${digits.substring(0, 4)} ${digits.substring(4, 8)} ${digits.substring(8)}';
  }
}
