import 'package:flutter/material.dart';

import '../l10n/gen/app_localizations.dart';
import '../widgets/sync_prompt.dart';
import 'sharing_screen.dart';

enum SharingDestination {
  manage([
    'teilen',
    'freigabe',
    'zugriff',
    'einladung',
    'qr-code',
    'qr code',
    'share',
    'sharing',
    'access',
    'invite',
    'sync'
  ]),
  sync(
      ['sync', 'syncing', 'synchronisierung', 'synchronisieren', 'abgleichen']);

  final List<String> aliases;
  const SharingDestination(this.aliases);

  String label(AppLocalizations l10n) => switch (this) {
        manage => l10n.sharingTitle,
        sync => l10n.settingsForceSync,
      };

  IconData get icon => this == manage ? Icons.group_outlined : Icons.sync;

  static Iterable<SharingDestination> find(
      String query, AppLocalizations l10n) {
    final term = query.toLowerCase().trim();
    return values.where((destination) => [
          destination.label(l10n).toLowerCase(),
          ...destination.aliases
        ].any((value) => value.contains(term)));
  }

  Future<void> open(BuildContext context) async {
    if (this == manage) {
      await Navigator.push(context,
          MaterialPageRoute<void>(builder: (_) => const SharingScreen()));
    } else {
      await syncWithPrompts(context);
    }
  }
}
