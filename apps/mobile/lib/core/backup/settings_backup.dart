import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:shared_preferences/shared_preferences.dart';

/// The settings a backup holds, by kind. A setting that belongs to one
/// device or one account is left out on purpose: sign-in, this device's keys
/// and id, server details, what was found on a network, and what was chosen
/// last. A kind that is wrong here would stop the app at its next start, so
/// a value of another kind is not restored.
const Set<String> _switches = <String>{
  'nebula.mux_enabled',
  'nebula.fragment_enabled',
  'nebula.iran_direct',
  'nebula.block_ads',
  'nebula.decoy_sni_enabled',
  'nebula.decoy_sni_auto',
  'nebula.extra_help',
  'nebula.prefer_ipv6',
  'nebula.reduce_transparency',
  'nebula.connect_on_launch',
  'nebula.tunnel_notification',
  'nebula.bypass_local_network',
  'nebula.reconnect_after_restart',
  'nebula.block_when_vpn_drops',
  'nebula.hide_from_screenshots',
  'nebula.check_for_updates',
};
const Set<String> _numbers = <String>{
  'nebula.mux_concurrency',
  'nebula.local_proxy_port',
  'nebula.test_concurrency',
  'nebula.decoy_sni_hops',
  'nebula.accent_custom',
};
const Set<String> _texts = <String>{
  'nebula.sniffing_mode',
  'nebula.log_level',
  'nebula.fragment_packets',
  'nebula.fragment_length',
  'nebula.fragment_interval',
  'nebula.routing_mode',
  'nebula.connection_mode',
  'nebula.clean_ip',
  'nebula.clean_ip_host',
  'nebula.warp',
  'nebula.decoy_sni_site',
  'nebula.look',
  'nebula.accent',
  'nebula.language_code',
  'nebula.theme_mode',
};
const Set<String> _lists = <String>{
  'nebula.dns_servers',
  'nebula.bypass_domains',
  'nebula.kept_on_top',
  'nebula.split_tunnel_excluded_packages',
};

typedef BackedUpSubscription = ({
  String url,
  String? label,
  String? filter,
  bool off,
});

/// What a backup file holds.
typedef BackupContents = ({
  Map<String, Object> settings,
  List<String> links,
  List<BackedUpSubscription> subscriptions,
});

/// The settings of this device that a backup holds; one never set is left
/// out, so that it stays at its default.
Map<String, Object> backupSettings(SharedPreferences preferences) =>
    <String, Object>{
      for (final String key in <String>{
        ..._switches,
        ..._numbers,
        ..._texts,
        ..._lists,
      })
        key: ?preferences.get(key),
    };

/// Puts [settings] in place. One that is missing goes back to its default:
/// a restore that kept half of the old settings would be neither.
Future<void> restoreSettings(
  SharedPreferences preferences,
  Map<String, Object> settings,
) async {
  for (final String key in <String>{
    ..._switches,
    ..._numbers,
    ..._texts,
    ..._lists,
  }) {
    switch (settings[key]) {
      case final bool value when _switches.contains(key):
        await preferences.setBool(key, value);
      case final int value when _numbers.contains(key):
        await preferences.setInt(key, value);
      case final String value when _texts.contains(key):
        await preferences.setString(key, value);
      case final List<Object?> value when _lists.contains(key):
        await preferences.setStringList(
          key,
          value.whereType<String>().toList(),
        );
      default:
        await preferences.remove(key);
    }
  }
}

/// The file is not a backup this app can read.
class BackupUnreadable implements Exception {}

/// The password is wrong, or the file was changed: the two look the same.
class BackupPasswordWrong implements Exception {}

/// Shorter ones are found by trying, however slow each try is.
const int minBackupPasswordLength = 10;

// Argon2id at OWASP's lowest setting (19 MiB, two passes): about a second on
// a slow phone in Dart.
const int _memory = 19456;
const int _iterations = 2;
const int _version = 1;

/// [contents] as a file only [password] opens: Argon2id for the key,
/// XChaCha20-Poly1305 for the rest, its settings authenticated with it.
Future<String> sealBackup(BackupContents contents, String password) =>
    compute(_seal, (contents, password));

/// Opens what [sealBackup] made. Throws [BackupUnreadable] or
/// [BackupPasswordWrong].
Future<BackupContents> openBackup(String file, String password) =>
    compute(_open, (file, password));

Future<String> _seal((BackupContents, String) job) async {
  final (BackupContents contents, String password) = job;
  final Random random = Random.secure();
  final Map<String, Object> header = <String, Object>{
    'nebula_backup': _version,
    'memory': _memory,
    'iterations': _iterations,
    'salt': base64.encode(<int>[
      for (int i = 0; i < 16; i++) random.nextInt(256),
    ]),
  };
  final Xchacha20 cipher = Xchacha20.poly1305Aead();
  final SecretBox box = await cipher.encrypt(
    utf8.encode(
      jsonEncode(<String, Object>{
        'settings': contents.settings,
        'links': contents.links,
        'subscriptions': <Map<String, Object>>[
          for (final BackedUpSubscription s in contents.subscriptions)
            <String, Object>{
              'url': s.url,
              'label': ?s.label,
              'filter': ?s.filter,
              if (s.off) 'off': true,
            },
        ],
      }),
    ),
    secretKey: await _key(password, header),
    aad: utf8.encode(jsonEncode(header)),
  );
  return jsonEncode(<String, Object>{
    ...header,
    'data': base64.encode(box.concatenation()),
  });
}

Future<BackupContents> _open((String, String) job) async {
  final (String file, String password) = job;
  final Map<String, Object> header;
  final SecretBox box;
  final Xchacha20 cipher = Xchacha20.poly1305Aead();
  try {
    final Map<String, dynamic> read = jsonDecode(file) as Map<String, dynamic>;
    header = <String, Object>{
      'nebula_backup': read['nebula_backup'] as int,
      'memory': read['memory'] as int,
      'iterations': read['iterations'] as int,
      'salt': read['salt'] as String,
    };
    // The file says how much work the key takes: no more than a phone has.
    if (header['nebula_backup'] != _version ||
        read['memory'] as int > 65536 ||
        read['memory'] as int < _memory ||
        read['iterations'] as int > 10 ||
        read['iterations'] as int < 1 ||
        base64.decode(read['salt'] as String).length != 16) {
      throw BackupUnreadable();
    }
    box = SecretBox.fromConcatenation(
      base64.decode(read['data'] as String),
      nonceLength: cipher.nonceLength,
      macLength: cipher.macAlgorithm.macLength,
    );
  } on Object {
    throw BackupUnreadable();
  }
  final List<int> clear;
  try {
    clear = await cipher.decrypt(
      box,
      secretKey: await _key(password, header),
      aad: utf8.encode(jsonEncode(header)),
    );
  } on SecretBoxAuthenticationError {
    throw BackupPasswordWrong();
  }
  try {
    final Map<String, dynamic> held =
        jsonDecode(utf8.decode(clear)) as Map<String, dynamic>;
    return (
      settings: <String, Object>{
        for (final MapEntry<String, dynamic> e
            in (held['settings'] as Map<String, dynamic>).entries)
          if (e.value case final Object value) e.key: value,
      },
      links: (held['links'] as List<Object?>).whereType<String>().toList(),
      subscriptions: <BackedUpSubscription>[
        for (final Map<String, dynamic> s
            in (held['subscriptions'] as List<Object?>)
                .whereType<Map<String, dynamic>>())
          (
            url: s['url'] as String,
            label: s['label'] as String?,
            filter: s['filter'] as String?,
            off: s['off'] == true,
          ),
      ],
    );
  } on Object {
    throw BackupUnreadable();
  }
}

Future<SecretKey> _key(String password, Map<String, Object> header) =>
    Argon2id(
      memory: header['memory']! as int,
      iterations: header['iterations']! as int,
      parallelism: 1,
      hashLength: 32,
    ).deriveKeyFromPassword(
      password: password,
      nonce: base64.decode(header['salt']! as String),
    );
