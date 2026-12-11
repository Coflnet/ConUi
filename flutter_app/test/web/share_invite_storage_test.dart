@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:relationship_manager/sharing/invite_link.dart';
import 'package:relationship_manager/sharing/share_crypto.dart';
import 'package:web/web.dart' as web;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
      'invite key survives an OIDC return in the same tab and clears after redeem',
      () {
    final start = web.window.location.href;
    final secret = ShareCrypto.newKey();
    final invite = InviteLink('59f3f9c4-e5ab-4206-8470-b85f078c22bd', secret);
    final url = invite.url(web.window.location.origin);
    addTearDown(() {
      InviteLink.clear();
      web.window.history.replaceState(null, '', start);
    });
    web.window.history.replaceState(null, '', url.toString());
    expect(InviteLink.restore()!.secret, secret);
    expect(Uri.parse(web.window.location.href).fragment, isEmpty);
    web.window.history
        .replaceState(null, '', '/?code=test-code&state=test-state');
    expect(InviteLink.restore()!.secret, secret);
    InviteLink.clear();
    expect(InviteLink.restore(), isNull);
  });
}
