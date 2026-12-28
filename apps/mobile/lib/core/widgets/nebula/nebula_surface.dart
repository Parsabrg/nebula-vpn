import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../../theme/color_tokens.dart';
import '../../theme/look.dart';

/// White light on dark glass, a deeper film on light glass.
Color _sheen(NebulaPalette p, double alpha) => p.isDark
    ? Colors.white.withValues(alpha: alpha)
    : Colors.white.withValues(alpha: alpha * 6);

/// [c] mixed into [base] at [percent] (CSS `color-mix(in srgb, c p%, base)`).
Color nebulaMix(Color c, double percent, Color base) =>
    Color.lerp(base, c, percent / 100)!;

/// A tint of [c] over the ground it sits on: the card on Soft cards and
/// Expressive, the background elsewhere.
Color nebulaTint(NebulaPalette p, Color c, double percent) => nebulaMix(
  c,
  percent,
  p.look == NebulaLook.soft || p.look == NebulaLook.expressive
      ? p.surface
      : p.canvas,
);

/// The look's container: nothing on Minimal, a translucent panel on Liquid
/// glass (solid with Reduce transparency), a solid card on Soft and
/// Expressive.
///
/// On Liquid glass only a panel with [blur] blurs what is behind it: one that
/// content scrolls under, like the tab bar. Elsewhere a panel sits over the
/// backdrop's smooth glows, which a blur leaves looking the same, while each
/// blur costs a full pass every frame: an older phone (Mali-T830) drew
/// Settings at 5 frames a second with every panel blurred, 30 with only the
/// tab bar's. A device that is still too slow gets solid panels
/// (glass_performance_guard.dart).
class NebulaPanel extends StatelessWidget {
  const NebulaPanel({
    required this.child,
    super.key,
    this.radius,
    this.padding,
    this.color,
    this.blur = false,
  });

  final Widget child;

  /// Blur what is behind it (Liquid glass only): for a panel content passes
  /// under.
  final bool blur;
  final double? radius;
  final EdgeInsetsGeometry? padding;

  /// A fill of its own, instead of the look's.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    final double r = radius ?? p.radiusMd;
    final BorderRadius corners = BorderRadius.circular(r);
    final Widget inner = padding == null
        ? child
        : Padding(padding: padding!, child: child);
    switch (p.look) {
      case NebulaLook.minimal:
        return color == null
            ? inner
            : DecoratedBox(
                decoration: BoxDecoration(color: color, borderRadius: corners),
                child: inner,
              );
      case NebulaLook.soft:
      case NebulaLook.expressive:
        return DecoratedBox(
          decoration: BoxDecoration(
            color: color ?? p.surface,
            borderRadius: corners,
          ),
          child: inner,
        );
      case NebulaLook.glass:
        final bool sheen = !p.solidPanels && color == null;
        final BoxDecoration decoration = BoxDecoration(
          // Never with the gradient: Flutter paints a gradient through a
          // paint of this colour, so a 7% fill multiplied a 15% sheen down to
          // about 1% and the glass all but vanished on the phone.
          color: sheen ? null : color ?? p.surface,
          borderRadius: corners,
          // The new glass: a sheen falling off from the top edge, as light
          // on a pane, over the panel's tint.
          gradient: sheen
              ? LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const <double>[0, 0.42, 1],
                  colors: <Color>[
                    Color.alphaBlend(_sheen(p, 0.085), p.surface),
                    Color.alphaBlend(_sheen(p, 0.018), p.surface),
                    p.surface,
                  ],
                )
              : null,
          // Light glass: a dark hairline, as white on near-white had no
          // edge at all.
          border: Border.all(
            color: p.solidPanels
                ? p.panelEdge
                : (p.isDark ? _sheen(p, 0.10) : const Color(0x1A101014)),
          ),
          boxShadow: p.solidPanels
              ? null
              : <BoxShadow>[
                  // The mock-up's lift: a deep, tight shadow that sets the
                  // pane off the ground (0 18px 44px -14px).
                  if (p.isDark)
                    const BoxShadow(
                      color: Color(0x9E000000),
                      blurRadius: 44,
                      spreadRadius: -14,
                      offset: Offset(0, 18),
                    )
                  else
                    BoxShadow(
                      color: p.raisedShadow,
                      blurRadius: 24,
                      offset: const Offset(0, 8),
                    ),
                ],
        );
        if (p.solidPanels) {
          return DecoratedBox(decoration: decoration, child: inner);
        }
        if (!blur) {
          return CustomPaint(
            painter: _OuterShadow(
              shadow: decoration.boxShadow!.first,
              corners: corners,
            ),
            child: DecoratedBox(
              decoration: decoration.copyWith(boxShadow: <BoxShadow>[]),
              child: inner,
            ),
          );
        }
        // The blur is the expensive part, so only here, clipped to the
        // panel; Reduce transparency (above) has none at all. The shadow is
        // painted outside the panel only: under a see-through panel it
        // showed through as a dark band along the bottom.
        return CustomPaint(
          painter: _OuterShadow(
            shadow: decoration.boxShadow!.first,
            corners: corners,
          ),
          child: ClipRRect(
            borderRadius: corners,
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
              child: DecoratedBox(
                decoration: decoration.copyWith(boxShadow: <BoxShadow>[]),
                child: inner,
              ),
            ),
          ),
        );
    }
  }
}

/// A box shadow drawn only outside a rounded rectangle, as a CSS
/// box-shadow is. Flutter's own fills under the box, which shows through a
/// translucent panel.
class _OuterShadow extends CustomPainter {
  const _OuterShadow({required this.shadow, required this.corners});

  final BoxShadow shadow;
  final BorderRadius corners;

  @override
  void paint(Canvas canvas, Size size) {
    final RRect box = corners.toRRect(Offset.zero & size);
    canvas.save();
    // Even-odd: the ring between a large rect and the panel. Path.combine's
    // difference left the inside open on Impeller and in tests, so the 62%
    // black shadow showed through the translucent pane and turned the glass
    // into an outline on black.
    canvas.clipPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect((Offset.zero & size).inflate(shadow.blurRadius * 3))
        ..addRRect(box),
    );
    canvas.drawRRect(
      box.shift(shadow.offset).inflate(shadow.spreadRadius),
      Paint()
        ..color = shadow.color
        // CSS blur B is a Gaussian of sigma B / 2.
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, shadow.blurRadius / 2),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OuterShadow old) =>
      old.shadow != shadow || old.corners != corners;
}

/// A tap target with the redesign's interaction states: an overlay in the
/// text colour at 6% on hover and 12% pressed, and a 2 px accent focus ring
/// for the keyboard (DESIGN_SPEC §1.6-7).
class NebulaPressable extends StatefulWidget {
  const NebulaPressable({
    required this.child,
    required this.onTap,
    super.key,
    this.borderRadius = BorderRadius.zero,
    this.semanticLabel,
    this.selected,
    this.toggled,
    this.excludeChildSemantics = false,
  });

  final Widget child;
  final VoidCallback? onTap;
  final BorderRadius borderRadius;
  final String? semanticLabel;
  final bool? selected;
  final bool? toggled;
  final bool excludeChildSemantics;

  @override
  State<NebulaPressable> createState() => _NebulaPressableState();
}

class _NebulaPressableState extends State<NebulaPressable> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    final bool enabled = widget.onTap != null;
    return Semantics(
      container: true,
      button: widget.toggled == null,
      enabled: enabled,
      selected: widget.selected,
      toggled: widget.toggled,
      label: widget.semanticLabel,
      excludeSemantics: widget.excludeChildSemantics,
      // Excluding the children drops the InkWell's action with them, and a
      // screen reader then named a button it could not press.
      onTap: widget.excludeChildSemantics ? widget.onTap : null,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: widget.borderRadius,
          onFocusChange: (bool focused) => setState(() => _focused = focused),
          splashFactory: NoSplash.splashFactory,
          overlayColor: WidgetStateProperty.resolveWith((
            Set<WidgetState> states,
          ) {
            if (!enabled) {
              return null;
            }
            if (states.contains(WidgetState.pressed)) {
              return p.textPrimary.withValues(alpha: 0.12);
            }
            if (states.contains(WidgetState.hovered)) {
              return p.textPrimary.withValues(alpha: 0.06);
            }
            return Colors.transparent;
          }),
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: widget.borderRadius,
              border: _focused
                  ? Border.all(color: p.blue, width: 2)
                  : const Border.fromBorderSide(BorderSide.none),
            ),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}
