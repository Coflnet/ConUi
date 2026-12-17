import '../../sharing/sharing_screen.dart';
import '../../sharing/sharing_service.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:intl/intl.dart';
import '../view_routes.dart';
import '../../l10n/gen/app_localizations.dart';
import '../../models/models.dart';
import '../../services/database_service.dart';
import '../../services/view_history.dart';
import 'add_event_screen.dart';

/// Localized label for a story's [EventType], shared by every screen that
/// shows or picks one (this list, the add/edit story form, home's search
/// results).
String eventTypeLabel(AppLocalizations l10n, EventType type) {
  switch (type) {
    case EventType.meeting:
      return l10n.eventTypeMeeting;
    case EventType.call:
      return l10n.eventTypeCall;
    case EventType.message:
      return l10n.eventTypeMessage;
    case EventType.visit:
      return l10n.eventTypeVisit;
    case EventType.trip:
      return l10n.eventTypeTrip;
    case EventType.celebration:
      return l10n.eventTypeCelebration;
    case EventType.work:
      return l10n.eventTypeWork;
    case EventType.social:
      return l10n.eventTypeSocial;
    case EventType.other:
      return l10n.eventTypeOther;
  }
}

class EventsScreen extends StatefulWidget {
  const EventsScreen({super.key});

  @override
  State<EventsScreen> createState() => _EventsScreenState();
}

class _EventsScreenState extends State<EventsScreen> {
  late final _history = context.read<ViewHistory?>();
  late DateTime _selectedMonth = _history?.month ?? DateTime.now();
  late bool _showYears = _history?.showYears ?? false;

  void _changeCalendar(VoidCallback change) {
    setState(change);
    _history?.selectCalendar(_selectedMonth, _showYears);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final sharing = context.watch<SharingService?>();
    return Consumer<DatabaseService>(
      builder: (context, db, _) {
        return Scaffold(
          body: FutureBuilder<List<Event>>(
            future: db.getEvents(),
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return const Center(child: CircularProgressIndicator());
              }
              final allEvents = snapshot.data ?? [];
              allEvents.sort((a, b) => b.dateTime.compareTo(a.dateTime));
              final sharedStories = sharing?.entries.values.where((entry) => entry.story != null &&
                  (entry.author != sharing.auth.userId || entry.contributionShare != null)).toList() ?? [];
              final datedStories = [...allEvents, ...sharedStories.map((entry) => entry.story!)];
              final yearCounts = <int, int>{_selectedMonth.year: 0};
              for (final event in datedStories) {
                yearCounts.update(event.dateTime.year, (count) => count + 1,
                    ifAbsent: () => 1);
              }
              final years = yearCounts.keys.toList()
                ..sort((a, b) => b.compareTo(a));
              final events = allEvents
                  .where((event) =>
                      event.dateTime.year == _selectedMonth.year &&
                      event.dateTime.month == _selectedMonth.month)
                  .toList();
              final shared = sharedStories.where((entry) => entry.story!.dateTime.year == _selectedMonth.year &&
                  entry.story!.dateTime.month == _selectedMonth.month).toList()..sort((a, b) => b.story!.dateTime.compareTo(a.story!.dateTime));
              return Column(
                children: [
                  _buildYearSelector(l10n, yearCounts[_selectedMonth.year]!),
                  if (!_showYears) _buildMonthSelector(),
                  Expanded(
                    child: _showYears
                        ? ListView.builder(
                            padding: const EdgeInsets.only(bottom: 80),
                            itemCount: years.length,
                            itemBuilder: (context, index) {
                              final year = years[index];
                              return ListTile(
                                title: Text('$year'),
                                subtitle: Text(
                                    l10n.eventsYearStories(yearCounts[year]!)),
                                trailing: const Icon(Icons.chevron_right),
                                selected: year == _selectedMonth.year,
                                onTap: () => _changeCalendar(() {
                                  final yearEvents = datedStories.where(
                                      (event) => event.dateTime.year == year);
                                  _selectedMonth = DateTime(
                                      year,
                                      yearEvents.isEmpty
                                          ? _selectedMonth.month
                                          : yearEvents.first.dateTime.month);
                                  _showYears = false;
                                }),
                              );
                            },
                          )
                        : events.isEmpty && shared.isEmpty
                            ? _buildEmptyState(l10n)
                            : ListView.builder(
                                itemCount: events.length + shared.length + 1,
                                padding: const EdgeInsets.only(bottom: 80),
                                itemBuilder: (context, index) {
                                  if (index == events.length + shared.length) {
                                    return Padding(
                                      padding: const EdgeInsets.all(16.0),
                                      child: OutlinedButton.icon(
                                        onPressed: _addEvent,
                                        icon: const Icon(Icons.add),
                                        label: Text(l10n.eventsAddAnother),
                                      ),
                                    );
                                  }
                                  if (index >= events.length) return sharedStoryTile(context, shared[index - events.length]);
                                  final event = events[index];
                                  return _EventListTile(
                                    event: event,
                                    onTap: () => _openEventDetail(event),
                                  );
                                },
                              ),
                  ),
                ],
              );
            },
          ),
          floatingActionButton: FloatingActionButton.extended(
            onPressed: _addEvent,
            icon: const Icon(Icons.add),
            label: Text(l10n.eventsAdd),
          ),
        );
      },
    );
  }

  Widget _buildYearSelector(AppLocalizations l10n, int count) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          IconButton(
            tooltip: l10n.eventsPreviousYear,
            icon: const Icon(Icons.keyboard_double_arrow_left),
            onPressed: () => _changeCalendar(() {
              _selectedMonth =
                  DateTime(_selectedMonth.year - 1, _selectedMonth.month);
            }),
          ),
          Expanded(
            child: TextButton(
              onPressed: () => _changeCalendar(() => _showYears = !_showYears),
              child: Column(
                children: [
                  Text('${_selectedMonth.year} · ${l10n.eventsYearOverview}'),
                  Text(l10n.eventsYearStories(count)),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: l10n.eventsNextYear,
            icon: const Icon(Icons.keyboard_double_arrow_right),
            onPressed: () => _changeCalendar(() {
              _selectedMonth =
                  DateTime(_selectedMonth.year + 1, _selectedMonth.month);
            }),
          ),
        ],
      ),
    );
  }

  Widget _buildMonthSelector() {
    return Container(
      padding: const EdgeInsets.all(16),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          IconButton(
            tooltip: AppLocalizations.of(context).eventsPreviousMonth,
            icon: const Icon(Icons.chevron_left),
            onPressed: () {
              _changeCalendar(() {
                _selectedMonth = DateTime(
                  _selectedMonth.year,
                  _selectedMonth.month - 1,
                );
              });
            },
          ),
          Expanded(
            child: Text(
              DateFormat.yMMMM(Localizations.localeOf(context).toString())
                  .format(_selectedMonth),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
            ),
          ),
          IconButton(
            tooltip: AppLocalizations.of(context).eventsNextMonth,
            icon: const Icon(Icons.chevron_right),
            onPressed: () {
              _changeCalendar(() {
                _selectedMonth = DateTime(
                  _selectedMonth.year,
                  _selectedMonth.month + 1,
                );
              });
            },
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(AppLocalizations l10n) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.event_outlined, size: 64, color: Colors.grey[400]),
          const SizedBox(height: 16),
          Text(
            l10n.eventsEmptyTitle,
            style: TextStyle(fontSize: 18, color: Colors.grey[600]),
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: _addEvent,
            icon: const Icon(Icons.add),
            label: Text(l10n.eventsAdd),
          ),
        ],
      ),
    );
  }

  void _openEventDetail(Event event) {
    Navigator.push(
      context,
      ViewRoute.story(event.id),
    );
  }

  void _addEvent() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const AddEventScreen(),
      ),
    );
  }
}

class _EventListTile extends StatelessWidget {
  final Event event;
  final VoidCallback onTap;

  const _EventListTile({required this.event, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toString();
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: _getEventColor(event.type),
          child: Icon(_getEventIcon(event.type), color: Colors.white, size: 20),
        ),
        title: Text(event.title),
        subtitle: Text(
          '${DateFormat.MMMd(locale).format(event.dateTime)} • ${eventTypeLabel(l10n, event.type)}',
        ),
        trailing: event.participantIds.isNotEmpty
            ? Chip(
                label: Text('${event.participantIds.length}'),
                avatar: const Icon(Icons.people, size: 16),
              )
            : null,
        onTap: onTap,
      ),
    );
  }

  IconData _getEventIcon(EventType type) {
    switch (type) {
      case EventType.meeting:
        return Icons.groups;
      case EventType.call:
        return Icons.phone;
      case EventType.message:
        return Icons.chat;
      case EventType.visit:
        return Icons.home;
      case EventType.trip:
        return Icons.flight;
      case EventType.celebration:
        return Icons.celebration;
      case EventType.work:
        return Icons.work;
      case EventType.social:
        return Icons.people;
      case EventType.other:
        return Icons.event;
    }
  }

  Color _getEventColor(EventType type) {
    switch (type) {
      case EventType.meeting:
        return Colors.blue;
      case EventType.call:
        return Colors.green;
      case EventType.message:
        return Colors.purple;
      case EventType.visit:
        return Colors.orange;
      case EventType.trip:
        return Colors.cyan;
      case EventType.celebration:
        return Colors.pink;
      case EventType.work:
        return Colors.brown;
      case EventType.social:
        return Colors.teal;
      case EventType.other:
        return Colors.grey;
    }
  }
}
