import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../routing/rule_services.dart';
import '../warp/warp_settings.dart';

/// The core-level knobs other clients expose, as one value.
///
/// Every default here reproduces exactly what the app did before any of these
/// existed. That is the rule this file is built around: adding a setting must
/// not change the behaviour of an installation whose owner never opens the
/// screen. A working tunnel that quietly starts behaving differently after an
/// update is worse than a missing feature, and on these networks the person
/// has no way to tell which change broke it.
///
/// Each one is also a real lever on the generated config rather than a
/// remembered preference -- a switch that stores a value nothing reads is
/// worse than no switch, because it makes a promise.
class AdvancedSettings {
  const AdvancedSettings({
    required this.dnsServers,
    required this.muxEnabled,
    required this.muxConcurrency,
    required this.sniffing,
    required this.logLevel,
    required this.fragment,
    this.routingMode = RoutingMode.everything,
    this.connectionMode = ConnectionMode.vpn,
    this.localProxyPort = defaultLocalProxyPort,
    this.bypassDomains = const <String>[],
    this.iranDirect = false,
    this.blockAds = false,
    this.cleanIp,
    this.cleanIpHost,
    this.warp = WarpSettings.defaults,
    this.testConcurrency = defaultTestConcurrency,
    this.decoySni = DecoySniSettings.defaults,
    this.extraHelp = false,
    this.preferIpv6 = false,
  });

  /// Resolvers the tunnel declares. Empty means "whatever the profile
  /// chooses", which is the shipped behaviour: AdGuard's filtering resolver
  /// for an ad-block profile and its non-filtering one otherwise.
  ///
  /// Never left genuinely unset. Declaring no resolver does not mean "no
  /// DNS" -- it hands DNS to the underlying network, which on the networks
  /// this app exists for both observes and forges it, sending a client to a
  /// blockpage address before any tunnelled connection is attempted.
  final List<String> dnsServers;

  /// Multiplex several streams over one connection.
  ///
  /// Off by default and worth leaving off unless something is actually
  /// wrong: it reduces handshakes on a lossy link, and it also makes the
  /// traffic pattern more distinctive, which is the opposite of what is
  /// wanted where connections are classified rather than merely counted.
  final bool muxEnabled;
  final int muxConcurrency;

  /// Read the hostname out of each connection.
  ///
  /// tun2socks hands the core packets addressed by IP, so without this there
  /// is no name for any routing rule to match on. Needed by ad-blocking, and
  /// by anything else that routes on domains; it costs a parse per
  /// connection and exposes the name to the core's own routing.
  final SniffingMode sniffing;

  final XrayLogLevel logLevel;

  /// Split the outgoing TLS handshake across several small writes.
  ///
  /// The one setting here aimed squarely at the networks this app exists
  /// for. Inspection that blocks by server name has to read that name out of
  /// the TLS client hello, and a hello delivered in pieces is one a
  /// middlebox has to reassemble before it can match -- which many do not.
  ///
  /// Off by default, because it is not free: it adds a write per fragment
  /// and is itself a distinctive pattern. It is the thing to reach for when a
  /// server answers a plain TCP probe but the connection dies during the
  /// handshake, which is what name-based blocking looks like from here.
  final FragmentSettings fragment;

  /// Send the filter a short fake TLS greeting naming an allowed site ahead
  /// of the real one, timed to die on the way, before the server. A filter
  /// that judges a connection by its first greeting lets it through.
  ///
  /// Off by default, and never together with [fragment]: the decoy needs the
  /// greeting whole, and turning either on turns the other off. Android,
  /// Linux and Windows only (see `decoySniPlatform`).
  final DecoySniSettings decoySni;

  /// Every change to a plain connection that only helps on a network which
  /// blocks or slows it, behind one switch: today XHTTP's uploads. Off, a
  /// connection is as the engine makes it. Its own row in Settings, so the
  /// Tunnel options' reset leaves it alone.
  final bool extraHelp;

  /// Reaches a server at its IPv6 address first, where the device and the
  /// server have one; at IPv4 when that carries nothing.
  final bool preferIpv6;

  /// Which traffic goes through the server at all.
  ///
  /// Kept here because the tunnel config is rendered from these settings,
  /// but deliberately not counted by [isDefault] and not undone by the
  /// Advanced screen's reset: it is switched from Settings, as a choice
  /// about what the app is for, not as a tuning knob.
  final RoutingMode routingMode;

  /// A VPN for the whole phone, or a local SOCKS5 proxy for the apps that
  /// are pointed at it. Like [routingMode], a choice made in Settings and
  /// kept by the Advanced screen's reset.
  final ConnectionMode connectionMode;

  /// The port the local proxy listens on in [ConnectionMode.localProxy],
  /// chosen by the person using it, because the apps pointed at it are set
  /// up with it by hand. Not the VPN mode's port, which is picked fresh for
  /// every connection and never needs to be known.
  final int localProxyPort;

  /// Websites that connect directly instead of through the server, each
  /// with its subdomains -- for a local bank or service that refuses
  /// foreign addresses. Xray profiles only: WireGuard and Hysteria2 have no
  /// domain routing. Like [routingMode], a choice made in Settings and kept
  /// by the Advanced screen's reset.
  final List<String> bypassDomains;

  /// Iranian addresses and websites (`.ir` and Xray's `category-ir` list)
  /// connect directly, over the person's own connection, instead of through
  /// the server. Xray profiles only, and a Settings choice like
  /// [bypassDomains].
  final bool iranDirect;

  /// Ads and trackers are blocked on every server and protocol: by a
  /// filtering resolver, and on Xray profiles also by the names Xray sees.
  /// Replaces picking a server's separate "(Ad-block)" profile.
  final bool blockAds;

  /// The Cloudflare address the CDN route is dialled at, chosen by a scan
  /// (see core/cdn/clean_ip.dart), and the route name it was chosen for.
  /// Used only while that is still the route's name: a scan for one
  /// deployment's route says nothing about another. Null means whatever
  /// DNS gives, as before.
  final String? cleanIp;
  final String? cleanIpHost;

  /// Cloudflare WARP through Aether: how it connects, and whether Nebula
  /// servers are reached through it. Its own screen; kept by the Advanced
  /// screen's reset like [routingMode].
  final WarpSettings warp;

  /// How many servers or configs a test measures at once, as v2rayNG's
  /// setting: more finishes a long list sooner, fewer keeps a slow line
  /// from timing out working configs. Each config test starts an engine on
  /// the device and downloads 128 KB.
  final int testConcurrency;

  static const int defaultTestConcurrency = 8;
  static const int minTestConcurrency = 1;
  static const int maxTestConcurrency = 32;

  /// Not 10808 or 10809: those are v2rayNG's, and two proxies cannot share
  /// a port.
  static const int defaultLocalProxyPort = 10820;

  static const AdvancedSettings defaults = AdvancedSettings(
    dnsServers: <String>[],
    muxEnabled: false,
    muxConcurrency: 8,
    sniffing: SniffingMode.whenRoutingNeedsIt,
    logLevel: XrayLogLevel.warning,
    fragment: FragmentSettings.defaults,
  );

  AdvancedSettings copyWith({
    List<String>? dnsServers,
    bool? muxEnabled,
    int? muxConcurrency,
    SniffingMode? sniffing,
    XrayLogLevel? logLevel,
    FragmentSettings? fragment,
    RoutingMode? routingMode,
    ConnectionMode? connectionMode,
    int? localProxyPort,
    List<String>? bypassDomains,
    bool? iranDirect,
    bool? blockAds,
    String? Function()? cleanIp,
    String? Function()? cleanIpHost,
    WarpSettings? warp,
    int? testConcurrency,
    DecoySniSettings? decoySni,
    bool? extraHelp,
    bool? preferIpv6,
  }) {
    return AdvancedSettings(
      dnsServers: dnsServers ?? this.dnsServers,
      muxEnabled: muxEnabled ?? this.muxEnabled,
      muxConcurrency: muxConcurrency ?? this.muxConcurrency,
      sniffing: sniffing ?? this.sniffing,
      logLevel: logLevel ?? this.logLevel,
      fragment: fragment ?? this.fragment,
      routingMode: routingMode ?? this.routingMode,
      connectionMode: connectionMode ?? this.connectionMode,
      localProxyPort: localProxyPort ?? this.localProxyPort,
      bypassDomains: bypassDomains ?? this.bypassDomains,
      iranDirect: iranDirect ?? this.iranDirect,
      blockAds: blockAds ?? this.blockAds,
      cleanIp: cleanIp == null ? this.cleanIp : cleanIp(),
      cleanIpHost: cleanIpHost == null ? this.cleanIpHost : cleanIpHost(),
      warp: warp ?? this.warp,
      testConcurrency: testConcurrency ?? this.testConcurrency,
      decoySni: decoySni ?? this.decoySni,
      extraHelp: extraHelp ?? this.extraHelp,
      preferIpv6: preferIpv6 ?? this.preferIpv6,
    );
  }

  bool get isDefault =>
      muxEnabled == defaults.muxEnabled &&
      muxConcurrency == defaults.muxConcurrency &&
      testConcurrency == defaults.testConcurrency &&
      sniffing == defaults.sniffing &&
      fragment == defaults.fragment;

  @override
  bool operator ==(Object other) {
    return other is AdvancedSettings &&
        _sameList(other.dnsServers, dnsServers) &&
        other.muxEnabled == muxEnabled &&
        other.muxConcurrency == muxConcurrency &&
        other.testConcurrency == testConcurrency &&
        other.sniffing == sniffing &&
        other.logLevel == logLevel &&
        other.fragment == fragment &&
        other.decoySni == decoySni &&
        other.extraHelp == extraHelp &&
        other.preferIpv6 == preferIpv6 &&
        other.routingMode == routingMode &&
        other.connectionMode == connectionMode &&
        other.localProxyPort == localProxyPort &&
        _sameList(other.bypassDomains, bypassDomains) &&
        other.iranDirect == iranDirect &&
        other.blockAds == blockAds &&
        other.cleanIp == cleanIp &&
        other.cleanIpHost == cleanIpHost &&
        other.warp == warp;
  }

  @override
  int get hashCode => Object.hash(
    Object.hashAll(dnsServers),
    muxEnabled,
    muxConcurrency,
    sniffing,
    logLevel,
    fragment,
    routingMode,
    connectionMode,
    localProxyPort,
    Object.hashAll(bypassDomains),
    iranDirect,
    blockAds,
    cleanIp,
    cleanIpHost,
    warp,
    testConcurrency,
    decoySni,
    extraHelp,
    preferIpv6,
  );

  static bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) {
      return false;
    }
    for (int index = 0; index < a.length; index++) {
      if (a[index] != b[index]) {
        return false;
      }
    }
    return true;
  }
}

/// How the TLS handshake is broken up, if it is.
///
/// The three values are exactly what the core takes. Ranges rather than fixed
/// numbers on purpose: identical fragment sizes on every connection are
/// themselves a signature, and the point is to be harder to classify.
class FragmentSettings {
  const FragmentSettings({
    required this.enabled,
    required this.packets,
    required this.length,
    required this.interval,
  });

  final bool enabled;

  /// Which packets to split. `tlshello` splits only the client hello, which
  /// is the one carrying the server name and so the only one name-based
  /// inspection needs to read. `1-3` splits the first few packets of every
  /// connection: more disruptive to inspection, and more overhead.
  final String packets;

  /// Bytes per fragment, as a range.
  final String length;

  /// Milliseconds between fragments, as a range. The gap is what stops a
  /// middlebox simply reading the pieces back off the wire in one go.
  final String interval;

  static const FragmentSettings defaults = FragmentSettings(
    enabled: false,
    packets: 'tlshello',
    length: '100-200',
    interval: '10-20',
  );

  FragmentSettings copyWith({
    bool? enabled,
    String? packets,
    String? length,
    String? interval,
  }) {
    return FragmentSettings(
      enabled: enabled ?? this.enabled,
      packets: packets ?? this.packets,
      length: length ?? this.length,
      interval: interval ?? this.interval,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is FragmentSettings &&
        other.enabled == enabled &&
        other.packets == packets &&
        other.length == length &&
        other.interval == interval;
  }

  @override
  int get hashCode => Object.hash(enabled, packets, length, interval);
}

/// The decoy greeting ahead of each connection: the site it names, and how
/// many hops it lives. A hop count of 0 is "auto", measured per server.
class DecoySniSettings {
  const DecoySniSettings({
    required this.enabled,
    required this.site,
    required this.hops,
    this.auto = true,
  });

  final bool enabled;

  /// The site is found by the app: the protocol test tries [site] (the last
  /// that carried data) and then [decoySiteCandidates], and keeps the first
  /// that does. Off once a site is typed in by hand.
  final bool auto;

  /// The allowed site the decoy names, as [normalizeDecoySite] keeps it.
  final String site;

  /// 0 for auto: the lowest hop count that reaches the server is measured,
  /// and the decoy is sent with fewer. 1..255 sends it with exactly that, for
  /// a network where the measurement goes wrong.
  final int hops;

  static const int autoHops = 0;

  static const DecoySniSettings defaults = DecoySniSettings(
    enabled: false,
    site: 'www.google.com',
    hops: autoHops,
  );

  DecoySniSettings copyWith({
    bool? enabled,
    String? site,
    int? hops,
    bool? auto,
  }) {
    return DecoySniSettings(
      enabled: enabled ?? this.enabled,
      site: site ?? this.site,
      hops: hops ?? this.hops,
      auto: auto ?? this.auto,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is DecoySniSettings &&
        other.enabled == enabled &&
        other.site == site &&
        other.hops == hops &&
        other.auto == auto;
  }

  @override
  int get hashCode => Object.hash(enabled, site, hops, auto);
}

/// Sites the automatic decoy tries after the last one that worked, in this
/// order. Large sites a filter rarely blocks; a network that allows only a
/// few sites needs one typed in by hand.
const List<String> decoySiteCandidates = <String>[
  'www.google.com',
  'www.microsoft.com',
  'www.apple.com',
  'www.bing.com',
  'www.speedtest.net',
];

/// A decoy site as the core takes it: a host name with a dot, lower-case,
/// without scheme, path or port, and not an address (TLS sends no name for
/// one). Unlike a bypass entry, `www.` is kept: the filter compares the name
/// as written. Null for anything else.
String? normalizeDecoySite(String input) {
  String host = input.trim().toLowerCase();
  final int scheme = host.indexOf('://');
  if (scheme >= 0) {
    host = host.substring(scheme + 3);
  }
  host = host.split('/').first.split('?').first.split(':').first;
  final RegExp label = RegExp(r'^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$');
  final List<String> labels = host.split('.');
  return labels.length >= 2 &&
          host.length <= 253 &&
          labels.every(label.hasMatch) &&
          !RegExp(r'^[0-9]+$').hasMatch(labels.last)
      ? host
      : null;
}

/// The decoy's hop count as typed: "auto" (or empty) is 0, otherwise 1..255,
/// in Latin, Persian or Arabic digits. Null for anything else.
int? parseDecoyHops(String input) {
  final String text = input.trim().toLowerCase().replaceAllMapped(
    RegExp('[\u06F0-\u06F9\u0660-\u0669]'),
    (Match m) => '${(m[0]!.codeUnitAt(0) - 0x0660) % 0x90}',
  );
  if (text.isEmpty || text == 'auto') {
    return DecoySniSettings.autoHops;
  }
  final int? hops = int.tryParse(text);
  return hops != null && hops >= 1 && hops <= 255 ? hops : null;
}

final RegExp _rangePattern = RegExp(r'^[0-9]{1,5}(-[0-9]{1,5})?$');

/// Whether a value is something the core will accept as a fragment range.
///
/// Checked rather than trusted, because the core rejects the whole config
/// rather than the one field: a typo in this box does not produce a worse
/// tunnel, it produces no tunnel, reported as a failure to connect with
/// nothing naming the cause.
bool isValidFragmentRange(String value) {
  if (!_rangePattern.hasMatch(value)) {
    return false;
  }
  final List<int> parts = value
      .split('-')
      .map(int.parse)
      .toList(growable: false);
  if (parts.any((int part) => part <= 0)) {
    return false;
  }
  // A backwards range passes the pattern and is rejected by the core, which
  // is the worst combination: it looks right and fails later.
  return parts.length == 1 || parts[0] <= parts[1];
}

/// Whether a port is one a local proxy can listen on and an app can be
/// pointed at. Below 1024 needs privileges an app does not have.
bool isValidLocalProxyPort(int port) => port >= 1024 && port <= 65535;

/// How the connection reaches the apps that use it.
enum ConnectionMode {
  /// A VPN: every app's traffic, whether it knows or not.
  vpn,

  /// A SOCKS5 proxy on 127.0.0.1 for the apps pointed at it, and nothing
  /// for the rest. No VPN, so it can run beside another VPN app.
  localProxy,
}

/// Which connections the tunnel carries to the server.
enum RoutingMode {
  /// All of it. What a VPN does, and the only mode that gets past the filter.
  everything,

  /// Only services that refuse Iranian addresses, plus DNS; the rest leaves
  /// directly. For getting past sanctions, not censorship: filtered sites
  /// stay filtered, and in exchange nothing else pays for the detour.
  sanctionedOnly,
}

enum SniffingMode {
  /// What the app has always done: on for profiles with routing rules, off
  /// otherwise, so a profile with nothing to match skips the parse.
  whenRoutingNeedsIt,

  /// Always on. Needed if a rule is ever added that the profile does not
  /// itself declare.
  always,

  /// Never. The cheapest and the most private with respect to the core, at
  /// the cost of every domain-based rule silently matching nothing.
  never,
}

enum XrayLogLevel {
  debug,
  info,
  warning,
  error,
  none;

  /// What the core expects in `log.loglevel`.
  String get wireName => name;

  /// Whether choosing this records what was visited.
  ///
  /// Surfaced rather than hidden: `info` logs a line per connection
  /// including its destination, which turns the log screen into a browsing
  /// history on a device that may be inspected. Somebody may still want it
  /// while diagnosing something, and they should know what they are turning
  /// on.
  bool get recordsDestinations => this == debug || this == info;
}

abstract interface class AdvancedSettingsStore {
  AdvancedSettings read();
  Future<void> write(AdvancedSettings settings);
}

class SharedPreferencesAdvancedSettingsStore implements AdvancedSettingsStore {
  SharedPreferencesAdvancedSettingsStore(this._preferences);

  static const String _dnsKey = 'nebula.dns_servers';
  static const String _muxKey = 'nebula.mux_enabled';
  static const String _muxConcurrencyKey = 'nebula.mux_concurrency';
  static const String _sniffingKey = 'nebula.sniffing_mode';
  static const String _logLevelKey = 'nebula.log_level';
  static const String _fragmentKey = 'nebula.fragment_enabled';
  static const String _fragmentPacketsKey = 'nebula.fragment_packets';
  static const String _fragmentLengthKey = 'nebula.fragment_length';
  static const String _fragmentIntervalKey = 'nebula.fragment_interval';
  static const String _routingModeKey = 'nebula.routing_mode';
  static const String _connectionModeKey = 'nebula.connection_mode';
  static const String _localProxyPortKey = 'nebula.local_proxy_port';
  static const String _bypassDomainsKey = 'nebula.bypass_domains';
  static const String _iranDirectKey = 'nebula.iran_direct';
  static const String _blockAdsKey = 'nebula.block_ads';
  static const String _cleanIpKey = 'nebula.clean_ip';
  static const String _cleanIpHostKey = 'nebula.clean_ip_host';
  static const String _warpKey = 'nebula.warp';
  static const String _testConcurrencyKey = 'nebula.test_concurrency';
  static const String _decoySniKey = 'nebula.decoy_sni_enabled';
  static const String _decoySiteKey = 'nebula.decoy_sni_site';
  static const String _decoyHopsKey = 'nebula.decoy_sni_hops';
  static const String _decoyAutoKey = 'nebula.decoy_sni_auto';
  static const String _extraHelpKey = 'nebula.extra_help';
  static const String _preferIpv6Key = 'nebula.prefer_ipv6';

  final SharedPreferences _preferences;

  @override
  AdvancedSettings read() {
    const AdvancedSettings fallback = AdvancedSettings.defaults;
    return AdvancedSettings(
      // A missing key means never set, which reads as the default rather
      // than as an empty choice.
      dnsServers: _preferences.getStringList(_dnsKey) ?? fallback.dnsServers,
      muxEnabled: _preferences.getBool(_muxKey) ?? fallback.muxEnabled,
      muxConcurrency:
          _preferences.getInt(_muxConcurrencyKey) ?? fallback.muxConcurrency,
      sniffing: _readEnum(
        _preferences.getString(_sniffingKey),
        SniffingMode.values,
        fallback.sniffing,
      ),
      logLevel: _readEnum(
        _preferences.getString(_logLevelKey),
        XrayLogLevel.values,
        fallback.logLevel,
      ),
      routingMode: _readEnum(
        _preferences.getString(_routingModeKey),
        RoutingMode.values,
        fallback.routingMode,
      ),
      connectionMode: _readEnum(
        _preferences.getString(_connectionModeKey),
        ConnectionMode.values,
        fallback.connectionMode,
      ),
      localProxyPort: _readPort(_preferences.getInt(_localProxyPortKey)),
      // Validated coming out as well as going in, like the fragment ranges.
      bypassDomains:
          (_preferences.getStringList(_bypassDomainsKey) ?? const <String>[])
              .where((String d) => TrafficRule.parse(d)?.entry == d)
              .toList(),
      iranDirect: _preferences.getBool(_iranDirectKey) ?? false,
      // Never set: on for someone who had picked an "(Ad-block)" profile,
      // which the server list no longer shows.
      blockAds:
          _preferences.getBool(_blockAdsKey) ??
          (_preferences
                  .getString('nebula.selected_profile_code')
                  ?.endsWith('-adblock') ??
              false),
      cleanIp: _readCleanIp(_preferences.getString(_cleanIpKey)),
      cleanIpHost: _preferences.getString(_cleanIpHostKey),
      warp: WarpSettings.fromJsonString(_preferences.getString(_warpKey)),
      testConcurrency:
          (_preferences.getInt(_testConcurrencyKey) ??
                  AdvancedSettings.defaultTestConcurrency)
              .clamp(
                AdvancedSettings.minTestConcurrency,
                AdvancedSettings.maxTestConcurrency,
              ),
      // Validated coming out as well as going in, like the fragment ranges.
      decoySni: DecoySniSettings(
        enabled:
            _preferences.getBool(_decoySniKey) ?? fallback.decoySni.enabled,
        site:
            normalizeDecoySite(_preferences.getString(_decoySiteKey) ?? '') ??
            fallback.decoySni.site,
        hops: switch (_preferences.getInt(_decoyHopsKey)) {
          final int hops when hops >= 0 && hops <= 255 => hops,
          _ => fallback.decoySni.hops,
        },
        auto: _preferences.getBool(_decoyAutoKey) ?? fallback.decoySni.auto,
      ),
      extraHelp: _preferences.getBool(_extraHelpKey) ?? fallback.extraHelp,
      preferIpv6: _preferences.getBool(_preferIpv6Key) ?? fallback.preferIpv6,
      fragment: FragmentSettings(
        enabled:
            _preferences.getBool(_fragmentKey) ?? fallback.fragment.enabled,
        packets:
            _preferences.getString(_fragmentPacketsKey) ??
            fallback.fragment.packets,
        // Validated coming out as well as going in: a value written by an
        // older build, or edited in the preferences file by hand, must not be
        // able to stop the app connecting at all.
        length: _readRange(
          _preferences.getString(_fragmentLengthKey),
          fallback.fragment.length,
        ),
        interval: _readRange(
          _preferences.getString(_fragmentIntervalKey),
          fallback.fragment.interval,
        ),
      ),
    );
  }

  /// Falls back rather than throwing on a value this build does not know.
  ///
  /// A downgrade, or a key written by a later version, must not leave the app
  /// unable to read its own settings and therefore unable to connect.
  static T _readEnum<T extends Enum>(
    String? stored,
    List<T> values,
    T fallback,
  ) {
    if (stored == null) {
      return fallback;
    }
    for (final T value in values) {
      if (value.name == stored) {
        return value;
      }
    }
    return fallback;
  }

  /// An IPv4 address or nothing: a value edited by hand must not reach the
  /// tunnel's config.
  static String? _readCleanIp(String? stored) {
    final InternetAddress? address = stored == null
        ? null
        : InternetAddress.tryParse(stored);
    return address != null && address.type == InternetAddressType.IPv4
        ? stored
        : null;
  }

  static int _readPort(int? stored) {
    return stored != null && isValidLocalProxyPort(stored)
        ? stored
        : AdvancedSettings.defaultLocalProxyPort;
  }

  static String _readRange(String? stored, String fallback) {
    if (stored == null || !isValidFragmentRange(stored)) {
      return fallback;
    }
    return stored;
  }

  @override
  Future<void> write(AdvancedSettings settings) async {
    // Clearing is a real operation: removing every custom resolver has to be
    // remembered, or the next launch restores the ones just deleted.
    if (settings.dnsServers.isEmpty) {
      await _preferences.remove(_dnsKey);
    } else {
      await _preferences.setStringList(_dnsKey, settings.dnsServers);
    }
    await _preferences.setBool(_muxKey, settings.muxEnabled);
    await _preferences.setInt(_muxConcurrencyKey, settings.muxConcurrency);
    await _preferences.setString(_sniffingKey, settings.sniffing.name);
    await _preferences.setString(_logLevelKey, settings.logLevel.name);
    await _preferences.setString(_routingModeKey, settings.routingMode.name);
    await _preferences.setString(
      _connectionModeKey,
      settings.connectionMode.name,
    );
    await _preferences.setInt(_localProxyPortKey, settings.localProxyPort);
    await _preferences.setStringList(_bypassDomainsKey, settings.bypassDomains);
    await _preferences.setBool(_iranDirectKey, settings.iranDirect);
    await _preferences.setBool(_blockAdsKey, settings.blockAds);
    // The route name is kept on its own: it is learned while connected and
    // scanned for later, with nothing chosen yet.
    final String? cleanIp = settings.cleanIp;
    final String? cleanIpHost = settings.cleanIpHost;
    if (cleanIpHost == null) {
      await _preferences.remove(_cleanIpHostKey);
    } else {
      await _preferences.setString(_cleanIpHostKey, cleanIpHost);
    }
    if (cleanIp == null || cleanIpHost == null) {
      await _preferences.remove(_cleanIpKey);
    } else {
      await _preferences.setString(_cleanIpKey, cleanIp);
    }
    await _preferences.setString(_warpKey, jsonEncode(settings.warp.toJson()));
    await _preferences.setInt(_testConcurrencyKey, settings.testConcurrency);
    await _preferences.setBool(_decoySniKey, settings.decoySni.enabled);
    await _preferences.setBool(_extraHelpKey, settings.extraHelp);
    await _preferences.setBool(_preferIpv6Key, settings.preferIpv6);
    await _preferences.setString(_decoySiteKey, settings.decoySni.site);
    await _preferences.setInt(_decoyHopsKey, settings.decoySni.hops);
    await _preferences.setBool(_decoyAutoKey, settings.decoySni.auto);
    await _preferences.setBool(_fragmentKey, settings.fragment.enabled);
    await _preferences.setString(
      _fragmentPacketsKey,
      settings.fragment.packets,
    );
    await _preferences.setString(_fragmentLengthKey, settings.fragment.length);
    await _preferences.setString(
      _fragmentIntervalKey,
      settings.fragment.interval,
    );
  }
}

class InMemoryAdvancedSettingsStore implements AdvancedSettingsStore {
  AdvancedSettings _settings = AdvancedSettings.defaults;

  @override
  AdvancedSettings read() => _settings;

  @override
  Future<void> write(AdvancedSettings settings) async {
    _settings = settings;
  }
}

/// What one of the person's own rules does with the traffic it names.
enum RuleAction {
  /// Straight out, over the device's own connection.
  direct(''),

  /// Through the server, whatever the routing mode.
  vpn('vpn:'),

  /// Nowhere.
  block('block:');

  const RuleAction(this.prefix);

  /// How a stored entry begins. None for [direct]: the list held only
  /// websites that skip the VPN before, and those entries still mean that.
  final String prefix;
}

/// One of the person's own routing rules, kept in
/// [AdvancedSettings.bypassDomains] as [entry]. The first that matches wins.
class TrafficRule {
  const TrafficRule(this.action, this.target);

  final RuleAction action;

  /// A website, an address or range, `port:25` / `port:6881-6889`,
  /// `service:youtube` (a key of [ruleServices]), an ending (`.org`: every
  /// website under it), or one of [readyMade].
  final String target;

  String get entry => '${action.prefix}$target';

  /// The ports, as Xray's `port` rule takes them; null for the other kinds.
  String? get ports => target.startsWith('port:') ? target.substring(5) : null;

  RuleService? get service => target.startsWith(servicePrefix)
      ? ruleServices[target.substring(servicePrefix.length)]
      : null;
  static const String servicePrefix = 'service:';

  /// The rules offered as switches, always after the person's own: torrents,
  /// told by what they send, and QUIC, UDP to port 443.
  static const String torrents = 'bittorrent';
  static const String quic = 'quic';
  static const List<String> readyMade = <String>[torrents, quic];

  bool get isReadyMade => readyMade.contains(target);

  bool get isAddress => ports == null && isBypassAddress(target);

  static TrafficRule? parse(String entry) {
    final RuleAction action = RuleAction.values.lastWhere(
      (RuleAction a) => entry.startsWith(a.prefix),
    );
    final String? target = normalizeRuleTarget(
      entry.substring(action.prefix.length),
    );
    return target == null ? null : TrafficRule(action, target);
  }

  static List<TrafficRule> listOf(AdvancedSettings settings) => <TrafficRule>[
    for (final String entry in settings.bypassDomains) ?parse(entry),
  ];

  /// One rule a line, for someone else's app: `direct:example.com`.
  static String toText(List<TrafficRule> rules) =>
      rules.map((TrafficRule r) => '${r.action.name}:${r.target}').join('\n');

  /// The most rules taken from one text.
  static const int maxFromText = 1000;

  /// The rules in [text], and how many lines are none. A line without an
  /// action (a plain list of websites) gets [bare]. Torrents and QUIC can
  /// only be blocked, as with their switches: a torrent that skips the VPN
  /// shows the person's own address.
  static ({List<TrafficRule> rules, int unread}) fromText(
    String text, {
    required RuleAction bare,
  }) {
    final Map<String, TrafficRule> rules = <String, TrafficRule>{};
    int unread = 0;
    for (final String raw in text.split('\n')) {
      final String line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) {
        continue;
      }
      final RuleAction? named = RuleAction.values
          .where((RuleAction a) => line.startsWith('${a.name}:'))
          .firstOrNull;
      final RuleAction action = named ?? bare;
      final String? target = normalizeRuleTarget(
        named == null ? line : line.substring(named.name.length + 1),
      );
      if (target == null ||
          rules.length >= maxFromText ||
          (readyMade.contains(target) && action != RuleAction.block)) {
        unread++;
        continue;
      }
      rules.putIfAbsent(target, () => TrafficRule(action, target));
    }
    return (rules: rules.values.toList(), unread: unread);
  }
}

/// What a rule names, as it is stored: a port or a range of them (`25`,
/// `6881-6889`), an ending (`.org`), a [TrafficRule.readyMade] one, or whatever
/// [normalizeBypassEntry] takes.
String? normalizeRuleTarget(String input) {
  if (TrafficRule.readyMade.contains(input)) {
    return input;
  }
  if (input.startsWith(TrafficRule.servicePrefix)) {
    return ruleServices.containsKey(
          input.substring(TrafficRule.servicePrefix.length),
        )
        ? input
        : null;
  }
  // Only with its dot: `org` alone is a website typed halfway.
  final RegExpMatch? ending = RegExp(
    r'^\*?(\.(?:[a-z]{2,63}|xn--[a-z0-9-]{1,59}))$',
  ).firstMatch(input.trim().toLowerCase());
  if (ending != null) {
    return ending[1];
  }
  final RegExpMatch? ports = RegExp(r'^(?:port:)?(\d{1,5})(?:-(\d{1,5}))?$')
      .firstMatch(input.trim().toLowerCase().replaceAll(' ', ''));
  if (ports == null) {
    return normalizeBypassEntry(input);
  }
  final int from = int.parse(ports[1]!);
  final int to = int.parse(ports[2] ?? ports[1]!);
  if (from < 1 || to > 65535 || from > to) {
    return null;
  }
  return from == to ? 'port:$from' : 'port:$from-$to';
}

/// An entry of "Websites that skip the VPN": a website as
/// [normalizeBypassDomain] reads it, or an IP address or range as
/// [normalizeBypassAddress] does (routing by IP/CIDR beside
/// routing by domain). Null for anything else.
String? normalizeBypassEntry(String input) =>
    normalizeBypassAddress(input) ?? normalizeBypassDomain(input);

/// Whether a stored entry is an address rather than a website.
bool isBypassAddress(String entry) => normalizeBypassAddress(entry) == entry;

/// An IP address or CIDR range, as Xray's `ip` rule takes it: `203.0.113.7`,
/// `203.0.113.0/24`, `2001:db8::/32`. Null for anything else, and for a
/// prefix of 0 -- the whole internet skipping the VPN is a typo, not a rule.
String? normalizeBypassAddress(String input) {
  final String text = input.trim();
  final List<String> parts = text.split('/');
  if (parts.length > 2) {
    return null;
  }
  final InternetAddress? address = InternetAddress.tryParse(parts.first);
  if (address == null) {
    return null;
  }
  // Lower-case: IPv6 hex keeps the case it was typed in.
  final String written = address.address.toLowerCase();
  if (parts.length == 1) {
    return written;
  }
  final int? prefix = int.tryParse(parts[1]);
  final int bits = address.type == InternetAddressType.IPv4 ? 32 : 128;
  if (prefix == null || prefix < 1 || prefix > bits) {
    return null;
  }
  return '$written/$prefix';
}

/// A website as a bypass rule names it: lower-case, without scheme, path,
/// port or a leading `www.`/`*.` -- `domain:` matches every subdomain, so
/// `bank.example` covers `www.bank.example`. Null for anything that is not
/// a host name with a dot in it.
String? normalizeBypassDomain(String input) {
  String host = input.trim().toLowerCase();
  final int scheme = host.indexOf('://');
  if (scheme >= 0) {
    host = host.substring(scheme + 3);
  }
  host = host.split('/').first.split('?').first;
  host = host.split(':').first;
  while (host.startsWith('*.') || host.startsWith('www.')) {
    host = host.substring(host.indexOf('.') + 1);
  }
  if (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  final RegExp label = RegExp(r'^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$');
  final List<String> labels = host.split('.');
  return labels.length >= 2 &&
          host.length <= 253 &&
          labels.every(label.hasMatch) &&
          !RegExp(r'^[0-9]+$').hasMatch(labels.last)
      ? host
      : null;
}

/// Whether [text] is an IPv4 address.
bool isIpv4(String text) =>
    InternetAddress.tryParse(text)?.type == InternetAddressType.IPv4;
