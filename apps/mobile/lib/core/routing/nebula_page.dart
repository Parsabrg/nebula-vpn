import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/home/desktop_frame.dart';
import '../theme/color_tokens.dart';
import '../theme/motion_tokens.dart';
import '../theme/reduced_motion.dart';

/// The single point every top-level route's page transition passes
/// through, so the reduced-motion preference is honored in exactly one
/// place rather than by each route redeclaring it.
CustomTransitionPage<void> buildNebulaPage(
  BuildContext context,
  GoRouterState state,
  Widget child,
) {
  final Duration duration = effectiveDuration(context, NebulaMotion.standard);
  return CustomTransitionPage<void>(
    key: state.pageKey,
    // A screen pushed inside the app keeps the desktop sidebar beside it.
    child: state.uri.path.startsWith('/home')
        ? DesktopFrame(location: state.uri.path, child: child)
        : child,
    transitionDuration: duration,
    reverseTransitionDuration: duration,
    transitionsBuilder:
        (
          BuildContext context,
          Animation<double> animation,
          Animation<double> secondaryAnimation,
          Widget child,
        ) {
          return nebulaFadeThrough(animation, secondaryAnimation, child);
        },
  );
}

/// Fade through: the page going away fades out over the first third, the
/// new one fades in after it, each on its own background. A plain
/// cross-fade of Liquid glass's see-through pages showed both at once, one
/// over the other.
Widget nebulaFadeThrough(
  Animation<double> animation,
  Animation<double> secondaryAnimation,
  Widget child,
) => FadeTransition(
  opacity: CurvedAnimation(
    parent: animation,
    curve: const Interval(0.35, 1, curve: NebulaMotion.standardCurve),
  ),
  child: FadeTransition(
    opacity: ReverseAnimation(
      CurvedAnimation(
        parent: secondaryAnimation,
        curve: const Interval(0, 0.35, curve: Curves.easeIn),
      ),
    ),
    child: GlassBackdrop(child: child),
  ),
);

/// [nebulaFadeThrough] for routes pushed with a MaterialPageRoute.
class NebulaFadeThroughBuilder extends PageTransitionsBuilder {
  const NebulaFadeThroughBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => nebulaFadeThrough(animation, secondaryAnimation, child);
}
