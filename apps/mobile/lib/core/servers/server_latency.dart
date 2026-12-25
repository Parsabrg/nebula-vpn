/// How long a server takes to answer, measured before connecting to it.
///
/// The number people actually need here is not "how far away is Amsterdam".
/// It is "does this server answer at all from my network right now", which on
/// a censored connection changes by the hour and differs between two servers
/// in the same building. A picker that lists servers without it asks the user
/// to find out by connecting to each one in turn.
///
/// Measured by opening a TCP connection to the port the client would dial and
/// timing the handshake. That is deliberately the same thing the real
/// connection does first: a port blocked by the ISP fails here in exactly the
/// way it would fail then, which is the useful signal. It is not an ICMP ping
/// -- ICMP is frequently passed while the actual port is dropped, so a ping
/// would report healthy for the one fault this exists to catch.
///
/// Nothing is sent after the handshake and nothing is read. The connection is
/// closed immediately, so this never touches the tunnel, never provisions
/// anything, and costs the user no quota.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../auth/auth_notifier.dart';
import '../auth/auth_state.dart';
import '../settings/advanced_settings_controller.dart';
import '../storage/advanced_settings_store.dart';
import 'server_repository.dart';

/// Long enough to cross a congested international link, short enough that
/// measuring a list of dead servers does not look like the app has hung.
/// A server slower than this is not one anybody would pick anyway.
const Duration kLatencyTimeout = Duration(seconds: 3);

enum LatencyStatus {
  /// Answered, and [ServerLatency.milliseconds] is set.
  reachable,

  /// Did not answer inside [kLatencyTimeout], or the connection was refused.
  /// Both are reported the same way because they mean the same thing to
  /// somebody choosing a server: this one will not work.
  unreachable,

  /// Nothing here can be measured -- every profile this server offers is UDP,
  /// or none of them publishes a port. Reported honestly rather than shown as
  /// fast, which is what a UDP connect() would produce.
  unmeasurable,
}

class ServerLatency {
  const ServerLatency.reachable(int this.milliseconds)
    : status = LatencyStatus.reachable;

  const ServerLatency.unreachable()
    : status = LatencyStatus.unreachable,
      milliseconds = null;

  const ServerLatency.unmeasurable()
    : status = LatencyStatus.unmeasurable,
      milliseconds = null;

  final LatencyStatus status;
  final int? milliseconds;

  /// Ordering key for "fastest first". Unreachable and unmeasurable servers
  /// sort to the bottom rather than being hidden: a server that is not
  /// answering right now is still one the user is entitled to and may want to
  /// try, and silently dropping it from the list would look like the account
  /// had lost access to it.
  int get sortKey => switch (status) {
    LatencyStatus.reachable => milliseconds!,
    LatencyStatus.unmeasurable => 1 << 30,
    LatencyStatus.unreachable => 1 << 31,
  };

  String label(AppText text) => switch (status) {
    LatencyStatus.reachable => text.latencyMilliseconds(milliseconds!),
    LatencyStatus.unreachable => text.latencyNoAnswer,
    LatencyStatus.unmeasurable => '--',
  };
}

/// The port to measure a server on: the first TCP profile it offers that
/// publishes one.
///
/// One number per server rather than one per profile, because the question
/// the picker is answering is which server to use. Probing every profile
/// would open several sockets to the same host to produce numbers that differ
/// by less than the noise between two runs.
int? probePortFor(AvailableServer server) {
  for (final AvailableProfile profile in server.profiles) {
    if (!profile.requiresUdp && profile.requiredPort != null) {
      return profile.requiredPort;
    }
  }
  return null;
}

/// Times a TCP handshake to [host]:[port].
Future<ServerLatency> measureEndpoint(
  String host,
  int port, {
  Duration timeout = kLatencyTimeout,
}) async {
  final Stopwatch elapsed = Stopwatch()..start();
  Socket? socket;
  try {
    socket = await Socket.connect(host, port, timeout: timeout);
    elapsed.stop();
    return ServerLatency.reachable(elapsed.elapsedMilliseconds);
  } on SocketException {
    return const ServerLatency.unreachable();
  } on TimeoutException {
    return const ServerLatency.unreachable();
  } finally {
    // destroy() rather than close(): close() waits for the peer, and there
    // is nothing to wait for -- no bytes were ever sent.
    socket?.destroy();
  }
}

Future<ServerLatency> measureServer(
  AvailableServer server, {
  Duration timeout = kLatencyTimeout,
}) async {
  if (server.publicHost.isEmpty) {
    return _measureLinks(server.profiles, timeout);
  }
  final int? port = probePortFor(server);
  if (port == null) {
    return const ServerLatency.unmeasurable();
  }
  return measureEndpoint(server.publicHost, port, timeout: timeout);
}

/// A group of the device's own links, each on a server of its own: the
/// fastest answer of the first batch that has one. "No answer" only when
/// every link was tried; with some left out (UDP, or past the last batch)
/// the group is unmeasured.
// ponytail: 24 addresses at most, so a long dead subscription takes 9 s.
Future<ServerLatency> _measureLinks(
  List<AvailableProfile> links,
  Duration timeout,
) async {
  const int batch = 8;
  const int most = 24;
  final Set<(String, int)> endpoints = <(String, int)>{
    for (final AvailableProfile link in links)
      if (!link.requiresUdp)
        if ((link.host, link.requiredPort)
            case (final String host, final int port) when host.isNotEmpty)
          (host, port),
  };
  for (
    int start = 0;
    start < endpoints.length && start < most;
    start += batch
  ) {
    final List<ServerLatency> answers = <ServerLatency>[
      for (final ServerLatency reading in await Future.wait(
        endpoints
            .skip(start)
            .take(batch)
            .map(
              ((String, int) e) =>
                  measureEndpoint(e.$1, e.$2, timeout: timeout),
            ),
      ))
        if (reading.status == LatencyStatus.reachable) reading,
    ];
    if (answers.isNotEmpty) {
      return answers.reduce(
        (ServerLatency a, ServerLatency b) => a.sortKey <= b.sortKey ? a : b,
      );
    }
  }
  final bool triedAll =
      endpoints.isNotEmpty &&
      endpoints.length <= most &&
      links.every(
        (AvailableProfile l) => !l.requiresUdp && l.requiredPort != null,
      );
  return triedAll
      ? const ServerLatency.unreachable()
      : const ServerLatency.unmeasurable();
}

/// Measures every server, a few at a time, and returns what answered.
Future<Map<String, ServerLatency>> measureAll(
  List<AvailableServer> servers, {
  Duration timeout = kLatencyTimeout,
  // Advanced settings' "Tests at once". Not every socket at once: that is
  // what a captive portal or an aggressive middlebox reads as a scan.
  int concurrency = AdvancedSettings.defaultTestConcurrency,
}) async {
  final Map<String, ServerLatency> results = <String, ServerLatency>{};
  for (int start = 0; start < servers.length; start += concurrency) {
    final List<AvailableServer> batch = servers.sublist(
      start,
      (start + concurrency).clamp(0, servers.length),
    );
    final List<ServerLatency> measured = await Future.wait(
      batch.map(
        (AvailableServer server) => measureServer(server, timeout: timeout),
      ),
    );
    for (int index = 0; index < batch.length; index++) {
      results[batch[index].code] = measured[index];
    }
  }
  return results;
}

/// What the picker reads. Empty until something asks for a measurement --
/// the list is useful without latency, and measuring on every build would
/// re-probe every server each time the screen rebuilt.
class ServerLatencyController extends Notifier<ServerLatencyState> {
  @override
  ServerLatencyState build() {
    // Listening here rather than having sign-out reach in: readings depend
    // on who is signed in, not the other way round, and a latency cache is
    // not something the auth flow should have to know exists.
    ref.listen<AuthState>(authNotifierProvider, (AuthState? _, AuthState next) {
      if (next is! AuthAuthenticated) {
        clear();
      }
    });
    return const ServerLatencyState();
  }

  Future<void> measure(List<AvailableServer> servers) async {
    if (state.isMeasuring) {
      return;
    }
    state = state.copyWith(isMeasuring: true);
    final String network = await networkFingerprint();
    final Map<String, ServerLatency> results = await measureAll(
      servers,
      concurrency: ref.read(advancedSettingsControllerProvider).testConcurrency,
    );
    state = ServerLatencyState(
      results: results,
      measuredAt: DateTime.now(),
      network: network,
    );
  }

  /// Readings given rather than measured: tests have no sockets to probe.
  @visibleForTesting
  void seed(ServerLatencyState readings) => state = readings;

  /// Keeps the figures on screen but no longer trusts them for ranking:
  /// every server Fastest picked from them failed.
  void expire() {
    state = ServerLatencyState(results: state.results);
  }

  /// Dropped at sign-out. These readings belong to one account's server
  /// list, and showing the next person numbers measured against servers they
  /// may not even have would be worse than showing none.
  ///
  /// Not dropped on disconnect: measuring is only offered when it goes
  /// direct (tunnel down, or Android's Xray tunnel, which leaves the app
  /// out), so every reading is still the right answer after a session ends.
  void clear() {
    state = const ServerLatencyState();
  }
}

class ServerLatencyState {
  const ServerLatencyState({
    this.results = const <String, ServerLatency>{},
    this.isMeasuring = false,
    this.measuredAt,
    this.network,
  });

  final Map<String, ServerLatency> results;
  final bool isMeasuring;
  final DateTime? measuredAt;

  /// [networkFingerprint] when measured.
  final String? network;

  /// Whether these figures still describe [network] now: taken on it, and
  /// within [ttl].
  bool freshFor(String network, DateTime now, Duration ttl) {
    final DateTime? at = measuredAt;
    return at != null &&
        this.network == network &&
        now.difference(at) < ttl &&
        results.isNotEmpty;
  }

  bool get hasResults => results.isNotEmpty;

  ServerLatency? forServer(String code) => results[code];

  ServerLatencyState copyWith({
    Map<String, ServerLatency>? results,
    bool? isMeasuring,
    DateTime? measuredAt,
  }) {
    return ServerLatencyState(
      results: results ?? this.results,
      isMeasuring: isMeasuring ?? this.isMeasuring,
      measuredAt: measuredAt ?? this.measuredAt,
      network: network,
    );
  }
}

final NotifierProvider<ServerLatencyController, ServerLatencyState>
serverLatencyProvider =
    NotifierProvider<ServerLatencyController, ServerLatencyState>(
      ServerLatencyController.new,
    );

/// Servers ordered fastest first, with everything unmeasured left in the
/// order the server sent them.
List<AvailableServer> sortByLatency(
  List<AvailableServer> servers,
  ServerLatencyState latency,
) {
  if (!latency.hasResults) {
    return servers;
  }
  final List<AvailableServer> ordered = List<AvailableServer>.of(servers);
  ordered.sort((AvailableServer a, AvailableServer b) {
    final int left = latency.forServer(a.code)?.sortKey ?? (1 << 30);
    final int right = latency.forServer(b.code)?.sortKey ?? (1 << 30);
    if (left != right) {
      return left.compareTo(right);
    }
    return a.displayName.compareTo(b.displayName);
  });
  return ordered;
}

/// Adapters of tunnels, containers and virtual machines: not the line this
/// device is on.
final RegExp _virtualAdapter = RegExp(
  r'tun|tap|wg|ppp|nebula|docker|veth|virbr|^br-|vmnet|vbox|virtual|'
  r'vethernet|wsl|hyper-v|loopback',
  caseSensitive: false,
);

/// The local address range of this device's own line ('192.168.1'), which
/// tells one home or office network from another; '' when there is none.
/// [wifiOnly] on a phone, which keeps mobile data up beside Wi-Fi: its
/// address changes, and the same Wi-Fi read as a new network each time.
Future<String> localRange({bool wifiOnly = false}) async {
  try {
    final List<NetworkInterface> interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    return rangeOf(<(String, String)>[
      for (final NetworkInterface i in interfaces)
        for (final InternetAddress a in i.addresses) (i.name, a.address),
    ], wifiOnly: wifiOnly);
  } catch (_) {
    return '';
  }
}

/// [localRange] from (adapter, IPv4 address) pairs.
String rangeOf(List<(String, String)> addresses, {bool wifiOnly = false}) {
  final List<String> ranges = <String>{
    for (final (String name, String address) in addresses)
      if (wifiOnly ? name.startsWith('wlan') : !_virtualAdapter.hasMatch(name))
        address.substring(0, address.lastIndexOf('.')),
  }.toList()..sort();
  return ranges.join(',');
}

/// Which network this device is on, as far as latency cares: its
/// interfaces and their addresses. Wi-Fi to mobile data, or one Wi-Fi to
/// another, changes it, and figures taken on the last network stop counting.
Future<String> networkFingerprint() async {
  try {
    final List<NetworkInterface> interfaces = await NetworkInterface.list();
    final List<String> parts = <String>[
      for (final NetworkInterface i in interfaces)
        for (final InternetAddress a in i.addresses) '${i.name}=${a.address}',
    ]..sort();
    return parts.join(',');
  } catch (_) {
    return '';
  }
}
