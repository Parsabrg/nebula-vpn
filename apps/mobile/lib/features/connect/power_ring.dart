import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/theme/color_tokens.dart';
import '../../core/theme/look.dart';
import 'connect_view.dart';

/// The new layout's one control: the state in words inside a round button
/// that connects, cancels or disconnects. Lit in the accent while
/// protected, amber while connected but not carrying, a spinning arc while
/// connecting, a quiet ring while off.
///
/// It moves, gently, so the one control reads as live: a glow that breathes
/// while off (opacity only), a comet running round the edge while
/// connecting, and the lit edge turning slowly while protected. With the
/// system's reduce-motion setting it holds still.
class PowerRing extends StatefulWidget {
  const PowerRing({
    required this.view,
    required this.title,
    super.key,
    this.titleColor,
    this.subline,
    this.sublineColor,
    this.warn = false,
    this.onTap,
    this.onLongPress,
  });

  final ConnectView view;
  final String title;
  final Color? titleColor;
  final String? subline;
  final Color? sublineColor;

  /// Connected but not carrying, or not protected: amber, not the accent.
  final bool warn;
  final VoidCallback? onTap;

  /// The connection's details: a long press on the control itself.
  final VoidCallback? onLongPress;

  static const double size = 236;

  /// Off in widget tests: a loop never settles, so pumpAndSettle would wait
  /// for ever.
  @visibleForTesting
  static bool debugMotion = true;

  @override
  State<PowerRing> createState() => _PowerRingState();
}

class _PowerRingState extends State<PowerRing>
    with SingleTickerProviderStateMixin {
  late final AnimationController _loop = AnimationController(vsync: this);

  /// One turn of the loop: quick while connecting, slow otherwise.
  Duration get _period => widget.view == ConnectView.connecting
      ? const Duration(milliseconds: 1400)
      : const Duration(seconds: 12);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _run();
  }

  @override
  void didUpdateWidget(PowerRing old) {
    super.didUpdateWidget(old);
    if (old.view != widget.view) {
      _run();
    }
  }

  void _run() {
    final bool still =
        !PowerRing.debugMotion || MediaQuery.disableAnimationsOf(context);
    _loop.duration = _period;
    if (still) {
      _loop.stop();
    } else {
      _loop.repeat();
    }
  }

  @override
  void dispose() {
    _loop.dispose();
    super.dispose();
  }

  ConnectView get view => widget.view;
  String get title => widget.title;
  String? get subline => widget.subline;
  bool get warn => widget.warn;
  Color? get titleColor => widget.titleColor;
  Color? get sublineColor => widget.sublineColor;
  static const double size = PowerRing.size;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    final bool on = view == ConnectView.protected && !warn;
    final bool filled = on && p.look == NebulaLook.expressive;
    final Color edge = warn
        ? p.amber
        : on
        ? p.blue
        : p.hairline;
    final Color ink = filled ? p.onAccent : (titleColor ?? p.textMax);
    final Color quiet = filled
        ? p.onAccent.withValues(alpha: 0.72)
        : (sublineColor ?? p.textMuted);
    final Color fill = filled
        ? p.blue
        : p.look == NebulaLook.minimal
        ? Colors.transparent
        : p.surface;

    final bool glass = p.look == NebulaLook.glass && !p.solidPanels;
    final bool connecting = view == ConnectView.connecting;
    // A lit edge: the accent swept round while protected, a comet with a
    // fading tail while connecting.
    final bool lit = (on || connecting) && glass;
    // The mock-up's orb: a glass pane (sheen from the top over the panel
    // tint), a lit edge swept round in the accent while protected, a halo
    // and a glow under it.
    // Inside a lit edge the pane sits on the page colour, or the edge's
    // sweep would show through it.
    final Color base = lit ? Color.alphaBlend(fill, p.canvas) : fill;
    final Gradient? sheen = glass && !filled
        ? LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const <double>[0, 0.42, 1],
            colors: <Color>[
              Color.alphaBlend(Colors.white.withValues(alpha: 0.085), base),
              Color.alphaBlend(Colors.white.withValues(alpha: 0.018), base),
              base,
            ],
          )
        : null;
    final Widget face = AnimatedBuilder(
      animation: _loop,
      builder: (BuildContext context, Widget? child) {
        final double t = _loop.value;
        // Two breaths per turn while protected or off (6 s each): slow
        // enough to read as calm, an opacity change only.
        final double breath = 0.5 - 0.5 * math.cos(t * 4 * math.pi);
        return Container(
          width: size,
          height: size,
          padding: EdgeInsets.all(lit ? 3 : 0),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: lit
                ? SweepGradient(
                    transform: GradientRotation(3.5 + t * 2 * math.pi),
                    colors: connecting
                        ? <Color>[
                            p.blue.withValues(alpha: 0),
                            p.blue.withValues(alpha: 0.15),
                            Color.lerp(p.blue, const Color(0xFF8FD3FF), 0.6)!,
                            p.blue.withValues(alpha: 0),
                          ]
                        : <Color>[
                            edge,
                            Color.lerp(edge, const Color(0xFF8FD3FF), 0.7)!,
                            edge,
                            edge.withValues(alpha: 0.15),
                            edge,
                          ],
                    stops: connecting
                        ? const <double>[0, 0.55, 0.97, 1]
                        : const <double>[0, 0.3, 0.6, 0.75, 1],
                  )
                : null,
            border: lit
                ? null
                : Border.all(color: edge, width: on || warn ? 2 : 1.5),
            boxShadow: on
                ? <BoxShadow>[
                    BoxShadow(
                      color: p.blue.withValues(alpha: 0.10),
                      spreadRadius: 6,
                    ),
                    BoxShadow(
                      color: p.blue.withValues(
                        alpha: (filled ? 0.40 : 0.45) + 0.15 * breath,
                      ),
                      blurRadius: 60,
                      spreadRadius: -6,
                    ),
                  ]
                : glass
                ? <BoxShadow>[
                    // Off: a faint accent glow breathing under the pane,
                    // so the one control invites the tap.
                    if (!warn && !connecting)
                      BoxShadow(
                        color: p.blue.withValues(alpha: 0.06 + 0.12 * breath),
                        blurRadius: 50,
                        spreadRadius: -8,
                      ),
                    const BoxShadow(
                      color: Color(0x8C000000),
                      blurRadius: 60,
                      spreadRadius: -18,
                      offset: Offset(0, 24),
                    ),
                  ]
                : null,
          ),
          child: child,
        );
      },
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          // Not with the sheen: a gradient is painted through this colour,
          // which multiplied the pane's tint away.
          color: sheen == null ? base : null,
          gradient: sheen,
        ),
        child: Padding(
          padding: const EdgeInsets.all(24),
          // Large system text shrinks to fit the disc rather than spill out.
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: size - 48),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Icon(
                    Icons.power_settings_new,
                    size: 28,
                    color: filled
                        ? p.onAccent
                        : on
                        ? p.blue
                        : warn
                        ? p.amber
                        : p.textMuted,
                  ),
                  const SizedBox(height: 10),
                  // One word is never broken: it shrinks to the ring instead.
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: ConstrainedBox(
                      constraints: title.contains(' ')
                          ? const BoxConstraints(maxWidth: size - 48)
                          : const BoxConstraints(),
                      child: Text(
                        title,
                        maxLines: title.contains(' ') ? 2 : 1,
                        textAlign: TextAlign.center,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: title.length > 12 ? 22 : 28,
                          height: 1.1,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.5,
                          color: ink,
                        ),
                      ),
                    ),
                  ),
                  if (subline != null && subline!.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      subline!,
                      maxLines: 3,
                      textAlign: TextAlign.center,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.3,
                        color: quiet,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );

    return Semantics(
      button: true,
      enabled: widget.onTap != null,
      label: subline == null ? title : '$title, $subline',
      excludeSemantics: true,
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: SizedBox(
        width: size + 16,
        height: size + 16,
        child: Stack(
          alignment: Alignment.center,
          children: <Widget>[
            // The other looks show progress as a spinner; Liquid glass runs
            // a comet round the edge instead.
            if (connecting && !lit)
              SizedBox(
                width: size + 10,
                height: size + 10,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: p.blue,
                  backgroundColor: p.hairline,
                ),
              ),
            Material(
              type: MaterialType.transparency,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: widget.onTap,
                onLongPress: widget.onLongPress,
                customBorder: const CircleBorder(),
                child: face,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
