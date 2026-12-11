import '../models/event.dart';
import '../models/person.dart';
import '../models/place.dart';

class ShareGrant {
  final Map<String, dynamic> data;
  const ShareGrant(this.data);
  String get id => data['id'];
  String? get owner => data['ownerId'];
  String? get recipient => data['recipient'];
  String get name =>
      data['recipientName'] ??
      data['recipientEmail'] ??
      data['expectedEmail'] ??
      data['ownerName'] ??
      owner ??
      '';
  String get permission => data['permission'];
  String get status => data['status'];
  String get delivery => data['delivery'];
  bool get premiumNotice => data['premiumNotice'] == true;
  bool get collection => data['collection'] == true;
  bool get isActive => status == 'active';
}

class SharedEntry {
  final Map<String, dynamic> header, data;
  const SharedEntry(this.header, this.data);
  String get id => header['id'];
  String get owner => header['ownerId'];
  String get author => header['author'];
  String get kind => header['kind'];
  String? get parent => header['parentId'];
  String? get contributionShare => header['contributionShare'];
  int get revision => header['revision'];
  int get keyVersion => header['keyVersion'];
  String get permission => header['permission'];
  String get authorName => header['authorName'] ?? data['authorName'] ?? '';
  Event? get story => data['event'] == null
      ? null
      : Event.fromJson(Map<String, dynamic>.from(data['event']));
  Place? get place => data['place'] == null
      ? null
      : Place.fromJson(Map<String, dynamic>.from(data['place']));
  Person? get person => data['person'] == null
      ? null
      : Person.fromJson(Map<String, dynamic>.from(data['person']));
  Map<String, dynamic> get wraps =>
      Map<String, dynamic>.from(header['wraps'] as Map);
  bool get needsRotation => header['rotateKey'] == true;
}

class StoryShareSelection {
  final Set<String> included;
  final Set<String> excluded;
  final List<StoryShareRule> rules;

  StoryShareSelection(
      {Set<String>? included,
      Set<String>? excluded,
      List<StoryShareRule>? rules})
      : included = included ?? {},
        excluded = excluded ?? {},
        rules = rules ?? [];

  factory StoryShareSelection.allStories() =>
      StoryShareSelection(rules: [const StoryShareRule()]);

  factory StoryShareSelection.fromJson(Map<dynamic, dynamic> json) =>
      StoryShareSelection(
        included: Set<String>.from(json['included'] as List? ?? []),
        excluded: Set<String>.from(json['excluded'] as List? ?? []),
        rules: (json['rules'] as List? ?? [])
            .map((rule) => StoryShareRule.fromJson(rule as Map))
            .toList(),
      );

  Map<String, dynamic> toJson() => {
        'included': included.toList(),
        'excluded': excluded.toList(),
        'rules': rules.map((rule) => rule.toJson()).toList(),
      };

  bool contains(Event story) =>
      !excluded.contains(story.id) &&
      (included.contains(story.id) || rules.any((rule) => rule.matches(story)));
}

class StoryShareRule {
  final String query;
  final String? personId;
  const StoryShareRule({this.query = '', this.personId});
  factory StoryShareRule.fromJson(Map<dynamic, dynamic> json) => StoryShareRule(
      query: json['query'] as String? ?? '',
      personId: json['personId'] as String?);
  Map<String, dynamic> toJson() => {'query': query, 'personId': personId};

  bool matches(Event story) => matchReason(story) != null;

  String? matchReason(Event story) {
    if (personId != null && story.participantIds.contains(personId)) {
      return 'person';
    }
    final term = query.trim().toLowerCase();
    if (term.isEmpty) return personId == null ? 'all' : null;
    if (story.title.toLowerCase().contains(term)) return 'title';
    if (story.description?.toLowerCase().contains(term) == true) {
      return 'transcript';
    }
    return null;
  }
}

class SharingFailure implements Exception {
  final String code;
  const SharingFailure(this.code);
  @override
  String toString() => code;
}

class SharedStoryMerge {
  final Map<String, dynamic> merged;
  final Map<String, ({dynamic local, dynamic remote})> conflicts;
  const SharedStoryMerge(this.merged, this.conflicts);

  static SharedStoryMerge compare(Map<String, dynamic> base,
      Map<String, dynamic> local, Map<String, dynamic> remote) {
    final merged = {...remote};
    final conflicts = <String, ({dynamic local, dynamic remote})>{};
    for (final field in ['title', 'description']) {
      if (local[field] == base[field]) continue;
      if (remote[field] != base[field] && remote[field] != local[field]) {
        conflicts[field] = (local: local[field], remote: remote[field]);
      } else {
        merged[field] = local[field];
      }
    }
    return SharedStoryMerge(merged, conflicts);
  }
}
