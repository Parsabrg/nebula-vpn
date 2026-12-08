import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/server_place.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';

AvailableServer _server(String code, String name) => AvailableServer(
  code: code,
  displayName: name,
  publicHost: 'example.invalid',
  profiles: const <AvailableProfile>[],
);

void main() {
  test('one country for its name, a city or a short form', () {
    for (final String name in <String>[
      'iran',
      'Iran',
      'Tehran',
      'IR',
      'ایران',
      'tehran-2',
    ]) {
      expect(countryIn(name), 'IR', reason: name);
    }
    expect(countryIn('germany'), 'DE');
    expect(countryIn('Frankfurt 1'), 'DE');
    expect(countryIn('Netherlands (backup)'), 'NL');
    expect(countryIn('my box'), isNull);
    expect(countryIn(''), isNull);
  });

  test('a relay reads exit first, then the country it passes through', () {
    final ServerPlace place = placeOf(_server('de-ir', 'Germany via Tehran'));
    expect(place.country, 'DE');
    expect(place.via, 'IR');
  });

  test('a country the server was sent with wins over its name', () {
    const AvailableServer node = AvailableServer(
      code: 'node-3',
      displayName: 'node-3',
      publicHost: 'example.invalid',
      profiles: <AvailableProfile>[],
      country: 'DE',
    );
    expect(placeOf(node).country, 'DE');
    const AvailableServer relay = AvailableServer(
      code: 'node-3-via-hop',
      displayName: 'node-3 via hop',
      publicHost: 'example.invalid',
      profiles: <AvailableProfile>[],
      country: 'DE',
      viaCountry: 'IR',
    );
    expect(placeOf(relay).via, 'IR');
    // Without one, the name as before.
    expect(placeOf(_server('nl', 'Netherlands via Tehran')).via, 'IR');
  });

  test('labels: localised names, relays, unknown names, duplicates', () {
    final List<AvailableServer> servers = <AvailableServer>[
      _server('a', 'germany'),
      _server('b', 'Germany via Tehran'),
      _server('c', 'tehran'),
      _server('d', 'iran'),
      _server('e', 'home lab'),
    ];
    final Map<String, ServerLabel> en = serverLabels(
      servers,
      lookupAppText(const Locale('en')),
      'en',
    );
    expect(en['a']!.title, 'Germany');
    expect(en['b']!.title, 'Germany, via Iran');
    expect(en['c']!.title, 'Iran');
    expect(en['d']!.title, 'Iran 2');
    expect(en['e']!.title, 'Home lab');
    expect(en['e']!.place.country, isNull);

    final Map<String, ServerLabel> fa = serverLabels(
      servers,
      lookupAppText(const Locale('fa')),
      'fa',
    );
    expect(fa['a']!.title, isNot('Germany'));
    expect(fa['b']!.title, contains('از طریق'));
  });
}
