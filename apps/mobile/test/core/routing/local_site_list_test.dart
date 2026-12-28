import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/routing/local_site_list.dart';

List<int> _part(int key, List<int> payload) {
  final List<int> out = <int>[key];
  int size = payload.length;
  while (size > 0x7f) {
    out.add(size & 0x7f | 0x80);
    size >>= 7;
  }
  return <int>[...out, size, ...payload];
}

/// A geosite.dat with one list, [code], of [sites] and enough others.
Uint8List siteFile({
  String code = 'IR',
  List<String> sites = const <String>['ir', 'shop.example'],
  int type = 2,
  int fill = 40000,
}) {
  final BytesBuilder body = BytesBuilder()
    ..add(_part(0x0a, ascii.encode(code)));
  for (final String site in <String>[
    ...sites,
    for (int i = 0; i < fill; i++) 'site$i.example',
  ]) {
    body.add(
      _part(0x12, <int>[0x08, type, ..._part(0x12, ascii.encode(site))]),
    );
  }
  return Uint8List.fromList(<int>[
    // Another list first, as the real file has.
    ..._part(0x0a, _part(0x0a, ascii.encode('ADS'))),
    ..._part(0x0a, body.takeBytes()),
  ]);
}

void main() {
  test('takes the local list alone, under the name the rules use', () {
    final String made = latin1.decode(localSitesFrom(siteFile()));
    expect(made, contains('CATEGORY-IR'));
    expect(made, contains('shop.example'));
    expect(made, isNot(contains('ADS')));
  });

  test('refuses anything that is not a list of local sites', () {
    final Uint8List good = siteFile();
    for (final (String why, Uint8List data) in <(String, Uint8List)>[
      ('an error page', ascii.encode('<!DOCTYPE html><html>Not found</html>')),
      ('nothing', Uint8List(0)),
      ('cut short', Uint8List.sublistView(good, 0, good.length - 9)),
      ('no local list', siteFile(code: 'CN')),
      ('few sites', siteFile(fill: 100)),
      ('too many sites', siteFile(fill: 130000)),
      ('keywords', siteFile(type: 0)),
      ('patterns', siteFile(type: 1)),
      ('a whole ending', siteFile(sites: <String>['com'])),
      ('a foreign site', siteFile(sites: <String>['google.com'])),
      ('an ending a foreign site is under', siteFile(sites: <String>['co.uk'])),
      ('a sanctioned service', siteFile(sites: <String>['openai.com'])),
      ('no host name', siteFile(sites: <String>['a b.example'])),
    ]) {
      expect(() => localSitesFrom(data), throwsFormatException, reason: why);
    }
  });

  group('over the network', () {
    late HttpServer server;
    late Uint8List file;
    late String sum;
    final List<String> asked = <String>[];

    setUp(() async {
      asked.clear();
      file = siteFile();
      sum = (await Sha256().hash(file)).bytes
          .map((int b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest request) async {
        final String path = request.uri.path;
        asked.add(path);
        if (path == '/latest') {
          request.response
            ..statusCode = 302
            ..headers.set('location', 'https://x.example/tag/202701011200');
        } else if (path.endsWith('.sha256sum')) {
          request.response.write('$sum *geosite-lite.dat\n');
        } else {
          request.response.add(file);
        }
        await request.response.close();
      });
    });
    tearDown(() => server.close(force: true));

    Future<LocalSites?> fetch(String have) => fetchLocalSites(
      have: have,
      proxy: null,
      source: Uri.parse('http://127.0.0.1:${server.port}/'),
    );

    test('takes a newer release, whole and checked', () async {
      final LocalSites? got = await fetch('202612281338');
      expect(got!.release, '202701011200');
      expect(got.file, localSitesFrom(file));
      expect(asked, contains('/download/202701011200/geosite-lite.dat'));
    });

    test('downloads nothing when it has the newest', () async {
      expect(await fetch('202701011200'), isNull);
      expect(asked, <String>['/latest']);
    });

    test('refuses a file its checksum does not match', () {
      sum = '0' * 64;
      expect(fetch('202612281338'), throwsFormatException);
    });
  });

  test('the built-in release is the one the build uses', () {
    expect(
      File('tool/iran_rules/RELEASE').readAsStringSync(),
      contains(builtInLocalSites),
    );
  });
}
