import 'package:web/web.dart' as web;

const _invite = 'con.pendingInvite';
const _create = 'con.createInvite';

void rememberInvite(String? link) {
  final storage = web.window.sessionStorage;
  if (link == null) {
    storage.removeItem(_invite);
    storage.setItem(_create, '1');
  } else {
    storage.removeItem(_create);
    storage.setItem(_invite, link);
  }
}

bool resumeCreation() {
  final storage = web.window.sessionStorage;
  final create = storage.getItem(_create) != null;
  storage.removeItem(_create);
  return create && Uri.base.queryParameters.containsKey('code');
}

String? captureInvite() {
  final current = Uri.parse(web.window.location.href);
  final storage = web.window.sessionStorage;
  if (current.path.startsWith('/invite/')) {
    // Resolve the database worker and other relative assets from the app root.
    web.window.history.replaceState(
        null, '', current.replace(path: '/').removeFragment().toString());
    final previous = storage.getItem(_invite);
    if (!current.hasFragment &&
        previous != null &&
        Uri.tryParse(previous)?.path == current.path) {
      return previous;
    }
    rememberInvite(current.toString());
    return current.toString();
  }
  return storage.getItem(_invite);
}

void clearInvite() {
  web.window.sessionStorage.removeItem(_create);
  web.window.sessionStorage.removeItem(_invite);
}
