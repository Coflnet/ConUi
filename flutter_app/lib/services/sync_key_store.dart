import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'encryption_service.dart';

/// Keys are addressed by account and fingerprint. Two devices (or tabs)
/// racing to enroll cannot overwrite the winning key with the losing one.
class SyncKeyStore {
  static const _storage = FlutterSecureStorage();
  static const _owner = 'sync_local_owner';
  final String userId;
  final String salt;
  const SyncKeyStore(this.userId, this.salt);

  String get _prefix =>
      'con.sync.v1.${base64Url.encode(utf8.encode(jsonEncode([userId, salt])))}';

  Future<EncryptionService> passwordWrapper(String password, String keyId) async {
    if (password.isEmpty) throw const FormatException('Missing password');
    final wrapper = EncryptionService();
    await wrapper.initializeWithPassword(
      password, 'key-backup:v1:$userId:$salt:$keyId',
    );
    return wrapper;
  }

  Map<String, dynamic> backup(EncryptionService encryption) => {
    'version': 1,
    'userId': userId,
    'salt': salt,
    'keyId': encryption.keyId,
    'key': encryption.exportKey(),
  };

  EncryptionService decode(Map<String, dynamic> data) {
    if (data['version'] != 1 ||
        data['userId'] != userId ||
        data['salt'] != salt ||
        data['key'] is! String) {
      throw const FormatException('Invalid sync key backup');
    }
    final key = EncryptionService()..importKey(data['key'], salt);
    if (key.keyId != data['keyId']) {
      throw const FormatException('Sync key does not match');
    }
    return key;
  }

  Future<EncryptionService?> read(String id) async {
    final encoded = await _storage.read(key: '$_prefix.$id');
    if (encoded == null) return null;
    final key = EncryptionService()..importKey(encoded, salt);
    if (key.keyId != id) throw const FormatException('Damaged sync key');
    return key;
  }

  Future<void> save(EncryptionService key) async {
    final id = key.keyId;
    await _storage.write(key: '$_prefix.$id', value: key.exportKey());
    if (await read(id) == null) throw StateError('Sync key was not saved');
  }

  Future<void> activate(String id) => _storage.write(key: _prefix, value: id);

  Future<String?> activeId() => _storage.read(key: _prefix);

  // Keep the intent with the proposed key until its local upload queue is
  // durable. A lost reset response must not strand previously synced stories.
  Future<void> markReset(String id) =>
      _storage.write(key: '$_prefix.$id.reset', value: 'pending');

  Future<bool> needsUpload(String id) =>
      _storage.containsKey(key: '$_prefix.$id.reset');

  Future<void> finishReset(String id) =>
      _storage.delete(key: '$_prefix.$id.reset');

  // Only for the explicit device-wide reset. Signing out keeps device keys.
  static Future<void> clearAll() async {
    await _storage.deleteAll();
    await (await SharedPreferences.getInstance()).remove(_owner);
  }

  // The local database survives logout. Don't silently sync its contents to
  // another account when the app is resumed under a different identity.
  Future<bool> bindLocalData({required bool confirmed}) async {
    final prefs = await SharedPreferences.getInstance();
    final owner = prefs.getString(_owner);
    if (owner == userId) return true;
    if (owner != null && !confirmed) return false;
    if (!await prefs.setString(_owner, userId)) {
      throw StateError('Could not save sync account');
    }
    return true;
  }

  static Future<Map<String, dynamic>?> exportKey() async {
    final prefs = await SharedPreferences.getInstance();
    final userId = prefs.getString('user_id');
    if (userId == null || prefs.getString('auth_token') == null) return null;
    final store = SyncKeyStore(
      userId,
      prefs.getString('encryption_salt') ?? userId,
    );
    try {
      final id = await _storage.read(key: store._prefix);
      if (id == null) return null;
      final key = await store.read(id);
      return key == null ? null : store.backup(key);
    } catch (_) {
      // An unreadable key must not prevent a backup of local stories.
      return null;
    }
  }

  static Future<void> importKey(Map<String, dynamic> data) async {
    final user = data['userId'];
    final salt = data['salt'];
    if (user is! String ||
        user.isEmpty ||
        user.length > 256 ||
        salt is! String ||
        salt.isEmpty ||
        salt.length > 512) {
      throw const FormatException('Invalid sync key account');
    }
    final store = SyncKeyStore(user, salt);
    final key = store.decode(data);
    final current = await _storage.read(key: store._prefix);
    if (current != null && current != key.keyId) {
      throw StateError('Different key already saved');
    }
    // Restoring while signed out is allowed. Only the matching account and
    // server fingerprint can unlock this key on the next sync.
    await store.save(key);
    await store.activate(key.keyId);
    await store.bindLocalData(confirmed: false);
  }
}
