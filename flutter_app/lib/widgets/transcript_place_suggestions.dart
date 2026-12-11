import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/gen/app_localizations.dart';
import '../models/event.dart';
import '../models/place.dart';
import '../services/database_service.dart';

String _normalizedName(String name) => name
    .trim()
    .replaceAll(RegExp(r'\s+'), ' ')
    .replaceAll('’', "'")
    .toLowerCase();

/// Only an explicit name for the story's own location can label its pin.
Map<String, Set<String>> storyPlaceNames(List<Event> events) {
  final names = <String, Set<String>>{};
  final declaration = RegExp(
      r'(?:^|[.!?\n])\s*(?:we call this place|this place is called|'
      r'wir nennen diesen ort|dieser ort hei(?:ß|ss)t)\s+'
      r'["“„«]?(?!(?:not|nicht|maybe|vielleicht)\b)([^.,!?\n"“”»]{2,64})["”“»]?(?=[.!\n]|$)',
      caseSensitive: false);
  for (final event in events) {
    final id = event.placeId;
    if (event.isDeleted || id == null) continue;
    for (final match in declaration.allMatches(event.description ?? '')) {
      (names[id] ??= {}).add(match[1]!.trim());
    }
  }
  return names;
}

/// Finds saved places by their full names. A short name is suppressed only
/// where it is part of a longer saved name. Same-name places stay selectable.
List<Place> mentionedPlaces(String text, List<Place> places,
    [Map<String, Set<String>> aliases = const {}]) {
  if (text.trim().isEmpty) return [];
  const word = r'\p{L}\p{M}\p{N}';
  final matches = <({Place place, int start, int end})>[];
  for (final place in places) {
    if (place.isDeleted) continue;
    for (final raw in [place.name, ...?aliases[place.id]]) {
      final name = _normalizedName(raw);
      if (name.isEmpty) continue;
      final pattern = name
          .split(' ')
          .map(RegExp.escape)
          .join(r'\s+')
          .replaceAll("'", "['’]");
      final expression = RegExp('(?:^|[^$word])($pattern)(?![$word])',
          caseSensitive: false, unicode: true);
      for (final match in expression.allMatches(text)) {
        matches.add((
          place: place,
          start: match.end - match[1]!.length,
          end: match.end
        ));
      }
    }
  }
  matches.sort((a, b) => a.start.compareTo(b.start));
  final found = <String, Place>{};
  for (final match in matches) {
    if (matches.any((other) =>
        other.start <= match.start &&
        other.end >= match.end &&
        (other.start < match.start || other.end > match.end))) {
      continue;
    }
    found[match.place.id] = match.place;
  }
  return found.values.toList();
}

class TranscriptPlaceSuggestions extends StatefulWidget {
  final TextEditingController transcript;
  final List<Place> places;
  final ValueChanged<Place> onSelected;

  const TranscriptPlaceSuggestions({
    super.key,
    required this.transcript,
    required this.places,
    required this.onSelected,
  });

  @override
  State<TranscriptPlaceSuggestions> createState() =>
      _TranscriptPlaceSuggestionsState();
}

class _TranscriptPlaceSuggestionsState
    extends State<TranscriptPlaceSuggestions> {
  late final _aliases =
      context.read<DatabaseService?>()?.getEvents().then(storyPlaceNames);

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return FutureBuilder<Map<String, Set<String>>>(
      future: _aliases,
      builder: (context, snapshot) => ValueListenableBuilder<TextEditingValue>(
          valueListenable: widget.transcript,
          builder: (context, value, _) {
            final suggestions = mentionedPlaces(
                value.text, widget.places, snapshot.data ?? const {});
            if (suggestions.isEmpty) return const SizedBox.shrink();
            String label(Place place) {
              final name = _normalizedName(place.name);
              final ambiguous = suggestions.any((other) =>
                  other.id != place.id && _normalizedName(other.name) == name);
              if (!ambiguous) return place.name;
              final coordinates = '${place.latitude.toStringAsFixed(5)}, '
                  '${place.longitude.toStringAsFixed(5)}';
              return '${place.name} · ${place.address ?? coordinates}';
            }

            return Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Wrap(
                spacing: 8,
                children: [
                  for (final place in suggestions)
                    ActionChip(
                      avatar: const Icon(Icons.place_outlined, size: 18),
                      label: Text(l10n.storyUseMentionedPlace(label(place))),
                      onPressed: () => widget.onSelected(place),
                    ),
                ],
              ),
            );
          }),
    );
  }
}
