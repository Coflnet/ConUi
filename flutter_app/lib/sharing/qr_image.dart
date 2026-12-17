import 'package:flutter/widgets.dart';
import 'package:qr_flutter/qr_flutter.dart';

Widget render(String text) => QrImageView(
  data: text,
  backgroundColor: const Color(0xffffffff),
  padding: const EdgeInsets.all(24),
  size: 260,
);
