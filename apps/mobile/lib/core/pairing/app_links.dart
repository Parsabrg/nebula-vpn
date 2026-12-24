import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

const String appLinkScheme = 'nebula:';

/// The link a desktop launch was given, or null. Overridden in `main()`.
final launchLinkProvider = Provider<String?>((Ref ref) => null);

/// `nebula:` links opened from outside the app: the one that launched it,
/// then each one opened while it runs.
///
/// Whoever sends one is a stranger -- any website or program can -- so a link
/// is only ever a question to the person (see `offerPairingLink`).
final appLinksProvider = Provider<Stream<String>>((Ref ref) {
  const MethodChannel channel = MethodChannel('org.nebulavpn/links');
  late final StreamController<String> links;
  void add(Object? link) {
    if (link is String && link.startsWith(appLinkScheme) && !links.isClosed) {
      links.add(link);
    }
  }

  links = StreamController<String>(
    onListen: () async {
      channel.setMethodCallHandler((MethodCall call) async {
        if (call.method == 'linkOpened') {
          add(call.arguments);
        }
      });
      add(ref.read(launchLinkProvider));
      if (Platform.isAndroid) {
        // Kept by the activity: on a cold start nothing listens here yet.
        add(await channel.invokeMethod<String>('takeLink'));
      }
    },
    onCancel: () => channel.setMethodCallHandler(null),
  );
  return links.stream;
});
