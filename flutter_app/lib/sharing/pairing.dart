import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../services/auth_service.dart';
import '../services/sync_key_store.dart';
import '../services/sync_service.dart';
import 'qr_payload.dart';
import 'share_crypto.dart';

enum PairingError { wrongAccount, expired, failed }

/// Each endpoint generates its own key pair. The QR authenticates the
/// sender's public key to the receiver. Compare the number in person to
/// authenticate the receiver before the sender releases any ciphertext.
class PairingChannel {
  final Uint8List _key;
  final List<String> _context;
  PairingChannel._(this._key, this._context);

  static Future<PairingChannel> connect(
    SimpleKeyPair local,
    PairingCode code,
    String receiver,
    String account, {
    required bool sending,
  }) async {
    final peer = ShareCrypto.decodeKey(sending ? receiver : code.publicKey);
    final shared = await X25519().sharedSecretKey(
      keyPair: local,
      remotePublicKey: SimplePublicKey(peer, type: KeyPairType.x25519),
    );
    final secret = await shared.extractBytes();
    if (secret.every((byte) => byte == 0)) throw PairingError.failed;
    final context = ['pair:v1', account, code.id, code.publicKey, receiver];
    final key = ShareCrypto.deriveShareKey(
      Uint8List.fromList(secret),
      jsonEncode(context),
    );
    return PairingChannel._(key, context);
  }

  String get number =>
      ShareCrypto.safetyCode(_key, 'pair:v1', 'verify').substring(0, 9);

  Future<String> seal(Map<String, dynamic> backup) =>
      ShareCrypto.seal(_key, _context, utf8.encode(jsonEncode(backup)));

  Future<Map<String, dynamic>> open(String envelope) async =>
      jsonDecode(utf8.decode(await ShareCrypto.open(_key, _context, envelope)));
}

/// Use the existing account-scoped backup format and secure storage. Leave
/// local data ownership checks and activation to the normal sync flow.
class PairingKeys {
  final AuthService auth;
  final SyncKeyStore store;
  PairingKeys(this.auth)
    : store = SyncKeyStore(auth.userId!, auth.encryptionSalt ?? auth.userId!);

  void checkAccount() {
    if (!auth.isAuthenticated ||
        auth.userId != store.userId ||
        (auth.encryptionSalt ?? auth.userId) != store.salt) {
      throw PairingError.wrongAccount;
    }
  }

  Map<String, dynamic> export(SyncService sync) {
    checkAccount();
    final key = sync.accountEncryption;
    if (key == null || sync.accountId != store.userId) {
      throw PairingError.failed;
    }
    return store.backup(key);
  }

  Future<void> save(Map<String, dynamic> backup) async {
    checkAccount();
    final key = store.decode(backup);
    final response = await auth
        .authenticatedGet('/api/sync/key')
        .timeout(const Duration(seconds: 15));
    checkAccount();
    if (response.statusCode != 200 ||
        jsonDecode(response.body)['keyId'] != key.keyId) {
      throw PairingError.failed;
    }
    await store.save(key);
  }
}

class Pairing {
  final PairingKeys keys;
  final SimpleKeyPair _local;
  final PairingCode code;
  final String _token;
  final bool sending;
  late final PairingChannel channel;
  bool _closed = false;
  Pairing._(this.keys, this._local, this.code, this._token, this.sending);

  static Future<Map<String, dynamic>> _post(
    PairingKeys keys,
    String path,
    Map<String, dynamic> body,
  ) async {
    keys.checkAccount();
    final response = await keys.auth
        .authenticatedPost('/api/pairings$path', body)
        .timeout(const Duration(seconds: 15));
    keys.checkAccount();
    return switch (response.statusCode) {
      200 => jsonDecode(response.body),
      204 => const {},
      403 => throw PairingError.wrongAccount,
      409 || 410 => throw PairingError.expired,
      _ => throw PairingError.failed,
    };
  }

  static Future<Pairing> start(AuthService auth, PairingCode? scanned) async {
    final keys = PairingKeys(auth);
    final local = await X25519().newKeyPair();
    final public = ShareCrypto.encodeKey(
      Uint8List.fromList((await local.extractPublicKey()).bytes),
    );
    if (scanned == null) {
      final data = await _post(keys, '', {});
      return Pairing._(
        keys,
        local,
        PairingCode(data['id'], public),
        data['senderToken'],
        true,
      );
    }
    final channel = await PairingChannel.connect(
      local,
      scanned,
      public,
      keys.store.userId,
      sending: false,
    );
    final claim = await _post(keys, '/${scanned.id}/claim', {
      'publicKey': public,
    });
    return Pairing._(keys, local, scanned, claim['receiverToken'], false)
      ..channel = channel;
  }

  Future<String> _waitFor(String action, String field) async {
    while (!_closed) {
      final data = await _post(keys, '/${code.id}/$action', {
        sending ? 'senderToken' : 'receiverToken': _token,
      });
      if (data[field] != null) return data[field];
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    throw PairingError.failed;
  }

  Future<void> waitForClaim() async {
    final public = await _waitFor('status', 'publicKey');
    channel = await PairingChannel.connect(
      _local,
      code,
      public,
      keys.store.userId,
      sending: true,
    );
  }

  Future<void> send(SyncService sync) async {
    final envelope = await channel.seal(keys.export(sync));
    if (_closed) return;
    await _post(keys, '/${code.id}/send', {
      'senderToken': _token,
      'envelope': envelope,
    });
    _closed = true;
  }

  Future<void> receive() async {
    final envelope = await _waitFor('receive', 'envelope');
    final backup = await channel.open(envelope);
    if (!_closed) await keys.save(backup);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!sending) return;
    try {
      await _post(keys, '/${code.id}/cancel', {'senderToken': _token});
    } catch (_) {
      // The server also enforces a hard five-minute expiry.
    }
  }
}
