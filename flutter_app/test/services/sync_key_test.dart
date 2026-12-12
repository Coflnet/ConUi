import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:relationship_manager/services/auth_service.dart';
import 'package:relationship_manager/services/encryption_service.dart';
import 'package:relationship_manager/services/sync_key_store.dart';
import 'package:relationship_manager/services/sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthService auth;
  late SyncService sync;
  late List<http.Request> writes;
  String? id;
  String? wrapped;
  var legacy = false;
  var offline = false;

  Future<SyncService> device() async {
    final db = createTestDatabaseService();
    await db.initialize();
    return SyncService(db, auth);
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({
      'user_id': 'owner',
      'encryption_salt': 'salt',
      'auth_token': 'token',
    });
    writes = [];
    id = wrapped = null;
    legacy = offline = false;
    auth = AuthService(
      httpClient: MockClient((r) async {
        if (r.method == 'POST') writes.add(r);
        if (offline) return http.Response('', 503);
        switch (r.url.path) {
          case '/api/sync/key':
            if (r.method == 'GET') {
              return http.Response(
                jsonEncode({
                  'mode': id != null
                      ? 'local'
                      : legacy
                      ? 'legacy'
                      : 'empty',
                  'keyId': id,
                  'wrappedKey': wrapped,
                  'legacy': legacy,
                }),
                200,
              );
            }
            final body = jsonDecode(r.body);
            expect(body.keys, unorderedEquals(['keyId', 'legacy']));
            if (id != null && id != body['keyId']) {
              return http.Response('', 409);
            }
            id = body['keyId'];
            return http.Response('', 200);
          case '/api/sync/key/backup':
            final body = jsonDecode(r.body);
            expect(body.keys, unorderedEquals(['keyId', 'wrappedKey']));
            expect(body['keyId'], id);
            wrapped = body['wrappedKey'];
            return http.Response('', 200);
          case '/api/sync/updates':
            expect(r.headers['X-Con-Sync-Key'], id);
            return http.Response('{"entries":[],"latestVersion":0}', 200);
          default:
            throw StateError('Unexpected endpoint ${r.url.path}');
        }
      }),
    );
    await auth.initialize();
    sync = await device();
  });

  test(
    'new account uses a persistent local key and a fingerprint only',
    () async {
      expect(await sync.prepareEncryption(), isTrue);
      final key = sync.accountEncryption!;
      final encrypted = await key.encryptString('Story');
      final backup = (await SyncKeyStore.exportKey())!;
      expect(backup['key'], key.exportKey());
      expect(base64.decode(backup['key']), hasLength(32));
      expect(id, key.keyId);
      expect(writes.single.body, isNot(contains(backup['key'])));
      expect(wrapped, isNull);
      final reopened = await device();
      expect(await reopened.prepareEncryption(), isTrue);
      expect(
        await reopened.accountEncryption!.decryptString(encrypted),
        'Story',
      );
      expect(writes, hasLength(1));

      FlutterSecureStorage.setMockInitialValues({});
      final second = await device();
      expect(await second.prepareEncryption(), isFalse);
      expect(second.hasOriginalPassword || second.hasPasswordBackup, isFalse);
      await second.syncOnClose();
      expect(writes, hasLength(1));
      await SyncKeyStore.importKey(backup);
      expect(await second.prepareEncryption(), isTrue);
      expect(await second.accountEncryption!.decryptString(encrypted), 'Story');
      expect(writes, hasLength(1));
    },
  );

  test('password recovery is opt-in, authenticated and removable', () async {
    const password = 'optional key recovery';
    await sync.prepareEncryption();
    final key = sync.accountEncryption!.exportKey();
    await sync.setPasswordBackup(password);
    expect(wrapped, startsWith('con:v1:'));
    expect(writes.last.body, isNot(contains(password)));
    expect(writes.last.body, isNot(contains(key)));
    FlutterSecureStorage.setMockInitialValues({});
    final second = await device();
    expect(await second.prepareEncryption(), isFalse);
    expect(second.hasPasswordBackup, isTrue);
    await expectLater(
      second.recoverAndSync('wrong password'),
      throwsA(anything),
    );
    expect(second.isUnlocked, isFalse);
    expect(await SyncKeyStore.exportKey(), isNull);
    expect(writes, hasLength(2));
    await second.recoverAndSync(password);
    expect(second.accountEncryption!.exportKey(), key);
    await second.setPasswordBackup(null);
    expect(wrapped, isNull);
    expect(second.hasPasswordBackup, isFalse);
    expect((await SyncKeyStore.exportKey())!['key'], key);
  });

  test(
    'another account must explicitly accept the existing local data',
    () async {
      await const SyncKeyStore(
        'previous',
        'salt',
      ).bindLocalData(confirmed: false);
      expect(await sync.prepareEncryption(), isFalse);
      expect(sync.needsAccountConfirmation, isTrue);
      expect(
        await sync.prepareEncryption(confirmedAccount: 'previous'),
        isFalse,
      );
      await sync.syncOnClose();
      expect(writes, isEmpty);
      expect(await sync.prepareEncryption(confirmedAccount: 'owner'), isTrue);
      expect((await device()).prepareEncryption(), completion(isTrue));
    },
  );

  test('damaged key still allows local backup and password recovery', () async {
    await sync.prepareEncryption();
    await sync.setPasswordBackup('a backup password');
    final values = await const FlutterSecureStorage().readAll();
    final entry = values.keys.singleWhere((k) => k.endsWith('.$id'));
    await const FlutterSecureStorage().write(key: entry, value: 'broken');
    expect(await SyncKeyStore.exportKey(), isNull);
    final second = await device();
    expect(await second.prepareEncryption(), isFalse);
    expect(second.needsEncryptionPassword && second.hasPasswordBackup, isTrue);
    await second.recoverAndSync('a backup password');
    expect(second.accountEncryption!.keyId, id);
    expect((await SyncKeyStore.exportKey())!['keyId'], id);
  });

  test(
    'an interrupted legacy upload can verify its one committed audio chunk',
    () async {
      final key = EncryptionService();
      await key.initializeWithPassword('original', 'salt');
      final chunk = await key.encryptBytes([1, 2, 3]);
      var registered = false;
      final legacyAuth = AuthService(
        httpClient: MockClient((r) async {
          switch (r.url.path) {
            case '/api/sync/key':
              if (r.method == 'GET') {
                return http.Response('{"mode":"legacy"}', 200);
              }
              expect(jsonDecode(r.body), {'keyId': key.keyId, 'legacy': true});
              registered = true;
              return http.Response('', 200);
            case '/api/sync/updates':
              return http.Response(
                '{"entries":[{"blobType":"recording_chunk_v1","blobId":"audio","s3Key":"s","version":1}],"latestVersion":1}',
                200,
              );
            case '/api/sync/download/recording_chunk_v1/audio':
              return http.Response(
                '{"downloadUrl":"https://storage.test/audio"}',
                200,
              );
            default:
              throw StateError('Unexpected endpoint');
          }
        }),
      );
      await legacyAuth.initialize();
      final db = createTestDatabaseService();
      await db.initialize();
      final client = SyncService(
        db,
        legacyAuth,
        httpClient: MockClient((_) async => http.Response.bytes(chunk, 200)),
      );
      expect(await client.prepareEncryption(), isFalse);
      await client.recoverAndSync('original');
      expect(registered && client.isUnlocked, isTrue);
    },
  );

  test(
    'outages, another device winning enrollment, and logout fail closed',
    () async {
      offline = true;
      expect(await sync.prepareEncryption(), isFalse);
      expect(writes, isEmpty);
      offline = false;
      final other = await device();
      final results = await Future.wait([
        sync.prepareEncryption(),
        other.prepareEncryption(),
      ]);
      expect(results, unorderedEquals([true, false]));
      expect((await SyncKeyStore.exportKey())!['keyId'], id);
      final restarted = await device();
      expect(await restarted.prepareEncryption(), isTrue);
      await auth.logout();
      expect(restarted.isUnlocked, isFalse);
      expect(EncryptionService.instance, isNull);
      expect(await SyncKeyStore.exportKey(), isNull);
    },
  );

  test(
    'another account or malformed restore never replaces the live key',
    () async {
      await sync.prepareEncryption();
      final backup = (await SyncKeyStore.exportKey())!;
      await expectLater(
        SyncKeyStore.importKey({...backup, 'key': 'AAAA'}),
        throwsFormatException,
      );
      final different = EncryptionService()..generateKey();
      await expectLater(
        SyncKeyStore.importKey(
          const SyncKeyStore('owner', 'salt').backup(different),
        ),
        throwsStateError,
      );
      expect(await SyncKeyStore.exportKey(), backup);
      expect(await const SyncKeyStore('other', 'salt').read(id!), isNull);
      expect(await const SyncKeyStore('owner', 'changed').read(id!), isNull);
    },
  );

  test(
    'migrated accounts keep their original password and old data readable',
    () async {
      final original = EncryptionService();
      await original.initializeWithPassword('password', 'salt');
      legacy = true;
      id = original.keyId;
      expect(await sync.prepareEncryption(), isFalse);
      expect(sync.hasOriginalPassword, isTrue);
      await sync.recoverAndSync('password');
      final restarted = await device();
      expect(await restarted.prepareEncryption(), isTrue);
      expect(
        await restarted.accountEncryption!.decryptString(
          'VjLFGz5Hhk89Gu2VuBBCGbelmnBDxkDPHSSWMst0+3g=',
        ),
        'Grüße aus Berlin',
      );
    },
  );
}
