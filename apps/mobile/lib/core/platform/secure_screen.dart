import 'dart:io';

import 'package:flutter/widgets.dart';

import '../wireguard/native_tunnel_channel.dart';

/// Keeps [child] out of screenshots and the recent-apps preview on Android
/// while it is shown (review S-06): for screens that show subscription links
/// or client keys. Elsewhere it does nothing.
class SecureScreen extends StatefulWidget {
  const SecureScreen({required this.child, super.key});

  final Widget child;

  @override
  State<SecureScreen> createState() => _SecureScreenState();
}

// Counts open secure screens, so closing one inside another keeps the flag.
int _open = 0;

Future<void> _apply() async {
  if (!Platform.isAndroid) {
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
    _open++;
    _apply();
  }

  @override
  void dispose() {
    _open--;
    _apply();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
