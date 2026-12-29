import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../storage/advanced_settings_store.dart';
import '../storage/storage_providers.dart';
import '../warp/warp_settings.dart';

/// Holds the core-level settings and persists every change.
///
/// State moves before the write is awaited, the same trade the protection
/// toggles make: the control moves under the finger rather than after a disk
/// round trip, at the cost of the UI being ahead of storage if a write fails.
class AdvancedSettingsController extends Notifier<AdvancedSettings> {
  @override
  AdvancedSettings build() {
    return ref.watch(advancedSettingsStoreProvider).read();
  }

  /// False, and nothing kept, when one of them is not an IPv4 address: the
  /// desktop tunnels refuse to start with such a resolver, and IPv6 ones
  /// cannot be reached through the tunnel.
  Future<bool> setDnsServers(List<String> servers) async {
    // Cleaned at the edge rather than at every reader: what is stored is
    // what will be written into the config, so a stray blank entry here
    // becomes an empty DNS server the core either rejects or ignores.
    final List<String> cleaned = servers
        .map((String entry) => entry.trim())
        .where((String entry) => entry.isNotEmpty)
        .toList();
    if (!cleaned.every(isIpv4)) {
      return false;
    }
    await _write(state.copyWith(dnsServers: cleaned));
    return true;
  }

  Future<void> setMuxEnabled({required bool enabled}) {
    return _write(state.copyWith(muxEnabled: enabled));
  }

  Future<void> setMuxConcurrency(int concurrency) {
    // Bounded here so an out-of-range value cannot reach the config. Xray
    // rejects the whole file rather than the one field, so a bad number does
    // not produce a worse tunnel -- it produces no tunnel, reported as a
    // failure to connect with nothing naming the cause.
    return _write(state.copyWith(muxConcurrency: concurrency.clamp(1, 128)));
  }

  /// Tests at once, kept inside the range the Advanced screen offers.
  Future<void> setTestConcurrency(int value) => _write(
    state.copyWith(
      testConcurrency: value.clamp(
        AdvancedSettings.minTestConcurrency,
        AdvancedSettings.maxTestConcurrency,
      ),
    ),
  );

  Future<void> setSniffing(SniffingMode mode) {
    return _write(state.copyWith(sniffing: mode));
  }

  Future<void> setLogLevel(XrayLogLevel level) {
    return _write(state.copyWith(logLevel: level));
  }

  /// Turning it on turns the decoy off: the decoy needs the greeting whole.
  Future<void> setExtraHelp({required bool enabled}) =>
      _write(state.copyWith(extraHelp: enabled));

  Future<void> setPreferIpv6({required bool enabled}) =>
      _write(state.copyWith(preferIpv6: enabled));

  Future<void> setFragmentEnabled({required bool enabled}) {
    return _write(
      state.copyWith(
        fragment: state.fragment.copyWith(enabled: enabled),
        decoySni: enabled
            ? state.decoySni.copyWith(enabled: false)
            : state.decoySni,
      ),
    );
  }

  /// Turning it on turns splitting the handshake off, as above.
  Future<void> setDecoySniEnabled({required bool enabled}) {
    return _write(
      state.copyWith(
        decoySni: state.decoySni.copyWith(enabled: enabled),
        fragment: enabled
            ? state.fragment.copyWith(enabled: false)
            : state.fragment,
      ),
    );
  }

  /// A site typed in by hand, which ends the automatic choice. Rejected
  /// rather than stored when it is not a site name the core takes.
  Future<bool> setDecoySite(String site) async {
    final String? normalized = normalizeDecoySite(site);
    if (normalized == null) {
      return false;
    }
    await _write(
      state.copyWith(
        decoySni: state.decoySni.copyWith(site: normalized, auto: false),
      ),
    );
    return true;
  }

  /// The site the automatic choice found; it stays automatic.
  Future<void> setFoundDecoySite(String site) {
    return _write(
      state.copyWith(decoySni: state.decoySni.copyWith(site: site)),
    );
  }

  Future<void> setDecoySiteAuto({required bool auto}) {
    return _write(
      state.copyWith(decoySni: state.decoySni.copyWith(auto: auto)),
    );
  }

  /// "auto" or 1..255; anything else is refused.
  Future<bool> setDecoyHops(String hops) async {
    final int? parsed = parseDecoyHops(hops);
    if (parsed == null) {
      return false;
    }
    await _write(
      state.copyWith(decoySni: state.decoySni.copyWith(hops: parsed)),
    );
    return true;
  }

  Future<void> setFragmentPackets(String packets) {
    return _write(
      state.copyWith(fragment: state.fragment.copyWith(packets: packets)),
    );
  }

  /// Rejected rather than stored when it is not something the core accepts.
  /// Returns whether it was taken, so the field can say so.
  ///
  /// The alternative -- storing it and finding out at connect time -- turns a
  /// typo into a tunnel that will not start, reported as a failure to connect
  /// with nothing pointing back at this box.
  Future<bool> setFragmentLength(String length) async {
    if (!isValidFragmentRange(length)) {
      return false;
    }
    await _write(
      state.copyWith(fragment: state.fragment.copyWith(length: length)),
    );
    return true;
  }

  Future<bool> setFragmentInterval(String interval) async {
    if (!isValidFragmentRange(interval)) {
      return false;
    }
    await _write(
      state.copyWith(fragment: state.fragment.copyWith(interval: interval)),
    );
    return true;
  }

  /// The CDN route's name, learned from a connection through it. A new
  /// name forgets the address chosen for the old one.
  Future<void> rememberCdnHost(String host) {
    if (state.cleanIpHost == host) {
      return Future<void>.value();
    }
    return _write(state.copyWith(cleanIpHost: () => host, cleanIp: () => null));
  }

  /// The Cloudflare address to dial the CDN route at; null for automatic.
  Future<void> setCleanIp(String? ip) {
    return _write(state.copyWith(cleanIp: () => ip));
  }

  Future<void> setIranDirect({required bool enabled}) {
    return _write(state.copyWith(iranDirect: enabled));
  }

  Future<void> setBlockAds({required bool enabled}) {
    return _write(state.copyWith(blockAds: enabled));
  }

  /// Adds one of the person's own rules, last. Returns false for anything
  /// that is no website, address or port, so the field can say so. A target
  /// already listed keeps its place and takes the new [action].
  Future<bool> addBypassDomain(
    String input, {
    RuleAction action = RuleAction.direct,
  }) async {
    final String? target = normalizeRuleTarget(input);
    if (target == null) {
      return false;
    }
    final String entry = TrafficRule(action, target).entry;
    final List<String> entries = <String>[...state.bypassDomains];
    final int listed = entries.indexWhere(
      (String e) => TrafficRule.parse(e)?.target == target,
    );
    if (listed < 0) {
      // Ready-made rules stay last, so one of the person's own can overrule them.
      final int readyMade = entries.indexWhere(
        (String e) => TrafficRule.parse(e)?.isReadyMade ?? false,
      );
      entries.insert(
        readyMade < 0 || TrafficRule.readyMade.contains(target)
            ? entries.length
            : readyMade,
        entry,
      );
    } else {
      entries[listed] = entry;
    }
    await _write(state.copyWith(bypassDomains: entries));
    return true;
  }

  /// Adds [rules] after the person's own, which win over them, and before
  /// the ready-made ones. A target already listed stays as it is.
  Future<void> addRules(List<TrafficRule> rules) {
    final List<TrafficRule> mine = TrafficRule.listOf(state);
    final Set<String> listed = <String>{
      for (final TrafficRule r in mine) r.target,
    };
    final List<TrafficRule> all = <TrafficRule>[
      ...mine,
      for (final TrafficRule r in rules)
        if (!listed.contains(r.target)) r,
    ];
    return _write(
      state.copyWith(
        bypassDomains: <String>[
          for (final TrafficRule r in all)
            if (!r.isReadyMade) r.entry,
          for (final TrafficRule r in all)
            if (r.isReadyMade) r.entry,
        ],
      ),
    );
  }

  /// One place up: the first rule that matches wins.
  Future<void> moveRuleUp(String entry) async {
    final List<String> entries = <String>[...state.bypassDomains];
    final int at = entries.indexOf(entry);
    if (at < 1) {
      return;
    }
    entries.insert(at - 1, entries.removeAt(at));
    await _write(state.copyWith(bypassDomains: entries));
  }

  Future<void> removeBypassDomain(String domain) {
    return _write(
      state.copyWith(
        bypassDomains: <String>[
          for (final String d in state.bypassDomains)
            if (d != domain) d,
        ],
      ),
    );
  }

  Future<void> setRoutingMode(RoutingMode mode) {
    return _write(state.copyWith(routingMode: mode));
  }

  Future<void> setConnectionMode(ConnectionMode mode) {
    return _write(state.copyWith(connectionMode: mode));
  }

  /// Rejected rather than stored when no app could be pointed at it.
  /// Returns whether it was taken, so the field can say so.
  Future<bool> setLocalProxyPort(int port) async {
    if (!isValidLocalProxyPort(port)) {
      return false;
    }
    await _write(state.copyWith(localProxyPort: port));
    return true;
  }

  /// Resets the connection tweaks, which is what [AdvancedSettings.isDefault] counts,
  /// and nothing else. Named one by one: it used to name what to keep, so a
  /// setting added later (websites to bypass, blocking ads, the CDN address)
  /// was erased by it.
  Future<void> restoreDefaults() => _write(
    state.copyWith(
      muxEnabled: AdvancedSettings.defaults.muxEnabled,
      muxConcurrency: AdvancedSettings.defaults.muxConcurrency,
      testConcurrency: AdvancedSettings.defaults.testConcurrency,
      sniffing: AdvancedSettings.defaults.sniffing,
      fragment: AdvancedSettings.defaults.fragment,
    ),
  );

  /// Cloudflare WARP's settings, from its own screen.
  Future<void> setWarp(WarpSettings warp) => _write(state.copyWith(warp: warp));

  Future<void> _write(AdvancedSettings next) async {
    state = next;
    await ref.read(advancedSettingsStoreProvider).write(next);
  }
}

final NotifierProvider<AdvancedSettingsController, AdvancedSettings>
advancedSettingsControllerProvider =
    NotifierProvider<AdvancedSettingsController, AdvancedSettings>(
      AdvancedSettingsController.new,
    );
