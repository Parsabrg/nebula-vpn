import 'dart:convert';
import 'dart:io' show InternetAddress;

import 'package:flutter/foundation.dart';

import '../diagnostics/debug_log.dart';
import '../routing/rule_services.dart';
import '../routing/sanctioned_domains.dart';
import '../servers/server_repository.dart';
import '../servers/wireguard_link.dart';
import '../storage/advanced_settings_store.dart';
import '../warp/warp_settings.dart';
import '../warp/warp_xray.dart';
import 'ech_source.dart';
import 'local_proxy.dart';
import 'windows_tunnel_config.dart';

/// A config that measures a profile's real delay, v2ray-style: the same
/// outbound a connection would dial ([_serverOutbound], at the address and in
/// the shape [_withCdnRoute] gives it) and nothing else. A server reached
/// through WARP is the exception: Aether does not run for a test, so it is
/// dialled without WARP.
///
/// No inbound, because the plugin's delay test drives the outbound itself.
/// No routing or DNS, because a sanctions-only or ad-blocking rule would send
/// the test request somewhere other than the server and report on the wrong
/// path. Testing the dial a connection would really make is the point: a
/// profile that answers a TCP connect but carries nothing -- gRPC through
/// nginx did exactly that -- fails here, where a port check says it works.
String renderXrayDelayProbeConfigJson(
  XrayClientResult result, {
  AdvancedSettings settings = AdvancedSettings.defaults,
  CdnDial cdnDial = CdnDial.asGiven,
}) {
  result = dialledAs(result, cdnDial);
  final Map<String, dynamic> config = <String, dynamic>{
    'log': logModuleFor(settings),
    // Read by the Android plugin: Hysteria2 and tun2socks log verbosely too.
    if (kDebugLogs) 'nebulaDebugLogs': true,
    'outbounds': <Map<String, dynamic>>[
      _serverOutbound(result, settings),
      if (settings.fragment.enabled && !result.ownDial)
        fragmentOutbound(settings.fragment),
    ],
  };
  return jsonEncode(_withCdnRoute(config, result, settings, cdnDial));
}

/// The outbound that dials [result]'s server, for a connection and for its
/// test alike: a setting that changes the dial belongs here (or in
/// [_withCdnRoute]), so a test never measures a dial no connect makes.
Map<String, dynamic> _serverOutbound(
  XrayClientResult result,
  AdvancedSettings settings,
) => result.dnsTunnel != null
    ? _dnsTunnelOutbound
    : result.protocol == kOwnWireGuard
    ? _wireGuardOutbound(result, settings)
    : _withDecoySni(
        _withFragment(
          _withMux(
            _withDeadPeerTimeout(_vlessOutbound(result, settings)),
            settings,
          ),
          settings,
        ),
        result,
        settings,
      );

/// A pasted DNS tunnel: its engine's SOCKS port, whose number and account
/// [withDnsTunnelConfig] fills in.
Map<String, dynamic> get _dnsTunnelOutbound => <String, dynamic>{
  'tag': 'proxy',
  'protocol': 'socks',
  'settings': <String, dynamic>{'address': '127.0.0.1', 'port': 0},
};

/// A pasted WireGuard connection, on Xray's own client. None of the settings
/// about how a TCP or TLS connection is dialled apply to it.
Map<String, dynamic> _wireGuardOutbound(
  XrayClientResult result,
  AdvancedSettings settings,
) {
  final Map<String, dynamic> own =
      jsonDecode(result.wireGuard!) as Map<String, dynamic>;
  final List<dynamic> addresses = own['address'] as List<dynamic>;
  final bool v6 = addresses.any((dynamic a) => '$a'.contains(':'));
  final String host = result.serverAddress;
  return <String, dynamic>{
    'tag': 'proxy',
    'protocol': 'wireguard',
    'settings': <String, dynamic>{
      'secretKey': result.password,
      'address': addresses,
      'peers': <Map<String, dynamic>>[
        <String, dynamic>{
          'publicKey': own['publicKey'],
          'preSharedKey': ?own['preSharedKey'],
          'endpoint': '${host.contains(':') ? '[$host]' : host}:${result.port}',
          'keepAlive': own['keepAlive'] ?? 25,
        },
      ],
      'mtu': own['mtu'],
      'reserved': ?own['reserved'],
      // In this process, never a system interface: there it would need root.
      'noKernelTun': true,
      'domainStrategy': v6 ? 'ForceIPv4v6' : 'ForceIPv4',
      // Not Xray's: where each platform's tunnel looks for the server's
      // address, to keep the way to it outside the VPN.
      'servers': <Map<String, dynamic>>[
        <String, dynamic>{'address': host, 'port': result.port},
      ],
    },
    if (settings.extraHelp) 'streamSettings': _wireGuardOpener,
  };
}

/// Some networks drop WireGuard by its first packet. Two short random packets
/// ahead of it get it through; the server ignores them. Sent again only after
/// 30 s of silence, longer than `keepAlive`: by then a network may have
/// forgotten the connection and judge its next packet as a first.
const Map<String, dynamic> _wireGuardOpener = <String, dynamic>{
  'finalmask': <String, dynamic>{
    'udp': <Map<String, dynamic>>[
      <String, dynamic>{
        'type': 'noise',
        'settings': <String, dynamic>{
          'reset': 30,
          'noise': <Map<String, dynamic>>[
            <String, dynamic>{'rand': '20-40'},
            <String, dynamic>{'rand': '20-40'},
          ],
        },
      },
    ],
  },
};

/// Hysteria2's probe: the plugin starts the reference client from
/// `nebulaHysteriaConfig` for the length of the test, and Xray measures
/// through the client's local SOCKS port. Xray alone would test a connection
/// without Salamander, which is not the one a connect makes.
String renderHysteriaDelayProbeConfigJson(
  XrayClientResult result, {
  required LocalProxy localProxy,
  CdnDial cdnDial = CdnDial.asGiven,
}) {
  return jsonEncode(<String, dynamic>{
    'nebulaHysteriaConfig': _hysteriaYaml(
      dialledAs(result, cdnDial),
      localProxy,
    ),
    'nebulaHysteriaPort': localProxy.port,
    'outbounds': <Map<String, dynamic>>[
      <String, dynamic>{
        'protocol': 'socks',
        'settings': <String, dynamic>{
          'address': '127.0.0.1',
          'port': localProxy.port,
          'user': localProxy.username,
          'pass': localProxy.password,
        },
      },
    ],
  });
}

/// WireGuard's probe, through Xray's own WireGuard client: the same key and
/// peer a connect would use, without raising the system tunnel.
String renderWireGuardDelayProbeConfigJson({
  required String privateKeyBase64,
  required WireGuardPeerResult peer,
  bool extraHelp = false,
}) {
  return jsonEncode(<String, dynamic>{
    'outbounds': <Map<String, dynamic>>[
      <String, dynamic>{
        'protocol': 'wireguard',
        'settings': <String, dynamic>{
          'secretKey': privateKeyBase64,
          'address': <String>['${peer.assignedAddress}/32'],
          'peers': <Map<String, dynamic>>[
            <String, dynamic>{
              'publicKey': peer.serverPublicKey,
              // A server that gave one ignores a handshake without it.
              'preSharedKey': ?peer.presharedKey,
              'endpoint': peer.publicEndpoint,
            },
          ],
        },
        // As a connect would.
        if (extraHelp) 'streamSettings': _wireGuardOpener,
      },
    ],
  });
}

/// Renders the full Xray-core client JSON config for a VLESS/Hysteria2 peer
/// -- `flutter_v2ray_client` passes this straight through to the native
/// Xray core with no config synthesis of its own (confirmed against its
/// `V2RayURL.fullConfiguration`, which always includes `inbounds`), so
/// unlike [renderWireGuardConfig] this has to include a local inbound too,
/// not just the outbound that actually reaches [result]'s server.
///
/// Covers every transport the manual picker can offer: XHTTP, gRPC,
/// WebSocket, and raw TCP are all VLESS outbounds differing only in
/// `streamSettings`; Hysteria2 is a wholly different outbound `protocol`
/// (Xray-core's own native `"hysteria"` support, confirmed present in the
/// v26.3.27 build this deployment runs), identified by the bearer `auth`
/// string rather than a VLESS `id`.
///
/// [blocksAds] blocks in two independent layers, because
/// either one alone leaks.
///
/// The `dns` module points at AdGuard's filtering resolver, which is the
/// mechanism the working ad-blocking config this was modeled on used, and
/// which `flutter_v2ray_client` also installs as the tunnel's own DNS server
/// (its V2rayVPNService reads `dns.servers` straight into
/// `VpnService.Builder.addDnsServer`). That covers anything which resolves
/// through the system -- and nothing which does not. A client doing
/// DNS-over-HTTPS never asks the tunnel's resolver at all; Chrome does this
/// by default, and plenty of apps ship hardcoded resolvers, so a DNS-only
/// build silently blocks far less than it appears to.
///
/// So the second layer routes on the domain Xray itself observes: `sniffing`
/// reads the real hostname out of the TLS handshake or HTTP request, and
/// anything matching [_adBlockDomains] is routed to a blackhole outbound.
/// That path cannot be bypassed by choosing a different resolver, because no
/// resolver is involved in it.
///
/// Deliberately an explicit domain list rather than Xray's `geosite:` rules:
/// those need geosite.dat alongside the binary, `flutter_v2ray_client` ships
/// no such asset, and a rule referencing a missing geo file fails config
/// load outright -- which would take the whole tunnel down rather than
/// degrade blocking.
///
/// [localProxy] locks the local SOCKS5 inbound that tun2socks dials; see
/// [LocalProxy] for why it has credentials and a port of its own.
///
/// [apiHosts] are the app's own API addresses. They always go through the
/// server, whatever the routing mode: sent straight out, on a network that
/// stalls them the tunnel worked while the account
/// and device list said "offline".
String renderXrayClientConfigJson(
  XrayClientResult result, {
  required LocalProxy localProxy,
  AdvancedSettings settings = AdvancedSettings.defaults,
  List<String> apiHosts = const <String>[],
  CdnDial cdnDial = CdnDial.asGiven,
  WarpIdentity? warpIdentity,
}) {
  result = dialledAs(result, cdnDial);
  // WARP inside Xray with the identity Aether registered (warp_xray.dart):
  // passed only where Xray can carry it (usesXrayWarp); without one, Aether
  // does as before.
  final bool xrayWarp =
      result.transport == kWarpTransport && warpIdentity != null;
  final bool hysteria = result.transport == 'hysteria';
  // Hysteria2 runs on its reference client, which neither routes nor reads
  // site names. So Xray sits in front of it, as the protocol test already
  // measures through it: the client listens on a port of its own and Xray's
  // proxy outbound dials it. Without it no rule applied to Hysteria2, and a
  // site asked for by IPv6 did not open on a server without IPv6.
  if (hysteria &&
      !blocksAds(result, settings) &&
      !_routes(result, settings) &&
      _sniffingFor(result, settings) == null) {
    return _renderHysteriaClientConfigJson(
      result,
      localProxy: localProxy,
      settings: settings,
    );
  }
  final Map<String, dynamic> config = <String, dynamic>{
    // Xray-core writes to Android's log under the `GoLog` tag, but only for
    // levels this block enables -- with no block at all it stays silent, and
    // a tunnel that fails to start looks identical to one that started fine.
    // That cost a long investigation: Hysteria2 reported connected, brought
    // `tun0` up, and sent nothing, and the core never said why because it had
    // never been asked to. `warning` is Xray's own default level; naming it
    // explicitly is what actually turns the output on.
    'log': logModuleFor(settings),
    // Read by the Android plugin: Hysteria2 and tun2socks log verbosely too.
    if (kDebugLogs) 'nebulaDebugLogs': true,
    // Both blocks together are what make the connect screen's byte counters
    // possible, and either alone is silently useless.
    //
    // Xray keeps no counters unless asked: with no `stats` block the core
    // records nothing, and with no `policy` naming the outbound counters the
    // stats object stays empty. The plugin then reads them by outbound tag
    // (`queryStats("proxy", "downlink")` in V2rayCoreManager), which is why
    // the outbound below is tagged `proxy` rather than left to Xray's
    // generated name. Miss any one of the three and every reading is zero --
    // which looks exactly like a tunnel nobody has used.
    'stats': <String, dynamic>{},
    'policy': <String, dynamic>{
      'system': <String, dynamic>{
        'statsOutboundUplink': true,
        'statsOutboundDownlink': true,
      },
    },
    // Always present, filtering or not. `flutter_v2ray_client` turns this into
    // the tunnel's own DNS servers (VpnService.Builder.addDnsServer), and when
    // it is absent it sets none at all -- which does not mean "no DNS", it
    // means Android falls back to the underlying network's resolver. Confirmed
    // against the real deployment: with no dns block the tunnel reported
    // `DnsAddresses: []` and a domain the local ISP forges resolved to its
    // injected address (10.10.34.x) rather than the real one, while traffic
    // itself was still going through the tunnel.
    //
    // That is not only a privacy leak -- the resolver seeing every domain
    // despite the VPN -- it defeats the tunnel outright for censored names,
    // because a forged answer sends the client to a blockpage address before
    // any tunnelled connection is attempted.
    'dns': dnsModuleFor(result, settings),
    'inbounds': <Map<String, dynamic>>[
      <String, dynamic>{
        'tag': 'socks-in',
        'listen': '127.0.0.1',
        'port': localProxy.port,
        'protocol': 'socks',
        'settings': _localSocksSettings(localProxy),
        // tun2socks hands Xray packets addressed by IP, so without this
        // there is no hostname for a routing rule to match on. Left at the
        // shipped behaviour by default -- on where a profile has rules to
        // feed, off where it has none, so nothing pays for a parse it
        // cannot use.
        'sniffing': ?_sniffingFor(result, settings),
      },
    ],
    'outbounds': <Map<String, dynamic>>[
      // First outbound is Xray's default route, so the real one stays first
      // and the blackhole is only ever reached by an explicit rule below.
      if (hysteria)
        _socksOutbound('proxy', hysteriaFrontPortFor(localProxy), localProxy)
      else if (xrayWarp)
        xrayWarpOutbound('proxy', settings.warp, warpIdentity)
      else if (result.transport == kWarpTransport)
        _aetherSocksOutbound(
          'proxy',
          leavesThroughPsiphon(result, settings)
              ? psiphonPortFor(warpPortFor(localProxy))
              : warpPortFor(localProxy),
          localProxy,
        )
      else
        _withWarpEntry(_serverOutbound(result, settings), result, settings),
      if (settings.fragment.enabled &&
          result.transport != kWarpTransport &&
          !result.ownDial &&
          !hysteria)
        fragmentOutbound(settings.fragment),
      if (reachesServerThroughWarp(result, settings))
        _aetherSocksOutbound(
          _warpEntryTag,
          warpPortFor(localProxy),
          localProxy,
        ),
      if (blocksAds(result, settings))
        <String, dynamic>{'tag': 'ad-block', 'protocol': 'blackhole'},
      if (routesAnythingDirect(result, settings))
        <String, dynamic>{'tag': 'direct', 'protocol': 'freedom'},
      if (_namesIpv6(result, settings))
        <String, dynamic>{
          'tag': _byNameTag,
          'protocol': 'loopback',
          'settings': <String, dynamic>{
            'inboundTag': _byNameTag,
            'sniffing': _namesIpv6Only,
          },
        },
      if (_hasRule(settings, RuleAction.block))
        <String, dynamic>{'tag': 'blocked', 'protocol': 'blackhole'},
      // Answers the device's DNS itself: see [_answersDeviceDns].
      if (_answersDeviceDns(result, settings))
        <String, dynamic>{'tag': 'dns-out', 'protocol': 'dns'},
      if (_answersDeviceDns(result, settings))
        <String, dynamic>{'tag': 'dns-tls-refused', 'protocol': 'blackhole'},
      if (result.dnsTunnel != null)
        <String, dynamic>{'tag': 'no-udp', 'protocol': 'blackhole'},
    ],
    if (blocksAds(result, settings) ||
        _routes(result, settings) ||
        _answersDeviceDns(result, settings))
      'routing': <String, dynamic>{
        // No 'IPIfNonMatch': it looked every new name up through the tunnel
        // before routing it, a round trip per site that on a slow route
        // made pages and apps start late and unevenly.
        // Iranian sites are matched by name (.ir and the known list) and
        // Iranian addresses when an app connects to one directly.
        'rules': _ipv6ByName(result, settings, <Map<String, dynamic>>[
          // On Android the device's lookups reach Xray as packets to the
          // tunnel's resolver: handed to Xray's DNS, which can fall back to
          // an Iranian resolver. The desktop TUN does this with its own
          // rule. Xray's own questions to those resolvers leave directly.
          if (_answersDeviceDns(result, settings))
            <String, dynamic>{
              'type': 'field',
              'inboundTag': <String>['socks-in'],
              'port': '53',
              'outboundTag': 'dns-out',
            },
          // Android asks a resolver that offers it over TLS instead, past
          // the rule above. Refused, it goes back to port 53. Only these
          // addresses: a private DNS server the person set in Android is
          // theirs, and Android does not fall back from it.
          if (_answersDeviceDns(result, settings))
            <String, dynamic>{
              'type': 'field',
              'inboundTag': <String>['socks-in'],
              'ip': _resolverAddresses(result, settings),
              'port': '853',
              'outboundTag': 'dns-tls-refused',
            },
          if (routesIranDirect(result, settings))
            <String, dynamic>{
              'type': 'field',
              'ip': <String>[ownResolver, ...iranFallbackResolvers],
              'port': '53',
              'outboundTag': 'direct',
            },
          // First, so no rule below can claim the app's own API, nor the one
          // host the app asks to see whether the connection works: sent out
          // directly, a dead tunnel would read as protected, and blocked, a
          // good one as dead.
          if (_routes(result, settings))
            <String, dynamic>{
              'type': 'field',
              'outboundTag': 'proxy',
              'domain': <String>[
                for (final String h in <String>[...apiHosts, trafficCheckHost])
                  'full:$h',
              ],
            },
          // A rule for a range of ports must not take name lookups with it.
          // Where Xray answers them itself they never get this far.
          if (TrafficRule.listOf(settings)
              .any((TrafficRule r) => r.ports != null))
            <String, dynamic>{
              'type': 'field',
              'port': '53',
              'network': result.dnsTunnel == null ? 'tcp,udp' : 'udp',
              'outboundTag': result.dnsTunnel == null ? 'proxy' : 'no-udp',
            },
          if (blocksAds(result, settings))
            <String, dynamic>{
              'type': 'field',
              'outboundTag': 'ad-block',
              'domain': _adBlockDomains,
            },
          // The person's own rules, one each and in their order: the first
          // that matches wins. After the ad block, so an ad served from a
          // listed site is still dropped; before everything else.
          for (final TrafficRule rule in TrafficRule.listOf(settings))
            // A service is up to two rules: Xray wants a match on every field
            // of one, and it is known by name or by address.
            for (final bool byAddress in <bool>[
              false,
              if (rule.service?.addresses.isNotEmpty ?? false) true,
            ])
              <String, dynamic>{
                'type': 'field',
                'outboundTag': switch (rule.action) {
                  RuleAction.direct => 'direct',
                  RuleAction.vpn => 'proxy',
                  RuleAction.block => 'blocked',
                },
                if (rule.service case final RuleService service)
                  if (byAddress)
                    'ip': service.addresses
                  else
                    'domain': <String>[
                      for (final String d in service.domains) 'domain:$d',
                    ]
                else if (rule.ports case final String ports)
                  'port': ports
                else if (rule.isAddress)
                  'ip': <String>[rule.target]
                else if (rule.target == TrafficRule.torrents)
                  'protocol': <String>['bittorrent']
                else if (rule.target == TrafficRule.quic) ...<String, dynamic>{
                  'network': 'udp',
                  'port': '443',
                } else
                  // An ending (`.org`) without its dot: `domain:` matches the
                  // name and everything under it.
                  'domain': <String>[
                    'domain:${rule.target.replaceFirst(RegExp(r'^\.'), '')}',
                  ],
                // A pasted DNS tunnel carries no UDP: left to the rule below.
                if (rule.action == RuleAction.vpn && result.dnsTunnel != null)
                  'network': 'tcp',
              },
          if (routesIranDirect(result, settings)) ...<Map<String, dynamic>>[
            <String, dynamic>{
              'type': 'field',
              'outboundTag': 'direct',
              'domain': <String>['domain:ir', 'geosite:category-ir'],
            },
            <String, dynamic>{
              'type': 'field',
              'outboundTag': 'direct',
              'ip': <String>['geoip:ir'],
            },
          ],
          // A pasted DNS tunnel carries no UDP. Dropped at once, apps go back
          // to TCP; sent into it, each would wait for its own timeout.
          if (result.dnsTunnel != null)
            <String, dynamic>{
              'type': 'field',
              'outboundTag': 'no-udp',
              'network': 'udp',
              if (routesSanctionsOnly(result, settings))
                'domain': sanctionedDomains,
            },
          // Blocked ads first, so an ad served from a listed domain is still
          // dropped. Then the services that need a foreign address, then
          // DNS -- through the server as well, so name lookups keep working
          // and stay private however the local network treats port 53 --
          // and last everything else, straight out. Without that final rule
          // Xray would send unmatched traffic to its first outbound, which
          // is the server: the opposite of the mode.
          if (routesSanctionsOnly(result, settings)) ...<Map<String, dynamic>>[
            <String, dynamic>{
              'type': 'field',
              'outboundTag': 'proxy',
              'domain': sanctionedDomains,
            },
            <String, dynamic>{
              'type': 'field',
              'outboundTag': 'proxy',
              'port': '53',
            },
            <String, dynamic>{
              'type': 'field',
              'outboundTag': 'direct',
              'network': 'tcp,udp',
            },
          ],
        ]),
      },
  };
  if (hysteria) {
    // Read by the plugin and the desktop runtimes: the client is started
    // first, on its own port, and Xray once that port accepts.
    config['nebulaHysteriaConfig'] = _hysteriaYaml(
      result,
      LocalProxy(
        port: hysteriaFrontPortFor(localProxy),
        username: localProxy.username,
        password: localProxy.password,
      ),
    );
    config['nebulaHysteriaFront'] = hysteriaFrontPortFor(localProxy);
  }
  if ((result.transport == kWarpTransport && !xrayWarp) ||
      reachesServerThroughWarp(result, settings)) {
    final bool psiphon = leavesThroughPsiphon(result, settings);
    if (psiphon) {
      // Psiphon reaches no IPv6 address (refused at once, measured): apps
      // trying a site's IPv6 first got nothing, and the traffic watch took
      // the tunnel down within a minute. Answered IPv4 only, they use that.
      config['dns'] = <String, dynamic>{
        ...config['dns'] as Map<String, dynamic>,
        'queryStrategy': 'UseIPv4',
      };
    }
    config['nebulaAether'] = <String, dynamic>{
      'args': aetherArguments(
        settings.warp,
        warpPortFor(localProxy),
        psiphon: psiphon,
        account: localProxy,
      ),
      'port': warpPortFor(localProxy),
      'ready': aetherReadyLine(warpPortFor(localProxy), psiphon: psiphon),
      // Seconds to wait for it to serve (Android reads this).
      'readyWithin': aetherReadyWithin(
        aetherArguments(
          settings.warp,
          warpPortFor(localProxy),
          psiphon: psiphon,
        ),
      ).inSeconds,
    };
  }
  return jsonEncode(_withCdnRoute(config, result, settings, cdnDial));
}

/// [config] with its server reached the way a CDN route is: in [cdnDial]'s
/// shape, at a clean Cloudflare address if one was chosen for this very
/// route. The tunnel dials that address, while TLS and the Host header keep
/// the route's name. Only the CDN transports go through Cloudflare.
Map<String, dynamic> _withCdnRoute(
  Map<String, dynamic> config,
  XrayClientResult result,
  AdvancedSettings settings,
  CdnDial cdnDial,
) {
  final String? cleanIp = settings.cleanIpHost == result.serverAddress
      ? settings.cleanIp
      : null;
  if (cdnDial != CdnDial.asGiven &&
      cdnDial != CdnDial.serverIpv6 &&
      isCloudflareRoute(result)) {
    return windowsXrayPinnedUpstream(
      withCdnDial(config, result.transport, cdnDial),
      result.serverAddress,
      cdnDial == CdnDial.ipv6 ? kCloudflareIpv6 : cleanIp ?? kFfCleanIp,
    );
  }
  if (cleanIp != null && cdnTransports.contains(result.transport)) {
    return windowsXrayPinnedUpstream(config, result.serverAddress, cleanIp);
  }
  return config;
}

/// What [dial] connects to: the server itself for [CdnDial.direct], its IPv6
/// address for [CdnDial.serverIpv6], else the address [result] was handed out
/// with.
XrayClientResult dialledAs(XrayClientResult result, CdnDial dial) {
  switch (dial) {
    case CdnDial.direct:
      return result.directly;
    case CdnDial.serverIpv6:
      final XrayClientResult first = firstRouteOf(result);
      final String? ip = serverIpv6Addresses[first.serverAddress];
      return ip == null ? first : first.atAddress(ip);
    case CdnDial.asGiven || CdnDial.plain || CdnDial.ff || CdnDial.ipv6:
      return result;
  }
}

/// [result] by the route its administrator put first.
XrayClientResult firstRouteOf(XrayClientResult result) =>
    result.direct?.first ?? false ? result.directly : result;

/// The IPv6 address of each server's name, looked up before a connection or a
/// test when IPv6 is preferred.
final Map<String, String> serverIpv6Addresses = <String, String>{};

/// How a server that is also behind a CDN is dialled: at its own address, or
/// through the CDN in one of several shapes. The firewalls in front of
/// Iran's two mobile operators each let a different shape through, and which
/// one a network uses changes (a Hamrah-e-Avval SIM can sit behind the
/// mobile firewall), so the app tries them in turn and remembers the one
/// that carried traffic.
enum CdnDial {
  /// The server's own address. First on a network not met before, unless the
  /// administrator put the CDN first: nothing in between to fail or to slow
  /// it down.
  direct,

  /// As the server hands it out: Encrypted Client Hello. Iran stopped
  /// answering `cloudflare-ech.com`, ECH's public name, on 2026-10-21.
  asGiven,

  /// No ECH, a plain Chrome hello and the transport's ALPN, through a clean
  /// address: on some Iranian home lines this gets partly through (1 request
  /// in 4, and whole downloads) when nothing else through Cloudflare does.
  plain,

  /// The "F&F" shape reported to pass a mobile firewall: a clean
  /// Cloudflare address, the TLS hello split with a zero-length first piece
  /// (PattNG's "tlshello-0-len" finalMask), the `unsafe` fingerprint with
  /// Python's cipher order ("semi-python"), and the transport's own ALPN.
  ff,

  /// The shape reported to pass Hamrah-e-Avval's firewall, which blocks by
  /// list rather than by allow-list on IPv6: Cloudflare's IPv6 edge with a
  /// plain Chrome hello. Only for a device that has IPv6 at all.
  ipv6,

  /// The server's own IPv6 address, whatever kind of server it is: ahead of
  /// every other one when the person prefers IPv6, and never tried otherwise.
  serverIpv6,
}

/// The dials to try, the one that worked last time first.
/// [cloudflare] is false for a CDN whose edge the other shapes do not fit.
/// Without [directFirst] the direct route follows the CDN as handed out,
/// ahead of its other shapes: a backup is no use behind four failed dials.
List<CdnDial> cdnDialOrder({
  CdnDial? lastWorked,
  required bool hasIpv6,
  bool hasDirect = false,
  bool directFirst = true,
  bool cloudflare = true,
}) {
  final List<CdnDial> order = <CdnDial>[
    ?lastWorked,
    if (!directFirst && lastWorked != CdnDial.asGiven) CdnDial.asGiven,
    for (final CdnDial dial in CdnDial.values)
      if (dial != lastWorked && (directFirst || dial != CdnDial.asGiven)) dial,
  ];
  return <CdnDial>[
    for (final CdnDial dial in order)
      if (switch (dial) {
        CdnDial.direct => hasDirect,
        CdnDial.asGiven => true,
        CdnDial.plain || CdnDial.ff => cloudflare,
        CdnDial.ipv6 => cloudflare && hasIpv6,
        CdnDial.serverIpv6 => false,
      })
        dial,
  ];
}

/// A tunnel the server routed through Cloudflare: it hands those out with an
/// ECH key, and a free relay is a `workers.dev` name. Another CDN's
/// name is neither, and keeps its own dial.
bool isCloudflareRoute(XrayClientResult result) =>
    cdnTransports.contains(result.transport) &&
    (result.echConfigList != null ||
        result.sni.toLowerCase().endsWith('.workers.dev'));

/// A clean Cloudflare edge address, used when none was chosen in Settings.
const String kFfCleanIp = '188.114.98.0';

/// One of Cloudflare's IPv6 edge addresses.
const String kCloudflareIpv6 = '2a06:98c1:3101::6812:202f';

/// Python's first TLS 1.2 suites in Python's order, as Go names them (PattNG's
/// "semi-python" preset; see [CdnDial.ff]).
const String kSemiPythonCipherSuites =
    'TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384:'
    'TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384:'
    'TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256:'
    'TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256:'
    'TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256:'
    'TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256:'
    'TLS_ECDHE_ECDSA_WITH_AES_256_CBC_SHA:'
    'TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA:'
    'TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA256:'
    'TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA256';

/// The proxy outbound redone for [dial]: no ECH, the dial's hello, and the
/// ALPN Cloudflare expects for this transport (HTTP/1.1 for the WebSocket
/// upgrade, HTTP/2 for gRPC, either for XHTTP).
@visibleForTesting
Map<String, dynamic> withCdnDial(
  Map<String, dynamic> config,
  String transport,
  CdnDial dial,
) {
  final List<String> alpn = switch (transport) {
    'websocket' => <String>['http/1.1'],
    'grpc' => <String>['h2'],
    _ => <String>['h2', 'http/1.1'],
  };
  return <String, dynamic>{
    ...config,
    'outbounds': <dynamic>[
      for (final dynamic outbound in config['outbounds'] as List<dynamic>)
        if (outbound is Map<String, dynamic> && outbound['tag'] == 'proxy')
          _dialled(outbound, alpn, dial)
        else
          outbound,
    ],
  };
}

Map<String, dynamic> _dialled(
  Map<String, dynamic> outbound,
  List<String> alpn,
  CdnDial dial,
) {
  final Map<String, dynamic> stream =
      outbound['streamSettings'] as Map<String, dynamic>;
  final Map<String, dynamic> tls = <String, dynamic>{
    ...stream['tlsSettings'] as Map<String, dynamic>,
  }..remove('echConfigList');
  final bool ff = dial == CdnDial.ff;
  return <String, dynamic>{
    ...outbound,
    'streamSettings': <String, dynamic>{
      ...stream,
      'tlsSettings': <String, dynamic>{
        ...tls,
        'fingerprint': ff ? 'unsafe' : 'chrome',
        'alpn': alpn,
        if (ff) 'cipherSuites': kSemiPythonCipherSuites,
      },
      if (ff)
        'finalmask': <String, dynamic>{
          'tcp': <Map<String, dynamic>>[
            <String, dynamic>{
              'type': 'fragment',
              'settings': <String, dynamic>{
                'packets': 'tlshello',
                'lengths': <String>['0', '104', '1'],
                'delays': <String>['0'],
                'maxSplit': '0',
              },
            },
            <String, dynamic>{
              'type': 'fragment',
              'settings': <String, dynamic>{
                'packets': '1-1',
                'lengths': <String>['114', '1'],
                'delays': <String>['1'],
                'maxSplit': '11',
              },
            },
          ],
        },
    },
  };
}

/// Hysteria2 does not run on Xray-core, so this renders a config for the
/// reference implementation instead -- which the Android side runs as a child
/// process, exposing SOCKS5 on the same local port tun2socks already dials.
///
/// Xray accepts Salamander obfuscation and silently discards it: a client
/// offering a deliberately wrong password authenticates successfully, so a
/// server configured for obfuscation has none, and a client applying real
/// Salamander cannot reach one that does. Measured against the live server;
/// see docs/adr/0003.
///
/// The YAML is carried inside a JSON envelope because the Android plugin
/// parses that JSON for the tunnel's DNS servers, its local SOCKS port and the
/// notification text. Keeping the envelope means none of that has to change.
String _renderHysteriaClientConfigJson(
  XrayClientResult result, {
  required LocalProxy localProxy,
  AdvancedSettings settings = AdvancedSettings.defaults,
}) {
  final Map<String, dynamic> envelope = <String, dynamic>{
    'nebulaHysteriaConfig': _hysteriaYaml(result, localProxy),
    // Read by the plugin into VpnService.Builder.addDnsServer. Absent, Android
    // falls back to the underlying network's resolver -- which on the network
    // this exists to serve forges answers, sending a client to a blockpage
    // address before any tunnelled connection is attempted.
    'dns': dnsModuleFor(result, settings),
    // Read by the Android plugin: Hysteria2 and tun2socks log verbosely too.
    if (kDebugLogs) 'nebulaDebugLogs': true,
    // The port tun2socks dials, and therefore the port the child process must
    // listen on. The two are kept in step by both reading [localProxy].
    'inbounds': <Map<String, dynamic>>[
      <String, dynamic>{
        'tag': 'socks-in',
        'listen': '127.0.0.1',
        'port': localProxy.port,
        'protocol': 'socks',
        // Never served by Xray on this path, but read by the plugin: it is
        // where tun2socks learns the credentials the child process demands.
        'settings': _localSocksSettings(localProxy),
      },
    ],
    // Never started -- Xray is not running in this mode. Present because the
    // plugin's notification parser reads the server address and port from
    // here, and throws if the shape is missing.
    'outbounds': <Map<String, dynamic>>[
      <String, dynamic>{
        'protocol': 'hysteria',
        'settings': <String, dynamic>{
          'address': result.serverAddress,
          'port': result.port,
        },
      },
    ],
  };
  return jsonEncode(envelope);
}

/// [value] as a quoted YAML scalar. These fields can come from a pasted link
/// or a subscription: a newline in one added keys of its author's choosing,
/// such as `insecure: true` or another listener.
String _yamlString(String value) {
  if (value.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
    throw const FormatException('control character in a tunnel setting');
  }
  return '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
}

String _hysteriaYaml(XrayClientResult result, LocalProxy localProxy) {
  final StringBuffer buffer = StringBuffer()
    // With hopping, the server's own port and its range: the client
    // starts on one and moves every 30 s, so a block on one port does not
    // end the connection.
    ..writeln(
      'server: ${_yamlString('${bracketed(result.serverAddress)}:${result.port}'
      '${result.portHop == null ? '' : ',${result.portHop}'}')}',
    )
    // A pasted link's is used as given, one password or user:pass. On a
    // server of ours the client UUID is the whole credential: its userpass
    // map holds it as both username and password.
    ..writeln(
      'auth: ${_yamlString(result.clientId == 'imported' ? result.uuid : '${result.uuid}:${result.uuid}')}',
    )
    ..writeln('tls:')
    ..writeln('  sni: ${_yamlString(result.sni)}')
    // Verification stays on: the server presents a real certificate for this
    // name, so accepting any certificate here would give up the only thing
    // stopping an interceptor from impersonating it.
    ..writeln('  insecure: false');
  final String? obfsPassword = result.obfsPassword;
  if (obfsPassword != null && result.obfsType == 'gecko') {
    final List<String>? size = result.obfsPacketSize?.split('-');
    buffer
      ..writeln('obfs:')
      ..writeln('  type: gecko')
      ..writeln('  gecko:')
      ..writeln('    password: ${_yamlString(obfsPassword)}');
    if (size != null && size.length == 2) {
      buffer
        ..writeln('    minPacketSize: ${int.parse(size[0])}')
        ..writeln('    maxPacketSize: ${int.parse(size[1])}');
    }
  } else if (obfsPassword != null) {
    buffer
      ..writeln('obfs:')
      ..writeln('  type: salamander')
      ..writeln('  salamander:')
      ..writeln('    password: ${_yamlString(obfsPassword)}');
  }
  if (result.portHop != null) {
    buffer
      ..writeln('transport:')
      ..writeln('  udp:')
      ..writeln('    hopInterval: 30s');
  }
  buffer
    ..writeln('socks5:')
    ..writeln('  listen: 127.0.0.1:${localProxy.port}')
    // Quoted: an all-digit value would otherwise be read as a number.
    ..writeln('  username: "${localProxy.username}"')
    ..writeln('  password: "${localProxy.password}"');
  return buffer.toString();
}

/// The local SOCKS5 inbound's settings, the same on both engines.
///
/// Password authentication, never `noauth`: loopback is reachable by every
/// app on the phone. The plugin reads these back out of the config to start
/// tun2socks with them.
Map<String, dynamic> _localSocksSettings(LocalProxy localProxy) {
  return <String, dynamic>{
    'auth': 'password',
    'accounts': <Map<String, dynamic>>[
      <String, dynamic>{
        'user': localProxy.username,
        'pass': localProxy.password,
      },
    ],
    'udp': true,
  };
}

/// Ad-serving and mobile-ad-SDK domains routed to the blackhole outbound.
///
/// `domain:` matches the name and every subdomain, so one entry covers the
/// per-region and per-shard hostnames these networks actually serve from.
///
/// Deliberately excludes anything an app needs to function rather than to
/// monetize -- the failure mode of over-blocking here is not a missing
/// banner, it is an app that hangs on a request that never completes.
///
/// Also deliberately excludes pure analytics (google-analytics.com,
/// scorecardresearch.com and the like), which was a mistake worth undoing:
/// blocking them removes no advertising at all, while being precisely what
/// anti-adblock scripts probe for. They cost real availability -- sites
/// refusing to load until the "blocker" is off -- to buy nothing a user
/// would notice. Blocking here stays scoped to domains that actually serve
/// ads.
const List<String> _adBlockDomains = <String>[
  'domain:doubleclick.net',
  'domain:googlesyndication.com',
  'domain:googleadservices.com',
  'domain:adservice.google.com',
  'domain:amazon-adsystem.com',
  'domain:adnxs.com',
  'domain:adsrvr.org',
  'domain:criteo.com',
  'domain:criteo.net',
  'domain:pubmatic.com',
  'domain:rubiconproject.com',
  'domain:openx.net',
  'domain:casalemedia.com',
  'domain:smartadserver.com',
  'domain:taboola.com',
  'domain:outbrain.com',
  'domain:moatads.com',
  'domain:adcolony.com',
  'domain:applovin.com',
  'domain:mopub.com',
  'domain:inmobi.com',
  'domain:chartboost.com',
  'domain:vungle.com',
  'domain:startappservice.com',
  'domain:flurry.com',
  'domain:unityads.unity3d.com',
  'domain:ads-twitter.com',
  'domain:media.net',
  'domain:adform.net',
  'domain:bidswitch.net',
  'domain:3lift.com',
  'domain:indexww.com',
  'domain:sharethrough.com',
  'domain:teads.tv',
  'domain:yieldmo.com',
  'domain:lijit.com',
  'domain:mgid.com',
  'domain:revcontent.com',
  'domain:serving-sys.com',
  'domain:propellerads.com',
  'domain:popads.net',
  'domain:adcash.com',
  'domain:exoclick.com',
  'domain:tapjoy.com',
  'domain:supersonicads.com',
  'domain:mintegral.com',
  'domain:pangleglobal.com',
  'domain:adfox.ru',
  'domain:an.yandex.ru',
  'domain:yandexadexchange.net',
];

/// Same resolver (and same provider) as provisioning/service.py's
/// `_AD_BLOCK_DNS_SERVER` for WireGuard -- AdGuard DNS's default filtering
/// blocks ads, trackers, and known malware/phishing domains at resolution
/// time.
/// IPv4 only, deliberately -- see [_plainResolver] for why.
/// AdGuard's filtering resolver; WireGuard uses it too when ads are blocked.
const String adBlockResolver = '94.140.14.14';

/// AdGuard's explicitly non-filtering resolver, for profiles that are not
/// ad-blocking.
///
/// Deliberately still a declared resolver rather than none: leaving it unset
/// hands DNS to whatever network the device is on, which on a hostile one
/// means the operator both observes and forges it. Deliberately the same
/// provider as the ad-block resolver above so the only difference between the
/// two profiles is filtering, and deliberately their *non-filtering* endpoint
/// rather than a general public resolver, so a plain profile is genuinely
/// unfiltered instead of quietly inheriting somebody's blocklist.
/// IPv4 only. Under badvpn's tun2socks, which carried no IPv6, an IPv6
/// resolver sent lookups into a tunnel that dropped them (measured on a
/// phone: the VPN's `ValidatedPrivateDnsAddresses` listed only the v4 one,
/// every lookup paying for the attempt). hev-socks5-tunnel does carry IPv6
/// -- IPv6 traffic leaves at the server's address -- and
/// the resolver is reached over the tunnel either way; nothing is gained by
/// adding a v6 address here.
const String _plainResolver = '94.140.14.140';

/// For Cloudflare WARP: Cloudflare's own resolver.
///
/// AdGuard's, both of them, stop answering WARP's shared exit addresses for
/// minutes at a time (measured on a phone: nothing for over a minute while
/// 1.1.1.1, 8.8.8.8 and 9.9.9.9 answered every question), and a tunnel whose
/// only resolver is silent opens nothing new and is turned off. With the ad
/// block on, its routing rules still apply.
const Map<String, dynamic> _warpDnsModule = <String, dynamic>{
  'servers': <String>['1.1.1.1'],
};

Map<String, dynamic> _vlessStreamSettings(
  XrayClientResult result,
  AdvancedSettings settings,
) {
  final Map<String, dynamic> streamSettings = <String, dynamic>{
    'network': result.transport,
    'security': result.transportSecurity,
  };
  // What the link itself says about its transport; checked when it was read.
  final Map<String, dynamic> own = switch (result.linkExtras) {
    null => const <String, dynamic>{},
    final String json => jsonDecode(json) as Map<String, dynamic>,
  };
  switch (result.transport) {
    case 'xhttp':
      streamSettings['xhttpSettings'] = <String, dynamic>{
        'path': result.path,
        // Only with the switch on: otherwise the engine's own XHTTP.
        // In pieces, each its own request: one stream for the whole upload,
        // the engine's choice under REALITY, stays on the connection it
        // started on. A server elsewhere may take only that one, so a link
        // added by hand keeps it.
        if (settings.extraHelp &&
            (result.clientId != 'imported' ||
                result.transportSecurity != 'reality'))
          'mode': 'packet-up',
        // Some networks slow a connection's uploads to a crawl once it is
        // about 16 s old, unless it sent much before then; a new one is
        // fast. So requests move to a new one in time. The other two are the
        // engine's own defaults, which it drops when any of them is set.
        if (settings.extraHelp)
          'xmux': <String, dynamic>{
            'maxConnections': 3,
            'hMaxRequestTimes': '600-900',
            'hMaxReusableSecs': '8-12',
          },
        // Last: the server was set up for these.
        ...?(own['xhttp'] as Map<String, dynamic>?),
        'host': ?own['host'],
      };
    case 'grpc':
      streamSettings['grpcSettings'] = <String, dynamic>{
        'serviceName': result.serviceName,
        'authority': ?own['host'],
        'multiMode': ?own['multiMode'],
      };
    case 'websocket':
      streamSettings['wsSettings'] = <String, dynamic>{
        'path': result.path,
        // Without TLS the Host header is the only name the server sees:
        // an imported link reaching a fronted server by its address.
        if (result.transportSecurity == 'none' &&
            result.sni != result.serverAddress)
          'host': result.sni
        else
          'host': ?own['host'],
      };
    case 'raw' when result.httpDisguise:
      streamSettings['tcpSettings'] = <String, dynamic>{
        'header': <String, dynamic>{
          'type': 'http',
          'request': <String, dynamic>{
            'path': <String>[result.path ?? '/'],
            'headers': <String, dynamic>{
              'Host': <String>['${own['host'] ?? result.sni}'],
            },
          },
        },
      };
    // Plain 'raw' needs no per-transport settings block at all.
  }
  if (result.transportSecurity == 'reality') {
    // REALITY presents another site's certificate and proves the server by
    // its key instead; there is no certificate of its own to check.
    streamSettings['realitySettings'] = <String, dynamic>{
      'serverName': result.sni,
      'fingerprint': result.fingerprint ?? 'chrome',
      'publicKey': result.realityPublicKey,
      'shortId': result.realityShortId ?? '',
      'spiderX': '',
    };
  }
  // Only TLS profiles carry a TLS server name -- an unencrypted transport
  // (transportSecurity == 'none', XHTTP's nginx-fronted case) has nothing
  // for tlsSettings to configure.
  if (result.transportSecurity == 'tls') {
    final String? ca = result.caCertificate;
    streamSettings['tlsSettings'] = <String, dynamic>{
      'serverName': result.sni,
      // An installation with its own CA (reached by IP) sends it, and the
      // tunnel is verified against it, as the API is. Without it Xray checks
      // only the system's roots, the handshake fails, and the app says
      // Protected while nothing moves -- seen on a phone against such an
      // install. Verification stays on either way.
      //
      // And against it alone: disableSystemRoot stops Xray also accepting
      // any publicly trusted certificate for this address, so the tunnel
      // trusts exactly what pairing pinned -- as the API client does.
      // What the network sees: Chrome's handshake rather than Xray's
      // default one, which DPI can single out. Not for an installation with
      // its own CA, reached by address on a network of its own, where there
      // is nobody to hide from.
      if (ca == null) 'fingerprint': result.fingerprint ?? 'chrome',
      'alpn': ?own['alpn'],
      if (echConfigListFor(result) case final String ech) 'echConfigList': ech,
      if (ca != null) ...<String, dynamic>{
        'disableSystemRoot': true,
        'certificates': <Map<String, dynamic>>[
          <String, dynamic>{
            'usage': 'verify',
            'certificate': const LineSplitter().convert(ca.trim()),
          },
        ],
      },
    };
  }
  // The link's own mask (its `fm`), as given; checked when it was read.
  if (result.finalMask case final String mask) {
    streamSettings['finalmask'] = jsonDecode(mask);
  }
  return streamSettings;
}

/// Encrypted Client Hello for a tunnel through Cloudflare, or null.
///
/// From Iran, on home lines and on Hamrah-e-Avval mobile data: WebSocket, XHTTP and gRPC through Cloudflare -- a free
/// relay on `workers.dev` too -- carried nothing over HTTPS without it and
/// everything with it, and the hello written in pieces that got a relay
/// through on 2026-10-02 no longer did. With ECH the name the network sees is
/// Cloudflare's shared `cloudflare-ech.com`, not the route's own.
///
/// The server says so for its CDN route ([XrayClientResult.echConfigList]);
/// a free relay is known by its name.
///
/// Its lookup server is the one that answered at the last check
/// ([refreshEchServer]), when the route asked for one of ours.
String? echConfigListFor(XrayClientResult result) {
  final String? ech =
      result.echConfigList ??
      (result.sni.toLowerCase().endsWith('.workers.dev')
          ? kCloudflareEch
          : null);
  return ech == null ? null : withWorkingEchServer(ech);
}

/// Cloudflare's ECH key, looked up under its public name through 1.1.1.1.
const String kCloudflareEch = 'cloudflare-ech.com+udp://1.1.1.1';

Map<String, dynamic> _vlessOutbound(
  XrayClientResult result,
  AdvancedSettings settings,
) {
  return <String, dynamic>{
    // The name the plugin queries counters under. Not cosmetic: an untagged
    // outbound gets a generated name, `queryStats("proxy", ...)` matches
    // nothing, and the screen reads zero forever.
    'tag': 'proxy',
    'protocol': result.protocol,
    // Flat on `settings`: Xray-core after 26.11.9 refuses the nested
    // `vnext` / `servers` lists (XTLS/Xray-core#7505), and 26.11.9 already
    // reads this form.
    'settings': <String, dynamic>{
      'address': result.serverAddress,
      'port': result.port,
      ...switch (result.protocol) {
        'trojan' => <String, dynamic>{'password': result.password},
        'shadowsocks' => <String, dynamic>{
          'method': result.method,
          'password': result.password,
        },
        'vmess' => <String, dynamic>{'id': result.uuid, 'security': 'auto'},
        _ => <String, dynamic>{
          'id': result.uuid,
          'encryption': result.encryption ?? 'none',
          'flow': ?result.flow,
        },
      },
    },
    'streamSettings': _vlessStreamSettings(result, settings),
  };
}

/// The resolvers the tunnel declares.
///
/// A chosen list wins over the profile's own, because somebody who typed a
/// resolver in did so to override exactly this. With nothing chosen the
/// shipped behaviour stands: AdGuard's filtering resolver for an ad-block
/// profile, its non-filtering one otherwise, and Cloudflare's over WARP.
///
/// Never empty either way. `flutter_v2ray_client` turns this block into the
/// tunnel's own DNS servers, and an absent one does not mean "no DNS" -- it
/// means Android falls back to the underlying network's resolver, which on
/// the networks this app exists for both observes and forges it.
Map<String, dynamic> dnsModuleFor(
  XrayClientResult result,
  AdvancedSettings settings,
) {
  final Map<String, dynamic> module = _resolverModuleFor(result, settings);
  // Xray's WireGuard client looks its server's name up here, and every
  // resolver here is asked through the tunnel that name is needed for: this
  // one name goes to the system's.
  final bool ownName =
      result.protocol == kOwnWireGuard &&
      InternetAddress.tryParse(result.serverAddress) == null;
  final bool overTcp = _asksDnsOverTcp(result, settings);
  if (!routesIranDirect(result, settings) && !ownName && !overTcp) {
    return module;
  }
  return <String, dynamic>{
    ...module,
    'servers': <Object>[
      if (ownName)
        <String, dynamic>{
          'address': 'localhost',
          'domains': <String>['full:${result.serverAddress}'],
          'skipFallback': true,
          // Any address; it also keeps the platforms from taking this entry
          // for one of the tunnel's own resolvers.
          'expectIPs': <String>['0.0.0.0/0', '::/0'],
        },
      if (overTcp)
        for (final String ip in _resolverAddresses(result, settings))
          // As a map, which the platforms do not take for a resolver of the
          // device's own.
          <String, dynamic>{'address': 'tcp://$ip'},
      // Still listed after those: the platforms take the device's resolvers
      // from here, and Xray asks them when TCP gets no answer.
      ...(module['servers'] as List<dynamic>).cast<Object>(),
      // The sites that skip the VPN are looked up where they are opened: on
      // the person's own network, and first. No other name goes there
      // (`skipFallback`), and what it answers has to be an Iranian address.
      // Where it is silent, the ones above and below are asked a second later.
      if (routesIranDirect(result, settings))
        <String, dynamic>{
          'address': ownResolver,
          'port': 53,
          'domains': <String>['domain:ir', 'geosite:category-ir'],
          'skipFallback': true,
          'timeoutMs': 1000,
          'expectIPs': <String>['geoip:ir'],
          'queryStrategy': 'UseIPv4',
        },
      if (routesIranDirect(result, settings))
        for (final String ip in iranFallbackResolvers)
          <String, dynamic>{
            'address': ip,
            'port': 53,
            // Only Iranian answers count: a foreign or forged one (a
            // blockpage) is dropped, never cached. Measured with 26.11.9.
            'expectIPs': <String>['geoip:ir'],
            // No AAAA questions: without this every foreign name with no IPv6
            // address was also asked here, over the open network.
            'queryStrategy': 'UseIPv4',
          },
    ],
  };
}

Map<String, dynamic> _resolverModuleFor(
  XrayClientResult result,
  AdvancedSettings settings,
) {
  // Checked when typed; one kept by an older version was not.
  final List<String> chosen = settings.dnsServers
      .where(isIpv4)
      .toList(growable: false);
  if (chosen.isNotEmpty) {
    return _ipv4AnswersOnly(chosen);
  }
  // Falling through to the profile's own resolver rather than returning an
  // empty list: no resolver at all does not mean "no DNS", it means the
  // network's own, which on the networks this app exists for both observes
  // and forges it. That is the worse outcome of the two, so a list that was
  // entirely IPv6 is treated as no choice rather than as a choice of nothing.
  // Through Psiphon the exit is Psiphon's, not Cloudflare's.
  if (result.transport == kWarpTransport &&
      !leavesThroughPsiphon(result, settings)) {
    // With the ad block on, Cloudflare's own filter: it leaves out most known
    // phishing sites (67 of 92 tried), as the resolver of other protocols does.
    if (blocksAds(result, settings)) {
      return _ipv4AnswersOnly(const <String>['1.1.1.2']);
    }
    return routesAnythingDirect(result, settings)
        ? _ipv4AnswersOnly(const <String>['1.1.1.1'])
        : _warpDnsModule;
  }
  if (blocksAds(result, settings)) {
    return _ipv4AnswersOnly(const <String>[adBlockResolver]);
  }
  // Then the deployment's own choice, made by its operator at install. The
  // built-in resolver is only for a server too old to say.
  final List<String> deployment = result.clientDns
      .where((String server) => !_isIpv6Literal(server))
      .toList(growable: false);
  // Somebody else's server: nothing says it answers without IPv6 addresses.
  // Nor may it answer with them when a site leaves directly: this device's
  // own network often has no IPv6, and the site then did not open.
  if (deployment.isNotEmpty &&
      (result.protocol == kOwnWireGuard ||
          routesAnythingDirect(result, settings))) {
    return _ipv4AnswersOnly(deployment);
  }
  return deployment.isNotEmpty
      ? <String, dynamic>{'servers': deployment}
      : _ipv4AnswersOnly(const <String>[_plainResolver]);
}

/// A resolver that is not the server's own, asked for IPv4 addresses only.
///
/// The installer keeps IPv6 answers out of a server's resolver when that
/// server has no IPv6. Any other resolver gives them regardless, and apps try
/// IPv6 first: the proxy accepts the connection on the phone, the server
/// cannot make it, and sites with both addresses do not open. The app cannot
/// know what the exit reaches, and every exit reaches IPv4.
///
/// Not cached: the device caches its own answers, and the check that DNS
/// still works through the tunnel must not be answered from memory.
Map<String, dynamic> _ipv4AnswersOnly(List<String> servers) =>
    <String, dynamic>{
      'servers': servers,
      'queryStrategy': 'UseIPv4',
      'disableCache': true,
    };

/// Whether Xray answers the device's DNS questions itself instead of passing
/// the packets on, which is what applies its DNS settings on Android: a name
/// that does not exist abroad can be asked in Iran ([iranFallbackResolvers]),
/// and IPv6 answers are left out ([_ipv4AnswersOnly]).
bool _answersDeviceDns(XrayClientResult result, AdvancedSettings settings) =>
    routesIranDirect(result, settings) ||
    _asksDnsOverTcp(result, settings) ||
    _resolverModuleFor(result, settings).containsKey('queryStrategy');

/// Whether Xray asks this connection's resolvers over TCP. Shadowsocks sends
/// UDP as it is, so a lost DNS question left a page waiting about 5 seconds
/// for the device to ask again; its TCP side repairs the loss by itself. The
/// desktop tunnels ask over TCP for every protocol.
bool _asksDnsOverTcp(XrayClientResult result, AdvancedSettings settings) =>
    result.protocol == 'shadowsocks' &&
    _resolverAddresses(result, settings).isNotEmpty;

/// The addresses the device is given as its resolvers, without the Iranian
/// fallbacks: those only Xray asks.
List<String> _resolverAddresses(
  XrayClientResult result,
  AdvancedSettings settings,
) => <String>[
  for (final Object? server
      in _resolverModuleFor(result, settings)['servers'] as List<dynamic>)
    if ((server is Map ? server['address'] : server) case final String address
        when InternetAddress.tryParse(address) != null)
      address,
];

/// Whether a typed resolver is an IPv6 address.
///
/// Dropped rather than passed through, for the reason in [_plainDnsModule]:
/// one IPv6 resolver in this list is what makes Android route the whole
/// family into a tunnel that cannot carry it. A colon is enough to tell --
/// this list holds addresses, never host:port pairs or names.
bool _isIpv6Literal(String server) => server.contains(':');

/// How the inbound reads hostnames out of connections, or null for not at all.
Map<String, dynamic>? _sniffingFor(
  XrayClientResult result,
  AdvancedSettings settings,
) {
  // `quic` as well as the two TCP protocols: Chrome and YouTube reach much of
  // the web over it, and without it the ad-block rules never saw that traffic.
  const Map<String, dynamic> reading = <String, dynamic>{
    'enabled': true,
    'destOverride': <String>['http', 'tls', 'quic'],
  };
  final bool rules = blocksAds(result, settings) || _routes(result, settings);
  // WARP reaches IPv6 itself, and a name costs it a lookup of ~450 ms.
  final bool warpExit =
      result.transport == kWarpTransport &&
      !leavesThroughPsiphon(result, settings);
  if (sniffingEnabledFor(result, settings) && (rules || warpExit)) {
    // The name only picks the route; the connection keeps the address the app
    // resolved. Without it the name was looked up again through the tunnel, a
    // round trip on every new connection.
    return <String, dynamic>{...reading, 'routeOnly': true};
  }
  if (warpExit || settings.sniffing == SniffingMode.never) {
    return null;
  }
  return _namesIpv6Only;
}

/// Sends a connection made to an IPv6 address by the site's name instead.
///
/// An app that looks names up itself (a browser with secure DNS) may pick a
/// site's IPv6 address. The proxy accepts it on the phone, so on a server
/// without IPv6 the site fails and the app never tries IPv4. By name, the
/// server picks an address it reaches. IPv4 connections are left as they are.
///
/// Not for `quic`: a browser that gets no answer over it uses TCP, and where
/// the server has IPv6 it works as it is.
const Map<String, dynamic> _namesIpv6Only = <String, dynamic>{
  'enabled': true,
  'destOverride': <String>['http', 'tls'],
  'routeOnly': false,
  'ipsExcluded': <String>['0.0.0.0/0'],
};

const String _byNameTag = 'by-name';

/// Whether [_namesIpv6Only] needs a step of its own: with rules in place the
/// inbound reads names only to pick a route, and keeps the address.
bool _namesIpv6(XrayClientResult result, AdvancedSettings settings) =>
    (blocksAds(result, settings) || _routes(result, settings)) &&
    settings.sniffing != SniffingMode.never &&
    (result.transport != kWarpTransport ||
        leavesThroughPsiphon(result, settings));

/// [rules], with whatever they send to the server over IPv6 taken through
/// [_namesIpv6Only] first. Traffic that leaves directly or is blocked is
/// decided exactly as before.
List<Map<String, dynamic>> _ipv6ByName(
  XrayClientResult result,
  AdvancedSettings settings,
  List<Map<String, dynamic>> rules,
) {
  if (!_namesIpv6(result, settings)) {
    return rules;
  }
  Map<String, dynamic> named(Map<String, dynamic> rule) => <String, dynamic>{
    ...rule,
    // A rule for IPv6 addresses keeps them; one for IPv4 matches nothing here.
    'ip': rule['ip'] ?? const <String>['::/0'],
    'network': 'tcp',
    'outboundTag': _byNameTag,
  };
  return <Map<String, dynamic>>[
    <String, dynamic>{
      'type': 'field',
      'inboundTag': <String>[_byNameTag],
      'outboundTag': 'proxy',
    },
    for (final Map<String, dynamic> rule in rules) ...<Map<String, dynamic>>[
      if (rule['outboundTag'] == 'proxy' &&
          !((rule['ip'] as List<dynamic>?)?.any(
                (dynamic ip) => !'$ip'.contains(':'),
              ) ??
              false))
        named(rule),
      rule,
    ],
    // What no rule claims goes to the server, except in the sanctions mode.
    if (!routesSanctionsOnly(result, settings))
      named(const <String, dynamic>{'type': 'field'}),
  ];
}

/// Whether to read hostnames out of connections.
///
/// The default reproduces what the app has always done rather than picking a
/// side: on where a profile has domain rules to feed, off where it has none.
bool sniffingEnabledFor(XrayClientResult result, AdvancedSettings settings) {
  // Sanctions routing is nothing but a domain rule. Without a hostname every
  // connection would fall through to the direct rule, so the tunnel would be
  // up and carry nothing -- which is why it overrides even "never". Sites
  // that skip the VPN are domain rules too.
  if (_routes(result, settings)) {
    return true;
  }
  return switch (settings.sniffing) {
    SniffingMode.always => true,
    SniffingMode.never => false,
    SniffingMode.whenRoutingNeedsIt => blocksAds(result, settings),
  };
}

/// Whether any traffic of this connection leaves directly rather than
/// through the server: sanctions-only routing, websites that skip the VPN,
/// or Iranian addresses. Every Xray-routed profile; Hysteria2 gets Xray in
/// front of its client for it.
bool routesAnythingDirect(XrayClientResult result, AdvancedSettings settings) {
  return routesSanctionsOnly(result, settings) ||
      _hasRule(settings, RuleAction.direct) ||
      settings.iranDirect;
}

/// Whether Xray has any routing to do besides the ad block: traffic that
/// leaves directly, or a rule of the person's own that only blocks or only
/// names what uses the VPN.
bool _routes(XrayClientResult result, AdvancedSettings settings) =>
    routesAnythingDirect(result, settings) || settings.bypassDomains.isNotEmpty;

/// Whether a server's own WireGuard runs on Xray's client instead of the
/// system's: only there can it get through a network that blocks it, and only
/// there do rules, the ad block and sites that skip the VPN apply. With none
/// of those on, the system's client does less work.
bool wireGuardOnXray(AdvancedSettings settings) =>
    settings.extraHelp ||
    settings.blockAds ||
    settings.iranDirect ||
    settings.routingMode == RoutingMode.sanctionedOnly ||
    settings.bypassDomains.isNotEmpty;

bool _hasRule(AdvancedSettings settings, RuleAction action) =>
    TrafficRule.listOf(settings).any((TrafficRule r) => r.action == action);

/// Whether a settings change alters which traffic goes through the server,
/// so a running connection has to be rebuilt for it to apply.
bool routingChanged(AdvancedSettings before, AdvancedSettings after) =>
    before.routingMode != after.routingMode ||
    before.iranDirect != after.iranDirect ||
    before.blockAds != after.blockAds ||
    before.extraHelp != after.extraHelp ||
    before.preferIpv6 != after.preferIpv6 ||
    !listEquals(before.bypassDomains, after.bypassDomains);

/// A setting that changes how a connection behaves, shown with it.
enum ConnectionTrait {
  /// Reaches its server through Cloudflare WARP.
  warp,

  /// Iranian websites and addresses leave directly.
  iranDirect,

  /// Only sanctioned services go through the server.
  sanctionsOnly,

  /// The TLS hello is written in pieces.
  fragment,

  /// A decoy hello naming an allowed site goes ahead of the real one.
  decoySni,

  /// TCP connections share one connection to the server.
  mux,

  /// Ads are blocked (the ad-block profile).
  adBlock,
}

/// What changes how this connection behaves: each only where it takes
/// effect -- the same rules the config is built with -- so a setting that
/// is on but does nothing for this protocol is not listed.
Set<ConnectionTrait> connectionTraits(
  XrayClientResult result,
  AdvancedSettings settings,
) {
  final bool warpMode = result.transport == kWarpTransport;
  final bool hysteria = result.transport == 'hysteria';
  final bool throughWarp =
      !warpMode && reachesServerThroughWarp(result, settings);
  final bool vision = result.flow == 'xtls-rprx-vision';
  final bool encrypted =
      result.transportSecurity == 'none' &&
      result.encryption != null &&
      result.encryption != 'none';
  return <ConnectionTrait>{
    if (throughWarp) ConnectionTrait.warp,
    if (routesIranDirect(result, settings)) ConnectionTrait.iranDirect,
    if (routesSanctionsOnly(result, settings)) ConnectionTrait.sanctionsOnly,
    // WARP carries the hello in place of the fragment hop.
    if (settings.fragment.enabled &&
        !warpMode &&
        !hysteria &&
        !throughWarp &&
        !result.ownDial)
      ConnectionTrait.fragment,
    if (decoySniApplies(result, settings)) ConnectionTrait.decoySni,
    if (settings.muxEnabled &&
        !warpMode &&
        !hysteria &&
        !vision &&
        !encrypted &&
        result.protocol == 'vless')
      ConnectionTrait.mux,
    if (blocksAds(result, settings)) ConnectionTrait.adBlock,
  };
}

/// How many of the person's own rules let something leave directly.
int bypassRuleCount(AdvancedSettings settings) =>
    TrafficRule.listOf(settings)
        .where((TrafficRule r) => r.action == RuleAction.direct)
        .length;

/// Whether Iranian addresses and websites leave directly.
bool routesIranDirect(XrayClientResult result, AdvancedSettings settings) {
  return settings.iranDirect;
}

/// Whether this connection sends only sanctioned services to the server.
///
/// On every Xray-routed profile, Hysteria2 included (Xray in front of its
/// client); the fallback rule sends everything else out directly.
bool routesSanctionsOnly(XrayClientResult result, AdvancedSettings settings) {
  return settings.routingMode == RoutingMode.sanctionedOnly;
}

/// Adds multiplexing to an outbound, or leaves it exactly as it was.
///
/// Absent rather than `enabled: false` when off, so a default install
/// generates byte-for-byte the config it generated before this setting
/// existed -- which is what makes "I changed nothing and it broke" a
/// question with an answer.
/// Whether a VLESS outbound uses VLESS Encryption. Mux's UDP (XUDP) over it
/// lost DNS answers -- 1 of 3 through, against 3 of 3 without mux -- and the
/// tunnel check then reported a
/// working connection as dead. VLESS carries each UDP flow itself instead.
bool _vlessEncrypted(Map<String, dynamic> outbound) {
  final Object? settings = outbound['settings'];
  if (outbound['protocol'] != 'vless' || settings is! Map<String, dynamic>) {
    return false;
  }
  final Object? encryption = settings['encryption'];
  return encryption is String && encryption != 'none';
}

Map<String, dynamic> _withMux(
  Map<String, dynamic> outbound,
  AdvancedSettings settings,
) {
  // Vision handles its own framing; Xray refuses it inside Mux. Trojan and
  // Shadowsocks carry UDP on their own, and newer Xray servers drop every
  // UDP packet a Trojan client sends through Mux.
  final bool vision = outbound.toString().contains('xtls-rprx-vision');
  if (vision || _vlessEncrypted(outbound) || outbound['protocol'] != 'vless') {
    return outbound;
  }
  return <String, dynamic>{
    ...outbound,
    'mux': <String, dynamic>{
      'enabled': true,
      // TCP one connection each unless asked: muxed, it is more distinctive
      // and holds every page behind one stalled stream.
      'concurrency': settings.muxEnabled ? settings.muxConcurrency : -1,
      // Every UDP flow -- every app's DNS -- over one connection instead of
      // a new one each. Over the CDN with WebSocket a lookup went from 0.54 s
      // to 0.15 s and a fresh HTTPS connection from 1.26 s to 0.50 s
      //.
      'xudpConcurrency': 16,
      // QUIC carried, as v2rayNG does: refused, YouTube had to fall back
      // to TCP and played noticeably worse than in v2rayNG on the same
      // server.
      'xudpProxyUDP443': 'allow',
    },
  };
}

/// The outbound that actually does the splitting.
///
/// A plain `freedom` outbound whose only job is to write the bytes it is
/// handed in pieces. The proxy outbound then dials *through* it, which is why
/// this is a second outbound rather than a field on the first: fragmenting is
/// a property of how the connection is written to the socket, and the proxy
/// outbound does not own that step.
Map<String, dynamic> fragmentOutbound(FragmentSettings fragment) {
  return <String, dynamic>{
    'tag': _fragmentTag,
    'protocol': 'freedom',
    'settings': <String, dynamic>{
      'fragment': <String, dynamic>{
        'packets': fragment.packets,
        'length': fragment.length,
        'interval': fragment.interval,
      },
    },
  };
}

/// Points an outbound at the fragmenting one, or leaves it exactly as it was.
///
/// `dialerProxy` rather than a routing rule: a rule would send the *traffic*
/// through another outbound, which is a proxy chain. This says "when you open
/// the socket, open it through that one" -- the connection still goes to the
/// same server, it is just written differently.
///
/// Untouched when off, so a default install generates byte for byte the
/// config it generated before this setting existed.
Map<String, dynamic> _withFragment(
  Map<String, dynamic> outbound,
  AdvancedSettings settings,
) {
  final Map<String, dynamic> streamSettings = <String, dynamic>{
    ...?(outbound['streamSettings'] as Map<String, dynamic>?),
  };
  // A link that fragments its own hello (a `fragment` mask) is not
  // fragmented a second time.
  final Object? ownMasks = switch (streamSettings['finalmask']) {
    {'tcp': final List<dynamic> tcp} => tcp,
    _ => null,
  };
  if (!settings.fragment.enabled ||
      (ownMasks is List &&
          ownMasks.any((Object? m) => m is Map && m['type'] == 'fragment'))) {
    return outbound;
  }
  final Map<String, dynamic> sockopt = <String, dynamic>{
    ...?(streamSettings['sockopt'] as Map<String, dynamic>?),
    'dialerProxy': _fragmentTag,
  };
  streamSettings['sockopt'] = sockopt;
  return <String, dynamic>{...outbound, 'streamSettings': streamSettings};
}

const String _fragmentTag = 'fragment';

/// Whether this build's engine can send the decoy hello: Linux and Android
/// have the kernel resend a socket's queued bytes from pages it can still
/// change, without root; Windows sends it by TransmitFile, or through a
/// packet driver the engine carries when it runs elevated, as the Windows
/// tunnel does. Not macOS, whose engine refuses the whole config.
bool get decoySniPlatform =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.linux ||
    defaultTargetPlatform == TargetPlatform.windows;

/// The kernel release in [osVersion] (Dart's `Platform.operatingSystemVersion`,
/// "Linux 4.14.190-perf #1 ...") when it is older than 4.19, else null. The
/// decoy reads 4.19's retransmission counters (`tcpi_bytes_retrans`) to tell
/// whether it died before the server; an older kernel may still send it, but
/// that is not known to work.
String? kernelTooOldForDecoy(String osVersion) {
  final RegExpMatch? m = RegExp(r'(\d+)\.(\d+)[^\s]*').firstMatch(osVersion);
  if (m == null) {
    return null;
  }
  final int major = int.parse(m[1]!);
  final int minor = int.parse(m[2]!);
  return major < 4 || (major == 4 && minor < 19) ? m[0] : null;
}

/// The settings that change how a protocol is dialled, as one value: when it
/// changes, earlier test results and recent failures say nothing about the
/// dial a connect would make now. An automatic decoy site is the app's own
/// choice, made by the test itself, so it is left out. So is the host noted at
/// each CDN connection, which changes the dial only with an address chosen.
Object dialSettingsKey(AdvancedSettings s) => (
  s.muxEnabled,
  s.muxConcurrency,
  s.fragment,
  s.decoySni.enabled,
  s.decoySni.hops,
  s.decoySni.auto,
  s.decoySni.auto ? null : s.decoySni.site,
  s.cleanIp,
  s.cleanIp == null ? null : s.cleanIpHost,
  s.warp.throughWarp,
  s.extraHelp,
  s.preferIpv6,
);

/// Whether the decoy hello goes ahead of this connection's own: switched on,
/// on a platform that can send it, for a TLS handshake the app's dial opens
/// itself. Not for REALITY (its name is an allowed site's already) or no
/// encryption (no hello to precede), not on Hysteria2 or WARP (no TCP hello
/// of the server's), not through a relay (the decoy would die before the
/// relay, inside the filtered network, and the relay's own leg carries no
/// decoy), not through WARP's entry or with the hello split (the dial is
/// another outbound's, and the decoy needs the hello whole), and not with
/// a link's own TCP mask (it rewrites the first write).
bool decoySniApplies(XrayClientResult result, AdvancedSettings settings) =>
    settings.decoySni.enabled &&
    decoySniPlatform &&
    !settings.fragment.enabled &&
    result.transportSecurity == 'tls' &&
    result.transport != 'hysteria' &&
    result.transport != kWarpTransport &&
    !result.relayed &&
    !reachesServerThroughWarp(result, settings) &&
    !_hasOwnTcpMask(result);

bool _hasOwnTcpMask(XrayClientResult result) {
  final String? mask = result.finalMask;
  if (mask == null) {
    return false;
  }
  return switch (jsonDecode(mask)) {
    {'tcp': final List<dynamic> tcp} => tcp.isNotEmpty,
    _ => false,
  };
}

/// The core's `dialMode` for the decoy: measured hops ("auto") or a fixed
/// count, then the site.
String decoySniDialMode(DecoySniSettings decoy) {
  final String hops = decoy.hops == DecoySniSettings.autoHops
      ? 'auto'
      : '${decoy.hops}';
  return 'Decoy222.$hops.${decoy.site}';
}

/// Sends a decoy hello naming an allowed site ahead of the real one, on the
/// socket the outbound dials itself (see [decoySniApplies]). The decoy dies
/// before the server; the kernel's resend carries the real hello.
///
/// Untouched when off, so a default install generates byte for byte the
/// config it generated before this setting existed.
Map<String, dynamic> _withDecoySni(
  Map<String, dynamic> outbound,
  XrayClientResult result,
  AdvancedSettings settings,
) {
  if (!decoySniApplies(result, settings)) {
    return outbound;
  }
  final Map<String, dynamic> streamSettings = <String, dynamic>{
    ...?(outbound['streamSettings'] as Map<String, dynamic>?),
  };
  streamSettings['sockopt'] = <String, dynamic>{
    ...?(streamSettings['sockopt'] as Map<String, dynamic>?),
    'dialMode': decoySniDialMode(settings.decoySni),
  };
  return <String, dynamic>{...outbound, 'streamSettings': streamSettings};
}

/// How long data sent to the server may go unacknowledged before Xray drops
/// the connection and dials a fresh one (TCP_USER_TIMEOUT; TCP only, so
/// QUIC transports ignore it). After a Wi-Fi switch or a hand-over to mobile
/// data, connections over the old network otherwise sat dead for minutes
/// before the system gave up on them; with this the tunnel recovers by
/// itself within half a minute, as PattNG does. Go already
/// sends keepalives every 15 s, so idle connections are covered too.
const int deadPeerTimeoutMs = 30000;

Map<String, dynamic> _withDeadPeerTimeout(Map<String, dynamic> outbound) {
  final Map<String, dynamic> streamSettings = <String, dynamic>{
    ...?(outbound['streamSettings'] as Map<String, dynamic>?),
  };
  streamSettings['sockopt'] = <String, dynamic>{
    ...?(streamSettings['sockopt'] as Map<String, dynamic>?),
    'tcpUserTimeout': deadPeerTimeoutMs,
  };
  return <String, dynamic>{...outbound, 'streamSettings': streamSettings};
}

/// The transport of WARP mode's profile: its traffic leaves through
/// Cloudflare WARP (Aether), not a server of ours.
const String kWarpTransport = 'warp';

const String _warpEntryTag = 'warp-entry';

/// Aether's loopback port: the one after the local proxy's, which is picked
/// free for each connection.
int warpPortFor(LocalProxy localProxy) => localProxy.port + 1;

/// Where the Hysteria2 client listens when Xray sits in front of it: clear
/// of WARP's ports (+1 to +3).
int hysteriaFrontPortFor(LocalProxy localProxy) => localProxy.port + 4;

/// Whether this connection reaches its server through WARP: switched on in
/// WARP's settings, for the Xray transports (Hysteria2 runs its own client,
/// and WARP mode is WARP already), and not to a relay in Iran, which Iran
/// blocks coming in from abroad.
bool reachesServerThroughWarp(
  XrayClientResult result,
  AdvancedSettings settings,
) =>
    settings.warp.throughWarp &&
    result.transport != kWarpTransport &&
    result.transport != 'hysteria' &&
    !result.ownDial &&
    !result.relayed;

/// WARP mode with "Leave outside Iran": out through Psiphon. A server of
/// ours reached through WARP leaves from that server already.
bool leavesThroughPsiphon(XrayClientResult result, AdvancedSettings settings) =>
    result.transport == kWarpTransport && settings.warp.leaveOutsideIran;

/// Aether's SOCKS5 on loopback (its own, or Psiphon's behind it), locked
/// with the local proxy's account: any app on the device can reach a
/// loopback port, and only this one has the password.
Map<String, dynamic> _aetherSocksOutbound(
  String tag,
  int port,
  LocalProxy account,
) => <String, dynamic>{
  'tag': tag,
  'protocol': 'socks',
  'settings': <String, dynamic>{
    'address': '127.0.0.1',
    'port': port,
    'user': account.username,
    'pass': account.password,
  },
};

/// The Hysteria2 client in front mode: its SOCKS5 on [port], locked with the
/// same credentials as the tunnel's own inbound.
Map<String, dynamic> _socksOutbound(
  String tag,
  int port,
  LocalProxy localProxy,
) => <String, dynamic>{
  'tag': tag,
  'protocol': 'socks',
  'settings': <String, dynamic>{
    'address': '127.0.0.1',
    'port': port,
    'user': localProxy.username,
    'pass': localProxy.password,
  },
};

/// Opens the server connection through WARP: the network sees Cloudflare
/// only, and the server sees WARP's address. In place of the fragment hop,
/// which has nothing left to hide once WARP carries the handshake.
Map<String, dynamic> _withWarpEntry(
  Map<String, dynamic> outbound,
  XrayClientResult result,
  AdvancedSettings settings,
) {
  if (!reachesServerThroughWarp(result, settings)) {
    return outbound;
  }
  final Map<String, dynamic> streamSettings = <String, dynamic>{
    ...?(outbound['streamSettings'] as Map<String, dynamic>?),
  };
  streamSettings['sockopt'] = <String, dynamic>{
    ...?(streamSettings['sockopt'] as Map<String, dynamic>?),
    'dialerProxy': _warpEntryTag,
  };
  return <String, dynamic>{...outbound, 'streamSettings': streamSettings};
}

/// The core's logging, both halves of it.
///
/// `loglevel` governs the *error* log only. The access log is a separate
/// key, and with it unset the core writes a line per connection naming the
/// address it went to -- so every site a person visits was landing in
/// logcat, at any log level, including the `warning` this app has always
/// asked for. Found by reading the connection-log screen on a real phone
/// while the screen beside it said nothing about what you visit is recorded.
///
/// Turned off, except when somebody has explicitly chosen a level that
/// records destinations. Those two options say plainly that they do; every
/// other one now tells the truth.
Map<String, dynamic> logModuleFor(AdvancedSettings settings) {
  return <String, dynamic>{
    // Test builds: everything, whatever the setting says.
    'loglevel': kDebugLogs
        ? XrayLogLevel.debug.wireName
        : settings.logLevel.wireName,
    // `none` is the core's own way of saying "do not keep one", and is not
    // the same as an empty path, which it would treat as a filename.
    if (!settings.logLevel.recordsDestinations) 'access': 'none',
  };
}

/// The transports that can cross a CDN, and so the only ones a clean
/// Cloudflare address applies to.
const Set<String> cdnTransports = <String>{'xhttp', 'websocket', 'grpc'};

/// Whether ads are blocked: the Settings switch, or a server's own
/// "(Ad-block)" profile connected before the switch existed.
bool blocksAds(XrayClientResult result, AdvancedSettings settings) =>
    settings.blockAds || result.adBlock;
