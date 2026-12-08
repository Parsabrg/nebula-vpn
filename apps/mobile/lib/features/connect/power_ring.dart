import 'package:material_ui/material_ui.dart';

import '../../core/theme/color_tokens.dart';
import '../../core/theme/look.dart';
import 'connect_view.dart';

/// The new layout's one control: the state in words inside a round button
/// that connects, cancels or disconnects. Lit in the accent while
/// protected, amber while connected but not carrying, a spinning arc while
/// connecting, a quiet ring while off.
class PowerRing extends StatelessWidget {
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
    // The mock-up's orb: a glass pane (sheen from the top over the panel
    // tint), a lit edge swept round in the accent while protected, a halo
    // and a glow under it.
    // Inside a lit edge the pane sits on the page colour, or the edge's
    // sweep would show through it.
    final Color base = on && glass ? Color.alphaBlend(fill, p.canvas) : fill;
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
    final Widget face = AnimatedContainer(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
      width: size,
      height: size,
      padding: EdgeInsets.all(on && glass ? 3 : 0),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: on && glass
            ? SweepGradient(
                transform: const GradientRotation(3.5),
                colors: <Color>[
                  edge,
                  Color.lerp(edge, const Color(0xFF8FD3FF), 0.7)!,
                  edge,
                  edge.withValues(alpha: 0.15),
                  edge,
                ],
                stops: const <double>[0, 0.3, 0.6, 0.75, 1],
              )
            : null,
        border: on && glass
            ? null
            : Border.all(color: edge, width: on || warn ? 2 : 1.5),
        boxShadow: on
            ? <BoxShadow>[
                BoxShadow(
                  color: p.blue.withValues(alpha: 0.10),
                  spreadRadius: 6,
                ),
                BoxShadow(
                  color: p.blue.withValues(alpha: filled ? 0.45 : 0.55),
                  blurRadius: 60,
                  spreadRadius: -6,
                ),
              ]
            : glass
            ? const <BoxShadow>[
                BoxShadow(
                  color: Color(0x8C000000),
                  blurRadius: 60,
                  spreadRadius: -18,
                  offset: Offset(0, 24),
                ),
              ]
            : null,
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: base,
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
                  Text(
                    title,
                    maxLines: 2,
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
      enabled: onTap != null,
      label: subline == null ? title : '$title, $subline',
      excludeSemantics: true,
      child: SizedBox(
        width: size + 16,
        height: size + 16,
        child: Stack(
          alignment: Alignment.center,
          children: <Widget>[
            if (view == ConnectView.connecting)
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
                onTap: onTap,
                onLongPress: onLongPress,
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
