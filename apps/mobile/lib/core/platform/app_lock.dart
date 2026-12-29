import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/app_localizations.dart';
import '../theme/color_tokens.dart';
import '../widgets/nebula/nebula_controls.dart';
import '../wireguard/native_tunnel_channel.dart';

final ownerCheckProvider = Provider<Future<OwnerCheck> Function(String title)>(
  (Ref ref) => const NativeTunnelChannel().confirmOwner,
);

/// How long the app may be left before it asks again. Not at once: the
/// system's own questions (this one, the VPN permission, a file to open) are
/// other screens too.
const Duration appLockAfter = Duration(minutes: 1);

/// Covers [child] until the phone's own unlock is given, while [on]. The
/// VPN, its tile and its notification go on as they are.
class AppLock extends ConsumerStatefulWidget {
  const AppLock({required this.on, required this.child, super.key});

  final bool on;
  final Widget child;

  @override
  ConsumerState<AppLock> createState() => _AppLockState();
}

class _AppLockState extends ConsumerState<AppLock> with WidgetsBindingObserver {
  // Only an app that opens with it on starts locked; turning it on has just
  // asked.
  late bool _locked = widget.on;
  bool _asking = false;
  DateTime? _left;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_locked) {
      WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_ask()));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden) {
      _left ??= DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      final DateTime? left = _left;
      _left = null;
      if (widget.on &&
          !_locked &&
          left != null &&
          // Also when the clock was set back meanwhile.
          DateTime.now().difference(left).abs() >= appLockAfter) {
        setState(() => _locked = true);
        unawaited(_ask());
      }
    }
  }

  /// The Back button must not walk through the pages under the cover.
  @override
  Future<bool> didPopRoute() async => widget.on && _locked;

  Future<void> _ask() async {
    if (_asking || !mounted) {
      return;
    }
    _asking = true;
    OwnerCheck answer = OwnerCheck.no;
    try {
      answer = await ref.read(ownerCheckProvider)(
        AppText.of(context).appLockUnlock,
      );
    } on Object {
      // Stays locked; the button asks again.
    }
    _asking = false;
    // A phone whose own lock was taken off has nothing to ask with, and
    // taking it off needed that lock.
    if (mounted && answer != OwnerCheck.no) {
      setState(() => _locked = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool covered = widget.on && _locked;
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        // Kept as it is underneath, but out of reach of a keyboard and of
        // screen readers.
        ExcludeFocus(
          excluding: covered,
          child: ExcludeSemantics(excluding: covered, child: widget.child),
        ),
        if (covered)
          Material(
            color: context.palette.canvas,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    Icons.lock_outline,
                    size: 40,
                    color: context.palette.textPrimary,
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: 240,
                    child: NebulaButton(
                      label: AppText.of(context).appLockUnlock,
                      onPressed: () => unawaited(_ask()),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
