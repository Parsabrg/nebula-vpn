import 'dart:math' as math;

import '../../core/free/free_mode.dart' show isOwnLinkCode;
import '../../core/servers/server_latency.dart';
import '../../core/servers/server_repository.dart';
import '../../core/storage/protocol_history_store.dart';
import 'devices_state.dart';
import 'profile_quality.dart';

/// How long a server ranking holds: a network's paths change over minutes,
/// and a fresh probe costs a few seconds at Connect.
const Duration fastestRankingTtl = Duration(minutes: 10);

/// Once a server moved data but failed the whole check, every server gets
/// this many protocols before Fastest settles for it.
const int fastestRoundsWithFallback = 2;

/// Whether Fastest may pick [server]: in service, and offering a protocol
/// Automatic would try. The device's own links take part like any server.
bool fastestCandidate(AvailableServer server) =>
    !server.maintenance &&
    server.profiles.any(
      (AvailableProfile p) => !p.manualOnly || p.needsDownloadTest,
    );

/// Whether Automatic may pick [profile], given what [delay] measured on this
/// network.
bool automaticMayPick(AvailableProfile profile, ProtocolDelay? delay) =>
    !profile.manualOnly ||
    (profile.needsDownloadTest && (delay?.megabits ?? 0) > 0);

/// The candidate servers, best first.
///
/// Each server scores its best protocol's quality (this device's own record
/// of what got through, and the last real-delay and speed test) plus the
/// TCP round trip just measured. A server that did not answer goes last;
/// one never measured sits in the middle. After all of them, however quick,
/// come those that blocked sites did not open through. Stable for equal
/// scores.
List<AvailableServer> rankServers({
  required List<AvailableServer> servers,
  required Map<String, ServerLatency> latency,
  required Map<String, ProtocolHistory> Function(String server) history,
  required Map<String, ProtocolDelay> Function(String server) delays,
  required DateTime now,
}) {
  final List<AvailableServer> candidates = servers
      .where(
        (AvailableServer s) =>
            fastestCandidate(s) &&
            s.profiles.any(
              (AvailableProfile p) =>
                  automaticMayPick(p, delays(s.code)[p.code]),
            ),
      )
      .toList();
  final double top = topSpeed(candidates, history, delays, now);
  final Map<String, double> score = <String, double>{
    for (final AvailableServer server in candidates)
      server.code: _serverScore(
        server,
        latency[server.code],
        history(server.code),
        delays(server.code),
        now,
        top,
      ),
  };
  final Set<String> closed = <String>{
    for (final AvailableServer server in candidates)
      if (_closed(server, history, delays, now)) server.code,
  };
  final List<int> order = List<int>.generate(candidates.length, (int i) => i)
    ..sort((int a, int b) {
      final bool last = closed.contains(candidates[a].code);
      if (last != closed.contains(candidates[b].code)) {
        return last ? 1 : -1;
      }
      final int by = score[candidates[b].code]!.compareTo(
        score[candidates[a].code]!,
      );
      return by != 0 ? by : a.compareTo(b);
    });
  return <AvailableServer>[for (final int i in order) candidates[i]];
}

/// Whether blocked sites do not open through a server.
///
/// In a country that blocks sites, a server in it answers quickest and
/// opens none of them. Told by what opened through it, not by its country:
/// elsewhere the nearest server is the right one, and a relay leaves the
/// internet somewhere else than it is entered. One protocol saying so may
/// be a throttled way to a good server: that holds for an hour only, or as
/// long as the speeds do that were measured along with it. The device's own
/// links share a group, where one says little of the others.
bool _closed(
  AvailableServer server,
  Map<String, ProtocolHistory> Function(String server) history,
  Map<String, ProtocolDelay> Function(String server) delays,
  DateTime now,
) {
  final Map<String, ProtocolHistory> here = history(server.code);
  final bool measured =
      !isOwnLinkCode(server.code) &&
      delays(server.code).values
          .any((ProtocolDelay d) => (d.megabits ?? 0) > 0);
  return failedLately(here, blockedSitesEveryWayRecord, now) ||
      failedLately(
        here,
        blockedSitesRecord,
        now,
        within: Duration(hours: measured ? 6 : 1),
      );
}

double _serverScore(
  AvailableServer server,
  ServerLatency? latency,
  Map<String, ProtocolHistory> history,
  Map<String, ProtocolDelay> delays,
  DateTime now,
  double top,
) {
  final double path = switch (latency?.status) {
    LatencyStatus.reachable =>
      40 * (1 - latency!.milliseconds!.clamp(0, 1500) / 1500),
    LatencyStatus.unreachable => -80,
    LatencyStatus.unmeasurable || null => 0,
  };
  // Speed measured here decides, ahead of any server not measured. The ping
  // and how often a server was used count for nothing then.
  final AvailableProfile? quickest = quickestOf(
    server,
    history,
    delays,
    now,
    top,
  );
  if (quickest != null) {
    return 1000 + 300 * settledSpeed(delays[quickest.code], top) / top;
  }
  double best = double.negativeInfinity;
  for (final AvailableProfile profile in server.profiles) {
    if (!automaticMayPick(profile, delays[profile.code])) {
      continue;
    }
    final double q = qualityScore(
      history[profile.code],
      delays[profile.code],
      now,
    );
    if (q > best) {
      best = q;
    }
  }
  return best + path;
}

/// The speed measured quickest on any of [servers] that blocked sites open
/// through, or on any at all when none of those was measured; 0 for none.
double topSpeed(
  List<AvailableServer> servers,
  Map<String, ProtocolHistory> Function(String server) history,
  Map<String, ProtocolDelay> Function(String server) delays,
  DateTime now,
) {
  double of(Iterable<AvailableServer> some) => <double>[
    for (final AvailableServer s in some)
      for (final AvailableProfile p in _measured(
        s,
        history(s.code),
        delays(s.code),
        now,
      ))
        delays(s.code)[p.code]!.megabits!,
  ].fold(0, math.max);
  final double open = of(
    servers.where((AvailableServer s) => !_closed(s, history, delays, now)),
  );
  return open > 0 ? open : of(servers);
}

/// What Fastest picks on [server] by the speeds measured, or null when none
/// was measured or the measured ones fail now.
AvailableProfile? quickestOf(
  AvailableServer server,
  Map<String, ProtocolHistory> history,
  Map<String, ProtocolDelay> delays,
  DateTime now,
  double top,
) => _measured(server, history, delays, now).fold<AvailableProfile?>(
  null,
  (AvailableProfile? most, AvailableProfile p) =>
      most == null ||
          settledSpeed(delays[p.code], top) >
              settledSpeed(delays[most.code], top)
      ? p
      : most,
);

Iterable<AvailableProfile> _measured(
  AvailableServer server,
  Map<String, ProtocolHistory> history,
  Map<String, ProtocolDelay> delays,
  DateTime now,
) => server.profiles.where(
  (AvailableProfile p) =>
      (delays[p.code]?.megabits ?? 0) > 0 &&
      automaticMayPick(p, delays[p.code]) &&
      !failingNow(history[p.code], delays[p.code], now),
);
