import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/xray/cdn_dial_store.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';
import 'package:shared_preferences/shared_preferences.dart';

DirectRoute _own(String address, {bool first = true}) =>
    (address: address, port: 8445, sni: address, first: first);

void main() {
  test('each network has its own way to the CDN; a new one starts with the '
      'last that worked anywhere', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final LastCdnDial dials = LastCdnDial(
      await SharedPreferences.getInstance(),
    );
    final CdnDial home = CdnDial.values.first;
    final CdnDial mobile = CdnDial.values.last;
    expect(dials.read('wifi a'), isNull);
    await dials.write('wifi a', home);
    await dials.write('mobile-1', mobile);
    expect(dials.read('wifi a'), home);
    expect(dials.read('mobile-1'), mobile);
    expect(dials.read('wifi b'), mobile);
  });

  test('with a direct route, what works is kept per server and starts '
      'unknown', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'nebula.cdn_dial': 'ff',
      'nebula.cdn_dial.wifi a': 'ff',
    });
    final LastCdnDial dials = LastCdnDial(
      await SharedPreferences.getInstance(),
    );
    final DirectRoute de = _own('de.example.org');
    expect(dials.read('wifi a', direct: de), isNull);
    await dials.write('wifi a', CdnDial.asGiven, direct: de);
    expect(dials.read('wifi a', direct: de), CdnDial.asGiven);
    expect(dials.read('wifi a', direct: _own('nl.example.org')), isNull);
    expect(dials.read('mobile-1', direct: de), isNull);
    expect(dials.read('wifi a'), CdnDial.ff);
    // The administrator changed the order: what was found before is void.
    expect(
      dials.read('wifi a', direct: _own('de.example.org', first: false)),
      isNull,
    );
  });

  test('the backup route is kept for a day from when it was found, the first '
      'route for good', () async {
    Future<LastCdnDial> kept(String dial, Duration ago) async {
      final int at = DateTime.now().subtract(ago).millisecondsSinceEpoch;
      SharedPreferences.setMockInitialValues(<String, Object>{
        'nebula.cdn_dial.wifi a.de.example.org': '$dial direct-first $at',
      });
      return LastCdnDial(await SharedPreferences.getInstance());
    }

    final DirectRoute de = _own('de.example.org');
    final LastCdnDial fresh = await kept('asGiven', const Duration(hours: 23));
    expect(fresh.read('wifi a', direct: de), CdnDial.asGiven);
    // Working again does not start the day over.
    await fresh.write('wifi a', CdnDial.asGiven, direct: de);
    final int at = int.parse(
      (await SharedPreferences.getInstance())
          .getString('nebula.cdn_dial.wifi a.de.example.org')!
          .split(' ')
          .last,
    );
    expect(
      DateTime.now().millisecondsSinceEpoch - at,
      greaterThan(const Duration(hours: 22).inMilliseconds),
    );
    expect(
      (await kept(
        'asGiven',
        const Duration(hours: 25),
      )).read('wifi a', direct: de),
      isNull,
    );
    expect(
      (await kept(
        'direct',
        const Duration(days: 30),
      )).read('wifi a', direct: de),
      CdnDial.direct,
    );
  });

  test(
    'a found site is kept by network, and not for one without a name',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final FoundOnNetwork found = FoundOnNetwork(
        await SharedPreferences.getInstance(),
      );
      await found.write('wifi a', FoundOnNetwork.decoySite, 'www.example.org');
      await found.write('', FoundOnNetwork.decoySite, 'www.example.com');
      expect(found.read('wifi a', FoundOnNetwork.decoySite), 'www.example.org');
      expect(found.read('wifi a', FoundOnNetwork.masqueSni), isNull);
      expect(found.read('mobile-1', FoundOnNetwork.decoySite), isNull);
      expect(found.read('', FoundOnNetwork.decoySite), isNull);
    },
  );
}
