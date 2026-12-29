import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/xray_tunnel_controller.dart';

const MethodChannel _methods = MethodChannel('flutter_v2ray_client');
const EventChannel _status = EventChannel('flutter_v2ray_client/status');

/// Aether's run, which the app gives up to 160 seconds.
const String _warp = '{"nebulaAether":{"port":1}}';

void main() {
  final TestDefaultBinaryMessenger messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  /// Connects with a plugin that reports [states] once it is started.
  Future<void> connect(List<String> states) {
    MockStreamHandlerEventSink? sink;
    messenger
      ..setMockStreamHandler(
        _status,
        MockStreamHandler.inline(
          onListen: (_, MockStreamHandlerEventSink events) {
            sink = events;
          },
        ),
      )
      ..setMockMethodCallHandler(_methods, (MethodCall call) async {
        if (call.method == 'startV2Ray') {
          for (final String state in states) {
            sink!.success(<String>['00:00:00', '0', '0', '0', '0', state]);
          }
        }
        return null;
      });
    return AndroidXrayTunnelController().connect(_warp);
  }

  testWidgets('an engine that gives up ends the connect at once', (
    WidgetTester tester,
  ) async {
    Object? error;
    unawaited(
      connect(<String>['CONNECTING', 'DISCONNECTED'])
          .catchError((Object e) => error = e),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(error, isA<TunnelStartTimeout>());
  });

  testWidgets('Cancel stops an engine that is still searching', (
    WidgetTester tester,
  ) async {
    final List<String> calls = <String>[];
    messenger
      ..setMockStreamHandler(
        _status,
        MockStreamHandler.inline(onListen: (_, _) {}),
      )
      ..setMockMethodCallHandler(_methods, (MethodCall call) async {
        calls.add(call.method);
        return null;
      });
    Future<bool> endsOnCancel(String config) async {
      final AndroidXrayTunnelController tunnel = AndroidXrayTunnelController();
      bool ended = false;
      unawaited(
        tunnel
            .connect(config)
            .catchError((Object _) {})
            .whenComplete(() => ended = true),
      );
      await tester.pump(const Duration(seconds: 1));
      calls.clear();
      tunnel.abandonStart();
      await tester.pump(const Duration(seconds: 1));
      final bool atOnce = ended;
      await tester.pump(const Duration(minutes: 3));
      return atOnce;
    }

    expect(await endsOnCancel(_warp), isTrue);
    expect(calls, contains('stopV2Ray'));
    // An ordinary start is over in a moment, and is left to finish.
    expect(await endsOnCancel('{}'), isFalse);
    expect(calls, isNot(contains('stopV2Ray')));
  });

  testWidgets('the end of the previous tunnel is not a failed start', (
    WidgetTester tester,
  ) async {
    bool up = false;
    unawaited(
      connect(<String>['DISCONNECTED', 'CONNECTING', 'CONNECTED'])
          .then((_) => up = true),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(up, isTrue);
  });

  test('the ports after the proxy are free too', () async {
    // The system's first pick has its neighbour taken; the second has not.
    final List<int> picks = <int>[100, 200];
    final Set<int> open = <int>{};
    final int port = await freeLoopbackPorts(
      bind: (InternetAddress address, int port) async {
        if (port == 101) {
          throw const SocketException('Address already in use');
        }
        return _FakeServerSocket(port == 0 ? picks.removeAt(0) : port, open);
      },
    );
    expect(port, 200);
    expect(open, isEmpty, reason: 'each port is given back');
  });
}

class _FakeServerSocket extends Fake implements ServerSocket {
  _FakeServerSocket(this.port, this._open) {
    _open.add(port);
  }

  @override
  final int port;
  final Set<int> _open;

  @override
  Future<ServerSocket> close() async {
    _open.remove(port);
    return this;
  }
}
