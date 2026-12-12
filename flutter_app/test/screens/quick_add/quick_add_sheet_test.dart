import 'package:relationship_manager/screens/map/location_picker_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Widget tests for QuickAddSheet: the save rules (text-or-recording
// required, person creation, nearby place proposal/reuse), live transcript
// text never overwriting what the user typed, and the unsaved-content
// confirmation before the sheet is dismissed.
//
// Follows the pattern documented in add_event_screen_test.dart: sqflite_ffi's
// isolate-based transaction lock needs tester.runAsync() for anything that
// touches the database, and buttons are invoked via their onPressed callback
// directly rather than tester.tap() so they work reliably inside runAsync.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';

import 'package:relationship_manager/l10n/gen/app_localizations.dart';
import 'package:relationship_manager/models/models.dart';
import 'package:relationship_manager/screens/quick_add/quick_add_sheet.dart';
import 'package:relationship_manager/services/database_service.dart';
import 'package:relationship_manager/services/auth_service.dart';
import 'package:relationship_manager/services/recorder_controller.dart';
import 'package:relationship_manager/services/recording_file_store_native.dart';
import 'package:relationship_manager/services/transcription_client.dart';

import '../../support/fake_audio_capture.dart';
import '../../support/fake_speech_detector.dart';
import '../../support/test_database.dart';
import '../../support/account_prompt_auth.dart';

// The various onPressed callbacks are statically typed as VoidCallback
// (void Function()), but the actual closures passed in are async and
// really return a Future at runtime. Casting to the untyped `Function`
// before calling makes the call site dynamically dispatched, so the real
// runtime return value (the Future) is captured instead of being coerced
// to void - the same trick add_event_screen_test.dart's _pressAsync uses.
Future<void> _pressAsync(WidgetTester tester, Finder finder) async {
  await tester.runAsync(() async {
    final widget = tester.widget(finder);
    final Function callback;
    if (widget is FilledButton) {
      callback = widget.onPressed! as Function;
    } else if (widget is TextButton) {
      callback = widget.onPressed! as Function;
    } else if (widget is ActionChip) {
      callback = widget.onPressed! as Function;
    } else if (widget is ChoiceChip) {
      callback = () => widget.onSelected!(true);
    } else {
      throw StateError('_pressAsync: unsupported widget type ${widget.runtimeType}');
    }
    final dynamic maybeFuture = callback();
    if (maybeFuture is Future) await maybeFuture;
  });
}

RecorderController _buildRecorder({
  required FakeAudioCapture capture,
  required DatabaseService db,
  required Directory tempDir,
  String transcribedText = 'said hello',
  String? Function()? getToken,
  String? errorSlug,
  double remainingSeconds = 300,
}) {
  return RecorderController(
    createSpeechDetector: () async => EndingDetector(minSpeechFrames: 1),
    audioCapture: capture,
    fileStore: NativeRecordingFileStore(baseDirectory: tempDir),
    database: db,
    transcriptionClient: TranscriptionClient(
      baseUrl: 'https://api.example.com',
      getToken: getToken ?? () => 'tok',
      httpClient: MockClient(
          (request) async => request.method == 'GET'
              ? http.Response(jsonEncode({'available': true, 'remainingSeconds': remainingSeconds, 'usedSeconds': 300 - remainingSeconds, 'dailyLimitSeconds': 300, 'resetAt': '2026-10-29T00:00:00Z'}), 200)
              : errorSlug != null
                  ? http.Response(jsonEncode({'slug': errorSlug, 'message': 'Sign in to record more.'}), 429)
                  : http.Response(jsonEncode({'text': transcribedText}), 200)),
    ),
    segmentDuration: const Duration(milliseconds: 100),
    backoff: (_) => Duration.zero,
  );
}

Widget _wrap(DatabaseService db, Widget child, {AccountPromptAuth? auth}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<DatabaseService>.value(value: db),
      ChangeNotifierProvider<AuthService>(create: (_) => auth ?? AccountPromptAuth()),
    ],
    child: MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: child),
    ),
  );
}

// Two rounds: the sheet's _loadLookups() runs from a post-frame callback
// and itself awaits real DB I/O (db.getPersons()/getPlaces()), so it needs
// one settle to let the callback fire and start the I/O, then another to
// let the resulting setState's rebuild land - one round alone is flaky.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 100; i++) {
    if (i >= 2 && find.byType(LinearProgressIndicator).evaluate().isEmpty) return;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
  }
}

void main() {
  late Directory tempDir;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tempDir = Directory.systemTemp.createTempSync('quick_add_sheet_test');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  testWidgets('keyboard can reach the recorder before and during capture', (tester) async {
    final db = createTestDatabaseService();
    await tester.runAsync(db.initialize);
    final capture = FakeAudioCapture();
    final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir,
        getToken: () => null);
    addTearDown(recorder.dispose);
    final position = ValueNotifier(const LatLng(10, 10));
    addTearDown(position.dispose);
    await tester.pumpWidget(_wrap(db,
        QuickAddSheet(position: position, recorderController: recorder)));
    await _settle(tester);
    final l10n = AppLocalizations.of(tester.element(find.byType(QuickAddSheet)));
    expect(capture.isRecording, isFalse);
    expect(recorder.state, RecorderState.idle);
    expect(find.text(l10n.storyAudioFirstTitle), findsOneWidget);
    expect(find.text(l10n.recordingGuestTranscriptionWarning), findsNothing);
    expect(find.text(l10n.loginAccountButton), findsNothing);
    for (final target in [RecorderState.recording, RecorderState.idle]) {
      await tester.showKeyboard(find.widgetWithText(TextField, 'What happened here?'));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<IconButton>()?.tooltip,
        target == RecorderState.recording ? 'Start recording' : 'Stop recording',
        reason: 'Shift+Tab from the transcript must focus the recorder: ${FocusManager.instance.primaryFocus}',
      );
      final button = find.widgetWithIcon(IconButton,
          target == RecorderState.recording ? Icons.mic : Icons.stop);
      final callback = tester.widget<IconButton>(button).onPressed! as Function;
      await tester.runAsync(() async => await callback());
      await tester.pump();
      expect(recorder.state, target);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final usedSeconds in [180, 181]) {
    testWidgets('guest warning starts above three committed minutes '
        'and sign-in saves active audio (used=$usedSeconds)', (tester) async {
      final db = createTestDatabaseService();
      await tester.runAsync(db.initialize);
      final capture = FakeAudioCapture();
      final store = NativeRecordingFileStore(baseDirectory: tempDir);
      final recorder = RecorderController(
        createSpeechDetector: () async => EndingDetector(minSpeechFrames: 1),
        audioCapture: capture, fileStore: store, database: db,
        transcriptionClient: TranscriptionClient(
          baseUrl: 'https://api.example.com', getToken: () => null,
          httpClient: MockClient((request) async => http.Response(jsonEncode({
            'available': true, 'usedSeconds': usedSeconds,
            'remainingSeconds': 300 - usedSeconds, 'dailyLimitSeconds': 300,
            'warningAfterSeconds': 180, 'resetAt': '2026-10-29T00:00:00Z',
            if (request.method != 'GET') 'text': 'Audio detail.',
          }), 200))),
      );
      addTearDown(recorder.dispose);
      final position = ValueNotifier(const LatLng(10, 10));
      addTearDown(position.dispose);
      final auth = AccountPromptAuth();
      await tester.pumpWidget(_wrap(db,
          QuickAddSheet(position: position, recorderController: recorder), auth: auth));
      await _settle(tester);
      final l10n = AppLocalizations.of(tester.element(find.byType(QuickAddSheet)));
      expect(find.text(l10n.recordingGuestTranscriptionWarning), findsNothing);
      await tester.enterText(find.widgetWithText(TextField, 'What happened here?'),
          'Keep my typed notes.');
      final start = tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.mic)).onPressed!;
      await tester.runAsync(() async => await (start as Function)());
      await tester.pump();
      expect(capture.isRecording, isTrue);
      if (usedSeconds == 180) {
        expect(find.text(l10n.recordingGuestTranscriptionWarning), findsNothing);
        expect(find.text(l10n.loginAccountButton), findsNothing);
        await tester.runAsync(recorder.stop);
      } else {
        expect(find.text(l10n.recordingGuestTranscriptionWarning), findsOneWidget);
        await tester.runAsync(() async {
          capture.emitChunk(Uint8List(1600));
          await Future<void>.delayed(Duration.zero);
        });
        await _pressAsync(tester, find.widgetWithText(TextButton, l10n.loginAccountButton));
        await tester.pump();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(capture.isRecording, isTrue);
        auth.beforeAttempt = () async {
          expect(capture.isRecording, isFalse);
          final saved = (await db.getEvents()).single;
          expect(saved.description, contains('Keep my typed notes.'));
          expect(saved.files.single.id, recorder.lastStopResult!.attachedFile.id);
          expect(await store.exists(saved.files.single.id), isTrue);
        };
        await _pressAsync(tester, find.widgetWithText(FilledButton, l10n.loginGoogleButton));
        await tester.pump();
        expect(auth.choices, [false]);
        expect(recorder.state, RecorderState.idle);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  group('save rules', () {
    for (final manualName in ['', 'My special place']) {
      testWidgets('previews address and saves ${manualName.isEmpty ? 'default address' : 'manual name'}',
          (tester) async {
        await http.runWithClient(() async {
          late DatabaseService db;
          await tester.runAsync(() async {
            db = createTestDatabaseService();
            await db.initialize();
          });
          final recorder = _buildRecorder(capture: FakeAudioCapture(), db: db, tempDir: tempDir);
          final position = ValueNotifier<LatLng>(const LatLng(50, 10));
          await tester.pumpWidget(_wrap(db,
              QuickAddSheet(position: position, recorderController: recorder)));
          await _settle(tester);
          await _settle(tester);
          expect(find.text('Mapped Street 12'), findsOneWidget);
          final fields = find.byType(TextField);
          final nameField = fields.evaluate().firstWhere((element) =>
              (element.widget as TextField).decoration?.hintText == 'Mapped Street 12');
          if (manualName.isNotEmpty) {
            await tester.enterText(find.byWidget(nameField.widget), manualName);
          }
          await tester.enterText(fields.first, 'A story at this address');
          await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
          await tester.runAsync(() async {
            final places = await db.getPlaces();
            expect(places, hasLength(1));
            expect(places.single.name, manualName.isEmpty ? 'Mapped Street 12' : manualName);
          });
          await tester.pumpWidget(const SizedBox.shrink());
          recorder.dispose();
          position.dispose();
        }, () => MockClient((_) async => http.Response(jsonEncode({'features': [{
          'geometry': {'coordinates': [10, 50]},
          'properties': {'street': 'Mapped Street', 'housenumber': '12'},
        }]}), 200)));
      });
    }

    testWidgets('blocks save with neither text nor a recording', (tester) async {
      late DatabaseService db;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
      final position = ValueNotifier<LatLng>(const LatLng(10, 10));

      await tester.pumpWidget(_wrap(
          db, QuickAddSheet(position: position, recorderController: recorder)));
      await _settle(tester);

      await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
      await tester.pump();

      expect(find.text('Add text, a recording, or a photo before saving.'), findsOneWidget);
      late List<Event> events;
      await tester.runAsync(() async => events = await db.getEvents());
      expect(events, isEmpty);
    });

    testWidgets('typed text without any recording is a valid story', (tester) async {
      late DatabaseService db;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
      final position = ValueNotifier<LatLng>(const LatLng(10, 10));

      await tester.pumpWidget(_wrap(
          db, QuickAddSheet(position: position, recorderController: recorder)));
      await _settle(tester);

      await tester.enterText(
          find.widgetWithText(TextField, 'What happened here?'), 'We had a picnic here.');
      await tester.pump();

      await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
      await _settle(tester);

      late List<Event> events;
      await tester.runAsync(() async => events = await db.getEvents());
      expect(events, hasLength(1));
      expect(events.first.description, 'We had a picnic here.');
      expect(events.first.files, isEmpty);
    });
  });

  group('persons', () {
    testWidgets('typing a new name and confirming creates the person on save',
        (tester) async {
      late DatabaseService db;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
      final position = ValueNotifier<LatLng>(const LatLng(10, 10));

      await tester.pumpWidget(_wrap(
          db, QuickAddSheet(position: position, recorderController: recorder)));
      await _settle(tester);

      await tester.enterText(find.widgetWithText(TextField, 'Type a name'), 'Grandma Rose');
      await tester.pump();

      // No person named "Grandma Rose" exists yet before save.
      late List<Person> before;
      await tester.runAsync(() async => before = await db.getPersons());
      expect(before, isEmpty);

      await _pressAsync(tester, find.widgetWithText(ActionChip, 'Add "Grandma Rose"'));
      await tester.pump();
      expect(find.widgetWithText(Chip, 'Grandma Rose'), findsOneWidget);

      await tester.enterText(
          find.widgetWithText(TextField, 'What happened here?'), 'A visit.');
      await tester.pump();
      await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
      await _settle(tester);

      late List<Person> persons;
      late List<Event> events;
      await tester.runAsync(() async {
        persons = await db.getPersons();
        events = await db.getEvents();
      });
      expect(persons, hasLength(1));
      expect(persons.single.name, 'Grandma Rose');
      expect(events.single.participantIds, [persons.single.id]);
    });

    testWidgets('selecting an existing person reuses it instead of creating a new one',
        (tester) async {
      late DatabaseService db;
      late Person existing;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
        existing = Person(name: 'Uncle Bob');
        await db.savePerson(existing);
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
      final position = ValueNotifier<LatLng>(const LatLng(10, 10));

      await tester.pumpWidget(_wrap(
          db, QuickAddSheet(position: position, recorderController: recorder)));
      await _settle(tester);

      await tester.enterText(find.widgetWithText(TextField, 'Type a name'), 'Bob');
      await tester.pump();
      await _pressAsync(tester, find.widgetWithText(ActionChip, 'Uncle Bob'));
      await tester.pump();

      await tester.enterText(
          find.widgetWithText(TextField, 'What happened here?'), 'A chat.');
      await tester.pump();
      await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
      await _settle(tester);

      late List<Person> persons;
      late List<Event> events;
      await tester.runAsync(() async {
        persons = await db.getPersons();
        events = await db.getEvents();
      });
      expect(persons, hasLength(1), reason: 'no new person should have been created');
      expect(events.single.participantIds, [existing.id]);
    });
  });

  group('nearby place proposal', () {
    testWidgets('proposes an existing place within ~50m and reuses it on tap',
        (tester) async {
      late DatabaseService db;
      late Place existingPlace;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
        existingPlace = Place(name: 'Grandma\'s house', latitude: 10.0, longitude: 10.0);
        await db.savePlace(existingPlace);
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
      // ~30m away (well within the 50m radius).
      final position = ValueNotifier<LatLng>(const LatLng(10.0002, 10.0002));

      await tester.pumpWidget(_wrap(
          db, QuickAddSheet(position: position, recorderController: recorder)));
      await _settle(tester);
      await _settle(tester);

      final proposalFinder = find.widgetWithText(ActionChip, 'Use "Grandma\'s house" (nearby)');
      expect(proposalFinder, findsOneWidget);

      await _pressAsync(tester, proposalFinder);
      await tester.pump();

      final nameField =
          tester.widget<TextField>(find.widgetWithText(TextField, 'Place name (optional)'));
      expect(nameField.controller!.text, 'Grandma\'s house');
      expect(nameField.enabled, isFalse);

      await tester.enterText(
          find.widgetWithText(TextField, 'What happened here?'), 'Sunday lunch.');
      await tester.pump();
      await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
      await _settle(tester);

      late List<Place> places;
      late List<Event> events;
      await tester.runAsync(() async {
        places = await db.getPlaces();
        events = await db.getEvents();
      });
      expect(places, hasLength(1), reason: 'must reuse the existing place, not duplicate it');
      expect(events.single.placeId, existingPlace.id);
    });

    testWidgets('with no nearby place, saving creates a new one at the pin',
        (tester) async {
      late DatabaseService db;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
      final position = ValueNotifier<LatLng>(const LatLng(50, 50));

      await tester.pumpWidget(_wrap(
          db, QuickAddSheet(position: position, recorderController: recorder)));
      await _settle(tester);
      await _settle(tester);

      expect(find.byType(ActionChip), findsNothing);

      await tester.enterText(
          find.widgetWithText(TextField, 'Place name (optional)'), 'The old oak tree');
      await tester.enterText(
          find.widgetWithText(TextField, 'What happened here?'), 'We carved our initials.');
      await tester.pump();
      await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
      await _settle(tester);

      late List<Place> places;
      await tester.runAsync(() async => places = await db.getPlaces());
      expect(places, hasLength(1));
      expect(places.single.name, 'The old oak tree');
      expect(places.single.latitude, 50);
    });
  });

  testWidgets('quick add saves a selected place mentioned in the transcript',
      (tester) async {
    final db = createTestDatabaseService();
    final savedPlace = Place(name: 'Willow Park', latitude: 51, longitude: 10);
    final nearPin = Place(name: 'Near the pin', latitude: 50, longitude: 10);
    await tester.runAsync(() async {
      await db.initialize();
      await db.savePlace(savedPlace);
      await db.savePlace(nearPin);
      await db.saveEvent(Event(
          title: 'Earlier recording', dateTime: DateTime(2026, 12, 1),
          description: 'We call this place The Willows.',
          placeId: savedPlace.id));
    });
    final recorder = _buildRecorder(
        capture: FakeAudioCapture(), db: db, tempDir: tempDir);
    final position = ValueNotifier(const LatLng(50, 10));
    addTearDown(recorder.dispose);
    addTearDown(position.dispose);
    await tester.pumpWidget(_wrap(
        db, QuickAddSheet(position: position, recorderController: recorder)));
    await _settle(tester);
    await _settle(tester);
    final text = find.widgetWithText(TextField, 'What happened here?');
    await tester.enterText(text, 'We met at The Willows.');
    await tester.pump();
    expect(find.widgetWithText(ActionChip, 'Use "Near the pin" (nearby)'),
        findsOneWidget);
    await _pressAsync(
        tester, find.widgetWithText(ActionChip, 'Use "Willow Park" (mentioned)'));
    await tester.pump();
    await tester.enterText(text, 'Later we went Near the pin.');
    await tester.pump();
    expect(find.widgetWithText(ActionChip, 'Use "Near the pin" (mentioned)'),
        findsNothing);

    await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
    await _settle(tester);
    await tester.runAsync(() async {
      final events = await db.getEvents();
      expect(events, hasLength(2));
      expect(events.singleWhere((e) => e.title != 'Earlier recording').placeId,
          savedPlace.id);
      expect(await db.getPlaces(), hasLength(2));
    });
  });

  group('live transcript never overwrites what the user typed', () {
    testWidgets('typed text stays intact and the live transcript is appended after it',
        (tester) async {
      late DatabaseService db;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(
          capture: capture, db: db, tempDir: tempDir, transcribedText: 'the sun was out');
      final position = ValueNotifier<LatLng>(const LatLng(10, 10));

      await tester.pumpWidget(_wrap(
          db, QuickAddSheet(position: position, recorderController: recorder)));
      await _settle(tester);

      final fieldFinder = find.widgetWithText(TextField, 'What happened here?');
      await tester.enterText(fieldFinder, 'We went to the park.');
      await tester.pump();

      // Place the cursor in the middle of what the user typed, simulating
      // an in-progress edit, and remember exactly where it is.
      final controller = tester.widget<TextField>(fieldFinder).controller!;
      controller.selection = const TextSelection.collapsed(offset: 7); // after "We went"
      await tester.pump();

      // Drive the recorder directly rather than through the button's
      // onPressed is void Function(), so tester.tap()
      // never actually awaits _toggleRecording()'s async body - including
      // start()'s own database write, which (like every sqflite call in
      // this suite) needs a real event-loop turn under tester.runAsync to
      // resolve at all. See the "recording in progress" test below for the
      // same pitfall with a full explanation.
      await tester.runAsync(() => recorder.start());
      await tester.pump();

      await tester.runAsync(() async {
        capture.emitChunk(Uint8List(3200)); // 100ms of 16kHz mono 16-bit PCM.
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();

      final textAfterLive = controller.text;
      expect(textAfterLive, startsWith('We went to the park.'),
          reason: 'the user\'s own text must never be overwritten or reordered');
      expect(textAfterLive, contains('the sun was out'));
      // The cursor the user left mid-edit must be untouched by the
      // programmatic append at the end.
      expect(controller.selection, const TextSelection.collapsed(offset: 7));
    });
  });

  testWidgets(
      'short recordings append final transcription and reset between recordings',
      (tester) async {
    final db = createTestDatabaseService();
    await tester.runAsync(db.initialize);
    final capture = FakeAudioCapture();
    final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
    addTearDown(recorder.dispose);
    final position = ValueNotifier(const LatLng(10, 10));
    addTearDown(position.dispose);
    await tester.pumpWidget(_wrap(
        db, QuickAddSheet(position: position, recorderController: recorder)));
    await _settle(tester);
    final field = find.widgetWithText(TextField, 'What happened here?');
    await tester.enterText(field, 'My notes.');
    for (var i = 0; i < 2; i++) {
      final start = tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.mic)).onPressed!;
      await tester.runAsync(() async => await (start as Function)());
      await tester.pump();
      await tester.runAsync(() async {
        capture.emitChunk(Uint8List(1600));
        await Future<void>.delayed(Duration.zero);
      });
      final stop = tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.stop)).onPressed!;
      await tester.runAsync(() async => await (stop as Function)());
      await tester.pump();
      expect(tester.widget<TextField>(field).controller!.text,
          'My notes.${List.filled(i + 1, ' said hello').join()}');
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('empty quota-blocked draft can sign in without creating a story', (tester) async {
    final db = createTestDatabaseService();
    await tester.runAsync(db.initialize);
    final recorder = _buildRecorder(capture: FakeAudioCapture(), db: db,
        tempDir: tempDir, getToken: () => null, remainingSeconds: 0);
    addTearDown(recorder.dispose);
    final position = ValueNotifier(const LatLng(10, 10));
    addTearDown(position.dispose);
    final auth = AccountPromptAuth();
    auth.beforeAttempt = () async => expect(await db.getEvents(), isEmpty);
    await tester.pumpWidget(_wrap(db,
        QuickAddSheet(position: position, recorderController: recorder), auth: auth));
    await _settle(tester);
    final start = tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.mic)).onPressed!;
    await tester.runAsync(() async => await (start as Function)());
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget);
    await _pressAsync(tester, find.widgetWithText(FilledButton, 'Continue with Google'));
    await tester.pump();
    expect(auth.choices, [false]);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'anonymous quota failure and retry explain sign-in without losing notes',
      (tester) async {
    final db = createTestDatabaseService();
    await tester.runAsync(db.initialize);
    final capture = FakeAudioCapture();
    final recorder = _buildRecorder(
        capture: capture, db: db, tempDir: tempDir, getToken: () => null,
        errorSlug: 'anonymous_daily_limit');
    addTearDown(recorder.dispose);
    final position = ValueNotifier(const LatLng(10, 10));
    addTearDown(position.dispose);
    final auth = AccountPromptAuth();
    await tester.pumpWidget(_wrap(
        db, QuickAddSheet(position: position, recorderController: recorder), auth: auth));
    await _settle(tester);
    final field = find.widgetWithText(TextField, 'What happened here?');
    await tester.enterText(field, 'My notes.');
    await tester.enterText(find.widgetWithText(TextField, 'Place name (optional)'), 'My place');
    await tester.runAsync(() async {
      await recorder.start();
      capture.emitChunk(Uint8List(1600));
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pump();
    final stop = tester
        .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.stop)).onPressed!;
    await tester.runAsync(() async => await (stop as Function)());
    await tester.pump();
    final l10n = AppLocalizations.of(tester.element(field));
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining(l10n.liveTranscriptionAnonymousLimit), findsWidgets);
    expect(auth.choices, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async => expect(await db.getEvents(), isEmpty));
    final retry = find.widgetWithText(TextButton, l10n.quickAddTranscribeNow);
    expect(retry, findsOneWidget);
    await _pressAsync(tester, retry);
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget);
    auth.beforeAttempt = () async {
      final saved = (await db.getEvents()).single;
      expect(saved.description, 'My notes.');
      expect(saved.files.single.id, recorder.lastStopResult!.attachedFile.id);
      expect((await db.getPlaces()).single.name, 'My place');
    };
    await tester.runAsync(() async {
      await (tester.widget<TextButton>(find.widgetWithText(TextButton, 'Create an account with email')).onPressed! as Function)();
    });
    await tester.pump();
    expect(auth.choices, [true]);
    // A failed account attempt keeps the sheet and draft editable; retry saves
    // the same event and place rather than creating duplicates.
    await _pressAsync(tester, find.widgetWithText(FilledButton, l10n.loginGoogleButton));
    await tester.pump();
    expect(auth.choices, [true, false]);
    await tester.runAsync(() async {
      expect(await db.getEvents(), hasLength(1));
      expect(await db.getPlaces(), hasLength(1));
    });
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextButton>(retry).onPressed, isNotNull);
    expect(tester.widget<TextField>(field).controller!.text, 'My notes.');
    // Missing local audio must also release the retry control.
    await tester.runAsync(() => NativeRecordingFileStore(baseDirectory: tempDir)
        .delete(recorder.lastStopResult!.attachedFile.id));
    await _pressAsync(tester, retry);
    await tester.pump();
    expect(tester.widget<TextButton>(retry).onPressed, isNotNull);
    expect(tester.widget<TextField>(field).controller!.text, 'My notes.');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  group('unsaved-content confirmation', () {
    testWidgets('closing with nothing entered needs no confirmation', (tester) async {
      late DatabaseService db;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
      final position = ValueNotifier<LatLng>(const LatLng(10, 10));
      final key = GlobalKey<QuickAddSheetState>();

      await tester.pumpWidget(_wrap(db,
          QuickAddSheet(key: key, position: position, recorderController: recorder)));
      await _settle(tester);

      final canClose = await key.currentState!.confirmDiscardIfNeeded();
      expect(canClose, isTrue);
    });

    testWidgets('closing with typed text asks first, and Keep editing cancels the close',
        (tester) async {
      late DatabaseService db;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
      final position = ValueNotifier<LatLng>(const LatLng(10, 10));
      final key = GlobalKey<QuickAddSheetState>();

      await tester.pumpWidget(_wrap(db,
          QuickAddSheet(key: key, position: position, recorderController: recorder)));
      await _settle(tester);

      await tester.enterText(
          find.widgetWithText(TextField, 'What happened here?'), 'Half-written story');
      await tester.pump();

      final future = key.currentState!.confirmDiscardIfNeeded();
      await tester.pump();
      expect(find.text('Keep your changes?'), findsOneWidget);

      await tester.tap(find.text('Keep editing'));
      await tester.pump();
      expect(await future, isFalse);
      // The text is still there - nothing was lost.
      expect(find.text('Half-written story'), findsOneWidget);
    });

    testWidgets(
        'a recording in progress is stopped and kept (not deleted) when the sheet is dismissed',
        (tester) async {
      late DatabaseService db;
      await tester.runAsync(() async {
        db = createTestDatabaseService();
        await db.initialize();
      });
      final capture = FakeAudioCapture();
      final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir);
      final position = ValueNotifier<LatLng>(const LatLng(10, 10));
      final key = GlobalKey<QuickAddSheetState>();

      await tester.pumpWidget(_wrap(db,
          QuickAddSheet(key: key, position: position, recorderController: recorder)));
      await _settle(tester);

      await tester.runAsync(() => recorder.start());
      await tester.pump();
      expect(recorder.state, RecorderState.recording);

      // Stop the recording through the sheet's own record-button toggle
      // (not tester.tap(), which never awaits the async callback behind
      // it) BEFORE calling confirmDiscardIfNeeded(), so that call has no
      // database work left to do itself (recorder.state is already idle
      // by then) - only showDialog(), which is safe to call from the
      // normal test zone. Splitting it this way avoids ever needing to
      // call anything that shows a dialog from inside tester.runAsync():
      // that reliably hangs the test binding (Navigator/Overlay mutation
      // isn't safe there), which is why this doesn't just wrap
      // confirmDiscardIfNeeded() itself in runAsync.
      final recordButtonTap = tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.stop)).onPressed!;
      await tester.runAsync(() async => await (recordButtonTap as Function)());
      await tester.pump();
      expect(recorder.state, RecorderState.idle,
          reason: 'must stop (and finalize) the recording, not abandon it mid-write');

      final future = key.currentState!.confirmDiscardIfNeeded();
      await tester.pump();

      expect(find.text(
          'Save a draft on this device, discard your changes, or keep editing.'),
          findsOneWidget);

      await tester.tap(find.text('Discard'));
      await tester.pump();
      expect(await future, isTrue);

      final recordingId = recorder.lastStopResult!.attachedFile.id;
      late LocalRecordingState? recording;
      await tester.runAsync(() async => recording = await db.getLocalRecording(recordingId));
      expect(recording, isNotNull, reason: 'the recording bytes/bookkeeping must survive');
      expect(recording!.eventId, isNull, reason: 'orphaned until attached to a story');
    });
  });
  testWidgets('final transcript automatically links known aliases and new people on save',
      (tester) async {
    final db = createTestDatabaseService();
    final anna = Person(name: 'Anna Müller', aliases: ['Anni']);
    await tester.runAsync(() async {
      await db.initialize();
      await db.savePerson(anna);
    });
    final capture = FakeAudioCapture();
    final recorder = _buildRecorder(capture: capture, db: db, tempDir: tempDir,
        transcribedText: 'Anni traf meinen Onkel Paul.');
    addTearDown(recorder.dispose);
    final position = ValueNotifier(const LatLng(10, 10));
    addTearDown(position.dispose);
    await tester.pumpWidget(_wrap(db,
        QuickAddSheet(position: position, recorderController: recorder)));
    await _settle(tester);
    await tester.enterText(find.widgetWithText(TextField, 'What happened here?'), 'My notes.');
    final start = tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.mic)).onPressed!;
    await tester.runAsync(() async => await (start as Function)());
    await tester.pump();
    await tester.runAsync(() async {
      capture.emitChunk(Uint8List(1600)); // Only the final tail is transcribed.
      await Future<void>.delayed(Duration.zero);
    });
    final stop = tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.stop)).onPressed!;
    await tester.runAsync(() async => await (stop as Function)());
    await tester.pump();
    expect(find.widgetWithText(Chip, 'Anna Müller'), findsOneWidget);
    expect(find.widgetWithText(Chip, 'Paul'), findsOneWidget);
    await tester.runAsync(() async => expect(await db.getPersons(), hasLength(1)));
    await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
    await _settle(tester);
    await tester.runAsync(() async {
      final people = await db.getPersons();
      final event = (await db.getEvents()).single;
      expect(people, hasLength(2));
      expect(event.participantIds.toSet(), {anna.id, people.singleWhere((p) => p.name == 'Paul').id});
      expect(event.description, 'My notes. Anni traf meinen Onkel Paul.');
      expect(event.files.single.kind, AttachedFile.kindRecording);
    });
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Change position preserves typed draft and only unpins after confirmation', (tester) async {
    await http.runWithClient(() async {
      final db = createTestDatabaseService();
      final pinned = Place(name: 'Original place', latitude: 10, longitude: 10);
      await tester.runAsync(() async { await db.initialize(); await db.savePlace(pinned); });
      final recorder = _buildRecorder(capture: FakeAudioCapture(), db: db, tempDir: tempDir);
      addTearDown(recorder.dispose);
      final position = ValueNotifier<LatLng>(const LatLng(10, 10));
      await tester.pumpWidget(_wrap(db, QuickAddSheet(position: position, initialPlace: pinned, recorderController: recorder)));
      await _settle(tester);
      await tester.enterText(find.widgetWithText(TextField, 'What happened here?'), 'Keep these story notes');
      final change = find.widgetWithText(TextButton, 'Change position');
      await tester.ensureVisible(change);
      await tester.tap(change);
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(LocationPickerScreen))).pop();
      await tester.pumpAndSettle();
      expect(position.value, const LatLng(10, 10));
      expect(tester.widget<TextField>(find.widgetWithText(TextField, 'Original place')).enabled, isFalse);
      await tester.ensureVisible(change);
      await tester.tap(change);
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(LocationPickerScreen))).pop(const LatLng(20, 20));
      await tester.pumpAndSettle();
      expect(position.value, const LatLng(20, 20));
      expect(find.text('Keep these story notes'), findsOneWidget);
      final l10n = AppLocalizations.of(tester.element(find.byType(QuickAddSheet)));
      expect(tester.widget<TextField>(find.widgetWithText(TextField, l10n.quickAddPlaceNameLabel)).enabled, isTrue);
      await _pressAsync(tester, find.widgetWithText(FilledButton, 'Save story'));
      await tester.runAsync(() async {
        final event = (await db.getEvents()).single;
        expect(event.description, 'Keep these story notes');
        final place = await db.getPlace(event.placeId!);
        expect(place!.id, isNot(pinned.id));
        expect(place.latitude, 20);
        expect(place.longitude, 20);
      });
      await tester.pumpWidget(const SizedBox.shrink());
    }, () => MockClient((request) async => request.url.host == 'photon.komoot.io'
        ? http.Response('{"features": []}', 200)
        : http.Response.bytes(base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='),
            200, headers: {'content-type': 'image/png'})));

  });

}
