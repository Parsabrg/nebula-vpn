import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/xray/cdn_dial_store.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
    expect(dials.read('wifi a', server: 'de.example.org'), isNull);
    await dials.write('wifi a', CdnDial.asGiven, server: 'de.example.org');
    expect(dials.read('wifi a', server: 'de.example.org'), CdnDial.asGiven);
    expect(dials.read('wifi a', server: 'nl.example.org'), isNull);
    expect(dials.read('mobile-1', server: 'de.example.org'), isNull);
    expect(dials.read('wifi a'), CdnDial.ff);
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
