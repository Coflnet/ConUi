import 'invite_link.dart';
import 'share_crypto.dart';

/// Only these two formats are handled. Never open a scanned URL or send
/// credentials to its host.
sealed class QrPayload {
  const QrPayload();

  static QrPayload? parse(String text, String origin) {
    final value = text.trim();
    final pairing = RegExp(
      r'^con-pair:1:([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}):([A-Za-z0-9_-]{43})$',
    ).firstMatch(value);
    try {
      if (pairing != null) {
        ShareCrypto.decodeKey(pairing[2]!);
        return PairingCode(pairing[1]!, pairing[2]!);
      }
      final link = InviteLink.parse(Uri.parse(value));
      if (link == null ||
          link.secret == null ||
          link.url(origin).toString() != value) {
        return null;
      }
      return InvitationCode(link);
    } on FormatException {
      return null;
    }
  }
}

final class InvitationCode extends QrPayload {
  final InviteLink link;
  const InvitationCode(this.link);
}

final class PairingCode extends QrPayload {
  final String id;
  final String publicKey;
  const PairingCode(this.id, this.publicKey);

  String encode() => 'con-pair:1:$id:$publicKey';
}
