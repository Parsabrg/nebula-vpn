import 'dart:async';

import 'package:nebula_mobile/features/connect/power_ring.dart';

/// Runs before every test file: the Connect ring's idle loop would keep
/// pumpAndSettle waiting for ever.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  PowerRing.debugMotion = false;
  await testMain();
}
