import 'dart:math' as math;

import '../../core/servers/server_repository.dart';
import '../../core/storage/protocol_history_store.dart';
import 'devices_state.dart';

/// How long a protocol that just failed or dropped is held back. Long enough
/// that Automatic stops retrying what this network is blocking right now,
/// short enough that a block lifted in the afternoon is found again.
const Duration qualityCooldown = Duration(minutes: 30);

/// A protocol's quality on one server, from this device's own record.
///
/// Higher is better; only the order matters. What it weighs:
/// - how often a connect got traffic through, smoothed so one result does not
///   decide everything (a new protocol starts in the middle);
/// - a recent failure or drop, which holds the protocol back for
///   [qualityCooldown];
/// - a recent success, which is the best evidence it works on this network;
/// - the last protocol test: a delay measured is good, the faster the
///   better, and no answer is bad.
double qualityScore(
  ProtocolHistory? history,
  ProtocolDelay? delay,
  DateTime now,
) {
  final ProtocolHistory h = history ?? const ProtocolHistory();
  bool within(DateTime? at, Duration window) =>
      at != null && now.difference(at) < window;

  double score =
      100 * (h.successes + 1) / (h.successes + h.failures + h.drops + 2);
  if (within(h.lastFailureAt, qualityCooldown)) {
    score -= 60;
  }
  if (within(h.lastDropAt, qualityCooldown)) {
    score -= 40;
  }
  if (within(h.lastSuccessAt, const Duration(days: 1))) {
    score += 20;
  }
  if (delay != null) {
    final int? ms = delay.milliseconds;
    final double? megabits = delay.megabits;
    if (megabits != null && megabits <= 0) {
      // Answered the delay test, moved no data: as good as failed.
      score -= 30;
    } else if (delay.outcome == DelayOutcome.measured && ms != null) {
      score += 20 * (1 - (ms.clamp(0, 2000) / 2000));
    } else if (delay.outcome == DelayOutcome.failed) {
      score -= 30;
    }
  }
  return score;
}

/// The speed [delay] measured, to choose by: within a tenth of [top], the
/// quickest anywhere, speeds count as equal and the quicker answer leads. Two
/// downloads of one line differ by that much.
double settledSpeed(ProtocolDelay? delay, double top) {
  final double megabits = delay?.megabits ?? 0;
  if (megabits <= 0 || megabits < top * 0.9) {
    return megabits;
  }
  return top *
      (1 + 0.01 * (1 - (delay!.milliseconds ?? 5000).clamp(0, 5000) / 5000));
}

/// [profiles] best first. Speeds are judged against [top], the quickest of
/// all servers where several are compared, else of these. Stable: equal scores keep the order they came in,
/// which is the existing delay-and-transport order.
List<AvailableProfile> rankByQuality(
  List<AvailableProfile> profiles,
  Map<String, ProtocolHistory> histories,
  Map<String, ProtocolDelay> delays,
  DateTime now, {
  double? top,
}) {
  // After a speed test, measured speed outweighs the XHTTP bonus and a long
  // history: they kept Automatic on XHTTP when Hysteria2 had just tested
  // several times faster. Up to 150 for the fastest; a protocol the test
  // does not time (WireGuard is only pinged) is counted as half the fastest.
  // A protocol failing now gets nothing for speed.
  final double fastest = profiles.fold<double>(
    0,
    (double top, AvailableProfile p) =>
        (delays[p.code]?.megabits ?? 0) > top ? delays[p.code]!.megabits! : top,
  );
  double settled(AvailableProfile p) =>
      failingNow(histories[p.code], delays[p.code], now)
      ? 0
      : settledSpeed(delays[p.code], top ?? fastest);
  final double leading = profiles.map(settled).fold(0, math.max);
  double speedBonus(AvailableProfile p) {
    if (failingNow(histories[p.code], delays[p.code], now)) {
      return 0;
    }
    final double? megabits = delays[p.code]?.megabits;
    // The quickest measured one leads, whatever was used most before.
    if (leading > 0 && settled(p) == leading) {
      return 1000;
    }
    return 150 * (megabits == null ? 0.5 : megabits / fastest);
  }

  // No speeds (Android's test times only the delay): the round trip
  // instead, up to 150 for the quickest, so a measured fast protocol still
  // leads one that merely worked before. A protocol not measured gets
  // half, one failing nothing.
  final int quickest = profiles.fold<int>(1 << 30, (
    int best,
    AvailableProfile p,
  ) {
    final ProtocolDelay? d = delays[p.code];
    final int? ms = d?.outcome == DelayOutcome.measured
        ? d!.milliseconds
        : null;
    return ms != null && ms > 0 && ms < best ? ms : best;
  });
  double latencyBonus(AvailableProfile p) {
    if (failingNow(histories[p.code], delays[p.code], now)) {
      return 0;
    }
    final ProtocolDelay? d = delays[p.code];
    final int? ms = d?.outcome == DelayOutcome.measured
        ? d!.milliseconds
        : null;
    return 150 * (ms == null || ms <= 0 ? 0.5 : quickest / ms);
  }

  final Map<String, double> scores = <String, double>{
    for (final AvailableProfile profile in profiles)
      profile.code:
          qualityScore(
            _forRanking(histories[profile.code], delays[profile.code]),
            delays[profile.code],
            now,
          ) +
          (fastest > 0
              ? speedBonus(profile)
              : quickest < 1 << 30
              ? latencyBonus(profile)
              // Before a speed test, XHTTP first among protocols that work:
              // through Cloudflare it set up a connection in about 0.6 s
              // where WebSocket took 1.1 s, and downloaded 4.4 MB/s against
              // 3.0. Only while nothing says it is failing here: with the
              // bonus kept after a drop or a failed test, a stalled
              // Cloudflare route outranked a direct protocol that had just
              // passed the test, and Automatic kept picking it.
              : profile.code.contains('xhttp') &&
                    !failingNow(
                      histories[profile.code],
                      delays[profile.code],
                      now,
                    )
              ? 70
              : 0),
  };
  final List<int> order = List<int>.generate(profiles.length, (int i) => i)
    ..sort((int a, int b) {
      final int byScore = scores[profiles[b].code]!.compareTo(
        scores[profiles[a].code]!,
      );
      return byScore != 0 ? byScore : a.compareTo(b);
    });
  return <AvailableProfile>[for (final int i in order) profiles[i]];
}

/// With a test result, the result ranks: past connects only count against a
/// protocol (failures, drops). Counted for it as well, the most-used one --
/// XHTTP -- outranked a faster one the test had just measured.
ProtocolHistory? _forRanking(ProtocolHistory? history, ProtocolDelay? delay) {
  if (history == null ||
      delay == null ||
      delay.outcome == DelayOutcome.testing) {
    return history;
  }
  return ProtocolHistory(
    failures: history.failures,
    drops: history.drops,
    lastFailureAt: history.lastFailureAt,
    lastDropAt: history.lastDropAt,
  );
}

bool failingNow(ProtocolHistory? h, ProtocolDelay? delay, DateTime now) {
  bool within(DateTime? at) =>
      at != null && now.difference(at) < qualityCooldown;
  return delay?.outcome == DelayOutcome.failed ||
      (delay?.megabits != null && delay!.megabits! <= 0) ||
      within(h?.lastFailureAt) ||
      within(h?.lastDropAt);
}
