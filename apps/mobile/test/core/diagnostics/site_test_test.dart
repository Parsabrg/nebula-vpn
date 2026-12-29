import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/diagnostics/diagnostics_report.dart';
import 'package:nebula_mobile/core/diagnostics/site_test.dart';

void main() {
  test('opens, refuses the location, or does not open', () async {
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(() => server.close(force: true));
    int flaky = 0;
    server.listen((HttpRequest request) async {
      final HttpResponse response = request.response;
      switch (request.uri.path) {
        case '/moved':
          response.statusCode = 302;
          response.headers.set('location', 'http://127.0.0.1:1/');
        case '/refused':
          response.statusCode = 403;
        case '/flaky':
          if (flaky++ == 0) {
            response.statusCode = 503;
          }
        case '/never':
          return;
      }
      await response.close();
    });
    String at(String path) => 'http://127.0.0.1:${server.port}$path';
    final Map<String, SiteAnswer> answers = await SiteTest(
      limit: const Duration(milliseconds: 500),
      sites: <SiteCheck>[
        SiteCheck('plain', at('/')),
        SiteCheck('moved', at('/moved')),
        SiteCheck('flaky', at('/flaky')),
        SiteCheck('never', at('/never')),
        const SiteCheck('nobody', 'http://127.0.0.1:1/'),
        SiteCheck(
          'refused',
          at('/refused'),
          refused: (int status, String _) => status == 403,
        ),
      ],
    ).run();
    expect(answers, <String, SiteAnswer>{
      'plain': SiteAnswer.opens,
      'moved': SiteAnswer.opens,
      'flaky': SiteAnswer.opens,
      'never': SiteAnswer.closed,
      'nobody': SiteAnswer.closed,
      'refused': SiteAnswer.refusesLocation,
    });
    expect(
      diagnosticsReport(
        appVersion: '1',
        platform: 'x',
        connected: true,
        localProxy: false,
        sites: answers,
      ),
      allOf(
        contains('Opens: plain, moved, flaky'),
        contains('Refuses the location: refused'),
        contains('Does not open: never, nobody'),
      ),
    );
  });

  test('the answers that mean a refused location', () {
    bool refuses(String name, int status, String body) => kSiteChecks
        .singleWhere((SiteCheck s) => s.name == name)
        .refused!(status, body);
    // As each answered an address it serves, and one it does not.
    expect(refuses('ChatGPT', 200, 'ip=x\nloc=DE\ntls=x'), isFalse);
    expect(refuses('ChatGPT', 200, 'ip=x\nloc=IR\ntls=x'), isTrue);
    expect(refuses('Claude', 401, '"type":"authentication_error"'), isFalse);
    expect(refuses('Claude', 403, '"type": "forbidden"'), isTrue);
    expect(refuses('Claude', 403, 'Just a moment...'), isFalse);
    expect(refuses('Gemini', 200, ''), isFalse);
    expect(refuses('Gemini', 403, ''), isTrue);
  });
}
