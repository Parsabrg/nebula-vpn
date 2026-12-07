import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// WCAG 2.2 contrast, for colours the app derives at run time: a custom
/// accent has to stay readable on every ground it is drawn on.
double contrastRatio(Color a, Color b) {
  final double la = _luminance(a);
  final double lb = _luminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// [fg] laid over an opaque [bg].
Color over(Color fg, Color bg) {
  final double a = fg.a;
  return Color.from(
    alpha: 1,
    red: fg.r * a + bg.r * (1 - a),
    green: fg.g * a + bg.g * (1 - a),
    blue: fg.b * a + bg.b * (1 - a),
  );
}

double _luminance(Color c) {
  double ch(double v) =>
      v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
}

/// Above AA's 4.5:1, with room for rounding in the 8-bit colour.
const double _target = 4.6;

/// [seed]'s hue and saturation at the nearest lightness that reads at AA:
/// as text on every one of [grounds], and under [onAccent] as a fill.
///
/// On a dark theme a lighter accent helps both; on a light theme a darker
/// one does, so the search only ever moves one way. Very saturated seeds
/// are calmed a little, so a pure #00FF00 does not glare.
Color fitAccent(
  Color seed,
  List<Color> grounds, {
  required Color onAccent,
  required bool dark,
}) {
  HSLColor hsl = HSLColor.fromColor(seed.withValues(alpha: 1));
  if (hsl.saturation > 0.85) {
    hsl = hsl.withSaturation(0.85);
  }
  bool reads(Color c) =>
      contrastRatio(onAccent, c) >= _target &&
      grounds.every((Color g) => contrastRatio(c, g) >= _target);
  Color c = seed;
  for (int step = 0; step <= 100; step++) {
    final double l = (hsl.lightness + (dark ? step : -step) / 100).clamp(0, 1);
    c = hsl.withLightness(l).toColor();
    if (reads(c) || l == (dark ? 1 : 0)) {
      return c;
    }
  }
  return c;
}
