import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:relationship_manager/models/event.dart';
import 'package:relationship_manager/sharing/invite_link.dart';
import 'package:relationship_manager/sharing/share_crypto.dart';
import 'package:relationship_manager/sharing/sharing_models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const id = '59f3f9c4-e5ab-4206-8470-b85f078c22bd';

  test('invite retains the 32-byte key only in the URL fragment', () {
    final secret = ShareCrypto.newKey();
    final url = InviteLink(id, secret).url('https://con.example');
    expect(url.path, '/invite/$id');
    expect(url.hasQuery, isFalse);
    expect(url.removeFragment().toString(),
        isNot(contains(ShareCrypto.encodeKey(secret))));
    expect(InviteLink.parse(url)!.secret, secret);
    expect(InviteLink.parse(url.removeFragment())!.secret, isNull);
  });

  test('same invite gives both devices a key and a common safety code',
      () async {
    final secret = ShareCrypto.newKey();
    final sender = ShareCrypto.deriveShareKey(secret, id);
    final recipient = ShareCrypto.deriveShareKey(
        InviteLink.parse(InviteLink(id, secret).url('https://con.example'))!
            .secret!,
        id);
    final code = ShareCrypto.safetyCode(sender, 'owner', 'recipient');
    expect(code, matches(r'^\d{4} \d{4} \d{4}$'));
    expect(ShareCrypto.safetyCode(recipient, 'owner', 'recipient'), code);
    final envelope = await ShareCrypto.seal(
        sender, ['record', id, 1], utf8.encode('Martin’s story'));
    expect(
        utf8.decode(
            await ShareCrypto.open(recipient, ['record', id, 1], envelope)),
        'Martin’s story');
    await expectLater(ShareCrypto.open(recipient, ['record', id, 2], envelope),
        throwsA(anything));
  });

  test('explicit exclusions override all, search and manual selections', () {
    final mentioned = Event(
        title: 'An afternoon',
        description: 'Martin came over.',
        dateTime: DateTime(2026));
    final linked = Event(
        title: 'At home',
        participantIds: ['martin-2'],
        dateTime: DateTime(2026));
    final rule = StoryShareRule(query: 'Martin', personId: 'martin-2');
    expect(rule.matchReason(mentioned), 'transcript');
    expect(rule.matchReason(linked), 'person');
    final selection = StoryShareSelection(
      included: {mentioned.id},
      excluded: {mentioned.id},
      rules: [rule, const StoryShareRule()],
    );
    expect(selection.contains(mentioned), isFalse);
    expect(StoryShareSelection.fromJson(selection.toJson()).contains(mentioned),
        isFalse);
    expect(selection.contains(linked), isTrue);
    mentioned.description = 'We went home';
    expect(rule.matches(mentioned), isFalse);
  });

  test(
      'a collection includes existing and future stories until explicitly excluded',
      () {
    final selection = StoryShareSelection.allStories();
    final original = Event(title: 'Original', dateTime: DateTime(2026));
    final answer = Event(
        title: 'My perspective',
        dateTime: DateTime(2027),
        perspectiveOnOwner: 'a',
        perspectiveOnStory: original.id);
    expect(selection.contains(original), isTrue);
    expect(selection.contains(answer), isTrue);
    final restored =
        Event.fromJson(answer.copyWith(title: 'Our walk').toJson());
    expect(restored.perspectiveOnOwner, 'a');
    expect(restored.perspectiveOnStory, original.id);
    selection.excluded.add(answer.id);
    expect(StoryShareSelection.fromJson(selection.toJson()).contains(restored),
        isFalse);
    expect(StoryShareSelection().contains(original), isFalse);
  });

  test('offline edits merge independent fields and preserve competing values',
      () {
    final base = {'title': 'A walk', 'description': 'Old notes'};
    final local = {...base, 'title': 'A long walk'};
    final remote = {...base, 'description': 'Updated notes'};
    final merged = SharedStoryMerge.compare(base, local, remote);
    expect(merged.conflicts, isEmpty);
    expect(merged.merged,
        {'title': 'A long walk', 'description': 'Updated notes'});
    final competing = SharedStoryMerge.compare(
        base, {...local, 'description': 'Local notes'}, remote);
    expect(competing.conflicts['description'],
        (local: 'Local notes', remote: 'Updated notes'));
  });
}
