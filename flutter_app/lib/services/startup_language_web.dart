import 'dart:js_interop';

import 'package:web/web.dart' as web;

void listenForStartupLanguage(void Function() onChanged) {
  final listener = ((web.Event _) => onChanged()).toJS;
  web.window.addEventListener('con-startup-language', listener);
  web.window.addEventListener(
    'flutter-first-frame',
    ((web.Event _) => web.window.removeEventListener(
      'con-startup-language',
      listener,
    )).toJS,
    web.AddEventListenerOptions(once: true),
  );
}
