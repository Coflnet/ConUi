import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relationship_manager/l10n/gen/app_localizations_en.dart';
import 'package:relationship_manager/sharing/invite_link.dart';
import 'package:relationship_manager/sharing/pairing.dart';
import 'package:relationship_manager/sharing/qr_payload.dart';
import 'package:relationship_manager/sharing/share_crypto.dart';
import 'package:relationship_manager/sharing/sharing_models.dart';
import 'package:relationship_manager/sharing/sharing_screen.dart';

Future<String> public(SimpleKeyPair pair) async => ShareCrypto.encodeKey(
  Uint8List.fromList((await pair.extractPublicKey()).bytes),
);

void main() {
  const id = '59f3f9c4-e5ab-4206-8470-b85f078c22bd';
  const base = 'https://con.example';

  test(
    'a pasted or scanned pairing code carries just the ID and public key',
    () {
      final key = ShareCrypto.encodeKey(ShareCrypto.newKey());
      final text = PairingCode(id, key).encode();
      expect(text, 'con-pair:1:$id:$key');
      final code = QrPayload.parse(' $text\n', base) as PairingCode;
      expect(code.encode(), text);
    },
  );

  test('a complete invite routes to the existing invite with its secret', () {
    final secret = ShareCrypto.newKey();
    final url = InviteLink(id, secret).url(base).toString();
    final code = QrPayload.parse(url, base) as InvitationCode;
    expect(code.link.id, id);
    expect(code.link.secret, secret);
  });

  test('unknown, foreign, truncated and noncanonical codes are rejected', () {
    final key = ShareCrypto.encodeKey(ShareCrypto.newKey());
    for (final text in [
      'unrelated',
      '$base/invite/%FF#$key',
      '$base/invite/$id',
      'https://other.example/invite/$id#$key',
      'con-pair:2:$id:$key',
      'con-pair:1:$id:$key=',
      'con-pair:1:$id:short',
      'con-pair:1:$id:${'A' * 42}B',
    ]) {
      expect(QrPayload.parse(text, base), isNull);
    }
  });

  test(
    'own invite points to device pairing and expired invite asks for a new one',
    () {
      final l10n = AppLocalizationsEn();
      expect(
        sharingError(l10n, const SharingFailure('share_own_invite')),
        contains(l10n.qrAdd),
      );
      expect(
        sharingError(l10n, const SharingFailure('share_not_found')),
        l10n.qrInviteExpired,
      );
    },
  );

  test(
    'both endpoints agree on the number, envelope is account-bound',
    () async {
      final alice = await X25519().newKeyPair();
      final bob = await X25519().newKeyPair();
      final code = PairingCode(id, await public(alice));
      final receiver = await public(bob);
      final sender = await PairingChannel.connect(
        alice,
        code,
        receiver,
        'one',
        sending: true,
      );
      final recipient = await PairingChannel.connect(
        bob,
        code,
        receiver,
        'one',
        sending: false,
      );
      expect(sender.number, matches(r'^\d{4} \d{4}$'));
      expect(recipient.number, sender.number);
      final backup = {'key': 'synthetic sync secret'};
      final envelope = await sender.seal(backup);
      expect(envelope, isNot(contains(backup['key']!)));
      expect(await recipient.open(envelope), backup);
      final wrong = await PairingChannel.connect(
        bob,
        code,
        receiver,
        'two',
        sending: false,
      );
      await expectLater(wrong.open(envelope), throwsA(anything));
      await expectLater(
        recipient.open(
          (envelope.startsWith('A') ? 'B' : 'A') + envelope.substring(1),
        ),
        throwsA(anything),
      );
    },
  );

  test('rejects low-order public keys', () async {
    final bob = await X25519().newKeyPair();
    final zero = PairingCode(id, ShareCrypto.encodeKey(Uint8List(32)));
    await expectLater(
      PairingChannel.connect(
        bob,
        zero,
        await public(bob),
        'one',
        sending: false,
      ),
      throwsA(anything),
    );
  });
}
