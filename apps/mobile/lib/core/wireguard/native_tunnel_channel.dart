import 'dart:async';

import 'package:flutter/services.dart';

import '../tunnel/tunnel_traffic.dart';
import 'tunnel_controller.dart' show TunnelRequest;

/// The answer to the phone's own unlock question; [none] where the phone has
/// no lock to ask with.
enum OwnerCheck { yes, no, none }

/// Bridges to each platform's real tunnel bring-up: Android's
/// [MainActivity] (the official WireGuard Android library via JNI) over this
/// channel, or (on Windows) a direct `dart:io` shell-out to the official
/// `wireguard.exe` -- see [WindowsWireGuardTunnel]. Both reuse the real
/// WireGuard implementation rather than reimplementing the protocol.
class NativeTunnelChannel {
  const NativeTunnelChannel();

  static const MethodChannel _channel = MethodChannel(
    'org.nebulavpn/wireguard_tunnel',
  );

  /// Android only: must be granted before [connect] can succeed. A no-op
  /// returning true on platforms with no such consent step.
  Future<bool> requestPermission() async {
    final bool? granted = await _channel.invokeMethod<bool>(
      'requestPermission',
    );
    return granted ?? false;
  }

  /// Android only: whether the user has approved this app as a VPN, found
  /// out without changing anything (see MainActivity.vpnConsentHeld).
  Future<bool> hasPermission() async {
    return await _channel.invokeMethod<bool>('hasPermission') ?? false;
  }

  /// Android only: whose VPN is up, or null where Android does not say.
  Future<String?> vpnOwner() {
    return _channel.invokeMethod<String>('vpnOwner');
  }

  /// Android only: whether any network but a VPN offers the internet, or
  /// null where Android does not say.
  Future<bool?> hasNetwork() {
    return _channel.invokeMethod<bool>('hasNetwork');
  }

  /// Android only: copies [text] marked sensitive (Android 13 and later
  /// hide it from the clipboard preview). See copySensitive.
  Future<void> copySensitive(String text) {
    return _channel.invokeMethod<void>('copySensitive', <String, String>{
      'text': text,
    });
  }

  /// Asks for the phone's own unlock, with [title] over it.
  Future<OwnerCheck> confirmOwner(String title) async =>
      OwnerCheck.values.byName(
        await _channel.invokeMethod<String>('confirmOwner', <String, Object?>{
              'title': title,
            }) ??
            'no',
      );

  /// Android only: blocks screenshots and the recent-apps preview while
  /// [secure]. See SecureScreen.
  Future<void> setSecure({required bool secure}) {
    return _channel.invokeMethod<void>('setSecure', <String, bool>{
      'secure': secure,
    });
  }

  /// Android only: asks where to keep a file called [name] and writes
  /// [bytes] there; false when the person went back.
  Future<bool> saveDocument(String name, Uint8List bytes) async {
    return await _channel.invokeMethod<bool>('saveDocument', <String, Object>{
          'name': name,
          'bytes': bytes,
        }) ??
        false;
  }

  /// Android only: taps on the Quick Settings tile and on the tunnel
  /// notification's Disconnect button.
  ///
  /// The first listener also receives the tap that launched the app, if one
  /// did. One listener at a time: the channel has a single handler.
  Stream<TunnelRequest> tunnelRequests() {
    late final StreamController<TunnelRequest> requests;
    Future<void> take() async {
      final TunnelRequest? taken = switch (await _channel.invokeMethod<String>(
        'takeTunnelRequest',
      )) {
        'connect' => TunnelRequest.connect,
        'disconnect' => TunnelRequest.disconnect,
        _ => null,
      };
      if (taken != null && !requests.isClosed) {
        requests.add(taken);
      }
    }

    requests = StreamController<TunnelRequest>(
      onListen: () {
        _channel.setMethodCallHandler((MethodCall call) async {
          if (call.method == 'tunnelRequested') {
            await take();
          }
        });
        unawaited(take());
      },
      onCancel: () => _channel.setMethodCallHandler(null),
    );
    return requests.stream;
  }

  Future<void> connect(String configText) async {
    await _channel.invokeMethod<void>('connect', <String, Object?>{
      'config': configText,
    });
  }

  Future<void> disconnect() async {
    await _channel.invokeMethod<void>('disconnect');
  }

  /// Counters for the running tunnel, or null when none is up.
  ///
  /// Null is carried all the way through rather than collapsed to zeroes: a
  /// tunnel that is down and one that has carried nothing are different, and
  /// the screen draws them differently.
  /// Counters for the VPN interface itself, whichever transport built it.
  ///
  /// The engine-specific readings above only exist for engines this app runs
  /// in-process. Hysteria2 is a child process with no counters to ask, so
  /// this reads what the kernel counted crossing the tunnel -- payload, which
  /// means the same thing the Xray counters mean, and excludes this app's own
  /// calls to the control plane.
  Future<TunnelTraffic?> readTunTraffic() async {
    final Map<Object?, Object?>? reading = await _channel
        .invokeMethod<Map<Object?, Object?>>('readTunTraffic');
    if (reading == null) {
      return null;
    }
    final Object? rx = reading['rxBytes'];
    final Object? tx = reading['txBytes'];
    if (rx is! int || tx is! int) {
      return null;
    }
    return TunnelTraffic(rxBytes: rx, txBytes: tx);
  }

  Future<TunnelTraffic?> readTraffic() async {
    final Map<Object?, Object?>? reading = await _channel
        .invokeMethod<Map<Object?, Object?>>('readTraffic');
    if (reading == null) {
      return null;
    }
    final Object? rx = reading['rxBytes'];
    final Object? tx = reading['txBytes'];
    if (rx is! int || tx is! int) {
      return null;
    }
    // No elapsed: wireguard-go counts bytes, not time, and this process
    // cannot know when a tunnel it did not start came up.
    return TunnelTraffic(rxBytes: rx, txBytes: tx);
  }

  /// Android only: when the running WireGuard tunnel last completed a
  /// handshake, in epoch milliseconds -- 0 when it never has, null when no
  /// tunnel is up.
  Future<int?> wireguardHandshakeMillis() {
    return _channel.invokeMethod<int>('wireguardHandshake');
  }

  /// Android only: the installed version name, from the pubspec version.
  Future<String?> appVersion() {
    return _channel.invokeMethod<String>('appVersion');
  }

  /// Android only: the processor's ABI (`arm64-v8a`), which APK to fetch.
  Future<String?> primaryAbi() async {
    try {
      return await _channel.invokeMethod<String>('primaryAbi');
    } on Object {
      return null;
    }
  }

  /// Android only: what the home-screen widget shows from now on.
  Future<void> setWidget(Map<String, Object?> content) =>
      _channel.invokeMethod<void>('setWidget', content);

  /// Android only: this app's installer, to the system's share sheet.
  Future<void> shareApp(String title) => _channel.invokeMethod<void>(
    'shareApp',
    <String, Object?>{'title': title},
  );

  /// Android only: the folder an update is downloaded to (in the app's
  /// cache, where the installer can be handed it).
  Future<String> updateDirectory() async {
    return (await _channel.invokeMethod<String>('updateDirectory'))!;
  }

  /// Android only: Aether's folder, where its WARP identities are.
  Future<String> aetherDirectory() async {
    return (await _channel.invokeMethod<String>('aetherDirectory'))!;
  }

  /// Android only: hands a downloaded APK to the system installer, which
  /// asks the person to confirm. Throws when it cannot be opened.
  Future<void> installApk(String path) async {
    final bool opened =
        await _channel.invokeMethod<bool>('installApk', <String, Object?>{
          'path': path,
        }) ??
        false;
    if (!opened) {
      throw StateError('the installer could not be opened');
    }
  }

  /// Android only: opens an https page in the browser.
  Future<bool> openUrl(Uri url) async {
    try {
      return await _channel.invokeMethod<bool>('openUrl', <String, Object?>{
            'url': url.toString(),
          }) ??
          false;
    } on Object {
      return false;
    }
  }

  /// Opens Android's VPN settings, where the always-on and
  /// block-connections-without-VPN switches live -- the only real kill switch
  /// on the platform, and one no ordinary app can enable for itself.
  ///
  /// Returns false when the screen could not be opened (an OEM build not
  /// exposing the standard action, or a non-Android platform), so the caller
  /// can fall back to telling the user where to look rather than appearing to
  /// have done nothing.
  /// Android's always-on and block-without-VPN switches for this app, as the
  /// tunnel last found them, or null if it never ran since being installed:
  /// only a running VPN service can ask Android.
  Future<({bool alwaysOn, bool lockdown})?> killSwitch() async {
    try {
      final String? state = await _channel.invokeMethod<String>('killSwitch');
      if (state == null || state.length != 2) {
        return null;
      }
      return (alwaysOn: state[0] == '1', lockdown: state[1] == '1');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<bool> openVpnSettings() async {
    try {
      final bool? opened = await _channel.invokeMethod<bool>('openVpnSettings');
      return opened ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
