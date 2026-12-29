import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/features/connect/widget_content.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';

void main() {
  test('a country code is drawn as its flag', () {
    expect(flagOf('nl'), '\u{1F1F3}\u{1F1F1}');
  });

  test('a locked app gives the widget on or off and nothing else', () async {
    final AppText text = await AppText.delegate.load(const Locale('en'));
    const DevicesState state = DevicesState(
      loadStatus: DevicesLoadStatus.loaded,
      autoServer: true,
    );
    final WidgetContent locked = widgetContentOf(state, text, appLock: true)!;
    expect(locked.state, text.wordOff);
    expect(locked.rtl, isFalse);
    expect(<String>[
      locked.server,
      locked.protocol,
      locked.nextServer,
      locked.nextProtocol,
    ], everyElement(isEmpty));
    // Nothing is said, and so nothing replaced, while still loading.
    expect(
      widgetContentOf(
        const DevicesState(loadStatus: DevicesLoadStatus.loading),
        text,
        appLock: false,
      ),
      isNull,
    );
  });
}
