import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/warp/warp_settings.dart';
import 'package:nebula_mobile/core/warp/warp_xray.dart';

void main() {
  SniKnock passing(Set<String> open) =>
      (String gateway, String sni, Duration timeout) async =>
          open.contains(sni);

  test('the last name that worked is kept while it passes', () async {
    expect(
      await firstPassingSni(
        '1.2.3.4:443',
        'claude.ai',
        knock: passing(<String>{'claude.ai', 'chatgpt.com'}),
      ),
      'claude.ai',
    );
  });

  test('a blocked name gives way to the first candidate that passes', () async {
    expect(
      await firstPassingSni(
        '1.2.3.4:443',
        'www.cloudflare.com',
        knock: passing(<String>{'chatgpt.com', 'claude.ai'}),
      ),
      'chatgpt.com',
    );
  });

  test('names that carried nothing on this connect are skipped', () async {
    expect(
      await firstPassingSni(
        '1.2.3.4:443',
        'www.cloudflare.com',
        skip: <String>{'www.cloudflare.com', 'chatgpt.com'},
        knock: passing(<String>{
          'www.cloudflare.com',
          'chatgpt.com',
          'claude.ai',
        }),
      ),
      'claude.ai',
    );
  });

  test('nothing passing changes nothing', () async {
    expect(
      await firstPassingSni(
        '1.2.3.4:443',
        'www.cloudflare.com',
        knock: passing(<String>{}),
      ),
      isNull,
    );
  });

  test('saved settings: the default name becomes automatic, a typed one '
      'stays', () {
    String saved(Map<String, Object?> fields) => jsonEncode(fields);
    expect(
      WarpSettings.fromJsonString(
        saved(<String, Object?>{'masqueSni': 'www.cloudflare.com'}),
      ).masqueSniAuto,
      isTrue,
    );
    expect(
      WarpSettings.fromJsonString(
        saved(<String, Object?>{'masqueSni': 'example.org'}),
      ).masqueSniAuto,
      isFalse,
    );
    final WarpSettings manual = WarpSettings.defaults.copyWith(
      masqueSni: 'chatgpt.com',
      masqueSniAuto: false,
    );
    final WarpSettings back = WarpSettings.fromJsonString(
      jsonEncode(manual.toJson()),
    );
    expect(back.masqueSniAuto, isFalse);
    expect(back.masqueSni, 'chatgpt.com');
  });
}
