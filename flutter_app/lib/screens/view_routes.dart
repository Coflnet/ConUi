import 'package:flutter/material.dart';

import '../backup/backup_create_screen.dart';
import '../backup/backup_service.dart';
import '../l10n/gen/app_localizations.dart';
import '../services/view_history.dart';
import '../sharing/sharing_screen.dart';
import 'contacts/contacts_import_screen.dart';
import 'events/event_detail_screen.dart';
import 'home_screen.dart';
import 'objects/objects_screen.dart';
import 'persons/person_detail_screen.dart';
import 'persons/relationship_graph_screen.dart';
import 'places/place_sheet.dart';
import 'settings_screen.dart';

class ViewRoute extends MaterialPageRoute<void> {
  ViewRoute._(List<String> path, WidgetBuilder builder)
    : super(settings: ViewPath(path), builder: builder);

  ViewRoute.settings() : this._(['settings'], (_) => const SettingsScreen());
  ViewRoute.sharing({String? reopenInvite})
    : this._(['sharing'], (_) => SharingScreen(reopenInvite: reopenInvite));
  ViewRoute.devices()
    : this._(['devices'], (_) => const SharingScreen.devices());
  ViewRoute.contacts()
    : this._(['contacts'], (_) => const ContactsImportScreen());
  ViewRoute.backup([BackupService? service])
    : this._(['backup'], (_) => BackupCreateScreen(backupService: service));
  ViewRoute.objects()
    : this._(
        ['objects'],
        (context) => Scaffold(
          appBar: AppBar(
            title: Text(AppLocalizations.of(context).homeNavObjects),
          ),
          body: const ObjectsScreen(),
        ),
      );
  ViewRoute.person(String id)
    : this._(['person', id], (_) => PersonDetailScreen(personId: id));
  ViewRoute.graph(String id)
    : this._(['graph', id], (_) => RelationshipGraphScreen(centerPersonId: id));
  ViewRoute.story(String id)
    : this._(['story', id], (_) => EventDetailScreen(eventId: id));
  ViewRoute.sharedStory(String owner, String id)
    : this._([
        'sharedStory',
        owner,
        id,
      ], (_) => SharedStoryScreen(owner: owner, id: id));
  ViewRoute.sharedPerson(String owner, String id)
    : this._([
        'sharedPerson',
        owner,
        id,
      ], (_) => SharedPersonScreen(owner: owner, id: id));
}

List<Route<dynamic>> initialViews(ViewHistory history) {
  final routes = <Route<dynamic>>[
    MaterialPageRoute<void>(
      settings: const RouteSettings(name: '/'),
      builder: (_) => const HomeScreen(),
    ),
  ];
  for (final path in history.initialPages) {
    if (path case ['invite', final id]) {
      if (routes.last.settings case ViewPath(parts: ['sharing'])) {
        routes.last = ViewRoute.sharing(reopenInvite: id);
      }
      break;
    }
    final route = switch (path) {
      ['settings'] => ViewRoute.settings(),
      ['sharing'] => ViewRoute.sharing(),
      ['devices'] => ViewRoute.devices(),
      ['contacts'] => ViewRoute.contacts(),
      ['backup'] => ViewRoute.backup(),
      ['objects'] => ViewRoute.objects(),
      ['person', final id] => ViewRoute.person(id),
      ['graph', final id] => ViewRoute.graph(id),
      ['story', final id] => ViewRoute.story(id),
      ['sharedStory', final owner, final id] => ViewRoute.sharedStory(
        owner,
        id,
      ),
      ['sharedPerson', final owner, final id] => ViewRoute.sharedPerson(
        owner,
        id,
      ),
      ['place', final id] => ModalBottomSheetRoute<void>(
        settings: ViewPath(path),
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => PlaceSheet(placeId: id),
      ),
      _ => null,
    };
    if (route == null) break;
    routes.add(route);
  }
  return routes;
}
