import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// What happened the times this device used one protocol on one server, on
/// one network (the caller puts the network into the server's name).
///
/// Kept on the device only: nothing here is sent anywhere. Counts and times,
/// no addresses or credentials, so plain preferences are enough.
class ProtocolHistory {
  const ProtocolHistory({
    this.successes = 0,
    this.failures = 0,
    this.drops = 0,
    this.lastSuccessAt,
    this.lastFailureAt,
    this.lastDropAt,
  });

  factory ProtocolHistory.fromJson(Map<String, dynamic> json) {
    DateTime? at(String key) => json[key] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(json[key] as int, isUtc: true);
    return ProtocolHistory(
      successes: json['s'] as int? ?? 0,
      failures: json['f'] as int? ?? 0,
      drops: json['d'] as int? ?? 0,
      lastSuccessAt: at('sa'),
      lastFailureAt: at('fa'),
      lastDropAt: at('da'),
    );
  }

  /// Connects that ended with traffic going through.
  final int successes;

  /// Connects that did not, for a reason about the protocol.
  final int failures;

  /// Tunnels the health check found carrying nothing and took down.
  final int drops;
  final DateTime? lastSuccessAt;
  final DateTime? lastFailureAt;
  final DateTime? lastDropAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
    's': successes,
    'f': failures,
    'd': drops,
    if (lastSuccessAt != null) 'sa': lastSuccessAt!.millisecondsSinceEpoch,
    if (lastFailureAt != null) 'fa': lastFailureAt!.millisecondsSinceEpoch,
    if (lastDropAt != null) 'da': lastDropAt!.millisecondsSinceEpoch,
  };
}

enum ProtocolOutcome { success, failure, drop }

abstract interface class ProtocolHistoryStore {
  Map<String, ProtocolHistory> forServer(String serverCode);
  Future<void> record(
    String serverCode,
    String profileCode,
    ProtocolOutcome outcome, {
    DateTime? at,
  });

  /// Lifts the hold-back from recent failures and drops on every server,
  /// keeping the counts: the dial changed, so they no longer say whether a
  /// protocol works now.
  Future<void> forgetRecentFailures();

  /// The last protocol test kept under [key] (a server on a network).
  ProtocolTest? test(String key);

  /// Keeps [test] under [key], in place of the one before; null drops it.
  Future<void> saveTest(String key, ProtocolTest? test);
}

/// What a test of a server's protocols found, by profile code. No
/// milliseconds: it did not answer.
typedef ProtocolTest = ({
  DateTime at,
  Map<String, ({int? milliseconds, double? megabits})> results,
});

ProtocolTest _answeredOnly(ProtocolTest test) => (
  at: test.at,
  results: <String, ({int? milliseconds, double? megabits})>{
    for (final MapEntry<String, ({int? milliseconds, double? megabits})> e
        in test.results.entries)
      if (e.value.milliseconds != null && (e.value.megabits ?? 1) > 0)
        e.key: e.value,
  },
);

ProtocolHistory _forgiven(ProtocolHistory h) => ProtocolHistory(
  successes: h.successes,
  failures: h.failures,
  drops: h.drops,
  lastSuccessAt: h.lastSuccessAt,
);

/// Counts are halved past this, so a protocol that failed a hundred times
/// last month is not buried forever once the network changes.
const int _countCeiling = 20;

const int _recordsKept = 100;

/// Kept in a server's record beside its protocols: whether a site that is
/// blocked in many countries opened through it.
const String blockedSitesRecord = '#sites';

/// The same, where it does not depend on the way to the server.
const String blockedSitesEveryWayRecord = '#sites-every-way';

/// The same, through one protocol.
String blockedSitesThrough(String profileCode) => '#sites:$profileCode';

/// Whether [record] in [history] was a failure last, less than [within]
/// before [now]: long enough not to find it out again at every connect,
/// short enough to notice a server whose line was changed.
bool failedLately(
  Map<String, ProtocolHistory> history,
  String record,
  DateTime now, {
  Duration within = const Duration(days: 7),
}) {
  final DateTime? failed = history[record]?.lastFailureAt;
  final DateTime? worked = history[record]?.lastSuccessAt;
  return failed != null &&
      (worked == null || failed.isAfter(worked)) &&
      now.difference(failed) < within;
}

ProtocolHistory _apply(
  ProtocolHistory history,
  ProtocolOutcome outcome,
  DateTime at,
) {
  int capped(int count) => count > _countCeiling ? count ~/ 2 : count;
  return switch (outcome) {
    ProtocolOutcome.success => ProtocolHistory(
      successes: capped(history.successes + 1),
      failures: history.failures,
      drops: history.drops,
      lastSuccessAt: at,
      lastFailureAt: history.lastFailureAt,
      lastDropAt: history.lastDropAt,
    ),
    ProtocolOutcome.failure => ProtocolHistory(
      successes: history.successes,
      failures: capped(history.failures + 1),
      drops: history.drops,
      lastSuccessAt: history.lastSuccessAt,
      lastFailureAt: at,
      lastDropAt: history.lastDropAt,
    ),
    ProtocolOutcome.drop => ProtocolHistory(
      successes: history.successes,
      failures: history.failures,
      drops: capped(history.drops + 1),
      lastSuccessAt: history.lastSuccessAt,
      lastFailureAt: history.lastFailureAt,
      lastDropAt: at,
    ),
  };
}

class SharedPreferencesProtocolHistoryStore implements ProtocolHistoryStore {
  SharedPreferencesProtocolHistoryStore(this._preferences);

  static const String _key = 'nebula.protocol_history';
  static const String _testsKey = 'nebula.protocol_tests';

  final SharedPreferences _preferences;

  Map<String, dynamic> _all([String key = _key]) {
    try {
      final String? raw = _preferences.getString(key);
      return raw == null
          ? <String, dynamic>{}
          : jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      // Unreadable history is no history: it only orders the tries.
      return <String, dynamic>{};
    }
  }

  @override
  Map<String, ProtocolHistory> forServer(String serverCode) {
    final Map<String, dynamic> server =
        (_all()[serverCode] as Map<String, dynamic>?) ?? <String, dynamic>{};
    return server.map(
      (String profile, dynamic json) => MapEntry<String, ProtocolHistory>(
        profile,
        ProtocolHistory.fromJson(json as Map<String, dynamic>),
      ),
    );
  }

  @override
  Future<void> record(
    String serverCode,
    String profileCode,
    ProtocolOutcome outcome, {
    DateTime? at,
  }) async {
    final Map<String, dynamic> all = _all();
    // Taken out and put back last, so the one unused longest is first.
    final Map<String, dynamic> server =
        (all.remove(serverCode) as Map<String, dynamic>?) ??
        <String, dynamic>{};
    final ProtocolHistory current = server[profileCode] == null
        ? const ProtocolHistory()
        : ProtocolHistory.fromJson(server[profileCode] as Map<String, dynamic>);
    server[profileCode] = _apply(
      current,
      outcome,
      at ?? DateTime.now().toUtc(),
    ).toJson();
    all[serverCode] = server;
    // One record for each server on each network: a traveller meets many.
    while (all.length > _recordsKept) {
      all.remove(all.keys.first);
    }
    await _preferences.setString(_key, jsonEncode(all));
  }

  @override
  Future<void> forgetRecentFailures() async {
    final Map<String, dynamic> all = _all();
    for (final MapEntry<String, dynamic> server in all.entries) {
      final Map<String, dynamic> profiles =
          server.value as Map<String, dynamic>;
      for (final String profile in profiles.keys.toList()) {
        profiles[profile] = _forgiven(
          ProtocolHistory.fromJson(profiles[profile] as Map<String, dynamic>),
        ).toJson();
      }
    }
    await _preferences.setString(_key, jsonEncode(all));
    for (final String key in _all(_testsKey).keys) {
      if (test(key) case final ProtocolTest kept) {
        await saveTest(key, _answeredOnly(kept));
      }
    }
  }

  @override
  ProtocolTest? test(String key) {
    try {
      final Map<String, dynamic>? json =
          _all(_testsKey)[key] as Map<String, dynamic>?;
      return json == null
          ? null
          : (
              at: DateTime.fromMillisecondsSinceEpoch(
                json['at'] as int,
                isUtc: true,
              ),
              results: (json['r'] as Map<String, dynamic>).map(
                (String code, dynamic r) => MapEntry(code, (
                  milliseconds: (r as List<dynamic>)[0] as int?,
                  megabits: (r[1] as num?)?.toDouble(),
                )),
              ),
            );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> saveTest(String key, ProtocolTest? test) async {
    final Map<String, dynamic> all = _all(_testsKey)..remove(key);
    if (test != null) {
      all[key] = <String, dynamic>{
        'at': test.at.millisecondsSinceEpoch,
        'r': test.results.map(
          (String code, ({int? milliseconds, double? megabits}) r) =>
              MapEntry<String, List<num?>>(code, <num?>[
                r.milliseconds,
                r.megabits,
              ]),
        ),
      };
    }
    while (all.length > _recordsKept) {
      all.remove(all.keys.first);
    }
    await _preferences.setString(_testsKey, jsonEncode(all));
  }
}

/// In-memory, for tests.
class InMemoryProtocolHistoryStore implements ProtocolHistoryStore {
  final Map<String, Map<String, ProtocolHistory>> _histories =
      <String, Map<String, ProtocolHistory>>{};

  @override
  Map<String, ProtocolHistory> forServer(String serverCode) =>
      Map<String, ProtocolHistory>.of(
        _histories[serverCode] ?? <String, ProtocolHistory>{},
      );

  @override
  Future<void> record(
    String serverCode,
    String profileCode,
    ProtocolOutcome outcome, {
    DateTime? at,
  }) async {
    final Map<String, ProtocolHistory> server = _histories.putIfAbsent(
      serverCode,
      () => <String, ProtocolHistory>{},
    );
    server[profileCode] = _apply(
      server[profileCode] ?? const ProtocolHistory(),
      outcome,
      at ?? DateTime.now().toUtc(),
    );
  }

  @override
  Future<void> forgetRecentFailures() async {
    for (final Map<String, ProtocolHistory> server in _histories.values) {
      server.updateAll((_, ProtocolHistory h) => _forgiven(h));
    }
    _tests.updateAll((_, ProtocolTest t) => _answeredOnly(t));
  }

  final Map<String, ProtocolTest> _tests = <String, ProtocolTest>{};

  @override
  ProtocolTest? test(String key) => _tests[key];

  @override
  Future<void> saveTest(String key, ProtocolTest? test) async {
    if (test == null) {
      _tests.remove(key);
    } else {
      _tests[key] = test;
    }
  }
}
