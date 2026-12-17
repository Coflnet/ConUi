import 'dart:convert';

import 'package:flutter/widgets.dart';

import 'view_storage_stub.dart'
    if (dart.library.js_interop) 'view_storage_web.dart'
    as storage;

/// Only explicit destinations are saved. Unmarked routes (editors, prompts,
/// scanners) leave their parent as the last safe place to resume.
class ViewPath extends RouteSettings {
  final List<String> parts;
  const ViewPath(this.parts);
}

class ViewHistory extends NavigatorObserver {
  ViewHistory(this._account, {required bool restore, required bool signedIn}) {
    if (!restore) return;
    final saved = storage.readView(signedIn);
    if (saved == null) return;
    try {
      final data = jsonDecode(saved);
      if (signedIn) {
        // A guest can start pairing before signing in. Resume the chooser,
        // never a camera or a key exchange, under the new account.
        if (data case {'account': null, 'pages': [..., ['devices']]}) {
          initialPages.addAll([
            ['settings'],
            ['sharing'],
            ['devices'],
          ]);
        }
        return;
      }
      if (data
          case {'account': final account, 'tab': int tab, 'pages': List pages}
          when account == _account && tab >= 0 && tab < 4) {
        restored = true;
        this.tab = tab;
        if (data['month'] case String month) {
          this.month = DateTime.tryParse(month);
          showYears = data['showYears'] == true;
        }
        for (final page in pages) {
          if (page is! List || !page.every((part) => part is String)) break;
          initialPages.add(page.cast<String>());
        }
      }
    } on FormatException {
      // Ignore an unreadable session and start on the map.
    }
  }

  final String? _account;
  final initialPages = <List<String>>[];
  final _pages = <Route<dynamic>>[];
  bool restored = false;
  int tab = 0;
  DateTime? month;
  bool showYears = false;

  void selectCalendar(DateTime month, bool showYears) {
    this.month = month;
    this.showYears = showYears;
    _save();
  }

  void selectTab(int index) {
    tab = index;
    _save();
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route.settings is ViewPath) _pages.add(route);
    if (previousRoute == null || route.settings is ViewPath) _save();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_pages.remove(route)) _save();
  }

  void _save() => storage.writeView(
    jsonEncode({
      'account': _account,
      'tab': tab,
      if (month != null) 'month': month!.toIso8601String(),
      if (showYears) 'showYears': true,
      'pages': [for (final page in _pages) (page.settings as ViewPath).parts],
    }),
  );
}
