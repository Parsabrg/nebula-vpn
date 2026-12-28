import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../xray/local_proxy.dart' show trafficCheckHost;
import 'sanctioned_domains.dart';

/// The release of the list built into the app: tool/iran_rules/RELEASE.
const String builtInLocalSites = '202612281338';

/// The name the routing rules know the list by.
const String _ourCode = 'CATEGORY-IR';

/// How many sites a list may have: the built-in one has 57,559. Far fewer is
/// a broken list, far more is another one.
const int _fewestSites = 30000;
const int _mostSites = 120000;
const int _mostBytes = 8 * 1024 * 1024;

/// Sites a list of local ones never holds. One of them in it would send that
/// site past the VPN, so the whole list is refused.
const List<String> _neverLocal = <String>[
  trafficCheckHost,
  'google.com',
  'googleapis.com',
  'gstatic.com',
  'youtube.com',
  'googlevideo.com',
  'facebook.com',
  'fbcdn.net',
  'instagram.com',
  'cdninstagram.com',
  'whatsapp.com',
  'whatsapp.net',
  'telegram.org',
  't.me',
  'x.com',
  'twitter.com',
  'twimg.com',
  'tiktok.com',
  'discord.com',
  'reddit.com',
  'wikipedia.org',
  'github.com',
  'githubusercontent.com',
  'cloudflare.com',
  'cloudfront.net',
  'amazonaws.com',
  'akamaihd.net',
  'fastly.net',
  'apple.com',
  'icloud.com',
  'microsoft.com',
  'live.com',
  'signal.org',
  'proton.me',
  'bbc.com',
  'bbc.co.uk',
  // Names many unrelated sites live under.
  'github.io',
  'workers.dev',
  'pages.dev',
  'vercel.app',
  'blogspot.com',
  'wordpress.com',
];

/// The list of local sites in [data], a geosite.dat, as a file with that list
/// alone under the name the rules use. Throws [FormatException] unless every
/// part of it is what a list of local sites looks like: its checksum says it
/// arrived whole, not that it is right.
Uint8List localSitesFrom(Uint8List data) {
  if (data.length > _mostBytes) throw const FormatException('too large');
  final _Fields file = _Fields(data, 0, data.length);
  while (!file.atEnd) {
    final (int field, int from, int to) = file.next();
    if (field != 1) throw const FormatException('not a site list');
    final _Fields entry = _Fields(data, from, to);
    final (int first, int codeFrom, int codeTo) = entry.next();
    if (first != 1) throw const FormatException('a list without a name');
    if (_text(data, codeFrom, codeTo).toUpperCase() != 'IR') continue;
    _checkSites(data, entry);
    final BytesBuilder body = BytesBuilder(copy: false)
      ..add(_field(ascii.encode(_ourCode)))
      ..add(Uint8List.sublistView(data, codeTo, to));
    return _field(body.takeBytes());
  }
  throw const FormatException('no list of local sites');
}

/// The sites in [file], made by [localSitesFrom], as Xray's domain rules.
List<String> siteRules(Uint8List file) {
  final _Fields list = _Fields(file, 0, file.length);
  final (_, int from, int to) = list.next();
  final _Fields entry = _Fields(file, from, to)..next();
  _checkSites(file, _Fields(file, entry._at, to));
  final List<String> rules = <String>[];
  while (!entry.atEnd) {
    final (_, int siteFrom, int siteTo) = entry.next();
    final _Fields site = _Fields(file, siteFrom, siteTo);
    final String kind = site.number(1) == 3 ? 'full' : 'domain';
    final (_, int nameFrom, int nameTo) = site.next();
    rules.add('$kind:${_text(file, nameFrom, nameTo)}');
  }
  return rules;
}

void _checkSites(Uint8List data, _Fields sites) {
  final Set<String> names = <String>{};
  while (!sites.atEnd) {
    final (int field, int from, int to) = sites.next();
    if (field != 2) throw const FormatException('unknown part');
    final _Fields site = _Fields(data, from, to);
    // 2 is a site with its subdomains, 3 one name. A keyword or a pattern
    // could match any site there is.
    if (site.number(1) case final int type when type != 2 && type != 3) {
      throw const FormatException('not a plain site');
    }
    final (int name, int nameFrom, int nameTo) = site.next();
    if (name != 2 || !site.atEnd) throw const FormatException('unknown part');
    final String host = _text(data, nameFrom, nameTo);
    if (!_hostname.hasMatch(host) ||
        (!host.contains('.') && !_ownEndings.contains(host))) {
      throw FormatException('not a site: $host');
    }
    names.add(host);
  }
  if (names.length < _fewestSites || names.length > _mostSites) {
    throw FormatException('${names.length} sites');
  }
  for (final String entry in <String>[..._neverLocal, ...sanctionedDomains]) {
    final String host = entry.substring(entry.indexOf(':') + 1);
    for (int dot = -1; ;) {
      if (names.contains(host.substring(dot + 1))) {
        throw FormatException('holds $host');
      }
      dot = host.indexOf('.', dot + 1);
      if (dot < 0) break;
    }
  }
}

/// The two endings that are local as a whole.
const Set<String> _ownEndings = <String>{'ir', 'xn--mgba3a4f16a'};

final RegExp _hostname = RegExp(
  r'^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*$',
);

String _text(Uint8List data, int from, int to) =>
    ascii.decode(Uint8List.sublistView(data, from, to));

/// [payload] as a length-delimited field 1.
Uint8List _field(Uint8List payload) {
  final BytesBuilder out = BytesBuilder(copy: false)..addByte(0x0a);
  int size = payload.length;
  while (size > 0x7f) {
    out.addByte(size & 0x7f | 0x80);
    size >>= 7;
  }
  return (out
        ..addByte(size)
        ..add(payload))
      .takeBytes();
}

/// Reads a protobuf message's fields, never past its end.
class _Fields {
  _Fields(this._data, this._at, this._end);

  final Uint8List _data;
  int _at;
  final int _end;

  bool get atEnd => _at >= _end;

  /// The next field, which has a length: its number, start and end.
  (int, int, int) next() {
    final int key = _varint();
    if (key & 7 != 2) throw const FormatException('unknown part');
    final int length = _varint();
    final int from = _at;
    if (length > _end - from) throw const FormatException('cut short');
    _at = from + length;
    return (key >> 3, from, _at);
  }

  /// Field [number]'s value, or 0 where the message leaves it out.
  int number(int number) {
    if (atEnd || _data[_at] != number << 3) return 0;
    _at++;
    return _varint();
  }

  int _varint() {
    int value = 0;
    for (int shift = 0; shift < 35; shift += 7) {
      if (atEnd) throw const FormatException('cut short');
      final int byte = _data[_at++];
      value |= (byte & 0x7f) << shift;
      if (byte < 0x80) return value;
    }
    throw const FormatException('number too large');
  }
}

/// The newest list: its release, and its file as [localSitesFrom] returns it.
typedef LocalSites = ({String release, Uint8List file});

/// Asks the list's own project for a release newer than [have], through the
/// VPN: [proxy] is an [HttpClient.findProxy] answer. Null where there is none.
Future<LocalSites?> fetchLocalSites({
  required String have,
  required String? proxy,
  Uri? source,
}) async {
  final Uri releases =
      source ??
      Uri.parse('https://github.com/Chocolate4U/Iran-v2ray-rules/releases/');
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);
  if (proxy != null) client.findProxy = (Uri _) => proxy;
  try {
    // The page's own redirect names the release: the project's API counts
    // questions by address, and everyone on a server shares one.
    final HttpClientRequest ask =
        await client.getUrl(releases.resolve('latest'))
          ..followRedirects = false;
    final HttpClientResponse answer = await ask.close().timeout(_patience);
    await answer.drain<void>().timeout(_patience);
    final String release =
        RegExp(r'/tag/(\d{12})$')
            .firstMatch(answer.headers.value('location') ?? '')
            ?.group(1) ??
        (throw const FormatException('no release named'));
    if (release.compareTo(have) <= 0) return null;
    final Uri file = releases.resolve('download/$release/geosite-lite.dat');
    final Uint8List data = await _get(client, file, _mostBytes);
    final String expected = ascii
        .decode(await _get(client, Uri.parse('$file.sha256sum'), 1024))
        .split(' ')
        .first
        .toLowerCase();
    final Hash hash = await Sha256().hash(data);
    if (hash.bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join() !=
        expected) {
      throw const FormatException('checksum does not match');
    }
    return (release: release, file: localSitesFrom(data));
  } finally {
    client.close(force: true);
  }
}

const Duration _patience = Duration(seconds: 20);

Future<Uint8List> _get(HttpClient client, Uri url, int most) async {
  final HttpClientResponse response = await (await client.getUrl(url))
      .close()
      .timeout(_patience);
  if (response.statusCode != 200) {
    throw HttpException('${response.statusCode}', uri: url);
  }
  final BytesBuilder body = BytesBuilder(copy: false);
  await for (final List<int> chunk in response.timeout(_patience)) {
    if (body.length + chunk.length > most) {
      throw const FormatException('too large');
    }
    body.add(chunk);
  }
  return body.takeBytes();
}
