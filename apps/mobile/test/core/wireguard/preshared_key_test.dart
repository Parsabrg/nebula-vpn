/// WireGuard preshared keys: post-quantum protection for the handshake.
///
/// The key must reach the [Peer] section exactly as the server holds it:
/// WireGuard checks it on both sides, and a mismatch fails every handshake
/// without an error anyone sees.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/wireguard_peer_store.dart';
import 'package:nebula_mobile/core/wireguard/wireguard_config.dart';

const String _psk = 'KCkqKywtLi8wMTIzNDU2Nzg5Ojs8PT4/QEFCQ0RFRkc=';

const WireGuardPeerResult _peer = WireGuardPeerResult(
  peerId: 'peer-1',
  assignedAddress: '10.77.0.2',
  serverPublicKey: 'server-key',
  listenPort: 51820,
  publicEndpoint: 'vpn.example.org:51820',
  clientDns: '1.1.1.1',
  clientAllowedIps: '0.0.0.0/0',
  persistentKeepaliveSeconds: 25,
  presharedKey: _psk,
);

class _Api implements HttpClientAdapter {
  Map<String, Object?>? sent;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    sent = options.data as Map<String, Object?>;
    return ResponseBody.fromString(
      jsonEncode(<String, Object?>{
        'peer_id': 'peer-1',
        'assigned_address': '10.77.0.2',
        'server_public_key': 'server-key',
        'listen_port': 51820,
        'public_endpoint': 'vpn.example.org:51820',
        'client_dns': '1.1.1.1',
        'client_allowed_ips': '0.0.0.0/0',
        'persistent_keepalive_seconds': 25,
        'preshared_key': _psk,
      }),
      200,
      headers: <String, List<String>>{
        Headers.contentTypeHeader: <String>['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the app asks for a key and keeps the one it is given', () async {
    final _Api api = _Api();
    final Dio dio = Dio(BaseOptions(baseUrl: 'https://api.example.test'))
      ..httpClientAdapter = api;

    final WireGuardPeerResult peer = await DioServerRepository(dio).requestPeer(
      deviceId: 'd',
      serverCode: 's',
      protocolProfileCode: 'wireguard-native',
      publicKey: 'client-key',
    );

    expect(api.sent?['supports_preshared_key'], isTrue);
    expect(peer.presharedKey, _psk);
  });

  test('the key is written into the [Peer] section', () {
    final String config = renderWireGuardConfig(
      privateKeyBase64: 'private-key',
      peer: _peer,
    );
    final String peerSection = config.substring(config.indexOf('[Peer]'));

    expect(peerSection, contains('PresharedKey = $_psk\n'));
  });

  test('a peer without a key renders no PresharedKey line', () {
    const WireGuardPeerResult withoutKey = WireGuardPeerResult(
      peerId: 'peer-1',
      assignedAddress: '10.77.0.2',
      serverPublicKey: 'server-key',
      listenPort: 51820,
      publicEndpoint: 'vpn.example.org:51820',
      clientDns: '1.1.1.1',
      clientAllowedIps: '0.0.0.0/0',
      persistentKeepaliveSeconds: 25,
    );

    expect(
      renderWireGuardConfig(privateKeyBase64: 'k', peer: withoutKey),
      isNot(contains('PresharedKey')),
    );
  });

  group('the saved peer', () {
    setUp(() => FlutterSecureStorage.setMockInitialValues(<String, String>{}));

    test('keeps its key', () async {
      final FlutterSecureWireGuardPeerStore store =
          FlutterSecureWireGuardPeerStore();
      await store.write(
        serverCode: 's',
        profileCode: 'p',
        publicKey: 'client-key',
        peer: _peer,
      );

      final WireGuardPeerResult? read = await store.read(
        serverCode: 's',
        profileCode: 'p',
        publicKey: 'client-key',
      );

      expect(read?.presharedKey, _psk);
    });

    test('saved by an older build is asked for again', () async {
      // That is how an updated app gets its key: the old entry has none.
      FlutterSecureStorage.setMockInitialValues(<String, String>{
        'nebula.wireguard_peer.s.p': jsonEncode(<String, Object?>{
          'publicKey': 'client-key',
          'peerId': 'peer-1',
          'assignedAddress': '10.77.0.2',
          'serverPublicKey': 'server-key',
          'listenPort': 51820,
          'publicEndpoint': 'vpn.example.org:51820',
          'clientDns': '1.1.1.1',
          'clientAllowedIps': '0.0.0.0/0',
          'persistentKeepaliveSeconds': 25,
        }),
      });

      expect(
        await FlutterSecureWireGuardPeerStore().read(
          serverCode: 's',
          profileCode: 'p',
          publicKey: 'client-key',
        ),
        isNull,
      );
    });
  });
}
