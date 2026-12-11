import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relationship_manager/models/event.dart';
import 'package:relationship_manager/models/place.dart';
import 'package:relationship_manager/services/person_mentions.dart';
import 'package:relationship_manager/widgets/transcript_place_suggestions.dart';

import '../support/localized_app.dart';

void main() {
  test('names in previous stories refer only to their own saved place', () {
    final place = Place(name: 'Lake', latitude: 51, longitude: 10);
    final names = storyPlaceNames([
      for (final text in [
        'We call this place The Cove. We visited Berlin.',
        'Dieser Ort heißt Seeblick.',
        'This place is called "Little Bay".',
        'This place is called Paris?',
      ])
        Event(
            title: 'Story',
            dateTime: DateTime(2026),
            placeId: place.id,
            description: text),
    ]);
    expect(mentionedPlaces('We met at the Cove.', [place], names), [place]);
    expect(mentionedPlaces('Am Seeblick.', [place], names), [place]);
    expect(mentionedPlaces('By Little Bay.', [place], names), [place]);
    expect(mentionedPlaces('Berlin or Paris.', [place], names), isEmpty);
    expect(extractPersonMentions('Dieser Ort heißt Seeblick.', []), isEmpty);
  });

  test('matches whole saved names and keeps independent shorter mentions', () {
    final park = Place(name: 'Park', latitude: 51, longitude: 10);
    final cityPark = Place(name: 'Kölner Park', latitude: 50, longitude: 7);
    final cafe = Place(name: "Mara's Café", latitude: 50, longitude: 7);
    final places = [park, cityPark, cafe];

    expect(mentionedPlaces('A Parkplatz and a Parkallee.', places), isEmpty);
    expect(mentionedPlaces('We met at KÖLNER  PARK.', places), [cityPark]);
    expect(
        mentionedPlaces(
            'At Kölner Park, then the Park, then Mara’s Café and the Park.',
            places),
        [cityPark, park, cafe]);
    expect(mentionedPlaces('Kölner Park', [cityPark.copyWith(isDeleted: true)]),
        isEmpty);
  });

  testWidgets(
      'same-name suggestions preserve the choice and clarify the address',
      (tester) async {
    final north = Place(
        name: 'Grand Café',
        address: 'North Street',
        latitude: 50,
        longitude: 7);
    final south = Place(
        name: 'Grand Café',
        address: 'South Street',
        latitude: 50,
        longitude: 8);
    final transcript = TextEditingController();
    addTearDown(transcript.dispose);
    Place? selected;
    await tester.pumpWidget(wrapLocalized(Scaffold(
      body: TranscriptPlaceSuggestions(
        transcript: transcript,
        places: [north, south],
        onSelected: (place) => selected = place,
      ),
    )));
    expect(find.byType(ActionChip), findsNothing);
    transcript.text = 'Met at Grand Café.';
    await tester.pump();

    expect(find.byType(ActionChip), findsNWidgets(2));
    expect(selected, isNull);
    await tester.tap(find.widgetWithText(
        ActionChip, 'Use "Grand Café · South Street" (mentioned)'));
    expect(selected, south);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
