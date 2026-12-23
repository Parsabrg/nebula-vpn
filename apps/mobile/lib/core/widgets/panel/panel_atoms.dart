import 'package:material_ui/material_ui.dart';

import '../../theme/color_tokens.dart';
import '../../theme/reduced_motion.dart';

/// A pill-shaped placeholder that breathes on a 1.6s cycle.
///
/// The handoff is specific that the loading state is a skeleton and not a
/// spinner, sized and positioned where the real content will be, so the screen
/// does not jump when it arrives.
class SkeletonBar extends StatefulWidget {
  const SkeletonBar({required this.width, super.key, this.height = 16});

  final double width;
  final double height;

  @override
  State<SkeletonBar> createState() => _SkeletonBarState();
}

class _SkeletonBarState extends State<SkeletonBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Widget bar = Container(
      width: widget.width,
      height: widget.height,
      decoration: BoxDecoration(
        color: context.palette.hairline,
        borderRadius: BorderRadius.circular(widget.height / 2),
      ),
    );

    if (effectiveDuration(context, const Duration(seconds: 1)) ==
        Duration.zero) {
      return bar;
    }
    return FadeTransition(
      opacity: Tween<double>(
        begin: 0.55,
        end: 1,
      ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut)),
      child: bar,
    );
  }
}
