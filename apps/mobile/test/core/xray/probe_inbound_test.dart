import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';

void main() {
  test("a protocol test's port needs the account its client sends", () async {
    final LocalProxy proxy = await LocalProxy.generate();
    final Map<String, dynamic> inbound = probeInbound(proxy);
    expect(inbound['listen'], '127.0.0.1');
    expect(inbound['port'], proxy.port);
    expect((inbound['settings'] as Map<String, dynamic>)['accounts'], <Object>[
      <String, String>{'user': proxy.username, 'pass': proxy.password},
    ]);
    expect(proxy.password, hasLength(32));
    expect(
      httpProxyDirective(proxy),
      'PROXY ${proxy.username}:${proxy.password}@127.0.0.1:${proxy.port}',
    );
  });
}
