import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A phone setting that can hold a VPN back while its app is off screen.
enum BackgroundLimit { batterySaver, dataSaver, background }

/// The ones that are on and that Nebula is not exempt from. Asked only while
/// nothing gets through (Connect names them then), and changes nothing.
final backgroundLimitsProvider =
    FutureProvider.autoDispose<List<BackgroundLimit>>(
      (Ref ref) => readBackgroundLimits(),
    );

Future<List<BackgroundLimit>> readBackgroundLimits({bool? android}) async {
  if (!(android ?? Platform.isAndroid)) {
    return const <BackgroundLimit>[];
  }
  try {
    final List<String>? on = await const MethodChannel(
      'org.nebulavpn/wireguard_tunnel',
    ).invokeListMethod<String>('backgroundLimits');
    return <BackgroundLimit>[
      for (final BackgroundLimit limit in BackgroundLimit.values)
        if (on?.contains(limit.name) ?? false) limit,
    ];
  } on Exception {
    // Only a hint: without it the message says what it always did.
    return const <BackgroundLimit>[];
  }
}
