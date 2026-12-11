import 'package:web/web.dart' as web;

const _invite = 'con.pendingInvite';

String? captureInvite() {
  final current = Uri.parse(web.window.location.href);
  final storage = web.window.sessionStorage;
  if (current.path.startsWith('/invite/')) {
    final previous = storage.getItem(_invite);
    if (!current.hasFragment &&
        previous != null &&
        Uri.tryParse(previous)?.path == current.path) {
      return previous;
    }
    storage.setItem(_invite, current.toString());
    web.window.history
        .replaceState(null, '', current.removeFragment().toString());
    return current.toString();
  }
  return storage.getItem(_invite);
}

void clearInvite() {
  web.window.sessionStorage.removeItem(_invite);
  final current = Uri.parse(web.window.location.href);
  if (current.path.startsWith('/invite/')) {
    web.window.history.replaceState(null, '', '${current.origin}/');
  }
}
