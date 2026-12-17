import 'dart:typed_data';

import 'invite_link_native.dart'
    if (dart.library.js_interop) 'invite_link_web.dart' as platform;
import 'share_crypto.dart';

class InviteLink {
  final String id;
  final Uint8List? secret;
  const InviteLink(this.id, this.secret);

  static InviteLink? parse(Uri uri) {
    if (uri.pathSegments.length != 2 || uri.pathSegments.first != 'invite') {
      return null;
    }
    final id = uri.pathSegments.last;
    if (!RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$').hasMatch(id)) {
      return null;
    }
    if (!uri.hasFragment) return InviteLink(id, null);
    try {
      return InviteLink(id, ShareCrypto.decodeKey(uri.fragment));
    } on FormatException {
      return InviteLink(id, null);
    }
  }

  static InviteLink? restore() {
    final location = platform.captureInvite();
    return location == null ? null : parse(Uri.parse(location));
  }

  static void clear() => platform.clearInvite();

  static void remember(Uri? link) => platform.rememberInvite(link?.toString());
  static bool resumeCreation() => platform.resumeCreation();

  Uri url(String origin) => Uri.parse(origin).replace(
      path: '/invite/$id',
      query: null,
      fragment: secret == null ? null : ShareCrypto.encodeKey(secret!));
}
