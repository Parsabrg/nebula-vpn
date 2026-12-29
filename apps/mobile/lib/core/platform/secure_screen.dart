import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../wireguard/native_tunnel_channel.dart';

/// Keeps [child] out of screenshots and the recent-apps preview on Android
/// while it is shown: for screens that show subscription links
/// or client keys, and around the whole app when the person asks for it.
/// Elsewhere it does nothing.
class SecureScreen extends StatefulWidget {
  const SecureScreen({required this.child, this.on = true, super.key});

  /// False leaves [child] as it is, at the same place in the tree.
  final bool on;

  final Widget child;

  @override
  State<SecureScreen> createState() => _SecureScreenState();
}

// Counts open secure screens, so closing one inside another keeps the flag.
int _open = 0;

Future<void> _apply() async {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return;
  }
  try {
    await const NativeTunnelChannel().setSecure(secure: _open > 0);
  } on Object {
    // Older native side: nothing to do.
  }
}

class _SecureScreenState extends State<SecureScreen> {
  @override
  void initState() {
    super.initState();
    _count(widget.on ? 1 : 0);
  }

  @override
  void didUpdateWidget(SecureScreen old) {
    super.didUpdateWidget(old);
    _count((widget.on ? 1 : 0) - (old.on ? 1 : 0));
  }

  void _count(int change) {
    if (change != 0) {
      _open += change;
      _apply();
    }
  }

  @override
  void dispose() {
    _count(widget.on ? -1 : 0);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
