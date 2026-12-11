import '../../sharing/sharing_screen.dart';
import '../../sharing/sharing_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import '../../l10n/gen/app_localizations.dart';
import '../../models/models.dart';
import '../../relationships/relationship_text.dart';
import '../../services/database_service.dart';
import '../../services/dia_region_service.dart';
import '../../services/recording_file_store.dart';
import '../../widgets/recording_player.dart';
import '../../widgets/training_sample_dialog.dart';
import '../../widgets/dia_correction_dialog.dart';
import '../map/map_tile_layer.dart';
import '../places/place_sheet.dart';
import '../persons/person_detail_screen.dart';
import '../persons/add_connection_dialog.dart';
import 'add_event_screen.dart';
import '../../widgets/story_photo.dart';
import 'events_screen.dart' show eventTypeLabel;

class EventDetailScreen extends StatefulWidget {
  final String eventId;

  /// Overridable for tests, so a fake store can be used instead of a real
  /// (platform-specific) one.
  final RecordingFileStore? recordingFileStore;

  const EventDetailScreen({
    super.key,
    required this.eventId,
    this.recordingFileStore,
  });

  @override
  State<EventDetailScreen> createState() => _EventDetailScreenState();
}

class _EventDetailScreenState extends State<EventDetailScreen> {
  int _refreshKey = 0;
  late final RecordingFileStore _recordingFileStore =
      widget.recordingFileStore ?? createRecordingFileStore();

  void _refresh() {
    setState(() => _refreshKey++);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final sharing = context.watch<SharingService?>();
    return Consumer<DatabaseService>(
      builder: (context, db, _) {
        return FutureBuilder<Event?>(
          key: ValueKey(_refreshKey),
          future: db.getEvent(widget.eventId),
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return Scaffold(
                appBar: AppBar(title: Text(l10n.eventDetailLoading)),
                body: const Center(child: CircularProgressIndicator()),
              );
            }

            final event = snapshot.data;
            if (event == null) {
              return Scaffold(
                appBar: AppBar(title: Text(l10n.eventDetailNotFoundTitle)),
                body: Center(child: Text(l10n.eventDetailNotFound)),
              );
            }

            return Scaffold(
              appBar: AppBar(
                title: Text(event.title),
                actions: [
                  IconButton(
                    icon: const Icon(Icons.edit),
                    onPressed: () => _editEvent(context, event),
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete),
                    onPressed: () => _deleteEvent(context, db, event),
                  ),
                ],
              ),
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildInfoCard(l10n, event),
                    StoryAudienceTile(story: event),
                    if (sharing != null && sharing.sync.isUnlocked && sharing.storyRecipients(event).isNotEmpty &&
                        sharing.shareableFiles(event).isNotEmpty)
                      ListTile(leading: const Icon(Icons.attach_file), title: Text(l10n.sharingAttachments),
                        onTap: () => showStoryAttachments(context, event)),
                    if (sharing != null && sharing.auth.userId != null && sharing.entry(sharing.userId, event.id) != null)
                      ListTile(leading: const Icon(Icons.forum_outlined), title: Text(l10n.sharingShared),
                        onTap: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => SharedStoryScreen(owner: sharing.userId, id: event.id)))),
                    const SizedBox(height: 16),
                    if (event.description != null) ...[
                      _buildSection(l10n.eventDetailDescriptionHeading, event.description!,
                          event: event),
                      const SizedBox(height: 16),
                    ],
                    if (event.participantIds.isNotEmpty)
                      _buildParticipantsSection(context, l10n, db, event),
                    const SizedBox(height: 16),
                    _buildRelationshipsSection(context, l10n, db, event),
                    if (event.placeId != null)
                      _buildPlaceSection(context, l10n, db, event),
                    if (event.files.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      _buildFilesSection(l10n, event),
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildInfoCard(AppLocalizations l10n, Event event) {
    final locale = l10n.localeName;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Row(
              children: [
                const Icon(Icons.schedule),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Respects the story's datePrecision - old stories often
                    // only know a year or month, and showing a fabricated
                    // time of day would misrepresent that.
                    Text(event.displayDate(locale)),
                    if (event.endDateTime != null)
                      Text(l10n.eventsEndPrefix(
                          formatDateWithPrecision(event.endDateTime!, event.datePrecision, locale))),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                const Icon(Icons.category),
                const SizedBox(width: 8),
                Text(eventTypeLabel(l10n, event.type)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSection(String title, String content, {Event? event}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
        const SizedBox(height: 8),
        if (event != null && event.files.any((file) => file.isRecording))
          SelectableText(content,
              contextMenuBuilder: (context, editable) => diaCorrectionTextMenu(
                  context, editable,
                  recordings: event.files.where((file) => file.isRecording).toList(),
                  store: _recordingFileStore,
                  regionSuggestion: () => _suggestDiaRegion(event),
                  onTranscriptDetected: _saveDetectedTranscript))
        else
          Text(content),
      ],
    );
  }

  Widget _buildParticipantsSection(
      BuildContext context, AppLocalizations l10n, DatabaseService db, Event event) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(l10n.eventDetailParticipantsHeading,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
        const SizedBox(height: 8),
        ...event.participantIds.map((id) => FutureBuilder<Person?>(
              future: db.getPerson(id),
              builder: (context, snapshot) {
                final person = snapshot.data;
                return Card(
                  child: ListTile(
                    leading: CircleAvatar(child: Text(person?.name[0] ?? '?')),
                    title: Text(person?.name ?? l10n.eventDetailUnknownPerson),
                    trailing: person != null ? const Icon(Icons.chevron_right) : null,
                    onTap: person == null
                        ? null
                        : () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                  builder: (_) => PersonDetailScreen(personId: person.id)),
                            ),
                  ),
                );
              },
            )),
      ],
    );
  }

  Widget _buildRelationshipsSection(BuildContext context, AppLocalizations l10n,
      DatabaseService db, Event event) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(l10n.eventDetailRelationshipsHeading,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
        FutureBuilder<List<Connection>>(
          future: db.getConnectionsForEvent(event.id),
          builder: (context, snapshot) {
            final connections = snapshot.data;
            if (connections == null) return const SizedBox.shrink();
            if (connections.isEmpty) {
              return Text(l10n.eventDetailRelationshipsEmpty);
            }
            return Column(
                children: connections
                    .map((connection) => FutureBuilder<List<Person?>>(
                          future: Future.wait([
                            db.getPerson(connection.person1Id),
                            db.getPerson(connection.person2Id),
                          ]),
                          builder: (context, people) => Card(
                              child: ListTile(
                            leading: const Icon(Icons.people),
                            title: Text(RelationshipText.sentenceForRaw(
                              l10n,
                              people.data?[0]?.name ??
                                  l10n.eventDetailUnknownPerson,
                              people.data?[1]?.name ??
                                  l10n.eventDetailUnknownPerson,
                              connection.relationshipType,
                            )),
                            subtitle: connection.description == null
                                ? null
                                : Text(connection.description!),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () => Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) => PersonDetailScreen(
                                      personId: connection.person1Id),
                                )),
                          )),
                        ))
                    .toList());
          },
        ),
        OutlinedButton.icon(
          key: const Key('story-add-relationship'),
          onPressed: () => _addRelationship(context, db, event),
          icon: const Icon(Icons.person_add),
          label: Text(l10n.connectionDialogAddTitle),
        ),
      ],
    );
  }

  Future<void> _addRelationship(
      BuildContext context, DatabaseService db, Event event) async {
    final persons = await db.getPersons();
    if (!context.mounted) return;
    final l10n = AppLocalizations.of(context);
    if (persons.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l10n.personsEmptySubtitle)));
      return;
    }
    persons.sort((a, b) {
      final aParticipant = event.participantIds.contains(a.id);
      final bParticipant = event.participantIds.contains(b.id);
      if (aParticipant != bParticipant) return aParticipant ? -1 : 1;
      return a.name.compareTo(b.name);
    });
    final participants =
        persons.where((p) => event.participantIds.contains(p.id)).toList();
    final person = participants.length == 1
        ? participants.single
        : await showDialog<Person>(
            context: context,
            builder: (context) => SimpleDialog(
              title: Text(l10n.eventDetailChooseRelationshipPerson),
              children: persons
                  .map((person) => SimpleDialogOption(
                        onPressed: () => Navigator.pop(context, person),
                        child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Text(person.name)),
                      ))
                  .toList(),
            ),
          );
    if (person == null || !context.mounted) return;
    final connections = await db.getConnections();
    final events = await db.getEvents();
    if (!context.mounted) return;
    final saved = await showAddConnectionDialog(
      context,
      viewedPerson: person,
      allPersons: persons,
      allConnections: connections,
      allEvents: events,
      initialEvent: event,
    );
    if (saved == true && mounted) _refresh();
  }

  Future<DiaRegion?> _suggestDiaRegion(Event event) async {
    final place = event.placeId == null ? null
        : await context.read<DatabaseService>().getPlace(event.placeId!);
    return suggestDiaRegion(selectedPosition: place == null ? null
        : LatLng(place.latitude, place.longitude));
  }

  Future<void> _saveDetectedTranscript(
      AttachedFile file, List<RecordingTranscriptSlice> slices) async {
    final db = context.read<DatabaseService>();
    final current = await db.getEvent(widget.eventId);
    if (current == null) throw StateError('Story is no longer available');
    current.files.firstWhere((candidate) => candidate.id == file.id)
        .transcriptSlices = slices;
    await db.saveEvent(current.copyWith(files: current.files));
  }

  Widget _buildFilesSection(AppLocalizations l10n, Event event) {
    final recordings = event.files.where((f) => f.isRecording).toList();
    final otherFiles = event.files.where((f) => !f.isRecording).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (recordings.isNotEmpty) ...[
          Text(l10n.eventDetailRecordingsHeading,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
          const SizedBox(height: 8),
          ...recordings.map((file) => Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    RecordingPlayer(file: file, store: _recordingFileStore),
                    DiaCorrectionButton(file: file, store: _recordingFileStore,
                        regionSuggestion: () => _suggestDiaRegion(event),
                        transcript: event.description,
                        onTranscriptDetected: (slices) => _saveDetectedTranscript(file, slices)),
                    TrainingSampleButton(
                        event: event, file: file, store: _recordingFileStore),
                  ],
                ),
              )),
          const SizedBox(height: 8),
        ],
        if (otherFiles.isNotEmpty) ...[
          Text(l10n.eventDetailFilesHeading,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
          const SizedBox(height: 8),
          ...otherFiles.map((file) => Card(
                child: ListTile(
                  leading: file.isImage
                      ? StoryPhoto(file: file, size: 48)
                      : Icon(
                          file.isAudio ? Icons.audiotrack : Icons.attach_file),
                  title: Text(file.fileName),
                  subtitle: Text(
                      l10n.eventDetailFileSizeKb((file.size / 1024).toStringAsFixed(1))),
                ),
              )),
        ],
      ],
    );
  }

  Widget _buildPlaceSection(
      BuildContext context, AppLocalizations l10n, DatabaseService db, Event event) {
    return FutureBuilder<Place?>(
      future: db.getPlace(event.placeId!),
      builder: (context, snapshot) {
        final place = snapshot.data;
        if (place == null) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 16),
            Text(l10n.eventDetailLocationHeading,
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            const SizedBox(height: 8),
            Card(
              child: InkWell(
                onTap: () => PlaceSheet.show(context, placeId: place.id),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ListTile(
                      leading: const Icon(Icons.place),
                      title: Text(place.name),
                      subtitle: place.address != null ? Text(place.address!) : null,
                      trailing: const Icon(Icons.chevron_right),
                    ),
                    SizedBox(
                      height: 100,
                      child: IgnorePointer(
                        child: ClipRRect(
                          borderRadius:
                              const BorderRadius.vertical(bottom: Radius.circular(12)),
                          child: FlutterMap(
                            options: MapOptions(
                              initialCenter: LatLng(place.latitude, place.longitude),
                              initialZoom: 14,
                              interactionOptions:
                                  const InteractionOptions(flags: InteractiveFlag.none),
                            ),
                            children: [
                              const StoryMapTileLayer(),
                              MarkerLayer(markers: [
                                Marker(
                                  point: LatLng(place.latitude, place.longitude),
                                  width: 32,
                                  height: 32,
                                  alignment: Alignment.topCenter,
                                  child: const Icon(Icons.location_pin,
                                      color: Colors.red, size: 32),
                                ),
                              ]),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  void _editEvent(BuildContext context, Event event) async {
    final result = await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => AddEventScreen(existingEvent: event),
      ),
    );
    if (result == true) {
      _refresh();
    }
  }

  /// Deleting a story only ever soft-deletes the Event itself; what
  /// happens to a recording it owns needs an explicit choice from the user
  /// per RecordingFileStore's deletion rule (see its doc comment): keeping
  /// it recoverable for as long as the soft-deleted story could still be
  /// restored, or permanently deleting it right now if that's what they
  /// actually want.
  void _deleteEvent(BuildContext context, DatabaseService db, Event event) {
    final l10n = AppLocalizations.of(context);
    final recordings = event.files.where((f) => f.isRecording).toList();

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.eventDetailDeleteTitle),
        content: Text(recordings.isEmpty
            ? l10n.eventDetailDeleteBodySimple(event.title)
            : l10n.eventDetailDeleteBodyWithRecording(event.title)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10n.commonCancel)),
          if (recordings.isNotEmpty)
            TextButton(
              onPressed: () async {
                await db.saveEvent(event.copyWith(
                  isDeleted: true,
                  files: event.files.where((file) => !file.isRecording).toList(),
                ));
                for (final recording in recordings) {
                  await db.deleteRecordingPermanently(recording.id, _recordingFileStore);
                }
                if (context.mounted) {
                  Navigator.pop(context);
                  Navigator.pop(context);
                }
              },
              child: Text(l10n.eventDetailDeleteWithRecording,
                  style: const TextStyle(color: Colors.red)),
            ),
          TextButton(
            onPressed: () async {
              await db.deleteEvent(event.id);
              if (context.mounted) {
                Navigator.pop(context);
                Navigator.pop(context);
              }
            },
            child: Text(recordings.isEmpty ? l10n.commonDelete : l10n.eventDetailDeleteKeepRecording,
                style: const TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }
}
