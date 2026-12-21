import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/features/connect/servers_screen.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';

void main() {
  final AppText text = lookupAppText(const Locale('en'));

  test('a protocol that did not answer says so, not a negative delay', () {
    expect(
      delayLabel(text, const ProtocolDelay.failed()),
      text.latencyNoAnswer,
    );
  });

  test('a measured protocol shows its delay, and its speed when known', () {
    expect(delayLabel(text, const ProtocolDelay.measured(42)), '42 ms');
    expect(
      delayLabel(text, const ProtocolDelay.measured(42, megabits: 48)),
      '42 ms · ${text.speedMegabits('48')}',
    );
  });

  test('nothing is shown while the test runs or before it', () {
    expect(delayLabel(text, null), isNull);
    expect(delayLabel(text, const ProtocolDelay.testing()), isNull);
  });
}
