import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/history/connection_history.dart';
import '../../core/storage/storage_providers.dart';
import '../../core/tunnel/tunnel_traffic.dart';
import '../connect/tunnel_traffic_provider.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';

/// How often a connection's figures are read for the history. What was moved
/// since the last reading is lost when the computer goes down.
const Duration historyInterval = Duration(minutes: 1);

/// The history, or null while it is off: then nothing is written.
final historyProvider = NotifierProvider<HistoryController, ConnectionHistory?>(
  HistoryController.new,
);

/// Keeps the connection history on this device, by watching the connection
/// from outside. Nothing here is sent anywhere, and Nebula's backup file
/// leaves it out.
class HistoryController extends Notifier<ConnectionHistory?> {
  static const String onKey = 'nebula.history_on';
  static const String key = 'nebula.history';

  Timer? _timer;
  AppLifecycleListener? _lifecycle;

  /// The connection being kept is up.
  bool _open = false;

  /// What was chosen when it came up. Choosing something else ends it.
  (bool, String?, String?)? _choice;

  static (bool, String?, String?) _chosen(DevicesState s) =>
      (s.autoServer, s.selectedServerCode, s.selectedProfileCode);

  @override
  ConnectionHistory? build() {
    final prefs = ref.read(sharedPreferencesProvider);
    _open = false;
    ref.onDispose(_stop);
    if (prefs.getBool(onKey) != true) {
      return null;
    }
    ref.listen(devicesControllerProvider, _follow);
    // One already up when the app opens is found once this has a state.
    unawaited(
      Future<void>.microtask(() {
        if (ref.mounted) {
          _follow(null, ref.read(devicesControllerProvider));
        }
      }),
    );
    return ConnectionHistory.decode(prefs.getString(key));
  }

  Future<void> setOn({required bool on}) async {
    final prefs = ref.read(sharedPreferencesProvider);
    if (on) {
      await prefs.setBool(onKey, true);
    } else {
      // First, so that nothing is written again behind the deletion.
      state = null;
      await prefs.remove(onKey);
      await prefs.remove(key);
    }
    ref.invalidateSelf();
  }

  Future<void> clear() async {
    if (state == null) {
      return;
    }
    _stop();
    _open = false;
    _save(const ConnectionHistory());
    _follow(null, ref.read(devicesControllerProvider));
  }

  void _save(ConnectionHistory next) {
    state = next;
    unawaited(
      ref.read(sharedPreferencesProvider).setString(key, next.encode()),
    );
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    _lifecycle?.dispose();
    _lifecycle = null;
  }

  void _follow(DevicesState? before, DevicesState now) {
    final ConnectionHistory? history = state;
    if (history == null) {
      return;
    }
    if (!_open) {
      final HistorySession? top = history.sessions.firstOrNull;
      // The app may end a connection as if asked to and say why right after.
      if (before != null &&
          top?.end == HistoryEnd.you &&
          !now.isSubmitting &&
          before.actionErrorMessage == null &&
          now.actionErrorMessage != null &&
          DateTime.now().difference(top!.seen).inSeconds < 5) {
        _save(history.closed(HistoryEnd.lost, top.seen));
      }
      // Or, for a setting, connect again at once.
      if (before?.isSubmitting == false &&
          now.isSubmitting &&
          top?.end == HistoryEnd.you &&
          DateTime.now().difference(top!.seen).inMilliseconds < 500) {
        _save(history.closed(HistoryEnd.changed, top.seen));
      }
      // Up and settled on: Fastest and Automatic bring up several on the way.
      if (now.tunnelEstablished && !now.isSubmitting && !now.choosing) {
        _begin(history, now);
      }
      return;
    }
    if (!now.tunnelEstablished) {
      _stop();
      _open = false;
      _save(history.closed(_whyEnded(before, now), DateTime.now()));
      return;
    }
    if (before?.stall == null && now.stall != null) {
      _save(history.stalled());
    }
    if (before?.isSubmitting == false && now.isSubmitting) {
      // About to end: its last figures, while there is an engine to ask.
      unawaited(sample());
    }
  }

  HistoryEnd _whyEnded(DevicesState? before, DevicesState now) =>
      now.internetBlocked || now.actionErrorMessage != null
      ? HistoryEnd.lost
      : now.isSubmitting || _chosen(now) != _choice
      ? HistoryEnd.changed
      : before?.isSubmitting ?? false
      ? HistoryEnd.you
      : HistoryEnd.outside;

  void _begin(ConnectionHistory history, DevicesState now) {
    _open = true;
    _choice = _chosen(now);
    final DateTime at = DateTime.now();
    final String? code = now.connectedServerCode;
    final String profile =
        now.activeProfileCode ?? now.activeProtocolCode ?? '';
    _save(
      history.opened(
        start: now.tunnelEstablishedAt ?? at,
        now: at,
        server:
            now.servers.where((s) => s.code == code).firstOrNull?.displayName ??
            code ??
            '',
        protocol: now.profileLabel(profile),
      ),
    );
    _timer = Timer.periodic(historyInterval, (_) => unawaited(sample()));
    _lifecycle = AppLifecycleListener(
      onStateChange: (AppLifecycleState s) {
        if (s == AppLifecycleState.resumed || s == AppLifecycleState.hidden) {
          unawaited(sample());
        }
      },
    );
    unawaited(sample());
  }

  /// Reads the figures once. The provider asks the engine every second while
  /// somebody listens, so this does not stay.
  Future<void> sample() async {
    if (!_open) {
      return;
    }
    final Completer<TunnelTraffic?> read = Completer<TunnelTraffic?>();
    final ProviderSubscription<AsyncValue<TunnelTraffic?>> listening = ref
        .listen(tunnelTrafficProvider, (_, AsyncValue<TunnelTraffic?> next) {
          // While it starts again it still holds the last connection's.
          if (!next.isLoading && next.value != null && !read.isCompleted) {
            read.complete(next.value);
          }
        }, fireImmediately: true);
    final TunnelTraffic? traffic;
    try {
      traffic = await read.future.timeout(
        const Duration(seconds: 4),
        onTimeout: () => null,
      );
    } finally {
      listening.close();
    }
    if (traffic != null && ref.mounted && _open && state != null) {
      _save(state!.read(traffic, DateTime.now()));
    }
  }
}
