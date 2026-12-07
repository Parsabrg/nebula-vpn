import '../../core/free/free_mode.dart';
import '../../core/servers/server_latency.dart';
import '../../core/servers/server_repository.dart';
import '../../core/storage/protocol_history_store.dart';
import 'devices_state.dart';
import 'profile_quality.dart';

/// How long a server ranking holds: a network's paths change over minutes,
/// and a fresh probe costs a few seconds at Connect.
const Duration fastestRankingTtl = Duration(minutes: 10);

/// At most this many servers per Fastest connect, each with
/// [fastestTriesPerServer] protocols, so a network that blocks everything
/// says so in about two minutes rather than ten.
const int fastestServers = 3;
const int fastestTriesPerServer = 2;

/// Whether Fastest may pick [server]: in service, and offering a protocol
/// Automatic would try. A group of this device's own links is the person's
/// own pick and stays out.
bool fastestCandidate(AvailableServer server) =>
    !server.maintenance &&
    !isOwnLinkCode(server.code) &&
    server.profiles.any((AvailableProfile p) => !p.manualOnly);

/// The candidate servers, best first.
///
/// Each server scores its best protocol's quality (this device's own record
/// of what got through, and the last real-delay and speed test) plus the
/// TCP round trip just measured. A server that did not answer goes last;
/// one never measured sits in the middle. Stable for equal scores.
List<AvailableServer> rankServers({
  required List<AvailableServer> servers,
  required Map<String, ServerLatency> latency,
  required Map<String, ProtocolHistory> Function(String server) history,
  required Map<String, ProtocolDelay> Function(String server) delays,
  required DateTime now,
}) {
  final List<AvailableServer> candidates = servers
      .where(fastestCandidate)
      .toList();
  final Map<String, double> score = <String, double>{
    for (final AvailableServer server in candidates)
      server.code: _serverScore(
        server,
        latency[server.code],
        history(server.code),
        delays(server.code),
        now,
      ),
  };
  final List<int> order = List<int>.generate(candidates.length, (int i) => i)
    ..sort((int a, int b) {
      final int by = score[candidates[b].code]!.compareTo(
        score[candidates[a].code]!,
      );
      return by != 0 ? by : a.compareTo(b);
    });
  return <AvailableServer>[for (final int i in order) candidates[i]];
}

double _serverScore(
  AvailableServer server,
  ServerLatency? latency,
  Map<String, ProtocolHistory> history,
  Map<String, ProtocolDelay> delays,
  DateTime now,
) {
  double best = double.negativeInfinity;
  for (final AvailableProfile profile in server.profiles) {
    if (profile.manualOnly) {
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
  final double path = switch (latency?.status) {
    LatencyStatus.reachable =>
      40 * (1 - latency!.milliseconds!.clamp(0, 1500) / 1500),
    LatencyStatus.unreachable => -80,
    LatencyStatus.unmeasurable || null => 0,
  };
  return best + path;
}
