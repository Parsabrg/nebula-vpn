import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/server_latency.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/protocol_history_store.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/features/devices/fastest.dart';

const AvailableProfile _xhttp = AvailableProfile(
  code: 'vless-xhttp',
  displayName: 'XHTTP',
  protocolId: '1',
  protocolCode: 'vless',
  adBlock: false,
);
const AvailableProfile _ss = AvailableProfile(
  code: 'ss',
  displayName: 'SS',
  protocolId: '2',
  protocolCode: 'shadowsocks',
  adBlock: false,
);

AvailableServer _server(
  String code, {
  bool maintenance = false,
  List<AvailableProfile> profiles = const <AvailableProfile>[_xhttp],
}) => AvailableServer(
  code: code,
  displayName: code,
  publicHost: 'example.invalid',
  profiles: profiles,
  maintenance: maintenance,
);

List<String> _rank(
  List<AvailableServer> servers, {
  Map<String, ServerLatency> latency = const <String, ServerLatency>{},
  Map<String, Map<String, ProtocolHistory>> history =
      const <String, Map<String, ProtocolHistory>>{},
  Map<String, Map<String, ProtocolDelay>> delays =
      const <String, Map<String, ProtocolDelay>>{},
}) => rankServers(
  servers: servers,
  latency: latency,
  history: (String s) => history[s] ?? const <String, ProtocolHistory>{},
  delays: (String s) => delays[s] ?? const <String, ProtocolDelay>{},
  now: DateTime.utc(2026, 12, 7, 12),
).map((AvailableServer s) => s.code).toList();

void main() {
  test('a link that encrypts nothing is never picked, however quick', () {
    const AvailableProfile plain = AvailableProfile(
      code: 'free-plain',
      displayName: 'Plain',
      protocolId: 'free-plain',
      protocolCode: 'vless',
      adBlock: false,
      unencrypted: true,
    );
    expect(
      automaticMayPick(plain, const ProtocolDelay.measured(10, megabits: 90)),
      isFalse,
    );
    expect(
      fastestCandidate(
        const AvailableServer(
          code: 'free-imported',
          displayName: 'Added',
          publicHost: '',
          profiles: <AvailableProfile>[plain],
        ),
      ),
      isFalse,
    );
  });

  test('leaves out maintenance and manual-only servers', () {
    expect(
      _rank(<AvailableServer>[
        _server('de'),
        _server('nl', maintenance: true),
        _server('free-abc'),
        _server('ss-only', profiles: const <AvailableProfile>[_ss]),
      ]),
      <String>['de', 'free-abc'],
    );
  });

  test('a server that blocked sites do not open through goes last', () {
    final DateTime now = DateTime.utc(2026, 12, 7, 12);
    List<String> rank(ProtocolHistory near) => _rank(
      <AvailableServer>[_server('near'), _server('far'), _server('silent')],
      latency: const <String, ServerLatency>{
        'near': ServerLatency.reachable(10),
        'far': ServerLatency.reachable(300),
        'silent': ServerLatency.unreachable(),
      },
      history: <String, Map<String, ProtocolHistory>>{
        'near': <String, ProtocolHistory>{blockedSitesRecord: near},
      },
    );
    final DateTime lately = now.subtract(const Duration(minutes: 30));
    expect(rank(ProtocolHistory(failures: 1, lastFailureAt: lately)), <String>[
      'far',
      'silent',
      'near',
    ]);
    // Opened since, or one protocol said so over an hour ago, which may have
    // been a throttled way to a good server: the quickest again.
    expect(
      rank(
        ProtocolHistory(failures: 1, lastFailureAt: lately, lastSuccessAt: now),
      ).first,
      'near',
    );
    expect(
      rank(
        ProtocolHistory(
          failures: 1,
          lastFailureAt: now.subtract(const Duration(hours: 2)),
        ),
      ).first,
      'near',
    );
  });

  test('one that goes last does not decide what is a near tie', () {
    final DateTime now = DateTime.utc(2026, 12, 7, 12);
    List<String> rank(Duration ago) => _rank(
      <AvailableServer>[_server('shut'), _server('slower'), _server('quicker')],
      history: <String, Map<String, ProtocolHistory>>{
        'shut': <String, ProtocolHistory>{
          blockedSitesRecord: ProtocolHistory(
            failures: 1,
            lastFailureAt: now.subtract(ago),
          ),
        },
      },
      delays: <String, Map<String, ProtocolDelay>>{
        'shut': <String, ProtocolDelay>{
          _xhttp.code: const ProtocolDelay.measured(200, megabits: 20),
        },
        'slower': <String, ProtocolDelay>{
          _xhttp.code: const ProtocolDelay.measured(400, megabits: 5.6),
        },
        'quicker': <String, ProtocolDelay>{
          _xhttp.code: const ProtocolDelay.measured(300, megabits: 5.3),
        },
      },
    );
    expect(rank(Duration.zero), <String>['quicker', 'slower', 'shut']);
    // For as long as the speeds measured with it hold.
    expect(rank(const Duration(hours: 5)).last, 'shut');
  });

  test('found out whichever way it is reached, it stays last for a week', () {
    List<String> rank(int days) => _rank(
      <AvailableServer>[_server('near'), _server('far')],
      latency: const <String, ServerLatency>{
        'near': ServerLatency.reachable(10),
        'far': ServerLatency.reachable(300),
      },
      history: <String, Map<String, ProtocolHistory>>{
        'near': <String, ProtocolHistory>{
          blockedSitesEveryWayRecord: ProtocolHistory(
            failures: 1,
            lastFailureAt: DateTime.utc(
              2026,
              12,
              7,
              11,
            ).subtract(Duration(days: days)),
          ),
        },
      },
    );
    expect(rank(6), <String>['far', 'near']);
    expect(rank(7), <String>['near', 'far']);
  });

  test('faster round trip first; no answer last; unmeasured between', () {
    expect(
      _rank(
        <AvailableServer>[
          _server('a'),
          _server('b'),
          _server('c'),
          _server('d'),
        ],
        latency: const <String, ServerLatency>{
          'a': ServerLatency.unreachable(),
          'b': ServerLatency.reachable(600),
          'd': ServerLatency.reachable(80),
        },
      ),
      <String>['d', 'b', 'c', 'a'],
    );
  });

  test('a recent failure outweighs a slightly quicker path', () {
    final DateTime failed = DateTime.utc(2026, 12, 7, 11, 50);
    expect(
      _rank(
        <AvailableServer>[_server('quick'), _server('works')],
        latency: const <String, ServerLatency>{
          'quick': ServerLatency.reachable(60),
          'works': ServerLatency.reachable(150),
        },
        history: <String, Map<String, ProtocolHistory>>{
          'quick': <String, ProtocolHistory>{
            'vless-xhttp': ProtocolHistory(failures: 2, lastFailureAt: failed),
          },
        },
      ),
      <String>['works', 'quick'],
    );
  });

  test('a measured download that moved nothing counts against a server', () {
    expect(
      _rank(
        <AvailableServer>[_server('dead'), _server('fine')],
        delays: const <String, Map<String, ProtocolDelay>>{
          'dead': <String, ProtocolDelay>{
            'vless-xhttp': ProtocolDelay.measured(90, megabits: 0),
          },
          'fine': <String, ProtocolDelay>{
            'vless-xhttp': ProtocolDelay.measured(300, megabits: 12),
          },
        },
      ),
      <String>['fine', 'dead'],
    );
  });

  test('measured speed decides, over the ping and over habit', () {
    final DateTime now = DateTime.utc(2026, 12, 7, 12);
    List<String> rank({DateTime? quickFailedAt}) => _rank(
      <AvailableServer>[_server('near'), _server('habit'), _server('quick')],
      latency: const <String, ServerLatency>{
        'near': ServerLatency.reachable(10),
        'habit': ServerLatency.reachable(100),
        'quick': ServerLatency.reachable(400),
      },
      history: <String, Map<String, ProtocolHistory>>{
        'habit': <String, ProtocolHistory>{
          'vless-xhttp': ProtocolHistory(
            successes: 50,
            lastSuccessAt: now.subtract(const Duration(hours: 1)),
          ),
        },
        'quick': <String, ProtocolHistory>{
          'vless-xhttp': ProtocolHistory(
            failures: 1,
            lastFailureAt: quickFailedAt,
          ),
        },
      },
      delays: const <String, Map<String, ProtocolDelay>>{
        'habit': <String, ProtocolDelay>{
          'vless-xhttp': ProtocolDelay.measured(100, megabits: 10),
        },
        'quick': <String, ProtocolDelay>{
          'vless-xhttp': ProtocolDelay.measured(400, megabits: 14),
        },
      },
    );

    expect(rank(), <String>['quick', 'habit', 'near']);
    // Failing now: the speed it had is no guide.
    expect(
      rank(quickFailedAt: now.subtract(const Duration(minutes: 5))).first,
      'habit',
    );
  });

  test('latency figures are fresh only on the same network and in time', () {
    final DateTime at = DateTime(2026, 12, 7, 12);
    final ServerLatencyState state = ServerLatencyState(
      results: const <String, ServerLatency>{'a': ServerLatency.reachable(5)},
      measuredAt: at,
      network: 'wlan0=10.0.0.2',
    );
    expect(
      state.freshFor(
        'wlan0=10.0.0.2',
        at.add(const Duration(minutes: 5)),
        fastestRankingTtl,
      ),
      isTrue,
    );
    expect(state.freshFor('rmnet0=10.1.2.3', at, fastestRankingTtl), isFalse);
    expect(
      state.freshFor(
        'wlan0=10.0.0.2',
        at.add(const Duration(minutes: 11)),
        fastestRankingTtl,
      ),
      isFalse,
    );
  });
}
