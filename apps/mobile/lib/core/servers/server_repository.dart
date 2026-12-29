import 'dart:convert';
import 'dart:io' show InternetAddress;

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../free/free_mode.dart';
import '../network/api_client.dart';
import '../network/api_exception.dart';
import '../network/dns_tunnel_engine.dart';
import '../network/dns_tunnel_resolvers.dart';
import '../network/dns_tunnel_sync.dart';
import '../network/route_fallback.dart';
import '../settings/locale_controller.dart';
import '../storage/storage_providers.dart';
import '../warp/warp_settings.dart';
import 'dns_tunnel_link.dart';

class AvailableProfile {
  const AvailableProfile({
    required this.code,
    required this.displayName,
    required this.protocolId,
    required this.protocolCode,
    required this.adBlock,
    this.host,
    this.requiredPort,
    this.requiresUdp = false,
    this.unencrypted = false,
  });

  final String code;
  final String displayName;
  final String protocolId;

  /// e.g. `"wireguard"` or `"vless"` -- [DevicesController] branches on this
  /// to pick which repository call and tunnel controller to use, since the
  /// two protocols have entirely different provisioning and tunnel-bringup
  /// paths.
  final String protocolCode;

  /// True for a profile's ad-blocking sibling (e.g. "VLESS XHTTP (Ad-block)").
  /// The server list leaves these out; Settings' "Block ads" replaces them.
  final bool adBlock;

  /// The address of a link in a group of the device's own links: the group
  /// has none ([AvailableServer.publicHost] is empty). Null otherwise.
  final String? host;

  /// Where this profile is reached, so a server can be measured before it is
  /// chosen. Nullable: a profile without one is not broken, it is one that
  /// cannot be measured.
  final int? requiredPort;

  /// Hysteria2 and WireGuard. A UDP socket accepts a connect() and sends
  /// into the void whether or not anything is listening, so these are
  /// reported unmeasured rather than fast.
  final bool requiresUdp;

  /// A link of the device's own that encrypts nothing
  /// ([XrayClientResult.unencrypted]).
  final bool unencrypted;

  /// The direct, self-encrypted profiles (Shadowsocks-2022, VLESS
  /// Encryption, VMess). They pass a quick check, but some networks cut each
  /// of their connections after a few KB, so a page hangs while the app says
  /// Protected. Automatic picks one only after a download through it on this
  /// network.
  bool get needsDownloadTest =>
      protocolCode == 'shadowsocks' ||
      protocolCode == 'vmess' ||
      code.startsWith('vless-enc');

  /// Not Automatic's to pick unasked: a DNS tunnel, one that encrypts
  /// nothing, and what [needsDownloadTest] until it passed one.
  bool get manualOnly =>
      protocolCode == kOwnDnsTunnel || unencrypted || needsDownloadTest;
}

class AvailableServer {
  const AvailableServer({
    required this.code,
    required this.displayName,
    required this.publicHost,
    required this.profiles,
    this.maintenance = false,
    this.country,
    this.viaCountry,
  });

  final String code;
  final String displayName;
  final String publicHost;
  final List<AvailableProfile> profiles;

  /// ISO 3166 alpha-2 of where traffic leaves, as the server's administrator
  /// set it; null from an older server or when unset (the name is read
  /// instead, see server_place.dart).
  final String? country;

  /// For a relay, the country it is entered in; null for a direct server.
  final String? viaCountry;

  /// Listed so the person can see why it cannot be used, rather than have it
  /// vanish. Takes no new connections until it is active again.
  final bool maintenance;
}

/// The full WireGuard client configuration payload -- this response is the
/// entirety of it; there is no separate profile-fetch endpoint, so the
/// caller must persist whatever it needs from this.
class WireGuardPeerResult {
  const WireGuardPeerResult({
    required this.peerId,
    required this.assignedAddress,
    required this.serverPublicKey,
    required this.listenPort,
    required this.publicEndpoint,
    required this.clientDns,
    required this.clientAllowedIps,
    required this.persistentKeepaliveSeconds,
    this.presharedKey,
  });

  final String peerId;
  final String assignedAddress;
  final String serverPublicKey;
  final int listenPort;
  final String publicEndpoint;
  final String clientDns;
  final String clientAllowedIps;
  final int persistentKeepaliveSeconds;

  /// WireGuard's optional symmetric key, mixed into the handshake so a
  /// recorded session stays sealed even if Curve25519 is later broken by a
  /// quantum computer. Null from a control plane that predates it.
  final String? presharedKey;
}

/// Where a server answers by itself, beside the route through a CDN.
/// [first]: tried before the CDN, or after it, as the administrator chose.
typedef DirectRoute = ({String address, int port, String sni, bool first});

/// The direct route as the API sends it and the credential store keeps it.
DirectRoute? directRouteFrom(Object? value) => switch (value) {
  {
    'server_address': final String address,
    'port': final int port,
    'sni': final String sni,
  } =>
    (address: address, port: port, sni: sni, first: value['first'] != false),
  _ => null,
};

/// A joined server's answer names its own address, with its CDN route beside
/// it (`cdn`) so that apps older than the field keep the address. Turned here
/// into the shape every other CDN route has: the CDN with `direct` beside it.
Map<String, dynamic> withCdnRoute(Map<String, dynamic> data) =>
    switch (data['cdn']) {
      {
        'server_address': final String address,
        'port': final int port,
        'sni': final String sni,
      } =>
        <String, dynamic>{
          ...data,
          'server_address': address,
          'port': port,
          'sni': sni,
          'ech_config_list': (data['cdn'] as Map)['ech_config_list'],
          'direct': <String, dynamic>{
            'server_address': data['server_address'],
            'port': data['port'],
            'sni': data['sni'],
            'first': (data['cdn'] as Map)['first'] != true,
          },
        },
      _ => data,
    };

/// The full Xray client configuration payload -- mirrors [WireGuardPeerResult]'s
/// shape: this response is the entirety of what the caller needs to both
/// render a client config and display connection details, across every
/// transport (XHTTP, gRPC, WebSocket, raw TCP, Hysteria2).
class XrayClientResult {
  const XrayClientResult({
    required this.clientId,
    required this.uuid,
    required this.serverAddress,
    required this.port,
    required this.sni,
    required this.transport,
    required this.transportSecurity,
    required this.adBlock,
    this.path,
    this.serviceName,
    this.obfsPassword,
    this.obfsType,
    this.obfsPacketSize,
    this.finalMask,
    this.linkExtras,
    this.portHop,
    this.relayed = false,
    this.clientDns = const <String>[],
    this.caCertificate,
    this.echConfigList,
    this.protocol = 'vless',
    this.password,
    this.method,
    this.encryption,
    this.flow,
    this.realityPublicKey,
    this.realityShortId,
    this.fingerprint,
    this.httpDisguise = false,
    this.wireGuard,
    this.dnsTunnel,
    this.direct,
  });

  /// `vless` (most Nebula profiles), `shadowsocks` or `vmess` (the direct
  /// profiles), or `trojan` from a link. Hysteria2 is told by [transport].
  final String protocol;

  /// Trojan's or Shadowsocks' secret, where VLESS has [uuid].
  final String? password;

  /// The Shadowsocks cipher, as Xray names it.
  final String? method;

  /// VLESS Encryption's client string (`mlkem768x25519plus...`); `none`
  /// when null, as for every other VLESS profile.
  final String? encryption;

  /// VLESS flow: `xtls-rprx-vision`, or null.
  final String? flow;

  /// REALITY's server key and short id; set only when [transportSecurity]
  /// is `reality`.
  final String? realityPublicKey;
  final String? realityShortId;

  /// The TLS fingerprint a link asks for; Chrome's when null.
  final String? fingerprint;

  /// Raw TCP dressed as plain HTTP requests (Xray's `tcpSettings`
  /// header `http`), to [sni] as the Host and [path]: a VMess link's
  /// `type: http`.
  final bool httpDisguise;

  /// A pasted WireGuard connection's settings beside its key ([password]) and
  /// endpoint, as JSON: `address`, `publicKey`, `preSharedKey`, `mtu`,
  /// `reserved`. Null for everything else.
  final String? wireGuard;

  /// A pasted DNS tunnel's details as JSON ([DnsTunnelDetails], and the
  /// `resolvers` its link named). Null for everything else.
  final String? dnsTunnel;

  /// Whether this connection dials in a way of its own: no setting about how
  /// a TCP or TLS connection is made applies to it.
  bool get ownDial => wireGuard != null || dnsTunnel != null;

  /// VLESS with neither TLS, REALITY nor its own encryption: networks on the
  /// way see what it carries, site names included.
  bool get unencrypted =>
      protocol == 'vless' &&
      transportSecurity == 'none' &&
      (encryption ?? 'none') == 'none' &&
      const <String>{'raw', 'websocket', 'xhttp', 'grpc'}.contains(transport);

  final String clientId;
  final String uuid;
  final String serverAddress;
  final int port;
  final String sni;

  /// `"xhttp"`, `"grpc"`, `"websocket"`, `"raw"`, or `"hysteria"` -- picks
  /// which `streamSettings` shape [renderXrayClientConfigJson] builds.
  final String transport;
  final String transportSecurity;

  /// Set only for xhttp/websocket -- the shared path every client on that
  /// inbound uses.
  final String? path;

  /// Set only for grpc -- the shared service name every client on that
  /// inbound uses.
  final String? serviceName;

  /// Set only for hysteria -- the obfuscation password the reference
  /// Hysteria2 client is given, without which plain QUIC/Hysteria2
  /// handshakes get fingerprinted and silently dropped by some ISPs
  /// (confirmed live).
  final String? obfsPassword;

  /// Hysteria2 only: `gecko` for the Gecko obfuscation (Salamander with
  /// padding); null for Salamander.
  final String? obfsType;

  /// Hysteria2 Gecko only: the padded packet size as "min-max", or null for
  /// the client's default.
  final String? obfsPacketSize;

  /// A link's own Xray `finalmask` (its `fm` parameter, or the
  /// `streamSettings.finalmask` of an imported Xray JSON config), as compact
  /// JSON. Written into the outbound's `streamSettings` unchanged; checked
  /// against the mask types the bundled Xray knows when the link was read.
  final String? finalMask;

  /// A link's own transport settings beyond the fields here, as compact JSON:
  /// `host`, `alpn`, `xhttp`, `multiMode`. Only settings this app knows, each
  /// checked when the link was read. Null when the link has none.
  final String? linkExtras;

  /// Hysteria2 only: the UDP range ("20000-50000") the server also
  /// answers on; the client moves between its ports.
  final String? portHop;

  /// Through a relay: a server in Iran forwarding to the exit. Not
  /// reached through WARP, as Iran blocks coming in from abroad.
  final bool relayed;

  /// True when the connected profile was an ad-blocking sibling --
  /// [renderXrayClientConfigJson] uses this to decide whether to add a
  /// `dns` module to the client config it renders locally.
  final bool adBlock;

  /// The resolvers the deployment gives its clients, chosen by its operator
  /// at install. Empty from a server that predates it.
  final List<String> clientDns;

  /// The installation's own CA (PEM), when its TLS certificate is one it
  /// issued itself -- an install reached by IP address. The tunnel's TLS is
  /// verified against it, as the API's is. Null for a publicly trusted
  /// certificate, and for the CDN route.
  final String? caCertificate;

  /// Xray's `echConfigList` (Encrypted Client Hello), when the server says
  /// the tunnel goes through Cloudflare. See [echConfigListFor].
  final String? echConfigList;

  /// The same tunnel at the server's own address, when [serverAddress] is a
  /// CDN's. See [CdnDial.direct].
  final DirectRoute? direct;

  /// This tunnel dialled at the server itself, or itself when there is no
  /// other way to it.
  XrayClientResult get directly {
    final DirectRoute? own = direct;
    return own == null ? this : _at(own.address, port: own.port, sni: own.sni);
  }

  /// This tunnel dialled at [ip], one of [serverAddress]'s own addresses.
  XrayClientResult atAddress(String ip) =>
      _at(ip, port: port, sni: sni, echConfigList: echConfigList);

  XrayClientResult _at(
    String address, {
    required int port,
    required String sni,
    String? echConfigList,
  }) {
    return XrayClientResult(
      clientId: clientId,
      uuid: uuid,
      serverAddress: address,
      port: port,
      sni: sni,
      echConfigList: echConfigList,
      transport: transport,
      transportSecurity: transportSecurity,
      adBlock: adBlock,
      path: path,
      serviceName: serviceName,
      obfsPassword: obfsPassword,
      obfsType: obfsType,
      obfsPacketSize: obfsPacketSize,
      finalMask: finalMask,
      linkExtras: linkExtras,
      portHop: portHop,
      relayed: relayed,
      clientDns: clientDns,
      caCertificate: caCertificate,
      protocol: protocol,
      password: password,
      method: method,
      encryption: encryption,
      flow: flow,
      realityPublicKey: realityPublicKey,
      realityShortId: realityShortId,
      fingerprint: fingerprint,
      httpDisguise: httpDisguise,
      wireGuard: wireGuard,
      dnsTunnel: dnsTunnel,
    );
  }
}

/// The resolver list a server sent, keeping IP addresses only: these go into
/// a tunnel config and a Windows helper's arguments, where a hostname would
/// need a lookup through the network the tunnel is there to avoid.
List<String> clientDnsFrom(Object? value) => <String>[
  if (value is List<Object?>)
    for (final Object? entry in value)
      if (entry is String && InternetAddress.tryParse(entry) != null) entry,
];

abstract interface class ServerRepository {
  Future<List<AvailableServer>> listAvailableServers();

  Future<WireGuardPeerResult> requestPeer({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
    required String publicKey,
  });

  Future<void> revokePeer({
    required String deviceId,
    required String serverCode,
  });

  Future<XrayClientResult> requestXrayClient({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
  });

  Future<void> revokeXrayClient({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
  });
}

class DioServerRepository implements ServerRepository {
  DioServerRepository(
    this._dio, {
    this.preferences,
    this.dnsTunnel,
    this.applyWait = const Duration(seconds: 4),
  });

  final Dio _dio;

  /// Between asks while the server is still putting this device's
  /// credential on a server (409).
  final Duration applyWait;

  /// 409 means the credential is still being put on the server: a server
  /// far from the control plane can take longer than the request's timeout,
  /// so the repeat over another route arrives while the first is still
  /// applying. Wait for it instead of failing the connect. Each ask counts
  /// against the provisioning allowance, hence a few only.
  Future<Response<dynamic>> _postXrayClient(
    String deviceId,
    Map<String, dynamic> body,
  ) async {
    for (int attempt = 1; ; attempt++) {
      try {
        return await _dio.post<dynamic>(
          '/v1/devices/$deviceId/xray-client',
          data: body,
          // The server hands back the credential this device already holds,
          // so asking again over another route changes nothing.
          options: Options(extra: <String, dynamic>{kRepeatable: true}),
        );
      } on DioException catch (error) {
        if (error.response?.statusCode != 409 || attempt >= 5) rethrow;
        await Future<void>.delayed(applyWait);
      }
    }
  }

  /// The DNS tunnel's details, where this platform runs it (Android).
  final Future<List<DnsTunnelDetails>> Function()? dnsTunnel;

  Future<List<AvailableServer>> _withDnsTunnel(
    List<AvailableServer> servers,
  ) async {
    try {
      return withDnsTunnelProfile(
        servers,
        await dnsTunnel?.call() ?? const <DnsTunnelDetails>[],
      );
    } catch (_) {
      return servers; // An unreadable keystore offers nothing extra.
    }
  }

  /// Where the last list the server sent is kept, read lazily. Absent means
  /// no copy is kept, which is what tests that do not care get.
  final SharedPreferences? Function()? preferences;

  static const String cachedListKey = 'nebula.servers_cache';

  /// The server list, or the last one the server sent when it cannot be
  /// reached or fails (a 5xx: restarting, or its database down).
  ///
  /// Without the copy, a phone that cannot reach the API has no list, so the
  /// Connect screen offers "Try again" instead of Connect -- and the saved
  /// credential for the tunnel, the one thing that could still work, can
  /// never be used. The list is not secret: server names, profile names and
  /// the ports a client dials, all of which the server hands every signed-in
  /// client anyway.
  @override
  Future<List<AvailableServer>> listAvailableServers() async {
    try {
      final Response<dynamic> response = await _dio.get<dynamic>(
        '/v1/servers/',
        // Asked for, because an app from before the flag would list these
        // as usable and fail to connect.
        queryParameters: <String, dynamic>{'include_maintenance': true},
      );
      final Map<String, dynamic> data = response.data as Map<String, dynamic>;
      final List<AvailableServer> servers = _parseServers(data);
      try {
        await preferences?.call()?.setString(cachedListKey, jsonEncode(data));
      } catch (_) {
        // A copy that could not be kept only matters on a later failure.
      }
      return await _withDnsTunnel(servers);
    } on DioException catch (error) {
      final Object translated = translateDioException(error);
      if (translated is NebulaConnectivityException ||
          (error.response?.statusCode ?? 0) >= 500) {
        final List<AvailableServer>? cached = _cachedServers();
        if (cached != null) {
          return _withDnsTunnel(cached);
        }
      }
      throw translated;
    }
  }

  List<AvailableServer>? _cachedServers() {
    try {
      final String? stored = preferences?.call()?.getString(cachedListKey);
      if (stored == null) {
        return null;
      }
      return _parseServers(jsonDecode(stored) as Map<String, dynamic>);
    } catch (_) {
      // Unreadable or from an older shape: no list is the honest answer.
      return null;
    }
  }

  /// An ISO alpha-2 code as sent, else null: anything else is ignored.
  static String? _countryCode(Object? value) =>
      value is String && RegExp(r'^[A-Z]{2}$').hasMatch(value) ? value : null;

  static List<AvailableServer> _parseServers(Map<String, dynamic> data) {
    final List<dynamic> items = data['items'] as List<dynamic>;
    return items.map((dynamic rawItem) {
      final Map<String, dynamic> item = rawItem as Map<String, dynamic>;
      final List<dynamic> rawProfiles = item['profiles'] as List<dynamic>;
      return AvailableServer(
        code: item['code'] as String,
        displayName: item['display_name'] as String,
        publicHost: item['public_host'] as String,
        maintenance: (item['maintenance'] as bool?) ?? false,
        country: _countryCode(item['country']),
        viaCountry: _countryCode(item['via_country']),
        // A server's "(Ad-block)" duplicates are left out: the Settings
        // switch blocks ads on every profile instead.
        profiles: rawProfiles
            .cast<Map<String, dynamic>>()
            .where((Map<String, dynamic> p) => p['ad_block'] != true)
            .map((Map<String, dynamic> profile) {
              return AvailableProfile(
                code: profile['code'] as String,
                displayName: profile['display_name'] as String,
                protocolId: profile['protocol_id'] as String,
                protocolCode: profile['protocol_code'] as String,
                adBlock: profile['ad_block'] as bool,
                requiredPort: profile['required_port'] as int?,
                requiresUdp: (profile['requires_udp'] as bool?) ?? false,
              );
            })
            .toList(),
      );
    }).toList();
  }

  @override
  Future<WireGuardPeerResult> requestPeer({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
    required String publicKey,
  }) async {
    try {
      final Response<dynamic> response = await _dio.post<dynamic>(
        '/v1/devices/$deviceId/wireguard-peer',
        data: <String, dynamic>{
          'server_code': serverCode,
          'protocol_profile_code': protocolProfileCode,
          'public_key': publicKey,
          // This build writes the key into its config; without this the
          // server leaves the peer without one, as older builds need.
          'supports_preshared_key': true,
        },
      );
      final Map<String, dynamic> data = response.data as Map<String, dynamic>;
      return WireGuardPeerResult(
        peerId: data['peer_id'] as String,
        assignedAddress: data['assigned_address'] as String,
        serverPublicKey: data['server_public_key'] as String,
        listenPort: data['listen_port'] as int,
        publicEndpoint: data['public_endpoint'] as String,
        clientDns: data['client_dns'] as String,
        clientAllowedIps: data['client_allowed_ips'] as String,
        persistentKeepaliveSeconds: data['persistent_keepalive_seconds'] as int,
        presharedKey: data['preshared_key'] as String?,
      );
    } on DioException catch (error) {
      throw translateDioException(error);
    }
  }

  @override
  Future<void> revokePeer({
    required String deviceId,
    required String serverCode,
  }) async {
    try {
      await _dio.post<dynamic>(
        '/v1/devices/$deviceId/wireguard-peer/revoke',
        data: <String, dynamic>{'server_code': serverCode},
      );
    } on DioException catch (error) {
      throw translateDioException(error);
    }
  }

  @override
  Future<XrayClientResult> requestXrayClient({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
  }) async {
    try {
      final Response<dynamic> response = await _postXrayClient(
        deviceId,
        <String, dynamic>{
          'server_code': serverCode,
          'protocol_profile_code': credentialProfileCode(protocolProfileCode),
        },
      );
      final Map<String, dynamic> data = withCdnRoute(
        response.data as Map<String, dynamic>,
      );
      return XrayClientResult(
        clientId: data['client_id'] as String,
        uuid: data['uuid'] as String,
        serverAddress: data['server_address'] as String,
        port: data['port'] as int,
        sni: data['sni'] as String,
        transport: data['transport'] as String,
        transportSecurity: data['transport_security'] as String,
        adBlock: data['ad_block'] as bool,
        path: data['path'] as String?,
        serviceName: data['service_name'] as String?,
        obfsPassword: data['obfs_password'] as String?,
        portHop: data['port_hop'] as String?,
        relayed: data['relayed'] == true,
        // VLESS + REALITY: the server's public key, short id and flow.
        flow: data['flow'] as String?,
        realityPublicKey: data['reality_public_key'] as String?,
        realityShortId: data['reality_short_id'] as String?,
        // Shadowsocks-2022 (a direct route some filtered networks let through); an
        // older server sends none of these and means VLESS.
        protocol: data['protocol'] as String? ?? 'vless',
        method: data['method'] as String?,
        password: data['password'] as String?,
        encryption: data['encryption'] as String?,
        echConfigList: data['ech_config_list'] as String?,
        clientDns: clientDnsFrom(data['client_dns']),
        caCertificate: data['ca_certificate'] as String?,
        direct: directRouteFrom(data['direct']),
      );
    } on DioException catch (error) {
      throw translateDioException(error);
    }
  }

  @override
  Future<void> revokeXrayClient({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
  }) async {
    try {
      await _dio.post<dynamic>(
        '/v1/devices/$deviceId/xray-client/revoke',
        data: <String, dynamic>{
          'server_code': serverCode,
          'protocol_profile_code': credentialProfileCode(protocolProfileCode),
        },
      );
    } on DioException catch (error) {
      throw translateDioException(error);
    }
  }
}

final serverRepositoryProvider = Provider<ServerRepository>((Ref ref) {
  // With no server, the list and the credentials are this device's own.
  if (ref.watch(freeModeProvider)) {
    return LocalServerRepository(
      store: ref.watch(freeLinkStoreProvider),
      subscriptions: ref.watch(subscriptionStoreProvider),
      importedName: () => ref.read(appTextProvider).ownLinksImported,
      offersWarp: () =>
          warpSupported ? ref.read(appTextProvider).warpServerName : null,
    );
  }
  // Signed in: the server's list, then the links and subscriptions added on
  // this device.
  return CombinedServerRepository(
    server: DioServerRepository(
      ref.watch(dioProvider),
      preferences: () => ref.read(sharedPreferencesProvider),
      dnsTunnel: dnsTunnelSupported
          ? () => ref.read(dnsTunnelStoreProvider).read()
          : null,
    ),
    own: LocalServerRepository(
      store: ref.watch(freeLinkStoreProvider),
      subscriptions: ref.watch(subscriptionStoreProvider),
      // Asked when the list is built, in the language of the moment.
      importedName: () => ref.read(appTextProvider).ownLinksImported,
      offersWarp: () =>
          warpSupported ? ref.read(appTextProvider).warpServerName : null,
    ),
  );
});
