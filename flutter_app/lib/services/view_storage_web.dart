import 'dart:js_interop';

import 'package:web/web.dart' as web;

const _key = 'con.view';

String? readView(bool signedIn) {
  try {
    final navigation = web.window.performance
        .getEntriesByType('navigation')
        .toDart
        .firstOrNull;
    if (!signedIn &&
        (navigation == null ||
            (navigation as web.PerformanceNavigationTiming).type != 'reload')) {
      return null;
    }
    return web.window.sessionStorage.getItem(_key);
  } catch (_) {
    return null;
  }
}

void writeView(String value) {
  try {
    web.window.sessionStorage.setItem(_key, value);
  } catch (_) {
    // Browsers can disable storage. Navigation still works for this visit.
  }
}
