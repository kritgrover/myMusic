import 'package:flutter/widgets.dart';

Widget buildArtwork(String? url, double size, Widget placeholder) {
  if (url == null || !url.startsWith('blob:')) return placeholder;
  return Image.network(
    url,
    width: size,
    height: size,
    fit: BoxFit.cover,
    errorBuilder: (_, __, ___) => placeholder,
  );
}
