import 'dart:convert';

import '../tunnel/tunnel_traffic.dart';

/// Why a connection in the history ended.
enum HistoryEnd {
  /// The person disconnected.
  you,

  /// Ended to connect again: another server or protocol, or a setting.
  changed,

  /// It stopped working and the app ended it, or its engine died.
  lost,

  /// Taken down from outside the app: another VPN, or the system's settings.
  outside,
}

/// One connection, as the history keeps it. Names only: no address, no
/// network's name and nothing that was opened through it.
class HistorySession {
  const HistorySession({
    required this.start,
    required this.seen,
    required this.server,
    required this.protocol,
    this.end,
    this.rxBytes = 0,
    this.txBytes = 0,
    this.stalls = 0,
    this.readRx = 0,
    this.readTx = 0,
  });

  final DateTime start;

  /// When it was last known to be up; its end, once [end] is set.
  final DateTime seen;
  final String server;
  final String protocol;

  /// Null while it is up, and for one whose end nobody saw (the computer was
  /// switched off, the app was ended).
  final HistoryEnd? end;
  final int rxBytes;
  final int txBytes;

  /// How often it stopped answering and came back or was given up.
  final int stalls;

  /// The engine's figures at the last reading. Lower ones since mean that it
  /// started counting again.
  final int readRx;
  final int readTx;

  HistorySession copyWith({
    DateTime? seen,
    HistoryEnd? end,
    int? rxBytes,
    int? txBytes,
    int? stalls,
    int? readRx,
    int? readTx,
  }) => HistorySession(
    start: start,
    seen: seen ?? this.seen,
    server: server,
    protocol: protocol,
    end: end ?? this.end,
    rxBytes: rxBytes ?? this.rxBytes,
    txBytes: txBytes ?? this.txBytes,
    stalls: stalls ?? this.stalls,
    readRx: readRx ?? this.readRx,
    readTx: readTx ?? this.readTx,
  );

  List<Object?> toJson() => <Object?>[
    start.millisecondsSinceEpoch,
    seen.millisecondsSinceEpoch,
    server,
    protocol,
    end?.name,
    rxBytes,
    txBytes,
    stalls,
    readRx,
    readTx,
  ];

  static HistorySession fromJson(List<dynamic> j) => HistorySession(
    start: DateTime.fromMillisecondsSinceEpoch(j[0] as int),
    seen: DateTime.fromMillisecondsSinceEpoch(j[1] as int),
    server: j[2] as String,
    protocol: j[3] as String,
    end: j[4] == null ? null : HistoryEnd.values.byName(j[4] as String),
    rxBytes: j[5] as int,
    txBytes: j[6] as int,
    stalls: j[7] as int,
    readRx: j[8] as int,
    readTx: j[9] as int,
  );
}

/// The connections and the data of each day, newest first.
class ConnectionHistory {
  const ConnectionHistory({
    this.sessions = const <HistorySession>[],
    this.days = const <String, ({int rx, int tx})>{},
  });

  static const int sessionsKept = 100;
  static const int daysKept = 90;

  final List<HistorySession> sessions;

  /// By local date, `2026-12-29`.
  final Map<String, ({int rx, int tx})> days;

  /// A connection that came up at [start]. The one at the top goes on if it
  /// is that one: the app was closed over it and opened again.
  ConnectionHistory opened({
    required DateTime start,
    required DateTime now,
    required String server,
    required String protocol,
  }) {
    final HistorySession? top = sessions.firstOrNull;
    if (top != null &&
        top.end == null &&
        top.start.difference(start).inSeconds.abs() < 2) {
      return this;
    }
    return ConnectionHistory(
      sessions: <HistorySession>[
        HistorySession(
          start: start,
          seen: now,
          server: server,
          protocol: protocol,
        ),
        ...sessions,
      ].take(sessionsKept).toList(),
      days: days,
    );
  }

  ConnectionHistory _withTop(
    HistorySession top, {
    String? day,
    int? rx,
    int? tx,
  }) {
    final Map<String, ({int rx, int tx})> next = <String, ({int rx, int tx})>{
      ...days,
    };
    if (day != null && (rx! > 0 || tx! > 0)) {
      final ({int rx, int tx}) had = next[day] ?? (rx: 0, tx: 0);
      next[day] = (rx: had.rx + rx, tx: had.tx + tx!);
      final List<String> oldest = next.keys.toList()..sort();
      for (final String d in oldest.take(
        oldest.length - daysKept < 0 ? 0 : oldest.length - daysKept,
      )) {
        next.remove(d);
      }
    }
    return ConnectionHistory(
      sessions: <HistorySession>[top, ...sessions.skip(1)],
      days: next,
    );
  }

  /// The connection's figures as read at [now]. What was added since the
  /// last reading counts for the day it is read on.
  ConnectionHistory read(TunnelTraffic traffic, DateTime now) {
    final HistorySession top = sessions.first;
    int added(int reading, int last) =>
        reading < last ? reading : reading - last;
    final int rx = added(traffic.rxBytes, top.readRx);
    final int tx = added(traffic.txBytes, top.readTx);
    return _withTop(
      top.copyWith(
        seen: now,
        rxBytes: top.rxBytes + rx,
        txBytes: top.txBytes + tx,
        readRx: traffic.rxBytes,
        readTx: traffic.txBytes,
      ),
      day: dayOf(now),
      rx: rx,
      tx: tx,
    );
  }

  ConnectionHistory stalled() =>
      _withTop(sessions.first.copyWith(stalls: sessions.first.stalls + 1));

  ConnectionHistory closed(HistoryEnd end, DateTime now) =>
      _withTop(sessions.first.copyWith(end: end, seen: now));

  static String dayOf(DateTime at) {
    final DateTime d = at.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}';
  }

  String encode() => jsonEncode(<String, Object?>{
    's': <Object?>[for (final HistorySession s in sessions) s.toJson()],
    'd': <String, Object?>{
      for (final MapEntry<String, ({int rx, int tx})> d in days.entries)
        d.key: <int>[d.value.rx, d.value.tx],
    },
  });

  static ConnectionHistory decode(String? text) {
    if (text == null) {
      return const ConnectionHistory();
    }
    try {
      final Map<String, dynamic> json =
          jsonDecode(text) as Map<String, dynamic>;
      return ConnectionHistory(
        sessions: <HistorySession>[
          for (final dynamic s in json['s'] as List<dynamic>)
            HistorySession.fromJson(s as List<dynamic>),
        ],
        days: (json['d'] as Map<String, dynamic>).map(
          (String day, dynamic v) => MapEntry<String, ({int rx, int tx})>(day, (
            rx: (v as List<dynamic>)[0] as int,
            tx: v[1] as int,
          )),
        ),
      );
    } catch (_) {
      // Unreadable is none: nothing depends on it.
      return const ConnectionHistory();
    }
  }
}
