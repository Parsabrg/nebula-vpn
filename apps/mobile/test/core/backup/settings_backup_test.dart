import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/backup/settings_backup.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _password = 'correct horse';
const BackupContents _contents = (
  settings: <String, Object>{'nebula.block_ads': true},
  links: <String>['trojan://secret@a.example.com:443#Mine'],
  subscriptions: <BackedUpSubscription>[
    (url: 'https://s.example.com/x', label: 'Ours', filter: 'a', off: true),
    (url: 'https://t.example.com/y', label: null, filter: null, off: false),
  ],
);

void main() {
  test('every advanced setting is in the backup', () {
    Set<String> keysIn(String path) => <String>{
      for (final RegExpMatch m in RegExp(
        r"'(nebula\.[a-z_0-9]+)'",
      ).allMatches(File(path).readAsStringSync()))
        m[1]!,
    };
    expect(
      keysIn('lib/core/storage/advanced_settings_store.dart')
          .difference(keysIn('lib/core/backup/settings_backup.dart')),
      // What was chosen last belongs to this device.
      <String>{'nebula.selected_profile_code'},
    );
  });

  test('what was sealed is opened again, and shows nothing', () async {
    final String file = await sealBackup(_contents, _password);
    expect(file, isNot(contains('example.com')));
    expect(file, isNot(contains('block_ads')));
    final BackupContents back = await openBackup(file, _password);
    expect(back.settings, _contents.settings);
    expect(back.links, _contents.links);
    expect(back.subscriptions, _contents.subscriptions);
    // A salt and nonce of its own each time.
    expect(await sealBackup(_contents, _password), isNot(file));
  });

  test('another password, or a changed file, opens nothing', () async {
    final String file = await sealBackup(_contents, _password);
    await expectLater(
      openBackup(file, 'correct horsf'),
      throwsA(isA<BackupPasswordWrong>()),
    );
    final Map<String, dynamic> changed =
        jsonDecode(file) as Map<String, dynamic>;
    changed['iterations'] = 3;
    await expectLater(
      openBackup(jsonEncode(changed), _password),
      throwsA(isA<BackupPasswordWrong>()),
    );
    for (final String wrong in <String>[
      '',
      'vless://x',
      '{}',
      jsonEncode(<String, Object?>{...changed, 'memory': 1 << 30}),
      jsonEncode(<String, Object?>{...changed, 'nebula_backup': 2}),
    ]) {
      await expectLater(
        openBackup(wrong, _password),
        throwsA(isA<BackupUnreadable>()),
      );
    }
  });

  test('settings go back as they were; keys and sign-in never leave', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'nebula.block_ads': true,
      'nebula.mux_concurrency': 4,
      'nebula.dns_servers': <String>['1.1.1.1'],
      'nebula.device_id': 'this device',
      'nebula.local_proxy_password': 'secret',
    });
    final SharedPreferences p = await SharedPreferences.getInstance();
    final Map<String, Object> held = backupSettings(p);
    expect(held.keys, <String>{
      'nebula.block_ads',
      'nebula.mux_concurrency',
      'nebula.dns_servers',
    });

    await p.setBool('nebula.block_ads', false);
    await p.setBool('nebula.extra_help', true);
    await restoreSettings(p, <String, Object>{
      ...held,
      // Of another kind, and one a backup never holds.
      'nebula.look': 3,
      'nebula.device_id': 'another',
    });
    expect(p.getBool('nebula.block_ads'), isTrue);
    expect(p.getInt('nebula.mux_concurrency'), 4);
    expect(p.getStringList('nebula.dns_servers'), <String>['1.1.1.1']);
    expect(p.getBool('nebula.extra_help'), isNull);
    expect(p.getString('nebula.look'), isNull);
    expect(p.getString('nebula.device_id'), 'this device');
  });
}
