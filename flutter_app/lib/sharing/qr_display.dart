import 'package:flutter/widgets.dart';

import '../l10n/gen/app_localizations.dart';
import 'qr_image.dart' deferred as image;

class QrDisplay extends StatelessWidget {
  final String text;
  QrDisplay(this.text, {super.key});

  final _loaded = image.loadLibrary();

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _loaded,
    builder: (context, snapshot) {
      final l10n = AppLocalizations.of(context);
      if (snapshot.hasError) return Text(l10n.qrLoadError);
      if (snapshot.connectionState != ConnectionState.done) {
        return const SizedBox(height: 260);
      }
      // AlertDialog measures its content before laying out the QR renderer.
      return Semantics(
        label: l10n.sharingQr,
        child: SizedBox.square(dimension: 260, child: image.render(text)),
      );
    },
  );
}
