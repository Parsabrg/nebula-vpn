import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/color_tokens.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_surface.dart';
import '../../l10n/app_localizations.dart';

/// Asks for any accent colour: a hue and saturation wheel, a brightness
/// slider, and the hex code for a keyboard or a screen reader. Shows the
/// colour as the app will draw it, which can be lighter or darker than the
/// one picked: the palette moves it until text stays readable. Null when
/// cancelled.
Future<Color?> showAccentWheel(BuildContext context, {required Color start}) =>
    showDialog<Color>(
      context: context,
      builder: (BuildContext context) => _AccentWheelDialog(start: start),
    );

class _AccentWheelDialog extends StatefulWidget {
  const _AccentWheelDialog({required this.start});

  final Color start;

  @override
  State<_AccentWheelDialog> createState() => _AccentWheelDialogState();
}

class _AccentWheelDialogState extends State<_AccentWheelDialog> {
  late HSVColor _hsv = HSVColor.fromColor(widget.start);
  late final TextEditingController _hex = TextEditingController(
    text: hexOf(widget.start),
  );
  String? _hexError;

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _set(HSVColor next) {
    setState(() {
      _hsv = next;
      _hexError = null;
    });
    _hex.text = hexOf(next.toColor());
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final NebulaPalette here = context.palette;
    final Color picked = _hsv.toColor();
    // What the app will draw: this look and mode with the picked colour.
    final Color shown = NebulaPalette.resolve(
      look: here.look,
      brightness: here.isDark ? Brightness.dark : Brightness.light,
      customAccent: picked,
      reduceTransparency: here.solidPanels,
    ).blue;
    return NebulaDialog(
      title: text.accentCustomTitle,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Center(
            child: _Wheel(
              hsv: _hsv,
              label: text.accentWheelLabel,
              onChanged: _set,
            ),
          ),
          const SizedBox(height: 16),
          Text(
            text.accentBrightness,
            style: TextStyle(fontSize: 14, color: here.textMuted),
          ),
          Slider(
            value: _hsv.value,
            min: 0.2,
            activeColor: shown,
            label: '${(_hsv.value * 100).round()}%',
            semanticFormatterCallback: (double v) => '${(v * 100).round()}%',
            onChanged: (double v) => _set(_hsv.withValue(v)),
          ),
          NebulaField(
            label: text.accentHex,
            controller: _hex,
            mono: true,
            autocorrect: false,
            errorText: _hexError,
            inputFormatters: <TextInputFormatter>[
              FilteringTextInputFormatter.allow(RegExp('[#0-9a-fA-F]')),
              LengthLimitingTextInputFormatter(7),
            ],
            onChanged: (String value) {
              final Color? parsed = parseHex(value);
              setState(() {
                _hexError = parsed == null && value.length >= 6
                    ? text.accentHexInvalid
                    : null;
                if (parsed != null) {
                  _hsv = HSVColor.fromColor(parsed);
                }
              });
            },
          ),
          const SizedBox(height: 16),
          Semantics(
            label: text.accentAsShown(hexOf(shown)),
            excludeSemantics: true,
            child: Row(
              children: <Widget>[
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: shown,
                    shape: BoxShape.circle,
                    border: Border.all(color: here.hairline),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    shown.toARGB32() == picked.toARGB32()
                        ? text.accentAsShown(hexOf(shown))
                        : text.accentAdjusted(hexOf(shown)),
                    style: TextStyle(
                      fontSize: 13,
                      height: 18 / 13,
                      color: here.textMuted,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      actions: <Widget>[
        NebulaButton.secondary(
          label: text.cancel,
          onPressed: () => Navigator.of(context).pop(),
        ),
        NebulaButton(
          label: text.accentUse,
          onPressed: () => Navigator.of(context).pop(picked),
        ),
      ],
    );
  }
}

/// `#RRGGBB`.
String hexOf(Color c) =>
    '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

/// `#RRGGBB` or `RRGGBB`; null for anything else.
Color? parseHex(String input) {
  final String digits = input.trim().replaceFirst('#', '');
  if (digits.length != 6) {
    return null;
  }
  final int? value = int.tryParse(digits, radix: 16);
  return value == null ? null : Color(0xFF000000 | value);
}

/// Hue round the circle, saturation from the centre out. A slider to a
/// screen reader: up and down turn the hue by 15 degrees.
class _Wheel extends StatelessWidget {
  const _Wheel({
    required this.hsv,
    required this.label,
    required this.onChanged,
  });

  final HSVColor hsv;
  final String label;
  final ValueChanged<HSVColor> onChanged;

  static const double _size = 220;

  void _at(Offset local) {
    const Offset centre = Offset(_size / 2, _size / 2);
    final Offset d = local - centre;
    final double hue = (math.atan2(d.dy, d.dx) * 180 / math.pi + 360) % 360;
    final double saturation = (d.distance / (_size / 2)).clamp(0, 1);
    onChanged(hsv.withHue(hue).withSaturation(saturation));
  }

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    HSVColor turned(double by) => hsv.withHue((hsv.hue + by + 360) % 360);
    return Semantics(
      slider: true,
      label: label,
      value: '${hsv.hue.round()}°',
      increasedValue: '${turned(15).hue.round()}°',
      decreasedValue: '${turned(-15).hue.round()}°',
      onIncrease: () => onChanged(turned(15)),
      onDecrease: () => onChanged(turned(-15)),
      child: GestureDetector(
        onPanDown: (DragDownDetails d) => _at(d.localPosition),
        onPanUpdate: (DragUpdateDetails d) => _at(d.localPosition),
        child: CustomPaint(
          size: const Size.square(_size),
          painter: _WheelPainter(hsv: hsv, ring: p.textPrimary),
        ),
      ),
    );
  }
}

class _WheelPainter extends CustomPainter {
  _WheelPainter({required this.hsv, required this.ring});

  final HSVColor hsv;
  final Color ring;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset centre = size.center(Offset.zero);
    final double radius = size.shortestSide / 2;
    final Rect box = Rect.fromCircle(center: centre, radius: radius);
    canvas
      ..drawCircle(
        centre,
        radius,
        Paint()
          ..shader = SweepGradient(
            colors: <Color>[
              for (int h = 0; h <= 360; h += 30)
                HSVColor.fromAHSV(1, h % 360.0, 1, hsv.value).toColor(),
            ],
          ).createShader(box),
      )
      ..drawCircle(
        centre,
        radius,
        Paint()
          ..shader = RadialGradient(
            colors: <Color>[
              HSVColor.fromAHSV(1, 0, 0, hsv.value).toColor(),
              HSVColor.fromAHSV(0, 0, 0, hsv.value).toColor(),
            ],
          ).createShader(box),
      );
    final double angle = hsv.hue * math.pi / 180;
    final Offset thumb =
        centre +
        Offset(math.cos(angle), math.sin(angle)) * radius * hsv.saturation;
    canvas
      ..drawCircle(thumb, 12, Paint()..color = hsv.toColor())
      ..drawCircle(
        thumb,
        12,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..color = ring,
      );
  }

  @override
  bool shouldRepaint(_WheelPainter old) => old.hsv != hsv || old.ring != ring;
}

/// The swatch that opens the wheel: a ring of every hue, or the picked
/// colour inside one when it is the accent in use.
class CustomAccentSwatch extends StatelessWidget {
  const CustomAccentSwatch({
    required this.colour,
    required this.selected,
    required this.label,
    required this.onTap,
    super.key,
  });

  final Color? colour;
  final bool selected;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    return NebulaPressable(
      onTap: onTap,
      selected: selected,
      semanticLabel: label,
      excludeChildSemantics: true,
      borderRadius: BorderRadius.circular(26),
      child: SizedBox.square(
        dimension: 52,
        child: Center(
          child: Container(
            width: 44,
            height: 44,
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: SweepGradient(
                colors: <Color>[
                  for (int h = 0; h <= 360; h += 60)
                    HSVColor.fromAHSV(1, h % 360.0, 0.65, 1).toColor(),
                ],
              ),
            ),
            child: Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: colour ?? p.canvas,
              ),
              child: selected
                  ? Icon(Icons.check, size: 18, color: p.onAccent)
                  : Icon(Icons.add, size: 18, color: p.textPrimary),
            ),
          ),
        ),
      ),
    );
  }
}
