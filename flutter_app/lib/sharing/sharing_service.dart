import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../models/models.dart';
import '../services/auth_service.dart';
import '../services/database_service.dart';
import '../services/encryption_service.dart';
import '../services/recording_file_store.dart';
import '../services/story_photo_service.dart';
import '../services/sync_service.dart';
import 'invite_link.dart';
import 'share_crypto.dart';
import 'sharing_models.dart';

class SharingService extends ChangeNotifier {
  final AuthService auth;
  final DatabaseService db;
  final SyncService sync;
  final InviteLink? initialInvite;
  final bool createInvite;
  SharingService(this.auth, this.db, this.sync,
      {this.initialInvite, this.createInvite = false, RecordingFileStore? recordings})
      : _recordings = recordings ?? createRecordingFileStore() {
    auth.addListener(_identityChanged);
    db.addListener(_queueSync);
    sync.addListener(_syncChanged);
    _identity = auth.userId;
  }

  String? _identity;
  int _session = 0;
  String get userId => auth.userId!;
  EncryptionService get _account =>
      sync.accountEncryption ??
      (throw const SharingFailure('share_unlock_required'));
  List<ShareGrant> outgoing = [], incoming = [];
  Map<String, SharedEntry> entries = {};
  Map<String, int> _generations = {};
  bool _wasUnlocked = false;
  Map<String, StoryShareSelection> selections = {};
  Map<String, List<String>> recipientSets = {};
  Map<String, Set<String>> _people = {};
  Map<String, Set<String>> _files = {};
  static const _fileChunk = 512 * 1024;
  final RecordingFileStore _recordings;
  Map<String, String> _keys = {};
  int _preferencesRevision = 0;
  final conflicts = <String, SharedStoryMerge>{};
  bool _sendingEdits = false;
  int pendingCount = 0;
  bool emailAvailable = false;
  Future<void>? _refreshing;
  Timer? _timer;
  bool _publishing = false;

  @override
  void dispose() {
    _timer?.cancel();
    auth.removeListener(_identityChanged);
    db.removeListener(_queueSync);
    sync.removeListener(_syncChanged);
    super.dispose();
  }

  void _identityChanged() {
    if (_identity == auth.userId && auth.isAuthenticated) return;
    _identity = auth.userId;
    _session++;
    _timer?.cancel();
    outgoing = [];
    incoming = [];
    selections = {};
    recipientSets = {};
    _people = {};
    _files = {};
    entries = {};
    _generations = {};
    _keys = {};
    conflicts.clear();
    _preferencesRevision = 0;
    pendingCount = 0;
    notifyListeners();
  }

  void _syncChanged() {
    final unlocked = sync.isUnlocked;
    if (!unlocked && _wasUnlocked) {
      _session++;
      entries = {};
      _generations = {};
      conflicts.clear();
      notifyListeners();
    }
    _wasUnlocked = unlocked;
  }

  void _queueSync() {
    if (_publishing ||
        !sync.isUnlocked ||
        outgoing.every((grant) => !grant.isActive)) {
      return;
    }
    _timer?.cancel();
    _timer =
        Timer(const Duration(seconds: 2), () => unawaited(syncWhenReady()));
  }

  Future<void> syncWhenReady() async {
    if (!sync.isUnlocked) return;
    try {
      await refresh();
    } catch (error) {
      debugPrint(
          'Sharing sync failed: ${error is SharingFailure ? error.code : 'unavailable'}');
    }
  }

  Future<dynamic> _request(String path, [Map<String, dynamic>? body]) async {
    final session = _session;
    if (!auth.isAuthenticated || auth.userId == null) {
      throw const SharingFailure('share_sign_in_required');
    }
    final response = body == null
        ? await auth.readWithRetry('/api/sharing$path')
        : await auth.authenticatedPost('/api/sharing$path', body,
            syncKeyId: sync.accountEncryption?.keyId)
            .timeout(const Duration(seconds: 18));
    if (session != _session) {
      throw const SharingFailure('share_account_changed');
    }
    try {
      return _decode(response);
    } on SharingFailure catch (error) {
      if (error.code == 'sync_key_conflict') sync.lockEncryption();
      rethrow;
    }
  }

  dynamic _decode(http.Response response) {
    if (response.statusCode == 204) return null;
    if (response.statusCode == 401) {
      throw const SharingFailure('share_sign_in_required');
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return jsonDecode(response.body);
    }
    try {
      final body = jsonDecode(response.body);
      if (body case {'slug': final String slug}) throw SharingFailure(slug);
    } on FormatException {
      // Gateways can return HTML or an empty response.
    }
    throw SharingFailure('share_http_${response.statusCode}');
  }

  Future<void> refresh({bool publish = true}) {
    final current = _refreshing;
    if (current != null) return current;
    final completed =
        _refresh(publish: publish).whenComplete(() => _refreshing = null);
    _refreshing = completed;
    return completed;
  }

  Future<void> _refresh({required bool publish}) async {
    final session = _session;
    final data = await _request('') as Map<String, dynamic>;
    outgoing = (data['outgoing'] as List)
        .map((g) => ShareGrant(Map<String, dynamic>.from(g)))
        .toList();
    incoming = (data['incoming'] as List)
        .map((g) => ShareGrant(Map<String, dynamic>.from(g)))
        .toList();
    pendingCount = data['pendingCount'];
    emailAvailable = data['emailAvailable'] == true;
    _keys = Map<String, String>.from(data['keys'] as Map);
    final account = sync.accountEncryption;
    if (account == null) {
      entries = {};
      _generations = {};
      notifyListeners();
      return;
    }
    final preferences = data['preferences'] == null
        ? <String, dynamic>{}
        : await account.decryptJson(data['preferences']);
    if (session != _session) return;
    _preferencesRevision = data['preferencesRevision'];
    selections = (preferences['stories'] as Map? ?? {}).map((key, value) =>
        MapEntry(key as String, StoryShareSelection.fromJson(value)));
    for (final grant in outgoing.where((grant) => grant.collection)) {
      selections.putIfAbsent(grant.id, StoryShareSelection.allStories);
    }
    recipientSets = (preferences['sets'] as Map? ?? {})
        .map((key, value) => MapEntry(key as String, List<String>.from(value)));
    _people = (preferences['people'] as Map? ?? {})
        .map((key, value) => MapEntry(key as String, Set<String>.from(value)));
    _files = (preferences['files'] as Map? ?? {})
        .map((key, value) => MapEntry(key as String, Set<String>.from(value)));
    await _readEntries();
    await _sendQueuedEdits();
    if (publish) await _publishSelections();
    if (session == _session) notifyListeners();
  }

  Future<Uint8List> _shareKey(String id) async {
    final grant =
        [...outgoing, ...incoming].where((grant) => grant.id == id).firstOrNull;
    final keyId = grant?.data['keyId'] as String? ?? id;
    final envelope = _keys[keyId];
    if (envelope == null) throw const SharingFailure('share_key_missing');
    final json = await _account.decryptJson(envelope);
    final context =
        grant?.data['returnFor'] != null && grant?.data['keyId'] == null
            ? "return:${grant!.data['returnFor']}"
            : keyId;
    if (json['shareId'] != context) {
      throw const FormatException('Sharing key context mismatch');
    }
    return ShareCrypto.decodeKey(json['key']);
  }

  Future<String> _protectKey(String id, Uint8List key, {Uint8List? secret}) =>
      _account.encryptJson({
        'shareId': id,
        'key': ShareCrypto.encodeKey(key),
        if (secret != null) 'inviteSecret': ShareCrypto.encodeKey(secret)
      });

  Future<Uri> inviteUrl(ShareGrant grant) async {
    final encrypted = _keys[grant.id];
    if (encrypted == null) throw const SharingFailure('share_key_missing');
    final envelope = await _account.decryptJson(encrypted);
    if (envelope['shareId'] != grant.id ||
        envelope['inviteSecret'] is! String) {
      throw const SharingFailure('share_key_missing');
    }
    return InviteLink(grant.id, ShareCrypto.decodeKey(envelope['inviteSecret']))
        .url(auth.baseUrl);
  }

  Future<({Uri uri, ShareGrant grant})> invite() async {
    final id = const Uuid().v4();
    final secret = ShareCrypto.newKey();
    final key = ShareCrypto.deriveShareKey(secret, id);
    final envelope = await _protectKey(id, key, secret: secret);
    final grant = ShareGrant(await _request('/invites', {
      'id': id,
      'permission': 'view',
      'returnAccountKey': await _returnEnvelope(id, secret),
      'ownerKey': envelope,
      'keyProof': ShareCrypto.keyProof(key),
    }));
    return (uri: InviteLink(id, secret).url(auth.baseUrl), grant: grant);
  }

  Future<bool> inviteByEmail(Uri link, String email) async {
    final response = await _request('/invites/${link.pathSegments.last}/email', {
      'expectedEmail': email,
      if (emailAvailable) 'emailSecret': link.fragment,
    });
    return response['emailDeliveryFailed'] != true;
  }

  Future<Map<String, dynamic>> preview(String id) async =>
      await _request('/invites/$id?identifyOwner=true');

  Future<String> _returnEnvelope(String invite, Uint8List secret) {
    final context = 'return:$invite';
    return _protectKey(context, ShareCrypto.deriveShareKey(secret, context));
  }

  Future<void> requestAccess(InviteLink link,
      {bool sponsor = false,
      bool shareBack = false,
      bool collectionInvite = false}) async {
    final secret = link.secret;
    if (secret == null) throw const SharingFailure('share_key_missing');
    final key = ShareCrypto.deriveShareKey(secret, link.id);
    final envelope = await _protectKey(link.id, key);
    await _request('/invites/${link.id}/request', {
      'accountKey': envelope,
      'keyProof': ShareCrypto.keyProof(key),
      if (shareBack || collectionInvite)
        'returnAccountKey': await _returnEnvelope(link.id, secret),
      'shareBack': shareBack,
      'wouldSponsor': sponsor
    });
    InviteLink.clear();
    await refresh(publish: false);
  }

  Future<void> approve(ShareGrant grant) async {
    await _request('/invites/${grant.id}/approve', {});
    await refresh();
  }

  Future<Uri> startRekey(ShareGrant grant) async {
    final id = const Uuid().v4();
    final secret = ShareCrypto.newKey();
    final key = ShareCrypto.deriveShareKey(secret, id);
    final envelope = await _protectKey(id, key, secret: secret);
    await _request('/invites/${grant.id}/rekey', {
      'id': id,
      'ownerKey': envelope,
      'keyProof': ShareCrypto.keyProof(key)
    });
    await refresh(publish: false);
    return InviteLink(id, secret).url(auth.baseUrl);
  }

  Future<void> finishRekey(ShareGrant grant) async {
    final id = (grant.data['rotation'] as Map)['id'] as String;
    final secret = _keys[id];
    if (secret == null) throw const SharingFailure('share_key_missing');
    final envelope = await _account.decryptJson(secret);
    if (envelope['shareId'] != id) {
      throw const FormatException('Sharing key context mismatch');
    }
    final newKey = ShareCrypto.decodeKey(envelope['key']);
    final oldKey = await _shareKey(grant.id);
    final wraps = <String, String>{};
    for (final record in entries.values.where((record) =>
        record.owner == userId && record.wraps.containsKey(grant.id))) {
      final header = record.kind == 'comment'
          ? {...record.header, 'kind': 'story', 'id': record.parent}
          : record.header;
      final context = _wrapContext(header, grant.id);
      final key =
          await ShareCrypto.open(oldKey, context, record.wraps[grant.id]);
      wraps[record.id] = await ShareCrypto.seal(newKey, context, key);
    }
    await _request(
        '/invites/${grant.id}/finish-rekey', {'id': id, 'wraps': wraps});
    await refresh();
  }

  Future<void> setPermission(ShareGrant grant, String permission) async {
    await _request(
        '/invites/${grant.id}/permission', {'permission': permission});
    await refresh(publish: false);
  }

  Future<void> shareBack(ShareGrant incoming) async {
    await _request(
        '/owners/${incoming.owner}/invites/${incoming.id}/share-back', {});
    await refresh();
  }

  Future<void> revoke(ShareGrant grant) async {
    await _request(
        '/owners/${grant.owner ?? userId}/invites/${grant.id}/revoke', {});
    await refresh();
  }

  Future<void> premiumNotice(String owner, String inviteId) async =>
      await _request(
          '/owners/$owner/invites/$inviteId/notice', {'wouldSponsor': false});

  Future<String> safetyCode(ShareGrant grant) async {
    final owner = grant.owner ?? userId;
    return ShareCrypto.safetyCode(
        await _shareKey(grant.id), owner, grant.recipient ?? userId);
  }

  Future<void> _savePreferences() async {
    final encrypted = await _account.encryptJson({
      'stories': selections.map((key, value) => MapEntry(key, value.toJson())),
      'sets': recipientSets,
      'people': _people.map((key, value) => MapEntry(key, value.toList())),
      'files': _files.map((key, value) => MapEntry(key, value.toList())),
    });
    final saved = await _request('/preferences',
        {'envelope': encrypted, 'baseRevision': _preferencesRevision}) as Map;
    _preferencesRevision = saved['revision'];
  }

  Future<void> saveSelection(
      String share, StoryShareSelection selection) async {
    selections[share] = selection;
    try {
      await _savePreferences();
    } catch (_) {
      await refresh(publish: false);
      rethrow;
    }
    await refresh();
  }

  Future<void> saveSet(String name, Set<String> shares) async {
    recipientSets[name] = shares.toList();
    await _savePreferences();
    notifyListeners();
  }

  Set<String> get newStoryRecipients => {
        for (final grant in outgoing)
          if (grant.isActive &&
              selections[grant.id]
                      ?.rules
                      .any((r) => r.query.isEmpty && r.personId == null) ==
                  true)
            grant.id,
      };

  Set<String> storyRecipients(Event event) => {
        for (final grant in outgoing)
          if (grant.isActive && selections[grant.id]?.contains(event) == true)
            grant.id,
      };

  Future<void> shareStory(Event event, Set<String> selected) async {
    for (final grant in outgoing.where((item) =>
        item.isActive ||
        (selected.isEmpty &&
            ['invited', 'requested', 'awaitingApproval']
                .contains(item.status)))) {
      final selection =
          selections.putIfAbsent(grant.id, StoryShareSelection.new);
      if (selected.contains(grant.id)) {
        selection.excluded.remove(event.id);
        selection.included.add(event.id);
      } else if (selection.contains(event)) {
        selection.included.remove(event.id);
        selection.excluded.add(event.id);
      }
    }
    await _savePreferences();
    await refresh();
  }

  Set<String> personRecipients(String id) => {
        for (final grant in outgoing)
          if (grant.isActive && _people[grant.id]?.contains(id) == true)
            grant.id,
      };

  Future<void> sharePerson(
      Person person, Set<String> selected, Set<String> stories) async {
    for (final grant in outgoing.where((item) => item.isActive)) {
      final included = _people.putIfAbsent(grant.id, () => <String>{});
      if (selected.contains(grant.id)) {
        included.add(person.id);
        selections
            .putIfAbsent(grant.id, StoryShareSelection.new)
            .included
            .addAll(stories);
      } else {
        included.remove(person.id);
      }
    }
    await _savePreferences();
    await refresh();
  }

  List<Object> _payloadContext(Map header) => [
        'record',
        header['ownerId'],
        header['kind'],
        header['id'],
        header['keyVersion']
      ];
  List<Object> _wrapContext(Map header, String share) =>
      ['wrap', ..._payloadContext(header), share];

  Future<Uint8List> _recordKey(Map<String, dynamic> header) async {
    if (header['authorEnvelope'] case final String encrypted
        when encrypted.isNotEmpty) {
      final opened = await _account.decryptJson(encrypted);
      final id =
          header['kind'] == 'comment' ? header['parentId'] : header['id'];
      if (opened['record'] != id ||
          opened['keyVersion'] != header['keyVersion']) {
        throw const FormatException('Shared record key context mismatch');
      }
      return ShareCrypto.decodeKey(opened['key']);
    }
    final wraps = Map<String, String>.from(header['wraps'] as Map);
    for (final wrap in wraps.entries) {
      if (!_keys.containsKey(wrap.key)) continue;
      final contextHeader = header['kind'] == 'comment'
          ? {...header, 'kind': 'story', 'id': header['parentId']}
          : header;
      return ShareCrypto.open(await _shareKey(wrap.key),
          _wrapContext(contextHeader, wrap.key), wrap.value);
    }
    throw const SharingFailure('share_key_missing');
  }

  String _entryId(String owner, String id) => '$owner/$id';
  SharedEntry? entry(String owner, String id) => entries[_entryId(owner, id)];

  Future<void> _readEntries() async {
    final session = _session;
    final response =
        await _request('/records/updates', {'known': _generations}) as Map;
    final generations = Map<String, int>.from(response['generations']);
    final headers = response['records'] as List;
    final current = <String, SharedEntry>{
      for (final item in entries.entries)
        if (generations[item.value.owner] == _generations[item.value.owner] &&
            generations.containsKey(item.value.owner))
          item.key: item.value,
    };
    var complete = true;
    for (final item in headers) {
      final header = Map<String, dynamic>.from(item as Map);
      final id = _entryId(header['ownerId'], header['id']);
      if (header['deleted'] == true) {
        current[id] = SharedEntry(header, const {});
        continue;
      }
      final cached = entries[id];
      if (cached != null && cached.revision == header['revision']) {
        current[id] = SharedEntry(header, cached.data);
        continue;
      }
      try {
        current[id] = await _readEntry(header['ownerId'], header['id']);
      } on SharingFailure catch (error) {
        if (error.code != 'share_key_missing' &&
            error.code != 'share_not_found') {
          rethrow;
        }
        complete = false;
      }
    }
    if (session != _session) return;
    entries = current;
    if (complete) _generations = generations;
  }

  Future<SharedEntry> _readEntry(String owner, String id) async {
    final remote =
        await _request('/owners/$owner/records/$id') as Map<String, dynamic>;
    final header = Map<String, dynamic>.from(remote['header']);
    final key = await _recordKey(header);
    final plain = await ShareCrypto.open(
        key, _payloadContext(header), remote['ciphertext']);
    final data = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
    for (final item in (header['files'] as Map? ?? {}).entries) {
      final manifest = item.value as Map;
      if (manifest['metadata'] is! String) continue;
      final metadata = await ShareCrypto.open(
          key,
          [
            'attachment',
            ..._payloadContext(header),
            item.key,
            manifest['upload']
          ],
          manifest['metadata']);
      (data['event']['files'] as List).add(jsonDecode(utf8.decode(metadata)));
    }
    return SharedEntry(header, data);
  }

  Future<void> _publishSelections() async {
    if (_publishing) return;
    _publishing = true;
    try {
      for (final grant in outgoing.where((item) => item.status == 'revoked')) {
        final keyId = grant.data['keyId'] as String? ?? grant.id;
        if (!_keys.containsKey(keyId)) continue;
        final retained = <String, String>{};
        for (final record in entries.values.where((item) =>
            item.owner == userId &&
            item.contributionShare == grant.id &&
            item.header['deleted'] != true)) {
          final key = await _recordKey(record.header);
          retained[record.id] = await _account.encryptJson({
            'record': record.id,
            'keyVersion': record.keyVersion,
            'key': ShareCrypto.encodeKey(key)
          });
        }
        await _request('/invites/${grant.id}/retain', {'keys': retained});
        _keys.remove(keyId);
      }
      final active = outgoing.where((g) => g.isActive).map((g) => g.id).toSet();
      final prefs = await SharedPreferences.getInstance();
      final baselinePreference = 'con-sharing-story-bases-v1:$userId';
      final baselineEnvelope = prefs.getString(baselinePreference);
      final bases = baselineEnvelope == null
          ? <String, dynamic>{}
          : await _account.decryptJson(baselineEnvelope);
      final drafts = await _readEditQueue(prefs);
      var baselinesChanged = false;
      var draftsChanged = false;
      final stories = await db.getEvents(includeDeleted: true);
      final places = {
        for (final place in await db.getPlaces()) place.id: place
      };
      for (final event in stories) {
        final old = entry(userId, event.id);
        if (old?.contributionShare != null) continue;
        final current = old?.story;
        var latest = event;
        if (current != null && !event.isDeleted) {
          final base = bases[event.id] as Map?;
          if (base != null) {
            final merge = SharedStoryMerge.compare(
                Map<String, dynamic>.from(base),
                event.toJson(),
                current.toJson());
            if (merge.conflicts.isNotEmpty) {
              final id = _entryId(userId, event.id);
              conflicts[id] = merge;
              drafts[id] = {
                'base': Map<String, dynamic>.from(base),
                'local': event.toJson()
              };
              draftsChanged = true;
              continue;
            }
            latest = event.copyWith(
                title: merge.merged['title'],
                description: merge.merged['description'] ?? '');
            latest.updatedAt = event.updatedAt.isAfter(current.updatedAt)
                ? event.updatedAt
                : current.updatedAt;
          } else if (current.updatedAt.isAfter(event.updatedAt)) {
            latest = event.copyWith(
                title: current.title, description: current.description ?? '')
              ..updatedAt = current.updatedAt;
          }
        }
        final desired = latest.isDeleted ? <String>{} : storyRecipients(latest);
        if ((desired.isEmpty && old == null) ||
            (latest.isDeleted && old?.header['deleted'] == true)) {
          continue;
        }
        if (latest.title != event.title ||
            latest.description != event.description) {
          await db.saveEvent(latest);
        }
        final data = _storyData(latest, places[latest.placeId],
            files: selectedFiles(latest));
        final publish = old == null ||
            jsonEncode(data) != jsonEncode(old.data) ||
            !setEquals(desired, old.wraps.keys.toSet()) ||
            old.needsRotation ||
            ((old.header['files'] as Map?)?.values.any((file) =>
                    (file['collectionOnly'] == true) !=
                    !_files.containsKey(event.id)) ??
                false);
        if (publish) {
          await _write(
              owner: userId,
              id: event.id,
              kind: 'story',
              data: data,
              previous: old,
              shareIds: desired,
              deleted: event.isDeleted);
        }
        final baseline = {
          'title': latest.title,
          'description': latest.description
        };
        if (jsonEncode(baseline) != jsonEncode(bases[event.id])) {
          bases[event.id] = baseline;
          baselinesChanged = true;
        }
      }
      if (draftsChanged) await _saveEditQueue(prefs, drafts);
      if (baselinesChanged) {
        await prefs.setString(
            baselinePreference, await _account.encryptJson(bases));
      }

      for (final person in await db.getPersons(includeDeleted: true)) {
        final desired = person.isDeleted
            ? <String>{}
            : active
                .where((id) => _people[id]?.contains(person.id) == true)
                .toSet();
        final old = entry(userId, person.id);
        if ((desired.isEmpty && old == null) ||
            (person.isDeleted && old?.header['deleted'] == true)) {
          continue;
        }
        final data = {
          'authorName': auth.userName ?? '',
          'person': person.toJson()..['photoPath'] = null
        };
        if (old == null ||
            jsonEncode(data) != jsonEncode(old.data) ||
            !setEquals(desired, old.wraps.keys.toSet()) ||
            old.needsRotation) {
          await _write(
              owner: userId,
              id: person.id,
              kind: 'person',
              data: data,
              previous: old,
              shareIds: desired,
              deleted: person.isDeleted);
        }
      }
    } finally {
      _publishing = false;
    }
  }

  Set<String> selectedFiles(Event story) {
    final explicit = _files[story.id];
    if (explicit != null) return explicit;
    if (!outgoing.any((grant) =>
        grant.collection &&
        grant.isActive &&
        selections[grant.id]?.contains(story) == true)) {
      return {};
    }
    return shareableFiles(story).map((file) => file.id).toSet();
  }

  Future<void> shareFiles(Event story, Set<String> files) async {
    _files[story.id] = {...files};
    await _savePreferences();
    await refresh();
  }

  Iterable<AttachedFile> shareableFiles(Event story) =>
      story.files.where((file) =>
          file.isRecording ||
          file.isImage && file.filePath.startsWith('local-photo:'));

  List<Object> _fileContext(
          Map<String, dynamic> header, String upload, String file, int chunk) =>
      ['file', ..._payloadContext(header), upload, file, chunk];

  Stream<Uint8List> downloadFile(SharedEntry entry, AttachedFile file) async* {
    final manifest = (entry.header['files'] as Map?)?[file.id] as Map?;
    if (manifest == null) throw const SharingFailure('share_file_missing');
    final key = await _recordKey(entry.header);
    final session = _session;
    for (var index = 0; index < manifest['chunks']; index++) {
      final upload = manifest['upload'] as String;
      if (session != _session) {
        throw const SharingFailure('share_account_changed');
      }
      final response = await auth
          .authenticatedGet(
              '/api/sharing/owners/${entry.owner}/files/${entry.id}/$upload/${file.id}/$index')
          .timeout(const Duration(seconds: 30));
      if (session != _session) {
        throw const SharingFailure('share_account_changed');
      }
      if (response.statusCode != 200) _decode(response);
      yield await ShareCrypto.openBytes(
          key,
          _fileContext(entry.header, upload, file.id, index),
          response.bodyBytes);
    }
  }

  Future<Map<String, dynamic>> _uploadFile(Map<String, dynamic> header,
      Uint8List key, AttachedFile file, SharedEntry? previous) async {
    final upload = const Uuid().v4();
    await _request('/files/reserve', {
      'story': header['id'],
      'file': file.id,
      'upload': upload,
      'size': file.size
    });
    var index = 0, size = 0;
    final session = _session;
    Future<void> send(Uint8List bytes) async {
      if (session != _session) {
        throw const SharingFailure('share_account_changed');
      }
      final body = await ShareCrypto.sealBytes(
          key, _fileContext(header, upload, file.id, index), bytes);
      if (session != _session) {
        throw const SharingFailure('share_account_changed');
      }
      final response = await auth
          .authenticatedPostBytes(
              '/api/sharing/files/${header['id']}/$upload/${file.id}/$index',
              body, syncKeyId: sync.accountEncryption?.keyId)
          .timeout(const Duration(seconds: 30));
      _decode(response);
      index++;
      size += bytes.length;
    }

    Stream<List<int>> source;
    if (file.isRecording && await _recordings.exists(file.id)) {
      source = _recordings.openReadStream(file.id);
    } else if (previous != null &&
        (previous.header['files'] as Map?)?.containsKey(file.id) == true) {
      source = downloadFile(previous, file);
    } else {
      source = Stream.value(await StoryPhotoService(db).readPhoto(file.id));
    }
    final buffer = Uint8List(_fileChunk);
    var used = 0;
    await for (final piece in source) {
      var position = 0;
      while (position < piece.length) {
        final count = (piece.length - position).clamp(0, buffer.length - used);
        buffer.setRange(used, used + count, piece, position);
        position += count;
        used += count;
        if (used == buffer.length) {
          await send(buffer);
          used = 0;
        }
      }
    }
    if (used > 0) await send(Uint8List.sublistView(buffer, 0, used));
    if (size != file.size || index == 0) {
      throw const SharingFailure('share_file_missing');
    }
    return {'upload': upload, 'size': size, 'chunks': index};
  }

  Map<String, dynamic> _storyData(Event event, Place? place,
          {Set<String> files = const {}}) =>
      {
        'authorName': auth.userName ?? '',
        'event': event.toJson()
          ..['files'] = [
            for (final file in shareableFiles(event)
                .where((file) => files.contains(file.id)))
              file.toJson()..['filePath'] = '',
          ],
        if (place != null) 'place': place.toJson(),
      };

  Future<void> _write(
      {required String owner,
      required String id,
      required String kind,
      required Map<String, dynamic> data,
      SharedEntry? previous,
      Set<String>? shareIds,
      String? parent,
      String? contributionShare,
      SharedEntry? commentStory,
      bool deleted = false}) async {
    final removed = previous != null &&
        shareIds != null &&
        previous.wraps.keys.any((share) => !shareIds.contains(share));
    final rotate = !deleted && (removed || previous?.needsRotation == true);
    final version = commentStory?.keyVersion ??
        (previous == null ? 1 : previous.keyVersion + (rotate ? 1 : 0));
    final header = <String, dynamic>{
      'ownerId': owner,
      'kind': kind,
      'id': id,
      'keyVersion': version
    };
    final basis = commentStory ?? previous;
    final key = basis == null || rotate
        ? ShareCrypto.newKey()
        : await _recordKey(basis.header);
    final wraps = <String, String>{};
    if (shareIds != null) {
      for (final share in shareIds) {
        wraps[share] = !rotate && previous?.wraps[share] is String
            ? previous!.wraps[share] as String
            : await ShareCrypto.seal(
                await _shareKey(share), _wrapContext(header, share), key);
      }
    }
    final envelope = kind != 'comment' && (previous == null || rotate)
        ? await _account.encryptJson({
            'record': id,
            'keyVersion': version,
            'key': ShareCrypto.encodeKey(key)
          })
        : null;
    final commentWraps = <String, Map<String, String>>{};
    if (owner == userId && kind == 'story' && shareIds != null) {
      for (final comment in entries.values.where((item) =>
          item.owner == owner && item.kind == 'comment' && item.parent == id)) {
        for (final share
            in shareIds.where((item) => !comment.wraps.containsKey(item))) {
          final historic = await _recordKey(comment.header);
          final original = {...header, 'keyVersion': comment.keyVersion};
          commentWraps.putIfAbsent(comment.id, () => {})[share] =
              await ShareCrypto.seal(await _shareKey(share),
                  _wrapContext(original, share), historic);
        }
      }
    }
    final files = <String, dynamic>{};
    if (shareIds != null &&
        owner == userId &&
        kind == 'story' &&
        shareIds.isNotEmpty &&
        !deleted) {
      for (final item in (data['event'] as Map)['files'] as List) {
        final file = AttachedFile.fromJson(Map<String, dynamic>.from(item));
        final existing = (previous?.header['files'] as Map?)?[file.id];
        final manifest = existing != null && !rotate
            ? existing
            : await _uploadFile(header, key, file, previous);
        final collectionOnly = !_files.containsKey(id);
        files[file.id] = {
          ...Map<String, dynamic>.from(manifest),
          'collectionOnly': collectionOnly,
          'metadata': collectionOnly
              ? await ShareCrypto.seal(
                  key,
                  [
                    'attachment',
                    ..._payloadContext(header),
                    file.id,
                    manifest['upload']
                  ],
                  utf8.encode(jsonEncode(item)))
              : null,
        };
      }
    }
    // Readers of older selective grants receive only explicitly shared file metadata.
    final payload = files.values.any((file) => file['collectionOnly'] == true)
        ? {
            ...data,
            'event': {...data['event'], 'files': <dynamic>[]}
          }
        : data;
    final ciphertext = deleted
        ? ''
        : await ShareCrypto.seal(
            key, _payloadContext(header), utf8.encode(jsonEncode(payload)));
    await _request('/owners/$owner/records', {
      'id': id,
      'kind': kind,
      'parentId': parent,
      'contributionShare': contributionShare,
      'baseRevision': previous?.revision ?? 0,
      'keyVersion': version,
      'ciphertext': ciphertext,
      'authorEnvelope': envelope,
      if (shareIds != null) 'wraps': wraps,
      if (commentWraps.isNotEmpty) 'commentWraps': commentWraps,
      if (shareIds != null && owner == userId && kind == 'story')
        'files': files,
      if (deleted) 'deleted': true,
    });
    if (deleted) {
      entries[_entryId(owner, id)] = SharedEntry({
        ...header,
        'revision': (previous?.revision ?? 0) + 1,
        'author': userId,
        'deleted': true,
        'wraps': <String, String>{},
        'authorEnvelope': envelope ?? previous?.header['authorEnvelope'],
      }, const {});
    } else {
      entries[_entryId(owner, id)] = await _readEntry(owner, id);
    }
  }

  Future<void> comment(SharedEntry story, String text) async {
    await _write(
        owner: story.owner,
        id: const Uuid().v4(),
        kind: 'comment',
        data: {
          'authorName': auth.userName ?? '',
          'text': text,
          'date': DateTime.now().toIso8601String()
        },
        parent: story.id,
        commentStory: story);
    notifyListeners();
  }

  Future<void> contribute(ShareGrant grant, Event event,
      {SharedEntry? source, bool perspective = false}) async {
    await _write(
        owner: grant.owner!,
        id: event.id,
        kind: perspective ? 'perspective' : 'story',
        data: _storyData(event, source?.place),
        parent: perspective ? source?.id : null,
        contributionShare: grant.id,
        shareIds: {grant.id});
    notifyListeners();
  }

  String get _editsPreference => 'con-sharing-edits-v1:$userId';

  Future<Map<String, dynamic>> _readEditQueue(
      SharedPreferences preferences) async {
    final envelope = preferences.getString(_editsPreference);
    return envelope == null ? {} : await _account.decryptJson(envelope);
  }

  Future<void> _saveEditQueue(
      SharedPreferences preferences, Map<String, dynamic> edits) async {
    final storage = _editsPreference;
    final encrypted = await _account.encryptJson(edits);
    await preferences.setString(storage, encrypted);
  }

  Future<void> editShared(SharedEntry entry, Event updated) async {
    final preferences = await SharedPreferences.getInstance();
    final edits = await _readEditQueue(preferences);
    edits[_entryId(entry.owner, entry.id)] = {
      'base': entry.story!.toJson(),
      'local': updated.toJson(),
    };
    await _saveEditQueue(preferences, edits);
    await _sendQueuedEdits();
    notifyListeners();
  }

  Future<void> _sendQueuedEdits() async {
    if (_sendingEdits) return;
    _sendingEdits = true;
    final session = _session;
    try {
      final preferences = await SharedPreferences.getInstance();
      final edits = await _readEditQueue(preferences);
      if (edits.isEmpty) return;
      for (final item in edits.entries.toList()) {
        if (session != _session) return;
        final draft = Map<String, dynamic>.from(item.value);
        final coordinates = item.key.split('/');
        try {
          final shared = await _readEntry(coordinates[0], coordinates[1]);
          if (shared.author != userId) {
            edits.remove(item.key);
            conflicts.remove(item.key);
            continue;
          }
          if (shared.story == null || shared.permission != 'edit') continue;
          final remote = shared.story!.toJson();
          final merge = SharedStoryMerge.compare(
              Map<String, dynamic>.from(draft['base']),
              Map<String, dynamic>.from(draft['local']),
              remote);
          entries[item.key] = shared;
          if (merge.conflicts.isNotEmpty) {
            conflicts[item.key] = merge;
            continue;
          }
          if (jsonEncode(merge.merged) != jsonEncode(remote)) {
            merge.merged['updatedAt'] = DateTime.now().toIso8601String();
            await _write(
                owner: shared.owner,
                id: shared.id,
                kind: shared.kind,
                data: {...shared.data, 'event': merge.merged},
                previous: shared,
                parent: shared.parent,
                contributionShare: shared.contributionShare,
                shareIds:
                    shared.needsRotation && shared.contributionShare != null
                        ? {shared.contributionShare!}
                        : null);
          }
          conflicts.remove(item.key);
          edits.remove(item.key);
        } on SharingFailure catch (error) {
          if (error.code == 'share_not_found' ||
              error.code == 'share_access_denied') {
            conflicts.remove(item.key);
            edits.remove(item.key);
          }
        } on TimeoutException {
          break;
        } on http.ClientException {
          break;
        }
      }
      if (session == _session) await _saveEditQueue(preferences, edits);
    } finally {
      _sendingEdits = false;
    }
  }

  Future<void> resolveConflict(SharedEntry entry, bool keepMine) async {
    final key = _entryId(entry.owner, entry.id);
    final merge = conflicts[key];
    if (merge == null) return;
    final story = entry.story!;
    final merged = {...merge.merged};
    if (keepMine) {
      for (final field in merge.conflicts.entries) {
        merged[field.key] = field.value.local;
      }
    }
    await editShared(
        entry, Event.fromJson(merged)..updatedAt = story.updatedAt);
  }

  Future<void> deleteContribution(SharedEntry entry) async {
    await _write(
        owner: entry.owner,
        id: entry.id,
        kind: entry.kind,
        data: entry.data,
        previous: entry,
        parent: entry.parent,
        contributionShare: entry.contributionShare,
        deleted: true);
    notifyListeners();
  }
}
